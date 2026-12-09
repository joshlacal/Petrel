import Darwin
import Foundation

// MARK: - Shared DTOs (compatible with iOS 18+ / macOS 15+, zero dependency on NewCodable)

struct HostMeasurement: Codable, Sendable {
    var meanNs: Double?
    var opsPerSec: Double?
    var medianNs: Double
    var minNs: Double
    var p95Ns: Double
    var itersPerSample: Int
    var allocations: Int?
    var allocatedBytes: Int?
}

struct HostPairResult: Codable, Sendable {
    var decode: HostMeasurement
    var encode: HostMeasurement
    var encodedBytes: Int
}

struct HostTimelineVerification: Codable, Sendable {
    var itemCount: Int
    var summary: [String]
    var unknowns: [String: Int]
    var encodedBytes: Int
    var petrelRoundTripOK: Bool
}

struct HostProfileVerification: Codable, Sendable {
    var handle: String
    var did: String
    var followersCount: Int?
    var postsCount: Int?
    var description: String?
    var encodedBytes: Int
}

// MARK: - Dynamic Loader for OS-27-only PetrelNewCodableEngine.framework

/// Wraps `PetrelNewCodableEngine.framework` loaded exclusively via `dlopen`
/// inside an `if #available(iOS 27, macOS 27, *)` guard.
///
/// The host binary targets iOS 18.0 / macOS 15.0 and NEVER links this framework
/// or `NewCodable` at build time, so older OS versions launch cleanly without
/// encountering OS-26/27 stdlib imports (`UTF8Span`, `OutputSpan`, `InlineArray`,
/// `ContiguousBytes.withBytes`) and fall back transparently to Foundation `Codable`.
final class NewCodableDynamicEngine: @unchecked Sendable {
    private let handle: UnsafeMutableRawPointer
    let loadedPath: String
    let abiVersion: Int32
    let loadDurationMs: Double

    private typealias AbiVersionFn = @convention(c) () -> Int32
    private typealias FreeBufferFn = @convention(c) (UnsafeMutableRawPointer?) -> Void
    private typealias VerifyTimelineFn = @convention(c) (
        UnsafePointer<UInt8>, Int,
        UnsafePointer<UInt8>, Int,
        UnsafeMutablePointer<UnsafeMutablePointer<UInt8>?>, UnsafeMutablePointer<Int>,
        UnsafeMutablePointer<UnsafeMutablePointer<UInt8>?>, UnsafeMutablePointer<Int>
    ) -> Int32
    private typealias VerifyProfileFn = @convention(c) (
        UnsafePointer<UInt8>, Int,
        UnsafeMutablePointer<UnsafeMutablePointer<UInt8>?>, UnsafeMutablePointer<Int>,
        UnsafeMutablePointer<UnsafeMutablePointer<UInt8>?>, UnsafeMutablePointer<Int>
    ) -> Int32
    private typealias BenchFn = @convention(c) (
        UnsafePointer<UInt8>, Int, Int32, Int32,
        UnsafeMutablePointer<UnsafeMutablePointer<UInt8>?>, UnsafeMutablePointer<Int>
    ) -> Int32
    private typealias DecodeOnceFn = @convention(c) (UnsafePointer<UInt8>, Int) -> Int32
    private typealias ProfileLoopFn = @convention(c) (Int32, UnsafePointer<UInt8>, Int, Int32) -> Int64

    private let freeBufferFn: FreeBufferFn
    private let verifyTimelineFn: VerifyTimelineFn
    private let verifyProfileFn: VerifyProfileFn
    private let benchTimelineFn: BenchFn
    private let benchProfileFn: BenchFn
    private let benchUntypedFn: BenchFn
    private let decodeOnceFn: DecodeOnceFn
    private let profileLoopFn: ProfileLoopFn

    private init?(handle: UnsafeMutableRawPointer, path: String, loadDurationMs: Double) {
        guard
            let abiSym = dlsym(handle, "petrel_nc_abi_version"),
            let freeSym = dlsym(handle, "petrel_nc_free_buffer"),
            let vtSym = dlsym(handle, "petrel_nc_verify_timeline"),
            let vpSym = dlsym(handle, "petrel_nc_verify_profile"),
            let btSym = dlsym(handle, "petrel_nc_bench_timeline"),
            let bpSym = dlsym(handle, "petrel_nc_bench_profile"),
            let buSym = dlsym(handle, "petrel_nc_bench_untyped"),
            let doSym = dlsym(handle, "petrel_nc_decode_timeline_once"),
            let plSym = dlsym(handle, "petrel_nc_profile_loop")
        else {
            dlclose(handle)
            return nil
        }

        let abiFn = unsafeBitCast(abiSym, to: AbiVersionFn.self)
        self.handle = handle
        self.loadedPath = path
        self.abiVersion = abiFn()
        self.loadDurationMs = loadDurationMs
        self.freeBufferFn = unsafeBitCast(freeSym, to: FreeBufferFn.self)
        self.verifyTimelineFn = unsafeBitCast(vtSym, to: VerifyTimelineFn.self)
        self.verifyProfileFn = unsafeBitCast(vpSym, to: VerifyProfileFn.self)
        self.benchTimelineFn = unsafeBitCast(btSym, to: BenchFn.self)
        self.benchProfileFn = unsafeBitCast(bpSym, to: BenchFn.self)
        self.benchUntypedFn = unsafeBitCast(buSym, to: BenchFn.self)
        self.decodeOnceFn = unsafeBitCast(doSym, to: DecodeOnceFn.self)
        self.profileLoopFn = unsafeBitCast(plSym, to: ProfileLoopFn.self)
    }

    @available(iOS 27, macOS 27, *)
    static func load(explicitPath: String? = nil) -> Result<NewCodableDynamicEngine, NSError> {
        var candidates: [String] = []
        if let explicitPath {
            candidates.append(explicitPath)
        }
        if let fwDir = Bundle.main.privateFrameworksPath {
            candidates.append("\(fwDir)/PetrelNewCodableEngine.framework/PetrelNewCodableEngine")
            candidates.append("\(fwDir)/PetrelNewCodableEngine.framework/Versions/A/PetrelNewCodableEngine")
        }
        let execDir = URL(fileURLWithPath: CommandLine.arguments[0]).deletingLastPathComponent().path
        candidates.append("\(execDir)/Frameworks/PetrelNewCodableEngine.framework/PetrelNewCodableEngine")
        candidates.append("\(execDir)/PetrelNewCodableEngine.framework/PetrelNewCodableEngine")
        candidates.append("\(execDir)/PetrelNewCodableEngine.framework/Versions/A/PetrelNewCodableEngine")
        candidates.append("@rpath/PetrelNewCodableEngine.framework/PetrelNewCodableEngine")

        var lastError = "No framework candidate found"
        let clock = ContinuousClock()
        for path in candidates {
            let start = clock.now
            if let h = dlopen(path, RTLD_NOW | RTLD_LOCAL) {
                let elapsed = clock.now - start
                let ms = Double(elapsed.components.seconds) * 1000.0 + Double(elapsed.components.attoseconds) / 1e15
                if let engine = NewCodableDynamicEngine(handle: h, path: path, loadDurationMs: ms) {
                    return .success(engine)
                }
                lastError = "Loaded \(path) but missing expected petrel_nc_* ABI symbols"
            } else if let cErr = dlerror() {
                lastError = String(cString: cErr)
            }
        }
        return .failure(NSError(domain: "PetrelSerializationBackend", code: 1, userInfo: [
            NSLocalizedDescriptionKey: "Failed to load PetrelNewCodableEngine.framework: \(lastError)",
        ]))
    }

    func verifyTimeline(json: Data, petrelEncoded: Data) throws -> (HostTimelineVerification, Data) {
        var payloadPtr: UnsafeMutablePointer<UInt8>?
        var payloadLen = 0
        var encodedPtr: UnsafeMutablePointer<UInt8>?
        var encodedLen = 0

        let rc = json.withUnsafeBytes { jBuf in
            petrelEncoded.withUnsafeBytes { pBuf in
                verifyTimelineFn(
                    jBuf.bindMemory(to: UInt8.self).baseAddress!,
                    jBuf.count,
                    pBuf.bindMemory(to: UInt8.self).baseAddress!,
                    pBuf.count,
                    &payloadPtr, &payloadLen,
                    &encodedPtr, &encodedLen
                )
            }
        }
        defer {
            freeBufferFn(payloadPtr)
            freeBufferFn(encodedPtr)
        }
        guard rc == 0, let payloadPtr, let encodedPtr else {
            throw NSError(domain: "PetrelNewCodableEngine", code: Int(rc), userInfo: [
                NSLocalizedDescriptionKey: "petrel_nc_verify_timeline failed with code \(rc)",
            ])
        }
        let payloadData = Data(bytes: payloadPtr, count: payloadLen)
        let encodedData = Data(bytes: encodedPtr, count: encodedLen)
        let decoded = try JSONDecoder().decode(HostTimelineVerification.self, from: payloadData)
        return (decoded, encodedData)
    }

    func verifyProfile(json: Data) throws -> (HostProfileVerification, Data) {
        var payloadPtr: UnsafeMutablePointer<UInt8>?
        var payloadLen = 0
        var encodedPtr: UnsafeMutablePointer<UInt8>?
        var encodedLen = 0

        let rc = json.withUnsafeBytes { jBuf in
            verifyProfileFn(
                jBuf.bindMemory(to: UInt8.self).baseAddress!,
                jBuf.count,
                &payloadPtr, &payloadLen,
                &encodedPtr, &encodedLen
            )
        }
        defer {
            freeBufferFn(payloadPtr)
            freeBufferFn(encodedPtr)
        }
        guard rc == 0, let payloadPtr, let encodedPtr else {
            throw NSError(domain: "PetrelNewCodableEngine", code: Int(rc), userInfo: [
                NSLocalizedDescriptionKey: "petrel_nc_verify_profile failed with code \(rc)",
            ])
        }
        let payloadData = Data(bytes: payloadPtr, count: payloadLen)
        let encodedData = Data(bytes: encodedPtr, count: encodedLen)
        let decoded = try JSONDecoder().decode(HostProfileVerification.self, from: payloadData)
        return (decoded, encodedData)
    }

    func benchTimeline(json: Data, samples: Int, targetMs: Int) throws -> HostPairResult {
        var outPtr: UnsafeMutablePointer<UInt8>?
        var outLen = 0
        let rc = json.withUnsafeBytes { jBuf in
            benchTimelineFn(
                jBuf.bindMemory(to: UInt8.self).baseAddress!,
                jBuf.count,
                Int32(samples),
                Int32(targetMs),
                &outPtr, &outLen
            )
        }
        defer { freeBufferFn(outPtr) }
        guard rc == 0, let outPtr else {
            throw NSError(domain: "PetrelNewCodableEngine", code: Int(rc), userInfo: [
                NSLocalizedDescriptionKey: "petrel_nc_bench_timeline failed with code \(rc)",
            ])
        }
        return try JSONDecoder().decode(HostPairResult.self, from: Data(bytes: outPtr, count: outLen))
    }

    func benchProfile(json: Data, samples: Int, targetMs: Int) throws -> HostPairResult {
        var outPtr: UnsafeMutablePointer<UInt8>?
        var outLen = 0
        let rc = json.withUnsafeBytes { jBuf in
            benchProfileFn(
                jBuf.bindMemory(to: UInt8.self).baseAddress!,
                jBuf.count,
                Int32(samples),
                Int32(targetMs),
                &outPtr, &outLen
            )
        }
        defer { freeBufferFn(outPtr) }
        guard rc == 0, let outPtr else {
            throw NSError(domain: "PetrelNewCodableEngine", code: Int(rc), userInfo: [
                NSLocalizedDescriptionKey: "petrel_nc_bench_profile failed with code \(rc)",
            ])
        }
        return try JSONDecoder().decode(HostPairResult.self, from: Data(bytes: outPtr, count: outLen))
    }

    func benchUntyped(json: Data, samples: Int, targetMs: Int) throws -> HostMeasurement {
        var outPtr: UnsafeMutablePointer<UInt8>?
        var outLen = 0
        let rc = json.withUnsafeBytes { jBuf in
            benchUntypedFn(
                jBuf.bindMemory(to: UInt8.self).baseAddress!,
                jBuf.count,
                Int32(samples),
                Int32(targetMs),
                &outPtr, &outLen
            )
        }
        defer { freeBufferFn(outPtr) }
        guard rc == 0, let outPtr else {
            throw NSError(domain: "PetrelNewCodableEngine", code: Int(rc), userInfo: [
                NSLocalizedDescriptionKey: "petrel_nc_bench_untyped failed with code \(rc)",
            ])
        }
        return try JSONDecoder().decode(HostMeasurement.self, from: Data(bytes: outPtr, count: outLen))
    }

    @discardableResult
    func decodeTimelineOnce(json: Data) -> Int32 {
        json.withUnsafeBytes { jBuf in
            decodeOnceFn(jBuf.bindMemory(to: UInt8.self).baseAddress!, jBuf.count)
        }
    }

    func profileLoop(opKind: Int32, json: Data, durationMs: Int32) -> Int64 {
        json.withUnsafeBytes { jBuf in
            profileLoopFn(opKind, jBuf.bindMemory(to: UInt8.self).baseAddress!, jBuf.count, durationMs)
        }
    }
}

// MARK: - Availability-Gated Backend Resolution (Fallback Compatibility)

enum SerializationBackend: Sendable {
    case newCodable(NewCodableDynamicEngine)
    case foundationFallback(reason: String)

    var description: String {
        switch self {
        case let .newCodable(engine):
            return "NewCodable (dlopen ABI v\(engine.abiVersion), loaded in \(String(format: "%.2f", engine.loadDurationMs)) ms)"
        case let .foundationFallback(reason):
            return "Foundation Codable fallback (\(reason))"
        }
    }

    /// Resolves the active serialization backend with full fallback compatibility
    /// for iOS 18–26 and macOS 15–26.
    static func resolve(forceFallback: Bool = false, explicitEnginePath: String? = nil) -> SerializationBackend {
        if forceFallback {
            return .foundationFallback(reason: "forced fallback mode (--force-fallback)")
        }
        if #available(iOS 27, macOS 27, *) {
            switch NewCodableDynamicEngine.load(explicitPath: explicitEnginePath) {
            case let .success(engine):
                return .newCodable(engine)
            case let .failure(err):
                return .foundationFallback(reason: err.localizedDescription)
            }
        } else {
            return .foundationFallback(reason: "OS < 27 runtime — Foundation JSONDecoder/JSONEncoder active")
        }
    }
}

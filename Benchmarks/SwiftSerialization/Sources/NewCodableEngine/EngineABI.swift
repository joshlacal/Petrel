import DarwinMallocCount
import Foundation
import SIMDSerialization
import Petrel
import PetrelCore
import PetrelNewCodableModels

#if canImport(Darwin)
import Darwin
import os
#elseif canImport(Glibc)
import Glibc
#endif

// MARK: - Timing & Allocation Helpers

@inline(never)
public func engineBlackHole<T>(_ value: T) {
    withExtendedLifetime(value) {}
}

public struct EngineMeasurement: Codable, Sendable {
    public var meanNs: Double
    public var opsPerSec: Double
    public var medianNs: Double
    public var minNs: Double
    public var p95Ns: Double
    public var samples: Int
    public var itersPerSample: Int
    public var allocations: Int?
    public var allocatedBytes: Int?

    public init(
        meanNs: Double,
        opsPerSec: Double? = nil,
        medianNs: Double,
        minNs: Double,
        p95Ns: Double,
        samples: Int = 15,
        itersPerSample: Int,
        allocations: Int?,
        allocatedBytes: Int?
    ) {
        self.meanNs = meanNs
        self.opsPerSec = opsPerSec ?? (meanNs > 0 ? 1e9 / meanNs : 0)
        self.medianNs = medianNs
        self.minNs = minNs
        self.p95Ns = p95Ns
        self.samples = samples
        self.itersPerSample = itersPerSample
        self.allocations = allocations
        self.allocatedBytes = allocatedBytes
    }

    public var meanUs: Double { meanNs / 1_000.0 }
    public var p50Us: Double { medianNs / 1_000.0 }
    public var p95Us: Double { p95Ns / 1_000.0 }
    public var minUs: Double { minNs / 1_000.0 }
}

public struct EnginePairResult: Codable, Sendable {
    public var decode: EngineMeasurement
    public var encode: EngineMeasurement
    public var encodedBytes: Int
}

public struct TimelineVerificationPayload: Codable, Sendable {
    public var itemCount: Int
    public var summary: [String]
    public var unknowns: [String: Int]
    public var encodedBytes: Int
    public var petrelRoundTripOK: Bool
}

public struct ProfileVerificationPayload: Codable, Sendable {
    public var handle: String
    public var did: String
    public var followersCount: Int?
    public var postsCount: Int?
    public var description: String?
    public var encodedBytes: Int
}

/// Optional Linux LD_PRELOAD shim (`Tools/malloc_count.c`).
private let linuxMallocCount: (@convention(c) () -> UInt64)? = {
    #if os(Linux)
    guard let handle = dlopen(nil, RTLD_NOW), let sym = dlsym(handle, "malloc_count_get") else { return nil }
    return unsafeBitCast(sym, to: (@convention(c) () -> UInt64).self)
    #else
    return nil
    #endif
}()

#if canImport(os)
private let signposter = OSSignposter(subsystem: "blue.catbird.SerializationBench", category: "NewCodableEngine")
#endif

public func engineMeasure(
    label: StaticString,
    samples: Int,
    targetSampleMs: Int,
    _ body: () throws -> Void
) rethrows -> EngineMeasurement {
    let clock = ContinuousClock()

    // Warm up for ~100 ms.
    let warmEnd = clock.now.advanced(by: .milliseconds(100))
    var warmIters = 0
    while clock.now < warmEnd {
        try body()
        warmIters += 1
    }
    let perOp = 0.1 / Double(max(warmIters, 1))
    let targetSec = Double(targetSampleMs) / 1000.0
    let iters = max(1, Int(targetSec / perOp))

    var perOpNs: [Double] = []
    perOpNs.reserveCapacity(samples)
    var totalElapsedNs: Double = 0

    #if canImport(os)
    let state = signposter.beginInterval(label)
    #endif
    for _ in 0 ..< samples {
        let start = clock.now
        for _ in 0 ..< iters {
            try body()
        }
        let elapsed = clock.now - start
        let ns = Double(elapsed.components.seconds) * 1e9 + Double(elapsed.components.attoseconds) / 1e9
        totalElapsedNs += ns
        perOpNs.append(ns / Double(iters))
    }
    #if canImport(os)
    signposter.endInterval(label, state)
    #endif

    let meanNs = totalElapsedNs / Double(max(samples * iters, 1))
    let opsPerSec = meanNs > 0 ? 1e9 / meanNs : 0

    perOpNs.sort()
    let median = perOpNs[perOpNs.count / 2]
    let minVal = perOpNs[0]
    let p95Index = min(perOpNs.count - 1, Int(Double(perOpNs.count - 1) * 0.95))
    let p95 = perOpNs[p95Index]

    var allocations: Int?
    var allocatedBytes: Int?
    let allocRuns: UInt64 = meanNs > 5_000_000 ? 3 : 20

    if darwin_malloc_count_supported() {
        var totalAllocs: UInt64 = 0
        var totalBytes: UInt64 = 0
        darwin_malloc_count_begin()
        for _ in 0 ..< allocRuns {
            try body()
        }
        darwin_malloc_count_end(&totalAllocs, &totalBytes)
        allocations = Int(totalAllocs / allocRuns)
        allocatedBytes = Int(totalBytes / allocRuns)
    } else if let linuxMallocCount {
        let before = linuxMallocCount()
        for _ in 0 ..< allocRuns {
            try body()
        }
        allocations = Int((linuxMallocCount() - before) / allocRuns)
    }

    return EngineMeasurement(
        meanNs: meanNs,
        opsPerSec: opsPerSec,
        medianNs: median,
        minNs: minVal,
        p95Ns: p95,
        samples: samples,
        itersPerSample: iters,
        allocations: allocations,
        allocatedBytes: allocatedBytes
    )
}

public func engineMeasureAsync(
    label: StaticString,
    samples: Int,
    targetSampleMs: Int,
    _ body: @Sendable () async throws -> Void
) async rethrows -> EngineMeasurement {
    let clock = ContinuousClock()

    // Warm up for at least 1 op / ~100 ms.
    let warmEnd = clock.now.advanced(by: .milliseconds(100))
    var warmIters = 0
    repeat {
        try await body()
        warmIters += 1
    } while clock.now < warmEnd
    let perOp = 0.1 / Double(max(warmIters, 1))
    let targetSec = Double(targetSampleMs) / 1000.0
    let iters = max(1, Int(targetSec / perOp))

    var perOpNs: [Double] = []
    perOpNs.reserveCapacity(samples)
    var totalElapsedNs: Double = 0

    #if canImport(os)
    let state = signposter.beginInterval(label)
    #endif
    for _ in 0 ..< samples {
        let start = clock.now
        for _ in 0 ..< iters {
            try await body()
        }
        let elapsed = clock.now - start
        let ns = Double(elapsed.components.seconds) * 1e9 + Double(elapsed.components.attoseconds) / 1e9
        totalElapsedNs += ns
        perOpNs.append(ns / Double(iters))
    }
    #if canImport(os)
    signposter.endInterval(label, state)
    #endif

    let meanNs = totalElapsedNs / Double(max(samples * iters, 1))
    let opsPerSec = meanNs > 0 ? 1e9 / meanNs : 0

    perOpNs.sort()
    let median = perOpNs[perOpNs.count / 2]
    let minVal = perOpNs[0]
    let p95Index = min(perOpNs.count - 1, Int(Double(perOpNs.count - 1) * 0.95))
    let p95 = perOpNs[p95Index]

    var allocations: Int?
    var allocatedBytes: Int?
    let allocRuns: UInt64 = meanNs > 5_000_000 ? 3 : 10
    if darwin_malloc_count_supported() {
        var totalAllocs: UInt64 = 0
        var totalBytes: UInt64 = 0
        darwin_malloc_count_begin()
        for _ in 0 ..< allocRuns {
            try await body()
        }
        darwin_malloc_count_end(&totalAllocs, &totalBytes)
        allocations = Int(totalAllocs / allocRuns)
        allocatedBytes = Int(totalBytes / allocRuns)
    }

    return EngineMeasurement(
        meanNs: meanNs,
        opsPerSec: opsPerSec,
        medianNs: median,
        minNs: minVal,
        p95Ns: p95,
        samples: samples,
        itersPerSample: iters,
        allocations: allocations,
        allocatedBytes: allocatedBytes
    )
}

// MARK: - Summaries & Unknown Counters

public func newTimelineSummary(_ out: NGetTimelineOutput) -> [String] {
    out.feed.map { item in
        var text = ""
        if case let .post(post) = item.post.record { text = post.text }
        return "\(item.post.uri.uriString())|\(item.post.author.handle.description)|\(item.post.likeCount ?? -1)|\(text)"
    }
}

public func countUnknowns(_ out: NGetTimelineOutput) -> [String: Int] {
    var counts: [String: Int] = [:]
    func record(_ r: NRecordValue) { if case let .unknown(t, _) = r { counts[t, default: 0] += 1 } }
    func embed(_ e: NEmbedView?) {
        guard let e else { return }
        switch e {
        case let .recordView(rv): recordView(rv)
        case let .recordWithMediaView(rwm): recordView(rwm.record)
        case let .unknown(t, _): counts[t, default: 0] += 1
        default: break
        }
    }
    func recordView(_ rv: NRecordView) {
        switch rv.record {
        case let .viewRecord(vr):
            record(vr.value)
            vr.embeds?.forEach { embed($0) }
        case let .unknown(t, _): counts[t, default: 0] += 1
        default: break
        }
    }
    func post(_ p: NPostView) {
        record(p.record)
        embed(p.embed)
        if let tg = p.threadgate?.record { record(tg) }
        if let s = p.author.status { record(s.record) }
    }
    for item in out.feed {
        post(item.post)
        if let reply = item.reply {
            for r in [reply.root, reply.parent] { if case let .postView(p) = r { post(p) } }
        }
    }
    return counts
}

// MARK: - C ABI Buffer Helpers

private func writeHeapBuffer(
    _ data: Data,
    outPtr: UnsafeMutablePointer<UnsafeMutablePointer<UInt8>?>,
    outLen: UnsafeMutablePointer<Int>
) {
    let count = data.count
    let buf = UnsafeMutablePointer<UInt8>.allocate(capacity: max(count, 1))
    if count > 0 {
        data.copyBytes(to: buf, count: count)
    }
    outPtr.pointee = buf
    outLen.pointee = count
}

// MARK: - C ABI Entry Points (for dlopen from OS 18/15+ fallback-compatible hosts)

@_cdecl("petrel_nc_abi_version")
public func petrel_nc_abi_version() -> Int32 {
    1
}

@_cdecl("petrel_nc_free_buffer")
public func petrel_nc_free_buffer(_ ptr: UnsafeMutableRawPointer?) {
    ptr?.deallocate()
}

@_cdecl("petrel_nc_verify_timeline")
public func petrel_nc_verify_timeline(
    _ jsonPtr: UnsafePointer<UInt8>,
    _ jsonLen: Int,
    _ petrelEncodedPtr: UnsafePointer<UInt8>,
    _ petrelEncodedLen: Int,
    _ outPayloadPtr: UnsafeMutablePointer<UnsafeMutablePointer<UInt8>?>,
    _ outPayloadLen: UnsafeMutablePointer<Int>,
    _ outEncodedPtr: UnsafeMutablePointer<UnsafeMutablePointer<UInt8>?>,
    _ outEncodedLen: UnsafeMutablePointer<Int>
) -> Int32 {
    do {
        let data = Data(bytes: jsonPtr, count: jsonLen)
        let petrelEncoded = Data(bytes: petrelEncodedPtr, count: petrelEncodedLen)

        let decoded = try NewJSONDecoder().decode(NGetTimelineOutput.self, fromData: data)
        let summary = newTimelineSummary(decoded)
        let newEncoded = try NewJSONEncoder().encodeToData(decoded)
        let fromPetrel = try NewJSONDecoder().decode(NGetTimelineOutput.self, fromData: petrelEncoded)
        let roundTripOK = newTimelineSummary(fromPetrel) == summary

        let payload = TimelineVerificationPayload(
            itemCount: decoded.feed.count,
            summary: summary,
            unknowns: countUnknowns(decoded),
            encodedBytes: newEncoded.count,
            petrelRoundTripOK: roundTripOK
        )
        let payloadData = try JSONEncoder().encode(payload)
        writeHeapBuffer(payloadData, outPtr: outPayloadPtr, outLen: outPayloadLen)
        writeHeapBuffer(newEncoded, outPtr: outEncodedPtr, outLen: outEncodedLen)
        return 0
    } catch {
        return -1
    }
}

@_cdecl("petrel_nc_verify_profile")
public func petrel_nc_verify_profile(
    _ jsonPtr: UnsafePointer<UInt8>,
    _ jsonLen: Int,
    _ outPayloadPtr: UnsafeMutablePointer<UnsafeMutablePointer<UInt8>?>,
    _ outPayloadLen: UnsafeMutablePointer<Int>,
    _ outEncodedPtr: UnsafeMutablePointer<UnsafeMutablePointer<UInt8>?>,
    _ outEncodedLen: UnsafeMutablePointer<Int>
) -> Int32 {
    do {
        let data = Data(bytes: jsonPtr, count: jsonLen)
        let decoded = try NewJSONDecoder().decode(NProfileViewDetailed.self, fromData: data)
        let newEncoded = try NewJSONEncoder().encodeToData(decoded)
        let payload = ProfileVerificationPayload(
            handle: decoded.handle.description,
            did: decoded.did.didString(),
            followersCount: decoded.followersCount,
            postsCount: decoded.postsCount,
            description: decoded.description,
            encodedBytes: newEncoded.count
        )
        let payloadData = try JSONEncoder().encode(payload)
        writeHeapBuffer(payloadData, outPtr: outPayloadPtr, outLen: outPayloadLen)
        writeHeapBuffer(newEncoded, outPtr: outEncodedPtr, outLen: outEncodedLen)
        return 0
    } catch {
        return -1
    }
}

@_cdecl("petrel_nc_bench_timeline")
public func petrel_nc_bench_timeline(
    _ jsonPtr: UnsafePointer<UInt8>,
    _ jsonLen: Int,
    _ samples: Int32,
    _ targetMs: Int32,
    _ outJsonPtr: UnsafeMutablePointer<UnsafeMutablePointer<UInt8>?>,
    _ outJsonLen: UnsafeMutablePointer<Int>
) -> Int32 {
    do {
        let data = Data(bytes: jsonPtr, count: jsonLen)
        let decoded = try NewJSONDecoder().decode(NGetTimelineOutput.self, fromData: data)
        let encoded = try NewJSONEncoder().encodeToData(decoded)

        let decodeM = try engineMeasure(label: "NewCodable.decode.timeline", samples: Int(samples), targetSampleMs: Int(targetMs)) {
            engineBlackHole(try NewJSONDecoder().decode(NGetTimelineOutput.self, fromData: data))
        }
        let encodeM = try engineMeasure(label: "NewCodable.encode.timeline", samples: Int(samples), targetSampleMs: Int(targetMs)) {
            engineBlackHole(try NewJSONEncoder().encodeToData(decoded))
        }

        let result = EnginePairResult(decode: decodeM, encode: encodeM, encodedBytes: encoded.count)
        let resultData = try JSONEncoder().encode(result)
        writeHeapBuffer(resultData, outPtr: outJsonPtr, outLen: outJsonLen)
        return 0
    } catch {
        return -1
    }
}

@_cdecl("petrel_nc_bench_profile")
public func petrel_nc_bench_profile(
    _ jsonPtr: UnsafePointer<UInt8>,
    _ jsonLen: Int,
    _ samples: Int32,
    _ targetMs: Int32,
    _ outJsonPtr: UnsafeMutablePointer<UnsafeMutablePointer<UInt8>?>,
    _ outJsonLen: UnsafeMutablePointer<Int>
) -> Int32 {
    do {
        let data = Data(bytes: jsonPtr, count: jsonLen)
        let decoded = try NewJSONDecoder().decode(NProfileViewDetailed.self, fromData: data)
        let encoded = try NewJSONEncoder().encodeToData(decoded)

        let decodeM = try engineMeasure(label: "NewCodable.decode.profile", samples: Int(samples), targetSampleMs: Int(targetMs)) {
            engineBlackHole(try NewJSONDecoder().decode(NProfileViewDetailed.self, fromData: data))
        }
        let encodeM = try engineMeasure(label: "NewCodable.encode.profile", samples: Int(samples), targetSampleMs: Int(targetMs)) {
            engineBlackHole(try NewJSONEncoder().encodeToData(decoded))
        }

        let result = EnginePairResult(decode: decodeM, encode: encodeM, encodedBytes: encoded.count)
        let resultData = try JSONEncoder().encode(result)
        writeHeapBuffer(resultData, outPtr: outJsonPtr, outLen: outJsonLen)
        return 0
    } catch {
        return -1
    }
}

@_cdecl("petrel_nc_bench_untyped")
public func petrel_nc_bench_untyped(
    _ jsonPtr: UnsafePointer<UInt8>,
    _ jsonLen: Int,
    _ samples: Int32,
    _ targetMs: Int32,
    _ outJsonPtr: UnsafeMutablePointer<UnsafeMutablePointer<UInt8>?>,
    _ outJsonLen: UnsafeMutablePointer<Int>
) -> Int32 {
    do {
        let data = Data(bytes: jsonPtr, count: jsonLen)
        let parseM = try engineMeasure(label: "NewCodable.parse.untyped", samples: Int(samples), targetSampleMs: Int(targetMs)) {
            engineBlackHole(try NewJSONDecoder().decode(JSONPrimitive.self, fromData: data))
        }
        let resultData = try JSONEncoder().encode(parseM)
        writeHeapBuffer(resultData, outPtr: outJsonPtr, outLen: outJsonLen)
        return 0
    } catch {
        return -1
    }
}

/// Single decode call across the C ABI boundary so the OS 18/15 host can measure
/// exact per-call bridge dispatch overhead (zero copy of input via bytesNoCopy).
@_cdecl("petrel_nc_decode_timeline_once")
public func petrel_nc_decode_timeline_once(
    _ jsonPtr: UnsafePointer<UInt8>,
    _ jsonLen: Int
) -> Int32 {
    do {
        let data = Data(bytesNoCopy: UnsafeMutableRawPointer(mutating: jsonPtr), count: jsonLen, deallocator: .none)
        let decoded = try NewJSONDecoder().decode(NGetTimelineOutput.self, fromData: data)
        engineBlackHole(decoded)
        return Int32(decoded.feed.count)
    } catch {
        return -1
    }
}

/// Focused tight loop for Instruments Time Profiler / Allocations capture.
/// opKind: 0 = timeline decode, 1 = timeline encode, 2 = profile decode, 3 = profile encode, 4 = untyped parse
@_cdecl("petrel_nc_profile_loop")
public func petrel_nc_profile_loop(
    _ opKind: Int32,
    _ jsonPtr: UnsafePointer<UInt8>,
    _ jsonLen: Int,
    _ durationMs: Int32
) -> Int64 {
    do {
        let data = Data(bytes: jsonPtr, count: jsonLen)
        let clock = ContinuousClock()
        let end = clock.now.advanced(by: .milliseconds(Int(durationMs)))
        var count: Int64 = 0

        switch opKind {
        case 0:
            while clock.now < end {
                engineBlackHole(try NewJSONDecoder().decode(NGetTimelineOutput.self, fromData: data))
                count += 1
            }
        case 1:
            let decoded = try NewJSONDecoder().decode(NGetTimelineOutput.self, fromData: data)
            while clock.now < end {
                engineBlackHole(try NewJSONEncoder().encodeToData(decoded))
                count += 1
            }
        case 2:
            while clock.now < end {
                engineBlackHole(try NewJSONDecoder().decode(NProfileViewDetailed.self, fromData: data))
                count += 1
            }
        case 3:
            let decoded = try NewJSONDecoder().decode(NProfileViewDetailed.self, fromData: data)
            while clock.now < end {
                engineBlackHole(try NewJSONEncoder().encodeToData(decoded))
                count += 1
            }
        case 4:
            while clock.now < end {
                engineBlackHole(try NewJSONDecoder().decode(JSONPrimitive.self, fromData: data))
                count += 1
            }
        default:
            return -2
        }
        return count
    } catch {
        return -1
    }
}

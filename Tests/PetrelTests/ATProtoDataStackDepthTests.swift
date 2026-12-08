#if canImport(Darwin)
import Darwin
#endif
import Foundation
@testable import Petrel
import PetrelCore
import Testing

/// Regression suite for `ATProtoData` and `ATProtocolUnknown` stack-depth safety
/// and iterative-parser parity across NewCodable and Foundation backends.
@Suite("ATProtoData stack depth and iterative parity")
struct ATProtoDataStackDepthTests {
    private static let validCID = "bafyreidh754j3y7isnikzv2itrkywmhrfqcx646hl6w5r62wqecioychoi"

    private static func nestedArrays(_ depth: Int, leaf: String = "1") -> Data {
        Data((String(repeating: "[", count: depth) + leaf + String(repeating: "]", count: depth)).utf8)
    }

    private static func nestedObjects(_ depth: Int, leaf: String = "1") -> Data {
        Data((String(repeating: #"{"a":"#, count: depth) + leaf + String(repeating: "}", count: depth)).utf8)
    }

    private static func interleaved(_ depth: Int, leaf: String = "1") -> Data {
        var prefix = ""
        var suffix = ""
        for level in 0 ..< depth {
            if level.isMultiple(of: 2) {
                prefix += "["
                suffix = "]" + suffix
            } else {
                prefix += #"{"k":"#
                suffix = "}" + suffix
            }
        }
        return Data((prefix + leaf + suffix).utf8)
    }

    private final class _ThreadResultBox<R>: @unchecked Sendable {
        var result: Result<R, any Error>?
    }

    private static func runOn512KiBThread<R: Sendable>(
        _ body: @escaping @Sendable () throws -> R
    ) throws -> R {
        let box = _ThreadResultBox<R>()
        let done = DispatchSemaphore(value: 0)
        let thread = Thread {
            box.result = Result { try body() }
            done.signal()
        }
        thread.stackSize = 512 * 1024
        thread.start()
        done.wait()
        guard let result = box.result else {
            throw CocoaError(.featureUnsupported)
        }
        return try result.get()
    }

    // MARK: - 512 KiB Secondary Thread Stack Safety

    @Test("Depth-64 ATProtoData and ATProtocolUnknown decode and reject depth-65/10000 on a 512 KiB thread")
    func depth64AndRejectionOn512KiBThread() throws {
        let limit = ATProtoData.maxDecodingDepth
        #expect(limit == 64)

        try Self.runOn512KiBThread {
            let shapes: [(String, Data, Data)] = [
                ("arrays", Self.nestedArrays(limit), Self.nestedArrays(limit + 1)),
                ("objects", Self.nestedObjects(limit), Self.nestedObjects(limit + 1)),
                ("interleaved", Self.interleaved(limit), Self.interleaved(limit + 1)),
                ("empty-arrays", Self.nestedArrays(limit, leaf: ""), Self.nestedArrays(limit + 1, leaf: "")),
                ("empty-objects", Self.nestedObjects(limit - 1, leaf: "{}"), Self.nestedObjects(limit, leaf: "{}")),
            ]

            for (label, okData, tooDeepData) in shapes {
                let ncData = try Differential.decodeNewCodable(ATProtoData.self, okData)
                let fdData = try Differential.decodeFoundation(ATProtoData.self, okData)
                #expect(ncData == fdData, "\(label) depth \(limit): NewCodable != Foundation")

                // Re-encoding depth-64 ATProtoData also fits inside 512 KiB.
                let ncEncoded = try Differential.encodeNewCodable(ncData)
                let fdEncoded = try Differential.encodeFoundation(fdData)
                #expect(try Differential.decodeNewCodable(ATProtoData.self, ncEncoded) == ncData, "\(label) NC round-trip")
                #expect(try Differential.decodeFoundation(ATProtoData.self, fdEncoded) == fdData, "\(label) Foundation round-trip")

                // ATProtocolUnknown eager and lazy + toData() on 512 KiB stack.
                let ncUnknown = try Differential.decodeNewCodable(ATProtocolUnknown.self, okData)
                let fdUnknown = try Differential.decodeFoundation(ATProtocolUnknown.self, okData)
                #expect(ncUnknown == fdUnknown, "\(label) eager ATProtocolUnknown parity")
                let ncLazy = try Differential.lazy { try Differential.decodeNewCodable(ATProtocolUnknown.self, okData) }
                #expect(try ncLazy.toData() == ncData, "\(label) lazy ATProtocolUnknown toData()")

                // Depth limit + 1 rejects cleanly on both backends.
                #expect(throws: (any Error).self, "\(label) NewCodable depth \(limit + 1)") {
                    _ = try Differential.decodeNewCodable(ATProtoData.self, tooDeepData)
                }
                #expect(throws: (any Error).self, "\(label) Foundation depth \(limit + 1)") {
                    _ = try Differential.decodeFoundation(ATProtoData.self, tooDeepData)
                }
                #expect(throws: (any Error).self, "\(label) NewCodable ATProtocolUnknown depth \(limit + 1)") {
                    _ = try Differential.decodeNewCodable(ATProtocolUnknown.self, tooDeepData)
                }
            }

            // Depth-64 extraFields inside a typed Lexicon record on a 512 KiB stack.
            let deepExtraOK = Data(
                (#"{"$type":"app.bsky.feed.post","text":"deep","createdAt":"2026-04-01T00:00:00Z","x":"#
                    + String(decoding: Self.nestedObjects(limit), as: UTF8.self) + "}").utf8
            )
            let ncPost = try Differential.decodeNewCodable(AppBskyFeedPost.self, deepExtraOK)
            let fdPost = try Differential.decodeFoundation(AppBskyFeedPost.self, deepExtraOK)
            #expect(ncPost == fdPost)

            // Pathological 10,000-level nesting rejects without overflowing 512 KiB.
            let pathologicalArrays = Self.nestedArrays(10_000)
            let pathologicalObjects = Self.nestedObjects(10_000)
            #expect(throws: (any Error).self) {
                _ = try Differential.decodeNewCodable(ATProtoData.self, pathologicalArrays)
            }
            #expect(throws: (any Error).self) {
                _ = try Differential.decodeNewCodable(ATProtoData.self, pathologicalObjects)
            }
            #expect(throws: (any Error).self) {
                _ = try Differential.decodeFoundation(ATProtoData.self, pathologicalArrays)
            }
            #expect(throws: (any Error).self) {
                _ = try Differential.decodeFoundation(ATProtoData.self, pathologicalObjects)
            }
        }
    }

    // MARK: - Iterative Parser Parity (depth >= 4)

    @Test("Iterative NewCodable ATProtoData path matches Foundation across all JSON/ATProto constructs")
    func iterativePathRichPayloadParity() throws {
        // Nested 5 containers deep so the inner object runs strictly through the
        // explicit-stack iterative parser (switch depth is 4).
        let innerPayload = #"""
        {
          "nullVal": null,
          "boolT": true,
          "boolF": false,
          "zero": 0,
          "negZero": -0,
          "intPos": 42,
          "intNeg": -42,
          "int64High": 9007199254740993,
          "int64Low": -9007199254740993,
          "intMax": 9223372036854775807,
          "intMin": -9223372036854775808,
          "exactFloat": 1.0,
          "exactExp": 2e2,
          "fracFloat": 1.5,
          "negExpFloat": -3.25e-1,
          "emptyStr": "",
          "escapes": "\"\\\/\b\f\n\r\t\u0041\u0000\uD83D\uDE80",
          "utf8": "日本語 العربية 🚀",
          "key\nwith\t\"escapes\"": "ok",
          "dup": 1,
          "dup": 2,
          "link": { "$link": "\#(Self.validCID)" },
          "escapedLink": { "\u0024link": "\#(Self.validCID)" },
          "bytes": { "$bytes": "aGVsbG8" },
          "multiKeyLink": { "$link": "not-a-cid", "other": true },
          "emptyArr": [],
          "emptyObj": {},
          "siblings": [
            1,
            [2, 3, { "nested": [true, false, null] }],
            { "x": [], "y": {} },
            "tail"
          ]
        }
        """#
        let wrapped = Self.nestedObjects(5, leaf: innerPayload)

        let nc = try Differential.decodeNewCodable(ATProtoData.self, wrapped)
        let fd = try Differential.decodeFoundation(ATProtoData.self, wrapped)
        #expect(nc == fd)

        // Spot-check key semantics directly.
        let inner = nc["a"]?["a"]?["a"]?["a"]?["a"]
        #expect(inner?["dup"] == .integer(1))
        #expect(inner?["int64High"] == .integer(9_007_199_254_740_993))
        #expect(inner?["intMax"] == .integer(Int.max))
        #expect(inner?["intMin"] == .integer(Int.min))
        #expect(inner?["exactFloat"] == .integer(1))
        #expect(inner?["exactExp"] == .integer(200))
        #expect(inner?["fracFloat"] == .float(1.5))
        #expect(inner?["escapes"] == .string("\"\\/\u{08}\u{0C}\n\r\tA\u{00}🚀"))
        #expect(inner?["utf8"] == .string("日本語 العربية 🚀"))
        #expect(inner?["key\nwith\t\"escapes\""] == .string("ok"))
        #expect(inner?["link"]?.linkValue?.cid.string == Self.validCID)
        #expect(inner?["escapedLink"]?.linkValue?.cid.string == Self.validCID)
        #expect(inner?["bytes"]?.bytesValue?.data == Data("hello".utf8))
        #expect(inner?["multiKeyLink"] == .object(["$link": .string("not-a-cid"), "other": .bool(true)]))

        // Round-trip via NewCodable encoder.
        let reencoded = try Differential.encodeNewCodable(nc)
        #expect(try Differential.decodeNewCodable(ATProtoData.self, reencoded) == nc)
        #expect(try Differential.decodeFoundation(ATProtoData.self, reencoded) == fd)
    }

    @Test("Iterative NewCodable ATProtoData path rejects invalid inputs with accurate coding paths")
    func iterativePathErrorCasesAndCodingPaths() throws {
        // Strict mode rejects fractional float at depth >= 5, accepts exact integer float.
        let strictFloat = Self.nestedObjects(5, leaf: #"{"f":1.5}"#)
        #expect(throws: DecodingError.self) {
            _ = try ATProtoDecoding.decodeStrict(ATProtoData.self, from: strictFloat)
        }
        let strictExactInt = Self.nestedObjects(5, leaf: #"{"f":2.0}"#)
        let decodedExact = try ATProtoDecoding.decodeStrict(ATProtoData.self, from: strictExactInt)
        #expect(decodedExact["a"]?["a"]?["a"]?["a"]?["a"]?["f"] == .integer(2))

        // Invalid values at depth >= 5 must throw on both backends.
        let invalidLeaves = [
            #"{"n":9223372036854775808}"#,
            #"{"n":-9223372036854775809}"#,
            #"{"l":{"$link":"not-a-cid"}}"#,
            #"{"l":{"$link":123}}"#,
            #"{"b":{"$bytes":"!!!"}}"#,
            #"{"b":{"$bytes":123}}"#,
        ]
        for leaf in invalidLeaves {
            let data = Self.nestedObjects(5, leaf: leaf)
            #expect(throws: (any Error).self, "NewCodable \(leaf)") {
                _ = try Differential.decodeNewCodable(ATProtoData.self, data)
            }
            #expect(throws: (any Error).self, "Foundation \(leaf)") {
                _ = try Differential.decodeFoundation(ATProtoData.self, data)
            }
        }

        // Duplicate keys on NewCodable still decode and validate the dropped later value.
        let dupInvalidSecond = Self.nestedObjects(5, leaf: #"{"k":1,"k":9223372036854775808}"#)
        #expect(throws: (any Error).self, "NewCodable invalid duplicate value") {
            _ = try Differential.decodeNewCodable(ATProtoData.self, dupInvalidSecond)
        }

        // Coding path preserved through the iterative switch boundary.
        let badLink = Data(#"{"p0":{"p1":{"p2":{"p3":{"p4":{"bad":{"$link":"not-a-cid"}}}}}}}"#.utf8)
        do {
            _ = try Differential.decodeNewCodable(ATProtoData.self, badLink)
            Issue.record("Expected invalid $link to throw")
        } catch let DecodingError.dataCorrupted(ctx) {
            #expect(ctx.codingPath.map(\.stringValue) == ["p0", "p1", "p2", "p3", "p4", "bad"])
        } catch {
            Issue.record("Expected DecodingError.dataCorrupted, got \(error)")
        }
    }

    // MARK: - Darwin Stack Watermark Guard

    #if canImport(Darwin)
    @inline(never)
    private static func currentSP() -> UInt {
        var x: UInt64 = 0
        return withUnsafePointer(to: &x) { UInt(bitPattern: $0) }
    }

    @inline(never)
    private static func paintRegion(bottom: UInt, top: UInt) {
        guard top > bottom else { return }
        memset(UnsafeMutableRawPointer(bitPattern: bottom)!, 0xA5, Int(top - bottom))
    }

    @inline(never)
    private static func scanRegion(bottom: UInt, top: UInt) -> UInt {
        guard top > bottom else { return top }
        let ptr = UnsafePointer<UInt8>(bitPattern: bottom)!
        let count = Int(top - bottom)
        var i = 0
        while i < count {
            if ptr[i] != 0xA5 {
                return bottom + UInt(i)
            }
            i &+= 1
        }
        return top
    }

    @inline(never)
    private static func runOpaque(_ body: () throws -> Void) throws {
        try body()
    }

    private static func measurePeakStackBytes(
        stackSize: Int = 2 << 20,
        _ body: @escaping @Sendable () throws -> Void
    ) throws -> Int {
        final class Box: @unchecked Sendable {
            var peak: Int = 0
            var error: (any Error)?
        }
        let box = Box()
        let sem = DispatchSemaphore(value: 0)
        let thread = Thread {
            let selfThread = pthread_self()
            let stackTop = UInt(bitPattern: pthread_get_stackaddr_np(selfThread))
            let totalSize = UInt(pthread_get_stacksize_np(selfThread))
            let stackBottom = stackTop - totalSize
            let sp = currentSP()
            let safeBottom = stackBottom + 65_536
            let paintTop = sp - 256
            paintRegion(bottom: safeBottom, top: paintTop)
            do {
                try runOpaque(body)
            } catch {
                box.error = error
            }
            let lowest = scanRegion(bottom: safeBottom, top: paintTop)
            box.peak = Int(sp - lowest)
            sem.signal()
        }
        thread.stackSize = stackSize
        thread.start()
        sem.wait()
        if let err = box.error {
            throw err
        }
        return box.peak
    }

    @Test("Peak stack at depth 64 stays bounded with large margin inside 512 KiB")
    func stackBudgetRegressionGuard() throws {
        let cases: [(name: String, isIterative: Bool, fn: @Sendable (Int) throws -> Void)] = [
            ("NC ATProtoData array", true, { d in _ = try Differential.decodeNewCodable(ATProtoData.self, Self.nestedArrays(d)) }),
            ("NC ATProtoData object", true, { d in _ = try Differential.decodeNewCodable(ATProtoData.self, Self.nestedObjects(d)) }),
            ("NC ATProtocolUnknown(eager) array", true, { d in _ = try Differential.decodeNewCodable(ATProtocolUnknown.self, Self.nestedArrays(d)) }),
            ("NC ATProtocolUnknown(eager) object", true, { d in _ = try Differential.decodeNewCodable(ATProtocolUnknown.self, Self.nestedObjects(d)) }),
            ("NC ATProtocolUnknown(lazy) array", true, { d in _ = try Differential.lazy { try Differential.decodeNewCodable(ATProtocolUnknown.self, Self.nestedArrays(d)) } }),
            ("NC ATProtocolUnknown(lazy) object", true, { d in _ = try Differential.lazy { try Differential.decodeNewCodable(ATProtocolUnknown.self, Self.nestedObjects(d)) } }),
            ("Foundation ATProtoData array", false, { d in _ = try Differential.decodeFoundation(ATProtoData.self, Self.nestedArrays(d)) }),
            ("Foundation ATProtoData object", false, { d in _ = try Differential.decodeFoundation(ATProtoData.self, Self.nestedObjects(d)) }),
        ]

        // Warm up metadata/caches once before measuring so one-time initialization
        // frames do not skew the first measured depth.
        for (_, _, fn) in cases {
            try fn(8)
        }

        let verbose = ProcessInfo.processInfo.environment["PETREL_MEASURE_STACK"] == "1"
        if verbose {
            #if DEBUG
            print("=== STACK WATERMARK (DEBUG AFTER) ===")
            #else
            print("=== STACK WATERMARK (RELEASE AFTER) ===")
            #endif
        }

        for (name, isIterative, fn) in cases {
            let p1 = try Self.measurePeakStackBytes { try fn(1) }
            let p16 = try Self.measurePeakStackBytes { try fn(16) }
            let p48 = try Self.measurePeakStackBytes { try fn(48) }
            let p64 = try Self.measurePeakStackBytes { try fn(64) }
            let slope = Double(p48 - p16) / 32.0

            if verbose {
                let avg = Double(p64 - p1) / 63.0
                print(String(
                    format: "%-36s | d1=%6d B | d16=%7d B | d48=%7d B | d64=%7d B | slope(16..48)=%7.1f B/lvl | avg(1..64)=%7.1f B/lvl",
                    (name as NSString).utf8String!, p1, p16, p48, p64, slope, avg
                ))
            }

            if isIterative {
                // O(1) call stack beyond switch depth 4; peak well under 192 KiB even in Debug.
                #expect(p64 < 192 * 1024, "\(name): depth-64 peak \(p64) B exceeded 192 KiB budget")
                #expect(abs(slope) <= 128.0, "\(name): expected O(1) slope from d=16..48, got \(slope) B/lvl")
            } else {
                // Foundation stays well under half of a 512 KiB stack even in Debug.
                #expect(p64 < 256 * 1024, "\(name): depth-64 peak \(p64) B exceeded 256 KiB budget")
            }
        }
    }
    #endif
}

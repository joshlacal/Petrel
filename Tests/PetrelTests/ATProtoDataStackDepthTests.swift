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
                // An unknown-record slot does not throw past the limit: it degrades to a
                // decoding-failure placeholder so one record cannot fail its enclosing response
                // (see `OverDeepRecordDegradationTests`). Strict decoding still rejects.
                let ncDegraded = try Differential.decodeNewCodable(ATProtocolUnknown.self, tooDeepData)
                #expect(
                    ncDegraded.decodingFailure?.reason == .nestingDepthExceeded,
                    "\(label) NewCodable ATProtocolUnknown depth \(limit + 1)"
                )
                let fdDegraded = try Differential.decodeFoundation(ATProtocolUnknown.self, tooDeepData)
                #expect(ncDegraded == fdDegraded, "\(label) degraded ATProtocolUnknown parity")
                #expect(throws: (any Error).self, "\(label) strict ATProtocolUnknown depth \(limit + 1)") {
                    _ = try Differential.decodeStrictNewCodable(ATProtocolUnknown.self, tooDeepData)
                }
            }

            // Depth-64 extraFields inside a typed Lexicon record on a 512 KiB stack.
            let deepExtraOK = Data(
                (
                    #"{"$type":"app.bsky.feed.post","text":"deep","createdAt":"2026-04-01T00:00:00Z","x":"#
                        + String(decoding: Self.nestedObjects(limit), as: UTF8.self) + "}"
                ).utf8
            )
            let ncPost = try Differential.decodeNewCodable(AppBskyFeedPost.self, deepExtraOK)
            let fdPost = try Differential.decodeFoundation(AppBskyFeedPost.self, deepExtraOK)
            #expect(ncPost == fdPost)

            // Pathological 10,000-level nesting rejects without overflowing 512 KiB.
            let pathologicalArrays = Self.nestedArrays(10000)
            let pathologicalObjects = Self.nestedObjects(10000)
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

        // Coding path preserved at depth 0 and across nested containers (never leaking `$link` child key).
        let badLinkDeep = Data(#"{"p0":{"p1":{"p2":{"p3":{"p4":{"bad":{"$link":"not-a-cid"}}}}}}}"#.utf8)
        do {
            _ = try Differential.decodeNewCodable(ATProtoData.self, badLinkDeep)
            Issue.record("Expected invalid $link to throw")
        } catch let DecodingError.dataCorrupted(ctx) {
            #expect(ctx.codingPath.map(\.stringValue) == ["p0", "p1", "p2", "p3", "p4", "bad"])
        } catch {
            Issue.record("Expected DecodingError.dataCorrupted, got \(error)")
        }

        let badLinkInArray = Data(#"{"arr":[1,{"$link":"not-a-cid"}]}"#.utf8)
        do {
            _ = try Differential.decodeNewCodable(ATProtoData.self, badLinkInArray)
            Issue.record("Expected invalid $link in array to throw")
        } catch let DecodingError.dataCorrupted(ctx) {
            #expect(ctx.codingPath.map(\.stringValue) == ["arr", "1"])
        } catch {
            Issue.record("Expected DecodingError.dataCorrupted, got \(error)")
        }

        let overflowInArray = Data(#"{"a":[10,20,9223372036854775808]}"#.utf8)
        do {
            _ = try Differential.decodeNewCodable(ATProtoData.self, overflowInArray)
            Issue.record("Expected integer overflow in array to throw")
        } catch let DecodingError.dataCorrupted(ctx) {
            #expect(ctx.codingPath.map(\.stringValue) == ["a", "2"])
        } catch {
            Issue.record("Expected DecodingError.dataCorrupted, got \(error)")
        }

        let strictFloatPath = Data(#"{"x":{"f":1.5}}"#.utf8)
        do {
            _ = try ATProtoDecoding.decodeStrict(ATProtoData.self, from: strictFloatPath)
            Issue.record("Expected strict float to throw")
        } catch let DecodingError.dataCorrupted(ctx) {
            #expect(ctx.codingPath.map(\.stringValue) == ["x", "f"])
        } catch {
            Issue.record("Expected DecodingError.dataCorrupted, got \(error)")
        }

        do {
            _ = try Differential.decodeNewCodable(ATProtoData.self, Self.nestedObjects(ATProtoData.maxDecodingDepth + 1))
            Issue.record("Expected depth-65 object to throw")
        } catch let DecodingError.dataCorrupted(ctx) {
            #expect(ctx.codingPath.count == ATProtoData.maxDecodingDepth)
            #expect(ctx.codingPath.allSatisfy { $0.stringValue == "a" })
        } catch {
            Issue.record("Expected DecodingError.dataCorrupted, got \(error)")
        }
    }

    // MARK: - O(n) Wide Container Scaling (Zero CoW Quadratic Blowup)

    private static func wideIntArrayJSON(_ count: Int, wrapDepth: Int) -> Data {
        var s = String(repeating: "[", count: wrapDepth + 1)
        s.reserveCapacity(count * 6 + wrapDepth * 2 + 2)
        for i in 0 ..< count {
            if i > 0 {
                s.append(",")
            }
            s.append(String(i))
        }
        s.append(String(repeating: "]", count: wrapDepth + 1))
        return Data(s.utf8)
    }

    private static func wideObjectJSON(_ count: Int, wrapDepth: Int) -> Data {
        var s = String(repeating: #"{"a":"#, count: wrapDepth) + "{"
        s.reserveCapacity(count * 14 + wrapDepth * 6 + 2)
        for i in 0 ..< count {
            if i > 0 {
                s.append(",")
            }
            s.append("\"k\(i)\":\(i)")
        }
        s.append("}" + String(repeating: "}", count: wrapDepth))
        return Data(s.utf8)
    }

    @Test("Wide arrays (80,000 ints) and wide objects (20,000 keys) decode in O(n) linear time at depth 0 and depth 4")
    func wideContainersScaleLinearly() throws {
        let arrD0Data = Self.wideIntArrayJSON(80000, wrapDepth: 0)
        let arrD4Data = Self.wideIntArrayJSON(80000, wrapDepth: 4)
        let objD0Data = Self.wideObjectJSON(20000, wrapDepth: 0)
        let objD4Data = Self.wideObjectJSON(20000, wrapDepth: 4)

        let t0 = DispatchTime.now().uptimeNanoseconds
        let arrD0 = try Differential.decodeNewCodable(ATProtoData.self, arrD0Data)
        let t1 = DispatchTime.now().uptimeNanoseconds
        let arrD4 = try Differential.decodeNewCodable(ATProtoData.self, arrD4Data)
        let t2 = DispatchTime.now().uptimeNanoseconds
        let objD0 = try Differential.decodeNewCodable(ATProtoData.self, objD0Data)
        let t3 = DispatchTime.now().uptimeNanoseconds
        let objD4 = try Differential.decodeNewCodable(ATProtoData.self, objD4Data)
        let t4 = DispatchTime.now().uptimeNanoseconds

        let arrD0Sec = Double(t1 - t0) / 1_000_000_000.0
        let arrD4Sec = Double(t2 - t1) / 1_000_000_000.0
        let objD0Sec = Double(t3 - t2) / 1_000_000_000.0
        let objD4Sec = Double(t4 - t3) / 1_000_000_000.0

        // Verify exact decoded contents and structural equality between depth 0 and depth 4.
        guard case let .array(a0) = arrD0 else {
            Issue.record("Expected depth-0 array")
            return
        }
        #expect(a0.count == 80000)
        #expect(a0.first == .integer(0))
        #expect(a0[40000] == .integer(40000))
        #expect(a0.last == .integer(79999))

        let unwrappedArrD4 = arrD4[0]?[0]?[0]?[0]
        #expect(unwrappedArrD4 == arrD0)

        guard case let .object(o0) = objD0 else {
            Issue.record("Expected depth-0 object")
            return
        }
        #expect(o0.count == 20000)
        #expect(o0["k0"] == .integer(0))
        #expect(o0["k10000"] == .integer(10000))
        #expect(o0["k19999"] == .integer(19999))

        let unwrappedObjD4 = objD4["a"]?["a"]?["a"]?["a"]
        #expect(unwrappedObjD4 == objD0)

        // Prior quadratic CoW bug took ~13.7 s (80k ints) and ~1.8 s (20k keys) in Debug.
        // O(n) in-place mutation finishes in ~20–35 ms in Debug (generous 1.0 s CI ceiling).
        #expect(arrD0Sec < 1.0, "80k ints depth 0 took \(arrD0Sec)s (expected O(n) < 1.0s)")
        #expect(arrD4Sec < 1.0, "80k ints depth 4 took \(arrD4Sec)s (expected O(n) < 1.0s)")
        #expect(objD0Sec < 1.0, "20k keys depth 0 took \(objD0Sec)s (expected O(n) < 1.0s)")
        #expect(objD4Sec < 1.0, "20k keys depth 4 took \(objD4Sec)s (expected O(n) < 1.0s)")
    }

    // MARK: - Uniform Strict Trailing-Comma Policy Across Depths 0..64

    @Test("ATProtoData and unregistered/lazy ATProtocolUnknown strictly reject trailing commas at every depth 0..64 on NewCodable while Foundation accepts")
    func uniformStrictTrailingCommasAcrossAllDepths() throws {
        // Wrapper depths 0..63 place the trailing-comma container at nesting level 0..63
        // (total container depth 1..64, all legal under `maxDecodingDepth == 64`).
        let wrapperDepths = [0, 1, 2, 3, 4, 5, 16, 63]

        for wrap in wrapperDepths {
            let arrTrailing = Self.nestedArrays(wrap, leaf: "[1,]")
            let arrValid = Self.nestedArrays(wrap, leaf: "[1]")
            let objTrailing = Self.nestedObjects(wrap, leaf: #"{"a":1,}"#)
            let objValid = Self.nestedObjects(wrap, leaf: #"{"a":1}"#)

            // NewCodable ATProtoData strictly rejects trailing commas at every depth.
            #expect(throws: (any Error).self, "NC ATProtoData [1,] at wrap depth \(wrap)") {
                _ = try Differential.decodeNewCodable(ATProtoData.self, arrTrailing)
            }
            #expect(throws: (any Error).self, "NC ATProtoData {\"a\":1,} at wrap depth \(wrap)") {
                _ = try Differential.decodeNewCodable(ATProtoData.self, objTrailing)
            }

            // Foundation fallback accepts single trailing commas at every legal depth 1..64.
            let fdArr = try Differential.decodeFoundation(ATProtoData.self, arrTrailing)
            #expect(try fdArr == (Differential.decodeFoundation(ATProtoData.self, arrValid)), "FD [1,] wrap \(wrap)")
            let fdObj = try Differential.decodeFoundation(ATProtoData.self, objTrailing)
            #expect(try fdObj == (Differential.decodeFoundation(ATProtoData.self, objValid)), "FD {\"a\":1,} wrap \(wrap)")

            // Unregistered/fallback and lazy ATProtocolUnknown uniformly reject on NewCodable
            // at every depth `0..64` (registered `$type` eager typed records remain lenient on
            // the hot path; see `TrailingCommaParityMatrixTests`).
            let unkObjTrailing = wrap == 0
                ? Data(#"{"$type":"com.example.x","a":1,}"#.utf8)
                : Self.nestedObjects(wrap, leaf: #"{"$type":"com.example.x","a":1,}"#)
            for (label, payload) in [("array", arrTrailing), ("object", unkObjTrailing)] {
                #expect(throws: (any Error).self, "NC eager ATProtocolUnknown \(label) wrap \(wrap)") {
                    _ = try Differential.decodeNewCodable(ATProtocolUnknown.self, payload)
                }
                #expect(throws: (any Error).self, "NC lazy ATProtocolUnknown \(label) wrap \(wrap)") {
                    _ = try Differential.lazy { try Differential.decodeNewCodable(ATProtocolUnknown.self, payload) }
                }
                #expect(throws: (any Error).self, "NC strict-lazy ATProtocolUnknown \(label) wrap \(wrap)") {
                    _ = try Differential.lazy { try ATProtoDecoding.decodeStrict(ATProtocolUnknown.self, from: payload) }
                }
                // Foundation fallback accepts them.
                _ = try Differential.decodeFoundation(ATProtocolUnknown.self, payload)
                _ = try Differential.lazy { try Differential.decodeFoundation(ATProtocolUnknown.self, payload) }
            }
        }

        // Outer-level trailing comma on a full depth-64 container: NewCodable rejects, Foundation accepts.
        let depth64OuterArrTrailing = Data((String(repeating: "[", count: 64) + "1" + String(repeating: "]", count: 63) + ",]").utf8)
        let depth64OuterObjTrailing = Data((String(repeating: #"{"a":"#, count: 64) + "1" + String(repeating: "}", count: 63) + ",}").utf8)
        #expect(throws: (any Error).self) {
            _ = try Differential.decodeNewCodable(ATProtoData.self, depth64OuterArrTrailing)
        }
        #expect(throws: (any Error).self) {
            _ = try Differential.decodeNewCodable(ATProtoData.self, depth64OuterObjTrailing)
        }
        _ = try Differential.decodeFoundation(ATProtoData.self, depth64OuterArrTrailing)
        _ = try Differential.decodeFoundation(ATProtoData.self, depth64OuterObjTrailing)

        // Wrap depth 64 around `[1,]` / `{"a":1,}` is total depth 65 — rejected by BOTH backends.
        let depth65ArrTrailing = Self.nestedArrays(64, leaf: "[1,]")
        let depth65ObjTrailing = Self.nestedObjects(64, leaf: #"{"a":1,}"#)
        #expect(throws: (any Error).self) { _ = try Differential.decodeNewCodable(ATProtoData.self, depth65ArrTrailing) }
        #expect(throws: (any Error).self) { _ = try Differential.decodeFoundation(ATProtoData.self, depth65ArrTrailing) }
        #expect(throws: (any Error).self) { _ = try Differential.decodeNewCodable(ATProtoData.self, depth65ObjTrailing) }
        #expect(throws: (any Error).self) { _ = try Differential.decodeFoundation(ATProtoData.self, depth65ObjTrailing) }

        // ExtraFields inside a typed Lexicon record also use strict ATProtoData on NewCodable.
        for badExtra in ["[1,]", #"{"a":1,}"#] {
            let postJSON = Data(#"{"$type":"app.bsky.feed.post","text":"hi","createdAt":"2026-04-01T00:00:00Z","extra":\#(badExtra)}"#.utf8)
            #expect(throws: (any Error).self, "NC AppBskyFeedPost extra \(badExtra)") {
                _ = try Differential.decodeNewCodable(AppBskyFeedPost.self, postJSON)
            }
            let fdPost = try Differential.decodeFoundation(AppBskyFeedPost.self, postJSON)
            #expect(fdPost.extraFields["extra"] != nil)
        }
    }

    // MARK: - Iterative Parser Edge-Case Audit

    @Test("Iterative NewCodable ATProtoData handles exact Int64/float boundaries, Unicode escapes, surrogates, duplicates, blobs, and whitespace")
    func iterativeEdgeCasesAudit() throws {
        // Exact integer literals (including decimal/exponent representations above 2^53) at depth 0 and depth 5.
        let exactInts: [(String, Int)] = [
            ("0", 0),
            ("-0", 0),
            ("-0.0", 0),
            ("0e100", 0),
            ("-0.000e-9999", 0),
            ("1.0", 1),
            ("2e2", 200),
            ("1.50e1", 15),
            ("12300e-2", 123),
            ("1e18", 1_000_000_000_000_000_000),
            ("9007199254740992", 9_007_199_254_740_992),
            ("9007199254740993", 9_007_199_254_740_993),
            ("9007199254740993.0", 9_007_199_254_740_993),
            ("9223372036854775807", Int.max),
            ("-9223372036854775808", Int.min),
            ("9223372036854775807.0", Int.max),
            ("-9223372036854775808.0", Int.min),
            ("1000000000000000000000000e-20", 10000),
            ("0.00000000000000000000000000000000001e35", 1),
        ]
        for (literal, expected) in exactInts {
            let d0 = Data(literal.utf8)
            let d5 = Self.nestedArrays(5, leaf: literal)
            #expect(try Differential.decodeNewCodable(ATProtoData.self, d0) == .integer(expected), "d0 \(literal)")
            #expect(try ATProtoDecoding.decodeStrict(ATProtoData.self, from: d0) == .integer(expected), "strict d0 \(literal)")
            #expect(try Differential.decodeNewCodable(ATProtoData.self, d5)[0]?[0]?[0]?[0]?[0] == .integer(expected), "d5 \(literal)")
        }

        // Out-of-range / non-finite numbers must be rejected in both lenient and strict modes.
        let rejectedNumbers = [
            "9223372036854775808",
            "-9223372036854775809",
            "9223372036854775808.0",
            "-9223372036854775809.0",
            "18446744073709551615",
            "1e20",
            "1e309",
            "-1e309",
            "1e999999999999999999999",
        ]
        for literal in rejectedNumbers {
            let d0 = Data(literal.utf8)
            #expect(throws: (any Error).self, "lenient reject \(literal)") {
                _ = try Differential.decodeNewCodable(ATProtoData.self, d0)
            }
            #expect(throws: (any Error).self, "strict reject \(literal)") {
                _ = try ATProtoDecoding.decodeStrict(ATProtoData.self, from: d0)
            }
        }

        // Strictly fractional numbers (including sub-ULP fractions like 9007199254740992.5 and
        // 1.00000000000000001) decode to `.float` in lenient mode and reject in strict mode.
        let fractionalNumbers: [(String, Double)] = [
            ("1.5", 1.5),
            ("-3.25e-1", -0.325),
            ("9007199254740992.5", 9_007_199_254_740_992.0),
            ("1.00000000000000001", 1.0),
            ("1e-9999", 0.0),
        ]
        for (literal, expectedDouble) in fractionalNumbers {
            let d0 = Data(literal.utf8)
            let decoded = try Differential.decodeNewCodable(ATProtoData.self, d0)
            #expect(decoded == .float(expectedDouble), "lenient float \(literal)")
            #expect(throws: DecodingError.self, "strict reject float \(literal)") {
                _ = try ATProtoDecoding.decodeStrict(ATProtoData.self, from: d0)
            }
        }

        // Valid Unicode escapes, \u0000, surrogate pairs, whitespace, empty containers, blobs, and duplicate `$link`.
        let unicodeJSON = Data(#"""
        {
          "nul": "\u0000",
          "bmp": "\u00e9\u4e2d\uffff",
          "surrogates": "\uD83D\uDE80\uD800\uDC00\uDBFF\uDFFF",
          "emptyArr": [   	
          ],
          "emptyObj": {   	
          },
          "bytesPadded": { "$bytes": "aGVsbG8=" },
          "bytesUnpadded": { "$bytes": "aGVsbG8" },
          "dupLink": { "$link": "\#(Self.validCID)", "$link": "not-a-cid" },
          "blob": {
            "$type": "blob",
            "ref": { "$link": "\#(Self.validCID)" },
            "mimeType": "image/png",
            "size": 5
          }
        }
        """#.utf8)
        // Explicit CRLF + tab + space RFC 8259 whitespace around empty containers and tokens.
        let crlfJSON = Data(" \t\r\n{\r\n\t\"a\"\t:\r\n[\r\n\t ]\r\n,\t\"b\"\t:\r\n{\r\n\t }\r\n}\r\n\t ".utf8)
        #expect(try Differential.decodeNewCodable(ATProtoData.self, crlfJSON) == .object(["a": .array([]), "b": .object([:])]))
        #expect(try Differential.decodeNewCodable(ATProtoData.self, crlfJSON) == Differential.decodeFoundation(ATProtoData.self, crlfJSON))
        let ncUnicode = try Differential.decodeNewCodable(ATProtoData.self, unicodeJSON)
        let fdUnicode = try Differential.decodeFoundation(ATProtoData.self, unicodeJSON)
        #expect(ncUnicode == fdUnicode)
        #expect(ncUnicode["nul"] == .string("\u{0000}"))
        #expect(ncUnicode["bmp"] == .string("\u{00E9}\u{4E2D}\u{FFFF}"))
        #expect(ncUnicode["surrogates"] == .string("\u{1F680}\u{10000}\u{10FFFF}"))
        #expect(ncUnicode["bytesPadded"]?.bytesValue?.data == Data("hello".utf8))
        #expect(ncUnicode["bytesUnpadded"]?.bytesValue?.data == Data("hello".utf8))
        #expect(ncUnicode["dupLink"]?.linkValue?.cid.string == Self.validCID)
        #expect(ncUnicode["blob"]?["ref"]?.linkValue?.cid.string == Self.validCID)

        // Malformed escapes, lone surrogates, unescaped control chars, invalid UTF-8, and non-RFC whitespace must reject.
        let malformedRaw: [(String, Data)] = [
            ("lone high surrogate", Data(#""\uD83D""#.utf8)),
            ("high surrogate + ascii", Data(#""\uD83Dabc""#.utf8)),
            ("high surrogate + BMP", Data(#""\uD83D\u0041""#.utf8)),
            ("double high surrogate", Data(#""\uD83D\uD83D""#.utf8)),
            ("lone low surrogate", Data(#""\uDC00""#.utf8)),
            ("invalid hex", Data(#""\u123G""#.utf8)),
            ("truncated unicode escape", Data(#""\u12""#.utf8)),
            ("invalid escape \\x", Data(#""\x""#.utf8)),
            ("unescaped NUL", Data([0x22, 0x00, 0x22])),
            ("unescaped newline", Data([0x22, 0x0A, 0x22])),
            ("unescaped control 0x1F", Data([0x22, 0x1F, 0x22])),
            ("invalid UTF-8 0xFF", Data([0x22, 0xFF, 0x22])),
            ("overlong UTF-8", Data([0x22, 0xC0, 0xAF, 0x22])),
            ("truncated UTF-8", Data([0x22, 0xE2, 0x82, 0x22])),
            ("vertical tab whitespace", Data([0x5B, 0x0B, 0x31, 0x5D])),
            ("form feed whitespace", Data([0x5B, 0x0C, 0x31, 0x5D])),
        ]
        for (label, raw) in malformedRaw {
            #expect(throws: (any Error).self, "reject \(label)") {
                _ = try Differential.decodeNewCodable(ATProtoData.self, raw)
            }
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
        private static func runOpaque(_ body: () throws -> Any) throws -> Any {
            try body()
        }

        /// Measures peak stack bytes consumed during `body`, retaining the returned value until
        /// after the watermark scan so Release builds measure pure decode stack (`0.0 B/lvl`)
        /// rather than Swift's recursive value-tree deinitialization (`~240 B/lvl`).
        private static func measurePeakStackBytes(
            stackSize: Int = 2 << 20,
            _ body: @escaping @Sendable () throws -> Any
        ) throws -> Int {
            final class Box: @unchecked Sendable {
                var peak: Int = 0
                var kept: Any?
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
                let safeBottom = stackBottom + 65536
                let paintTop = sp - 256
                paintRegion(bottom: safeBottom, top: paintTop)
                do {
                    box.kept = try runOpaque(body)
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
            box.kept = nil
            if let err = box.error {
                throw err
            }
            return box.peak
        }

        @Test("Peak stack at depth 64 stays bounded with large margin inside 512 KiB")
        func stackBudgetRegressionGuard() throws {
            let cases: [(name: String, isIterative: Bool, fn: @Sendable (Int) throws -> Any)] = [
                ("NC ATProtoData array", true, { d in try Differential.decodeNewCodable(ATProtoData.self, Self.nestedArrays(d)) }),
                ("NC ATProtoData object", true, { d in try Differential.decodeNewCodable(ATProtoData.self, Self.nestedObjects(d)) }),
                ("NC ATProtocolUnknown(eager) array", true, { d in try Differential.decodeNewCodable(ATProtocolUnknown.self, Self.nestedArrays(d)) }),
                ("NC ATProtocolUnknown(eager) object", true, { d in try Differential.decodeNewCodable(ATProtocolUnknown.self, Self.nestedObjects(d)) }),
                ("NC ATProtocolUnknown(lazy) array", true, { d in try Differential.lazy { try Differential.decodeNewCodable(ATProtocolUnknown.self, Self.nestedArrays(d)) } }),
                ("NC ATProtocolUnknown(lazy) object", true, { d in try Differential.lazy { try Differential.decodeNewCodable(ATProtocolUnknown.self, Self.nestedObjects(d)) } }),
                ("Foundation ATProtoData array", false, { d in try Differential.decodeFoundation(ATProtoData.self, Self.nestedArrays(d)) }),
                ("Foundation ATProtoData object", false, { d in try Differential.decodeFoundation(ATProtoData.self, Self.nestedObjects(d)) }),
            ]

            // Warm up metadata/caches once before measuring so one-time initialization
            // frames do not skew the first measured depth.
            for (_, _, fn) in cases {
                _ = try fn(8)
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
                    try print(String(
                        format: "%-36s | d1=%6d B | d16=%7d B | d48=%7d B | d64=%7d B | slope(16..48)=%7.1f B/lvl | avg(1..64)=%7.1f B/lvl",
                        #require((name as NSString).utf8String), p1, p16, p48, p64, slope, avg
                    ))
                }

                if isIterative {
                    // O(1) call stack from depth 0; peak stays well under 96 KiB even in Debug (~20-27 KiB).
                    #expect(p64 < 96 * 1024, "\(name): depth-64 peak \(p64) B exceeded 96 KiB budget")
                    #expect(abs(slope) <= 128.0, "\(name): expected O(1) slope from d=16..48, got \(slope) B/lvl")
                } else {
                    // Foundation stays well under half of a 512 KiB stack even in Debug.
                    #expect(p64 < 256 * 1024, "\(name): depth-64 peak \(p64) B exceeded 256 KiB budget")
                }
            }
        }
    #endif
}

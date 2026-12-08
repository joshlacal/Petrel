import Foundation
import NewCodable
@testable import Petrel
import PetrelCore
import Testing

/// Empirical parity matrix for trailing-comma and malformed-comma handling across:
/// - Foundation `JSONDecoder` (default, `allowsJSON5 == false`)
/// - Foundation `JSONSerialization` (default `options: []`)
/// - `swift-serialization` (`NewJSONDecoder`) typed decode, skip path (`ParserState.skipValue`),
///   `JSONPrimitive`, and raw-slice capture (`withRawJSONBytes`)
/// - Petrel `ATProtocolUnknown` in both `.eager` and `.lazy` modes on both Foundation and
///   NewCodable backends (plus `.lazy` + `decodeStrict`, `ATProtoData`, and nested `PostView`).
///
/// Key empirical finding:
/// - Single trailing commas (`[1,]`, `{"a":1,}`, nested, and inside skipped fields) are ACCEPTED
///   by Foundation `JSONDecoder`, Foundation `JSONSerialization`, `NewJSONDecoder` typed/skip/
///   `JSONPrimitive` paths, Petrel `ATProtoData`, Petrel `ATProtocolUnknown` `.eager` (both
///   backends), and Petrel `ATProtocolUnknown` `.lazy` on Foundation (and `.lazy` + `decodeStrict`
///   on both backends).
/// - Double trailing commas (`[1,,]`, `{"a":1,,}`) and leading/lone commas (`[,]`, `{,}`) are
///   REJECTED on every path.
/// - The SOLE backend disagreement is Petrel `ATProtocolUnknown` in `.lazy` (non-strict) mode:
///   Foundation `.lazy` decodes via `ATProtoData` (accepts one trailing comma), whereas NewCodable
///   `.lazy` non-strict captures raw slices via `withRawJSONBytes` (`allowTrailingCommas: false`)
///   so `encodeUncheckedRawJSON` never re-emits non-RFC-8259 JSON verbatim.
@Suite("Trailing comma parity matrix")
struct TrailingCommaParityMatrixTests {
    // MARK: - Helper Decoders

    private struct FoundationStructA: Decodable, Equatable {
        let a: Int
    }

    private struct FoundationKeepOnly: Decodable, Equatable {
        let keep: Int
    }

    private struct FoundationTypeAndA: Decodable, Equatable {
        let a: Int
    }

    @available(macOS 26, iOS 26, tvOS 26, watchOS 26, visionOS 26, *)
    private struct ForkStructA: JSONDecodable, Equatable {
        let a: Int

        static func decode(
            from decoder: inout some JSONDecoderProtocol & ~Escapable
        ) throws(CodingError.Decoding) -> Self {
            try decoder.decodeStruct { s throws(CodingError.Decoding) in
                var a: Int?
                var isA = false
                try s.decodeEachField { f throws(CodingError.Decoding) in
                    isA = f.matches("a")
                } andValue: { v throws(CodingError.Decoding) in
                    if isA {
                        a = try v.decode(Int.self)
                    }
                }
                guard let a else { throw CodingError.keyNotFound("a", at: s.codingPath) }
                return Self(a: a)
            }
        }
    }

    @available(macOS 26, iOS 26, tvOS 26, watchOS 26, visionOS 26, *)
    private struct ForkStructAKeyValue: JSONDecodable, Equatable {
        let a: Int

        static func decode(
            from decoder: inout some JSONDecoderProtocol & ~Escapable
        ) throws(CodingError.Decoding) -> Self {
            try decoder.decodeStruct { s throws(CodingError.Decoding) in
                var a: Int?
                try s.decodeEachKeyAndValue { key, v throws(CodingError.Decoding) in
                    if key == "a" {
                        a = try v.decode(Int.self)
                    }
                    return false
                }
                guard let a else { throw CodingError.keyNotFound("a", at: s.codingPath) }
                return Self(a: a)
            }
        }
    }

    @available(macOS 26, iOS 26, tvOS 26, watchOS 26, visionOS 26, *)
    private struct ForkStructAOrdered: JSONDecodable, Equatable {
        let a: Int

        enum Field: JSONOptimizedDecodingField {
            case a
            var staticString: StaticString {
                "a"
            }

            static func field(for key: UTF8Span) throws(CodingError.Decoding) -> Self {
                switch UTF8SpanComparator(key) {
                case "a": .a
                default: throw CodingError.unknownKey(key)
                }
            }
        }

        static func decode(
            from decoder: inout some JSONDecoderProtocol & ~Escapable
        ) throws(CodingError.Decoding) -> Self {
            try decoder.decodeStruct { s throws(CodingError.Decoding) in
                var a: Int?
                var inOrder = true
                _ = try s.decodeExpectedOrderField(Field.a, inOrder: &inOrder) { v throws(CodingError.Decoding) in
                    a = try v.decode(Int.self)
                }
                guard let a else { throw CodingError.keyNotFound("a", at: s.codingPath) }
                return Self(a: a)
            }
        }
    }

    @available(macOS 26, iOS 26, tvOS 26, watchOS 26, visionOS 26, *)
    private struct ForkArrayEachElement: JSONDecodable, Equatable {
        let values: [Int]

        static func decode(
            from decoder: inout some JSONDecoderProtocol & ~Escapable
        ) throws(CodingError.Decoding) -> Self {
            var values: [Int] = []
            try decoder.decodeArray { arr throws(CodingError.Decoding) in
                try arr.decodeEachElement { elem throws(CodingError.Decoding) in
                    try values.append(elem.decode(Int.self))
                }
            }
            return Self(values: values)
        }
    }

    @available(macOS 26, iOS 26, tvOS 26, watchOS 26, visionOS 26, *)
    private struct ForkByteArray: JSONDecodable, Equatable {
        let bytes: [UInt8]

        private struct Visitor: DecodingBytesVisitor {
            typealias DecodedValue = [UInt8]

            func visitBytes(_ array: [UInt8]) throws(CodingError.Decoding) -> [UInt8] {
                array
            }
        }

        static func decode(
            from decoder: inout some JSONDecoderProtocol & ~Escapable
        ) throws(CodingError.Decoding) -> Self {
            try Self(bytes: decoder.decodeBytes(visitor: Visitor()))
        }
    }

    @available(macOS 26, iOS 26, tvOS 26, watchOS 26, visionOS 26, *)
    private struct ForkCommonDictEachKey: CommonDecodable, Equatable {
        let pairs: [String: Int]

        static func decode(
            from decoder: inout some CommonDecoder & ~Escapable
        ) throws(CodingError.Decoding) -> Self {
            var pairs: [String: Int] = [:]
            try decoder.decodeDictionary { dict throws(CodingError.Decoding) in
                var currentKey = ""
                try dict.decodeEachKey { k throws(CodingError.Decoding) in
                    currentKey = try k.decode(String.self)
                } andValue: { v throws(CodingError.Decoding) in
                    pairs[currentKey] = try v.decode(Int.self)
                }
            }
            return Self(pairs: pairs)
        }
    }

    @available(macOS 26, iOS 26, tvOS 26, watchOS 26, visionOS 26, *)
    private struct ForkCommonDictSingleKey: CommonDecodable, Equatable {
        let pairs: [String: Int]

        static func decode(
            from decoder: inout some CommonDecoder & ~Escapable
        ) throws(CodingError.Decoding) -> Self {
            var pairs: [String: Int] = [:]
            try decoder.decodeDictionary { dict throws(CodingError.Decoding) in
                var currentKey = ""
                while try dict.decodeKey({ k throws(CodingError.Decoding) in
                    currentKey = try k.decode(String.self)
                }, andValue: { v throws(CodingError.Decoding) in
                    pairs[currentKey] = try v.decode(Int.self)
                }) {}
            }
            return Self(pairs: pairs)
        }
    }

    @available(macOS 26, iOS 26, tvOS 26, watchOS 26, visionOS 26, *)
    private enum ForkEnumCase: JSONDecodable, Equatable {
        case only(x: Int)

        static func decode(
            from decoder: inout some JSONDecoderProtocol & ~Escapable
        ) throws(CodingError.Decoding) -> Self {
            var matched = false
            return try decoder.decodeEnumCase { field throws(CodingError.Decoding) in
                matched = field.matches("only")
            } associatedValues: { structDecoder throws(CodingError.Decoding) in
                guard matched else {
                    throw CodingError.dataCorrupted(at: structDecoder.codingPath, debugDescription: "bad case")
                }
                var x: Int?
                var isX = false
                try structDecoder.decodeEachField { f throws(CodingError.Decoding) in
                    isX = f.matches("x")
                } andValue: { v throws(CodingError.Decoding) in
                    if isX {
                        x = try v.decode(Int.self)
                    }
                }
                guard let x else { throw CodingError.keyNotFound("x", at: structDecoder.codingPath) }
                return .only(x: x)
            }
        }
    }

    @available(macOS 26, iOS 26, tvOS 26, watchOS 26, visionOS 26, *)
    private struct ForkKeepOnly: JSONDecodable, Equatable {
        let keep: Int

        static func decode(
            from decoder: inout some JSONDecoderProtocol & ~Escapable
        ) throws(CodingError.Decoding) -> Self {
            try decoder.decodeStruct { s throws(CodingError.Decoding) in
                var keep: Int?
                var isKeep = false
                try s.decodeEachField { f throws(CodingError.Decoding) in
                    isKeep = f.matches("keep")
                } andValue: { v throws(CodingError.Decoding) in
                    if isKeep {
                        keep = try v.decode(Int.self)
                    }
                }
                guard let keep else { throw CodingError.keyNotFound("keep", at: s.codingPath) }
                return Self(keep: keep)
            }
        }
    }

    @available(macOS 26, iOS 26, tvOS 26, watchOS 26, visionOS 26, *)
    private struct ForkKeepAndSkipPrimitive: JSONDecodable, Equatable {
        let keep: Int
        let skip: JSONPrimitive

        static func decode(
            from decoder: inout some JSONDecoderProtocol & ~Escapable
        ) throws(CodingError.Decoding) -> Self {
            try decoder.decodeStruct { s throws(CodingError.Decoding) in
                var keep: Int?
                var skip: JSONPrimitive?
                var field = 0
                try s.decodeEachField { f throws(CodingError.Decoding) in
                    if f.matches("keep") {
                        field = 1
                    } else if f.matches("skip") {
                        field = 2
                    } else {
                        field = 0
                    }
                } andValue: { v throws(CodingError.Decoding) in
                    switch field {
                    case 1: keep = try v.decode(Int.self)
                    case 2: skip = try v.decode(JSONPrimitive.self)
                    default: break
                    }
                }
                guard let keep, let skip else {
                    throw CodingError.dataCorrupted(at: s.codingPath, debugDescription: "missing keep/skip")
                }
                return Self(keep: keep, skip: skip)
            }
        }
    }

    @available(macOS 26, iOS 26, tvOS 26, watchOS 26, visionOS 26, *)
    private struct ForkSkipAllObject: JSONDecodable, Equatable {
        static func decode(
            from decoder: inout some JSONDecoderProtocol & ~Escapable
        ) throws(CodingError.Decoding) -> Self {
            try decoder.decodeStruct { s throws(CodingError.Decoding) in
                try s.decodeEachField { _ in } andValue: { _ in }
                return Self()
            }
        }
    }

    @available(macOS 26, iOS 26, tvOS 26, watchOS 26, visionOS 26, *)
    private struct ForkSkipAllArray: JSONDecodable, Equatable {
        static func decode(
            from decoder: inout some JSONDecoderProtocol & ~Escapable
        ) throws(CodingError.Decoding) -> Self {
            try decoder.decodeArray { _ in
                Self()
            }
        }
    }

    @available(macOS 26, iOS 26, tvOS 26, watchOS 26, visionOS 26, *)
    private struct ForkRawSlice: JSONDecodable, Equatable {
        let bytes: [UInt8]

        static func decode(
            from decoder: inout some JSONDecoderProtocol & ~Escapable
        ) throws(CodingError.Decoding) -> Self {
            let captured: [UInt8] = try decoder.withRawJSONBytes { span throws(CodingError.Decoding) in
                span.withUnsafeBufferPointer { Array($0) }
            }
            return Self(bytes: captured)
        }
    }

    @available(macOS 26, iOS 26, tvOS 26, watchOS 26, visionOS 26, *)
    private struct ForkMidContainerRawSlice: JSONDecodable, Equatable {
        let bytes: [UInt8]

        static func decode(
            from decoder: inout some JSONDecoderProtocol & ~Escapable
        ) throws(CodingError.Decoding) -> Self {
            try decoder.decodeStruct { s throws(CodingError.Decoding) in
                let captured: [UInt8] = try s.withWrappingDecoder { d throws(CodingError.Decoding) in
                    try d.withRawJSONBytes { span throws(CodingError.Decoding) in
                        span.withUnsafeBufferPointer { Array($0) }
                    }
                }
                return Self(bytes: captured)
            }
        }
    }

    // MARK: - Matrix Cases

    private enum Shape {
        case intArray
        case intDict
        case nestedObjArr
        case nestedArrArr
        case nestedObjObj
        case nestedArrObj
        case skippedKeep
        case unregisteredTypedObj
        case bskyPost
    }

    private enum CommaClass {
        /// Strict RFC 8259 JSON: every path accepts.
        case strictValid
        /// Contains at least one single trailing comma (no double/lone commas):
        /// Foundation, fork regular/skip/primitive, and Petrel eager/lazy-Foundation/lazy-strict accept;
        /// fork `withRawJSONBytes` and Petrel `.lazy` non-strict on NewCodable reject.
        case singleTrailingComma
        /// Double trailing comma or leading/lone comma: every path rejects.
        case malformedComma
    }

    private struct MatrixCase {
        let label: String
        let json: String
        let shape: Shape
        let commaClass: CommaClass
    }

    private static let matrixCases: [MatrixCase] = [
        // Valid baselines
        MatrixCase(label: "valid_array", json: #"[1]"#, shape: .intArray, commaClass: .strictValid),
        MatrixCase(label: "valid_object", json: #"{"a":1}"#, shape: .intDict, commaClass: .strictValid),
        MatrixCase(label: "valid_skipped", json: #"{"skip":[1],"keep":1}"#, shape: .skippedKeep, commaClass: .strictValid),

        // Single trailing commas
        MatrixCase(label: "array_trailing", json: #"[1,]"#, shape: .intArray, commaClass: .singleTrailingComma),
        MatrixCase(label: "object_trailing", json: #"{"a":1,}"#, shape: .intDict, commaClass: .singleTrailingComma),
        MatrixCase(label: "unreg_type_trailing", json: #"{"$type":"com.example.x","a":1,}"#, shape: .unregisteredTypedObj, commaClass: .singleTrailingComma),
        MatrixCase(
            label: "bsky_post_trailing",
            json: #"{"$type":"app.bsky.feed.post","text":"hi","createdAt":"2026-04-01T00:00:00Z",}"#,
            shape: .bskyPost,
            commaClass: .singleTrailingComma
        ),
        MatrixCase(
            label: "bsky_post_type_after_trailing_extra",
            json: #"{"extra":[1,],"$type":"app.bsky.feed.post","text":"hi","createdAt":"2026-04-01T00:00:00Z"}"#,
            shape: .bskyPost,
            commaClass: .singleTrailingComma
        ),

        // Double / leading / lone commas
        MatrixCase(label: "array_double_trailing", json: #"[1,,]"#, shape: .intArray, commaClass: .malformedComma),
        MatrixCase(label: "array_lone_comma", json: #"[,]"#, shape: .intArray, commaClass: .malformedComma),
        MatrixCase(label: "object_double_trailing", json: #"{"a":1,,}"#, shape: .intDict, commaClass: .malformedComma),
        MatrixCase(label: "object_lone_comma", json: #"{,}"#, shape: .intDict, commaClass: .malformedComma),
        MatrixCase(
            label: "bsky_post_type_after_double_extra",
            json: #"{"extra":[1,,],"$type":"app.bsky.feed.post","text":"hi","createdAt":"2026-04-01T00:00:00Z"}"#,
            shape: .bskyPost,
            commaClass: .malformedComma
        ),

        // Nested trailing commas
        MatrixCase(label: "nested_obj_arr", json: #"{"a":[1,]}"#, shape: .nestedObjArr, commaClass: .singleTrailingComma),
        MatrixCase(label: "nested_arr_arr", json: #"[[1,],]"#, shape: .nestedArrArr, commaClass: .singleTrailingComma),
        MatrixCase(label: "nested_obj_obj", json: #"{"a":{"b":1,},}"#, shape: .nestedObjObj, commaClass: .singleTrailingComma),
        MatrixCase(label: "nested_arr_obj", json: #"[{"a":1,},]"#, shape: .nestedArrObj, commaClass: .singleTrailingComma),

        // Inside skipped fields
        MatrixCase(label: "skipped_arr_trailing", json: #"{"skip":[1,],"keep":1}"#, shape: .skippedKeep, commaClass: .singleTrailingComma),
        MatrixCase(label: "skipped_obj_trailing", json: #"{"skip":{"x":1,},"keep":1}"#, shape: .skippedKeep, commaClass: .singleTrailingComma),
        MatrixCase(label: "skipped_arr_and_outer", json: #"{"skip":[1,],"keep":1,}"#, shape: .skippedKeep, commaClass: .singleTrailingComma),
        MatrixCase(label: "skipped_arr_double", json: #"{"skip":[1,,],"keep":1}"#, shape: .skippedKeep, commaClass: .malformedComma),
        MatrixCase(label: "skipped_obj_double", json: #"{"skip":{"x":1,,},"keep":1}"#, shape: .skippedKeep, commaClass: .malformedComma),
        MatrixCase(label: "skipped_arr_lone", json: #"{"skip":[,],"keep":1}"#, shape: .skippedKeep, commaClass: .malformedComma),
        MatrixCase(label: "skipped_obj_lone", json: #"{"skip":{,},"keep":1}"#, shape: .skippedKeep, commaClass: .malformedComma),
    ]

    private static func succeeds(_ body: () throws -> Void) -> Bool {
        do {
            try body()
            return true
        } catch {
            return false
        }
    }

    private static func runFoundationJSONDecoder(_ c: MatrixCase) -> Bool {
        let data = Data(c.json.utf8)
        let decoder = JSONDecoder()
        precondition(!decoder.allowsJSON5, "Foundation JSONDecoder default allowsJSON5 must be false")
        return succeeds {
            switch c.shape {
            case .intArray:
                _ = try decoder.decode([Int].self, from: data)
            case .intDict:
                _ = try decoder.decode([String: Int].self, from: data)
            case .nestedObjArr:
                _ = try decoder.decode([String: [Int]].self, from: data)
            case .nestedArrArr:
                _ = try decoder.decode([[Int]].self, from: data)
            case .nestedObjObj:
                _ = try decoder.decode([String: [String: Int]].self, from: data)
            case .nestedArrObj:
                _ = try decoder.decode([[String: Int]].self, from: data)
            case .skippedKeep:
                _ = try decoder.decode(FoundationKeepOnly.self, from: data)
            case .unregisteredTypedObj:
                _ = try decoder.decode(FoundationTypeAndA.self, from: data)
            case .bskyPost:
                _ = try decoder.decode(AppBskyFeedPost.self, from: data)
            }
        }
    }

    private static func runFoundationJSONSerialization(_ c: MatrixCase) -> Bool {
        let data = Data(c.json.utf8)
        return succeeds {
            _ = try JSONSerialization.jsonObject(with: data, options: [])
        }
    }

    @available(macOS 26, iOS 26, tvOS 26, watchOS 26, visionOS 26, *)
    private static func runForkTyped(_ c: MatrixCase) -> Bool {
        let data = Data(c.json.utf8)
        let decoder = NewJSONDecoder()
        return succeeds {
            switch c.shape {
            case .intArray:
                _ = try decoder.decode([Int].self, fromData: data)
            case .intDict:
                _ = try decoder.decode(ForkStructA.self, fromData: data)
            case .nestedObjArr:
                _ = try decoder.decode([String: [Int]].self, fromData: data)
            case .nestedArrArr:
                _ = try decoder.decode([[Int]].self, fromData: data)
            case .nestedObjObj:
                _ = try decoder.decode([String: [String: Int]].self, fromData: data)
            case .nestedArrObj:
                _ = try decoder.decode([[String: Int]].self, fromData: data)
            case .skippedKeep:
                _ = try decoder.decode(ForkKeepAndSkipPrimitive.self, fromData: data)
            case .unregisteredTypedObj:
                _ = try decoder.decode(ForkStructA.self, fromData: data)
            case .bskyPost:
                _ = try decoder.decode(AppBskyFeedPost.self, fromData: data)
            }
        }
    }

    @available(macOS 26, iOS 26, tvOS 26, watchOS 26, visionOS 26, *)
    private static func runForkSkipDirect(_ c: MatrixCase) -> Bool {
        let data = Data(c.json.utf8)
        let decoder = NewJSONDecoder()
        return succeeds {
            switch c.shape {
            case .intArray, .nestedArrArr, .nestedArrObj:
                _ = try decoder.decode(ForkSkipAllArray.self, fromData: data)
            case .intDict, .nestedObjArr, .nestedObjObj, .unregisteredTypedObj, .bskyPost:
                _ = try decoder.decode(ForkSkipAllObject.self, fromData: data)
            case .skippedKeep:
                _ = try decoder.decode(ForkKeepOnly.self, fromData: data)
            }
        }
    }

    @available(macOS 26, iOS 26, tvOS 26, watchOS 26, visionOS 26, *)
    private static func runForkSkipWrapped(_ c: MatrixCase) -> Bool {
        let wrapped = Data(("{\"skip\":" + c.json + ",\"keep\":1}").utf8)
        return succeeds {
            _ = try NewJSONDecoder().decode(ForkKeepOnly.self, fromData: wrapped)
        }
    }

    // MARK: - Matrix Assertions

    @available(macOS 26, iOS 26, tvOS 26, watchOS 26, visionOS 26, *)
    @Test("Full trailing-comma matrix across Foundation, fork, and Petrel backends")
    func fullMatrix() {
        #expect(JSONDecoder().allowsJSON5 == false)

        for c in Self.matrixCases {
            let data = Data(c.json.utf8)
            let expectTolerant = c.commaClass != .malformedComma
            let expectStrict = c.commaClass == .strictValid

            // 1. Foundation JSONDecoder & JSONSerialization
            #expect(Self.runFoundationJSONDecoder(c) == expectTolerant, "\(c.label): Foundation JSONDecoder")
            #expect(Self.runFoundationJSONSerialization(c) == expectTolerant, "\(c.label): Foundation JSONSerialization")

            // 2. Fork typed decode, skip path (direct and wrapped), JSONPrimitive, raw-slice
            #expect(Self.runForkTyped(c) == expectTolerant, "\(c.label): fork typed")
            #expect(Self.runForkSkipDirect(c) == expectTolerant, "\(c.label): fork skip direct")
            #expect(Self.runForkSkipWrapped(c) == expectTolerant, "\(c.label): fork skip wrapped")
            #expect(
                Self.succeeds { _ = try NewJSONDecoder().decode(JSONPrimitive.self, fromData: data) } == expectTolerant,
                "\(c.label): fork JSONPrimitive"
            )
            #expect(
                Self.succeeds { _ = try NewJSONDecoder().decode(ForkRawSlice.self, fromData: data) } == expectStrict,
                "\(c.label): fork withRawJSONBytes"
            )

            // 3. Petrel ATProtocolUnknown — eager (Foundation vs NewCodable agree on every case)
            let eagerFdn = Result { try Differential.eager { try Differential.decodeFoundation(ATProtocolUnknown.self, data) } }
            let eagerNC = Result { try Differential.eager { try Differential.decodeNewCodable(ATProtocolUnknown.self, data) } }
            #expect(((try? eagerFdn.get()) != nil) == expectTolerant, "\(c.label): ATProtocolUnknown eager Foundation")
            #expect(((try? eagerNC.get()) != nil) == expectTolerant, "\(c.label): ATProtocolUnknown eager NewCodable")
            if case let .success(a) = eagerFdn, case let .success(b) = eagerNC {
                #expect(a == b, "\(c.label): eager Foundation and NewCodable decoded values must match")
            }

            // 4. Petrel ATProtocolUnknown — lazy (Foundation accepts single trailing comma;
            //    NewCodable non-strict rejects via withRawJSONBytes)
            let lazyFdn = Self.succeeds { _ = try Differential.lazy { try Differential.decodeFoundation(ATProtocolUnknown.self, data) } }
            let lazyNC = Self.succeeds { _ = try Differential.lazy { try Differential.decodeNewCodable(ATProtocolUnknown.self, data) } }
            #expect(lazyFdn == expectTolerant, "\(c.label): ATProtocolUnknown lazy Foundation")
            #expect(lazyNC == expectStrict, "\(c.label): ATProtocolUnknown lazy NewCodable")

            // 5. Petrel ATProtocolUnknown — lazy + decodeStrict (bypasses raw-slice capture on NewCodable
            //    to enforce strict float rejection, so both backends accept single trailing commas)
            let lazyStrictFdn = Self.succeeds {
                _ = try Differential.lazy {
                    try _PetrelSerializationBackendControl.withFoundationFallback {
                        try ATProtoDecoding.decodeStrict(ATProtocolUnknown.self, from: data)
                    }
                }
            }
            let lazyStrictNC = Self.succeeds {
                _ = try Differential.lazy {
                    try ATProtoDecoding.decodeStrict(ATProtocolUnknown.self, from: data)
                }
            }
            #expect(lazyStrictFdn == expectTolerant, "\(c.label): ATProtocolUnknown lazy+strict Foundation")
            #expect(lazyStrictNC == expectTolerant, "\(c.label): ATProtocolUnknown lazy+strict NewCodable")

            // 6. Petrel ATProtoData (Foundation and NewCodable agree on every case)
            let dataFdn = Result { try Differential.decodeFoundation(ATProtoData.self, data) }
            let dataNC = Result { try Differential.decodeNewCodable(ATProtoData.self, data) }
            #expect(((try? dataFdn.get()) != nil) == expectTolerant, "\(c.label): ATProtoData Foundation")
            #expect(((try? dataNC.get()) != nil) == expectTolerant, "\(c.label): ATProtoData NewCodable")
            if case let .success(a) = dataFdn, case let .success(b) = dataNC {
                #expect(a == b, "\(c.label): ATProtoData Foundation and NewCodable values must match")
            }
        }
    }

    @available(macOS 26, iOS 26, tvOS 26, watchOS 26, visionOS 26, *)
    @Test("All JSONParserDecoder container sub-paths accept one trailing comma and reject double/lone commas")
    func forkSubPaths() throws {
        let dec = NewJSONDecoder()

        // Object sub-paths: decodeEachField, decodeEachKeyAndValue, decodeExpectedOrderField,
        // [String: Int], CommonDictionaryDecoder.decodeEachKey & decodeKey
        let objOk = Data(#"{"a":1,}"#.utf8)
        #expect(try dec.decode(ForkStructA.self, fromData: objOk) == ForkStructA(a: 1))
        #expect(try dec.decode(ForkStructAKeyValue.self, fromData: objOk) == ForkStructAKeyValue(a: 1))
        #expect(try dec.decode(ForkStructAOrdered.self, fromData: objOk) == ForkStructAOrdered(a: 1))
        #expect(try dec.decode([String: Int].self, fromData: objOk) == ["a": 1])
        #expect(try dec.decode(ForkCommonDictEachKey.self, from: objOk.bytes) == ForkCommonDictEachKey(pairs: ["a": 1]))
        #expect(try dec.decode(ForkCommonDictSingleKey.self, from: objOk.bytes) == ForkCommonDictSingleKey(pairs: ["a": 1]))

        for badObj in [#"{"a":1,,}"#, #"{,}"#] {
            let d = Data(badObj.utf8)
            #expect(throws: CodingError.Decoding.self, "\(badObj) ForkStructA") { _ = try dec.decode(ForkStructA.self, fromData: d) }
            #expect(throws: CodingError.Decoding.self, "\(badObj) ForkStructAKeyValue") { _ = try dec.decode(ForkStructAKeyValue.self, fromData: d) }
            #expect(throws: CodingError.Decoding.self, "\(badObj) ForkStructAOrdered") { _ = try dec.decode(ForkStructAOrdered.self, fromData: d) }
            #expect(throws: CodingError.Decoding.self, "\(badObj) [String:Int]") { _ = try dec.decode([String: Int].self, fromData: d) }
            #expect(throws: CodingError.Decoding.self, "\(badObj) decodeEachKey") { _ = try dec.decode(ForkCommonDictEachKey.self, from: d.bytes) }
            #expect(throws: CodingError.Decoding.self, "\(badObj) decodeKey") { _ = try dec.decode(ForkCommonDictSingleKey.self, from: d.bytes) }
        }

        // Array sub-paths: [Int], ArrayDecoder.decodeEachElement, decodeBytes (JSONBytesArrayIterator)
        let arrOk = Data(#"[1,]"#.utf8)
        #expect(try dec.decode([Int].self, fromData: arrOk) == [1])
        #expect(try dec.decode(ForkArrayEachElement.self, fromData: arrOk) == ForkArrayEachElement(values: [1]))
        #expect(try dec.decode(ForkByteArray.self, fromData: arrOk) == ForkByteArray(bytes: [1]))

        for badArr in [#"[1,,]"#, #"[,]"#] {
            let d = Data(badArr.utf8)
            #expect(throws: CodingError.Decoding.self, "\(badArr) [Int]") { _ = try dec.decode([Int].self, fromData: d) }
            #expect(throws: CodingError.Decoding.self, "\(badArr) ArrayDecoder") { _ = try dec.decode(ForkArrayEachElement.self, fromData: d) }
            #expect(throws: CodingError.Decoding.self, "\(badArr) decodeBytes") { _ = try dec.decode(ForkByteArray.self, fromData: d) }
        }

        // Enum case path: outer and inner single trailing commas accepted; double rejected
        #expect(try dec.decode(ForkEnumCase.self, fromData: Data(#"{"only":{"x":1,},}"#.utf8)) == .only(x: 1))
        #expect(throws: CodingError.Decoding.self) { _ = try dec.decode(ForkEnumCase.self, fromData: Data(#"{"only":{"x":1,,}}"#.utf8)) }
        #expect(throws: CodingError.Decoding.self) { _ = try dec.decode(ForkEnumCase.self, fromData: Data(#"{"only":{"x":1},,}"#.utf8)) }

        // Mid-container withRawJSONBytes is strict (same as top-level withRawJSONBytes)
        #expect(try dec.decode(ForkMidContainerRawSlice.self, fromData: Data(#"{"a":1}"#.utf8)).bytes == Array(#"{"a":1}"#.utf8))
        #expect(throws: CodingError.Decoding.self) { _ = try dec.decode(ForkMidContainerRawSlice.self, fromData: Data(#"{"a":1,}"#.utf8)) }
        #expect(throws: CodingError.Decoding.self) { _ = try dec.decode(ForkMidContainerRawSlice.self, fromData: Data(#"{"a":[1,]}"#.utf8)) }
        #expect(throws: CodingError.Decoding.self) { _ = try dec.decode(ForkMidContainerRawSlice.self, fromData: Data(#"{"a":1,,}"#.utf8)) }
    }

    @available(macOS 26, iOS 26, tvOS 26, watchOS 26, visionOS 26, *)
    @Test("Nested ATProtocolUnknown in PostView disagrees only in .lazy mode when trailing comma is inside the unknown slot")
    func nestedUnknownInPostView() throws {
        let cid = "bafyreidh754j3y7isnikzv2itrkywmhrfqcx646hl6w5r62wqecioychoi"

        // Trailing comma inside the nested ATProtocolUnknown `record`:
        let innerTrailing = Data(#"""
        {"uri":"at://did:plc:z72i7hdynmk6r22z27h6tvur/app.bsky.feed.post/3lahs2x7c2c2a",
         "cid":"\#(cid)",
         "author":{"did":"did:plc:z72i7hdynmk6r22z27h6tvur","handle":"bsky.app"},
         "record":{"$type":"com.example.x","a":1,},
         "indexedAt":"2026-04-01T00:00:01Z"}
        """#.utf8)
        let eagerFdn = try Differential.eager { try Differential.decodeFoundation(AppBskyFeedDefs.PostView.self, innerTrailing) }
        let eagerNC = try Differential.eager { try Differential.decodeNewCodable(AppBskyFeedDefs.PostView.self, innerTrailing) }
        #expect(eagerFdn == eagerNC)
        _ = try Differential.lazy { try Differential.decodeFoundation(AppBskyFeedDefs.PostView.self, innerTrailing) }
        #expect(throws: (any Error).self) {
            _ = try Differential.lazy { try Differential.decodeNewCodable(AppBskyFeedDefs.PostView.self, innerTrailing) }
        }

        // Trailing comma on the outer PostView (clean inner `record`): ALL four modes agree.
        let outerTrailing = Data(#"""
        {"uri":"at://did:plc:z72i7hdynmk6r22z27h6tvur/app.bsky.feed.post/3lahs2x7c2c2a",
         "cid":"\#(cid)",
         "author":{"did":"did:plc:z72i7hdynmk6r22z27h6tvur","handle":"bsky.app"},
         "record":{"$type":"com.example.x","a":1},
         "indexedAt":"2026-04-01T00:00:01Z",}
        """#.utf8)
        let outerEagerFdn = try Differential.eager { try Differential.decodeFoundation(AppBskyFeedDefs.PostView.self, outerTrailing) }
        let outerEagerNC = try Differential.eager { try Differential.decodeNewCodable(AppBskyFeedDefs.PostView.self, outerTrailing) }
        #expect(outerEagerFdn == outerEagerNC)
        let outerLazyFdn = try Differential.lazy { try Differential.decodeFoundation(AppBskyFeedDefs.PostView.self, outerTrailing) }
        let outerLazyNC = try Differential.lazy { try Differential.decodeNewCodable(AppBskyFeedDefs.PostView.self, outerTrailing) }
        #expect(try outerLazyFdn.record.toData() == outerLazyNC.record.toData())
    }

    @available(macOS 26, iOS 26, tvOS 26, watchOS 26, visionOS 26, *)
    @Test("Eager ATProtocolUnknown hydrates registered core record with trailing comma identically on both backends")
    func eagerCoreRecordHydrationWithTrailingComma() throws {
        let payload = Data(#"{"$type":"app.bsky.feed.post","text":"hi","createdAt":"2026-04-01T00:00:00Z",}"#.utf8)
        let fdn = try Differential.eager { try Differential.decodeFoundation(ATProtocolUnknown.self, payload) }
        let nc = try Differential.eager { try Differential.decodeNewCodable(ATProtocolUnknown.self, payload) }
        #expect(fdn == nc)
        #expect(fdn.decoded(AppBskyFeedPost.self)?.text == "hi")
        #expect(nc.decoded(AppBskyFeedPost.self)?.text == "hi")

        // Trailing comma inside extraFields on a typed Lexicon record also agrees across backends.
        let withExtra = Data(#"{"$type":"app.bsky.feed.post","text":"hi","createdAt":"2026-04-01T00:00:00Z","extra":[1,]}"#.utf8)
        let postFdn = try Differential.decodeFoundation(AppBskyFeedPost.self, withExtra)
        let postNC = try Differential.decodeNewCodable(AppBskyFeedPost.self, withExtra)
        #expect(postFdn == postNC)
        #expect(postNC.extraFields["extra"] == .array([.integer(1)]))
    }
}

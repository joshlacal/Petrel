import Foundation
import SIMDSerialization
@testable import Petrel
import PetrelCore
import Testing

/// Empirical parity matrix for trailing-comma and malformed-comma handling across depths `0..64`:
/// - Foundation `JSONDecoder` (default, `allowsJSON5 == false`)
/// - Foundation `JSONSerialization` (default `options: []`)
/// - `swift-serialization` (`NewJSONDecoder`) typed decode, skip path (`ParserState.skipValue`),
///   `JSONPrimitive`, and raw-slice capture (`withRawJSONBytes`)
/// - Petrel `ATProtoData` and `ATProtocolUnknown` in `.eager`, `.lazy`, and `.lazy` + `decodeStrict`
///   modes on both Foundation and NewCodable backends (plus nested `PostView` and `extraFields`).
///
/// Policy locked in across ALL nesting depths `0..64` (including `4`, `5`, `16`, and `64`):
/// - Double trailing commas (`[1,,]`, `{"a":1,,}`) and leading/lone commas (`[,]`, `{,}`) are
///   REJECTED on every path and every depth.
/// - Registered `$type` typed records without `extraFields` (direct typed structs such as
///   `AppBskyFeedPost`, and eager `ATProtocolUnknown` hydrating a registered `$type` on the
///   hot typed path), regular typed arrays/dictionaries, skipped fields (`ParserState.skipValue`),
///   `JSONPrimitive`, and Foundation `JSONDecoder` / `JSONSerialization` remain **lenient** —
///   ACCEPTING a single trailing comma at every depth `0..64`.
/// - On NewCodable, `withRawJSONBytes`, plain `ATProtoData`, typed Lexicon `extraFields` (which
///   decode as `ATProtoData`), unregistered/fallback `ATProtocolUnknown` (eager unknown `$type`,
///   impure fallback, array, or scalar), and `.lazy` / `.lazy` + `decodeStrict` `ATProtocolUnknown`
///   are **strictly RFC 8259** — REJECTING trailing commas at EVERY depth `0..64` with no
///   depth-dependent split.
/// - On Foundation (pre-OS-26 fallback), `ATProtoData` and `ATProtocolUnknown` (eager, `.lazy`,
///   and `.lazy` + `decodeStrict`) accept single trailing commas at every depth `0..64`.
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

    /// Recursive typed JSON value used to exercise typed `JSONDecoder` and `NewJSONDecoder`
    /// container loops cleanly at arbitrary nesting depths (`4`, `5`, `16`, `64`).
    private enum DeepFoundationValue: Decodable, Equatable {
        case int(Int)
        case string(String)
        case array([Self])
        case object([String: Self])

        init(from decoder: Decoder) throws {
            let single = try decoder.singleValueContainer()
            if let i = try? single.decode(Int.self) {
                self = .int(i)
            } else if let s = try? single.decode(String.self) {
                self = .string(s)
            } else if let arr = try? single.decode([Self].self) {
                self = .array(arr)
            } else {
                self = try .object(single.decode([String: Self].self))
            }
        }
    }

    @available(macOS 26, iOS 26, tvOS 26, watchOS 26, visionOS 26, *)
    private enum DeepForkArray: JSONDecodable, Equatable {
        case int(Int)
        case array([Self])

        static func decode(
            from decoder: inout some JSONDecoderProtocol & ~Escapable
        ) throws(CodingError.Decoding) -> Self {
            if case let .success(v) = decoder.tryDecode({ d throws(CodingError.Decoding) in
                try d.decode(Int.self)
            }) {
                return .int(v)
            }
            var items: [Self] = []
            try decoder.decodeArray { arr throws(CodingError.Decoding) in
                try arr.decodeEachElement { elem throws(CodingError.Decoding) in
                    try items.append(elem.decode(Self.self))
                }
            }
            return .array(items)
        }
    }

    @available(macOS 26, iOS 26, tvOS 26, watchOS 26, visionOS 26, *)
    private enum DeepForkObject: JSONDecodable, Equatable {
        case int(Int)
        case string(String)
        case object([String: Self])

        static func decode(
            from decoder: inout some JSONDecoderProtocol & ~Escapable
        ) throws(CodingError.Decoding) -> Self {
            if case let .success(v) = decoder.tryDecode({ d throws(CodingError.Decoding) in
                try d.decode(Int.self)
            }) {
                return .int(v)
            }
            if case let .success(s) = decoder.tryDecode({ d throws(CodingError.Decoding) in
                try d.decode(String.self)
            }) {
                return .string(s)
            }
            var map: [String: Self] = [:]
            try decoder.decodeStruct { s throws(CodingError.Decoding) in
                try s.decodeEachKeyAndValue { key, val throws(CodingError.Decoding) in
                    map[key] = try val.decode(Self.self)
                    return false
                }
            }
            return .object(map)
        }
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

    // MARK: - Depth Builders

    private static func nestedArrays(depth: Int, leaf: String) -> String {
        precondition(depth >= 1)
        return String(repeating: "[", count: depth) + leaf + String(repeating: "]", count: depth)
    }

    private static func nestedArraysOuterTrailing(depth: Int) -> String {
        precondition(depth >= 2)
        return String(repeating: "[", count: depth) + "1" + String(repeating: "]", count: depth - 1) + ",]"
    }

    private static func nestedObjects(depth: Int, leaf: String) -> String {
        precondition(depth >= 1)
        let keys = ["a", "b", "c", "d", "e"]
        var out = ""
        for i in 0 ..< depth {
            let key = i < keys.count ? keys[i] : "a"
            out += "{\"\(key)\":"
        }
        out += leaf
        out += String(repeating: "}", count: depth)
        return out
    }

    private static func nestedObjectsOuterTrailing(depth: Int) -> String {
        precondition(depth >= 2)
        return String(repeating: #"{"a":"#, count: depth) + "1" + String(repeating: "}", count: depth - 1) + ",}"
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
        /// Pure registered core record with no `extraFields`: typed struct path (and eager
        /// `ATProtocolUnknown` pure core fast path) accepts single trailing commas on both backends.
        case bskyPostPure
        /// Registered core record carrying an unknown key (`extraFields` -> `ATProtoData`):
        /// Foundation accepts single trailing commas inside `extraFields`, while NewCodable
        /// strictly rejects them because `extraFields` decodes via `ATProtoData`.
        case bskyPostWithExtra
        case deepArray
        case deepObject
        case deepUnknownObj
    }

    private enum CommaClass {
        /// Strict RFC 8259 JSON: every path accepts.
        case strictValid
        /// Contains at least one single trailing comma (no double/lone commas):
        /// Foundation, fork regular typed/skip/`JSONPrimitive` paths accept;
        /// fork `withRawJSONBytes` and NewCodable `ATProtoData` / `ATProtocolUnknown` (eager
        /// fallback/array/scalar, `.lazy`, and `.lazy` + `decodeStrict`) strictly reject across
        /// every depth `0..64`.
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

        // Single trailing commas (shallow)
        MatrixCase(label: "array_trailing", json: #"[1,]"#, shape: .intArray, commaClass: .singleTrailingComma),
        MatrixCase(label: "object_trailing", json: #"{"a":1,}"#, shape: .intDict, commaClass: .singleTrailingComma),
        MatrixCase(label: "unreg_type_trailing", json: #"{"$type":"com.example.x","a":1,}"#, shape: .unregisteredTypedObj, commaClass: .singleTrailingComma),
        MatrixCase(
            label: "bsky_post_trailing",
            json: #"{"$type":"app.bsky.feed.post","text":"hi","createdAt":"2026-04-01T00:00:00Z",}"#,
            shape: .bskyPostPure,
            commaClass: .singleTrailingComma
        ),
        MatrixCase(
            label: "bsky_post_type_after_trailing_extra",
            json: #"{"extra":[1,],"$type":"app.bsky.feed.post","text":"hi","createdAt":"2026-04-01T00:00:00Z"}"#,
            shape: .bskyPostWithExtra,
            commaClass: .singleTrailingComma
        ),

        // Double / leading / lone commas (shallow)
        MatrixCase(label: "array_double_trailing", json: #"[1,,]"#, shape: .intArray, commaClass: .malformedComma),
        MatrixCase(label: "array_lone_comma", json: #"[,]"#, shape: .intArray, commaClass: .malformedComma),
        MatrixCase(label: "object_double_trailing", json: #"{"a":1,,}"#, shape: .intDict, commaClass: .malformedComma),
        MatrixCase(label: "object_lone_comma", json: #"{,}"#, shape: .intDict, commaClass: .malformedComma),
        MatrixCase(
            label: "bsky_post_type_after_double_extra",
            json: #"{"extra":[1,,],"$type":"app.bsky.feed.post","text":"hi","createdAt":"2026-04-01T00:00:00Z"}"#,
            shape: .bskyPostWithExtra,
            commaClass: .malformedComma
        ),

        // Nested trailing commas (depth 2)
        MatrixCase(label: "nested_obj_arr", json: #"{"a":[1,]}"#, shape: .nestedObjArr, commaClass: .singleTrailingComma),
        MatrixCase(label: "nested_arr_arr", json: #"[[1,],]"#, shape: .nestedArrArr, commaClass: .singleTrailingComma),
        MatrixCase(label: "nested_obj_obj", json: #"{"a":{"b":1,},}"#, shape: .nestedObjObj, commaClass: .singleTrailingComma),
        MatrixCase(label: "nested_arr_obj", json: #"[{"a":1,},]"#, shape: .nestedArrObj, commaClass: .singleTrailingComma),

        // Inside skipped fields (shallow)
        MatrixCase(label: "skipped_arr_trailing", json: #"{"skip":[1,],"keep":1}"#, shape: .skippedKeep, commaClass: .singleTrailingComma),
        MatrixCase(label: "skipped_obj_trailing", json: #"{"skip":{"x":1,},"keep":1}"#, shape: .skippedKeep, commaClass: .singleTrailingComma),
        MatrixCase(label: "skipped_arr_and_outer", json: #"{"skip":[1,],"keep":1,}"#, shape: .skippedKeep, commaClass: .singleTrailingComma),
        MatrixCase(label: "skipped_arr_double", json: #"{"skip":[1,,],"keep":1}"#, shape: .skippedKeep, commaClass: .malformedComma),
        MatrixCase(label: "skipped_obj_double", json: #"{"skip":{"x":1,,},"keep":1}"#, shape: .skippedKeep, commaClass: .malformedComma),
        MatrixCase(label: "skipped_arr_lone", json: #"{"skip":[,],"keep":1}"#, shape: .skippedKeep, commaClass: .malformedComma),
        MatrixCase(label: "skipped_obj_lone", json: #"{"skip":{,},"keep":1}"#, shape: .skippedKeep, commaClass: .malformedComma),

        // Deep nesting — depth 4
        MatrixCase(label: "deep_d4_arr_valid", json: #"[[[[1]]]]"#, shape: .deepArray, commaClass: .strictValid),
        MatrixCase(label: "deep_d4_arr_trailing", json: #"[[[[1,]]]]"#, shape: .deepArray, commaClass: .singleTrailingComma),
        MatrixCase(label: "deep_d4_arr_double", json: #"[[[[1,,]]]]"#, shape: .deepArray, commaClass: .malformedComma),
        MatrixCase(label: "deep_d4_obj_valid", json: #"{"a":{"b":{"c":{"d":1}}}}"#, shape: .deepObject, commaClass: .strictValid),
        MatrixCase(label: "deep_d4_obj_trailing", json: #"{"a":{"b":{"c":{"d":1,}}}}"#, shape: .deepObject, commaClass: .singleTrailingComma),
        MatrixCase(label: "deep_d4_obj_double", json: #"{"a":{"b":{"c":{"d":1,,}}}}"#, shape: .deepObject, commaClass: .malformedComma),
        MatrixCase(label: "deep_d4_skipped_arr_trailing", json: #"{"skip":[[[[1,]]]],"keep":1}"#, shape: .skippedKeep, commaClass: .singleTrailingComma),
        MatrixCase(label: "deep_d4_skipped_obj_trailing", json: #"{"skip":{"a":{"b":{"c":{"d":1,}}}},"keep":1}"#, shape: .skippedKeep, commaClass: .singleTrailingComma),
        MatrixCase(label: "deep_d4_skipped_arr_double", json: #"{"skip":[[[[1,,]]]],"keep":1}"#, shape: .skippedKeep, commaClass: .malformedComma),
        MatrixCase(label: "deep_d4_unknown_obj_trailing", json: #"{"$type":"com.example.x","a":{"b":{"c":{"d":1,}}}}"#, shape: .deepUnknownObj, commaClass: .singleTrailingComma),

        // Deep nesting — depth 5
        MatrixCase(label: "deep_d5_arr_valid", json: #"[[[[[1]]]]]"#, shape: .deepArray, commaClass: .strictValid),
        MatrixCase(label: "deep_d5_arr_trailing", json: #"[[[[[1,]]]]]"#, shape: .deepArray, commaClass: .singleTrailingComma),
        MatrixCase(label: "deep_d5_arr_double", json: #"[[[[[1,,]]]]]"#, shape: .deepArray, commaClass: .malformedComma),
        MatrixCase(label: "deep_d5_obj_valid", json: #"{"a":{"b":{"c":{"d":{"e":1}}}}}"#, shape: .deepObject, commaClass: .strictValid),
        MatrixCase(label: "deep_d5_obj_trailing", json: #"{"a":{"b":{"c":{"d":{"e":1,}}}}}"#, shape: .deepObject, commaClass: .singleTrailingComma),
        MatrixCase(label: "deep_d5_obj_double", json: #"{"a":{"b":{"c":{"d":{"e":1,,}}}}}"#, shape: .deepObject, commaClass: .malformedComma),
        MatrixCase(label: "deep_d5_skipped_arr_trailing", json: #"{"skip":[[[[[1,]]]]],"keep":1}"#, shape: .skippedKeep, commaClass: .singleTrailingComma),
        MatrixCase(label: "deep_d5_skipped_obj_trailing", json: #"{"skip":{"a":{"b":{"c":{"d":{"e":1,}}}}},"keep":1}"#, shape: .skippedKeep, commaClass: .singleTrailingComma),
        MatrixCase(label: "deep_d5_skipped_obj_double", json: #"{"skip":{"a":{"b":{"c":{"d":{"e":1,,}}}}},"keep":1}"#, shape: .skippedKeep, commaClass: .malformedComma),
        MatrixCase(label: "deep_d5_unknown_obj_trailing", json: #"{"$type":"com.example.x","a":{"b":{"c":{"d":{"e":1,}}}}}"#, shape: .deepUnknownObj, commaClass: .singleTrailingComma),

        // Deep nesting — depth 16
        MatrixCase(label: "deep_d16_arr_valid", json: nestedArrays(depth: 16, leaf: "1"), shape: .deepArray, commaClass: .strictValid),
        MatrixCase(label: "deep_d16_arr_trailing", json: nestedArrays(depth: 16, leaf: "1,"), shape: .deepArray, commaClass: .singleTrailingComma),
        MatrixCase(label: "deep_d16_arr_double", json: nestedArrays(depth: 16, leaf: "1,,"), shape: .deepArray, commaClass: .malformedComma),
        MatrixCase(label: "deep_d16_obj_valid", json: nestedObjects(depth: 16, leaf: "1"), shape: .deepObject, commaClass: .strictValid),
        MatrixCase(label: "deep_d16_obj_trailing", json: nestedObjects(depth: 16, leaf: "1,"), shape: .deepObject, commaClass: .singleTrailingComma),
        MatrixCase(label: "deep_d16_obj_double", json: nestedObjects(depth: 16, leaf: "1,,"), shape: .deepObject, commaClass: .malformedComma),
        MatrixCase(label: "deep_d16_skipped_arr_trailing", json: "{\"skip\":" + nestedArrays(depth: 15, leaf: "1,") + ",\"keep\":1}", shape: .skippedKeep, commaClass: .singleTrailingComma),
        MatrixCase(label: "deep_d16_skipped_obj_trailing", json: "{\"skip\":" + nestedObjects(depth: 15, leaf: "1,") + ",\"keep\":1}", shape: .skippedKeep, commaClass: .singleTrailingComma),
        MatrixCase(label: "deep_d16_unknown_obj_trailing", json: "{\"$type\":\"com.example.x\",\"a\":" + nestedObjects(depth: 15, leaf: "1,") + "}", shape: .deepUnknownObj, commaClass: .singleTrailingComma),

        // Deep nesting — depth 64 (exact `ATProtoData.maxDecodingDepth` boundary)
        MatrixCase(label: "deep_d64_arr_valid", json: nestedArrays(depth: 64, leaf: "1"), shape: .deepArray, commaClass: .strictValid),
        MatrixCase(label: "deep_d64_arr_trailing", json: nestedArrays(depth: 64, leaf: "1,"), shape: .deepArray, commaClass: .singleTrailingComma),
        MatrixCase(label: "deep_d64_arr_outer_trailing", json: nestedArraysOuterTrailing(depth: 64), shape: .deepArray, commaClass: .singleTrailingComma),
        MatrixCase(label: "deep_d64_arr_double", json: nestedArrays(depth: 64, leaf: "1,,"), shape: .deepArray, commaClass: .malformedComma),
        MatrixCase(label: "deep_d64_obj_valid", json: nestedObjects(depth: 64, leaf: "1"), shape: .deepObject, commaClass: .strictValid),
        MatrixCase(label: "deep_d64_obj_trailing", json: nestedObjects(depth: 64, leaf: "1,"), shape: .deepObject, commaClass: .singleTrailingComma),
        MatrixCase(label: "deep_d64_obj_outer_trailing", json: nestedObjectsOuterTrailing(depth: 64), shape: .deepObject, commaClass: .singleTrailingComma),
        MatrixCase(label: "deep_d64_obj_double", json: nestedObjects(depth: 64, leaf: "1,,"), shape: .deepObject, commaClass: .malformedComma),
        MatrixCase(label: "deep_d64_skipped_arr_trailing", json: "{\"skip\":" + nestedArrays(depth: 63, leaf: "1,") + ",\"keep\":1}", shape: .skippedKeep, commaClass: .singleTrailingComma),
        MatrixCase(label: "deep_d64_skipped_obj_trailing", json: "{\"skip\":" + nestedObjects(depth: 63, leaf: "1,") + ",\"keep\":1}", shape: .skippedKeep, commaClass: .singleTrailingComma),
        MatrixCase(label: "deep_d64_skipped_arr_double", json: "{\"skip\":" + nestedArrays(depth: 63, leaf: "1,,") + ",\"keep\":1}", shape: .skippedKeep, commaClass: .malformedComma),
        MatrixCase(label: "deep_d64_unknown_obj_trailing", json: "{\"$type\":\"com.example.x\",\"a\":" + nestedObjects(depth: 63, leaf: "1,") + "}", shape: .deepUnknownObj, commaClass: .singleTrailingComma),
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
            case .bskyPostPure, .bskyPostWithExtra:
                _ = try decoder.decode(AppBskyFeedPost.self, from: data)
            case .deepArray, .deepObject, .deepUnknownObj:
                _ = try decoder.decode(DeepFoundationValue.self, from: data)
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
            case .bskyPostPure, .bskyPostWithExtra:
                _ = try decoder.decode(AppBskyFeedPost.self, fromData: data)
            case .deepArray:
                _ = try decoder.decode(DeepForkArray.self, fromData: data)
            case .deepObject, .deepUnknownObj:
                _ = try decoder.decode(DeepForkObject.self, fromData: data)
            }
        }
    }

    @available(macOS 26, iOS 26, tvOS 26, watchOS 26, visionOS 26, *)
    private static func runForkSkipDirect(_ c: MatrixCase) -> Bool {
        let data = Data(c.json.utf8)
        let decoder = NewJSONDecoder()
        return succeeds {
            switch c.shape {
            case .intArray, .nestedArrArr, .nestedArrObj, .deepArray:
                _ = try decoder.decode(ForkSkipAllArray.self, fromData: data)
            case .intDict, .nestedObjArr, .nestedObjObj, .unregisteredTypedObj, .bskyPostPure, .bskyPostWithExtra, .deepObject, .deepUnknownObj:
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
    @Test("Full trailing-comma matrix across Foundation, fork, and Petrel backends (depths 0..64)")
    func fullMatrix() throws {
        #expect(JSONDecoder().allowsJSON5 == false)

        // Run on a large stack so recursive `DeepFoundationValue` / `DeepForkArray` / `DeepForkObject`
        // helpers comfortably test depth 64 even in unoptimized Debug builds; Petrel's iterative
        // `ATProtoData` / `ATProtocolUnknown` depth-64 default-stack safety is additionally
        // verified in `ATProtoDataStackDepthTests`.
        try onLargeStack {
            for c in Self.matrixCases {
                let data = Data(c.json.utf8)
                let expectTolerant = c.commaClass != .malformedComma
                let expectStrict = c.commaClass == .strictValid
                // `bskyPostWithExtra` routes unknown `extra` through `ATProtoData` (`extraFields`),
                // which is strictly RFC 8259 on NewCodable; all other typed shapes use regular
                // container loops / `JSONPrimitive` which accept single trailing commas.
                let expectForkTyped = c.shape == .bskyPostWithExtra ? expectStrict : expectTolerant
                // Eager `ATProtocolUnknown` on NewCodable hydrates pure registered core records
                // (without `extraFields`) through the typed struct fast path (`expectTolerant`);
                // every fallback/unregistered/array/scalar/extraFields path routes through
                // `ATProtoData` and strictly rejects trailing commas at every depth `0..64`.
                let expectEagerNC = c.shape == .bskyPostPure ? expectTolerant : expectStrict

                // 1. Foundation JSONDecoder & JSONSerialization
                #expect(Self.runFoundationJSONDecoder(c) == expectTolerant, "\(c.label): Foundation JSONDecoder")
                #expect(Self.runFoundationJSONSerialization(c) == expectTolerant, "\(c.label): Foundation JSONSerialization")

                // 2. Fork typed decode, skip path (direct and wrapped), JSONPrimitive, raw-slice
                #expect(Self.runForkTyped(c) == expectForkTyped, "\(c.label): fork typed")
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

                // 3. Petrel ATProtocolUnknown — eager
                let eagerFdn = Result { try Differential.eager { try Differential.decodeFoundation(ATProtocolUnknown.self, data) } }
                let eagerNC = Result { try Differential.eager { try Differential.decodeNewCodable(ATProtocolUnknown.self, data) } }
                #expect(((try? eagerFdn.get()) != nil) == expectTolerant, "\(c.label): ATProtocolUnknown eager Foundation")
                #expect(((try? eagerNC.get()) != nil) == expectEagerNC, "\(c.label): ATProtocolUnknown eager NewCodable")
                if case let .success(a) = eagerFdn, case let .success(b) = eagerNC {
                    #expect(a == b, "\(c.label): eager Foundation and NewCodable decoded values must match")
                }

                // 4. Petrel ATProtocolUnknown — lazy (uniformly strict on NewCodable at every depth 0..64)
                let lazyFdn = Self.succeeds { _ = try Differential.lazy { try Differential.decodeFoundation(ATProtocolUnknown.self, data) } }
                let lazyNC = Self.succeeds { _ = try Differential.lazy { try Differential.decodeNewCodable(ATProtocolUnknown.self, data) } }
                #expect(lazyFdn == expectTolerant, "\(c.label): ATProtocolUnknown lazy Foundation")
                #expect(lazyNC == expectStrict, "\(c.label): ATProtocolUnknown lazy NewCodable")

                // 5. Petrel ATProtocolUnknown — lazy + decodeStrict (uniformly strict on NewCodable at every depth 0..64)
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
                #expect(lazyStrictNC == expectStrict, "\(c.label): ATProtocolUnknown lazy+strict NewCodable")

                // 6. Petrel ATProtoData (Foundation accepts single trailing commas at 0..64;
                //    NewCodable strictly rejects trailing commas uniformly at every depth 0..64)
                let dataFdn = Result { try Differential.decodeFoundation(ATProtoData.self, data) }
                let dataNC = Result { try Differential.decodeNewCodable(ATProtoData.self, data) }
                #expect(((try? dataFdn.get()) != nil) == expectTolerant, "\(c.label): ATProtoData Foundation")
                #expect(((try? dataNC.get()) != nil) == expectStrict, "\(c.label): ATProtoData NewCodable")
                if case let .success(a) = dataFdn, case let .success(b) = dataNC {
                    #expect(a == b, "\(c.label): ATProtoData Foundation and NewCodable values must match")
                }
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
    @Test("Nested unregistered ATProtocolUnknown in PostView strictly rejects trailing commas in .eager and .lazy on NewCodable")
    func nestedUnknownInPostView() throws {
        let cid = "bafyreidh754j3y7isnikzv2itrkywmhrfqcx646hl6w5r62wqecioychoi"

        // Trailing comma inside the nested unregistered ATProtocolUnknown `record` (shallow & deep):
        // Foundation accepts in eager and lazy; NewCodable uniformly rejects in both eager and lazy.
        let innerPayloads: [(String, String)] = [
            ("shallow", #"{"$type":"com.example.x","a":1,}"#),
            ("depth5", #"{"$type":"com.example.x","a":{"b":{"c":{"d":{"e":1,}}}}}"#),
            ("depth16", "{\"$type\":\"com.example.x\",\"a\":" + Self.nestedObjects(depth: 15, leaf: "1,") + "}"),
        ]
        for (label, recordJSON) in innerPayloads {
            let innerTrailing = Data("""
            {"uri":"at://did:plc:z72i7hdynmk6r22z27h6tvur/app.bsky.feed.post/3lahs2x7c2c2a",
             "cid":"\(cid)",
             "author":{"did":"did:plc:z72i7hdynmk6r22z27h6tvur","handle":"bsky.app"},
             "record":\(recordJSON),
             "indexedAt":"2026-04-01T00:00:01Z"}
            """.utf8)
            _ = try Differential.eager { try Differential.decodeFoundation(AppBskyFeedDefs.PostView.self, innerTrailing) }
            _ = try Differential.lazy { try Differential.decodeFoundation(AppBskyFeedDefs.PostView.self, innerTrailing) }
            #expect(throws: (any Error).self, "\(label): eager NewCodable must reject trailing comma in fallback record") {
                _ = try Differential.eager { try Differential.decodeNewCodable(AppBskyFeedDefs.PostView.self, innerTrailing) }
            }
            #expect(throws: (any Error).self, "\(label): lazy NewCodable must reject trailing comma in record") {
                _ = try Differential.lazy { try Differential.decodeNewCodable(AppBskyFeedDefs.PostView.self, innerTrailing) }
            }
            #expect(throws: (any Error).self, "\(label): lazy+strict NewCodable must reject trailing comma in record") {
                _ = try Differential.lazy { try ATProtoDecoding.decodeStrict(AppBskyFeedDefs.PostView.self, from: innerTrailing) }
            }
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
    @Test("Eager core record without extraFields accepts trailing comma; extraFields strictly rejects on NewCodable at all depths")
    func eagerCoreRecordAndExtraFieldsTrailingCommaPolicy() throws {
        // Pure registered core record (no extraFields): eager hydration uses the typed struct path
        // on both backends, while lazy and lazy+strict reject on NewCodable.
        let payload = Data(#"{"$type":"app.bsky.feed.post","text":"hi","createdAt":"2026-04-01T00:00:00Z",}"#.utf8)
        let fdn = try Differential.eager { try Differential.decodeFoundation(ATProtocolUnknown.self, payload) }
        let nc = try Differential.eager { try Differential.decodeNewCodable(ATProtocolUnknown.self, payload) }
        #expect(fdn == nc)
        #expect(fdn.decoded(AppBskyFeedPost.self)?.text == "hi")
        #expect(nc.decoded(AppBskyFeedPost.self)?.text == "hi")
        #expect(throws: (any Error).self) {
            _ = try Differential.lazy { try Differential.decodeNewCodable(ATProtocolUnknown.self, payload) }
        }
        #expect(throws: (any Error).self) {
            _ = try Differential.lazy { try ATProtoDecoding.decodeStrict(ATProtocolUnknown.self, from: payload) }
        }

        // Trailing comma inside `extraFields` (which decode as `ATProtoData`): Foundation accepts,
        // NewCodable strictly rejects at both shallow and deep nesting levels.
        let extraPayloads: [(String, String)] = [
            ("shallow_extra", #"{"$type":"app.bsky.feed.post","text":"hi","createdAt":"2026-04-01T00:00:00Z","extra":[1,]}"#),
            ("depth5_extra", #"{"$type":"app.bsky.feed.post","text":"hi","createdAt":"2026-04-01T00:00:00Z","extra":[[[[[1,]]]]]}"#),
        ]
        for (label, json) in extraPayloads {
            let data = Data(json.utf8)
            let postFdn = try Differential.decodeFoundation(AppBskyFeedPost.self, data)
            #expect(postFdn.text == "hi")
            #expect(throws: (any Error).self, "\(label): AppBskyFeedPost NewCodable must reject trailing comma in extraFields") {
                _ = try Differential.decodeNewCodable(AppBskyFeedPost.self, data)
            }
            #expect(throws: (any Error).self, "\(label): eager ATProtocolUnknown NewCodable must reject trailing comma in extraFields") {
                _ = try Differential.eager { try Differential.decodeNewCodable(ATProtocolUnknown.self, data) }
            }
            #expect(throws: (any Error).self, "\(label): lazy ATProtocolUnknown NewCodable must reject trailing comma in extraFields") {
                _ = try Differential.lazy { try Differential.decodeNewCodable(ATProtocolUnknown.self, data) }
            }
        }
    }

    @available(macOS 26, iOS 26, tvOS 26, watchOS 26, visionOS 26, *)
    @Test("Registered $type in eager ATProtocolUnknown stays lenient on both backends, contrasting with unregistered $type strict rejection at depths 0..64")
    func registeredTypeLenientVsUnregisteredTypeStrictContrast() throws {
        let cid = "bafyreidh754j3y7isnikzv2itrkywmhrfqcx646hl6w5r62wqecioychoi"

        // 1. Registered `$type` (`app.bsky.feed.post`, no `extraFields`):
        //    Both NewCodable and Foundation ACCEPT a single trailing comma on the hot typed path
        //    (direct `AppBskyFeedPost`, top-level eager `ATProtocolUnknown`, and nested `PostView.record`),
        //    including trailing commas inside typed nested arrays such as `langs`.
        let registeredPayloads: [(String, String)] = [
            ("outer_trailing", #"{"$type":"app.bsky.feed.post","text":"hello","createdAt":"2026-04-01T00:00:00Z",}"#),
            ("typed_array_trailing", #"{"$type":"app.bsky.feed.post","text":"hello","langs":["en",],"createdAt":"2026-04-01T00:00:00Z",}"#),
        ]
        for (label, json) in registeredPayloads {
            let data = Data(json.utf8)

            // Direct typed decode: lenient on both backends.
            let directFdn = try Differential.decodeFoundation(AppBskyFeedPost.self, data)
            let directNC = try Differential.decodeNewCodable(AppBskyFeedPost.self, data)
            #expect(directFdn == directNC, "\(label): direct AppBskyFeedPost parity")
            #expect(directNC.text == "hello", "\(label)")

            // Eager ATProtocolUnknown: hydrates on the typed hot path -> lenient on both backends.
            let eagerFdn = try Differential.eager { try Differential.decodeFoundation(ATProtocolUnknown.self, data) }
            let eagerNC = try Differential.eager { try Differential.decodeNewCodable(ATProtocolUnknown.self, data) }
            #expect(eagerFdn == eagerNC, "\(label): eager registered ATProtocolUnknown parity")
            #expect(eagerNC.decoded(AppBskyFeedPost.self) == directNC, "\(label): hydrated typed record")

            // Nested inside PostView.record (eager): lenient on both backends.
            let postViewJSON = Data("""
            {"uri":"at://did:plc:z72i7hdynmk6r22z27h6tvur/app.bsky.feed.post/3lahs2x7c2c2a",
             "cid":"\(cid)",
             "author":{"did":"did:plc:z72i7hdynmk6r22z27h6tvur","handle":"bsky.app"},
             "record":\(json),
             "indexedAt":"2026-04-01T00:00:01Z"}
            """.utf8)
            let pvFdn = try Differential.eager { try Differential.decodeFoundation(AppBskyFeedDefs.PostView.self, postViewJSON) }
            let pvNC = try Differential.eager { try Differential.decodeNewCodable(AppBskyFeedDefs.PostView.self, postViewJSON) }
            #expect(pvFdn == pvNC, "\(label): nested registered PostView.record parity")
            #expect(pvNC.record.decoded(AppBskyFeedPost.self) == directNC, "\(label): nested hydrated post")

            // Contrast: `.lazy` raw-slice capture STILL strictly rejects trailing commas on NewCodable.
            #expect(throws: (any Error).self, "\(label): lazy registered ATProtocolUnknown rejects on NewCodable") {
                _ = try Differential.lazy { try Differential.decodeNewCodable(ATProtocolUnknown.self, data) }
            }
            #expect(throws: (any Error).self, "\(label): lazy+strict registered ATProtocolUnknown rejects on NewCodable") {
                _ = try Differential.lazy { try ATProtoDecoding.decodeStrict(ATProtocolUnknown.self, from: data) }
            }
            _ = try Differential.lazy { try Differential.decodeFoundation(ATProtocolUnknown.self, data) }
        }

        // 2. Direct contrast — Unregistered `$type` (`com.example.unregistered`):
        //    Routes through `ATProtoData._decodeIteratively` on NewCodable and strictly REJECTS
        //    trailing commas at every nesting depth `0..64` (eager, lazy, strict-lazy, and plain
        //    `ATProtoData`), while Foundation accepts them.
        try onLargeStack {
            for depth in [0, 1, 4, 5, 16, 63] {
                let json = depth == 0
                    ? #"{"$type":"com.example.unregistered","a":1,}"#
                    : #"{"$type":"com.example.unregistered","nested":"# + Self.nestedObjects(depth: depth, leaf: "1,") + "}"
                let data = Data(json.utf8)

                // Foundation accepts at every legal depth 1..64.
                let fdEager = try Differential.eager { try Differential.decodeFoundation(ATProtocolUnknown.self, data) }
                let fdLazy = try Differential.lazy { try Differential.decodeFoundation(ATProtocolUnknown.self, data) }
                let fdData = try Differential.decodeFoundation(ATProtoData.self, data)
                #expect(try fdEager.toData() == fdData, "depth \(depth): Foundation eager matches ATProtoData")
                #expect(try fdLazy.toData() == fdData, "depth \(depth): Foundation lazy matches ATProtoData")

                // NewCodable strictly rejects across eager, lazy, lazy+strict, and ATProtoData.
                #expect(throws: (any Error).self, "depth \(depth): eager unregistered ATProtocolUnknown rejects on NewCodable") {
                    _ = try Differential.eager { try Differential.decodeNewCodable(ATProtocolUnknown.self, data) }
                }
                #expect(throws: (any Error).self, "depth \(depth): lazy unregistered ATProtocolUnknown rejects on NewCodable") {
                    _ = try Differential.lazy { try Differential.decodeNewCodable(ATProtocolUnknown.self, data) }
                }
                #expect(throws: (any Error).self, "depth \(depth): lazy+strict unregistered ATProtocolUnknown rejects on NewCodable") {
                    _ = try Differential.lazy { try ATProtoDecoding.decodeStrict(ATProtocolUnknown.self, from: data) }
                }
                #expect(throws: (any Error).self, "depth \(depth): ATProtoData rejects on NewCodable") {
                    _ = try Differential.decodeNewCodable(ATProtoData.self, data)
                }
            }
        }
    }
}

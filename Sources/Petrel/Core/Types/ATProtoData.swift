import Foundation
import PetrelCore
import SwiftCBOR

/// A pure AT Protocol Data Model value (`https://atproto.com/specs/data-model`).
///
/// Represents arbitrary untyped JSON / DAG-CBOR data — used for undeclared
/// `extraFields` on generated Lexicon types, freeform objects (`type: "object"`
/// without declared properties), and raw fallback payloads inside ``ATProtocolUnknown``.
///
/// Unlike legacy `ATProtocolValueContainer`, `ATProtoData` performs **zero**
/// global `$type` registry lookups, **zero** existential boxing, and **zero**
/// speculative typed-decode rewinds. Only `.link` is `indirect`, keeping the
/// enum at 17 bytes (stride 24) on Apple platforms so it fits inline in existential buffers
/// and collections. On Linux, Foundation's `Data` is 24 bytes, so the enum is 25 bytes (stride 32).
public enum ATProtoData: ATProtocolCodable, ATProtocolValue, Sendable, Hashable {
    case null
    case bool(Bool)
    case integer(Int)
    /// A fractional JSON number in an untyped position. Only lenient JSON decoding
    /// produces it so payloads from non-conforming peers still decode; strict decoding
    /// refuses it, and DAG-CBOR encoding throws `DAGCBORError.floatingPointNotAllowed`.
    /// Numbers with an exact integer value (`1.0`, `2e2`) decode as `.integer`.
    case float(Double)
    case string(String)
    case bytes(Bytes)
    indirect case link(ATProtoLink)
    case array([ATProtoData])
    case object([String: ATProtoData])

    public static let typeIdentifier = ""

    /// Maximum container nesting depth accepted while decoding untyped data.
    ///
    /// Decoding `ATProtoData` directly throws past this depth. An ``ATProtocolUnknown`` slot
    /// (a record inside a response) stores an ``ATProtocolDecodingFailure`` placeholder instead,
    /// so one over-deep record cannot fail the response that carries it; strict decoding throws.
    public static let maxDecodingDepth = 64

    // MARK: - Ergonomic Accessors

    public var isNull: Bool {
        if case .null = self { return true }
        return false
    }

    public var boolValue: Bool? {
        if case let .bool(v) = self { return v }
        return nil
    }

    public var intValue: Int? {
        if case let .integer(v) = self { return v }
        return nil
    }

    public var doubleValue: Double? {
        switch self {
        case let .float(v): return v
        case let .integer(v): return Double(v)
        default: return nil
        }
    }

    public var stringValue: String? {
        if case let .string(v) = self { return v }
        return nil
    }

    public var bytesValue: Bytes? {
        if case let .bytes(v) = self { return v }
        return nil
    }

    public var linkValue: ATProtoLink? {
        if case let .link(v) = self { return v }
        return nil
    }

    public var arrayValue: [ATProtoData]? {
        if case let .array(v) = self { return v }
        return nil
    }

    public var objectValue: [String: ATProtoData]? {
        if case let .object(v) = self { return v }
        return nil
    }

    /// The `$type` discriminator string if this value is an object carrying a string `$type`.
    public var typeIdentifier: String? {
        if case let .object(dict) = self, case let .string(tag)? = dict["$type"] {
            return tag
        }
        return nil
    }

    public subscript(key: String) -> ATProtoData? {
        if case let .object(dict) = self {
            return dict[key]
        }
        return nil
    }

    public subscript(index: Int) -> ATProtoData? {
        if case let .array(arr) = self, arr.indices.contains(index) {
            return arr[index]
        }
        return nil
    }

    /// Decodes this untyped data tree into `T` directly in memory without
    /// serializing through JSON.
    public func decode<T: Decodable>(
        as _: T.Type = T.self,
        strict: Bool = false
    ) throws -> T {
        if T.self == ATProtoData.self {
            return self as! T
        }
        let decoder = ATProtoDataDecoder(
            value: self,
            userInfo: strict ? [.atprotoStrictDecoding: true] : [:]
        )
        return try T(from: decoder)
    }

    // MARK: - Foundation Codable

    public init(from decoder: Decoder) throws {
        _PetrelPureDecodeScope.markImpure()
        if let memDecoder = decoder as? ATProtoDataDecoder {
            self = memDecoder.value
            return
        }
        try self.init(_from: decoder, depth: 0)
    }

    private init(_from decoder: Decoder, depth: Int) throws {
        // Try keyed object first.
        if let keyed = try? decoder.container(keyedBy: LexiconCodingKey.self) {
            guard depth < Self.maxDecodingDepth else {
                try Self._throwFoundationDepthExceeded(at: decoder.codingPath)
            }
            let keys = keyed.allKeys
            if keys.count == 1, let onlyKey = keys.first,
               let special = try Self._decodeFoundationSpecialSingleKey(onlyKey.stringValue, from: decoder)
            {
                self = special
                return
            }
            var dict: [String: ATProtoData] = [:]
            dict.reserveCapacity(keys.count)
            for key in keys {
                if try keyed.decodeNil(forKey: key) {
                    dict[key.stringValue] = .null
                } else {
                    let childDecoder = try keyed.superDecoder(forKey: key)
                    dict[key.stringValue] = try ATProtoData(_from: childDecoder, depth: depth + 1)
                }
            }
            self = .object(dict)
            return
        }

        // Try unkeyed array.
        if var unkeyed = try? decoder.unkeyedContainer() {
            guard depth < Self.maxDecodingDepth else {
                try Self._throwFoundationDepthExceeded(at: decoder.codingPath)
            }
            var arr: [ATProtoData] = []
            if let count = unkeyed.count {
                arr.reserveCapacity(count)
            }
            while !unkeyed.isAtEnd {
                if try unkeyed.decodeNil() {
                    arr.append(.null)
                } else {
                    let childDecoder = try unkeyed.superDecoder()
                    try arr.append(ATProtoData(_from: childDecoder, depth: depth + 1))
                }
            }
            self = .array(arr)
            return
        }

        // Single scalar value (leaf — outlined so scalar locals never bloat recursive container frames).
        self = try Self._decodeFoundationScalar(from: decoder)
    }

    @inline(never)
    private static func _throwFoundationDepthExceeded(at codingPath: [CodingKey]) throws -> Never {
        throw DecodingError.dataCorrupted(
            DecodingError.Context(
                codingPath: codingPath,
                debugDescription: "ATProtoData nesting depth exceeded \(maxDecodingDepth)",
                underlyingError: _NestingDepthExceeded()
            )
        )
    }

    @inline(never)
    private static func _decodeFoundationSpecialSingleKey(
        _ key: String,
        from decoder: Decoder
    ) throws -> ATProtoData? {
        switch key {
        case "$link":
            return try .link(ATProtoLink(from: decoder))
        case "$bytes":
            return try .bytes(Bytes(from: decoder))
        default:
            return nil
        }
    }

    @inline(never)
    private static func _decodeFoundationScalar(from decoder: Decoder) throws -> ATProtoData {
        let isStrict = decoder.isATProtoStrictDecoding
        let single = try decoder.singleValueContainer()
        if single.decodeNil() {
            return .null
        }
        if let boolVal = try? single.decode(Bool.self) {
            return .bool(boolVal)
        }
        if let strVal = try? single.decode(String.self) {
            return .string(strVal)
        }
        if let intVal = try? single.decode(Int.self) {
            return .integer(intVal)
        }
        if let uintVal = try? single.decode(UInt64.self) {
            if let exact = Int(exactly: uintVal) {
                return .integer(exact)
            }
            throw DecodingError.dataCorruptedError(
                in: single,
                debugDescription: "Unsigned integer \(uintVal) exceeds the signed 64-bit integer range"
            )
        }
        if let doubleVal = try? single.decode(Double.self) {
            guard doubleVal.isFinite else {
                throw DecodingError.dataCorruptedError(
                    in: single,
                    debugDescription: "Non-finite JSON number"
                )
            }
            if doubleVal == doubleVal.rounded(.towardZero) {
                // Only integers inside IEEE-754's exact 53-bit integer range can be
                // trusted after `single.decode(Int.self)` failed; values outside that
                // range (such as `-9223372036854775809`) round to `Double(Int.min)`.
                if abs(doubleVal) < 9_007_199_254_740_992, let exact = Int(exactly: doubleVal) {
                    return .integer(exact)
                }
                throw DecodingError.dataCorruptedError(
                    in: single,
                    debugDescription: "Integer \(doubleVal) exceeds the signed 64-bit integer range"
                )
            }
            if isStrict {
                throw DecodingError.dataCorruptedError(
                    in: single,
                    debugDescription: "Floating-point number \(doubleVal) is not allowed in strict AT Protocol decoding"
                )
            }
            return .float(doubleVal)
        }
        throw DecodingError.dataCorruptedError(
            in: single,
            debugDescription: "Unsupported value in ATProtoData"
        )
    }

    public func encode(to encoder: Encoder) throws {
        switch self {
        case .null:
            var container = encoder.singleValueContainer()
            try container.encodeNil()
        case let .bool(v):
            var container = encoder.singleValueContainer()
            try container.encode(v)
        case let .integer(v):
            var container = encoder.singleValueContainer()
            try container.encode(v)
        case let .float(v):
            var container = encoder.singleValueContainer()
            try container.encode(v)
        case let .string(v):
            var container = encoder.singleValueContainer()
            try container.encode(v)
        case let .bytes(v):
            var container = encoder.singleValueContainer()
            try container.encode(v)
        case let .link(v):
            var container = encoder.singleValueContainer()
            try container.encode(v)
        case let .array(arr):
            var container = encoder.unkeyedContainer()
            for item in arr {
                try container.encode(item)
            }
        case let .object(dict):
            var container = encoder.container(keyedBy: LexiconCodingKey.self)
            for (k, v) in dict {
                try container.encode(v, forKey: LexiconCodingKey(k))
            }
        }
    }

    // MARK: - DAG-CBOR

    public func toCBORValue() throws -> Any {
        switch self {
        case .null:
            return NSNull()
        case let .bool(v):
            return v
        case let .integer(v):
            return v
        case .float:
            throw DAGCBORError.floatingPointNotAllowed
        case let .string(v):
            return v
        case let .bytes(v):
            return try v.toCBORValue()
        case let .link(v):
            return try v.toCBORValue()
        case let .array(arr):
            return try arr.map { try $0.toCBORValue() }
        case let .object(dict):
            var map = OrderedCBORMap(minimumCapacity: dict.count)
            for (k, v) in dict {
                try map.append(key: k, value: v.toCBORValue())
            }
            return map
        }
    }

    /// Converts an in-memory `toCBORValue()` return tree into pure `ATProtoData`.
    public static func fromCBORValue(_ value: Any) -> ATProtoData {
        let valueType = type(of: value)
        if valueType == String.self {
            return .string(value as! String)
        }
        if valueType == OrderedCBORMap.self {
            let map = value as! OrderedCBORMap
            var dict = [String: ATProtoData](minimumCapacity: map.entries.count)
            for entry in map.entries {
                dict[entry.key] = fromCBORValue(entry.value)
            }
            return .object(dict)
        }
        if valueType == [Any].self {
            return .array((value as! [Any]).map(fromCBORValue))
        }
        if valueType == Int.self {
            return .integer(value as! Int)
        }
        if valueType == CIDAsLink.self {
            let link = value as! CIDAsLink
            switch link.representation {
            case .link: return .link(ATProtoLink(cid: link.cid))
            case .string: return .string(link.cid.string)
            }
        }
        if valueType == Bool.self {
            return .bool(value as! Bool)
        }

        switch value {
        case let data as ATProtoData:
            return data
        case let unknown as ATProtocolUnknown:
            return (try? unknown.toData()) ?? .null
        case let map as OrderedCBORMap:
            var dict = [String: ATProtoData](minimumCapacity: map.entries.count)
            for entry in map.entries {
                dict[entry.key] = fromCBORValue(entry.value)
            }
            return .object(dict)
        case let dictionary as [String: Any]:
            var dict = [String: ATProtoData](minimumCapacity: dictionary.count)
            for (k, v) in dictionary {
                dict[k] = fromCBORValue(v)
            }
            return .object(dict)
        case let array as [Any]:
            return .array(array.map(fromCBORValue))
        case let string as String:
            return .string(string)
        case let int as Int:
            return .integer(int)
        case let int64 as Int64:
            return .integer(Int(int64))
        case let int32 as Int32:
            return .integer(Int(int32))
        case let int16 as Int16:
            return .integer(Int(int16))
        case let int8 as Int8:
            return .integer(Int(int8))
        case let uint as UInt:
            return uint <= UInt(Int.max) ? .integer(Int(uint)) : .string(String(uint))
        case let uint64 as UInt64:
            return uint64 <= UInt64(Int.max) ? .integer(Int(uint64)) : .string(String(uint64))
        case let uint32 as UInt32:
            return .integer(Int(uint32))
        case let uint16 as UInt16:
            return .integer(Int(uint16))
        case let uint8 as UInt8:
            return .integer(Int(uint8))
        case let bool as Bool:
            return .bool(bool)
        case let double as Double:
            return .float(double)
        case is NSNull:
            return .null
        case let link as ATProtoLink:
            return .link(link)
        case let cid as CID:
            return .link(ATProtoLink(cid: cid))
        case let bytes as Bytes:
            return .bytes(bytes)
        case let data as Data:
            return .bytes(Bytes(data: data))
        case let cidValue as CIDAsLink:
            switch cidValue.representation {
            case .link: return .link(ATProtoLink(cid: cidValue.cid))
            case .string: return .string(cidValue.cid.string)
            }
        case let uri as ATProtocolURI:
            return .string(uri.uriString())
        case let val as any DAGCBOREncodable:
            if let innerCBOR = try? val.toCBORValue() {
                return fromCBORValue(innerCBOR)
            }
            return .null
        default:
            return .null
        }
    }

    /// Decodes a SwiftCBOR `CBOR` AST directly into pure `ATProtoData` (no registry lookup).
    public static func fromCBOR(
        _ item: CBOR,
        stringifyUnsignedAboveIntMax: Bool = false
    ) throws -> ATProtoData {
        try _fromCBOR(item, stringifyUnsignedAboveIntMax: stringifyUnsignedAboveIntMax, depth: 0)
    }

    private static func _fromCBOR(
        _ item: CBOR,
        stringifyUnsignedAboveIntMax: Bool,
        depth: Int
    ) throws -> ATProtoData {
        guard depth <= maxDecodingDepth else {
            throw DAGCBORError.decodingFailed("CBOR nesting depth exceeded \(maxDecodingDepth)")
        }
        switch item {
        case let .utf8String(string):
            return .string(string)

        case let .unsignedInt(uint):
            if uint <= UInt64(Int.max) {
                return .integer(Int(uint))
            } else if stringifyUnsignedAboveIntMax {
                return .string(String(uint))
            } else {
                throw DecodingError.dataCorrupted(
                    DecodingError.Context(
                        codingPath: [],
                        debugDescription: "Unsigned integer \(uint) exceeds the signed 64-bit integer range"
                    )
                )
            }

        case let .negativeInt(argument):
            guard argument <= UInt64(Int64.max) else {
                throw DAGCBORError.decodingFailed(
                    "CBOR negative integer argument exceeds the Int64 decoding boundary"
                )
            }
            return .integer(Int(-Int64(argument) - 1))

        case let .boolean(bool):
            return .bool(bool)

        case .null:
            return .null

        case let .byteString(bytes):
            return .bytes(Bytes(data: Data(bytes)))

        case let .tagged(tag, value):
            if tag.rawValue == 42 {
                guard case let .byteString(bytes) = value, bytes.count > 0, bytes[0] == 0x00 else {
                    throw DAGCBORError.invalidCIDEncoding("Tag 42 payload must be bytes starting with 0x00")
                }
                let cid = try CID(bytes: Data(bytes.dropFirst()))
                return .link(ATProtoLink(cid: cid))
            }
            throw DAGCBORError.unsupportedType("Unsupported CBOR tag: \(tag.rawValue)")

        case let .array(array):
            var result: [ATProtoData] = []
            result.reserveCapacity(array.count)
            for element in array {
                try result.append(_fromCBOR(element, stringifyUnsignedAboveIntMax: stringifyUnsignedAboveIntMax, depth: depth + 1))
            }
            return .array(result)

        case let .map(dict):
            var decodedDict = [String: ATProtoData](minimumCapacity: dict.count)
            for (key, value) in dict {
                guard case let .utf8String(keyString) = key else {
                    throw DAGCBORError.invalidMapKey
                }
                decodedDict[keyString] = try _fromCBOR(
                    value,
                    stringifyUnsignedAboveIntMax: stringifyUnsignedAboveIntMax,
                    depth: depth + 1
                )
            }
            if decodedDict.count == 1 {
                if let linkVal = decodedDict["$link"] {
                    guard case let .string(cidString) = linkVal else {
                        throw DAGCBORError.decodingFailed("Invalid $link value; expected string")
                    }
                    return try .link(ATProtoLink(cid: CID.parse(cidString)))
                }
                if let bytesVal = decodedDict["$bytes"] {
                    guard case let .string(base64String) = bytesVal else {
                        throw DAGCBORError.decodingFailed("Invalid $bytes value; expected base64 string")
                    }
                    guard let data = Bytes.decodeRFC4648Base64(base64String) else {
                        throw DAGCBORError.decodingFailed("Invalid base64 in exact $bytes object")
                    }
                    return .bytes(Bytes(data: data))
                }
            }
            return .object(decodedDict)

        case .simple, .date, .half, .float, .double, .break, .undefined:
            throw DAGCBORError.unsupportedType(
                "Unsupported CBOR type encountered during decoding: \(item)"
            )
        }
    }

    /// Decodes borrowed DAG-CBOR bytes into pure `ATProtoData`, without copying them into a
    /// `Data` first. Accepts, rejects and reports errors exactly as
    /// the `Data` overload does for the same bytes.
    public static func decodedFromDAGCBOR(_ bytes: RawSpan) throws -> ATProtoData {
        guard !bytes.isEmpty else {
            throw DAGCBORError.decodingFailed("Cannot decode empty data")
        }
        if #available(macOS 26, iOS 26, tvOS 26, watchOS 26, visionOS 26, *),
           _PetrelSerializationBackendControl.shouldUseNewCodable
        {
            do {
                return try NewCBORDecoder(options: .dagCBOR).decode(ATProtoData.self, from: bytes)
            } catch {
                let desc = error.userDebugDescription ?? ""
                if desc.contains("exceeds the signed 64-bit integer range") {
                    throw DecodingError.dataCorrupted(
                        DecodingError.Context(codingPath: [], debugDescription: desc)
                    )
                }
                throw PetrelDAGCBOR.bridgeDecodingError(error)
            }
        }
        // The SwiftCBOR fallback parses an array copy either way.
        return try decodedFromDAGCBOR(bytes.withUnsafeBytes { Data($0) })
    }

    /// Decodes raw DAG-CBOR bytes into pure `ATProtoData`.
    public static func decodedFromDAGCBOR(_ data: Data) throws -> ATProtoData {
        guard !data.isEmpty else {
            throw DAGCBORError.decodingFailed("Cannot decode empty data")
        }
        if #available(macOS 26, iOS 26, tvOS 26, watchOS 26, visionOS 26, *),
           _PetrelSerializationBackendControl.shouldUseNewCodable
        {
            do {
                return try NewCBORDecoder(options: .dagCBOR).decode(ATProtoData.self, fromData: data)
            } catch {
                let desc = error.userDebugDescription ?? ""
                if desc.contains("exceeds the signed 64-bit integer range") {
                    throw DecodingError.dataCorrupted(
                        DecodingError.Context(codingPath: [], debugDescription: desc)
                    )
                }
                throw PetrelDAGCBOR.bridgeDecodingError(error)
            }
        }
        guard let cborItem = try? CBOR.decode([UInt8](data)) else {
            throw DAGCBORError.decodingFailed("Failed to decode CBOR data. Data: \(data.hexDump())")
        }
        return try fromCBOR(cborItem, stringifyUnsignedAboveIntMax: false)
    }

    /// Converts an untyped value produced by `DAGCBOR.decodeAny` into `ATProtoData`,
    /// preserving signed-integer range enforcement and 1-key `$link`/`$bytes` coercion.
    static func _fromDecodedAny(
        _ value: Any,
        stringifyUnsignedAboveIntMax: Bool,
        depth: Int = 0
    ) throws -> ATProtoData {
        guard depth <= maxDecodingDepth else {
            throw DAGCBORError.decodingFailed("CBOR nesting depth exceeded \(maxDecodingDepth)")
        }
        switch value {
        case let string as String:
            return .string(string)
        case let uint as UInt64:
            if uint <= UInt64(Int.max) {
                return .integer(Int(uint))
            } else if stringifyUnsignedAboveIntMax {
                return .string(String(uint))
            } else {
                throw DecodingError.dataCorrupted(
                    DecodingError.Context(
                        codingPath: [],
                        debugDescription: "Unsigned integer \(uint) exceeds the signed 64-bit integer range"
                    )
                )
            }
        case let int64 as Int64:
            return .integer(Int(int64))
        case let bool as Bool:
            return .bool(bool)
        case is NSNull:
            return .null
        case let data as Data:
            return .bytes(Bytes(data: data))
        case let cid as CID:
            return .link(ATProtoLink(cid: cid))
        case let array as [Any]:
            var result: [ATProtoData] = []
            result.reserveCapacity(array.count)
            for elem in array {
                try result.append(_fromDecodedAny(elem, stringifyUnsignedAboveIntMax: stringifyUnsignedAboveIntMax, depth: depth + 1))
            }
            return .array(result)
        case let dict as [String: Any]:
            var decodedDict = [String: ATProtoData](minimumCapacity: dict.count)
            for (k, v) in dict {
                decodedDict[k] = try _fromDecodedAny(v, stringifyUnsignedAboveIntMax: stringifyUnsignedAboveIntMax, depth: depth + 1)
            }
            if decodedDict.count == 1 {
                if let linkVal = decodedDict["$link"] {
                    guard case let .string(cidString) = linkVal else {
                        throw DAGCBORError.decodingFailed("Invalid $link value; expected string")
                    }
                    return try .link(ATProtoLink(cid: CID.parse(cidString)))
                }
                if let bytesVal = decodedDict["$bytes"] {
                    guard case let .string(base64String) = bytesVal else {
                        throw DAGCBORError.decodingFailed("Invalid $bytes value; expected base64 string")
                    }
                    guard let data = Bytes.decodeRFC4648Base64(base64String) else {
                        throw DAGCBORError.decodingFailed("Invalid base64 in exact $bytes object")
                    }
                    return .bytes(Bytes(data: data))
                }
            }
            return .object(decodedDict)
        default:
            throw DAGCBORError.unsupportedType("Unsupported decoded DAG-CBOR value: \(type(of: value))")
        }
    }

    // MARK: - Lossless Round-Trip Fidelity Check

    /// Verifies that a typed record's re-encoded `ATProtoData` tree preserves every
    /// non-null wire field from `raw`. Tolerates `$type` framing differences and
    /// explicit `null` versus absent keys.
    public static func isSpecTolerantMatch(typed: ATProtoData, raw: ATProtoData) -> Bool {
        if typed == raw {
            return true
        }
        switch (typed, raw) {
        case let (.object(typedDict), .object(rawDict)):
            for (key, typedVal) in typedDict {
                if let rawVal = rawDict[key] {
                    if !isSpecTolerantMatch(typed: typedVal, raw: rawVal) {
                        return false
                    }
                } else {
                    if key == "$type" || typedVal == .null {
                        continue
                    }
                    return false
                }
            }
            for (key, rawVal) in rawDict where typedDict[key] == nil {
                if key != "$type", rawVal != .null {
                    return false
                }
            }
            return true

        case let (.array(typedArray), .array(rawArray)):
            guard typedArray.count == rawArray.count else {
                return false
            }
            return zip(typedArray, rawArray).allSatisfy {
                isSpecTolerantMatch(typed: $0, raw: $1)
            }

        default:
            return false
        }
    }

    // MARK: - Extra Fields Support for Generated Lexicon Types

    @inlinable
    public static func decodeExtraFields(
        from decoder: Decoder,
        knownKeys: Set<String>
    ) throws -> [String: ATProtoData] {
        if let memDecoder = decoder as? ATProtoDataDecoder,
           case let .object(dict) = memDecoder.value
        {
            var fields: [String: ATProtoData] = [:]
            for (name, value) in dict where !knownKeys.contains(name) {
                fields[name] = value
            }
            if !fields.isEmpty {
                _PetrelPureDecodeScope.markImpure()
            }
            return fields
        }
        let container = try decoder.container(keyedBy: LexiconCodingKey.self)
        return try _decodeExtraFields(from: container, knownKeys: knownKeys)
    }

    @inlinable
    public static func decodeExtraFields(
        from decoder: Decoder,
        knownKeys: Set<String>,
        keepingMalformed malformed: Set<String>
    ) throws -> [String: ATProtoData] {
        if malformed.isEmpty {
            return try decodeExtraFields(from: decoder, knownKeys: knownKeys)
        }
        _PetrelPureDecodeScope.markImpure()
        if let memDecoder = decoder as? ATProtoDataDecoder,
           case let .object(dict) = memDecoder.value
        {
            var fields: [String: ATProtoData] = [:]
            for (name, value) in dict where !knownKeys.contains(name) {
                fields[name] = value
            }
            for name in malformed {
                if let raw = dict[name] {
                    fields[name] = raw
                }
            }
            return fields
        }
        let container = try decoder.container(keyedBy: LexiconCodingKey.self)
        return try _decodeExtraFields(from: container, knownKeys: knownKeys, keepingMalformed: malformed)
    }

    @inlinable
    public static func encodeExtraFields(
        _ fields: [String: ATProtoData],
        to encoder: Encoder
    ) throws {
        guard !fields.isEmpty else { return }
        var container = encoder.container(keyedBy: LexiconCodingKey.self)
        for (name, value) in fields.sorted(by: { $0.key < $1.key }) {
            try container.encode(value, forKey: LexiconCodingKey(name))
        }
    }

    @inlinable
    public static func encodeExtraFields(
        _ fields: [String: ATProtoData],
        to encoder: Encoder,
        unlessSet isSet: (String) -> Bool
    ) throws {
        guard !fields.isEmpty else { return }
        try encodeExtraFields(fields.filter { !isSet($0.key) }, to: encoder)
    }

    @inlinable
    public static func addingExtraFields(
        _ fields: [String: ATProtoData],
        to map: OrderedCBORMap
    ) throws -> OrderedCBORMap {
        guard !fields.isEmpty else { return map }
        var result = map
        result.reserveCapacity(result.entries.count + fields.count)
        for (name, value) in fields.sorted(by: { $0.key < $1.key }) {
            try result.append(key: name, value: value.toCBORValue())
        }
        return result
    }

    @inlinable
    public static func addingExtraFields(
        _ fields: [String: ATProtoData],
        to map: OrderedCBORMap,
        unlessSet isSet: (String) -> Bool
    ) throws -> OrderedCBORMap {
        guard !fields.isEmpty else { return map }
        return try addingExtraFields(fields.filter { !isSet($0.key) }, to: map)
    }
}

// MARK: - Literal Conformances

extension ATProtoData: ExpressibleByNilLiteral {
    public init(nilLiteral _: ()) {
        self = .null
    }
}

extension ATProtoData: ExpressibleByBooleanLiteral {
    public init(booleanLiteral value: Bool) {
        self = .bool(value)
    }
}

extension ATProtoData: ExpressibleByIntegerLiteral {
    public init(integerLiteral value: Int) {
        self = .integer(value)
    }
}

extension ATProtoData: ExpressibleByStringLiteral {
    public init(stringLiteral value: String) {
        self = .string(value)
    }
}

extension ATProtoData: ExpressibleByArrayLiteral {
    public init(arrayLiteral elements: ATProtoData...) {
        self = .array(elements)
    }
}

extension ATProtoData: ExpressibleByDictionaryLiteral {
    public init(dictionaryLiteral elements: (String, ATProtoData)...) {
        var dict = [String: ATProtoData](minimumCapacity: elements.count)
        for (k, v) in elements {
            dict[k] = v
        }
        self = .object(dict)
    }
}

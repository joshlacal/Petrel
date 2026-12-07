import Foundation
import PetrelCore

/// Direct in-memory `Decoder` that navigates an ``ATProtoData`` tree without
/// serializing through JSON intermediate data or dictionaries.
public struct ATProtoDataDecoder: Decoder {
    public let value: ATProtoData
    public let codingPath: [CodingKey]
    public let userInfo: [CodingUserInfoKey: Any]

    public init(
        value: ATProtoData,
        codingPath: [CodingKey] = [],
        userInfo: [CodingUserInfoKey: Any] = [:]
    ) {
        self.value = value
        self.codingPath = codingPath
        self.userInfo = userInfo
    }

    public func container<Key: CodingKey>(keyedBy _: Key.Type) throws -> KeyedDecodingContainer<Key> {
        switch value {
        case let .object(dict):
            return KeyedDecodingContainer(
                ATProtoDataKeyedContainer<Key>(dict: dict, codingPath: codingPath, userInfo: userInfo)
            )
        case let .link(link):
            return KeyedDecodingContainer(
                ATProtoDataKeyedContainer<Key>(
                    dict: ["$link": .string(link.cid.string)],
                    codingPath: codingPath,
                    userInfo: userInfo
                )
            )
        case let .bytes(bytes):
            return KeyedDecodingContainer(
                ATProtoDataKeyedContainer<Key>(
                    dict: ["$bytes": .string(bytes.data.base64EncodedString())],
                    codingPath: codingPath,
                    userInfo: userInfo
                )
            )
        default:
            throw DecodingError.typeMismatch(
                [String: Any].self,
                DecodingError.Context(
                    codingPath: codingPath,
                    debugDescription: "Expected object container, got \(value)"
                )
            )
        }
    }

    public func unkeyedContainer() throws -> UnkeyedDecodingContainer {
        guard case let .array(array) = value else {
            throw DecodingError.typeMismatch(
                [Any].self,
                DecodingError.Context(
                    codingPath: codingPath,
                    debugDescription: "Expected array container, got \(value)"
                )
            )
        }
        return ATProtoDataUnkeyedContainer(array: array, codingPath: codingPath, userInfo: userInfo)
    }

    public func singleValueContainer() throws -> SingleValueDecodingContainer {
        ATProtoDataSingleValueContainer(value: value, codingPath: codingPath, userInfo: userInfo)
    }
}

private struct ATProtoDataIndexKey: CodingKey {
    let stringValue: String
    let intValue: Int?

    init(intValue: Int) {
        stringValue = "Index \(intValue)"
        self.intValue = intValue
    }

    init?(stringValue: String) {
        self.stringValue = stringValue
        intValue = Int(stringValue)
    }
}

private struct ATProtoDataKeyedContainer<Key: CodingKey>: KeyedDecodingContainerProtocol {
    let dict: [String: ATProtoData]
    let codingPath: [CodingKey]
    let userInfo: [CodingUserInfoKey: Any]

    var allKeys: [Key] {
        dict.keys.compactMap { Key(stringValue: $0) }
    }

    func contains(_ key: Key) -> Bool {
        dict[key.stringValue] != nil
    }

    private func require(_ key: Key) throws -> ATProtoData {
        guard let v = dict[key.stringValue] else {
            throw DecodingError.keyNotFound(
                key,
                DecodingError.Context(
                    codingPath: codingPath,
                    debugDescription: "No value associated with key \(key.stringValue)."
                )
            )
        }
        return v
    }

    private func decodeScalar<T>(_ val: ATProtoData, as type: T.Type, forKey key: Key, _ body: (ATProtoData) -> T?) throws -> T {
        if let result = body(val) {
            return result
        }
        throw DecodingError.typeMismatch(
            type,
            DecodingError.Context(
                codingPath: codingPath + [key],
                debugDescription: "Expected \(type) for key \(key.stringValue), got \(val)"
            )
        )
    }

    func decodeNil(forKey key: Key) throws -> Bool {
        guard let val = dict[key.stringValue] else { return true }
        return val.isNull
    }

    func decode(_ type: Bool.Type, forKey key: Key) throws -> Bool {
        try decodeScalar(try require(key), as: type, forKey: key) { $0.boolValue }
    }

    func decode(_ type: String.Type, forKey key: Key) throws -> String {
        try decodeScalar(try require(key), as: type, forKey: key) { $0.stringValue }
    }

    func decode(_ type: Double.Type, forKey key: Key) throws -> Double {
        try decodeScalar(try require(key), as: type, forKey: key) { $0.doubleValue }
    }

    func decode(_ type: Float.Type, forKey key: Key) throws -> Float {
        try decodeScalar(try require(key), as: type, forKey: key) { $0.doubleValue.map(Float.init) }
    }

    func decode(_ type: Int.Type, forKey key: Key) throws -> Int {
        try decodeScalar(try require(key), as: type, forKey: key) { $0.intValue }
    }

    func decode(_ type: Int8.Type, forKey key: Key) throws -> Int8 {
        try decodeScalar(try require(key), as: type, forKey: key) { $0.intValue.flatMap(Int8.init(exactly:)) }
    }

    func decode(_ type: Int16.Type, forKey key: Key) throws -> Int16 {
        try decodeScalar(try require(key), as: type, forKey: key) { $0.intValue.flatMap(Int16.init(exactly:)) }
    }

    func decode(_ type: Int32.Type, forKey key: Key) throws -> Int32 {
        try decodeScalar(try require(key), as: type, forKey: key) { $0.intValue.flatMap(Int32.init(exactly:)) }
    }

    func decode(_ type: Int64.Type, forKey key: Key) throws -> Int64 {
        try decodeScalar(try require(key), as: type, forKey: key) { $0.intValue.map(Int64.init) }
    }

    func decode(_ type: UInt.Type, forKey key: Key) throws -> UInt {
        try decodeScalar(try require(key), as: type, forKey: key) { $0.intValue.flatMap(UInt.init(exactly:)) }
    }

    func decode(_ type: UInt8.Type, forKey key: Key) throws -> UInt8 {
        try decodeScalar(try require(key), as: type, forKey: key) { $0.intValue.flatMap(UInt8.init(exactly:)) }
    }

    func decode(_ type: UInt16.Type, forKey key: Key) throws -> UInt16 {
        try decodeScalar(try require(key), as: type, forKey: key) { $0.intValue.flatMap(UInt16.init(exactly:)) }
    }

    func decode(_ type: UInt32.Type, forKey key: Key) throws -> UInt32 {
        try decodeScalar(try require(key), as: type, forKey: key) { $0.intValue.flatMap(UInt32.init(exactly:)) }
    }

    func decode(_ type: UInt64.Type, forKey key: Key) throws -> UInt64 {
        try decodeScalar(try require(key), as: type, forKey: key) { $0.intValue.flatMap(UInt64.init(exactly:)) }
    }

    func decode<T: Decodable>(_ type: T.Type, forKey key: Key) throws -> T {
        let val = try require(key)
        return try _decodeValue(val, as: type, codingPath: codingPath + [key], userInfo: userInfo)
    }

    func decodeIfPresent<T: Decodable>(_ type: T.Type, forKey key: Key) throws -> T? {
        guard let val = dict[key.stringValue], !val.isNull else { return nil }
        return try _decodeValue(val, as: type, codingPath: codingPath + [key], userInfo: userInfo)
    }

    func nestedContainer<NestedKey: CodingKey>(
        keyedBy type: NestedKey.Type,
        forKey key: Key
    ) throws -> KeyedDecodingContainer<NestedKey> {
        let val = try require(key)
        return try ATProtoDataDecoder(value: val, codingPath: codingPath + [key], userInfo: userInfo)
            .container(keyedBy: type)
    }

    func nestedUnkeyedContainer(forKey key: Key) throws -> UnkeyedDecodingContainer {
        let val = try require(key)
        return try ATProtoDataDecoder(value: val, codingPath: codingPath + [key], userInfo: userInfo)
            .unkeyedContainer()
    }

    func superDecoder() throws -> Decoder {
        if let val = dict["super"] {
            return ATProtoDataDecoder(value: val, codingPath: codingPath + [LexiconCodingKey("super")], userInfo: userInfo)
        }
        return ATProtoDataDecoder(value: .object(dict), codingPath: codingPath, userInfo: userInfo)
    }

    func superDecoder(forKey key: Key) throws -> Decoder {
        let val = dict[key.stringValue] ?? .null
        return ATProtoDataDecoder(value: val, codingPath: codingPath + [key], userInfo: userInfo)
    }
}

private struct ATProtoDataUnkeyedContainer: UnkeyedDecodingContainer {
    let array: [ATProtoData]
    let codingPath: [CodingKey]
    let userInfo: [CodingUserInfoKey: Any]
    var currentIndex: Int = 0

    var count: Int? { array.count }
    var isAtEnd: Bool { currentIndex >= array.count }

    private mutating func nextValue() throws -> (ATProtoData, [CodingKey]) {
        guard !isAtEnd else {
            throw DecodingError.valueNotFound(
                Any.self,
                DecodingError.Context(
                    codingPath: codingPath,
                    debugDescription: "Unkeyed container is at end."
                )
            )
        }
        let idx = currentIndex
        currentIndex += 1
        return (array[idx], codingPath + [ATProtoDataIndexKey(intValue: idx)])
    }

    mutating func decodeNil() throws -> Bool {
        guard !isAtEnd else { return true }
        if array[currentIndex].isNull {
            currentIndex += 1
            return true
        }
        return false
    }

    private mutating func decodeScalar<T>(_ type: T.Type, _ body: (ATProtoData) -> T?) throws -> T {
        let (val, path) = try nextValue()
        if let result = body(val) {
            return result
        }
        throw DecodingError.typeMismatch(
            type,
            DecodingError.Context(codingPath: path, debugDescription: "Expected \(type), got \(val)")
        )
    }

    mutating func decode(_ type: Bool.Type) throws -> Bool { try decodeScalar(type) { $0.boolValue } }
    mutating func decode(_ type: String.Type) throws -> String { try decodeScalar(type) { $0.stringValue } }
    mutating func decode(_ type: Double.Type) throws -> Double { try decodeScalar(type) { $0.doubleValue } }
    mutating func decode(_ type: Float.Type) throws -> Float { try decodeScalar(type) { $0.doubleValue.map(Float.init) } }
    mutating func decode(_ type: Int.Type) throws -> Int { try decodeScalar(type) { $0.intValue } }
    mutating func decode(_ type: Int8.Type) throws -> Int8 { try decodeScalar(type) { $0.intValue.flatMap(Int8.init(exactly:)) } }
    mutating func decode(_ type: Int16.Type) throws -> Int16 { try decodeScalar(type) { $0.intValue.flatMap(Int16.init(exactly:)) } }
    mutating func decode(_ type: Int32.Type) throws -> Int32 { try decodeScalar(type) { $0.intValue.flatMap(Int32.init(exactly:)) } }
    mutating func decode(_ type: Int64.Type) throws -> Int64 { try decodeScalar(type) { $0.intValue.map(Int64.init) } }
    mutating func decode(_ type: UInt.Type) throws -> UInt { try decodeScalar(type) { $0.intValue.flatMap(UInt.init(exactly:)) } }
    mutating func decode(_ type: UInt8.Type) throws -> UInt8 { try decodeScalar(type) { $0.intValue.flatMap(UInt8.init(exactly:)) } }
    mutating func decode(_ type: UInt16.Type) throws -> UInt16 { try decodeScalar(type) { $0.intValue.flatMap(UInt16.init(exactly:)) } }
    mutating func decode(_ type: UInt32.Type) throws -> UInt32 { try decodeScalar(type) { $0.intValue.flatMap(UInt32.init(exactly:)) } }
    mutating func decode(_ type: UInt64.Type) throws -> UInt64 { try decodeScalar(type) { $0.intValue.flatMap(UInt64.init(exactly:)) } }

    mutating func decode<T: Decodable>(_ type: T.Type) throws -> T {
        let (val, path) = try nextValue()
        return try _decodeValue(val, as: type, codingPath: path, userInfo: userInfo)
    }

    mutating func nestedContainer<NestedKey: CodingKey>(
        keyedBy type: NestedKey.Type
    ) throws -> KeyedDecodingContainer<NestedKey> {
        let (val, path) = try nextValue()
        return try ATProtoDataDecoder(value: val, codingPath: path, userInfo: userInfo).container(keyedBy: type)
    }

    mutating func nestedUnkeyedContainer() throws -> UnkeyedDecodingContainer {
        let (val, path) = try nextValue()
        return try ATProtoDataDecoder(value: val, codingPath: path, userInfo: userInfo).unkeyedContainer()
    }

    mutating func superDecoder() throws -> Decoder {
        let (val, path) = try nextValue()
        return ATProtoDataDecoder(value: val, codingPath: path, userInfo: userInfo)
    }
}

private struct ATProtoDataSingleValueContainer: SingleValueDecodingContainer {
    let value: ATProtoData
    let codingPath: [CodingKey]
    let userInfo: [CodingUserInfoKey: Any]

    func decodeNil() -> Bool { value.isNull }

    private func decodeScalar<T>(_ type: T.Type, _ body: (ATProtoData) -> T?) throws -> T {
        if let result = body(value) {
            return result
        }
        throw DecodingError.typeMismatch(
            type,
            DecodingError.Context(codingPath: codingPath, debugDescription: "Expected \(type), got \(value)")
        )
    }

    func decode(_ type: Bool.Type) throws -> Bool { try decodeScalar(type) { $0.boolValue } }
    func decode(_ type: String.Type) throws -> String { try decodeScalar(type) { $0.stringValue } }
    func decode(_ type: Double.Type) throws -> Double { try decodeScalar(type) { $0.doubleValue } }
    func decode(_ type: Float.Type) throws -> Float { try decodeScalar(type) { $0.doubleValue.map(Float.init) } }
    func decode(_ type: Int.Type) throws -> Int { try decodeScalar(type) { $0.intValue } }
    func decode(_ type: Int8.Type) throws -> Int8 { try decodeScalar(type) { $0.intValue.flatMap(Int8.init(exactly:)) } }
    func decode(_ type: Int16.Type) throws -> Int16 { try decodeScalar(type) { $0.intValue.flatMap(Int16.init(exactly:)) } }
    func decode(_ type: Int32.Type) throws -> Int32 { try decodeScalar(type) { $0.intValue.flatMap(Int32.init(exactly:)) } }
    func decode(_ type: Int64.Type) throws -> Int64 { try decodeScalar(type) { $0.intValue.map(Int64.init) } }
    func decode(_ type: UInt.Type) throws -> UInt { try decodeScalar(type) { $0.intValue.flatMap(UInt.init(exactly:)) } }
    func decode(_ type: UInt8.Type) throws -> UInt8 { try decodeScalar(type) { $0.intValue.flatMap(UInt8.init(exactly:)) } }
    func decode(_ type: UInt16.Type) throws -> UInt16 { try decodeScalar(type) { $0.intValue.flatMap(UInt16.init(exactly:)) } }
    func decode(_ type: UInt32.Type) throws -> UInt32 { try decodeScalar(type) { $0.intValue.flatMap(UInt32.init(exactly:)) } }
    func decode(_ type: UInt64.Type) throws -> UInt64 { try decodeScalar(type) { $0.intValue.flatMap(UInt64.init(exactly:)) } }

    func decode<T: Decodable>(_ type: T.Type) throws -> T {
        try _decodeValue(value, as: type, codingPath: codingPath, userInfo: userInfo)
    }
}

private func _decodeValue<T: Decodable>(
    _ value: ATProtoData,
    as type: T.Type,
    codingPath: [CodingKey],
    userInfo: [CodingUserInfoKey: Any]
) throws -> T {
    if type == ATProtoData.self {
        return value as! T
    }
    if type == ATProtoLink.self, case let .link(link) = value {
        return link as! T
    }
    if type == CID.self, case let .link(link) = value {
        return link.cid as! T
    }
    if type == Bytes.self, case let .bytes(bytes) = value {
        return bytes as! T
    }
    if type == Data.self {
        switch value {
        case let .bytes(bytes):
            return bytes.data as! T
        case let .string(b64):
            if let data = Data(base64Encoded: b64) {
                return data as! T
            }
        default:
            break
        }
    }
    let decoder = ATProtoDataDecoder(value: value, codingPath: codingPath, userInfo: userInfo)
    return try T(from: decoder)
}

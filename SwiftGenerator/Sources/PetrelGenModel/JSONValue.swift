import SIMDSerialization

/// A JSON value that keeps everything a code generator can observe in a Lexicon document:
/// object keys stay in source order and numbers keep their exact source text.
///
/// The generators iterate definitions and properties in document order, and that order decides
/// the order of the generated declarations, so an unordered dictionary cannot reproduce the
/// committed output. Parsing goes through `swift-serialization-simd`'s `JSONPrimitive`, which
/// already has both properties.
public indirect enum JSONValue: Sendable, Equatable {
    case string(String)
    /// The number's exact text as it appeared in the document (`1`, `-3`, `2.5e3`).
    case number(String)
    case bool(Bool)
    case null
    case object(JSONObject)
    case array([JSONValue])

    public var stringValue: String? {
        if case let .string(value) = self { return value }
        return nil
    }

    public var objectValue: JSONObject? {
        if case let .object(value) = self { return value }
        return nil
    }

    public var arrayValue: [JSONValue]? {
        if case let .array(value) = self { return value }
        return nil
    }

    public var boolValue: Bool? {
        if case let .bool(value) = self { return value }
        return nil
    }

    /// The value of `key` when this is an object, otherwise nil.
    public subscript(key: String) -> JSONValue? {
        objectValue?[key]
    }
}

/// A JSON object whose members keep their document order.
public struct JSONObject: Sendable, Equatable {
    public private(set) var entries: [(key: String, value: JSONValue)]
    private var index: [String: Int]

    public init() {
        entries = []
        index = [:]
    }

    /// Builds an object from members in order. A repeated key is an error: Lexicon documents never
    /// repeat a key, and parsers disagree on which copy wins.
    public init(entries: [(key: String, value: JSONValue)]) throws(LexiconModelError) {
        self.init()
        for (key, value) in entries {
            guard index[key] == nil else { throw .duplicateKey(key) }
            index[key] = self.entries.count
            self.entries.append((key, value))
        }
    }

    public var keys: [String] { entries.map(\.key) }
    public var isEmpty: Bool { entries.isEmpty }
    public var count: Int { entries.count }

    public subscript(key: String) -> JSONValue? {
        guard let position = index[key] else { return nil }
        return entries[position].value
    }

    /// Sets `key`, keeping its position when it already exists and appending it otherwise.
    public mutating func set(_ key: String, _ value: JSONValue) {
        if let position = index[key] {
            entries[position].value = value
        } else {
            index[key] = entries.count
            entries.append((key, value))
        }
    }

    public static func == (lhs: JSONObject, rhs: JSONObject) -> Bool {
        lhs.entries.count == rhs.entries.count
            && zip(lhs.entries, rhs.entries).allSatisfy { $0.key == $1.key && $0.value == $1.value }
    }
}

public extension JSONValue {
    /// Parses a complete JSON document.
    static func parse(_ bytes: [UInt8]) throws -> JSONValue {
        let primitive = try NewJSONDecoder().decode(JSONPrimitive.self, from: bytes.span.bytes)
        return try JSONValue(primitive)
    }

    init(_ primitive: JSONPrimitive) throws {
        switch primitive {
        case let .string(value):
            self = .string(value)
        case let .number(value):
            self = .number(value.extendedPrecisionRepresentation)
        case let .bool(value):
            self = .bool(value)
        case .null:
            self = .null
        case let .array(values):
            self = try .array(values.map(JSONValue.init))
        case let .dictionary(members):
            self = try .object(JSONObject(entries: members.map { ($0.key, try JSONValue($0.value)) }))
        }
    }
}

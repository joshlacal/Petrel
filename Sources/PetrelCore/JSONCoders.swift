import Foundation
import Synchronization

private struct _UncheckedCoderBox<T>: @unchecked Sendable {
    let value: T
}

/// Thread-safe, preconfigured, shared JSON encode and decode operations.
///
/// Under Swift 6, raw `JSONEncoder` and `JSONDecoder` instances are reference types
/// whose internal state during `encode`/`decode` is not thread-safe.
/// `JSONCoders` keeps all coder instances private and serializes their invocations
/// behind dedicated `Synchronization.Mutex` locks, ensuring that callers cannot mutate
/// configurations and concurrent callers cannot race during encoding or decoding.
public enum JSONCoders: Sendable {
    // MARK: - Private Coder Mutexes

    private static let defaultEncoder = Mutex(_UncheckedCoderBox(value: JSONEncoder()))
    private static let defaultDecoder = Mutex(_UncheckedCoderBox(value: JSONDecoder()))

    private static let iso8601Encoder: Mutex<_UncheckedCoderBox<JSONEncoder>> = {
        let encoder = JSONEncoder()
        encoder.keyEncodingStrategy = .useDefaultKeys
        encoder.dateEncodingStrategy = .iso8601
        return Mutex(_UncheckedCoderBox(value: encoder))
    }()

    private static let iso8601Decoder: Mutex<_UncheckedCoderBox<JSONDecoder>> = {
        let decoder = JSONDecoder()
        decoder.keyDecodingStrategy = .useDefaultKeys
        decoder.dateDecodingStrategy = .iso8601
        return Mutex(_UncheckedCoderBox(value: decoder))
    }()

    // MARK: - Default Configuration APIs

    @inline(never)
    @usableFromInline
    internal static func _encodeFoundation<T: Encodable>(_ value: T) throws -> Data {
        try defaultEncoder.withLock { box in
            try box.value.encode(value)
        }
    }

    @inline(never)
    @usableFromInline
    internal static func _decodeFoundation<T: Decodable>(_ type: T.Type, from data: Data) throws -> T {
        try defaultDecoder.withLock { box in
            _UncheckedCoderBox(value: try box.value.decode(type, from: data))
        }.value
    }

    /// Static zero-existential encode overload for types adopting `_PetrelFastJSONEncodable`.
    @inlinable
    public static func encode<T: _PetrelFastJSONEncodable>(_ value: T) throws -> Data {
        if _PetrelSerializationBackendControl.shouldUseNewCodable,
           let encoded = try value._petrelFastEncodeJSON()
        {
            return encoded
        }
        return try _encodeFoundation(value)
    }

    /// Encodes an Encodable value using `swift-serialization` (`NewJSONEncoder`) on OS 26+
    /// when `T` conforms to `PetrelJSONEncodable`, falling back to Foundation `JSONEncoder`
    /// on earlier OS versions or for types without `NewCodable` conformances.
    @inlinable
    public static func encode<T: Encodable>(_ value: T) throws -> Data {
        if #available(macOS 26, iOS 26, tvOS 26, watchOS 26, visionOS 26, *),
           _PetrelSerializationBackendControl.shouldUseNewCodable,
           let ncType = T.self as? any PetrelJSONEncodable.Type
        {
            return try PetrelJSON._openAndEncode(ncType, value: value)
        }
        return try _encodeFoundation(value)
    }

    /// Static zero-existential decode overload for types adopting `_PetrelFastJSONDecodable`.
    @inlinable
    public static func decode<T: _PetrelFastJSONDecodable>(_ type: T.Type, from data: Data) throws -> T {
        if _PetrelSerializationBackendControl.shouldUseNewCodable,
           let decoded = try T._petrelFastDecodeJSON(from: data)
        {
            return decoded
        }
        return try _decodeFoundation(type, from: data)
    }

    /// Decodes a Decodable type from JSON data using `swift-serialization` (`NewJSONDecoder`)
    /// on OS 26+ when `T` conforms to `PetrelJSONDecodable`, falling back to Foundation
    /// `JSONDecoder` on earlier OS versions or for types without `NewCodable` conformances.
    @inlinable
    public static func decode<T: Decodable>(_ type: T.Type, from data: Data) throws -> T {
        if #available(macOS 26, iOS 26, tvOS 26, watchOS 26, visionOS 26, *),
           _PetrelSerializationBackendControl.shouldUseNewCodable,
           let ncType = T.self as? any PetrelJSONDecodable.Type
        {
            return try PetrelJSON._openAndDecode(ncType, from: data, as: T.self)
        }
        return try _decodeFoundation(type, from: data)
    }

    // MARK: - ISO8601 Configuration APIs

    /// Encodes an Encodable value using the ISO8601 date encoding strategy.
    public static func encodeISO8601<T: Encodable>(_ value: T) throws -> Data {
        try iso8601Encoder.withLock { box in
            try box.value.encode(value)
        }
    }

    /// Decodes a Decodable type from JSON data using the ISO8601 date decoding strategy.
    public static func decodeISO8601<T: Decodable>(_ type: T.Type, from data: Data) throws -> T {
        try iso8601Decoder.withLock { box in
            _UncheckedCoderBox(value: try box.value.decode(type, from: data))
        }.value
    }
}

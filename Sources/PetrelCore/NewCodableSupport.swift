import Foundation
import NewCodable
import Synchronization

// MARK: - Foundation Data Bridge

@available(macOS 26, iOS 26, tvOS 26, watchOS 26, visionOS 26, *)
public extension NewJSONDecoder {
    @inlinable
    func decode<T: JSONDecodable>(_ type: T.Type, fromData data: Data) throws(CodingError.Decoding) -> T {
        try decode(type, from: data.bytes)
    }
}

@available(macOS 26, iOS 26, tvOS 26, watchOS 26, visionOS 26, *)
public extension NewJSONEncoder {
    @inlinable
    func encodeToData(_ value: some JSONEncodable) throws(CodingError.Encoding) -> Data {
        let bytes: GrowableEncodingBytes = try encode(value)
        let (storage, count) = bytes.deconstruct()
        guard let pointer = storage.baseAddress else { return Data() }
        return Data(bytesNoCopy: pointer, count: count, deallocator: .custom { ptr, _ in ptr.deallocate() })
    }
}

// MARK: - Copyable Existential Dispatch Markers

/// Copyable refinement of `JSONDecodable` enabling dynamic existential dispatch from
/// iOS 18 / macOS 15 generic APIs (`T: Decodable`) into `NewCodable` when running on OS 26+.
@available(macOS 26, iOS 26, tvOS 26, watchOS 26, visionOS 26, *)
public protocol PetrelJSONDecodable: JSONDecodable {}

/// Copyable refinement of `JSONEncodable` enabling dynamic existential dispatch from
/// iOS 18 / macOS 15 generic APIs (`T: Encodable`) into `NewCodable` when running on OS 26+.
@available(macOS 26, iOS 26, tvOS 26, watchOS 26, visionOS 26, *)
public protocol PetrelJSONEncodable: JSONEncodable {}

@available(macOS 26, iOS 26, tvOS 26, watchOS 26, visionOS 26, *)
public typealias PetrelJSONCodable = PetrelJSONDecodable & PetrelJSONEncodable

@available(macOS 26, iOS 26, tvOS 26, watchOS 26, visionOS 26, *)
extension String: PetrelJSONCodable {}
@available(macOS 26, iOS 26, tvOS 26, watchOS 26, visionOS 26, *)
extension Int: PetrelJSONCodable {}
@available(macOS 26, iOS 26, tvOS 26, watchOS 26, visionOS 26, *)
extension Int8: PetrelJSONCodable {}
@available(macOS 26, iOS 26, tvOS 26, watchOS 26, visionOS 26, *)
extension Int16: PetrelJSONCodable {}
@available(macOS 26, iOS 26, tvOS 26, watchOS 26, visionOS 26, *)
extension Int32: PetrelJSONCodable {}
@available(macOS 26, iOS 26, tvOS 26, watchOS 26, visionOS 26, *)
extension Int64: PetrelJSONCodable {}
@available(macOS 26, iOS 26, tvOS 26, watchOS 26, visionOS 26, *)
extension UInt: PetrelJSONCodable {}
@available(macOS 26, iOS 26, tvOS 26, watchOS 26, visionOS 26, *)
extension UInt8: PetrelJSONCodable {}
@available(macOS 26, iOS 26, tvOS 26, watchOS 26, visionOS 26, *)
extension UInt16: PetrelJSONCodable {}
@available(macOS 26, iOS 26, tvOS 26, watchOS 26, visionOS 26, *)
extension UInt32: PetrelJSONCodable {}
@available(macOS 26, iOS 26, tvOS 26, watchOS 26, visionOS 26, *)
extension UInt64: PetrelJSONCodable {}
@available(macOS 26, iOS 26, tvOS 26, watchOS 26, visionOS 26, *)
extension Float: PetrelJSONCodable {}
@available(macOS 26, iOS 26, tvOS 26, watchOS 26, visionOS 26, *)
extension Double: PetrelJSONCodable {}
@available(macOS 26, iOS 26, tvOS 26, watchOS 26, visionOS 26, *)
extension Bool: PetrelJSONCodable {}
@available(macOS 26, iOS 26, tvOS 26, watchOS 26, visionOS 26, *)
extension Optional: PetrelJSONDecodable where Wrapped: JSONDecodable {}
@available(macOS 26, iOS 26, tvOS 26, watchOS 26, visionOS 26, *)
extension Optional: PetrelJSONEncodable where Wrapped: JSONEncodable {}
@available(macOS 26, iOS 26, tvOS 26, watchOS 26, visionOS 26, *)
extension Array: PetrelJSONDecodable where Element: JSONDecodable {}
@available(macOS 26, iOS 26, tvOS 26, watchOS 26, visionOS 26, *)
extension Array: PetrelJSONEncodable where Element: JSONEncodable {}
@available(macOS 26, iOS 26, tvOS 26, watchOS 26, visionOS 26, *)
extension Dictionary: PetrelJSONDecodable where Key: CodingStringKeyRepresentable, Value: JSONDecodable {}
@available(macOS 26, iOS 26, tvOS 26, watchOS 26, visionOS 26, *)
extension Dictionary: PetrelJSONEncodable where Key: CodingStringKeyRepresentable, Value: JSONEncodable {}

// MARK: - Strict Mode & Backend Control Scopes

/// Task-scoped strict decoding flag for `NewCodable` decoders.
/// Uses an atomic arming guard so the default (lenient) path pays a single relaxed load.
public enum _PetrelNewCodableStrictScope: Sendable {
    @usableFromInline
    static let armed = Atomic<Bool>(false)

    @TaskLocal
    @usableFromInline
    static var active = false

    @inlinable
    @inline(__always)
    public static var isStrict: Bool {
        armed.load(ordering: .relaxed) && active
    }

    public static func withStrict<R>(_ body: () throws -> R) rethrows -> R {
        armed.store(true, ordering: .relaxed)
        return try $active.withValue(true, operation: body)
    }
}

/// Controls whether Petrel's availability-gated JSON paths use `swift-serialization` (`NewCodable`)
/// on OS 26+ or force the Foundation `JSONDecoder`/`JSONEncoder` fallback (for differential testing).
public enum _PetrelSerializationBackendControl: Sendable {
    @usableFromInline
    static let forceFoundationArmed = Atomic<Bool>(false)

    @TaskLocal
    @usableFromInline
    static var forceFoundation = false

    @inlinable
    @inline(__always)
    public static var shouldUseNewCodable: Bool {
        !(forceFoundationArmed.load(ordering: .relaxed) && forceFoundation)
    }

    public static func withFoundationFallback<R>(_ body: () throws -> R) rethrows -> R {
        forceFoundationArmed.store(true, ordering: .relaxed)
        return try $forceFoundation.withValue(true, operation: body)
    }
}

// MARK: - Unified Availability-Gated JSON Entry Points

private struct _PetrelBridgedCodingKey: CodingKey {
    let stringValue: String
    let intValue: Int?

    init(stringValue: String) {
        self.stringValue = stringValue
        self.intValue = nil
    }

    init(intValue: Int) {
        self.stringValue = "\(intValue)"
        self.intValue = intValue
    }
}

@available(macOS 26, iOS 26, tvOS 26, watchOS 26, visionOS 26, *)
@inline(never)
@usableFromInline
internal func _petrelBridgeDecodingError(_ error: CodingError.Decoding) -> DecodingError {
    let path: [any CodingKey] = (error.codingPath?.components ?? []).map { comp in
        switch comp {
        case let .stringKey(s): _PetrelBridgedCodingKey(stringValue: s)
        case let .integerKey(i), let .index(i): _PetrelBridgedCodingKey(intValue: i)
        }
    }
    let desc = error.userDebugDescription ?? "\(error)"
    let context = DecodingError.Context(
        codingPath: path,
        debugDescription: desc,
        underlyingError: error
    )
    switch error.kind {
    case let .keyNotFound(expectedKey):
        let key: _PetrelBridgedCodingKey = switch expectedKey {
        case let .stringKey(s): _PetrelBridgedCodingKey(stringValue: s)
        case let .integerKey(i), let .index(i): _PetrelBridgedCodingKey(intValue: i)
        }
        return .keyNotFound(key, context)
    case .typeMismatch:
        return .typeMismatch(Any.self, context)
    case .valueNotFound:
        return .valueNotFound(Any.self, context)
    case .dataCorrupted, .unknownKey, .unsupportedType, .custom:
        return .dataCorrupted(context)
    }
}

@available(macOS 26, iOS 26, tvOS 26, watchOS 26, visionOS 26, *)
@inline(never)
@usableFromInline
internal func _petrelBridgeEncodingError(_ error: CodingError.Encoding) -> EncodingError {
    let path: [any CodingKey] = (error.codingPath?.components ?? []).map { comp in
        switch comp {
        case let .stringKey(s): _PetrelBridgedCodingKey(stringValue: s)
        case let .integerKey(i), let .index(i): _PetrelBridgedCodingKey(intValue: i)
        }
    }
    let desc = error.userDebugDescription ?? "\(error)"
    let context = EncodingError.Context(
        codingPath: path,
        debugDescription: desc,
        underlyingError: error
    )
    return .invalidValue(desc, context)
}

/// Availability-gated JSON coding entry points for Petrel.
///
/// On Apple OS 26+ (and Linux), types conforming to `PetrelJSONDecodable` / `PetrelJSONEncodable`
/// decode and encode via `swift-serialization` (`NewJSONDecoder` / `NewJSONEncoder`).
/// On iOS 18–25 and macOS 15, or for types without `NewCodable` conformances, calls fall back
/// transparently to Foundation's `JSONDecoder` / `JSONEncoder`.
public enum PetrelJSON: Sendable {
    /// Whether `swift-serialization` (`NewCodable`) is active on this OS and task.
    public static var isUsingNewCodable: Bool {
        if #available(macOS 26, iOS 26, tvOS 26, watchOS 26, visionOS 26, *) {
            return _PetrelSerializationBackendControl.shouldUseNewCodable
        }
        return false
    }

    @available(macOS 26, iOS 26, tvOS 26, watchOS 26, visionOS 26, *)
    @inlinable
    internal static func _openAndDecode<T: PetrelJSONDecodable>(
        _ type: T.Type,
        from data: Data
    ) throws -> Any {
        do {
            return try NewJSONDecoder().decode(type, fromData: data)
        } catch {
            throw _petrelBridgeDecodingError(error)
        }
    }

    @available(macOS 26, iOS 26, tvOS 26, watchOS 26, visionOS 26, *)
    @inlinable
    internal static func _openAndEncode<T: PetrelJSONEncodable>(
        _ value: T
    ) throws -> Data {
        do {
            return try NewJSONEncoder().encodeToData(value)
        } catch {
            throw _petrelBridgeEncodingError(error)
        }
    }

    /// Decodes `type` from JSON `data`, using `NewJSONDecoder` on OS 26+ when `T` conforms
    /// to `PetrelJSONDecodable` and falling back to Foundation `JSONDecoder` otherwise.
    public static func decode<T: Decodable>(_ type: T.Type, from data: Data) throws -> T {
        if #available(macOS 26, iOS 26, tvOS 26, watchOS 26, visionOS 26, *),
           _PetrelSerializationBackendControl.shouldUseNewCodable,
           let ncType = T.self as? any PetrelJSONDecodable.Type
        {
            return try _openAndDecode(ncType, from: data) as! T
        }
        return try JSONDecoder().decode(type, from: data)
    }

    /// Decodes `type` from JSON `data`, using `NewJSONDecoder` on OS 26+ when `T` conforms
    /// to `PetrelJSONDecodable` and falling back to the supplied Foundation `JSONDecoder` otherwise.
    public static func decode<T: Decodable>(
        _ type: T.Type,
        from data: Data,
        fallback decoder: JSONDecoder
    ) throws -> T {
        if #available(macOS 26, iOS 26, tvOS 26, watchOS 26, visionOS 26, *),
           _PetrelSerializationBackendControl.shouldUseNewCodable,
           let ncType = T.self as? any PetrelJSONDecodable.Type
        {
            return try _openAndDecode(ncType, from: data) as! T
        }
        return try decoder.decode(type, from: data)
    }

    /// Encodes `value` to JSON `Data`, using `NewJSONEncoder` on OS 26+ when `T` conforms
    /// to `PetrelJSONEncodable` and falling back to Foundation `JSONEncoder` otherwise.
    public static func encode<T: Encodable>(_ value: T) throws -> Data {
        if #available(macOS 26, iOS 26, tvOS 26, watchOS 26, visionOS 26, *),
           _PetrelSerializationBackendControl.shouldUseNewCodable,
           let ncValue = value as? any PetrelJSONEncodable
        {
            return try _openAndEncode(ncValue)
        }
        return try JSONEncoder().encode(value)
    }

    /// Encodes `value` to JSON `Data`, using `NewJSONEncoder` on OS 26+ when `T` conforms
    /// to `PetrelJSONEncodable` and falling back to the supplied Foundation `JSONEncoder` otherwise.
    public static func encode<T: Encodable>(
        _ value: T,
        fallback encoder: JSONEncoder
    ) throws -> Data {
        if #available(macOS 26, iOS 26, tvOS 26, watchOS 26, visionOS 26, *),
           _PetrelSerializationBackendControl.shouldUseNewCodable,
           let ncValue = value as? any PetrelJSONEncodable
        {
            return try _openAndEncode(ncValue)
        }
        return try encoder.encode(value)
    }

    /// Decodes `type` in strict Lexicon mode (no lenient degradation of optional properties
    /// or fractional floats in untyped containers).
    public static func decodeStrict<T: Decodable>(_ type: T.Type, from data: Data) throws -> T {
        if #available(macOS 26, iOS 26, tvOS 26, watchOS 26, visionOS 26, *),
           _PetrelSerializationBackendControl.shouldUseNewCodable,
           let ncType = T.self as? any PetrelJSONDecodable.Type
        {
            return try _PetrelNewCodableStrictScope.withStrict {
                try _openAndDecode(ncType, from: data) as! T
            }
        }
        let decoder = JSONDecoder()
        decoder.userInfo[CodingUserInfoKey(rawValue: "Petrel.atprotoStrictDecoding")!] = true
        return try _PetrelNewCodableStrictScope.withStrict {
            try decoder.decode(type, from: data)
        }
    }

    /// Static fast-path decode for callers already inside `if #available(macOS 26, ...)`.
    @available(macOS 26, iOS 26, tvOS 26, watchOS 26, visionOS 26, *)
    @inlinable
    public static func decodeNewCodable<T: JSONDecodable>(_ type: T.Type, from data: Data) throws -> T {
        do {
            return try NewJSONDecoder().decode(type, fromData: data)
        } catch {
            throw _petrelBridgeDecodingError(error)
        }
    }

    /// Static fast-path encode for callers already inside `if #available(macOS 26, ...)`.
    @available(macOS 26, iOS 26, tvOS 26, watchOS 26, visionOS 26, *)
    @inlinable
    public static func encodeNewCodable<T: JSONEncodable>(
        _ value: T,
        options: NewJSONEncoder.Options = .init()
    ) throws -> Data {
        do {
            return try NewJSONEncoder(options: options).encodeToData(value)
        } catch {
            throw _petrelBridgeEncodingError(error)
        }
    }
}

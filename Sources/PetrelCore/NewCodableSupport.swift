#if canImport(Darwin)
    import Darwin
#elseif canImport(Glibc)
    import Glibc
#elseif canImport(Musl)
    import Musl
#endif
import Foundation
import SIMDSerialization
import Synchronization

// MARK: - Thread-Local Pure Decode Box Cache

/// Thread-local single-slot cache for `_PetrelPureDecodeScope.Box` so synchronous
/// `ATProtocolUnknown` decoding reuses one `Box` per OS thread instead of heap-allocating
/// a fresh `Box` on every record.
///
/// Safe because `ATProtocolUnknown` only borrows the thread-local box when
/// `_PetrelPureDecodeScope.current == nil` (no enclosing synchronous pure decode is active)
/// and `Decodable.init(from:)` / `JSONDecodable.decode(from:)` are strictly synchronous.
public enum _PetrelPureBoxTLS: Sendable {
    #if canImport(Darwin) || canImport(Glibc) || canImport(Musl)
        private static let key: pthread_key_t = {
            var k = pthread_key_t()
            pthread_key_create(&k) { rawPtr in
                #if canImport(Darwin)
                    Unmanaged<_PetrelPureDecodeScope.Box>.fromOpaque(rawPtr).release()
                #else
                    if let rawPtr {
                        Unmanaged<_PetrelPureDecodeScope.Box>.fromOpaque(rawPtr).release()
                    }
                #endif
            }
            return k
        }()

        @inline(__always)
        public static func borrowReset() -> _PetrelPureDecodeScope.Box {
            if let ptr = pthread_getspecific(key) {
                let box = Unmanaged<_PetrelPureDecodeScope.Box>.fromOpaque(ptr).takeUnretainedValue()
                box.isPure = true
                return box
            }
            let box = _PetrelPureDecodeScope.Box()
            let retained = Unmanaged.passRetained(box).toOpaque()
            pthread_setspecific(key, retained)
            return box
        }
    #else
        @inline(__always)
        public static func borrowReset() -> _PetrelPureDecodeScope.Box {
            _PetrelPureDecodeScope.Box()
        }
    #endif
}

// MARK: - Static OS-26 Fast-Path Hooks (iOS 18 / macOS 15 Floor)

/// Static fast-path decode hook available from Petrel's iOS 18 / macOS 15 floor.
///
/// Generated Lexicon models and core ATProto types adopt this protocol so `JSONCoders.decode`,
/// `PetrelJSON.decode`, and `ATProtoDecoding.decodeStrict` dispatch statically into
/// `NewJSONDecoder` on OS 26+ with zero runtime existential opening or metadata cache lookups,
/// while preserving Petrel's iOS 18 / macOS 15 deployment floor.
public protocol _PetrelFastJSONDecodable: Decodable {
    static func _petrelFastDecodeJSON(from data: Data) throws -> Self?
}

/// Static fast-path encode hook available from Petrel's iOS 18 / macOS 15 floor.
public protocol _PetrelFastJSONEncodable: Encodable {
    func _petrelFastEncodeJSON() throws -> Data?
}

public typealias _PetrelFastJSONCodable = _PetrelFastJSONDecodable & _PetrelFastJSONEncodable

/// Static fast-path DAG-CBOR decode hook available from Petrel's iOS 18 / macOS 15 floor.
public protocol _PetrelFastDAGCBORDecodable: DAGCBORDecodable {
    static func _petrelFastDecodeDAGCBOR(from bytes: RawSpan) throws -> Self?
}

public extension _PetrelFastDAGCBORDecodable {
    @inlinable
    static func _petrelFastDecodeDAGCBOR(from data: Data) throws -> Self? {
        try _petrelFastDecodeDAGCBOR(from: data.bytes)
    }
}

/// Static fast-path DAG-CBOR encode hook available from Petrel's iOS 18 / macOS 15 floor.
public protocol _PetrelFastDAGCBOREncodable: DAGCBOREncodable {
    func _petrelFastEncodeDAGCBOR() throws -> Data?
}

public typealias _PetrelFastDAGCBORCodable = _PetrelFastDAGCBORDecodable & _PetrelFastDAGCBOREncodable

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
        return Data(bytesNoCopy: pointer, count: count, deallocator: .free)
    }
}

@available(macOS 26, iOS 26, tvOS 26, watchOS 26, visionOS 26, *)
public extension NewCBORDecoder {
    @inlinable
    func decode<T: CBORDecodable & ~Copyable>(_ type: T.Type, fromData data: Data) throws(CodingError.Decoding) -> T {
        try decode(type, from: data.bytes)
    }
}

@available(macOS 26, iOS 26, tvOS 26, watchOS 26, visionOS 26, *)
public extension NewCBOREncoder {
    @inlinable
    func encodeToData(_ value: borrowing some CBOREncodable & ~Copyable) throws(CodingError.Encoding) -> Data {
        let bytes: GrowableEncodingBytes = try encode(value)
        let (storage, count) = bytes.deconstruct()
        guard let pointer = storage.baseAddress else { return Data() }
        return Data(bytesNoCopy: pointer, count: count, deallocator: .free)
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

/// Copyable refinement of `CBORDecodable` enabling dynamic existential dispatch from
/// iOS 18 / macOS 15 generic APIs into `NewCBORDecoder` when running on OS 26+.
@available(macOS 26, iOS 26, tvOS 26, watchOS 26, visionOS 26, *)
public protocol PetrelCBORDecodable: CBORDecodable {}

/// Copyable refinement of `CBOREncodable` enabling dynamic existential dispatch from
/// iOS 18 / macOS 15 generic APIs into `NewCBOREncoder` when running on OS 26+.
@available(macOS 26, iOS 26, tvOS 26, watchOS 26, visionOS 26, *)
public protocol PetrelCBOREncodable: CBOREncodable {}

@available(macOS 26, iOS 26, tvOS 26, watchOS 26, visionOS 26, *)
public typealias PetrelCBORCodable = PetrelCBORDecodable & PetrelCBOREncodable

@available(macOS 26, iOS 26, tvOS 26, watchOS 26, visionOS 26, *)
extension String: PetrelCBORCodable {}
@available(macOS 26, iOS 26, tvOS 26, watchOS 26, visionOS 26, *)
extension Int: PetrelCBORCodable {}
@available(macOS 26, iOS 26, tvOS 26, watchOS 26, visionOS 26, *)
extension Int8: PetrelCBORCodable {}
@available(macOS 26, iOS 26, tvOS 26, watchOS 26, visionOS 26, *)
extension Int16: PetrelCBORCodable {}
@available(macOS 26, iOS 26, tvOS 26, watchOS 26, visionOS 26, *)
extension Int32: PetrelCBORCodable {}
@available(macOS 26, iOS 26, tvOS 26, watchOS 26, visionOS 26, *)
extension Int64: PetrelCBORCodable {}
@available(macOS 26, iOS 26, tvOS 26, watchOS 26, visionOS 26, *)
extension UInt: PetrelCBORCodable {}
@available(macOS 26, iOS 26, tvOS 26, watchOS 26, visionOS 26, *)
extension UInt8: PetrelCBORCodable {}
@available(macOS 26, iOS 26, tvOS 26, watchOS 26, visionOS 26, *)
extension UInt16: PetrelCBORCodable {}
@available(macOS 26, iOS 26, tvOS 26, watchOS 26, visionOS 26, *)
extension UInt32: PetrelCBORCodable {}
@available(macOS 26, iOS 26, tvOS 26, watchOS 26, visionOS 26, *)
extension UInt64: PetrelCBORCodable {}
@available(macOS 26, iOS 26, tvOS 26, watchOS 26, visionOS 26, *)
extension Float: PetrelCBORCodable {}
@available(macOS 26, iOS 26, tvOS 26, watchOS 26, visionOS 26, *)
extension Double: PetrelCBORCodable {}
@available(macOS 26, iOS 26, tvOS 26, watchOS 26, visionOS 26, *)
extension Bool: PetrelCBORCodable {}
@available(macOS 26, iOS 26, tvOS 26, watchOS 26, visionOS 26, *)
extension Optional: PetrelCBORDecodable where Wrapped: CBORDecodable {}
@available(macOS 26, iOS 26, tvOS 26, watchOS 26, visionOS 26, *)
extension Optional: PetrelCBOREncodable where Wrapped: CBOREncodable {}
@available(macOS 26, iOS 26, tvOS 26, watchOS 26, visionOS 26, *)
extension Array: PetrelCBORDecodable where Element: CBORDecodable {}
@available(macOS 26, iOS 26, tvOS 26, watchOS 26, visionOS 26, *)
extension Array: PetrelCBOREncodable where Element: CBOREncodable {}
@available(macOS 26, iOS 26, tvOS 26, watchOS 26, visionOS 26, *)
extension Dictionary: PetrelCBORDecodable where Key: CodingStringKeyRepresentable, Value: CBORDecodable {}
@available(macOS 26, iOS 26, tvOS 26, watchOS 26, visionOS 26, *)
extension Dictionary: PetrelCBOREncodable where Key: CodingStringKeyRepresentable, Value: CBOREncodable {}

// MARK: - Strict Mode & Backend Control Scopes

/// Task-scoped strict decoding flag for `NewCodable` decoders.
/// Uses an atomic arming guard so the default (lenient) path pays a single relaxed load.
public enum _PetrelNewCodableStrictScope: Sendable {
    @usableFromInline
    static let armed = Atomic<Bool>(false)

    // No second attribute on the task-local: the `@TaskLocal` macro in Xcode 27.0 (27A266a)
    // expands `@TaskLocal @usableFromInline static var` to `@usableFromInlinenonisolated static let`,
    // which does not compile. Inlinable code reads the value through the accessor below.
    @TaskLocal
    static var active = false

    @usableFromInline
    static var _isActive: Bool { active }

    @inlinable
    @inline(__always)
    public static var isStrict: Bool {
        armed.load(ordering: .relaxed) && _isActive
    }

    public static func withStrict<R>(_ body: () throws -> R) rethrows -> R {
        armed.store(true, ordering: .relaxed)
        return try $active.withValue(true, operation: body)
    }

    package static func withoutStrict<R>(_ body: () throws -> R) rethrows -> R {
        if !isStrict {
            return try body()
        }
        return try $active.withValue(false, operation: body)
    }
}

/// Controls whether Petrel's availability-gated JSON paths use `swift-serialization` (`NewCodable`)
/// on OS 26+ or force the Foundation `JSONDecoder`/`JSONEncoder` fallback (for differential testing).
public enum _PetrelSerializationBackendControl: Sendable {
    @usableFromInline
    static let forceFoundationArmed = Atomic<Bool>(false)

    // No second attribute on the task-local: the `@TaskLocal` macro in Xcode 27.0 (27A266a)
    // expands `@TaskLocal @usableFromInline static var` to `@usableFromInlinenonisolated static let`,
    // which does not compile. Inlinable code reads the value through the accessor below.
    @TaskLocal
    static var forceFoundation = false

    @usableFromInline
    static var _isForcingFoundation: Bool { forceFoundation }

    @inlinable
    @inline(__always)
    public static var shouldUseNewCodable: Bool {
        !(forceFoundationArmed.load(ordering: .relaxed) && _isForcingFoundation)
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
        intValue = nil
    }

    init(intValue: Int) {
        stringValue = "\(intValue)"
        self.intValue = intValue
    }
}

/// The JSON decoder options every Petrel decode path uses.
///
/// `swift-serialization-simd` 0.3 refuses a JSON object that repeats a key unless told
/// otherwise. Petrel keeps the first occurrence of a repeated key instead, here and on the
/// Foundation backend, and its duplicate-key parity tests pin that. A change of policy has to
/// be made on both backends together.
@available(macOS 26, iOS 26, tvOS 26, watchOS 26, visionOS 26, *)
@usableFromInline
package func _petrelNewJSONDecoderOptions() -> NewJSONDecoder.Options {
    NewJSONDecoder.Options(rejectsDuplicateKeys: false)
}

/// A JSON decoder with ``_petrelNewJSONDecoderOptions()``.
@available(macOS 26, iOS 26, tvOS 26, watchOS 26, visionOS 26, *)
@usableFromInline
package func _petrelNewJSONDecoder() -> NewJSONDecoder {
    NewJSONDecoder(options: _petrelNewJSONDecoderOptions())
}

@available(macOS 26, iOS 26, tvOS 26, watchOS 26, visionOS 26, *)
@inline(never)
@usableFromInline
package func _petrelBridgeDecodingError(_ error: CodingError.Decoding) -> DecodingError {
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
        let key = switch expectedKey {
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
func _petrelBridgeEncodingError(_ error: CodingError.Encoding) -> EncodingError {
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
    @inline(never)
    @_optimize(size)
    public static func _fastDecodeHook<T: JSONDecodable>(_ type: T.Type, from data: Data) throws -> T {
        do {
            return try _petrelNewJSONDecoder().decode(type, fromData: data)
        } catch {
            throw _petrelBridgeDecodingError(error)
        }
    }

    @available(macOS 26, iOS 26, tvOS 26, watchOS 26, visionOS 26, *)
    @inline(never)
    @_optimize(size)
    public static func _fastEncodeHook<T: JSONEncodable>(_ value: T) throws -> Data {
        do {
            return try NewJSONEncoder().encodeToData(value)
        } catch {
            throw _petrelBridgeEncodingError(error)
        }
    }

    @available(macOS 26, iOS 26, tvOS 26, watchOS 26, visionOS 26, *)
    @usableFromInline
    @inline(never)
    @_optimize(size)
    static func _openAndDecode<T: PetrelJSONDecodable, R>(
        _ type: T.Type,
        from data: Data,
        as _: R.Type
    ) throws -> R {
        try _fastDecodeHook(type, from: data) as! R
    }

    @available(macOS 26, iOS 26, tvOS 26, watchOS 26, visionOS 26, *)
    @usableFromInline
    @inline(never)
    @_optimize(size)
    static func _openAndEncode<T: PetrelJSONEncodable, V>(
        _: T.Type,
        value: V
    ) throws -> Data {
        try _fastEncodeHook(value as! T)
    }

    @inline(never)
    @usableFromInline
    static func _decodeStrictFoundation<T: Decodable>(_ type: T.Type, from data: Data) throws -> T {
        let decoder = JSONDecoder()
        decoder.userInfo[CodingUserInfoKey(rawValue: "Petrel.atprotoStrictDecoding")!] = true
        return try _PetrelNewCodableStrictScope.withStrict {
            try decoder.decode(type, from: data)
        }
    }

    /// Static zero-existential overload for types adopting `_PetrelFastJSONDecodable`.
    @inlinable
    public static func decode<T: _PetrelFastJSONDecodable>(_ type: T.Type, from data: Data) throws -> T {
        if _PetrelSerializationBackendControl.shouldUseNewCodable,
           let decoded = try T._petrelFastDecodeJSON(from: data)
        {
            return decoded
        }
        return try JSONDecoder().decode(type, from: data)
    }

    /// Decodes `type` from JSON `data`, using `NewJSONDecoder` on OS 26+ when `T` conforms
    /// to `PetrelJSONDecodable` and falling back to Foundation `JSONDecoder` otherwise.
    @inlinable
    public static func decode<T: Decodable>(_ type: T.Type, from data: Data) throws -> T {
        if #available(macOS 26, iOS 26, tvOS 26, watchOS 26, visionOS 26, *),
           _PetrelSerializationBackendControl.shouldUseNewCodable,
           let ncType = T.self as? any PetrelJSONDecodable.Type
        {
            return try _openAndDecode(ncType, from: data, as: T.self)
        }
        return try JSONDecoder().decode(type, from: data)
    }

    /// Static zero-existential overload with caller-supplied Foundation fallback decoder.
    @inlinable
    public static func decode<T: _PetrelFastJSONDecodable>(
        _ type: T.Type,
        from data: Data,
        fallback decoder: JSONDecoder
    ) throws -> T {
        if _PetrelSerializationBackendControl.shouldUseNewCodable,
           let decoded = try T._petrelFastDecodeJSON(from: data)
        {
            return decoded
        }
        return try decoder.decode(type, from: data)
    }

    /// Decodes `type` from JSON `data`, using `NewJSONDecoder` on OS 26+ when `T` conforms
    /// to `PetrelJSONDecodable` and falling back to the supplied Foundation `JSONDecoder` otherwise.
    @inlinable
    public static func decode<T: Decodable>(
        _ type: T.Type,
        from data: Data,
        fallback decoder: JSONDecoder
    ) throws -> T {
        if #available(macOS 26, iOS 26, tvOS 26, watchOS 26, visionOS 26, *),
           _PetrelSerializationBackendControl.shouldUseNewCodable,
           let ncType = T.self as? any PetrelJSONDecodable.Type
        {
            return try _openAndDecode(ncType, from: data, as: T.self)
        }
        return try decoder.decode(type, from: data)
    }

    /// Static zero-existential overload for types adopting `_PetrelFastJSONEncodable`.
    @inlinable
    public static func encode<T: _PetrelFastJSONEncodable>(_ value: T) throws -> Data {
        if _PetrelSerializationBackendControl.shouldUseNewCodable,
           let encoded = try value._petrelFastEncodeJSON()
        {
            return encoded
        }
        return try JSONEncoder().encode(value)
    }

    /// Encodes `value` to JSON `Data`, using `NewJSONEncoder` on OS 26+ when `T` conforms
    /// to `PetrelJSONEncodable` and falling back to Foundation `JSONEncoder` otherwise.
    @inlinable
    public static func encode<T: Encodable>(_ value: T) throws -> Data {
        if #available(macOS 26, iOS 26, tvOS 26, watchOS 26, visionOS 26, *),
           _PetrelSerializationBackendControl.shouldUseNewCodable,
           let ncType = T.self as? any PetrelJSONEncodable.Type
        {
            return try _openAndEncode(ncType, value: value)
        }
        return try JSONEncoder().encode(value)
    }

    /// Static zero-existential overload with caller-supplied Foundation fallback encoder.
    @inlinable
    public static func encode<T: _PetrelFastJSONEncodable>(
        _ value: T,
        fallback encoder: JSONEncoder
    ) throws -> Data {
        if _PetrelSerializationBackendControl.shouldUseNewCodable,
           let encoded = try value._petrelFastEncodeJSON()
        {
            return encoded
        }
        return try encoder.encode(value)
    }

    /// Encodes `value` to JSON `Data`, using `NewJSONEncoder` on OS 26+ when `T` conforms
    /// to `PetrelJSONEncodable` and falling back to the supplied Foundation `JSONEncoder` otherwise.
    @inlinable
    public static func encode<T: Encodable>(
        _ value: T,
        fallback encoder: JSONEncoder
    ) throws -> Data {
        if #available(macOS 26, iOS 26, tvOS 26, watchOS 26, visionOS 26, *),
           _PetrelSerializationBackendControl.shouldUseNewCodable,
           let ncType = T.self as? any PetrelJSONEncodable.Type
        {
            return try _openAndEncode(ncType, value: value)
        }
        return try encoder.encode(value)
    }

    /// Static zero-existential strict decode overload for types adopting `_PetrelFastJSONDecodable`.
    @inlinable
    public static func decodeStrict<T: _PetrelFastJSONDecodable>(_ type: T.Type, from data: Data) throws -> T {
        if _PetrelSerializationBackendControl.shouldUseNewCodable {
            if let decoded = try _PetrelNewCodableStrictScope.withStrict({
                try T._petrelFastDecodeJSON(from: data)
            }) {
                return decoded
            }
        }
        return try _decodeStrictFoundation(type, from: data)
    }

    /// Decodes `type` in strict Lexicon mode (no lenient degradation of optional properties
    /// or fractional floats in untyped containers).
    @inlinable
    public static func decodeStrict<T: Decodable>(_ type: T.Type, from data: Data) throws -> T {
        if #available(macOS 26, iOS 26, tvOS 26, watchOS 26, visionOS 26, *),
           _PetrelSerializationBackendControl.shouldUseNewCodable,
           let ncType = T.self as? any PetrelJSONDecodable.Type
        {
            return try _PetrelNewCodableStrictScope.withStrict {
                try _openAndDecode(ncType, from: data, as: T.self)
            }
        }
        return try _decodeStrictFoundation(type, from: data)
    }

    /// Static fast-path decode for callers already inside `if #available(macOS 26, ...)`.
    @available(macOS 26, iOS 26, tvOS 26, watchOS 26, visionOS 26, *)
    @inlinable
    public static func decodeNewCodable<T: JSONDecodable>(_ type: T.Type, from data: Data) throws -> T {
        do {
            return try _petrelNewJSONDecoder().decode(type, fromData: data)
        } catch {
            throw _petrelBridgeDecodingError(error)
        }
    }

    /// Static fast-path decode from a raw UTF-8 byte span with optional strict mode.
    @available(macOS 26, iOS 26, tvOS 26, watchOS 26, visionOS 26, *)
    @inlinable
    public static func decodeNewCodable<T: JSONDecodable>(
        _ type: T.Type,
        from bytes: RawSpan,
        strict: Bool = false
    ) throws -> T {
        if strict {
            return try _PetrelNewCodableStrictScope.withStrict {
                do {
                    return try _petrelNewJSONDecoder().decode(type, from: bytes)
                } catch let error as CodingError.Decoding {
                    throw _petrelBridgeDecodingError(error)
                }
            }
        }
        do {
            return try _petrelNewJSONDecoder().decode(type, from: bytes)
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

// MARK: - Unified Availability-Gated DAG-CBOR Entry Points

@available(macOS 26, iOS 26, tvOS 26, watchOS 26, visionOS 26, *)
@inline(never)
@usableFromInline
func _petrelBridgeCBORDecodingError(_ error: CodingError.Decoding) -> DAGCBORError {
    let desc = error.userDebugDescription ?? "\(error)"
    if desc.contains("nesting depth") || desc.contains("depth limit") {
        return .depthLimitExceeded
    }
    if desc.contains("node count") {
        return .nodeLimitExceeded
    }
    if desc.contains("trailing bytes") {
        return .unconsumedTrailingBytes
    }
    if desc.contains("Floating-point") || desc.contains("floating-point") {
        return .floatingPointNotAllowed
    }
    if desc.contains("Tag 42") || desc.contains("Invalid CID") || desc.contains("ATProtoLink") {
        return .invalidCIDEncoding(desc)
    }
    if desc.contains("length exceeds remaining") {
        return .invalidLength
    }
    if desc.contains("map key must be a text string") || desc.contains("Invalid map key") {
        return .invalidMapKey
    }
    if desc.contains("Disallowed CBOR tag") || desc.contains("Indefinite-length") || desc.contains("Unsupported") {
        return .unsupportedType(desc)
    }
    return .decodingFailed(desc)
}

@available(macOS 26, iOS 26, tvOS 26, watchOS 26, visionOS 26, *)
@inline(never)
@usableFromInline
func _petrelBridgeCBOREncodingError(_ error: CodingError.Encoding) -> DAGCBORError {
    let desc = error.userDebugDescription ?? "\(error)"
    if desc.contains("Floating-point") || desc.contains("floating-point") || desc.contains("Floats are disallowed") {
        return .floatingPointNotAllowed
    }
    if desc.contains("ATProtoLink") || desc.contains("Invalid CID") {
        return .invalidCIDEncoding(desc)
    }
    if desc.contains("depth") {
        return .depthLimitExceeded
    }
    return .encodingFailed(desc)
}

/// Availability-gated DAG-CBOR coding entry points for Petrel.
///
/// On Apple OS 26+ (and Linux), types conforming to `PetrelCBORDecodable` / `PetrelCBOREncodable`
/// decode and encode directly via `SIMDSerialization` (`NewCBORDecoder` / `NewCBOREncoder`).
/// On iOS 18–25 and macOS 15, or when legacy fallback is active, callers use the legacy
/// `SwiftCBOR` / `DAGCBOR.encodeValue` paths.
public enum PetrelDAGCBOR: Sendable {
    /// Whether `SIMDSerialization` (`NewCBORDecoder` / `NewCBOREncoder`) is active on this OS and task.
    public static var isUsingNewCodable: Bool {
        if #available(macOS 26, iOS 26, tvOS 26, watchOS 26, visionOS 26, *) {
            return _PetrelSerializationBackendControl.shouldUseNewCodable
        }
        return false
    }

    @available(macOS 26, iOS 26, tvOS 26, watchOS 26, visionOS 26, *)
    @inline(never)
    @_optimize(size)
    public static func _fastDecodeHook<T: CBORDecodable>(_ type: T.Type, from bytes: RawSpan) throws -> T {
        guard !bytes.isEmpty else {
            throw DAGCBORError.decodingFailed("Cannot decode empty data")
        }
        do {
            return try NewCBORDecoder(options: .dagCBOR).decode(type, from: bytes)
        } catch {
            throw _petrelBridgeCBORDecodingError(error)
        }
    }

    @available(macOS 26, iOS 26, tvOS 26, watchOS 26, visionOS 26, *)
    @inline(never)
    @_optimize(size)
    public static func _fastEncodeHook<T: CBOREncodable>(_ value: T) throws -> Data {
        do {
            return try NewCBOREncoder(options: .dagCBORRepositoryBlock).encodeToData(value)
        } catch {
            throw _petrelBridgeCBOREncodingError(error)
        }
    }

    @available(macOS 26, iOS 26, tvOS 26, watchOS 26, visionOS 26, *)
    @usableFromInline
    @inline(never)
    @_optimize(size)
    static func _openAndDecode<T: PetrelCBORDecodable, R>(
        _ type: T.Type,
        from data: Data,
        as _: R.Type
    ) throws -> R {
        try _fastDecodeHook(type, from: data.bytes) as! R
    }

    @available(macOS 26, iOS 26, tvOS 26, watchOS 26, visionOS 26, *)
    @usableFromInline
    @inline(never)
    @_optimize(size)
    static func _openAndEncode<T: PetrelCBOREncodable, V>(
        _: T.Type,
        value: V
    ) throws -> Data {
        try _fastEncodeHook(value as! T)
    }

    @available(macOS 26, iOS 26, tvOS 26, watchOS 26, visionOS 26, *)
    @usableFromInline
    @inline(never)
    @_optimize(size)
    static func _openEncode<T: PetrelCBOREncodable>(_ value: T) throws -> Data {
        try _fastEncodeHook(value)
    }

    /// Static fast-path decode for callers already inside `if #available(macOS 26, ...)`.
    @available(macOS 26, iOS 26, tvOS 26, watchOS 26, visionOS 26, *)
    @inlinable
    public static func decodeNewCodable<T: CBORDecodable>(
        _ type: T.Type,
        from data: Data,
        options: NewCBORDecoder.Options = .dagCBOR,
        strict: Bool = false
    ) throws -> T {
        try decodeNewCodable(type, from: data.bytes, options: options, strict: strict)
    }

    /// Static fast-path decode from raw bytes with optional strict mode.
    @available(macOS 26, iOS 26, tvOS 26, watchOS 26, visionOS 26, *)
    @inlinable
    public static func decodeNewCodable<T: CBORDecodable>(
        _ type: T.Type,
        from bytes: RawSpan,
        options: NewCBORDecoder.Options = .dagCBOR,
        strict: Bool = false
    ) throws -> T {
        guard !bytes.isEmpty else {
            throw DAGCBORError.decodingFailed("Cannot decode empty data")
        }
        if strict {
            return try _PetrelNewCodableStrictScope.withStrict {
                do {
                    return try NewCBORDecoder(options: options).decode(type, from: bytes)
                } catch let error as CodingError.Decoding {
                    throw _petrelBridgeCBORDecodingError(error)
                }
            }
        }
        do {
            return try NewCBORDecoder(options: options).decode(type, from: bytes)
        } catch {
            throw _petrelBridgeCBORDecodingError(error)
        }
    }

    /// Static fast-path encode for callers already inside `if #available(macOS 26, ...)`.
    @available(macOS 26, iOS 26, tvOS 26, watchOS 26, visionOS 26, *)
    @inlinable
    public static func encodeNewCodable<T: CBOREncodable>(
        _ value: T,
        options: NewCBOREncoder.Options = .dagCBORRepositoryBlock
    ) throws -> Data {
        do {
            return try NewCBOREncoder(options: options).encodeToData(value)
        } catch {
            throw _petrelBridgeCBOREncodingError(error)
        }
    }

    /// Validates raw DAG-CBOR bytes via `NewCBORDecoder.validateDAGCBOR` using `limits`.
    @available(macOS 26, iOS 26, tvOS 26, watchOS 26, visionOS 26, *)
    @inlinable
    public static func bridgeDecodingError(_ error: CodingError.Decoding) -> DAGCBORError {
        _petrelBridgeCBORDecodingError(error)
    }

    @available(macOS 26, iOS 26, tvOS 26, watchOS 26, visionOS 26, *)
    @inlinable
    public static func validateDAGCBOR(
        _ bytes: RawSpan,
        limits: DAGCBOR.PreflightLimits = .standard,
        allowTrailingBytes: Bool = false
    ) throws {
        guard !bytes.isEmpty else {
            throw DAGCBORError.decodingFailed("Cannot decode empty data")
        }
        if limits.maximumDepth >= 0, limits.maximumContainerElements >= 0 {
            var options = NewCBORDecoder.Options.dagCBOR
            options.maximumRecursionDepth = limits.maximumDepth
            options.maximumNodeCount = limits.maximumNodes
            options.maximumContainerElements = limits.maximumContainerElements
            options.allowTrailingBytes = allowTrailingBytes
            do {
                _ = try NewCBORDecoder.validateDAGCBOR(bytes, options: options)
                return
            } catch {
                let reason = _petrelBridgeCBORDecodingError(error)
                guard reason == .nodeLimitExceeded || reason == .depthLimitExceeded else { throw reason }
            }
        }
        // SIMDSerialization also counts wire map keys and tag payloads. At a boundary,
        // let Petrel's logical-value scanner enforce the public limits exactly.
        try DAGCBOR._validateWithPetrelLimits(bytes, limits: limits, allowTrailingBytes: allowTrailingBytes)
    }
}

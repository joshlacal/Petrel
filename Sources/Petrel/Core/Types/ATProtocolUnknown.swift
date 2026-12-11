import Foundation
import SIMDSerialization
import PetrelCore
import SwiftCBOR
import Synchronization

// MARK: - Single-Allocation Typed Record Box

/// Abstract reference box stored inside ``ATProtocolUnknown``'s `.typed` case.
///
/// Replaces the legacy double heap allocation (`indirect case knownType(any ATProtocolValue)`
/// boxing an existential buffer on the heap) with a **single** concrete `_TypedRecordBox<T>`
/// heap allocation whose `decoded(T.self)` read path is a single class-pointer cast.
@usableFromInline
class _ATProtocolUnknownBox: @unchecked Sendable {
    @usableFromInline
    var typeIdentifier: String {
        ""
    }

    @usableFromInline
    var erasedValue: any ATProtocolValue {
        // Invariant: this base class is never instantiated; every concrete box (`_TypedRecordBox`) overrides this.
        fatalError("_ATProtocolUnknownBox.erasedValue must be overridden")
    }

    @usableFromInline
    func isEqual(to _: _ATProtocolUnknownBox) -> Bool {
        false
    }

    @usableFromInline
    func hash(into _: inout Hasher) {}

    @usableFromInline
    func encode(to encoder: Encoder) throws {
        throw EncodingError.invalidValue(
            typeIdentifier,
            EncodingError.Context(
                codingPath: encoder.codingPath,
                debugDescription: "_ATProtocolUnknownBox.encode(to:) is abstract"
            )
        )
    }

    @available(macOS 26, iOS 26, tvOS 26, watchOS 26, visionOS 26, *)
    @usableFromInline
    func encodeNewCodable(to encoder: inout JSONDirectEncoder) throws(CodingError.Encoding) {
        throw CodingError.invalidEncodedValue(
            valueDescription: "abstract ATProtocolUnknown box",
            at: encoder.codingPath,
            debugDescription: "_ATProtocolUnknownBox.encodeNewCodable(to:) is abstract"
        )
    }

    @available(macOS 26, iOS 26, tvOS 26, watchOS 26, visionOS 26, *)
    @usableFromInline
    func encodeDAGCBOR(to encoder: inout CBORDirectEncoder) throws(CodingError.Encoding) {
        throw CodingError.invalidEncodedValue(
            valueDescription: "abstract ATProtocolUnknown box",
            at: encoder.codingPath,
            debugDescription: "_ATProtocolUnknownBox.encodeDAGCBOR(to:) is abstract"
        )
    }

    @usableFromInline
    func toCBORValue() throws -> Any {
        throw EncodingError.invalidValue(
            typeIdentifier,
            EncodingError.Context(
                codingPath: [],
                debugDescription: "_ATProtocolUnknownBox.toCBORValue() is abstract"
            )
        )
    }
}

@usableFromInline
class _TypedRecordBox<Value: ATProtocolValue>: _ATProtocolUnknownBox, @unchecked Sendable {
    @usableFromInline
    let value: Value

    @usableFromInline
    init(_ value: Value) {
        self.value = value
    }

    @usableFromInline
    override var typeIdentifier: String {
        Value.typeIdentifier
    }

    @usableFromInline
    override var erasedValue: any ATProtocolValue {
        value
    }

    @usableFromInline
    override func isEqual(to other: _ATProtocolUnknownBox) -> Bool {
        guard let otherTyped = other as? _TypedRecordBox<Value> else {
            return false
        }
        return value == otherTyped.value
    }

    @usableFromInline
    override func hash(into hasher: inout Hasher) {
        hasher.combine(Value.typeIdentifier)
        hasher.combine(value)
    }

    private static func _encodeLexiconFoundation<T: ATProtocolValue & _LexiconObjectCodable>(
        _: T.Type,
        box: _ATProtocolUnknownBox,
        to encoder: Encoder
    ) throws {
        let typed = unsafeDowncast(box, to: _TypedRecordBox<T>.self)
        let typeID = T.typeIdentifier
        try typed.value._encode(
            to: encoder,
            withTypeTag: typeID.isEmpty ? nil : typeID
        )
    }

    @usableFromInline
    override func encode(to encoder: Encoder) throws {
        if let lexiconType = Value.self as? any(ATProtocolValue & _LexiconObjectCodable).Type {
            try Self._encodeLexiconFoundation(lexiconType, box: self, to: encoder)
        } else {
            try value.encode(to: encoder)
            let typeID = Value.typeIdentifier
            if !typeID.isEmpty {
                var container = encoder.container(keyedBy: LexiconCodingKey.self)
                try container.encode(typeID, forKey: "$type")
            }
        }
    }

    @available(macOS 26, iOS 26, tvOS 26, watchOS 26, visionOS 26, *)
    private static func _encodeLexiconNewCodable<T: ATProtocolValue & _LexiconObjectNewCodable>(
        _: T.Type,
        box: _ATProtocolUnknownBox,
        to encoder: inout JSONDirectEncoder
    ) throws(CodingError.Encoding) {
        let typed = unsafeDowncast(box, to: _TypedRecordBox<T>.self)
        let typeID = T.typeIdentifier
        try typed.value._encodeNewCodable(
            to: &encoder,
            withTypeTag: typeID.isEmpty ? nil : typeID
        )
    }

    @available(macOS 26, iOS 26, tvOS 26, watchOS 26, visionOS 26, *)
    private static func _encodePetrelJSONNewCodable<T: ATProtocolValue & PetrelJSONEncodable>(
        _: T.Type,
        box: _ATProtocolUnknownBox,
        to encoder: inout JSONDirectEncoder
    ) throws(CodingError.Encoding) {
        let typed = unsafeDowncast(box, to: _TypedRecordBox<T>.self)
        let typeID = T.typeIdentifier
        if typeID.isEmpty {
            try typed.value.encode(to: &encoder)
        } else {
            try _LexiconUnionNewCoding.encodeMember(typed.value, typeTag: typeID, to: &encoder)
        }
    }

    @available(macOS 26, iOS 26, tvOS 26, watchOS 26, visionOS 26, *)
    @usableFromInline
    override func encodeNewCodable(to encoder: inout JSONDirectEncoder) throws(CodingError.Encoding) {
        if let lexiconType = Value.self as? any(ATProtocolValue & _LexiconObjectNewCodable).Type {
            try Self._encodeLexiconNewCodable(lexiconType, box: self, to: &encoder)
        } else if let ncType = Value.self as? any(ATProtocolValue & PetrelJSONEncodable).Type {
            try Self._encodePetrelJSONNewCodable(ncType, box: self, to: &encoder)
        } else {
            let typeID = Value.typeIdentifier
            let data: Data
            do {
                data = try JSONEncoder().encode(value)
            } catch {
                throw CodingError.invalidEncodedValue(
                    valueDescription: String(describing: error),
                    at: encoder.codingPath
                )
            }
            let primitive: JSONPrimitive
            do {
                primitive = try _petrelNewJSONDecoder().decode(JSONPrimitive.self, from: data.bytes)
            } catch {
                throw CodingError.invalidEncodedValue(
                    valueDescription: String(describing: error),
                    at: encoder.codingPath
                )
            }
            if !typeID.isEmpty, case var .dictionary(pairs) = primitive {
                pairs.removeAll { $0.key == "$type" }
                pairs.insert((key: "$type", value: .string(typeID)), at: 0)
                try JSONPrimitive.dictionary(pairs).encode(to: &encoder)
            } else {
                try primitive.encode(to: &encoder)
            }
        }
    }

    @available(macOS 26, iOS 26, tvOS 26, watchOS 26, visionOS 26, *)
    private static func _encodeLexiconDAGCBOR<T: ATProtocolValue & _LexiconObjectCBORCodable>(
        _: T.Type,
        box: _ATProtocolUnknownBox,
        to encoder: inout CBORDirectEncoder
    ) throws(CodingError.Encoding) {
        let typed = unsafeDowncast(box, to: _TypedRecordBox<T>.self)
        let typeID = T.typeIdentifier
        try typed.value._encodeDAGCBOR(
            to: &encoder,
            withTypeTag: typeID.isEmpty ? nil : typeID
        )
    }

    @available(macOS 26, iOS 26, tvOS 26, watchOS 26, visionOS 26, *)
    private static func _encodePetrelCBORDAGCBOR<T: ATProtocolValue & PetrelCBOREncodable>(
        _: T.Type,
        box: _ATProtocolUnknownBox,
        to encoder: inout CBORDirectEncoder
    ) throws(CodingError.Encoding) {
        let typed = unsafeDowncast(box, to: _TypedRecordBox<T>.self)
        let typeID = T.typeIdentifier
        if typeID.isEmpty {
            try typed.value.encode(to: &encoder)
        } else {
            try _LexiconUnionCBORCoding.encodeMember(typed.value, typeTag: typeID, to: &encoder)
        }
    }

    @available(macOS 26, iOS 26, tvOS 26, watchOS 26, visionOS 26, *)
    @usableFromInline
    override func encodeDAGCBOR(to encoder: inout CBORDirectEncoder) throws(CodingError.Encoding) {
        if let lexiconType = Value.self as? any (ATProtocolValue & _LexiconObjectCBORCodable).Type {
            try Self._encodeLexiconDAGCBOR(lexiconType, box: self, to: &encoder)
        } else if let cborType = Value.self as? any (ATProtocolValue & PetrelCBOREncodable).Type {
            try Self._encodePetrelCBORDAGCBOR(cborType, box: self, to: &encoder)
        } else {
            do {
                let cborValue = try toCBORValue()
                let encoded = try DAGCBOR.encodeValue(cborValue)
                try encoder.encodeRawCBOR(encoded.bytes)
            } catch let encError as CodingError.Encoding {
                throw encError
            } catch {
                throw CodingError.invalidEncodedValue(
                    valueDescription: String(describing: error),
                    at: encoder.codingPath,
                    debugDescription: String(describing: error)
                )
            }
        }
    }

    @usableFromInline
    override func toCBORValue() throws -> Any {
        let cborValue = try value.toCBORValue()
        let typeID = Value.typeIdentifier
        guard !typeID.isEmpty else {
            return cborValue
        }
        if let map = cborValue as? OrderedCBORMap {
            var existingTypeIndex: Int?
            var hasDuplicateTypeEntries = false
            for index in map.entries.indices where map.entries[index].key == "$type" {
                if existingTypeIndex == nil {
                    existingTypeIndex = index
                } else {
                    hasDuplicateTypeEntries = true
                    break
                }
            }
            guard !hasDuplicateTypeEntries else {
                throw DAGCBORError.encodingFailed(
                    "Typed value \(typeID) contains duplicate discriminators"
                )
            }
            if let existingTypeIndex {
                guard map.entries[existingTypeIndex].value as? String == typeID else {
                    throw DAGCBORError.encodingFailed(
                        "Typed value discriminator does not match \(typeID)"
                    )
                }
                return map
            }
            return map.adding(key: "$type", value: typeID)
        }
        if var dictionary = cborValue as? [String: Any] {
            if let existingType = dictionary["$type"] {
                guard existingType as? String == typeID else {
                    throw DAGCBORError.encodingFailed(
                        "Typed value discriminator does not match \(typeID)"
                    )
                }
                return dictionary
            }
            dictionary["$type"] = typeID
            return dictionary
        }
        throw DAGCBORError.encodingFailed(
            "Typed value \(typeID) must encode as an object"
        )
    }
}

@available(macOS 26, iOS 26, tvOS 26, watchOS 26, visionOS 26, *)
@usableFromInline
final class _LexiconTypedRecordBox<
    Value: ATProtocolValue & _LexiconObjectCodable & _LexiconObjectNewCodable
>: _TypedRecordBox<Value>, @unchecked Sendable {
    @usableFromInline
    override func encode(to encoder: Encoder) throws {
        let typeID = Value.typeIdentifier
        try value._encode(
            to: encoder,
            withTypeTag: typeID.isEmpty ? nil : typeID
        )
    }

    @usableFromInline
    override func encodeNewCodable(to encoder: inout JSONDirectEncoder) throws(CodingError.Encoding) {
        let typeID = Value.typeIdentifier
        try value._encodeNewCodable(
            to: &encoder,
            withTypeTag: typeID.isEmpty ? nil : typeID
        )
    }
}

@usableFromInline
func _makeUnknownBox<T: ATProtocolValue>(_ value: T) -> _ATProtocolUnknownBox {
    _TypedRecordBox(value)
}

// MARK: - Decoding Mode Scope

/// Controls whether ``ATProtocolUnknown`` eagerly hydrates registered Lexicon types
/// during decoding or defers typed decoding until ``ATProtocolUnknown/decode(as:strict:)-uuhq``.
public enum ATProtocolUnknownDecodingMode: Sendable, Hashable {
    /// Default: eagerly decode registered Lexicon types on the decoding thread so UI
    /// code gets O(1) non-throwing main-thread access via ``ATProtocolUnknown/decoded(_:)``.
    case eager
    /// Skip eager `$type` registry dispatch and store raw ``ATProtoData`` directly.
    /// Ideal for high-throughput firehose, sync, and archive pipelines that inspect
    /// ``ATProtocolUnknown/typeIdentifier-property`` and decode only selected records on demand.
    ///
    /// - Important: Under the `swift-serialization` (NewCodable) JSON backend a lazy value keeps
    ///   the exact JSON bytes it was decoded from (already validated as one well-formed JSON
    ///   value) and re-encodes them **verbatim**: whitespace, key order, escapes and number
    ///   spelling are preserved, not canonicalized. Eager values, and lazy values encoded through
    ///   Foundation `Encoder`s or DAG-CBOR, are canonicalized. Two lazy values therefore compare
    ///   equal when their bytes match or when both decode to the same ``ATProtoData``; compare
    ///   against an eagerly typed value with ``ATProtocolUnknown/toData()`` instead of `==`.
    case lazy
}

@usableFromInline
enum _PetrelUnknownModeScope {
    @usableFromInline
    static let lazyArmed = Atomic<Bool>(false)

    // No second attribute on the task-local: the `@TaskLocal` macro in Xcode 27.0 (27A266a)
    // expands `@TaskLocal @usableFromInline static var` to `@usableFromInlinenonisolated static let`,
    // which does not compile. Inlinable code reads the value through the accessor below.
    @TaskLocal
    static var mode: ATProtocolUnknownDecodingMode = .eager

    @usableFromInline
    static var _isLazyMode: Bool { mode == .lazy }

    @inlinable
    @inline(__always)
    static var isLazy: Bool {
        lazyArmed.load(ordering: .relaxed) && _isLazyMode
    }

    @usableFromInline
    static let genericArmed = Atomic<Bool>(false)

    // Set by `ATProtoDecoding.withGenericUnknownDecoding(_:)`: a lazy slot is materialized as
    // `ATProtoData` on every backend instead of being kept as raw bytes. No second attribute on
    // the task-local (see `mode` above).
    @TaskLocal
    static var materializeGeneric = false

    @usableFromInline
    static var _isMaterializingGeneric: Bool { materializeGeneric }

    @inlinable
    @inline(__always)
    static var isMaterializingGeneric: Bool {
        genericArmed.load(ordering: .relaxed) && _isMaterializingGeneric
    }
}

// MARK: - ATProtocolUnknown

/// Represents a Lexicon `unknown` value (typically an open-ended AT Protocol record
/// such as `app.bsky.feed.defs#postView.record`, `com.atproto.repo.getRecord.Output.value`,
/// or an open union's `.unexpected` branch).
///
/// By default, registered core and overlay Lexicon types decode eagerly on the background
/// decoding thread into a single-allocation `_TypedRecordBox<T>`, giving SwiftUI views
/// O(1) non-throwing access via `record.decoded(AppBskyFeedPost.self)`. Unregistered,
/// schema-drifted, or lazily decoded payloads are preserved losslessly as ``ATProtoData``
/// and can be decoded on demand into any `Decodable` type via `try record.decode(as: MyType.self)`.
///
/// A payload Petrel refuses to build in memory (nesting deeper than
/// ``ATProtoData/maxDecodingDepth``) is replaced by a placeholder instead of failing the
/// enclosing response; ``decodingFailure`` reports it. See ``ATProtocolDecodingFailure``.
public struct ATProtocolUnknown: ATProtocolCodable, ATProtocolValue, Sendable, Hashable {
    @usableFromInline
    // swiftformat:disable:next redundantSendable
    enum _Storage: Sendable {
        case typed(_ATProtocolUnknownBox)
        case data(ATProtoData)
        case rawJSON([UInt8])
        case rawDAGCBOR(Data)
    }

    @usableFromInline
    let _storage: _Storage

    public static let typeIdentifier = ""

    @usableFromInline
    init(_storage: _Storage) {
        self._storage = _storage
    }

    // MARK: - Construction

    /// Wraps a concrete `ATProtocolValue` record in a single-allocation typed box.
    @inlinable
    public init<T: ATProtocolValue>(_ value: T) {
        if let already = value as? ATProtocolUnknown {
            self = already
        } else if let raw = value as? ATProtoData {
            _storage = .data(raw)
        } else {
            _storage = .typed(_TypedRecordBox(value))
        }
    }

    /// Wraps an erased `any ATProtocolValue` by opening its concrete type into a
    /// single-allocation typed box.
    public init(erasing value: any ATProtocolValue) {
        if let already = value as? ATProtocolUnknown {
            self = already
        } else if let raw = value as? ATProtoData {
            _storage = .data(raw)
        } else {
            _storage = .typed(_makeUnknownBox(value))
        }
    }

    /// Wraps raw untyped ``ATProtoData`` directly without eager typed hydration.
    @inlinable
    public init(data: ATProtoData) {
        _storage = .data(data)
    }

    /// Convenience factory wrapping a concrete record, e.g. `record: .record(post)`.
    @inlinable
    public static func record<T: ATProtocolValue>(_ value: T) -> ATProtocolUnknown {
        ATProtocolUnknown(value)
    }

    /// Convenience factory wrapping an erased `any ATProtocolValue`.
    public static func record(erasing value: any ATProtocolValue) -> ATProtocolUnknown {
        ATProtocolUnknown(erasing: value)
    }

    /// Convenience factory wrapping raw ``ATProtoData``.
    @inlinable
    public static func data(_ value: ATProtoData) -> ATProtocolUnknown {
        ATProtocolUnknown(data: value)
    }

    // MARK: - Reading & Decoding

    /// O(1) non-throwing access to an eagerly decoded record of type `T`.
    ///
    /// Performs a single concrete class-pointer check (no re-decoding, no existential
    /// unpacking). Returns `nil` if this slot holds a different type or raw ``ATProtoData``.
    @inlinable
    public func decoded<T: ATProtocolValue>(_: T.Type = T.self) -> T? {
        if case let .typed(box) = _storage, let typedBox = box as? _TypedRecordBox<T> {
            return typedBox.value
        }
        return nil
    }

    /// Decodes this slot as `T`.
    ///
    /// - Fast path: if already eagerly decoded as `T`, returns it in O(1).
    /// - On-demand path: if holding raw ``ATProtoData`` (unregistered `$type`, schema-drifted,
    ///   or decoded under `.lazy` mode), decodes `T` directly in memory via ``ATProtoDataDecoder``.
    /// - Projection path: if holding a different typed record and the caller requests a custom
    ///   `Decodable` projection (or `ATProtoData`), projects to `ATProtoData` and decodes `T`.
    public func decode<T: Decodable>(
        as _: T.Type = T.self,
        strict: Bool = false
    ) throws -> T {
        if T.self == ATProtocolUnknown.self {
            return self as! T
        }
        if T.self == ATProtoData.self {
            if case let .rawJSON(bytes) = _storage {
                return try Self._decodeRawJSONToData(bytes, strict: strict) as! T
            }
            return try toData() as! T
        }
        switch _storage {
        case let .typed(box):
            if let direct = box.erasedValue as? T {
                return direct
            }
            let projected = try toData()
            return try projected.decode(as: T.self, strict: strict)
        case let .data(raw):
            return try raw.decode(as: T.self, strict: strict)
        case let .rawJSON(bytes):
            return try Self._decodeRawJSON(bytes, as: T.self, strict: strict)
        case let .rawDAGCBOR(data):
            return try Self._decodeRawDAGCBOR(data, as: T.self, strict: strict)
        }
    }

    /// Specialized O(1) overload when `T` conforms to `ATProtocolValue`.
    public func decode<T: ATProtocolValue>(
        as _: T.Type = T.self,
        strict: Bool = false
    ) throws -> T {
        if T.self == ATProtocolUnknown.self {
            return self as! T
        }
        if T.self == ATProtoData.self {
            if case let .rawJSON(bytes) = _storage {
                return try Self._decodeRawJSONToData(bytes, strict: strict) as! T
            }
            if case let .rawDAGCBOR(data) = _storage {
                return try Self._decodeRawDAGCBORToData(data, strict: strict) as! T
            }
            return try toData() as! T
        }
        switch _storage {
        case let .typed(box):
            if let typedBox = box as? _TypedRecordBox<T> {
                return typedBox.value
            }
            let projected = try toData()
            return try projected.decode(as: T.self, strict: strict)
        case let .data(raw):
            return try raw.decode(as: T.self, strict: strict)
        case let .rawJSON(bytes):
            return try Self._decodeRawJSON(bytes, as: T.self, strict: strict)
        case let .rawDAGCBOR(data):
            return try Self._decodeRawDAGCBOR(data, as: T.self, strict: strict)
        }
    }

    @usableFromInline
    static func _decodeRawJSONToData(
        _ bytes: [UInt8],
        strict: Bool = false
    ) throws -> ATProtoData {
        if #available(macOS 26, iOS 26, tvOS 26, watchOS 26, visionOS 26, *),
           _PetrelSerializationBackendControl.shouldUseNewCodable
        {
            return try _decodeRawJSONToDataNC(bytes, strict: strict)
        }
        let decoder = strict ? ATProtoDecoding.strictJSONDecoder() : JSONDecoder()
        return try decoder.decode(ATProtoData.self, from: Data(bytes))
    }

    static func _decodeRawJSON<T: Decodable>(
        _ bytes: [UInt8],
        as _: T.Type,
        strict: Bool
    ) throws -> T {
        if #available(macOS 26, iOS 26, tvOS 26, watchOS 26, visionOS 26, *),
           _PetrelSerializationBackendControl.shouldUseNewCodable,
           let ncType = T.self as? any PetrelJSONDecodable.Type
        {
            return try _openDecodeRawJSONNC(ncType, bytes: bytes, strict: strict, as: T.self)
        }
        return try _decodeRawJSONToData(bytes, strict: strict).decode(as: T.self, strict: strict)
    }

    static func _peekRawJSONTypeIdentifier(_ bytes: [UInt8]) -> String? {
        guard bytes.first == 0x7B else { return nil }
        if #available(macOS 26, iOS 26, tvOS 26, watchOS 26, visionOS 26, *) {
            return _peekRawJSONTypeIdentifierNC(bytes)
        }
        return (try? _decodeRawJSONToData(bytes))?.typeIdentifier
    }

    @usableFromInline
    static func _decodeRawDAGCBORToData(
        _ data: Data,
        strict: Bool = false
    ) throws -> ATProtoData {
        if strict {
            return try _PetrelNewCodableStrictScope.withStrict {
                try ATProtoData.decodedFromDAGCBOR(data)
            }
        }
        return try ATProtoData.decodedFromDAGCBOR(data)
    }

    static func _decodeRawDAGCBOR<T: Decodable>(
        _ data: Data,
        as _: T.Type,
        strict: Bool
    ) throws -> T {
        if #available(macOS 26, iOS 26, tvOS 26, watchOS 26, visionOS 26, *),
           _PetrelSerializationBackendControl.shouldUseNewCodable,
           let cborType = T.self as? any PetrelCBORDecodable.Type
        {
            return try _openDecodeRawDAGCBORNC(cborType, data: data, strict: strict, as: T.self)
        }
        return try _decodeRawDAGCBORToData(data, strict: strict).decode(as: T.self, strict: strict)
    }

    static func _peekRawDAGCBORTypeIdentifier(_ data: Data) -> String? {
        guard let first = data.first, (first >> 5) == 5 else { return nil }
        if #available(macOS 26, iOS 26, tvOS 26, watchOS 26, visionOS 26, *) {
            return _peekRawDAGCBORTypeIdentifierNC(data)
        }
        return (try? _decodeRawDAGCBORToData(data))?.typeIdentifier
    }

    /// Whether this slot holds an eagerly decoded typed record (as opposed to raw ``ATProtoData``).
    @inlinable
    public var isTyped: Bool {
        if case .typed = _storage { return true }
        return false
    }

    /// The `$type` discriminator string if known (either from the typed record's static
    /// `typeIdentifier` or from the raw data's `"$type"` string field).
    public var typeIdentifier: String? {
        switch _storage {
        case let .typed(box):
            let id = box.typeIdentifier
            return id.isEmpty ? nil : id
        case let .data(raw):
            return raw.typeIdentifier
        case let .rawJSON(bytes):
            return Self._peekRawJSONTypeIdentifier(bytes)
        case let .rawDAGCBOR(data):
            return Self._peekRawDAGCBORTypeIdentifier(data)
        }
    }

    /// The underlying raw ``ATProtoData`` if this slot was not hydrated into a typed record;
    /// `nil` when ``isTyped`` is `true`. Use ``toData()`` to project any slot to `ATProtoData`.
    ///
    /// A lazily captured slot (see ``ATProtocolUnknownDecodingMode/lazy``) is converted on
    /// access. Its bytes are always well-formed JSON, but they can still fail the AT Protocol
    /// data model (for example an invalid `$link` CID or an out-of-range integer); such a slot
    /// also reports `nil` here. Call ``toData()`` to get that error instead of `nil`.
    public var rawData: ATProtoData? {
        switch _storage {
        case .typed:
            return nil
        case let .data(raw):
            return raw
        case let .rawJSON(bytes):
            switch Self._lazySemanticValue(bytes) {
            case let .success(data): return data
            case .failure: return nil
            }
        case let .rawDAGCBOR(data):
            switch Self._lazyDAGCBORSemanticValue(data) {
            case let .success(decoded): return decoded
            case .failure: return nil
            }
        }
    }

    /// Converts lazily captured JSON bytes to ``ATProtoData`` for `==`, `hash(into:)` and
    /// ``rawData``. A failure is returned, never dropped: `==` then falls back to byte
    /// equality and `hash(into:)` hashes the bytes, which keeps the two consistent.
    @usableFromInline
    static func _lazySemanticValue(_ bytes: [UInt8]) -> Result<ATProtoData, any Error> {
        Result { try _decodeRawJSONToData(bytes) }
    }

    @usableFromInline
    static func _lazyDAGCBORSemanticValue(_ data: Data) -> Result<ATProtoData, any Error> {
        Result { try _decodeRawDAGCBORToData(data) }
    }

    /// The erased `ATProtocolValue` if eagerly decoded as a typed record; `nil` otherwise.
    public var erasedValue: (any ATProtocolValue)? {
        if case let .typed(box) = _storage {
            return box.erasedValue
        }
        return nil
    }

    /// Projects this slot to pure ``ATProtoData`` (O(1) when already `.data`; converts via
    /// `toCBORValue()` when `.typed`; decodes lazily when `.rawJSON` or `.rawDAGCBOR`).
    public func toData() throws -> ATProtoData {
        switch _storage {
        case let .data(raw):
            return raw
        case let .typed(box):
            return try ATProtoData.fromCBORValue(box.toCBORValue())
        case let .rawJSON(bytes):
            return try Self._decodeRawJSONToData(bytes)
        case let .rawDAGCBOR(data):
            return try Self._decodeRawDAGCBORToData(data)
        }
    }

    // MARK: - Equatable, Hashable, ATProtocolValue

    public static func == (lhs: ATProtocolUnknown, rhs: ATProtocolUnknown) -> Bool {
        switch (lhs._storage, rhs._storage) {
        case let (.typed(a), .typed(b)):
            return a.isEqual(to: b)
        case let (.data(a), .data(b)):
            return a == b
        case let (.rawJSON(a), .rawJSON(b)):
            // Byte-equal, or both convert to the same data model value. Bytes that fail
            // conversion are equal only to identical bytes (see `hash(into:)`).
            if a == b { return true }
            guard case let .success(da) = _lazySemanticValue(a),
                  case let .success(db) = _lazySemanticValue(b)
            else { return false }
            return da == db
        case let (.rawDAGCBOR(a), .rawDAGCBOR(b)):
            if a == b { return true }
            guard case let .success(da) = _lazyDAGCBORSemanticValue(a),
                  case let .success(db) = _lazyDAGCBORSemanticValue(b)
            else { return false }
            return da == db
        case let (.rawJSON(bytes), .data(data)), let (.data(data), .rawJSON(bytes)):
            guard case let .success(decoded) = _lazySemanticValue(bytes) else { return false }
            return decoded == data
        case let (.rawDAGCBOR(cbor), .data(data)), let (.data(data), .rawDAGCBOR(cbor)):
            guard case let .success(decoded) = _lazyDAGCBORSemanticValue(cbor) else { return false }
            return decoded == data
        case let (.rawDAGCBOR(cbor), .rawJSON(json)), let (.rawJSON(json), .rawDAGCBOR(cbor)):
            guard case let .success(da) = _lazyDAGCBORSemanticValue(cbor),
                  case let .success(db) = _lazySemanticValue(json)
            else { return false }
            return da == db
        default:
            // A typed record never equals a raw (`.data` / `.rawJSON` / `.rawDAGCBOR`) slot, even when it
            // projects to the same data: `hash(into:)` hashes typed boxes by value, and
            // projecting every typed value for hashing would cost a CBOR round-trip.
            return false
        }
    }

    public func hash(into hasher: inout Hasher) {
        switch _storage {
        case let .typed(box):
            hasher.combine(0 as UInt8)
            box.hash(into: &hasher)
        case let .data(raw):
            hasher.combine(1 as UInt8)
            hasher.combine(raw)
        case let .rawJSON(bytes):
            // Must match `==`: convertible bytes hash like the equal `.data` value; bytes that
            // fail conversion are equal only to identical bytes, so they hash the bytes.
            switch Self._lazySemanticValue(bytes) {
            case let .success(raw):
                hasher.combine(1 as UInt8)
                hasher.combine(raw)
            case .failure:
                hasher.combine(2 as UInt8)
                hasher.combine(bytes)
            }
        case let .rawDAGCBOR(data):
            switch Self._lazyDAGCBORSemanticValue(data) {
            case let .success(raw):
                hasher.combine(1 as UInt8)
                hasher.combine(raw)
            case .failure:
                hasher.combine(3 as UInt8)
                hasher.combine(data)
            }
        }
    }

    // MARK: - Registry API

    public typealias DecoderFunction = @Sendable (Decoder) throws -> ATProtocolUnknown
    typealias BoxDecoderFunction = @Sendable (Decoder) throws -> _ATProtocolUnknownBox

    /// Lock-free static dispatch table for core Lexicon types, plus a `Mutex`-guarded
    /// override map for overlay namespaces (`PetrelOzone` and overlay packages for custom apps).
    @usableFromInline
    final class Registry: Sendable {
        @usableFromInline
        // swiftformat:disable:next redundantSendable
        struct Entry: Sendable {
            let decode: DecoderFunction
            let decodeBox: BoxDecoderFunction?
            let typeIdentifierVerified: Bool
            let isCoreID: Bool
            let isPureEligibleCoreType: Bool
            let registeredType: ObjectIdentifier?
            let newCodableBox: (any Sendable)?

            func typedBox(from decoder: Decoder) -> _ATProtocolUnknownBox? {
                if let decodeBox {
                    return try? decodeBox(decoder)
                }
                guard let decoded = try? decode(decoder), case let .typed(box) = decoded._storage else {
                    return nil
                }
                return box
            }
        }

        @usableFromInline
        // swiftformat:disable:next redundantSendable
        struct CoreMetadata: Sendable {
            @usableFromInline
            let typeIdentifierVerified: Bool
            @usableFromInline
            let isPureEligibleCoreType: Bool

            @inlinable
            init(typeIdentifierVerified: Bool, isPureEligibleCoreType: Bool) {
                self.typeIdentifierVerified = typeIdentifierVerified
                self.isPureEligibleCoreType = isPureEligibleCoreType
            }
        }

        @usableFromInline
        // swiftformat:disable:next redundantSendable
        enum ResolvedEntry: Sendable {
            case core(type: String, typeIdentifierVerified: Bool, isPureEligibleCoreType: Bool)
            case override(Entry)

            var typeIdentifierVerified: Bool {
                switch self {
                case let .core(_, verified, _): verified
                case let .override(entry): entry.typeIdentifierVerified
                }
            }

            var isPureEligibleCoreType: Bool {
                switch self {
                case let .core(_, _, pure): pure
                case let .override(entry): entry.isPureEligibleCoreType
                }
            }

            func typedBox(from decoder: Decoder) -> _ATProtocolUnknownBox? {
                switch self {
                case let .core(type, _, _):
                    return Registry.decodeCoreTyped(type, from: decoder)
                case let .override(entry):
                    return entry.typedBox(from: decoder)
                }
            }
        }

        private let overrides = Mutex<[String: Entry]>([:])
        private let hasAnyOverride = Atomic<Bool>(false)
        private let hasCoreOverride = Atomic<Bool>(false)

        @usableFromInline
        var hasCoreOverrideFast: Bool {
            hasCoreOverride.load(ordering: .acquiring)
        }

        @usableFromInline
        var hasAnyOverrideFast: Bool {
            hasAnyOverride.load(ordering: .acquiring)
        }

        init() {}

        @inline(__always)
        @usableFromInline
        static func isGeneratedObject<T>(_ type: T.Type) -> Bool {
            type is any _LexiconObjectCodable.Type
        }

        @available(macOS 26, iOS 26, tvOS 26, watchOS 26, visionOS 26, *)
        @inlinable
        @inline(__always)
        static func coreDispatchPrefixRange(_ bytes: Span<UInt8>) -> Range<Int>? {
            var dots = 0
            let count = bytes.count
            var i = 0
            while i < count {
                let b = bytes[unchecked: i]
                if b >= 0x80 {
                    return nil
                }
                if b == 0x23 { // '#'
                    return 0 ..< i
                }
                if b == 0x2E { // '.'
                    dots += 1
                    if dots == 3 {
                        return 0 ..< i
                    }
                }
                i &+= 1
            }
            return 0 ..< count
        }

        @inline(__always)
        static func coreDispatchPrefix(_ type: String) -> Substring {
            let utf8 = type.utf8
            var dots = 0
            var i = utf8.startIndex
            while i < utf8.endIndex {
                let b = utf8[i]
                if b >= 0x80 {
                    return ""
                }
                if b == 0x23 { // '#'
                    return type[..<i]
                }
                if b == 0x2E { // '.'
                    dots += 1
                    if dots == 3 {
                        return type[..<i]
                    }
                }
                utf8.formIndex(after: &i)
            }
            return type[...]
        }

        @inline(__always)
        static func decodeCoreFoundation<T: ATProtocolValue & Decodable>(
            _: T.Type,
            label: String,
            from decoder: Decoder
        ) -> _ATProtocolUnknownBox? {
            do {
                return try _TypedRecordBox(T(from: decoder))
            } catch {
                LogManager.logDebug("Error decoding \(label): \(error)")
                return nil
            }
        }

        @available(macOS 26, iOS 26, tvOS 26, watchOS 26, visionOS 26, *)
        @inlinable
        @inline(__always)
        static func decodeCoreNC<
            T: ATProtocolValue & _LexiconObjectCodable & _LexiconObjectNewCodable,
            D: JSONDecoderProtocol & ~Escapable
        >(
            _: T.Type,
            from decoder: inout D
        ) throws(CodingError.Decoding) -> _ATProtocolUnknownBox? {
            try _LexiconTypedRecordBox(decoder.decode(T.self))
        }

        @available(macOS 26, iOS 26, tvOS 26, watchOS 26, visionOS 26, *)
        @inlinable
        @inline(__always)
        static func decodeCoreNC<T: ATProtocolValue & PetrelJSONDecodable, D: JSONDecoderProtocol & ~Escapable>(
            _: T.Type,
            from decoder: inout D
        ) throws(CodingError.Decoding) -> _ATProtocolUnknownBox? {
            try _TypedRecordBox(decoder.decode(T.self))
        }

        @available(macOS 26, iOS 26, tvOS 26, watchOS 26, visionOS 26, *)
        @inlinable
        @inline(__always)
        static func decodeCoreNC<T: ATProtocolValue & Decodable, D: JSONDecoderProtocol & ~Escapable>(
            _: T.Type,
            from _: inout D
        ) throws(CodingError.Decoding) -> _ATProtocolUnknownBox? {
            nil
        }

        @available(macOS 26, iOS 26, tvOS 26, watchOS 26, visionOS 26, *)
        @inlinable
        @inline(__always)
        static func decodeCoreCBOR<
            T: ATProtocolValue & _LexiconObjectCodable & _LexiconObjectNewCodable & _LexiconObjectCBORCodable,
            D: CBORDecoderProtocol & ~Escapable
        >(
            _: T.Type,
            from decoder: inout D
        ) throws(CodingError.Decoding) -> _ATProtocolUnknownBox? {
            try _LexiconTypedRecordBox(decoder.decode(T.self))
        }

        @available(macOS 26, iOS 26, tvOS 26, watchOS 26, visionOS 26, *)
        @inlinable
        @inline(__always)
        static func decodeCoreCBOR<
            T: ATProtocolValue & _LexiconObjectCodable & _LexiconObjectNewCodable & _LexiconObjectCBORCodable
        >(
            _: T.Type,
            from decoder: inout CBORParserDecoder
        ) throws(CodingError.Decoding) -> _ATProtocolUnknownBox? {
            try _LexiconTypedRecordBox(T._decodeDAGCBOR(from: &decoder, hidingTypeTag: false))
        }

        @available(macOS 26, iOS 26, tvOS 26, watchOS 26, visionOS 26, *)
        @inlinable
        @inline(__always)
        static func decodeCoreCBOR<T: ATProtocolValue & PetrelCBORDecodable, D: CBORDecoderProtocol & ~Escapable>(
            _: T.Type,
            from decoder: inout D
        ) throws(CodingError.Decoding) -> _ATProtocolUnknownBox? {
            try _TypedRecordBox(decoder.decode(T.self))
        }

        @available(macOS 26, iOS 26, tvOS 26, watchOS 26, visionOS 26, *)
        @inlinable
        @inline(__always)
        static func decodeCoreCBOR<T: ATProtocolValue & Decodable, D: CBORDecoderProtocol & ~Escapable>(
            _: T.Type,
            from _: inout D
        ) throws(CodingError.Decoding) -> _ATProtocolUnknownBox? {
            nil
        }

        static func typedDecoders<T: ATProtocolValue & Decodable>(
            _: T.Type,
            label: String
        ) -> (decode: DecoderFunction, decodeBox: BoxDecoderFunction, newCodableBox: (any Sendable)?) {
            let decode: DecoderFunction = { decoder in
                let value = try T(from: decoder)
                return ATProtocolUnknown(value)
            }
            let decodeBox: BoxDecoderFunction = { decoder in
                do {
                    return try _TypedRecordBox(T(from: decoder))
                } catch {
                    LogManager.logDebug("Error decoding \(label): \(error)")
                    throw error
                }
            }
            let newCodableBox: (any Sendable)?
            if #available(macOS 26, iOS 26, tvOS 26, watchOS 26, visionOS 26, *),
               let ncType = T.self as? any(ATProtocolValue & PetrelJSONDecodable).Type
            {
                newCodableBox = ATProtocolUnknown._makeNewCodableEntryBox(ncType)
            } else {
                newCodableBox = nil
            }
            return (decode, decodeBox, newCodableBox)
        }

        /// Resolves a `$type` identifier without acquiring any lock on the common core path.
        /// Even after overlay packages register custom namespaces (e.g. `com.example.*`),
        /// core lookups remain lock-free unless an overlay explicitly overrides a core ID.
        func resolve(for type: String) -> ResolvedEntry? {
            if hasCoreOverride.load(ordering: .acquiring) {
                if let override = overrides.withLock({ $0[type] }) {
                    return .override(override)
                }
                if let meta = Self.coreTypeMetadata(for: type) {
                    return .core(
                        type: type,
                        typeIdentifierVerified: meta.typeIdentifierVerified,
                        isPureEligibleCoreType: meta.isPureEligibleCoreType
                    )
                }
                return nil
            }

            if let meta = Self.coreTypeMetadata(for: type) {
                return .core(
                    type: type,
                    typeIdentifierVerified: meta.typeIdentifierVerified,
                    isPureEligibleCoreType: meta.isPureEligibleCoreType
                )
            }
            if hasAnyOverride.load(ordering: .acquiring), let override = overrides.withLock({ $0[type] }) {
                return .override(override)
            }
            return nil
        }

        func register(
            _ type: String,
            registeredType: ObjectIdentifier?,
            typeIdentifierMatches: Bool,
            decodeBox: BoxDecoderFunction?,
            newCodableBox: (any Sendable)? = nil,
            _ decoderFunction: @escaping DecoderFunction
        ) {
            let isCore = Self.coreTypeMetadata(for: type) != nil
            overrides.withLock { overrides in
                let previous = overrides[type]
                let isCoreID = isCore || (previous?.isCoreID ?? false)
                var verified = registeredType != nil && typeIdentifierMatches && !isCoreID
                if verified, let previous {
                    verified = previous.typeIdentifierVerified && previous.registeredType == registeredType
                }
                overrides[type] = Entry(
                    decode: decoderFunction,
                    decodeBox: decodeBox,
                    typeIdentifierVerified: verified,
                    isCoreID: isCoreID,
                    isPureEligibleCoreType: false,
                    registeredType: registeredType,
                    newCodableBox: newCodableBox
                )
                hasAnyOverride.store(true, ordering: .releasing)
                if isCoreID {
                    hasCoreOverride.store(true, ordering: .releasing)
                }
            }
        }
    }

    @usableFromInline
    static let registry = Registry()

    /// Registers a custom closure decoder for a Lexicon `$type` identifier.
    public static func registerDecoder(
        forType type: String,
        _ decoderFunction: @escaping DecoderFunction
    ) {
        registry.register(
            type,
            registeredType: nil,
            typeIdentifierMatches: false,
            decodeBox: nil,
            decoderFunction
        )
    }

    /// Registers a generated or custom `ATProtocolValue` overlay type so values carrying
    /// `$type == type` decode eagerly into a single-allocation typed box.
    public static func registerDecoder<T: ATProtocolValue & Decodable>(
        forType type: String,
        as valueType: T.Type
    ) {
        let decoders = Registry.typedDecoders(valueType, label: type)
        registry.register(
            type,
            registeredType: ObjectIdentifier(valueType),
            typeIdentifierMatches: T.typeIdentifier == type,
            decodeBox: decoders.decodeBox,
            newCodableBox: decoders.newCodableBox,
            decoders.decode
        )
    }

    // MARK: - Foundation Codable

    public init(from decoder: Decoder) throws {
        _PetrelPureDecodeScope.markImpure()

        // Fast path when decoding from an in-memory ATProtoDataDecoder.
        if let memDecoder = decoder as? ATProtoDataDecoder {
            self = Self._hydrateFromData(
                memDecoder.value,
                userInfo: memDecoder.userInfo
            )
            return
        }

        // Lazy mode: skip registry dispatch completely and capture pure ATProtoData.
        if _PetrelUnknownModeScope.isLazy {
            _storage = try .data(Self._decodeSlotData(from: decoder).data)
            return
        }

        // Typed-first fast path for pure core objects when Foundation JSONDecoder is active.
        // Skip speculative typed-first if already nested inside an outer speculative decode
        // so deeply nested open-union chains stay strictly O(depth).
        if _PetrelPureDecodeScope.current == nil,
           let keyed = try? decoder.container(keyedBy: LexiconCodingKey.self),
           keyed.contains("$type"),
           let typeValue = try? keyed.decode(String.self, forKey: "$type"),
           let resolved = Self.registry.resolve(for: typeValue)
        {
            if resolved.isPureEligibleCoreType {
                let pureBox = _PetrelPureBoxTLS.borrowReset()
                let decodedBox: _ATProtocolUnknownBox? = _PetrelPureDecodeScope.$current.withValue(pureBox) {
                    resolved.typedBox(from: decoder)
                }
                if let decodedBox, pureBox.isPure {
                    _storage = .typed(decodedBox)
                    return
                }
                // Impure core record (extraFields, degraded optional, nested unknown):
                // decode raw ATProtoData and verify lossless fidelity.
                let (rawData, degraded) = try Self._decodeSlotData(from: decoder)
                if !degraded,
                   let decodedBox,
                   let cborVal = try? decodedBox.toCBORValue(),
                   ATProtoData.isSpecTolerantMatch(typed: ATProtoData.fromCBORValue(cborVal), raw: rawData)
                {
                    _storage = .typed(decodedBox)
                } else {
                    _storage = .data(rawData)
                }
                return
            }
        }

        // Standard path: decode pure ATProtoData once, then hydrate registered $type if present.
        let (rawData, degraded) = try Self._decodeSlotData(from: decoder)
        if degraded {
            _storage = .data(rawData)
            return
        }
        self = Self._hydrateFromData(rawData, userInfo: decoder.userInfo)
    }

    /// Decodes the untyped data for this slot from a Foundation `Decoder`.
    ///
    /// A value nested deeper than ``ATProtoData/maxDecodingDepth`` does not fail the enclosing
    /// response: lenient decoding returns an ``ATProtocolDecodingFailure`` placeholder instead
    /// (`degraded == true`). Strict decoding rethrows.
    static func _decodeSlotData(from decoder: Decoder) throws -> (data: ATProtoData, degraded: Bool) {
        do {
            return try (ATProtoData(from: decoder), false)
        } catch {
            guard ATProtoData._isNestingDepthExceeded(error), !decoder.isATProtoStrictDecoding else {
                throw error
            }
            let keyed = try? decoder.container(keyedBy: LexiconCodingKey.self)
            let originalType = try? keyed?.decode(String.self, forKey: "$type")
            return (ATProtocolDecodingFailure._nestingDepthPlaceholder(originalTypeIdentifier: originalType), true)
        }
    }

    static func _hydrateFromData(
        _ rawData: ATProtoData,
        userInfo: [CodingUserInfoKey: Any] = [:]
    ) -> ATProtocolUnknown {
        guard !_PetrelUnknownModeScope.isLazy,
              case let .object(dict) = rawData,
              case let .string(typeValue)? = dict["$type"],
              let resolved = registry.resolve(for: typeValue)
        else {
            return ATProtocolUnknown(data: rawData)
        }
        let memDecoder = ATProtoDataDecoder(value: rawData, userInfo: userInfo)
        guard let box = resolved.typedBox(from: memDecoder),
              let cborVal = try? box.toCBORValue(),
              ATProtoData.isSpecTolerantMatch(typed: ATProtoData.fromCBORValue(cborVal), raw: rawData)
        else {
            return ATProtocolUnknown(data: rawData)
        }
        return ATProtocolUnknown(_storage: .typed(box))
    }

    public func encode(to encoder: Encoder) throws {
        switch _storage {
        case let .typed(box):
            try box.encode(to: encoder)
        case let .data(raw):
            try raw.encode(to: encoder)
        case let .rawJSON(bytes):
            try Self._decodeRawJSONToData(bytes).encode(to: encoder)
        case let .rawDAGCBOR(data):
            try Self._decodeRawDAGCBORToData(data).encode(to: encoder)
        }
    }

    // MARK: - DAG-CBOR

    public func toCBORValue() throws -> Any {
        switch _storage {
        case let .typed(box):
            return try box.toCBORValue()
        case let .data(raw):
            return try raw.toCBORValue()
        case let .rawJSON(bytes):
            return try Self._decodeRawJSONToData(bytes).toCBORValue()
        case let .rawDAGCBOR(data):
            return try Self._decodeRawDAGCBORToData(data).toCBORValue()
        }
    }

    /// Decodes a SwiftCBOR `CBOR` AST into `ATProtocolUnknown` (hydrating registered `$type`
    /// objects when in `.eager` mode and preserving raw `ATProtoData` otherwise).
    public static func fromCBOR(
        _ item: CBOR,
        stringifyUnsignedAboveIntMax: Bool = false
    ) throws -> ATProtocolUnknown {
        let rawData = try ATProtoData.fromCBOR(
            item,
            stringifyUnsignedAboveIntMax: stringifyUnsignedAboveIntMax
        )
        return _hydrateFromData(rawData)
    }

    /// Decodes raw DAG-CBOR bytes into `ATProtocolUnknown`.
    public static func decodedFromDAGCBOR(_ data: Data) throws -> ATProtocolUnknown {
        guard !data.isEmpty else {
            throw DAGCBORError.decodingFailed("Cannot decode empty data")
        }
        if #available(macOS 26, iOS 26, tvOS 26, watchOS 26, visionOS 26, *),
           _PetrelSerializationBackendControl.shouldUseNewCodable
        {
            do {
                return try NewCBORDecoder(options: .dagCBOR).decode(ATProtocolUnknown.self, fromData: data)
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
        let rawData = try ATProtoData.decodedFromDAGCBOR(data)
        return _hydrateFromData(rawData)
    }

    /// Decodes a validated repository record block into `ATProtocolUnknown`, applying repository
    /// limits and `stringifyUnsignedAboveIntMax` without `SwiftCBOR`.
    static func _decodePrevalidatedRecordDAGCBOR(
        from data: Data,
        limits: DAGCBOR.PreflightLimits,
        stringifyUnsignedAboveIntMax: Bool
    ) throws -> ATProtocolUnknown {
        try _decodePrevalidatedRecordDAGCBOR(
            from: data.bytes,
            limits: limits,
            stringifyUnsignedAboveIntMax: stringifyUnsignedAboveIntMax
        )
    }

    /// Borrowed-bytes form of
    /// ``_decodePrevalidatedRecordDAGCBOR(from:limits:stringifyUnsignedAboveIntMax:)``.
    static func _decodePrevalidatedRecordDAGCBOR(
        from bytes: RawSpan,
        limits: DAGCBOR.PreflightLimits,
        stringifyUnsignedAboveIntMax: Bool
    ) throws -> ATProtocolUnknown {
        if #available(macOS 26, iOS 26, tvOS 26, watchOS 26, visionOS 26, *),
           _PetrelSerializationBackendControl.shouldUseNewCodable
        {
            return try _decodePrevalidatedRecordDAGCBORNC(
                from: bytes,
                stringifyUnsignedAboveIntMax: stringifyUnsignedAboveIntMax
            )
        }
        let anyVal = try DAGCBOR.decodeAny(bytes, limits: limits)
        let rawData = try ATProtoData._fromDecodedAny(
            anyVal,
            stringifyUnsignedAboveIntMax: stringifyUnsignedAboveIntMax
        )
        return _hydrateFromData(rawData)
    }
}

// MARK: - Strict Decoding & Unknown Decoding Mode Entry Points

public extension CodingUserInfoKey {
    /// Set to `true` in a decoder's `userInfo` to make generated types reject malformed
    /// optional fields instead of dropping them. See ``ATProtoDecoding``.
    static let atprotoStrictDecoding = CodingUserInfoKey(rawValue: "Petrel.atprotoStrictDecoding")!
}

public extension Decoder {
    /// Whether this decoder was configured for strict Lexicon decoding.
    @inlinable
    var isATProtoStrictDecoding: Bool {
        if _PetrelNewCodableStrictScope.isStrict { return true }
        let info = userInfo
        if info.isEmpty { return false }
        return info[.atprotoStrictDecoding] as? Bool ?? false
    }
}

public extension KeyedDecodingContainer {
    @inlinable
    @inline(never)
    func _throwUnexpectedNull<T>(_ type: T.Type, forKey key: Key) throws -> Never {
        throw DecodingError.valueNotFound(
            type,
            DecodingError.Context(
                codingPath: codingPath + [key],
                debugDescription: "Property '\(key.stringValue)' is not nullable and must not be null"
            )
        )
    }

    @inlinable
    @inline(__always)
    func decodeIfPresent(_ type: Bool.Type, forKey key: Key, rejectingNull: Bool) throws -> Bool? {
        if rejectingNull {
            guard contains(key) else { return nil }
            if try decodeNil(forKey: key) {
                try _throwUnexpectedNull(type, forKey: key)
            }
            return try decode(type, forKey: key)
        }
        return try decodeIfPresent(Bool.self, forKey: key)
    }

    @inlinable
    @inline(__always)
    func decodeIfPresent(_ type: Int.Type, forKey key: Key, rejectingNull: Bool) throws -> Int? {
        if rejectingNull {
            guard contains(key) else { return nil }
            if try decodeNil(forKey: key) {
                try _throwUnexpectedNull(type, forKey: key)
            }
            return try decode(type, forKey: key)
        }
        return try decodeIfPresent(Int.self, forKey: key)
    }

    @inlinable
    @inline(__always)
    func decodeIfPresent(_ type: String.Type, forKey key: Key, rejectingNull: Bool) throws -> String? {
        if rejectingNull {
            guard contains(key) else { return nil }
            if try decodeNil(forKey: key) {
                try _throwUnexpectedNull(type, forKey: key)
            }
            return try decode(type, forKey: key)
        }
        return try decodeIfPresent(String.self, forKey: key)
    }

    /// `decodeIfPresent`, except that an explicit `null` is an error when `rejectingNull`
    /// is true.
    @inlinable
    @inline(__always)
    func decodeIfPresent<T: Decodable>(_ type: T.Type, forKey key: Key, rejectingNull: Bool) throws -> T? {
        if rejectingNull {
            guard contains(key) else { return nil }
            if try decodeNil(forKey: key) {
                try _throwUnexpectedNull(type, forKey: key)
            }
            return try decode(type, forKey: key)
        }
        return try decodeIfPresent(type, forKey: key)
    }
}

/// Decoding entry points for generated Lexicon types.
public enum ATProtoDecoding {
    /// A `JSONDecoder` that fails on any property that does not match its Lexicon schema.
    public static func strictJSONDecoder() -> JSONDecoder {
        let decoder = JSONDecoder()
        decoder.userInfo[.atprotoStrictDecoding] = true
        return decoder
    }

    /// Static zero-existential strict decode overload for types adopting `_PetrelFastJSONDecodable`.
    @inlinable
    public static func decodeStrict<T: _PetrelFastJSONDecodable>(_ type: T.Type, from data: Data) throws -> T {
        try PetrelJSON.decodeStrict(type, from: data)
    }

    /// Decodes `type` in strict Lexicon mode using `swift-serialization` on OS 26+
    /// (falling back to ``strictJSONDecoder()`` on earlier OS versions).
    @inlinable
    public static func decodeStrict<T: Decodable>(_ type: T.Type, from data: Data) throws -> T {
        try PetrelJSON.decodeStrict(type, from: data)
    }

    /// Executes `body` with ``ATProtocolUnknown`` configured to `.eager` (default) or `.lazy`
    /// decoding mode across both `swift-serialization` and Foundation decoders.
    public static func withUnknownDecodingMode<R>(
        _ mode: ATProtocolUnknownDecodingMode,
        _ body: () throws -> R
    ) rethrows -> R {
        if mode == .lazy {
            _PetrelUnknownModeScope.lazyArmed.store(true, ordering: .relaxed)
        }
        return try _PetrelUnknownModeScope.$mode.withValue(mode, operation: body)
    }

    /// Async overload of ``withUnknownDecodingMode(_:_:)``.
    public static func withUnknownDecodingMode<R: Sendable>(
        _ mode: ATProtocolUnknownDecodingMode,
        _ body: @Sendable () async throws -> R
    ) async rethrows -> R {
        if mode == .lazy {
            _PetrelUnknownModeScope.lazyArmed.store(true, ordering: .relaxed)
        }
        return try await _PetrelUnknownModeScope.$mode.withValue(mode) {
            try await body()
        }
    }

    /// Executes `body` with every ``ATProtocolUnknown`` slot decoded as complete generic
    /// ``ATProtoData``, on whichever serialization backend is active.
    ///
    /// Like ``ATProtocolUnknownDecodingMode/lazy`` this skips eager `$type` registry dispatch.
    /// Unlike `.lazy` under the `swift-serialization` backend, a slot is not kept as raw JSON
    /// or DAG-CBOR bytes: it is validated and built into ``ATProtoData`` while decoding
    /// (CID links, `$bytes`, integer bounds, duplicate keys and ``ATProtoData/maxDecodingDepth``
    /// are checked as the Foundation backend checks them in `.lazy` mode), and re-encodes from
    /// that value.
    public static func withGenericUnknownDecoding<R>(_ body: () throws -> R) rethrows -> R {
        _PetrelUnknownModeScope.lazyArmed.store(true, ordering: .relaxed)
        _PetrelUnknownModeScope.genericArmed.store(true, ordering: .relaxed)
        return try _PetrelUnknownModeScope.$mode.withValue(.lazy) {
            try _PetrelUnknownModeScope.$materializeGeneric.withValue(true, operation: body)
        }
    }

    /// Async overload of ``withGenericUnknownDecoding(_:)``.
    public static func withGenericUnknownDecoding<R: Sendable>(
        _ body: @Sendable () async throws -> R
    ) async rethrows -> R {
        _PetrelUnknownModeScope.lazyArmed.store(true, ordering: .relaxed)
        _PetrelUnknownModeScope.genericArmed.store(true, ordering: .relaxed)
        return try await _PetrelUnknownModeScope.$mode.withValue(.lazy) {
            try await _PetrelUnknownModeScope.$materializeGeneric.withValue(true) {
                try await body()
            }
        }
    }
}

// MARK: - Legacy Dynamic JSON Helper

public struct JSONValue: Codable {
    let value: Any

    public init(_ value: Any) {
        self.value = value
    }

    public init(from decoder: Decoder) throws {
        let container = try decoder.singleValueContainer()

        if container.decodeNil() {
            value = NSNull()
        } else if let bool = try? container.decode(Bool.self) {
            value = bool
        } else if let int = try? container.decode(Int.self) {
            value = int
        } else if let double = try? container.decode(Double.self) {
            value = double
        } else if let string = try? container.decode(String.self) {
            value = string
        } else if let array = try? container.decode([JSONValue].self) {
            value = array.map { $0.value }
        } else if let dict = try? container.decode([String: JSONValue].self) {
            value = dict.mapValues { $0.value }
        } else {
            throw DecodingError.dataCorruptedError(in: container, debugDescription: "Invalid JSON value")
        }
    }

    public func encode(to encoder: Encoder) throws {
        var container = encoder.singleValueContainer()

        switch value {
        case is NSNull:
            try container.encodeNil()
        case let bool as Bool:
            try container.encode(bool)
        case let int as Int:
            try container.encode(int)
        case let double as Double:
            try container.encode(double)
        case let string as String:
            try container.encode(string)
        case let array as [Any]:
            try container.encode(array.map { JSONValue($0) })
        case let dict as [String: Any]:
            try container.encode(dict.mapValues { JSONValue($0) })
        default:
            throw EncodingError.invalidValue(value, EncodingError.Context(
                codingPath: encoder.codingPath,
                debugDescription: "Invalid JSON value"
            ))
        }
    }
}

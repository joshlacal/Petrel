import Foundation
import NewCodable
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
internal class _ATProtocolUnknownBox: @unchecked Sendable {
    @usableFromInline
    var typeIdentifier: String { "" }

    @usableFromInline
    var erasedValue: any ATProtocolValue {
        fatalError("_ATProtocolUnknownBox.erasedValue must be overridden")
    }

    @usableFromInline
    func isEqual(to _: _ATProtocolUnknownBox) -> Bool {
        false
    }

    @usableFromInline
    func hash(into _: inout Hasher) {}

    @usableFromInline
    func encode(to _: Encoder) throws {
        fatalError("_ATProtocolUnknownBox.encode(to:) must be overridden")
    }

    @available(macOS 26, iOS 26, tvOS 26, watchOS 26, visionOS 26, *)
    @usableFromInline
    func encodeNewCodable(to _: inout JSONDirectEncoder) throws(CodingError.Encoding) {
        fatalError("_ATProtocolUnknownBox.encodeNewCodable(to:) must be overridden")
    }

    @usableFromInline
    func toCBORValue() throws -> Any {
        fatalError("_ATProtocolUnknownBox.toCBORValue() must be overridden")
    }
}

@usableFromInline
internal final class _TypedRecordBox<Value: ATProtocolValue>: _ATProtocolUnknownBox, @unchecked Sendable {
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

    @usableFromInline
    override func encode(to encoder: Encoder) throws {
        let typeID = Value.typeIdentifier
        if let lexiconObj = value as? any _LexiconObjectCodable {
            try lexiconObj._encode(
                to: encoder,
                withTypeTag: typeID.isEmpty ? nil : typeID
            )
        } else {
            try value.encode(to: encoder)
            if !typeID.isEmpty {
                var container = encoder.container(keyedBy: LexiconCodingKey.self)
                try container.encode(typeID, forKey: "$type")
            }
        }
    }

    @available(macOS 26, iOS 26, tvOS 26, watchOS 26, visionOS 26, *)
    @usableFromInline
    override func encodeNewCodable(to encoder: inout JSONDirectEncoder) throws(CodingError.Encoding) {
        let typeID = Value.typeIdentifier
        if let lexiconObj = value as? any _LexiconObjectNewCodable {
            try lexiconObj._encodeNewCodable(
                to: &encoder,
                withTypeTag: typeID.isEmpty ? nil : typeID
            )
        } else if let ncValue = value as? any PetrelJSONEncodable {
            if typeID.isEmpty {
                try ncValue.encode(to: &encoder)
            } else {
                try _LexiconUnionNewCoding.encodeMember(ncValue, typeTag: typeID, to: &encoder)
            }
        } else {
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
                primitive = try NewJSONDecoder().decode(JSONPrimitive.self, from: data.bytes)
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

@usableFromInline
internal func _makeUnknownBox<T: ATProtocolValue>(_ value: T) -> _ATProtocolUnknownBox {
    _TypedRecordBox(value)
}

// MARK: - Decoding Mode Scope

/// Controls whether ``ATProtocolUnknown`` eagerly hydrates registered Lexicon types
/// during decoding or defers typed decoding until ``ATProtocolUnknown/decode(as:strict:)``.
public enum ATProtocolUnknownDecodingMode: Sendable, Hashable {
    /// Default: eagerly decode registered Lexicon types on the decoding thread so UI
    /// code gets O(1) non-throwing main-thread access via ``ATProtocolUnknown/decoded(_:)``.
    case eager
    /// Skip eager `$type` registry dispatch and store raw ``ATProtoData`` directly.
    /// Ideal for high-throughput firehose, sync, and archive pipelines that inspect
    /// ``ATProtocolUnknown/typeIdentifier`` and decode only selected records on demand.
    case lazy
}

@usableFromInline
internal enum _PetrelUnknownModeScope {
    @TaskLocal
    @usableFromInline
    static var mode: ATProtocolUnknownDecodingMode = .eager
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
public struct ATProtocolUnknown: ATProtocolCodable, ATProtocolValue, Sendable, Hashable {
    @usableFromInline
    internal enum _Storage: Sendable {
        case typed(_ATProtocolUnknownBox)
        case data(ATProtoData)
    }

    @usableFromInline
    internal let _storage: _Storage

    public static let typeIdentifier = ""

    @usableFromInline
    internal init(_storage: _Storage) {
        self._storage = _storage
    }

    // MARK: - Construction

    /// Wraps a concrete `ATProtocolValue` record in a single-allocation typed box.
    @inlinable
    public init<T: ATProtocolValue>(_ value: T) {
        if let already = value as? ATProtocolUnknown {
            self = already
        } else if let raw = value as? ATProtoData {
            self._storage = .data(raw)
        } else {
            self._storage = .typed(_TypedRecordBox(value))
        }
    }

    /// Wraps an erased `any ATProtocolValue` by opening its concrete type into a
    /// single-allocation typed box.
    public init(erasing value: any ATProtocolValue) {
        if let already = value as? ATProtocolUnknown {
            self = already
        } else if let raw = value as? ATProtoData {
            self._storage = .data(raw)
        } else {
            self._storage = .typed(_makeUnknownBox(value))
        }
    }

    /// Wraps raw untyped ``ATProtoData`` directly without eager typed hydration.
    @inlinable
    public init(data: ATProtoData) {
        self._storage = .data(data)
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
        }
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
        }
    }

    /// The underlying raw ``ATProtoData`` if this slot was not hydrated into a typed record;
    /// `nil` when ``isTyped`` is `true`. Use ``toData()`` to project any slot to `ATProtoData`.
    @inlinable
    public var rawData: ATProtoData? {
        if case let .data(raw) = _storage { return raw }
        return nil
    }

    /// The erased `ATProtocolValue` if eagerly decoded as a typed record; `nil` otherwise.
    public var erasedValue: (any ATProtocolValue)? {
        if case let .typed(box) = _storage {
            return box.erasedValue
        }
        return nil
    }

    /// Projects this slot to pure ``ATProtoData`` (O(1) when already `.data`; converts via
    /// `toCBORValue()` when `.typed`).
    public func toData() throws -> ATProtoData {
        switch _storage {
        case let .data(raw):
            return raw
        case let .typed(box):
            return ATProtoData.fromCBORValue(try box.toCBORValue())
        }
    }

    // MARK: - Equatable, Hashable, ATProtocolValue

    public static func == (lhs: ATProtocolUnknown, rhs: ATProtocolUnknown) -> Bool {
        switch (lhs._storage, rhs._storage) {
        case let (.typed(a), .typed(b)):
            return a.isEqual(to: b)
        case let (.data(a), .data(b)):
            return a == b
        default:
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
        }
    }

    public func isEqual(to other: any ATProtocolValue) -> Bool {
        guard let other = other as? ATProtocolUnknown else { return false }
        return self == other
    }

    // MARK: - Registry API

    public typealias DecoderFunction = @Sendable (Decoder) throws -> ATProtocolUnknown
    internal typealias BoxDecoderFunction = @Sendable (Decoder) throws -> _ATProtocolUnknownBox

    /// Lock-free static dispatch table for core Lexicon types, plus a `Mutex`-guarded
    /// override map for overlay namespaces (`PetrelOzone`, `PetrelCatbird`, custom apps).
    final class Registry: Sendable {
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

        struct CoreMetadata: Sendable {
            let typeIdentifierVerified: Bool
            let isPureEligibleCoreType: Bool
        }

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

        init() {}

        @inline(__always)
        static func isGeneratedObject<T>(_ type: T.Type) -> Bool {
            type is any _LexiconObjectCodable.Type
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
                return _TypedRecordBox(try T(from: decoder))
            } catch {
                LogManager.logDebug("Error decoding \(label): \(error)")
                return nil
            }
        }

        @available(macOS 26, iOS 26, tvOS 26, watchOS 26, visionOS 26, *)
        @inline(__always)
        static func decodeCoreNC<T: ATProtocolValue & PetrelJSONDecodable, D: JSONDecoderProtocol & ~Escapable>(
            _: T.Type,
            from decoder: inout D
        ) throws(CodingError.Decoding) -> _ATProtocolUnknownBox? {
            _TypedRecordBox(try T.decode(from: &decoder))
        }

        @available(macOS 26, iOS 26, tvOS 26, watchOS 26, visionOS 26, *)
        @inline(__always)
        static func decodeCoreNC<T: ATProtocolValue & Decodable, D: JSONDecoderProtocol & ~Escapable>(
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
                    return _TypedRecordBox(try T(from: decoder))
                } catch {
                    LogManager.logDebug("Error decoding \(label): \(error)")
                    throw error
                }
            }
            let newCodableBox: (any Sendable)?
            if #available(macOS 26, iOS 26, tvOS 26, watchOS 26, visionOS 26, *),
               let ncType = T.self as? any (ATProtocolValue & PetrelJSONDecodable).Type
            {
                newCodableBox = ATProtocolUnknown._makeNewCodableEntryBox(ncType)
            } else {
                newCodableBox = nil
            }
            return (decode, decodeBox, newCodableBox)
        }

        /// Resolves a `$type` identifier without acquiring any lock on the common core path.
        /// Even after overlay packages register custom namespaces (e.g. `blue.catbird.*`),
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
        if _PetrelUnknownModeScope.mode == .lazy {
            self._storage = .data(try ATProtoData(from: decoder))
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
                let pureBox = _PetrelPureDecodeScope.Box()
                let decodedBox: _ATProtocolUnknownBox? = _PetrelPureDecodeScope.$current.withValue(pureBox) {
                    resolved.typedBox(from: decoder)
                }
                if let decodedBox, pureBox.isPure {
                    self._storage = .typed(decodedBox)
                    return
                }
                // Impure core record (extraFields, degraded optional, nested unknown):
                // decode raw ATProtoData and verify lossless fidelity.
                let rawData = try ATProtoData(from: decoder)
                if let decodedBox,
                   let cborVal = try? decodedBox.toCBORValue(),
                   ATProtoData.isSpecTolerantMatch(typed: ATProtoData.fromCBORValue(cborVal), raw: rawData)
                {
                    self._storage = .typed(decodedBox)
                } else {
                    self._storage = .data(rawData)
                }
                return
            }
        }

        // Standard path: decode pure ATProtoData once, then hydrate registered $type if present.
        let rawData = try ATProtoData(from: decoder)
        self = Self._hydrateFromData(rawData, userInfo: decoder.userInfo)
    }

    internal static func _hydrateFromData(
        _ rawData: ATProtoData,
        userInfo: [CodingUserInfoKey: Any] = [:]
    ) -> ATProtocolUnknown {
        guard _PetrelUnknownModeScope.mode == .eager,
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
        }
    }

    // MARK: - DAG-CBOR

    public func toCBORValue() throws -> Any {
        switch _storage {
        case let .typed(box):
            return try box.toCBORValue()
        case let .data(raw):
            return try raw.toCBORValue()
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
        let rawData = try ATProtoData.decodedFromDAGCBOR(data)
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

    /// Decodes `type` in strict Lexicon mode using `swift-serialization` on OS 26+
    /// (falling back to ``strictJSONDecoder()`` on earlier OS versions).
    public static func decodeStrict<T: Decodable>(_ type: T.Type, from data: Data) throws -> T {
        try PetrelJSON.decodeStrict(type, from: data)
    }

    /// Executes `body` with ``ATProtocolUnknown`` configured to `.eager` (default) or `.lazy`
    /// decoding mode across both `swift-serialization` and Foundation decoders.
    public static func withUnknownDecodingMode<R>(
        _ mode: ATProtocolUnknownDecodingMode,
        _ body: () throws -> R
    ) rethrows -> R {
        try _PetrelUnknownModeScope.$mode.withValue(mode, operation: body)
    }

    /// Async overload of ``withUnknownDecodingMode(_:_:)``.
    public static func withUnknownDecodingMode<R: Sendable>(
        _ mode: ATProtocolUnknownDecodingMode,
        _ body: @Sendable () async throws -> R
    ) async rethrows -> R {
        try await _PetrelUnknownModeScope.$mode.withValue(mode) {
            try await body()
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

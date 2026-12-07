import Foundation
import Petrel
import PetrelCore

/// The AT data-model subset accepted by public repository records.
///
/// The explicit enum makes floats, non-string map keys, and generated
/// transport-only/error cases unrepresentable at the repository boundary.
public indirect enum PublicRecordValue: Sendable, Equatable {
    case null
    case bool(Bool)
    case integer(Int)
    case string(String)
    case bytes(Data)
    case link(CID)
    case array([PublicRecordValue])
    case object([String: PublicRecordValue])
}

public struct PublicRecord: Sendable, Equatable, ExpressibleByDictionaryLiteral {
    public let fields: [String: PublicRecordValue]

    public init(_ fields: [String: PublicRecordValue]) {
        self.fields = fields
    }

    public init(dictionaryLiteral elements: (String, PublicRecordValue)...) {
        var fields: [String: PublicRecordValue] = [:]
        for (key, value) in elements {
            fields[key] = value
        }
        self.fields = fields
    }
}

public struct PreparedPublicRecord: Sendable, Equatable {
    public let bytes: Data
    public let cid: CID
}

public struct PublicTypedBlobReference: Sendable, Equatable, Hashable {
    public let cid: CID
    public let mimeType: String
    public let size: Int

    public init(cid: CID, mimeType: String, size: Int) {
        self.cid = cid
        self.mimeType = mimeType
        self.size = size
    }
}

public enum PublicRepositoryRecordCodec {
    /// The largest integer every JSON implementation represents exactly.
    ///
    /// The data model's integer is a signed 64-bit value; staying within 53
    /// bits is a best practice the specification recommends to *writers*.
    /// This codec's writer follows it. Readers accept the full 64-bit range
    /// unless ``RepositoryReadPolicy/requiresSafeIntegers`` is set.
    public static let maximumSafeInteger = 9_007_199_254_740_991
    public static let minimumSafeInteger = -9_007_199_254_740_991

    /// Converts Petrel's transport container without passing through JSON.
    /// This is deliberately kept at the repository boundary so public writes
    /// and permissioned writes cannot accidentally share a permissive JSON
    /// bridge. Typed blob references are accepted only in the modern,
    /// content-addressed form used by the public blob endpoint; unregistered
    /// typed objects are accepted as AT data-model objects when their fields
    /// validate and any top-level `$type` matches `collection`.
    ///
    /// Depth accounting mirrors `prepare`'s encoder exactly: `depth` names
    /// the level a *container* occupies, the record object is level 1, and
    /// both objects and arrays advance it. Conversion used to advance only
    /// through arrays, which let this package-public API accept documents its
    /// own encoder would refuse. Nothing already durable can be refused by the
    /// stricter accounting: every stored record was either encoded through
    /// `prepare` or decoded through `RepositoryRecordBlockValidator`, and
    /// both cap object nesting at the same `maximumCBORNestingDepth`.
    public static func publicRecord(
        from value: ATProtocolUnknown,
        collection: String,
        limits: PublicRepositoryLimits = .standard
    ) throws -> PublicRecord {
        let converted: PublicRecordValue
        if value.isTyped {
            // Depth 0 is the level *containing* the record object, so the
            // record object itself lands on level 1 like every other entry
            // point here.
            converted = try convertCBOR(value.toCBORValue(), depth: 0, limits: limits)
        } else if let raw = value.rawData {
            return try publicRecord(from: raw, collection: collection, limits: limits)
        } else {
            throw PublicRepositoryDomainError.invalidRecordType
        }
        guard case var .object(fields) = converted else {
            throw PublicRepositoryDomainError.invalidRecordType
        }
        if let existing = fields["$type"] {
            guard case let .string(type) = existing, type == collection else {
                throw PublicRepositoryDomainError.invalidRecordType
            }
        } else {
            fields["$type"] = .string(collection)
        }
        return PublicRecord(fields)
    }

    public static func publicRecord(
        from data: ATProtoData,
        collection: String,
        limits: PublicRepositoryLimits = .standard
    ) throws -> PublicRecord {
        guard case let .object(rawFields) = data else {
            throw PublicRepositoryDomainError.invalidRecordType
        }
        guard case var .object(fields) = try convertObject(rawFields, depth: 1, limits: limits) else {
            throw PublicRepositoryDomainError.invalidRecordType
        }
        if let existing = fields["$type"] {
            guard case let .string(type) = existing, type == collection else {
                throw PublicRepositoryDomainError.invalidRecordType
            }
        } else {
            fields["$type"] = .string(collection)
        }
        return PublicRecord(fields)
    }

    private static func convertObject(
        _ fields: [String: ATProtoData],
        depth: Int,
        limits: PublicRepositoryLimits
    ) throws -> PublicRecordValue {
        guard depth <= limits.maximumCBORNestingDepth else {
            throw PublicRepositoryDomainError.recordNestingTooDeep
        }
        var output: [String: PublicRecordValue] = [:]
        for (key, value) in fields {
            output[key] = try convert(value, depth: depth, limits: limits)
        }
        if let existingType = output["$type"] {
            guard case let .string(type) = existingType, !type.isEmpty else {
                throw PublicRepositoryDomainError.invalidRecordType
            }
            if type == "blob" {
                try validateTypedBlob(output)
            }
        }
        return .object(output)
    }

    private static func convert(
        _ value: ATProtoData,
        depth: Int,
        limits: PublicRepositoryLimits
    ) throws -> PublicRecordValue {
        switch value {
        case let .string(value): return .string(value)
        case let .integer(value):
            guard (minimumSafeInteger...maximumSafeInteger).contains(value) else {
                throw PublicRepositoryDomainError.invalidRecordInteger
            }
            return .integer(value)
        // The data model has no floats; a record that holds one has no DAG-CBOR form.
        case .float: throw PublicRepositoryDomainError.invalidRecordInteger
        case let .object(fields):
            return try convertObject(fields, depth: depth + 1, limits: limits)
        case let .array(values):
            guard depth < limits.maximumCBORNestingDepth else {
                throw PublicRepositoryDomainError.recordNestingTooDeep
            }
            return .array(try values.map { try convert($0, depth: depth + 1, limits: limits) })
        case let .bool(value): return .bool(value)
        case .null: return .null
        case let .link(link): return .link(try validatedLink(link.cid))
        case let .bytes(bytes): return .bytes(bytes.data)
        }
    }

    private static func convertCBOR(
        _ value: Any,
        depth: Int,
        limits: PublicRepositoryLimits
    ) throws -> PublicRecordValue {
        // `depth` is the level containing this value, so a map here occupies
        // `depth + 1` and its own members are converted at that level. Both
        // container branches therefore share one budget, exactly as `encode`
        // does.
        if let map = value as? OrderedCBORMap {
            guard depth < limits.maximumCBORNestingDepth else {
                throw PublicRepositoryDomainError.recordNestingTooDeep
            }
            var fields: [String: PublicRecordValue] = [:]
            for entry in map.entries {
                guard fields[entry.key] == nil else {
                    throw PublicRepositoryDomainError.invalidRecordType
                }
                fields[entry.key] = try convertCBOR(
                    entry.value, depth: depth + 1, limits: limits
                )
            }
            if let existingType = fields["$type"] {
                guard case let .string(type) = existingType, !type.isEmpty else {
                    throw PublicRepositoryDomainError.invalidRecordType
                }
                if type == "blob" {
                    try validateTypedBlob(fields)
                }
            }
            return .object(fields)
        }
        if let map = value as? [String: Any] {
            guard depth < limits.maximumCBORNestingDepth else {
                throw PublicRepositoryDomainError.recordNestingTooDeep
            }
            var fields: [String: PublicRecordValue] = [:]
            for (key, item) in map {
                fields[key] = try convertCBOR(item, depth: depth + 1, limits: limits)
            }
            if let existingType = fields["$type"] {
                guard case let .string(type) = existingType, !type.isEmpty else {
                    throw PublicRepositoryDomainError.invalidRecordType
                }
                if type == "blob" {
                    try validateTypedBlob(fields)
                }
            }
            return .object(fields)
        }
        if let link = value as? ATProtoLink { return .link(try validatedLink(link.cid)) }
        // What Petrel's `toCBORValue()` actually returns for a CID, and the
        // reason a record carrying a blob or a StrongRef used to be refused:
        // neither arrives as `ATProtoLink`. `ATProtoLink` yields `.link` (tag
        // 42, `$link` in JSON) and a bare `CID` field yields `.string`, so the
        // representation — not the Swift type — decides which one this is.
        if let link = value as? CIDAsLink {
            switch link.representation {
            case .link: return .link(try validatedLink(link.cid))
            case .string: return .string(link.cid.string)
            }
        }
        if let data = value as? Data { return .bytes(data) }
        if let string = value as? String { return .string(string) }
        if let bool = value as? Bool { return .bool(bool) }
        if value is NSNull { return .null }
        if let integer = value as? Int {
            guard (minimumSafeInteger...maximumSafeInteger).contains(integer) else {
                throw PublicRepositoryDomainError.invalidRecordInteger
            }
            return .integer(integer)
        }
        if let values = value as? [Any] {
            guard depth < limits.maximumCBORNestingDepth else {
                throw PublicRepositoryDomainError.recordNestingTooDeep
            }
            return .array(try values.map { try convertCBOR($0, depth: depth + 1, limits: limits) })
        }
        throw PublicRepositoryDomainError.invalidRecordType
    }

    /// Validates the modern AT Protocol blob object without resolving or
    /// opening the referenced payload. Reachability is checked by the HTTP
    /// mutation layer against the public blob namespace before the record is
    /// committed.
    private static func validateTypedBlob(
        _ fields: [String: PublicRecordValue]
    ) throws {
        let allowedKeys: Set<String> = ["$type", "ref", "mimeType", "size"]
        guard Set(fields.keys) == allowedKeys,
              fields["$type"] == .string("blob"),
              case let .link(cid)? = fields["ref"],
              cid.blessedKind == .raw,
              case let .string(mimeType)? = fields["mimeType"],
              validBlobMIMEType(mimeType),
              case let .integer(size)? = fields["size"],
              // The data model only requires a non-negative size. How large a
              // blob a service accepts is that service's policy, enforced
              // where blobs are uploaded, not where they are referenced.
              size >= 0
        else {
            throw PublicRepositoryDomainError.invalidRecordType
        }
    }

    private static func validBlobMIMEType(_ value: String) -> Bool {
        guard !value.isEmpty,
              value.utf8.count <= 255,
              value.filter({ $0 == "/" }).count == 1,
              !value.hasPrefix("/"),
              !value.hasSuffix("/") else {
            return false
        }
        return value.utf8.allSatisfy { byte in
            (byte >= UInt8(ascii: "A") && byte <= UInt8(ascii: "Z"))
                || (byte >= UInt8(ascii: "a") && byte <= UInt8(ascii: "z"))
                || (byte >= UInt8(ascii: "0") && byte <= UInt8(ascii: "9"))
                || "!#$&^_.+-/".utf8.contains(byte)
        }
    }

    private static func validatedLink(_ cid: CID) throws -> CID {
        guard cid.isBlessed else {
            throw PublicRepositoryDomainError.invalidRecordLink
        }
        return cid
    }

    /// Encodes any data-model value as canonical DAG-CBOR.
    ///
    /// The writer is strict, as the specification asks of writers: integers
    /// stay within ±(2^53 − 1) and every link is a blessed CID.
    static func encodeValue(_ value: PublicRecordValue, maximumDepth: Int) throws -> Data {
        var buffer: [UInt8] = []
        buffer.reserveCapacity(256)
        try appendValue(value, depth: 0, maximumDepth: maximumDepth, to: &buffer)
        return Data(buffer)
    }

    public static func prepare(
        _ record: PublicRecord,
        for path: PublicRepositoryPath,
        limits: PublicRepositoryLimits = .standard
    ) throws -> PreparedPublicRecord {
        guard case let .string(type)? = record.fields["$type"], type == path.collection else {
            throw PublicRepositoryDomainError.invalidRecordType
        }

        var buffer: [UInt8] = []
        buffer.reserveCapacity(256)
        try appendObject(
            record.fields,
            depth: 1,
            maximumDepth: limits.maximumCBORNestingDepth,
            to: &buffer
        )
        let bytes = Data(buffer)
        guard bytes.count <= limits.maximumRecordBlockBytes else {
            throw PublicRepositoryDomainError.recordTooLarge
        }
        return PreparedPublicRecord(bytes: bytes, cid: CID.fromDAGCBOR(bytes))
    }

    /// Returns the raw CIDs embedded in a public record. In AT repository
    /// values, raw CIDs are blob references while DAG-CBOR CIDs identify
    /// repository blocks and are not blob-namespace references. The result is
    /// deterministic and de-duplicated so callers can perform bounded,
    /// metadata-only reachability checks before committing a mutation.
    public static func publicBlobCIDs(in record: PublicRecord) -> [CID] {
        var byString: [String: CID] = [:]

        func visit(_ value: PublicRecordValue) {
            switch value {
            case let .link(cid) where cid.codec == .raw:
                byString[cid.string] = cid
            case let .array(values):
                for value in values { visit(value) }
            case let .object(fields):
                for value in fields.values { visit(value) }
            default:
                break
            }
        }

        visit(.object(record.fields))
        return byString.keys.sorted().compactMap { byString[$0] }
    }

    /// Returns typed blob references embedded in a record.  Unlike raw CID
    /// links, typed references carry claims about the stored blob and must be
    /// checked against the public blob namespace before the record commits.
    public static func publicTypedBlobReferences(
        in record: PublicRecord
    ) throws -> [PublicTypedBlobReference] {
        var references: [PublicTypedBlobReference] = []

        func visit(_ value: PublicRecordValue) throws {
            switch value {
            case let .array(values):
                for value in values { try visit(value) }
            case let .object(fields):
                if fields["$type"] == .string("blob") {
                    try validateTypedBlob(fields)
                    guard case let .link(cid)? = fields["ref"],
                          case let .string(mimeType)? = fields["mimeType"],
                          case let .integer(size)? = fields["size"] else {
                        throw PublicRepositoryDomainError.invalidRecordType
                    }
                    references.append(
                        PublicTypedBlobReference(cid: cid, mimeType: mimeType, size: size)
                    )
                    return
                }
                for value in fields.values { try visit(value) }
            default:
                break
            }
        }

        try visit(.object(record.fields))
        return references
    }

    private static func appendObject(
        _ object: [String: PublicRecordValue],
        depth: Int,
        maximumDepth: Int,
        to buffer: inout [UInt8]
    ) throws {
        guard depth <= maximumDepth else {
            throw PublicRepositoryDomainError.recordNestingTooDeep
        }
        let count = object.count
        if count == 0 {
            buffer.append(0xa0)
            return
        }
        if count == 1, let first = object.first {
            buffer.append(0xa1)
            DAGCBOR.appendUTF8Text(first.key, to: &buffer)
            try appendValue(first.value, depth: depth, maximumDepth: maximumDepth, to: &buffer)
            return
        }
        if count == 2 {
            var it = object.makeIterator()
            let a = it.next()!
            let b = it.next()!
            buffer.append(0xa2)
            if DAGCBOR.canonicalKeyPrecedes(a.key, b.key) {
                DAGCBOR.appendUTF8Text(a.key, to: &buffer)
                try appendValue(a.value, depth: depth, maximumDepth: maximumDepth, to: &buffer)
                DAGCBOR.appendUTF8Text(b.key, to: &buffer)
                try appendValue(b.value, depth: depth, maximumDepth: maximumDepth, to: &buffer)
            } else {
                DAGCBOR.appendUTF8Text(b.key, to: &buffer)
                try appendValue(b.value, depth: depth, maximumDepth: maximumDepth, to: &buffer)
                DAGCBOR.appendUTF8Text(a.key, to: &buffer)
                try appendValue(a.value, depth: depth, maximumDepth: maximumDepth, to: &buffer)
            }
            return
        }
        if count == 3 {
            var it = object.makeIterator()
            var a = it.next()!
            var b = it.next()!
            var c = it.next()!
            if !DAGCBOR.canonicalKeyPrecedes(a.key, b.key) { swap(&a, &b) }
            if !DAGCBOR.canonicalKeyPrecedes(b.key, c.key) {
                swap(&b, &c)
                if !DAGCBOR.canonicalKeyPrecedes(a.key, b.key) { swap(&a, &b) }
            }
            buffer.append(0xa3)
            DAGCBOR.appendUTF8Text(a.key, to: &buffer)
            try appendValue(a.value, depth: depth, maximumDepth: maximumDepth, to: &buffer)
            DAGCBOR.appendUTF8Text(b.key, to: &buffer)
            try appendValue(b.value, depth: depth, maximumDepth: maximumDepth, to: &buffer)
            DAGCBOR.appendUTF8Text(c.key, to: &buffer)
            try appendValue(c.value, depth: depth, maximumDepth: maximumDepth, to: &buffer)
            return
        }
        var pairs = Array(object)
        pairs.sort { DAGCBOR.canonicalKeyPrecedes($0.key, $1.key) }
        DAGCBOR.appendMajorHeader(major: 5, argument: UInt64(count), to: &buffer)
        for (key, val) in pairs {
            DAGCBOR.appendUTF8Text(key, to: &buffer)
            try appendValue(val, depth: depth, maximumDepth: maximumDepth, to: &buffer)
        }
    }

    private static func appendValue(
        _ value: PublicRecordValue,
        depth: Int,
        maximumDepth: Int,
        to buffer: inout [UInt8]
    ) throws {
        switch value {
        case .null:
            buffer.append(0xf6)
        case let .bool(flag):
            buffer.append(flag ? 0xf5 : 0xf4)
        case let .integer(number):
            guard (minimumSafeInteger...maximumSafeInteger).contains(number) else {
                throw PublicRepositoryDomainError.invalidRecordInteger
            }
            DAGCBOR.appendSignedInt64(Int64(number), to: &buffer)
        case let .string(text):
            DAGCBOR.appendUTF8Text(text, to: &buffer)
        case let .bytes(data):
            DAGCBOR.appendMajorHeader(major: 2, argument: UInt64(data.count), to: &buffer)
            buffer.append(contentsOf: data)
        case let .link(cid):
            guard cid.isBlessed else {
                throw PublicRepositoryDomainError.invalidRecordLink
            }
            DAGCBOR.appendCIDTag42(cid, to: &buffer)
        case let .array(values):
            guard depth < maximumDepth else {
                throw PublicRepositoryDomainError.recordNestingTooDeep
            }
            DAGCBOR.appendMajorHeader(major: 4, argument: UInt64(values.count), to: &buffer)
            for elem in values {
                try appendValue(elem, depth: depth + 1, maximumDepth: maximumDepth, to: &buffer)
            }
        case let .object(object):
            try appendObject(object, depth: depth + 1, maximumDepth: maximumDepth, to: &buffer)
        }
    }
}

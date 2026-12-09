import Foundation
import Petrel
import PetrelCore

// MARK: - DAG-CBOR

public extension LexValue {
    /// Encodes the value as canonical DAG-CBOR (DRISL): map keys sorted by
    /// length then bytes, shortest integer forms, links as tag 42.
    ///
    /// The bytes are produced by PetrelCore's `DAGCBOR` encoder, the same one
    /// the repository and firehose code uses, so a record hashed here gets the
    /// CID a PDS computes for it.
    ///
    /// - Throws: `DAGCBORError` if encoding fails.
    func dagCBOR() throws -> Data {
        try DAGCBOR.encodeValue(cborTree())
    }

    /// The CID (`dag-cbor`, SHA-256) of ``dagCBOR()``.
    func cid() throws -> CID {
        try CID.fromDAGCBOR(dagCBOR())
    }

    /// Decodes strict DAG-CBOR (DRISL).
    ///
    /// Rejected: indefinite lengths, non-minimal integer or length encodings,
    /// floats, `undefined` and other simple values, tags other than 42,
    /// non-string or unsorted or repeated map keys, invalid UTF-8, integers
    /// outside 64 signed bits, trailing bytes, and (as in JSON) a malformed
    /// `$type`, a malformed blob, or an unblessed CID.
    ///
    /// - Throws: ``LexValueError``.
    init(dagCBOR data: Data, options: ParseOptions = .standard) throws {
        self = try data.withUnsafeBytes { raw in
            try LexValue(dagCBOR: RawSpan(_unsafeBytes: raw), options: options)
        }
    }

    /// Zero-copy `RawSpan` overload of ``init(dagCBOR:options:)``.
    init(dagCBOR bytes: RawSpan, options: ParseOptions = .standard) throws {
        self = try bytes.withUnsafeBytes { raw in
            let span = Span<UInt8>(_unsafeElements: raw.bindMemory(to: UInt8.self))
            var decoder = LexCBORDecoder(options: options)
            return try decoder.decodeDocument(in: span)
        }
    }

    /// The untyped tree `DAGCBOR.encodeValue` consumes.
    private func cborTree() -> Any {
        switch self {
        case .null:
            return NSNull()
        case let .boolean(flag):
            return flag
        case let .integer(number):
            return number
        case let .string(string):
            return string
        case let .bytes(data):
            return data
        case let .cidLink(cid):
            return CIDAsLink(cid: cid, representation: .link)
        case let .array(items):
            return items.map { $0.cborTree() }
        case let .object(fields):
            return fields.mapValues { $0.cborTree() }
        }
    }
}

/// A strict DAG-CBOR reader that builds ``LexValue`` directly.
///
/// PetrelCore's public decoding surface works on SwiftCBOR's `CBOR` enum;
/// reading the bytes here keeps `PetrelLexicon` free of that dependency and
/// lets every rejection carry a JSON-pointer path.
struct LexCBORDecoder: ~Copyable, ~Sendable {
    let options: LexValue.ParseOptions
    var offset = 0

    mutating func decodeDocument(in bytes: Span<UInt8>) throws -> LexValue {
        guard !bytes.isEmpty else {
            throw malformed("empty input", path: "")
        }
        let value = try decodeItem(in: bytes, path: "", depth: 0)
        guard offset == bytes.count else {
            throw malformed("\(bytes.count - offset) trailing byte(s) after the value", path: "")
        }
        return value
    }

    private func malformed(_ message: String, path: String) -> LexValueError {
        LexValueError(.malformedCBOR, path: path, message)
    }

    private mutating func readHead(in bytes: Span<UInt8>, path: String) throws -> (major: UInt8, argument: UInt64) {
        guard offset < bytes.count else {
            throw malformed("unexpected end of input", path: path)
        }
        let initial = bytes[offset]
        let major = initial >> 5
        let info = initial & 0x1F
        offset += 1
        switch info {
        case 0 ..< 24:
            return (major, UInt64(info))
        case 24, 25, 26, 27:
            let width = 1 << Int(info - 24)
            guard bytes.count - offset >= width else {
                throw malformed("unexpected end of input", path: path)
            }
            var argument: UInt64 = 0
            for index in 0 ..< width {
                argument = argument << 8 | UInt64(bytes[offset + index])
            }
            offset += width
            let minimum: UInt64 = info == 24 ? 24 : (info == 25 ? 0x100 : (info == 26 ? 0x10000 : 0x1_0000_0000))
            // Major type 7 uses the additional bytes for floats and simple
            // values, none of which are allowed; reject those before the
            // canonical-length check so the message is the useful one.
            if major != 7, argument < minimum {
                throw malformed("non-canonical (over-long) integer or length encoding", path: path)
            }
            return (major, argument)
        default:
            throw malformed(info == 31 ? "indefinite-length items are not allowed" : "reserved additional information \(info)", path: path)
        }
    }

    private mutating func readLength(_ argument: UInt64, in bytes: Span<UInt8>, path: String) throws -> Int {
        guard argument <= UInt64(bytes.count - offset) else {
            throw malformed("declared length \(argument) exceeds the remaining input", path: path)
        }
        return Int(argument)
    }

    private mutating func readText(length argument: UInt64, in bytes: Span<UInt8>, path: String) throws -> String {
        let length = try readLength(argument, in: bytes, path: path)
        let range = offset ..< (offset + length)
        offset += length
        guard let text = String(validatingUTF8Span: bytes.extracting(range)) else {
            throw malformed("text string is not valid UTF-8", path: path)
        }
        return text
    }

    /// Decodes one item. Containers and links are handled by their own
    /// functions so the recursive path keeps a small stack frame per level.
    private mutating func decodeItem(in bytes: Span<UInt8>, path: String, depth: Int) throws -> LexValue {
        let start = offset
        let (major, argument) = try readHead(in: bytes, path: path)
        switch major {
        case 0:
            guard argument <= UInt64(Int64.max) else {
                throw LexValueError(.integerOutOfRange, path: path, "\(argument) does not fit in a signed 64-bit integer")
            }
            return .integer(Int64(argument))
        case 1:
            guard argument <= UInt64(Int64.max) else {
                throw LexValueError(.integerOutOfRange, path: path, "-1 - \(argument) does not fit in a signed 64-bit integer")
            }
            return .integer(-1 - Int64(argument))
        case 2:
            return try .bytes(readBytes(length: argument, in: bytes, path: path))
        case 3:
            return try .string(readText(length: argument, in: bytes, path: path))
        case 4:
            return try decodeArray(count: argument, in: bytes, path: path, depth: depth)
        case 5:
            return try decodeMap(count: argument, in: bytes, path: path, depth: depth)
        case 6:
            return try decodeLink(tag: argument, in: bytes, path: path)
        default:
            return try decodeSimple(bytes[start], path: path)
        }
    }

    private mutating func readBytes(length argument: UInt64, in bytes: Span<UInt8>, path: String) throws -> Data {
        let length = try readLength(argument, in: bytes, path: path)
        let range = offset ..< (offset + length)
        offset += length
        return bytes.extracting(range).withUnsafeBufferPointer { Data($0) }
    }

    private func decodeSimple(_ initial: UInt8, path: String) throws -> LexValue {
        switch initial {
        case 0xF4: return .boolean(false)
        case 0xF5: return .boolean(true)
        case 0xF6: return .null
        case 0xF9, 0xFA, 0xFB:
            throw LexValueError(.floatNotAllowed, path: path, "floats are not part of the data model")
        default:
            throw malformed("unsupported simple value 0x\(String(initial, radix: 16))", path: path)
        }
    }

    private mutating func decodeArray(count argument: UInt64, in bytes: Span<UInt8>, path: String, depth: Int) throws -> LexValue {
        guard depth < options.maximumDepth else {
            throw LexValueError(.depthLimitExceeded, path: path, "value nests deeper than \(options.maximumDepth)")
        }
        // Every element takes at least one byte.
        let count = try readLength(argument, in: bytes, path: path)
        var items: [LexValue] = []
        items.reserveCapacity(count)
        for index in 0 ..< count {
            try items.append(decodeItem(in: bytes, path: LexPath.appending(path, index), depth: depth + 1))
        }
        return .array(items)
    }

    private mutating func decodeMap(count argument: UInt64, in bytes: Span<UInt8>, path: String, depth: Int) throws -> LexValue {
        guard depth < options.maximumDepth else {
            throw LexValueError(.depthLimitExceeded, path: path, "value nests deeper than \(options.maximumDepth)")
        }
        guard argument <= UInt64((bytes.count - offset) / 2) else {
            throw malformed("declared map size \(argument) exceeds the remaining input", path: path)
        }
        let count = Int(argument)
        var fields: [String: LexValue] = [:]
        fields.reserveCapacity(count)
        var previousKeyRange: Range<Int>?
        for _ in 0 ..< count {
            let keyStart = offset
            let (keyMajor, keyArgument) = try readHead(in: bytes, path: path)
            guard keyMajor == 3 else {
                throw malformed("map keys must be text strings", path: path)
            }
            let key = try readText(length: keyArgument, in: bytes, path: path)
            // The encoded key (head + bytes) sorts length-first, so
            // comparing the encoded forms is the DAG-CBOR order.
            let encodedKeyRange = keyStart ..< offset
            if let prev = previousKeyRange {
                let ordered: Bool
                if prev.count != encodedKeyRange.count {
                    ordered = prev.count < encodedKeyRange.count
                } else {
                    var cmp = false
                    for i in 0 ..< prev.count {
                        let a = bytes[prev.lowerBound + i]
                        let b = bytes[encodedKeyRange.lowerBound + i]
                        if a != b {
                            cmp = a < b
                            break
                        }
                    }
                    ordered = cmp
                }
                guard ordered else {
                    throw malformed("map keys are repeated or not in canonical order", path: path)
                }
            }
            previousKeyRange = encodedKeyRange
            let childPath = LexPath.appending(path, key)
            // Byte-distinct keys can still be equal Swift strings (NFC and NFD spellings
            // compare by canonical equivalence); one dictionary entry cannot hold both.
            guard try fields.updateValue(decodeItem(in: bytes, path: childPath, depth: depth + 1), forKey: key) == nil else {
                throw LexValueError(
                    .duplicateKey,
                    path: childPath,
                    "map key \"\(key)\" is canonically equivalent to an earlier key"
                )
            }
        }
        return try LexValue.normalizedObject(fields, path: path, options: options, fromJSON: false)
    }

    private mutating func decodeLink(tag argument: UInt64, in bytes: Span<UInt8>, path: String) throws -> LexValue {
        guard argument == 42 else {
            throw malformed("unsupported tag \(argument); only tag 42 (CID link) is allowed", path: path)
        }
        let (innerMajor, innerArgument) = try readHead(in: bytes, path: path)
        guard innerMajor == 2 else {
            throw LexValueError(.malformedLink, path: path, "tag 42 must wrap a byte string")
        }
        let length = try readLength(innerArgument, in: bytes, path: path)
        guard length > 1, bytes[offset] == 0x00 else {
            throw LexValueError(.malformedLink, path: path, "tag 42 payload must start with the 0x00 multibase prefix")
        }
        let cidRange = (offset + 1) ..< (offset + length)
        offset += length
        guard let cid = bytes.extracting(cidRange).withUnsafeBytes({ raw in
            try? CID(bytes: RawSpan(_unsafeBytes: raw))
        }) else {
            throw LexValueError(.invalidCID, path: path, "tag 42 payload is not a CIDv1")
        }
        if options.requireBlessedCIDs, !LexCID.isBlessed(cid) {
            throw LexValueError(.invalidCID, path: path, "link is not a blessed CID (v1, dag-cbor or raw, sha-256)")
        }
        return .cidLink(cid)
    }
}

extension String {
    /// Strict UTF-8 decoding directly over a borrowed `Span<UInt8>`: `nil` instead of U+FFFD repair.
    init?(validatingUTF8Span bytes: Span<UInt8>) {
        var i = 0
        let count = bytes.count
        while i < count {
            let b0 = bytes[i]
            if b0 < 0x80 {
                i += 1
                continue
            }
            if b0 >= 0xC2 && b0 <= 0xDF {
                guard i + 1 < count, (bytes[i + 1] & 0xC0) == 0x80 else { return nil }
                i += 2
            } else if b0 >= 0xE0 && b0 <= 0xEF {
                guard i + 2 < count else { return nil }
                let b1 = bytes[i + 1]
                let b2 = bytes[i + 2]
                guard (b1 & 0xC0) == 0x80, (b2 & 0xC0) == 0x80 else { return nil }
                if b0 == 0xE0 && b1 < 0xA0 { return nil }
                if b0 == 0xED && b1 >= 0xA0 { return nil }
                i += 3
            } else if b0 >= 0xF0 && b0 <= 0xF4 {
                guard i + 3 < count else { return nil }
                let b1 = bytes[i + 1]
                let b2 = bytes[i + 2]
                let b3 = bytes[i + 3]
                guard (b1 & 0xC0) == 0x80, (b2 & 0xC0) == 0x80, (b3 & 0xC0) == 0x80 else { return nil }
                if b0 == 0xF0 && b1 < 0x90 { return nil }
                if b0 == 0xF4 && b1 >= 0x90 { return nil }
                i += 4
            } else {
                return nil
            }
        }
        self = bytes.withUnsafeBufferPointer { String(decoding: $0, as: UTF8.self) }
    }

    /// Strict UTF-8 decoding: `nil` instead of U+FFFD repair.
    init?(validatingUTF8Bytes bytes: [UInt8]) {
        guard let decoded = bytes.withUnsafeBufferPointer({ String(validatingUTF8Span: Span(_unsafeElements: $0)) }) else {
            return nil
        }
        self = decoded
    }
}

// MARK: - Bridges from Petrel's typed values

public extension LexValue {
    /// Converts any `Encodable` value (a generated record struct, an XRPC
    /// input, a dictionary…) by encoding it to JSON and running the strict
    /// parser over the result, so a typed value is held to the same rules as
    /// wire data.
    ///
    /// - Throws: ``LexValueError`` with code
    ///   ``LexValueError/Code/encodingFailed`` if the value cannot be encoded,
    ///   or any error of ``init(json:options:)-(Data,_)``.
    init(encoding value: some Encodable, options: ParseOptions = .standard) throws {
        let json: Data
        do {
            json = try JSONCoders.encode(value)
        } catch {
            throw LexValueError(.encodingFailed, path: "", "value could not be encoded to JSON: \(error)")
        }
        try self.init(json: json, options: options)
    }

    /// Converts Petrel's `ATProtocolUnknown` record slot.
    ///
    /// - Throws: ``LexValueError``.
    init(_ unknown: ATProtocolUnknown, options: ParseOptions = .standard) throws {
        try self.init(encoding: unknown, options: options)
    }

    /// Converts Petrel's `ATProtoData` data-model value.
    ///
    /// - Throws: ``LexValueError``.
    init(_ data: ATProtoData, options: ParseOptions = .standard) throws {
        try self.init(encoding: data, options: options)
    }
}

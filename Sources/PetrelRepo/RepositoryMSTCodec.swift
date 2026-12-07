// This file adapts the MST node serialization and key-layer rules from
// bluesky-social/atproto@3f6c96d5d2d25438bd40fa89d6ecc37865f8e354
// packages/repo/src/mst/{mst,util}.ts, used under the repository's
// MIT OR Apache-2.0 notice policy recorded in THIRD_PARTY_NOTICES.md.

import Crypto
import Foundation
import Petrel

/// Which strings an MST accepts as keys.
public enum RepositoryMSTKeySyntax: Sendable, Equatable {
    /// A repository path: a valid NSID, `/`, a valid record key. This is what
    /// the repository specification requires of a repository's tree.
    case repositoryPath
    /// The reference implementation's tree-level rule: exactly two non-empty
    /// segments of `A-Z a-z 0-9 _ ~ - : .` separated by `/`, at most 1,024
    /// bytes. The official MST and commit-proof test vectors use keys such as
    /// `A0/374913` that satisfy this rule but are not repository paths.
    case mstKey
}

/// How a ``RepositoryMST`` and ``RepositoryMSTCodec`` treat the two things
/// the specification lets vary below the repository level.
public struct RepositoryMSTOptions: Sendable, Equatable {
    /// The key rule applied to every key read from or written to a node.
    public var keySyntax: RepositoryMSTKeySyntax
    /// Whether a leaf may link a record through a CID that is not a blessed
    /// DAG-CBOR CID.
    ///
    /// The specification allows "more flexibility" for leaf links and asks
    /// implementations to "retain the exact CID links". With this set, such a
    /// link is read and written back unchanged; links between MST nodes are
    /// always required to be blessed.
    public var allowsNonBlessedLeafLinks: Bool

    /// Creates options.
    public init(
        keySyntax: RepositoryMSTKeySyntax = .repositoryPath,
        allowsNonBlessedLeafLinks: Bool = false
    ) {
        self.keySyntax = keySyntax
        self.allowsNonBlessedLeafLinks = allowsNonBlessedLeafLinks
    }

    /// Repository paths only, blessed leaf links only. What a writer and a
    /// hosting service want.
    public static let strict = RepositoryMSTOptions()

    /// Repository paths, any well-formed leaf link. What a reader of other
    /// people's repositories wants.
    public static let dataModel = RepositoryMSTOptions(allowsNonBlessedLeafLinks: true)
}

/// One entry of an MST node as it appears on the wire.
public struct RepositoryMSTEntry: Sendable, Equatable {
    public let prefixLength: Int
    public let keySuffix: Data
    public let valueCID: CID
    public let rightTreeCID: CID?

    public init(prefixLength: Int, keySuffix: Data, valueCID: CID, rightTreeCID: CID?) {
        self.prefixLength = prefixLength
        self.keySuffix = keySuffix
        self.valueCID = valueCID
        self.rightTreeCID = rightTreeCID
    }
}

/// One MST node as it appears on the wire.
public struct RepositoryMSTNode: Sendable, Equatable {
    public let leftTreeCID: CID?
    public let entries: [RepositoryMSTEntry]

    public init(leftTreeCID: CID?, entries: [RepositoryMSTEntry]) {
        self.leftTreeCID = leftTreeCID
        self.entries = entries
    }
}

/// A key and the record CID it maps to, with the subtree that follows it.
public struct RepositoryMSTLeaf: Sendable, Equatable {
    public let path: PublicRepositoryPath
    public let recordCID: CID
    public let rightTreeCID: CID?

    public init(path: PublicRepositoryPath, recordCID: CID, rightTreeCID: CID? = nil) {
        self.path = path
        self.recordCID = recordCID
        self.rightTreeCID = rightTreeCID
    }
}

/// Encoding, decoding and key arithmetic for MST nodes.
public enum RepositoryMSTCodec {
    public static func keyDepth(for path: PublicRepositoryPath) -> Int {
        path.keyDepth
    }

    public static func keyDepth(forASCIIKey key: String) -> Int {
        var mutable = key
        return mutable.withUTF8 { buf in
            keyDepth(forASCIIBytes: RawSpan(_unsafeBytes: UnsafeRawBufferPointer(buf)))
        }
    }

    /// The repository MST is a fanout-4 search tree: each complete pair of
    /// leading zero digest bits contributes one layer.
    public static func keyDepth(forASCIIBytes bytes: Data) -> Int {
        keyDepth(forASCIIBytes: bytes.bytes)
    }

    /// Zero-copy `RawSpan` overload for computing MST key depth.
    public static func keyDepth(forASCIIBytes bytes: RawSpan) -> Int {
        let digest = bytes.withUnsafeBytes { SHA256.hash(data: $0) }
        var depth = 0
        for byte in digest {
            let zeros = byte.leadingZeroBitCount
            depth += zeros / 2
            if zeros < 8 { break }
        }
        return depth
    }

    public static func node(
        leaves: [RepositoryMSTLeaf],
        leftTreeCID: CID? = nil,
        options: RepositoryMSTOptions = .strict
    ) throws -> RepositoryMSTNode {
        var entries: [RepositoryMSTEntry] = []
        var previous = Data()
        for (index, leaf) in leaves.enumerated() {
            if !options.allowsNonBlessedLeafLinks {
                try PublicRepositoryCID.validate(leaf.recordCID)
            }
            if let right = leaf.rightTreeCID {
                try PublicRepositoryCID.validate(right)
            }
            let key = leaf.path.mstKeyBytes
            if index > 0, !lexicographicallyPrecedes(previous, key) {
                throw RepositoryMSTValidationError.keysNotStrictlyIncreasing
            }
            let prefix = index == 0 ? 0 : commonPrefixLength(previous, key)
            entries.append(.init(
                prefixLength: prefix,
                keySuffix: Data(key.dropFirst(prefix)),
                valueCID: leaf.recordCID,
                rightTreeCID: leaf.rightTreeCID
            ))
            previous = key
        }
        if let leftTreeCID {
            try PublicRepositoryCID.validate(leftTreeCID)
        }
        return RepositoryMSTNode(leftTreeCID: leftTreeCID, entries: entries)
    }

    public static func reconstructedLeaves(
        from node: RepositoryMSTNode,
        options: RepositoryMSTOptions = .strict
    ) throws -> [RepositoryMSTLeaf] {
        guard !node.entries.isEmpty else { return [] }
        var leaves: [RepositoryMSTLeaf] = []
        leaves.reserveCapacity(node.entries.count)
        try withUnsafeTemporaryAllocation(of: UInt8.self, capacity: PublicRepositoryPath.maximumMSTKeyBytes) { keyBuf in
            var prevLen = 0
            for (index, entry) in node.entries.enumerated() {
                let p = entry.prefixLength
                let suffixCount = entry.keySuffix.count
                guard p >= 0,
                      p <= prevLen,
                      suffixCount > 0,
                      index > 0 || p == 0 else {
                    throw RepositoryMSTValidationError.invalidPrefixCompression
                }
                if index > 0 && p < prevLen {
                    let prevByte = keyBuf[p]
                    let suffixFirst = entry.keySuffix[entry.keySuffix.startIndex]
                    if prevByte == suffixFirst {
                        throw RepositoryMSTValidationError.invalidPrefixCompression
                    }
                    if prevByte > suffixFirst {
                        throw RepositoryMSTValidationError.keysNotStrictlyIncreasing
                    }
                }
                let newLen = p + suffixCount
                guard newLen <= PublicRepositoryPath.maximumMSTKeyBytes else {
                    throw RepositoryMSTValidationError.invalidPath
                }
                entry.keySuffix.withUnsafeBytes { raw in
                    if let src = raw.baseAddress, let dst = keyBuf.baseAddress {
                        memcpy(dst.advanced(by: p), src, suffixCount)
                    }
                }
                prevLen = newLen
                let keySpan = Span<UInt8>(_unsafeElements: UnsafeBufferPointer(start: keyBuf.baseAddress, count: newLen))
                let path: PublicRepositoryPath
                do {
                    path = try PublicRepositoryPath(mstKeySpan: keySpan, syntax: options.keySyntax)
                } catch {
                    throw RepositoryMSTValidationError.invalidPath
                }
                if !options.allowsNonBlessedLeafLinks {
                    try PublicRepositoryCID.validate(entry.valueCID)
                }
                if let right = entry.rightTreeCID {
                    try PublicRepositoryCID.validate(right)
                }
                leaves.append(.init(path: path, recordCID: entry.valueCID, rightTreeCID: entry.rightTreeCID))
            }
        }
        return leaves
    }

    public static func encode(
        _ node: RepositoryMSTNode,
        options: RepositoryMSTOptions = .strict
    ) throws -> Data {
        if let left = node.leftTreeCID {
            try PublicRepositoryCID.validate(left)
        }
        _ = try reconstructedLeaves(from: node, options: options)
        return try encodeUnchecked(node)
    }

    static func encodeUnchecked(_ node: RepositoryMSTNode) throws -> Data {
        // Canonical DAG-CBOR layout:
        //   { "e": [ { "k": bstr, "p": uint, "t": link|null, "v": link }, ... ], "l": link|null }
        var estimatedBytes = 7 + (node.leftTreeCID == nil ? 0 : 41)
        for entry in node.entries {
            estimatedBytes += 58 + entry.keySuffix.count + (entry.rightTreeCID == nil ? 1 : 41)
        }
        var out: [UInt8] = []
        out.reserveCapacity(estimatedBytes)
        out.append(0xa2) // map(2)
        out.append(0x61); out.append(0x65) // "e"
        appendCBORHead(major: 4, value: UInt64(node.entries.count), to: &out)
        for entry in node.entries {
            out.append(0xa4) // map(4)
            out.append(0x61); out.append(0x6b) // "k"
            appendCBORHead(major: 2, value: UInt64(entry.keySuffix.count), to: &out)
            out.append(contentsOf: entry.keySuffix)
            out.append(0x61); out.append(0x70) // "p"
            appendCBORHead(major: 0, value: UInt64(entry.prefixLength), to: &out)
            out.append(0x61); out.append(0x74) // "t"
            if let right = entry.rightTreeCID {
                appendCIDLink(right, to: &out)
            } else {
                out.append(0xf6)
            }
            out.append(0x61); out.append(0x76) // "v"
            appendCIDLink(entry.valueCID, to: &out)
        }
        out.append(0x61); out.append(0x6c) // "l"
        if let left = node.leftTreeCID {
            appendCIDLink(left, to: &out)
        } else {
            out.append(0xf6)
        }
        return Data(out)
    }

    @inline(__always)
    private static func appendCBORHead(major: UInt8, value: UInt64, to out: inout [UInt8]) {
        let prefix = major << 5
        if value <= 23 {
            out.append(prefix | UInt8(value))
        } else if value <= UInt64(UInt8.max) {
            out.append(prefix | 24)
            out.append(UInt8(value))
        } else if value <= UInt64(UInt16.max) {
            out.append(prefix | 25)
            out.append(UInt8((value >> 8) & 0xff))
            out.append(UInt8(value & 0xff))
        } else if value <= UInt64(UInt32.max) {
            out.append(prefix | 26)
            out.append(UInt8((value >> 24) & 0xff))
            out.append(UInt8((value >> 16) & 0xff))
            out.append(UInt8((value >> 8) & 0xff))
            out.append(UInt8(value & 0xff))
        } else {
            out.append(prefix | 27)
            for shift in stride(from: 56, through: 0, by: -8) {
                out.append(UInt8((value >> shift) & 0xff))
            }
        }
    }

    @inline(__always)
    private static func appendCIDLink(_ cid: borrowing CID, to out: inout [UInt8]) {
        let cidBytes = cid.bytes
        out.append(0xd8); out.append(0x2a) // tag(42)
        appendCBORHead(major: 2, value: UInt64(cidBytes.count + 1), to: &out)
        out.append(0x00)
        out.append(contentsOf: cidBytes)
    }

    /// Decodes only the exact repository MST schema. The parser checks shortest
    /// CBOR forms and canonical map order while consuming.
    public static func decode(
        _ bytes: Data,
        options: RepositoryMSTOptions = .strict
    ) throws -> RepositoryMSTNode {
        try decodeWithLeaves(bytes.bytes, options: options).node
    }

    /// Decodes an MST node and returns its validated, reconstructed leaves in one pass,
    /// avoiding duplicate prefix reconstruction and SHA-256 `keyDepth` hashing.
    internal static func decodeWithLeaves(
        _ bytes: Data,
        options: RepositoryMSTOptions = .strict
    ) throws -> (node: RepositoryMSTNode, leaves: [RepositoryMSTLeaf]) {
        try decodeWithLeaves(bytes.bytes, options: options)
    }

    /// Zero-copy `RawSpan` single-pass MST node decode and leaf reconstruction.
    internal static func decodeWithLeaves(
        _ bytes: RawSpan,
        options: RepositoryMSTOptions = .strict
    ) throws -> (node: RepositoryMSTNode, leaves: [RepositoryMSTLeaf]) {
        let node = try bytes.withUnsafeBytes { raw in
            let span = Span<UInt8>(_unsafeElements: raw.bindMemory(to: UInt8.self))
            var parser = MSTCBORParser(allowsNonBlessedLeafLinks: options.allowsNonBlessedLeafLinks)
            let parsed = try parser.parseNode(from: span)
            guard parser.offset == span.count else {
                throw RepositoryMSTValidationError.invalidNodeSchema
            }
            return parsed
        }
        let leaves = try reconstructedLeaves(from: node, options: options)
        return (node, leaves)
    }

    public static func lexicographicallyPrecedes(_ lhs: Data, _ rhs: Data) -> Bool {
        lexicographicallyPrecedes(lhs.bytes, rhs.bytes)
    }

    /// Zero-copy `RawSpan` lexicographic byte comparison.
    public static func lexicographicallyPrecedes(_ lhs: RawSpan, _ rhs: RawSpan) -> Bool {
        let minCount = min(lhs.byteCount, rhs.byteCount)
        if minCount > 0 {
            let cmp: Int32 = lhs.withUnsafeBytes { lhsRaw in
                rhs.withUnsafeBytes { rhsRaw in
                    guard let lhsPtr = lhsRaw.baseAddress,
                          let rhsPtr = rhsRaw.baseAddress else {
                        return 0
                    }
                    return memcmp(lhsPtr, rhsPtr, minCount)
                }
            }
            if cmp != 0 {
                return cmp < 0
            }
        }
        return lhs.byteCount < rhs.byteCount
    }

    public static func commonPrefixLength(_ lhs: Data, _ rhs: Data) -> Int {
        commonPrefixLength(lhs.bytes, rhs.bytes)
    }

    /// Zero-copy `RawSpan` common prefix byte length.
    public static func commonPrefixLength(_ lhs: RawSpan, _ rhs: RawSpan) -> Int {
        let minCount = min(lhs.byteCount, rhs.byteCount)
        guard minCount > 0 else { return 0 }
        return lhs.withUnsafeBytes { lhsRaw in
            rhs.withUnsafeBytes { rhsRaw in
                guard let lhsPtr = lhsRaw.baseAddress?.assumingMemoryBound(to: UInt8.self),
                      let rhsPtr = rhsRaw.baseAddress?.assumingMemoryBound(to: UInt8.self) else {
                    return 0
                }
                if memcmp(lhsPtr, rhsPtr, minCount) == 0 {
                    return minCount
                }
                var count = 0
                while count < minCount && lhsPtr[count] == rhsPtr[count] {
                    count += 1
                }
                return count
            }
        }
    }
}

private struct MSTCBORParser: ~Copyable, ~Sendable {
    private let allowsNonBlessedLeafLinks: Bool
    private(set) var offset = 0

    init(allowsNonBlessedLeafLinks: Bool) {
        self.allowsNonBlessedLeafLinks = allowsNonBlessedLeafLinks
    }

    mutating func parseNode(from bytes: Span<UInt8>) throws -> RepositoryMSTNode {
        guard try readLength(major: 5, from: bytes) == 2 else {
            throw RepositoryMSTValidationError.invalidNodeSchema
        }
        guard let firstByte = try readSingleASCIIKey(from: bytes) else {
            throw RepositoryMSTValidationError.invalidNodeSchema
        }
        guard firstByte == 0x65 /* 'e' */ else {
            if firstByte == 0x6c /* 'l' */ { throw RepositoryMSTValidationError.nonCanonicalNode }
            throw RepositoryMSTValidationError.invalidNodeSchema
        }
        let count = try readLength(major: 4, from: bytes)
        guard count <= PublicRepositoryLimits.maximumPermittedMSTEntriesPerNode else {
            throw RepositoryMSTValidationError.entryLimitExceeded
        }
        var entries: [RepositoryMSTEntry] = []
        entries.reserveCapacity(count)
        for _ in 0 ..< count {
            entries.append(try parseEntry(from: bytes))
        }
        guard try readSingleASCIIKey(from: bytes) == 0x6c /* 'l' */ else {
            throw RepositoryMSTValidationError.invalidNodeSchema
        }
        return RepositoryMSTNode(leftTreeCID: try readOptionalLink(from: bytes), entries: entries)
    }

    private mutating func parseEntry(from bytes: Span<UInt8>) throws -> RepositoryMSTEntry {
        guard try readLength(major: 5, from: bytes) == 4 else {
            throw RepositoryMSTValidationError.invalidEntrySchema
        }
        guard try readSingleASCIIKey(from: bytes) == 0x6b /* 'k' */ else {
            throw RepositoryMSTValidationError.invalidEntrySchema
        }
        let suffix = try readBytes(from: bytes)
        guard try readSingleASCIIKey(from: bytes) == 0x70 /* 'p' */ else {
            throw RepositoryMSTValidationError.invalidEntrySchema
        }
        let prefix = try readUnsigned(from: bytes)
        guard prefix <= UInt64(PublicRepositoryPath.maximumMSTKeyBytes) else {
            throw RepositoryMSTValidationError.invalidPrefixCompression
        }
        guard try readSingleASCIIKey(from: bytes) == 0x74 /* 't' */ else {
            throw RepositoryMSTValidationError.invalidEntrySchema
        }
        let tree = try readOptionalLink(from: bytes)
        guard try readSingleASCIIKey(from: bytes) == 0x76 /* 'v' */ else {
            throw RepositoryMSTValidationError.invalidEntrySchema
        }
        let value = try readRequiredLink(blessedOnly: !allowsNonBlessedLeafLinks, from: bytes)
        return RepositoryMSTEntry(
            prefixLength: Int(prefix),
            keySuffix: suffix,
            valueCID: value,
            rightTreeCID: tree
        )
    }

    private mutating func readSingleASCIIKey(from bytes: Span<UInt8>) throws -> UInt8? {
        let length = try readLength(major: 3, from: bytes)
        guard length <= bytes.count - offset else {
            throw RepositoryMSTValidationError.invalidNodeSchema
        }
        let start = offset
        offset += length
        if length == 1 && bytes[start] < 0x80 {
            return bytes[start]
        }
        return nil
    }

    private mutating func readOptionalLink(from bytes: Span<UInt8>) throws -> CID? {
        if offset < bytes.count && bytes[offset] == 0xf6 {
            offset += 1
            return nil
        }
        return try readRequiredLink(blessedOnly: true, from: bytes)
    }

    private mutating func readRequiredLink(blessedOnly: Bool, from bytes: Span<UInt8>) throws -> CID {
        guard try readLength(major: 6, from: bytes) == 42 else {
            throw RepositoryMSTValidationError.invalidCIDLink
        }
        let length = try readLength(major: 2, from: bytes)
        guard length <= bytes.count - offset else {
            throw RepositoryMSTValidationError.invalidNodeSchema
        }
        let start = offset
        offset += length
        guard length > 1, bytes[start] == 0,
              !blessedOnly || length == 37 else {
            throw RepositoryMSTValidationError.invalidCIDLink
        }
        let cidSlice = bytes.extracting((start + 1) ..< (start + length))
        do {
            let cid = try cidSlice.withUnsafeBytes { raw in
                try CID(bytes: RawSpan(_unsafeBytes: raw))
            }
            if blessedOnly {
                try PublicRepositoryCID.validate(cid)
            }
            return cid
        } catch {
            throw RepositoryMSTValidationError.invalidCIDLink
        }
    }

    private mutating func readBytes(from bytes: Span<UInt8>) throws -> Data {
        let length = try readLength(major: 2, from: bytes)
        guard length <= bytes.count - offset else {
            throw RepositoryMSTValidationError.invalidNodeSchema
        }
        let slice = bytes.extracting(offset ..< (offset + length))
        offset += length
        return slice.withUnsafeBytes { Data($0) }
    }

    private mutating func readUnsigned(from bytes: Span<UInt8>) throws -> UInt64 {
        try readArgument(expectedMajor: 0, from: bytes)
    }

    private mutating func readLength(major: UInt8, from bytes: Span<UInt8>) throws -> Int {
        let argument = try readArgument(expectedMajor: major, from: bytes)
        guard argument <= UInt64(Int.max) else {
            throw RepositoryMSTValidationError.invalidNodeSchema
        }
        return Int(argument)
    }

    private mutating func readArgument(expectedMajor: UInt8, from bytes: Span<UInt8>) throws -> UInt64 {
        guard offset < bytes.count else {
            throw RepositoryMSTValidationError.invalidNodeSchema
        }
        let initial = bytes[offset]
        offset += 1
        guard initial >> 5 == expectedMajor else {
            throw RepositoryMSTValidationError.invalidNodeSchema
        }
        let additional = initial & 0x1f
        switch additional {
        case 0 ... 23:
            return UInt64(additional)
        case 24:
            let value = try readFixed(1, from: bytes)
            guard value >= 24 else { throw RepositoryMSTValidationError.nonCanonicalNode }
            return value
        case 25:
            let value = try readFixed(2, from: bytes)
            guard value > UInt8.max else { throw RepositoryMSTValidationError.nonCanonicalNode }
            return value
        case 26:
            let value = try readFixed(4, from: bytes)
            guard value > UInt16.max else { throw RepositoryMSTValidationError.nonCanonicalNode }
            return value
        case 27:
            let value = try readFixed(8, from: bytes)
            guard value > UInt32.max else { throw RepositoryMSTValidationError.nonCanonicalNode }
            return value
        default:
            throw RepositoryMSTValidationError.invalidNodeSchema
        }
    }

    private mutating func readFixed(_ count: Int, from bytes: Span<UInt8>) throws -> UInt64 {
        guard count <= bytes.count - offset else {
            throw RepositoryMSTValidationError.invalidNodeSchema
        }
        var result: UInt64 = 0
        for i in offset ..< (offset + count) {
            result = (result << 8) | UInt64(bytes[i])
        }
        offset += count
        return result
    }
}

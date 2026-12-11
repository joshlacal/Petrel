// CARRepository.swift
// Petrel
//
// High-level API for parsing AT Protocol CAR repository exports.
// Delegates to CARReader for binary parsing, MSTTraverser for tree walking,
// and DAGCBOR for record decoding.

import Foundation

// MARK: - CARRepository

/// A convenience reader that turns a repository export into decoded records.
///
/// It checks CAR framing and that every block hashes to its CID, and it
/// requires MST keys to be in order. It does **not** verify the commit
/// signature, the depth of keys in the tree, or that a path is a valid
/// collection and record key, so it tells you what an archive contains, not
/// that the archive is an authentic copy of an account's repository.
///
/// Use it to inspect or migrate data you already trust. To verify a
/// repository, use `Repository` from the `PetrelRepo` product, which checks
/// the signature (on either curve), the whole tree and every record, and
/// reads archives of any size from disk.
public enum CARRepository {
    // MARK: - Types

    public struct Record: Sendable {
        public let collection: String
        public let rkey: String
        public let cid: CID
        public let value: ATProtocolUnknown
        public let decodeError: String?
        public let rawCBOR: Data

        public init(
            collection: String,
            rkey: String,
            cid: CID,
            value: ATProtocolUnknown,
            decodeError: String? = nil,
            rawCBOR: Data
        ) {
            self.collection = collection
            self.rkey = rkey
            self.cid = cid
            self.value = value
            self.decodeError = decodeError
            self.rawCBOR = rawCBOR
        }
    }

    public struct Stats {
        public let blockCount: Int
        public let recordCount: Int
        public let decodedCount: Int
        /// Records that decoded but matched no generated Lexicon type, so they were
        /// preserved as `.unknownType`. They are counted in `decodedCount` as well;
        /// a non-zero value here means schema drift, not a clean decode.
        public let downgradedCount: Int
        public let failedCount: Int
        public let roots: [CID]
    }

    // MARK: - Parsing

    /// Parses a CAR file, walking the MST and decoding each record.
    ///
    /// - Parameters:
    ///   - fileURL: Path to the `.car` file.
    ///   - onRecord: Called for each decoded record.
    /// - Returns: Aggregate statistics about the parse.
    public static func parse(
        fileURL: URL,
        onRecord: (Record) throws -> Void
    ) throws -> Stats {
        let reader = try CARReader(fileURL: fileURL)

        let traverser = MSTTraverser(reader: reader)
        var recordCount = 0
        var decodedCount = 0
        var downgradedCount = 0
        var failedCount = 0

        // `CARReader` refuses a header without roots, so this cannot be
        // reached with an empty list; it stays a thrown error rather than a
        // successful empty parse in case that ever changes.
        guard let commitRoot = reader.roots.first else {
            throw CARReaderError.invalidHeader("Roots array is empty")
        }

        try traverser.walkRepository(commitCID: commitRoot) { path, recordCID in
            recordCount += 1

            // Split "collection/rkey" path
            let parts = path.split(separator: "/", maxSplits: 1)
            let collection = parts.count > 0 ? String(parts[0]) : ""
            let rkey = parts.count > 1 ? String(parts[1]) : ""

            do {
                let rawData = try reader.rawBlockData(for: recordCID.bytes)
                let value = try decodeRecordCBOR(rawData)

                let record = Record(
                    collection: collection,
                    rkey: rkey,
                    cid: recordCID,
                    value: value,
                    decodeError: nil,
                    rawCBOR: rawData
                )

                decodedCount += 1
                if !value.isTyped {
                    downgradedCount += 1
                }
                try onRecord(record)
            } catch {
                failedCount += 1

                // Still emit the record with a decode error
                let errorRecord = Record(
                    collection: collection,
                    rkey: rkey,
                    cid: recordCID,
                    value: ATProtocolUnknown(data: .null),
                    decodeError: "Failed to decode: \(error.localizedDescription)",
                    rawCBOR: Data()
                )
                try onRecord(errorRecord)
            }
        }

        return Stats(
            blockCount: reader.rawBlockIndex.count,
            recordCount: recordCount,
            decodedCount: decodedCount,
            downgradedCount: downgradedCount,
            failedCount: failedCount,
            roots: reader.roots
        )
    }

    // MARK: - CBOR Decoding

    /// Decodes raw DAG-CBOR data into an ``ATProtocolUnknown``.
    /// Flow: CBOR bytes → SwiftCBOR parse → `ATProtocolUnknown.fromCBOR`
    public static func decodeRecordCBOR(_ data: Data) throws -> ATProtocolUnknown {
        try decodeRecordCBOR(data, limits: .repositoryBlock)
    }

    /// Decodes raw DAG-CBOR data under explicit decode limits.
    ///
    /// - Parameters:
    ///   - data: One record block.
    ///   - limits: Depth, node-count and container bounds for the block.
    public static func decodeRecordCBOR(
        _ data: Data,
        limits: DAGCBOR.PreflightLimits
    ) throws -> ATProtocolUnknown {
        try decodeRecordCBOR(data.bytes, limits: limits)
    }

    /// Decodes one record block from borrowed bytes, such as the `RawSpan` that
    /// ``MSTTraverser/walkRecordBlocks(commitCID:_:)`` or
    /// `CARReader.withBlockBytes(for:_:)` hands out, without copying it into a `Data`.
    ///
    /// Applies the same repository limits, preflight and root-shape checks as
    /// the `Data` overload and throws the same errors.
    public static func decodeRecordCBOR(_ bytes: RawSpan) throws -> ATProtocolUnknown {
        try decodeRecordCBOR(bytes, limits: .repositoryBlock)
    }

    /// Decodes one record block from borrowed bytes under explicit decode limits.
    ///
    /// - Parameters:
    ///   - bytes: One record block.
    ///   - limits: Depth, node-count and container bounds for the block.
    public static func decodeRecordCBOR(
        _ bytes: RawSpan,
        limits: DAGCBOR.PreflightLimits
    ) throws -> ATProtocolUnknown {
        guard !bytes.isEmpty else {
            throw CARReaderError.decodingFailed("Empty CBOR data")
        }
        do {
            try DAGCBOR.decodeCBORPreflight(bytes, limits: limits)
        } catch {
            throw CARReaderError.decodingFailed("CBOR preflight failed: \(error.localizedDescription)")
        }
        let major = bytes.unsafeLoad(fromByteOffset: 0, as: UInt8.self) >> 5
        guard major == 4 || major == 5 else {
            throw CARReaderError.decodingFailed("CBOR root is not a map or array")
        }
        return try ATProtocolUnknown._decodePrevalidatedRecordDAGCBOR(
            from: bytes,
            limits: limits,
            stringifyUnsignedAboveIntMax: true
        )
    }
}

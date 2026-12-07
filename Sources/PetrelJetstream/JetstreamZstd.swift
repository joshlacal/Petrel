import Foundation
import libzstd

enum JetstreamZstdError: Error, Sendable, Equatable {
    case decompressionFailed(String)
    case compressionFailed(String)
    case invalidFrame
    case frameTooLarge(declared: UInt64, limit: Int)
    case dictionaryLoadFailed
}

// MARK: - Noncopyable RAII C libzstd Wrappers

/// Uniquely-owned `ZSTD_DDict` handle freed deterministically on `deinit`.
struct ZstdDecompressionDictionary: ~Copyable, ~Sendable {
    fileprivate let pointer: OpaquePointer

    init(dictionary: RawSpan) throws {
        let ptr = dictionary.withUnsafeBytes { (dict: UnsafeRawBufferPointer) in
            ZSTD_createDDict(dict.baseAddress, dict.count)
        }
        guard let ptr else {
            throw JetstreamZstdError.dictionaryLoadFailed
        }
        pointer = ptr
    }

    init(dictionary: borrowing Data) throws {
        try self.init(dictionary: dictionary.bytes)
    }

    deinit {
        ZSTD_freeDDict(pointer)
    }
}

/// Uniquely-owned `ZSTD_CDict` handle freed deterministically on `deinit`.
struct ZstdCompressionDictionary: ~Copyable, ~Sendable {
    fileprivate let pointer: OpaquePointer

    init(dictionary: RawSpan, level: Int32) throws {
        let ptr = dictionary.withUnsafeBytes { (dict: UnsafeRawBufferPointer) in
            ZSTD_createCDict(dict.baseAddress, dict.count, level)
        }
        guard let ptr else {
            throw JetstreamZstdError.dictionaryLoadFailed
        }
        pointer = ptr
    }

    deinit {
        ZSTD_freeCDict(pointer)
    }
}

/// Uniquely-owned `ZSTD_CCtx` handle freed deterministically on `deinit`.
struct ZstdCompressionContext: ~Copyable, ~Sendable {
    fileprivate let pointer: OpaquePointer

    init() throws {
        guard let ptr = ZSTD_createCCtx() else {
            throw JetstreamZstdError.compressionFailed("ZSTD_createCCtx")
        }
        pointer = ptr
    }

    deinit {
        ZSTD_freeCCtx(pointer)
    }
}

/// Uniquely-owned reusable `ZSTD_DCtx` handle with an owned uninitialized scratch buffer
/// and reusable output staging buffer, eliminating per-frame 128 KiB allocations and
/// per-block context creation/destruction.
struct ZstdDecompressionContext: ~Copyable, ~Sendable {
    fileprivate let pointer: OpaquePointer
    private let chunkSize: Int
    private var scratch: [UInt8]
    private var reusableOutput: [UInt8] = []

    init() throws {
        guard let ptr = ZSTD_createDCtx() else {
            throw JetstreamZstdError.decompressionFailed("ZSTD_createDCtx")
        }
        pointer = ptr
        let size = max(16 * 1024, min(ZSTD_DStreamOutSize(), 128 * 1024))
        chunkSize = size
        scratch = Array(unsafeUninitializedCapacity: size) { _, initializedCount in
            initializedCount = size
        }
    }

    deinit {
        ZSTD_freeDCtx(pointer)
    }

    mutating func decompress(
        _ frame: borrowing Data,
        maxDecompressedSize: Int
    ) throws -> Data {
        try frame.withUnsafeBytes { raw in
            try decompress(RawSpan(_unsafeBytes: raw), maxDecompressedSize: maxDecompressedSize)
        }
    }

    mutating func decompress(
        _ frame: RawSpan,
        maxDecompressedSize: Int
    ) throws -> Data {
        try resetSession()
        return try decompressCurrentSession(frame, maxDecompressedSize: maxDecompressedSize)
    }

    mutating func decompress(
        _ frame: RawSpan,
        using dictionary: borrowing ZstdDecompressionDictionary,
        maxDecompressedSize: Int
    ) throws -> Data {
        try resetSession(dictionary: dictionary)
        return try decompressCurrentSession(frame, maxDecompressedSize: maxDecompressedSize)
    }

    /// Decompresses into an owned reusable output buffer and passes a zero-copy `RawSpan`
    /// directly to `body`, avoiding per-frame `Data` allocation on the live WS hot path.
    mutating func withDecompressed<R>(
        _ frame: RawSpan,
        using dictionary: borrowing ZstdDecompressionDictionary,
        maxDecompressedSize: Int,
        _ body: (RawSpan) throws -> R
    ) throws -> R {
        try resetSession(dictionary: dictionary)
        try decompressIntoReusableOutput(frame, maxDecompressedSize: maxDecompressedSize)
        defer {
            // Keep reasonable capacity warm; shrink after anomalous multi-MB bursts.
            if reusableOutput.capacity > 256 * 1024 {
                reusableOutput.removeAll(keepingCapacity: false)
            } else {
                reusableOutput.removeAll(keepingCapacity: true)
            }
        }
        return try reusableOutput.withUnsafeBytes { raw in
            try body(RawSpan(_unsafeBytes: raw))
        }
    }

    private mutating func resetSession() throws {
        let resetResult = ZSTD_DCtx_reset(pointer, ZSTD_reset_session_only)
        if ZSTD_isError(resetResult) != 0 {
            throw JetstreamZstdError.decompressionFailed(JetstreamZstd.errorName(resetResult))
        }
    }

    private mutating func resetSession(dictionary: borrowing ZstdDecompressionDictionary) throws {
        try resetSession()
        let refResult = ZSTD_DCtx_refDDict(pointer, dictionary.pointer)
        if ZSTD_isError(refResult) != 0 {
            throw JetstreamZstdError.decompressionFailed(JetstreamZstd.errorName(refResult))
        }
    }

    private mutating func decompressCurrentSession(
        _ frame: RawSpan,
        maxDecompressedSize: Int
    ) throws -> Data {
        guard frame.byteCount > 0, maxDecompressedSize > 0 else {
            throw JetstreamZstdError.invalidFrame
        }
        return try frame.withUnsafeBytes { (src: UnsafeRawBufferPointer) -> Data in
            let declaredHint = try JetstreamZstd.validatedDeclaredSize(src, maxDecompressedSize: maxDecompressedSize)
            var out = Data()
            if let declaredHint, declaredHint > 0 {
                out.reserveCapacity(Int(min(declaredHint, UInt64(min(maxDecompressedSize, 64 * 1024)))))
            }
            try Self.streamDecompress(
                pointer: pointer,
                scratch: &scratch,
                chunkSize: chunkSize,
                src: src,
                maxDecompressedSize: maxDecompressedSize
            ) { bytes in
                out.append(bytes.bindMemory(to: UInt8.self))
            }
            if let declaredHint, UInt64(out.count) != declaredHint {
                throw JetstreamZstdError.invalidFrame
            }
            return out
        }
    }

    private mutating func decompressIntoReusableOutput(
        _ frame: RawSpan,
        maxDecompressedSize: Int
    ) throws {
        guard frame.byteCount > 0, maxDecompressedSize > 0 else {
            throw JetstreamZstdError.invalidFrame
        }
        reusableOutput.removeAll(keepingCapacity: true)
        try frame.withUnsafeBytes { (src: UnsafeRawBufferPointer) in
            let declaredHint = try JetstreamZstd.validatedDeclaredSize(src, maxDecompressedSize: maxDecompressedSize)
            if let declaredHint, declaredHint > 0 {
                reusableOutput.reserveCapacity(Int(min(declaredHint, UInt64(min(maxDecompressedSize, 64 * 1024)))))
            }
            try Self.streamDecompress(
                pointer: pointer,
                scratch: &scratch,
                chunkSize: chunkSize,
                src: src,
                maxDecompressedSize: maxDecompressedSize
            ) { bytes in
                reusableOutput.append(contentsOf: bytes)
            }
            if let declaredHint, UInt64(reusableOutput.count) != declaredHint {
                throw JetstreamZstdError.invalidFrame
            }
        }
    }

    private static func streamDecompress(
        pointer: OpaquePointer,
        scratch: inout [UInt8],
        chunkSize: Int,
        src: UnsafeRawBufferPointer,
        maxDecompressedSize: Int,
        appendChunk: (UnsafeRawBufferPointer) -> Void
    ) throws {
        var input = ZSTD_inBuffer(src: src.baseAddress, size: src.count, pos: 0)
        var totalProduced = 0
        var lastRet = 1
        var outputWasFull = false
        while input.pos < input.size || outputWasFull {
            let (ret, produced) = scratch.withUnsafeMutableBytes { (dst: UnsafeMutableRawBufferPointer) -> (Int, Int) in
                var output = ZSTD_outBuffer(dst: dst.baseAddress, size: dst.count, pos: 0)
                let r = ZSTD_decompressStream(pointer, &output, &input)
                return (r, output.pos)
            }
            if ZSTD_isError(ret) != 0 {
                throw JetstreamZstdError.decompressionFailed(JetstreamZstd.errorName(ret))
            }
            if produced > 0 {
                let (nextCount, overflow) = totalProduced.addingReportingOverflow(produced)
                if overflow || nextCount > maxDecompressedSize {
                    let reported = overflow ? UInt64.max : UInt64(nextCount)
                    throw JetstreamZstdError.frameTooLarge(declared: reported, limit: maxDecompressedSize)
                }
                scratch.withUnsafeBytes { raw in
                    appendChunk(UnsafeRawBufferPointer(rebasing: raw[0 ..< produced]))
                }
                totalProduced = nextCount
            }
            lastRet = ret
            outputWasFull = produced == chunkSize
            if ret == 0 && input.pos == input.size {
                break
            }
            if produced == 0 && input.pos == input.size {
                break
            }
        }
        guard lastRet == 0, input.pos == input.size else {
            throw JetstreamZstdError.invalidFrame
        }
    }
}

/// Thin wrappers over the libzstd C API.
///
/// Segment blocks are plain standalone zstd frames (CRC enabled server-side,
/// no dictionary); websocket compression uses a dictionary held by
/// `JetstreamZstdDictionaryDecoder`.
enum JetstreamZstd {
    static let maxWebSocketFrameDecompressedBytes = 16 * 1024 * 1024
    static let maxSegmentBlockDecompressedBytes = 64 * 1024 * 1024

    /// `ZSTD_CONTENTSIZE_UNKNOWN` / `ZSTD_CONTENTSIZE_ERROR` are C macros that
    /// do not import into Swift.
    private static let contentSizeUnknown = UInt64.max
    private static let contentSizeError = UInt64.max - 1

    fileprivate static func validatedDeclaredSize(
        _ src: UnsafeRawBufferPointer,
        maxDecompressedSize: Int
    ) throws -> UInt64? {
        let contentSize = ZSTD_getFrameContentSize(src.baseAddress, src.count)
        let declared = UInt64(contentSize)
        if declared == contentSizeError {
            throw JetstreamZstdError.invalidFrame
        }
        if declared != contentSizeUnknown, declared > UInt64(maxDecompressedSize) {
            throw JetstreamZstdError.frameTooLarge(declared: declared, limit: maxDecompressedSize)
        }
        return declared == contentSizeUnknown ? nil : declared
    }

    /// Decompress one standalone zstd frame. `maxDecompressedSize` guards
    /// against zstd bombs from untrusted input without trusting the frame header
    /// for upfront allocation.
    static func decompress(
        _ frame: Data,
        maxDecompressedSize: Int = maxSegmentBlockDecompressedBytes
    ) throws -> Data {
        try decompress(frame.bytes, maxDecompressedSize: maxDecompressedSize)
    }

    static func decompress(
        _ frame: RawSpan,
        maxDecompressedSize: Int = maxSegmentBlockDecompressedBytes
    ) throws -> Data {
        var context = try ZstdDecompressionContext()
        return try context.decompress(frame, maxDecompressedSize: maxDecompressedSize)
    }

    /// Single-shot compression. Production code never compresses; tests use
    /// this to build block fixtures.
    static func compress(_ data: Data, level: Int32 = 3) throws -> Data {
        let bound = ZSTD_compressBound(data.count)
        var out = Data(count: bound)
        let written = out.withUnsafeMutableBytes { (dst: UnsafeMutableRawBufferPointer) in
            data.withUnsafeBytes { (src: UnsafeRawBufferPointer) in
                ZSTD_compress(dst.baseAddress, dst.count, src.baseAddress, src.count, level)
            }
        }
        if ZSTD_isError(written) != 0 {
            throw JetstreamZstdError.compressionFailed(Self.errorName(written))
        }
        out.removeSubrange(written ..< out.count)
        return out
    }

    /// Dictionary compression; test fixtures for the compressed-websocket path.
    static func compress(_ data: Data, dictionary: Data, level: Int32 = 3) throws -> Data {
        let cdict = try ZstdCompressionDictionary(dictionary: dictionary.bytes, level: level)
        let cctx = try ZstdCompressionContext()

        let bound = ZSTD_compressBound(data.count)
        var out = Data(count: bound)
        let written = out.withUnsafeMutableBytes { (dst: UnsafeMutableRawBufferPointer) in
            data.withUnsafeBytes { (src: UnsafeRawBufferPointer) in
                ZSTD_compress_usingCDict(cctx.pointer, dst.baseAddress, dst.count, src.baseAddress, src.count, cdict.pointer)
            }
        }
        if ZSTD_isError(written) != 0 {
            throw JetstreamZstdError.compressionFailed(Self.errorName(written))
        }
        out.removeSubrange(written ..< out.count)
        return out
    }

    /// Dictionary ID embedded in a raw dictionary blob; 0 (nil) means not a
    /// structured dictionary.
    static func dictionaryID(of dictionary: Data) -> UInt32? {
        dictionaryID(of: dictionary.bytes)
    }

    static func dictionaryID(of dictionary: RawSpan) -> UInt32? {
        let id = dictionary.withUnsafeBytes { (dict: UnsafeRawBufferPointer) in
            ZSTD_getDictID_fromDict(dict.baseAddress, dict.count)
        }
        return id == 0 ? nil : id
    }

    fileprivate static func errorName(_ code: Int) -> String {
        String(cString: ZSTD_getErrorName(code))
    }
}

/// Holds a `ZSTD_DDict` and reusable `ZSTD_DCtx` for websocket frame decompression.
/// Noncopyable and actor-confined to one subscription runner; RAII `deinit` deterministically
/// frees the underlying C handles.
struct JetstreamZstdDictionaryDecoder: ~Copyable, ~Sendable {
    private let ddict: ZstdDecompressionDictionary
    private var dctx: ZstdDecompressionContext
    private let maxDecompressedSize: Int

    init(
        dictionary: Data,
        maxDecompressedSize: Int = JetstreamZstd.maxWebSocketFrameDecompressedBytes
    ) throws {
        let dict = try ZstdDecompressionDictionary(dictionary: dictionary)
        let ctx = try ZstdDecompressionContext()
        ddict = dict
        dctx = ctx
        self.maxDecompressedSize = maxDecompressedSize
    }

    mutating func decompress(_ frame: Data) throws -> Data {
        try dctx.decompress(frame.bytes, using: ddict, maxDecompressedSize: maxDecompressedSize)
    }

    mutating func withDecompressed<R>(_ frame: RawSpan, _ body: (RawSpan) throws -> R) throws -> R {
        try dctx.withDecompressed(frame, using: ddict, maxDecompressedSize: maxDecompressedSize, body)
    }
}

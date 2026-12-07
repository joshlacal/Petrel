import Foundation

/// Lossless metadata removal for JPEG, PNG, WebP and GIF.
///
/// Each function walks the container directly over a borrowed `Span<UInt8>`, copies
/// only the byte ranges a decoder needs straight into a `Data` buffer, and leaves out
/// the parts that describe the photographer, the camera or the place. Compressed image
/// data is never decoded or re-encoded, so the pixels of the result are bit-for-bit
/// those of the input. The code is plain Swift and runs on every platform.
///
/// The functions are strict about framing: anything they cannot walk to its
/// end throws ``ImageMetadataStrippingError/malformedImage`` rather than being
/// passed through with unknown content.
enum ImageContainerSurgery {
    /// The containers that can be stripped without an image codec.
    enum Container {
        case jpeg, png, webp, gif
    }

    /// Recognises a container from its leading bytes without copying `Data`.
    static func sniff(_ bytes: Span<UInt8>) -> Container? {
        if bytes.count >= 3, bytes[0] == 0xFF, bytes[1] == 0xD8, bytes[2] == 0xFF {
            return .jpeg
        }
        if bytes.count >= 8, matchesBytes(bytes, at: 0, pngSignature) {
            return .png
        }
        if bytes.count >= 12,
           readBE32(bytes, at: 0) == 0x5249_4646, // "RIFF"
           readBE32(bytes, at: 8) == 0x5745_4250  // "WEBP"
        {
            return .webp
        }
        if bytes.count >= 6,
           matchesLiteral(bytes, at: 0, "GIF87a") || matchesLiteral(bytes, at: 0, "GIF89a")
        {
            return .gif
        }
        return nil
    }

    static func strip(_ bytes: Span<UInt8>, as container: Container) throws -> Data {
        switch container {
        case .jpeg: return try stripJPEG(bytes)
        case .png: return try stripPNG(bytes)
        case .webp: return try stripWebP(bytes)
        case .gif: return try stripGIF(bytes)
        }
    }

    private static let malformed = ImageMetadataStrippingError.malformedImage

    @inline(__always)
    private static func matchesLiteral(_ bytes: Span<UInt8>, at offset: Int, _ literal: StaticString) -> Bool {
        let len = literal.utf8CodeUnitCount
        guard offset >= 0, len <= bytes.count - offset else { return false }
        let ptr = literal.utf8Start
        for i in 0 ..< len where bytes[offset + i] != ptr[i] {
            return false
        }
        return true
    }

    @inline(__always)
    private static func matchesBytes(_ bytes: Span<UInt8>, at offset: Int, _ pattern: [UInt8]) -> Bool {
        guard offset >= 0, pattern.count <= bytes.count - offset else { return false }
        for i in 0 ..< pattern.count where bytes[offset + i] != pattern[i] {
            return false
        }
        return true
    }

    @inline(__always)
    private static func readBE32(_ bytes: Span<UInt8>, at offset: Int) -> UInt32 {
        (UInt32(bytes[offset]) << 24)
            | (UInt32(bytes[offset + 1]) << 16)
            | (UInt32(bytes[offset + 2]) << 8)
            | UInt32(bytes[offset + 3])
    }

    @inline(__always)
    private static func readLE32(_ bytes: Span<UInt8>, at offset: Int) -> Int {
        Int(bytes[offset])
            | (Int(bytes[offset + 1]) << 8)
            | (Int(bytes[offset + 2]) << 16)
            | (Int(bytes[offset + 3]) << 24)
    }

    @inline(__always)
    private static func appendSpan(_ bytes: Span<UInt8>, range: Range<Int>, to out: inout Data) {
        guard !range.isEmpty else { return }
        bytes.extracting(range).withUnsafeBufferPointer { buf in
            if let base = buf.baseAddress {
                out.append(base, count: buf.count)
            }
        }
    }

    @inline(__always)
    private static func appendBE32(_ value: UInt32, to out: inout Data) {
        var b = value.bigEndian
        withUnsafeBytes(of: &b) { out.append(contentsOf: $0) }
    }

    @inline(__always)
    private static func appendLE32(_ value: Int, to out: inout Data) {
        var b = UInt32(truncatingIfNeeded: value).littleEndian
        withUnsafeBytes(of: &b) { out.append(contentsOf: $0) }
    }

    // MARK: - Orientation

    /// The EXIF Orientation (tag 0x0112) of a TIFF block, when it is one that
    /// changes how the image is shown (2 through 8).
    ///
    /// Orientation is the one piece of EXIF a viewer needs: without it a photo
    /// taken in portrait would be displayed on its side.
    static func displayOrientation(inTIFF bytes: Span<UInt8>) -> UInt16? {
        guard bytes.count >= 8 else { return nil }
        let littleEndian: Bool
        if bytes[0] == 0x49, bytes[1] == 0x49 {
            littleEndian = true
        } else if bytes[0] == 0x4D, bytes[1] == 0x4D {
            littleEndian = false
        } else {
            return nil
        }
        @inline(__always)
        func u16(_ offset: Int) -> Int? {
            guard offset >= 0, offset + 2 <= bytes.count else { return nil }
            let (first, second) = (Int(bytes[offset]), Int(bytes[offset + 1]))
            return littleEndian ? first | (second << 8) : (first << 8) | second
        }
        @inline(__always)
        func u32(_ offset: Int) -> Int? {
            guard let low = u16(littleEndian ? offset : offset + 2),
                  let high = u16(littleEndian ? offset + 2 : offset)
            else { return nil }
            return (high << 16) | low
        }
        guard u16(2) == 42, let directory = u32(4), let entryCount = u16(directory) else { return nil }
        for entry in 0 ..< entryCount {
            let offset = directory + 2 + entry * 12
            guard let tag = u16(offset) else { return nil }
            guard tag == 0x0112 else { continue }
            guard u16(offset + 2) == 3, u32(offset + 4) == 1,
                  let value = u16(offset + 8), (2 ... 8).contains(value)
            else {
                return nil
            }
            return UInt16(value)
        }
        return nil
    }

    /// A TIFF block holding nothing but an Orientation entry (26 bytes, big-endian).
    private static func appendOrientationOnlyTIFF(_ orientation: UInt16, to out: inout Data) {
        let high = UInt8(truncatingIfNeeded: orientation >> 8)
        let low = UInt8(truncatingIfNeeded: orientation)
        let tiff: [UInt8] = [
            0x4D, 0x4D, 0x00, 0x2A, 0x00, 0x00, 0x00, 0x08, // "MM", 42, first IFD at 8
            0x00, 0x01, // one entry
            0x01, 0x12, 0x00, 0x03, 0x00, 0x00, 0x00, 0x01, high, low, 0x00, 0x00, // Orientation, SHORT, count 1
            0x00, 0x00, 0x00, 0x00, // no next IFD
        ]
        out.append(contentsOf: tiff)
    }

    private static let exifHeader: [UInt8] = [0x45, 0x78, 0x69, 0x66, 0x00, 0x00] // "Exif\0\0"
    private static let jfifPrefix: [UInt8] = [0x4A, 0x46, 0x49, 0x46, 0x00] // "JFIF\0"
    private static let iccPrefix: [UInt8] = [0x49, 0x43, 0x43, 0x5F, 0x50, 0x52, 0x4F, 0x46, 0x49, 0x4C, 0x45, 0x00] // "ICC_PROFILE\0"
    private static let adobePrefix: [UInt8] = [0x41, 0x64, 0x6F, 0x62, 0x65] // "Adobe"

    // MARK: - JPEG

    /// Removes metadata segments from a JPEG.
    static func stripJPEG(_ bytes: Span<UInt8>) throws -> Data {
        guard bytes.count >= 4, bytes[0] == 0xFF, bytes[1] == 0xD8 else { throw malformed }
        var output = Data(capacity: bytes.count)
        output.append(0xFF)
        output.append(0xD8)
        var index = 2
        var sawScan = false
        var keptOrientation = false

        while true {
            guard index < bytes.count, bytes[index] == 0xFF else { throw malformed }
            while index < bytes.count, bytes[index] == 0xFF { index += 1 } // fill bytes before a marker
            guard index < bytes.count else { throw malformed }
            let marker = bytes[index]
            index += 1

            switch marker {
            case 0xD9: // end of image
                guard sawScan else { throw malformed }
                output.append(0xFF)
                output.append(0xD9)
                return output
            case 0x00, 0xD8: // a stuffed byte or a second start marker outside a scan
                throw malformed
            case 0x01, 0xD0 ... 0xD7: // markers without a payload
                output.append(0xFF)
                output.append(marker)
                continue
            default:
                break
            }

            guard index + 2 <= bytes.count else { throw malformed }
            let length = (Int(bytes[index]) << 8) | Int(bytes[index + 1])
            guard length >= 2, index + length <= bytes.count else { throw malformed }
            let payloadRange = (index + 2) ..< (index + length)
            index += length

            writeKeptJPEGSegment(marker, bytes: bytes, payloadRange: payloadRange, keptOrientation: &keptOrientation, to: &output)

            guard marker == 0xDA else { continue }
            // Entropy-coded data follows a scan header and runs to the next real marker.
            sawScan = true
            let scanStart = index
            while true {
                guard index < bytes.count else { throw malformed } // no end-of-image marker
                guard bytes[index] == 0xFF else {
                    index += 1
                    continue
                }
                guard index + 1 < bytes.count else { throw malformed }
                let next = bytes[index + 1]
                if next == 0x00 || (0xD0 ... 0xD7).contains(next) {
                    index += 2 // a stuffed 0xFF or a restart marker: part of the scan
                } else if next == 0xFF {
                    index += 1 // fill byte
                } else {
                    break
                }
            }
            appendSpan(bytes, range: scanStart ..< index, to: &output)
        }
    }

    private static func writeKeptJPEGSegment(
        _ marker: UInt8,
        bytes: Span<UInt8>,
        payloadRange: Range<Int>,
        keptOrientation: inout Bool,
        to output: inout Data
    ) {
        let payloadStart = payloadRange.lowerBound
        let payloadCount = payloadRange.count
        switch marker {
        case 0xE0:
            // JFIF: version, density and thumbnail size. Written back without the thumbnail.
            guard payloadCount >= 14, matchesBytes(bytes, at: payloadStart, jfifPrefix) else { return }
            let segmentLength = 14 + 2
            output.append(0xFF)
            output.append(marker)
            output.append(UInt8(truncatingIfNeeded: segmentLength >> 8))
            output.append(UInt8(truncatingIfNeeded: segmentLength))
            appendSpan(bytes, range: payloadStart ..< (payloadStart + 12), to: &output)
            output.append(0)
            output.append(0)
        case 0xE1:
            guard !keptOrientation,
                  payloadCount >= exifHeader.count,
                  matchesBytes(bytes, at: payloadStart, exifHeader)
            else { return }
            let tiffSpan = bytes.extracting((payloadStart + exifHeader.count) ..< payloadRange.upperBound)
            guard let orientation = displayOrientation(inTIFF: tiffSpan) else { return }
            keptOrientation = true
            let segmentLength = exifHeader.count + 26 + 2
            output.append(0xFF)
            output.append(marker)
            output.append(UInt8(truncatingIfNeeded: segmentLength >> 8))
            output.append(UInt8(truncatingIfNeeded: segmentLength))
            output.append(contentsOf: exifHeader)
            appendOrientationOnlyTIFF(orientation, to: &output)
        case 0xE2:
            guard payloadCount >= iccPrefix.count, matchesBytes(bytes, at: payloadStart, iccPrefix) else { return }
            let segmentLength = payloadCount + 2
            output.append(0xFF)
            output.append(marker)
            output.append(UInt8(truncatingIfNeeded: segmentLength >> 8))
            output.append(UInt8(truncatingIfNeeded: segmentLength))
            appendSpan(bytes, range: payloadRange, to: &output)
        case 0xEE:
            guard payloadCount >= adobePrefix.count, matchesBytes(bytes, at: payloadStart, adobePrefix) else { return }
            let segmentLength = payloadCount + 2
            output.append(0xFF)
            output.append(marker)
            output.append(UInt8(truncatingIfNeeded: segmentLength >> 8))
            output.append(UInt8(truncatingIfNeeded: segmentLength))
            appendSpan(bytes, range: payloadRange, to: &output)
        case 0xE3 ... 0xED, 0xEF, 0xFE: // other application segments, comments
            return
        default: // tables, frame headers, scan headers, restart interval
            let segmentLength = payloadCount + 2
            output.append(0xFF)
            output.append(marker)
            output.append(UInt8(truncatingIfNeeded: segmentLength >> 8))
            output.append(UInt8(truncatingIfNeeded: segmentLength))
            appendSpan(bytes, range: payloadRange, to: &output)
        }
    }

    // MARK: - PNG

    private static let pngSignature: [UInt8] = [0x89, 0x50, 0x4E, 0x47, 0x0D, 0x0A, 0x1A, 0x0A]

    private static let fourCC_IHDR: UInt32 = 0x4948_4452
    private static let fourCC_IEND: UInt32 = 0x4945_4E44
    private static let fourCC_eXIf: UInt32 = 0x6558_4966

    /// Ancillary chunks that affect how the image is drawn or animated (big-endian FourCC).
    @inline(__always)
    private static func isPNGRenderingChunk(_ fourCC: UInt32) -> Bool {
        switch fourCC {
        case 0x7452_4E53, // tRNS
             0x6741_4D41, // gAMA
             0x6348_524D, // cHRM
             0x7352_4742, // sRGB
             0x6943_4350, // iCCP
             0x7342_4954, // sBIT
             0x624B_4744, // bKGD
             0x7048_5973, // pHYs
             0x7350_4C54, // sPLT
             0x6849_5354, // hIST
             0x6349_4350, // cICP
             0x6D44_4356, // mDCV
             0x634C_4C49, // cLLI
             0x6163_544C, // acTL
             0x6663_544C, // fcTL
             0x6664_4154: // fdAT
            return true
        default:
            return false
        }
    }

    /// Removes metadata chunks from a PNG.
    static func stripPNG(_ bytes: Span<UInt8>) throws -> Data {
        guard bytes.count >= 8, matchesBytes(bytes, at: 0, pngSignature) else { throw malformed }
        var output = Data(capacity: bytes.count)
        output.append(contentsOf: pngSignature)
        var index = 8
        var isFirst = true
        var keptOrientation = false

        while true {
            guard index + 12 <= bytes.count else { throw malformed }
            let length = Int(readBE32(bytes, at: index))
            guard length <= bytes.count - index - 12 else { throw malformed }
            for offset in 4 ..< 8 {
                let b = bytes[index + offset]
                guard (b >= 0x41 && b <= 0x5A) || (b >= 0x61 && b <= 0x7A) else { throw malformed }
            }
            let fourCC = readBE32(bytes, at: index + 4)
            let dataRange = (index + 8) ..< (index + 8 + length)
            let chunkRange = index ..< (index + 12 + length)
            index = chunkRange.upperBound

            if isFirst {
                guard fourCC == fourCC_IHDR, length == 13 else { throw malformed }
                isFirst = false
            }

            let isCritical = (bytes[chunkRange.lowerBound + 4] & 0x20) == 0
            if isCritical || isPNGRenderingChunk(fourCC) {
                appendSpan(bytes, range: chunkRange, to: &output)
            } else if fourCC == fourCC_eXIf, !keptOrientation,
                      let orientation = displayOrientation(inTIFF: bytes.extracting(dataRange))
            {
                keptOrientation = true
                var typeAndData = Data(capacity: 30)
                appendBE32(fourCC_eXIf, to: &typeAndData)
                appendOrientationOnlyTIFF(orientation, to: &typeAndData)
                appendBE32(26, to: &output)
                output.append(typeAndData)
                let checksum = typeAndData.withUnsafeBytes { raw in
                    crc32(Span<UInt8>(_unsafeElements: raw.bindMemory(to: UInt8.self)))
                }
                appendBE32(checksum, to: &output)
            }

            if fourCC == fourCC_IEND {
                return output
            }
        }
    }

    private static let crcTable: [UInt32] = (0 ..< 256).map { value -> UInt32 in
        var crc = UInt32(value)
        for _ in 0 ..< 8 {
            crc = crc & 1 == 1 ? 0xEDB8_8320 ^ (crc >> 1) : crc >> 1
        }
        return crc
    }

    /// CRC-32 (ISO 3309), as PNG chunks use it.
    static func crc32(_ bytes: Span<UInt8>) -> UInt32 {
        var crc: UInt32 = 0xFFFF_FFFF
        for idx in bytes.indices {
            crc = crcTable[Int((crc ^ UInt32(bytes[idx])) & 0xFF)] ^ (crc >> 8)
        }
        return crc ^ 0xFFFF_FFFF
    }

    // MARK: - WebP

    private static let fourCC_VP8X: UInt32 = 0x5650_3858
    private static let fourCC_VP8_: UInt32 = 0x5650_3820
    private static let fourCC_VP8L: UInt32 = 0x5650_384C
    private static let fourCC_ALPH: UInt32 = 0x414C_5048
    private static let fourCC_ICCP: UInt32 = 0x4943_4350
    private static let fourCC_ANIM: UInt32 = 0x414E_494D
    private static let fourCC_ANMF: UInt32 = 0x414E_4D46
    private static let fourCC_EXIF: UInt32 = 0x4558_4946

    @inline(__always)
    private static func isWebPRenderingChunk(_ fourCC: UInt32) -> Bool {
        switch fourCC {
        case fourCC_VP8X, fourCC_VP8_, fourCC_VP8L, fourCC_ALPH, fourCC_ICCP, fourCC_ANIM, fourCC_ANMF:
            return true
        default:
            return false
        }
    }

    private enum WebPChunkPayload {
        case spanRange(Range<Int>)
        case orientationTIFF(UInt16)
    }

    /// Removes metadata chunks from a WebP (RIFF) file without copying chunk payloads twice.
    static func stripWebP(_ bytes: Span<UInt8>) throws -> Data {
        guard bytes.count >= 12,
              readBE32(bytes, at: 0) == 0x5249_4646, // "RIFF"
              readBE32(bytes, at: 8) == 0x5745_4250  // "WEBP"
        else {
            throw malformed
        }
        let riffSize = readLE32(bytes, at: 4)
        guard riffSize >= 4, riffSize <= bytes.count - 8 else { throw malformed }
        let end = 8 + riffSize

        var chunks: [(fourCC: UInt32, payload: WebPChunkPayload)] = []
        var hasImage = false
        var hasExtendedHeader = false
        var keptOrientation = false
        var index = 12
        var bodySize = 4 // "WEBP"

        while index < end {
            guard index + 8 <= end else { throw malformed }
            let fourCC = readBE32(bytes, at: index)
            let size = readLE32(bytes, at: index + 4)
            guard size >= 0, size <= end - index - 8 else { throw malformed }
            let payloadRange = (index + 8) ..< (index + 8 + size)
            index += 8 + size + (size & 1)

            if isWebPRenderingChunk(fourCC) {
                if fourCC == fourCC_VP8X {
                    guard size >= 10, chunks.isEmpty else { throw malformed }
                    hasExtendedHeader = true
                } else if fourCC == fourCC_VP8_ || fourCC == fourCC_VP8L || fourCC == fourCC_ANMF {
                    hasImage = true
                }
                chunks.append((fourCC, .spanRange(payloadRange)))
                bodySize += 8 + size + (size & 1)
            } else if fourCC == fourCC_EXIF, hasExtendedHeader, !keptOrientation {
                // Some writers prefix the TIFF block with the JPEG "Exif\0\0" header.
                let tiffStart = matchesBytes(bytes, at: payloadRange.lowerBound, exifHeader)
                    ? payloadRange.lowerBound + exifHeader.count
                    : payloadRange.lowerBound
                let tiffSpan = bytes.extracting(tiffStart ..< payloadRange.upperBound)
                if let orientation = displayOrientation(inTIFF: tiffSpan) {
                    keptOrientation = true
                    chunks.append((fourCC, .orientationTIFF(orientation)))
                    bodySize += 8 + 26
                }
            }
        }
        guard hasImage else { throw malformed }

        var output = Data(capacity: 8 + bodySize)
        appendBE32(0x5249_4646, to: &output) // "RIFF"
        appendLE32(bodySize, to: &output)
        appendBE32(0x5745_4250, to: &output) // "WEBP"

        for (chunkIndex, chunk) in chunks.enumerated() {
            appendBE32(chunk.fourCC, to: &output)
            switch chunk.payload {
            case let .spanRange(range):
                let size = range.count
                appendLE32(size, to: &output)
                if hasExtendedHeader && chunkIndex == 0 {
                    // Clear XMP (0x04) and, if no orientation was kept, EXIF (0x08).
                    var flags = bytes[range.lowerBound] & ~0x04
                    if !keptOrientation {
                        flags &= ~0x08
                    }
                    output.append(flags)
                    appendSpan(bytes, range: (range.lowerBound + 1) ..< range.upperBound, to: &output)
                } else {
                    appendSpan(bytes, range: range, to: &output)
                }
                if (size & 1) == 1 {
                    output.append(0)
                }
            case let .orientationTIFF(orientation):
                appendLE32(26, to: &output)
                appendOrientationOnlyTIFF(orientation, to: &output)
            }
        }
        return output
    }

    // MARK: - GIF

    /// Application extensions that affect playback or colour (11 bytes each).
    @inline(__always)
    private static func isGIFRenderingApplication(_ bytes: Span<UInt8>, at offset: Int) -> Bool {
        matchesLiteral(bytes, at: offset, "NETSCAPE2.0")
            || matchesLiteral(bytes, at: offset, "ANIMEXTS1.0")
            || matchesLiteral(bytes, at: offset, "ICCRGBG1012")
    }

    /// Removes metadata blocks from a GIF.
    static func stripGIF(_ bytes: Span<UInt8>) throws -> Data {
        guard bytes.count >= 13, sniff(bytes) == .gif else { throw malformed }
        @inline(__always)
        func colorTableSize(_ packed: UInt8) -> Int {
            packed & 0x80 == 0 ? 0 : 3 << (Int(packed & 0x07) + 1)
        }
        /// The index just past a run of data sub-blocks starting at `start`.
        func endOfSubBlocks(_ start: Int) throws -> Int {
            var index = start
            while true {
                guard index < bytes.count else { throw malformed }
                let size = Int(bytes[index])
                index += 1
                if size == 0 {
                    return index
                }
                guard size <= bytes.count - index else { throw malformed }
                index += size
            }
        }

        var index = 13 + colorTableSize(bytes[10])
        guard index <= bytes.count else { throw malformed }
        var output = Data(capacity: bytes.count)
        appendSpan(bytes, range: 0 ..< index, to: &output)

        while true {
            guard index < bytes.count else { throw malformed } // no trailer
            switch bytes[index] {
            case 0x3B: // trailer
                output.append(0x3B)
                return output
            case 0x2C: // image descriptor, optional local colour table, LZW data
                guard index + 10 <= bytes.count else { throw malformed }
                let dataStart = index + 10 + colorTableSize(bytes[index + 9]) + 1
                guard dataStart <= bytes.count else { throw malformed }
                let blockEnd = try endOfSubBlocks(dataStart)
                appendSpan(bytes, range: index ..< blockEnd, to: &output)
                index = blockEnd
            case 0x21: // extension
                guard index + 2 < bytes.count else { throw malformed }
                let label = bytes[index + 1]
                let blockEnd = try endOfSubBlocks(index + 2)
                let keep: Bool
                switch label {
                case 0xF9, 0x01: // graphic control, plain text
                    keep = true
                case 0xFF: // application: an 11-byte identifier in the first sub-block
                    keep = bytes[index + 2] == 11 && index + 14 <= bytes.count
                        && isGIFRenderingApplication(bytes, at: index + 3)
                default: // comments and anything unknown
                    keep = false
                }
                if keep {
                    appendSpan(bytes, range: index ..< blockEnd, to: &output)
                }
                index = blockEnd
            default:
                throw malformed
            }
        }
    }
}

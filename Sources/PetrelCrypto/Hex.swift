import Foundation

public enum Hex {
    private static let lowerDigits: StaticString = "0123456789abcdef"

    public static func encode(_ bytes: RawSpan) -> String {
        bytes.withUnsafeBytes { raw in
            encode(Span<UInt8>(_unsafeElements: raw.bindMemory(to: UInt8.self)))
        }
    }

    public static func encode(_ bytes: Span<UInt8>) -> String {
        let count = bytes.count
        guard count > 0 else { return "" }
        let table = lowerDigits.utf8Start
        return String(unsafeUninitializedCapacity: count * 2) { out in
            for i in 0 ..< count {
                let byte = bytes[i]
                out[i &* 2] = table[Int(byte >> 4)]
                out[i &* 2 &+ 1] = table[Int(byte & 0x0F)]
            }
            return count * 2
        }
    }

    public static func encode(_ data: some Sequence<UInt8>) -> String {
        if let result = data.withContiguousStorageIfAvailable({ encode($0.span) }) {
            return result
        }
        let table = lowerDigits.utf8Start
        var out: [UInt8] = []
        out.reserveCapacity(data.underestimatedCount * 2)
        for byte in data {
            out.append(table[Int(byte >> 4)])
            out.append(table[Int(byte & 0x0F)])
        }
        return String(decoding: out, as: UTF8.self)
    }

    public static func decode(_ utf8: Span<UInt8>) -> Data? {
        let count = utf8.count
        guard count.isMultiple(of: 2) else { return nil }
        guard count > 0 else { return Data() }
        let outCount = count / 2
        var result = Data(count: outCount)
        let ok = result.withUnsafeMutableBytes { raw -> Bool in
            var dst = MutableSpan<UInt8>(_unsafeElements: raw.bindMemory(to: UInt8.self))
            for i in 0 ..< outCount {
                guard let high = nibble(utf8[i &* 2]),
                      let low = nibble(utf8[i &* 2 &+ 1])
                else {
                    return false
                }
                dst[i] = (high << 4) | low
            }
            return true
        }
        return ok ? result : nil
    }

    public static func decode(_ string: borrowing String) -> Data? {
        if let decoded = string.utf8.withContiguousStorageIfAvailable({ decode($0.span) }) {
            return decoded
        }
        let count = string.utf8.count
        guard count.isMultiple(of: 2) else { return nil }
        guard count > 0 else { return Data() }
        var bytes = Data()
        bytes.reserveCapacity(count / 2)
        var index = string.utf8.startIndex
        while index < string.utf8.endIndex {
            let nextIndex = string.utf8.index(after: index)
            guard let high = nibble(string.utf8[index]),
                  let low = nibble(string.utf8[nextIndex])
            else {
                return nil
            }
            bytes.append((high << 4) | low)
            index = string.utf8.index(after: nextIndex)
        }
        return bytes
    }

    @inline(__always)
    private static func nibble(_ byte: UInt8) -> UInt8? {
        switch byte {
        case 48 ... 57: return byte &- 48
        case 97 ... 102: return byte &- 97 &+ 10
        case 65 ... 70: return byte &- 65 &+ 10
        default: return nil
        }
    }
}

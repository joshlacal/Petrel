import Foundation
#if canImport(Darwin)
    import Darwin
#elseif canImport(Glibc)
    import Glibc
#endif

/// Uniquely owned byte buffer for transient cryptographic secret material that
/// explicitly scrubs its memory on `deinit`.
internal struct ZeroizingSecretBuffer: ~Copyable, ~Sendable {
    private let pointer: UnsafeMutablePointer<UInt8>
    let count: Int

    init(count: Int) {
        precondition(count >= 0)
        self.count = count
        if count > 0 {
            pointer = UnsafeMutablePointer<UInt8>.allocate(capacity: count)
            pointer.initialize(repeating: 0, count: count)
        } else {
            pointer = UnsafeMutablePointer<UInt8>.allocate(capacity: 1)
            pointer.initialize(to: 0)
        }
    }

    init(copying data: borrowing Data) {
        let n = data.count
        self.init(count: n)
        if n > 0 {
            data.withUnsafeBytes { src in
                if let base = src.baseAddress {
                    UnsafeMutableRawPointer(pointer).copyMemory(from: base, byteCount: n)
                }
            }
        }
    }

    func withBytes<R, E: Error>(_ body: (Span<UInt8>) throws(E) -> R) throws(E) -> R {
        let buf = UnsafeBufferPointer(start: pointer, count: count)
        return try body(buf.span)
    }

    mutating func withMutableBytes<R, E: Error>(_ body: (inout MutableSpan<UInt8>) throws(E) -> R) throws(E) -> R {
        let buf = UnsafeMutableBufferPointer(start: pointer, count: count)
        var span = MutableSpan<UInt8>(_unsafeElements: buf)
        return try body(&span)
    }

    func copyToData() -> Data {
        Data(bytes: pointer, count: count)
    }

    deinit {
        let scrubCount = max(count, 1)
        #if canImport(Darwin)
            _ = memset_s(pointer, scrubCount, 0, scrubCount)
        #else
            for i in 0 ..< scrubCount {
                pointer[i] = 0
            }
            withExtendedLifetime(pointer) {}
        #endif
        pointer.deinitialize(count: scrubCount)
        pointer.deallocate()
    }
}

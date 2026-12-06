import Foundation
import NewCodable

// swift-serialization 0.0.1 ships no Foundation (`Data`) entry points yet; these
// mirror the shim in its own Benchmarks/JSON/NewCodable+Foundation.swift.

public extension NewJSONDecoder {
    func decode<T: JSONDecodable>(_ type: T.Type, fromData data: Data) throws(CodingError.Decoding) -> T {
        try self.decode(type, from: data.bytes)
    }
}

public extension NewJSONEncoder {
    func encodeToData(_ value: some JSONEncodable) throws(CodingError.Encoding) -> Data {
        let bytes: GrowableEncodingBytes = try self.encode(value)
        let (storage, count) = bytes.deconstruct()
        guard let pointer = storage.baseAddress else { return Data() }
        return Data(bytesNoCopy: pointer, count: count, deallocator: .custom { ptr, _ in ptr.deallocate() })
    }
}

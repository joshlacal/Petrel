import Foundation
@testable import Petrel
import PetrelCore
import Testing

/// Helpers shared by the NewCodable-vs-Foundation differential suites.
///
/// Every helper goes through the public `PetrelJSON` entry points so the
/// differential exercises the same dispatch production code takes: NewCodable
/// on OS 26+ (when the type adopts `PetrelJSONDecodable`), Foundation inside
/// `_PetrelSerializationBackendControl.withFoundationFallback`.
enum Differential {
    static func decodeNewCodable<T: Decodable>(_ type: T.Type, _ data: Data) throws -> T {
        try PetrelJSON.decode(type, from: data)
    }

    static func decodeFoundation<T: Decodable>(_ type: T.Type, _ data: Data) throws -> T {
        try _PetrelSerializationBackendControl.withFoundationFallback {
            try PetrelJSON.decode(type, from: data)
        }
    }

    static func decodeStrictNewCodable<T: Decodable>(_ type: T.Type, _ data: Data) throws -> T {
        try ATProtoDecoding.decodeStrict(type, from: data)
    }

    static func decodeStrictFoundation<T: Decodable>(_ type: T.Type, _ data: Data) throws -> T {
        try _PetrelSerializationBackendControl.withFoundationFallback {
            try ATProtoDecoding.decodeStrict(type, from: data)
        }
    }

    static func encodeNewCodable<T: Encodable>(_ value: T) throws -> Data {
        try PetrelJSON.encode(value)
    }

    static func encodeFoundation<T: Encodable>(_ value: T) throws -> Data {
        try _PetrelSerializationBackendControl.withFoundationFallback {
            try PetrelJSON.encode(value)
        }
    }

    static func lazy<R>(_ body: () throws -> R) rethrows -> R {
        try ATProtoDecoding.withUnknownDecodingMode(.lazy, body)
    }

    static func eager<R>(_ body: () throws -> R) rethrows -> R {
        try ATProtoDecoding.withUnknownDecodingMode(.eager, body)
    }

    /// Order-insensitive JSON value used to compare encodings whose key order
    /// (or number spelling) may legitimately differ between encoders.
    static func semantic(_ data: Data) throws -> NSObject {
        let object = try JSONSerialization.jsonObject(with: data, options: [.fragmentsAllowed])
        guard let ns = object as? NSObject else {
            throw CocoaError(.coderInvalidValue)
        }
        return ns
    }

    static func semanticallyEqual(_ lhs: Data, _ rhs: Data) throws -> Bool {
        try semantic(lhs).isEqual(semantic(rhs))
    }

    enum TypeKeyPlacement {
        case first
        case last
    }

    /// Re-serialises `data` so that every object emits its `$type` key first or
    /// last; all other keys keep a deterministic (sorted) order. Integers are
    /// written exactly from the source text via `JSONSerialization`'s `NSNumber`.
    static func reserialize(_ data: Data, typeKey placement: TypeKeyPlacement) throws -> Data {
        let object = try JSONSerialization.jsonObject(with: data, options: [.fragmentsAllowed])
        var out = ""
        try write(object, placement: placement, into: &out)
        return Data(out.utf8)
    }

    private static func write(_ value: Any, placement: TypeKeyPlacement, into out: inout String) throws {
        switch value {
        case let dict as [String: Any]:
            var keys = dict.keys.filter { $0 != "$type" }.sorted()
            if dict["$type"] != nil {
                switch placement {
                case .first: keys.insert("$type", at: 0)
                case .last: keys.append("$type")
                }
            }
            out += "{"
            for (i, key) in keys.enumerated() {
                if i > 0 {
                    out += ","
                }
                try writeString(key, into: &out)
                out += ":"
                // `keys` was built from `dict.keys`, so the lookup always hits.
                try write(dict[key] as Any, placement: placement, into: &out)
            }
            out += "}"
        case let array as [Any]:
            out += "["
            for (i, element) in array.enumerated() {
                if i > 0 {
                    out += ","
                }
                try write(element, placement: placement, into: &out)
            }
            out += "]"
        case let string as String:
            try writeString(string, into: &out)
        case is NSNull:
            out += "null"
        case let number as NSNumber:
            if isBoolean(number) {
                out += number.boolValue ? "true" : "false"
            } else {
                let encoded = try JSONSerialization.data(withJSONObject: number, options: [.fragmentsAllowed])
                out += String(decoding: encoded, as: UTF8.self)
            }
        default:
            throw CocoaError(.coderInvalidValue)
        }
    }

    private static func isBoolean(_ number: NSNumber) -> Bool {
        #if canImport(Darwin)
            return CFGetTypeID(number) == CFBooleanGetTypeID()
        #else
            return type(of: number) == type(of: NSNumber(value: true))
        #endif
    }

    private static func writeString(_ string: String, into out: inout String) throws {
        let encoded = try JSONSerialization.data(
            withJSONObject: string,
            options: [.fragmentsAllowed, .withoutEscapingSlashes]
        )
        out += String(decoding: encoded, as: UTF8.self)
    }
}

/// Deterministic DifferentialRNG PRNG so every "random" input in these suites is
/// reproducible from its seed.
struct DifferentialRNG: RandomNumberGenerator {
    private var state: UInt64

    init(seed: UInt64) {
        state = seed
    }

    mutating func next() -> UInt64 {
        state &+= 0x9E37_79B9_7F4A_7C15
        var z = state
        z = (z ^ (z >> 30)) &* 0xBF58_476D_1CE4_E5B9
        z = (z ^ (z >> 27)) &* 0x94D0_49BB_1331_11EB
        return z ^ (z >> 31)
    }
}

/// Runs `body` on a dedicated thread with an 8 MiB stack and returns its result.
func onLargeStack<R: Sendable>(_ body: @escaping @Sendable () throws -> R) throws -> R {
    let box = StackResultBox<R>()
    let done = DispatchSemaphore(value: 0)
    let thread = Thread {
        box.result = Result { try body() }
        done.signal()
    }
    thread.stackSize = 8 << 20
    thread.start()
    done.wait()
    guard let result = box.result else {
        throw CocoaError(.featureUnsupported)
    }
    return try result.get()
}

/// Written once by the worker thread before it signals, read after the wait.
private final class StackResultBox<R>: @unchecked Sendable {
    var result: Result<R, any Error>?
}

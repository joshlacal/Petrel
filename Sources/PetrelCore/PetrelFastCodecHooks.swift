import Foundation
import SIMDSerialization

// MARK: - Outlined Fast-Path Hooks

public extension PetrelJSON {
    @available(macOS 26, iOS 26, tvOS 26, watchOS 26, visionOS 26, *)
    @inline(never)
    @_optimize(size)
    static func _fastDecodeHook<T: JSONDecodable>(_ type: T.Type, from data: Data) throws -> T {
        do {
            return try _petrelNewJSONDecoder().decode(type, fromData: data)
        } catch {
            throw _petrelBridgeDecodingError(error)
        }
    }

    @available(macOS 26, iOS 26, tvOS 26, watchOS 26, visionOS 26, *)
    @inline(never)
    @_optimize(size)
    static func _fastEncodeHook<T: JSONEncodable>(_ value: T) throws -> Data {
        do {
            return try NewJSONEncoder().encodeToData(value)
        } catch {
            throw _petrelBridgeEncodingError(error)
        }
    }
}

public extension PetrelDAGCBOR {
    @available(macOS 26, iOS 26, tvOS 26, watchOS 26, visionOS 26, *)
    @inline(never)
    @_optimize(size)
    static func _fastDecodeHook<T: CBORDecodable>(_ type: T.Type, from bytes: RawSpan) throws -> T {
        guard !bytes.isEmpty else {
            throw DAGCBORError.decodingFailed("Cannot decode empty data")
        }
        do {
            return try NewCBORDecoder(options: .dagCBOR).decode(type, from: bytes)
        } catch {
            throw _petrelBridgeCBORDecodingError(error)
        }
    }

    @available(macOS 26, iOS 26, tvOS 26, watchOS 26, visionOS 26, *)
    @inline(never)
    @_optimize(size)
    static func _fastEncodeHook<T: CBOREncodable>(_ value: T) throws -> Data {
        do {
            return try NewCBOREncoder(options: .dagCBORRepositoryBlock).encodeToData(value)
        } catch {
            throw _petrelBridgeCBOREncodingError(error)
        }
    }
}

extension PetrelDAGCBOR {
    @available(macOS 26, iOS 26, tvOS 26, watchOS 26, visionOS 26, *)
    @usableFromInline
    @inline(never)
    @_optimize(size)
    static func _openEncode<T: PetrelCBOREncodable>(_ value: T) throws -> Data {
        try _fastEncodeHook(value)
    }
}

// MARK: - Strict Scope

package extension _PetrelNewCodableStrictScope {
    static func withoutStrict<R>(_ body: () throws -> R) rethrows -> R {
        if !isStrict {
            return try body()
        }
        return try $active.withValue(false, operation: body)
    }
}

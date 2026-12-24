import Foundation
import PetrelCore

/// Outlined `@inline(never) @_optimize(size)` Foundation decoding helpers on
/// `KeyedDecodingContainer<LexiconCodingKey>` so generated iOS 18 `init(_lexiconContainer:)`
/// replaces per-field `do/catch` landing pads, `guard` error-context builders, and
/// `_LexiconStringArray`/`_LexiconIntArray` wrappers with single calls.
public extension KeyedDecodingContainer where Key == LexiconCodingKey {
    @inline(never)
    @_optimize(size)
    private func _throwMissingRequiredNullableKey(_ key: LexiconCodingKey) throws -> Never {
        throw DecodingError.keyNotFound(
            key,
            DecodingError.Context(
                codingPath: codingPath,
                debugDescription: "Missing required property '\(key.stringValue)'"
            )
        )
    }

    @inline(never)
    @_optimize(size)
    private func _throwServerInputNull<T>(_ type: T.Type, forKey key: LexiconCodingKey) throws -> Never {
        throw DecodingError.valueNotFound(
            type,
            DecodingError.Context(
                codingPath: codingPath,
                debugDescription: "Property '\(key.stringValue)' must not be null"
            )
        )
    }

    // MARK: Primitive Arrays

    @inline(never)
    @_optimize(size)
    func decodeStringArray(forKey key: LexiconCodingKey) throws -> [String] {
        try decode(_LexiconStringArray.self, forKey: key).values
    }

    @inline(never)
    @_optimize(size)
    func decodeIntArray(forKey key: LexiconCodingKey) throws -> [Int] {
        try decode(_LexiconIntArray.self, forKey: key).values
    }

    @inline(never)
    @_optimize(size)
    func decodeOptionalStringArray(
        forKey key: LexiconCodingKey,
        rejectingNull: Bool = false
    ) throws -> [String]? {
        try decodeIfPresent(_LexiconStringArray.self, forKey: key, rejectingNull: rejectingNull)?.values
    }

    @inline(never)
    @_optimize(size)
    func decodeOptionalIntArray(
        forKey key: LexiconCodingKey,
        rejectingNull: Bool = false
    ) throws -> [Int]? {
        try decodeIfPresent(_LexiconIntArray.self, forKey: key, rejectingNull: rejectingNull)?.values
    }

    // MARK: Required Nullable (`prop.required_nullable`)

    @inline(never)
    @_optimize(size)
    func decodeRequiredNullable<T: Decodable>(
        _ type: T.Type,
        forKey key: LexiconCodingKey
    ) throws -> T? {
        guard contains(key) else {
            try _throwMissingRequiredNullableKey(key)
        }
        return try decodeIfPresent(type, forKey: key)
    }

    @inline(never)
    @_optimize(size)
    func decodeRequiredNullableStringArray(forKey key: LexiconCodingKey) throws -> [String]? {
        guard contains(key) else {
            try _throwMissingRequiredNullableKey(key)
        }
        return try decodeIfPresent(_LexiconStringArray.self, forKey: key)?.values
    }

    @inline(never)
    @_optimize(size)
    func decodeRequiredNullableIntArray(forKey key: LexiconCodingKey) throws -> [Int]? {
        guard contains(key) else {
            try _throwMissingRequiredNullableKey(key)
        }
        return try decodeIfPresent(_LexiconIntArray.self, forKey: key)?.values
    }

    // MARK: Server-Input Non-Nullable Optionals (`ctx.server_input`)

    @inline(never)
    @_optimize(size)
    func decodeServerInputOptional<T: Decodable>(
        _ type: T.Type,
        forKey key: LexiconCodingKey
    ) throws -> T? {
        guard contains(key) else { return nil }
        if try decodeNil(forKey: key) {
            try _throwServerInputNull(type, forKey: key)
        }
        return try decode(type, forKey: key)
    }

    @inline(never)
    @_optimize(size)
    func decodeServerInputOptionalStringArray(forKey key: LexiconCodingKey) throws -> [String]? {
        guard contains(key) else { return nil }
        if try decodeNil(forKey: key) {
            try _throwServerInputNull([String].self, forKey: key)
        }
        return try decode(_LexiconStringArray.self, forKey: key).values
    }

    @inline(never)
    @_optimize(size)
    func decodeServerInputOptionalIntArray(forKey key: LexiconCodingKey) throws -> [Int]? {
        guard contains(key) else { return nil }
        if try decodeNil(forKey: key) {
            try _throwServerInputNull([Int].self, forKey: key)
        }
        return try decode(_LexiconIntArray.self, forKey: key).values
    }

    @inline(never)
    @_optimize(size)
    func decodeServerInputOptionalStrictReference<T: Decodable>(
        _ type: T.Type,
        forKey key: LexiconCodingKey,
        allowedKeys: Set<String>,
        expectedTypeIdentifier: String
    ) throws -> T? {
        guard contains(key) else { return nil }
        if try decodeNil(forKey: key) {
            try _throwServerInputNull(type, forKey: key)
        }
        return try decodeStrictReference(
            type,
            forKey: key,
            allowedKeys: allowedKeys,
            expectedTypeIdentifier: expectedTypeIdentifier
        )
    }

    // MARK: Strict Reference (`prop.strict_decode`)

    @inline(never)
    @_optimize(size)
    func decodeStrictReference<T: Decodable>(
        _ type: T.Type,
        forKey key: LexiconCodingKey,
        allowedKeys: Set<String>,
        expectedTypeIdentifier: String
    ) throws -> T {
        let nestedDecoder = try superDecoder(forKey: key)
        let nestedContainer = try nestedDecoder.container(keyedBy: LexiconCodingKey.self)
        let incomingKeys = Set(nestedContainer.allKeys.map(\.stringValue))
        let discriminatorKey = LexiconCodingKey("$type")
        let unknownKeys = incomingKeys.subtracting(allowedKeys.union(["$type"]))
        guard unknownKeys.isEmpty else {
            throw DecodingError.dataCorrupted(
                DecodingError.Context(
                    codingPath: nestedDecoder.codingPath,
                    debugDescription: "Strict reference contains unknown keys: \(unknownKeys.sorted())"
                )
            )
        }
        if nestedContainer.contains(discriminatorKey) {
            let actualTypeIdentifier = try nestedContainer.decode(String.self, forKey: discriminatorKey)
            guard actualTypeIdentifier == expectedTypeIdentifier else {
                throw DecodingError.dataCorruptedError(
                    forKey: discriminatorKey,
                    in: nestedContainer,
                    debugDescription: "Strict reference discriminator mismatch"
                )
            }
        }
        return try T(from: nestedDecoder)
    }

    @inline(never)
    @_optimize(size)
    func decodeOptionalStrictReference<T: Decodable>(
        _ type: T.Type,
        forKey key: LexiconCodingKey,
        allowedKeys: Set<String>,
        expectedTypeIdentifier: String
    ) throws -> T? {
        guard contains(key), try !decodeNil(forKey: key) else {
            return nil
        }
        return try decodeStrictReference(
            type,
            forKey: key,
            allowedKeys: allowedKeys,
            expectedTypeIdentifier: expectedTypeIdentifier
        )
    }

    // MARK: Tri-State (`ATProtoNullable<Wrapped>?`)

    @inline(never)
    @_optimize(size)
    func decodeTriState<Wrapped: Decodable>(
        _: ATProtoNullable<Wrapped>.Type,
        forKey key: LexiconCodingKey
    ) throws -> ATProtoNullable<Wrapped>? {
        guard contains(key) else { return nil }
        if try decodeNil(forKey: key) {
            return .null
        }
        return try .value(decode(Wrapped.self, forKey: key))
    }
}

import Foundation
import PetrelCore

/// Lenient (`ctx.lenient`) counterparts of the outlined helpers in
/// `KeyedDecodingContainer+Lexicon.swift`: a malformed optional degrades to `nil` unless `strict`.
public extension KeyedDecodingContainer where Key == LexiconCodingKey {
    // MARK: Lenient Optionals (`ctx.lenient`)

    @inline(never)
    @_optimize(size)
    func decodeOptionalLenient<T: Decodable>(
        _ type: T.Type,
        forKey key: StaticString,
        strict: Bool,
        rejectingNull: Bool,
        malformedFields: inout Set<String>
    ) throws -> T? {
        let codingKey = LexiconCodingKey(key.description)
        do {
            return try decodeIfPresent(type, forKey: codingKey, rejectingNull: rejectingNull && strict)
        } catch {
            guard !strict else { throw error }
            _LexiconDecodeDiagnostics.optionalPropertyDegraded(key, error)
            malformedFields.insert(codingKey.stringValue)
            return nil
        }
    }

    @inline(never)
    @_optimize(size)
    func decodeOptionalLenient<T: Decodable>(
        _ type: T.Type,
        forKey key: StaticString,
        strict: Bool,
        rejectingNull: Bool
    ) throws -> T? {
        let codingKey = LexiconCodingKey(key.description)
        do {
            return try decodeIfPresent(type, forKey: codingKey, rejectingNull: rejectingNull && strict)
        } catch {
            guard !strict else { throw error }
            _LexiconDecodeDiagnostics.optionalPropertyDegraded(key, error)
            return nil
        }
    }

    @inline(never)
    @_optimize(size)
    func decodeOptionalStringArrayLenient(
        forKey key: StaticString,
        strict: Bool,
        rejectingNull: Bool,
        malformedFields: inout Set<String>
    ) throws -> [String]? {
        let codingKey = LexiconCodingKey(key.description)
        do {
            return try decodeIfPresent(
                _LexiconStringArray.self,
                forKey: codingKey,
                rejectingNull: rejectingNull && strict
            )?.values
        } catch {
            guard !strict else { throw error }
            _LexiconDecodeDiagnostics.optionalPropertyDegraded(key, error)
            malformedFields.insert(codingKey.stringValue)
            return nil
        }
    }

    @inline(never)
    @_optimize(size)
    func decodeOptionalStringArrayLenient(
        forKey key: StaticString,
        strict: Bool,
        rejectingNull: Bool
    ) throws -> [String]? {
        let codingKey = LexiconCodingKey(key.description)
        do {
            return try decodeIfPresent(
                _LexiconStringArray.self,
                forKey: codingKey,
                rejectingNull: rejectingNull && strict
            )?.values
        } catch {
            guard !strict else { throw error }
            _LexiconDecodeDiagnostics.optionalPropertyDegraded(key, error)
            return nil
        }
    }

    @inline(never)
    @_optimize(size)
    func decodeOptionalIntArrayLenient(
        forKey key: StaticString,
        strict: Bool,
        rejectingNull: Bool,
        malformedFields: inout Set<String>
    ) throws -> [Int]? {
        let codingKey = LexiconCodingKey(key.description)
        do {
            return try decodeIfPresent(
                _LexiconIntArray.self,
                forKey: codingKey,
                rejectingNull: rejectingNull && strict
            )?.values
        } catch {
            guard !strict else { throw error }
            _LexiconDecodeDiagnostics.optionalPropertyDegraded(key, error)
            malformedFields.insert(codingKey.stringValue)
            return nil
        }
    }

    @inline(never)
    @_optimize(size)
    func decodeOptionalIntArrayLenient(
        forKey key: StaticString,
        strict: Bool,
        rejectingNull: Bool
    ) throws -> [Int]? {
        let codingKey = LexiconCodingKey(key.description)
        do {
            return try decodeIfPresent(
                _LexiconIntArray.self,
                forKey: codingKey,
                rejectingNull: rejectingNull && strict
            )?.values
        } catch {
            guard !strict else { throw error }
            _LexiconDecodeDiagnostics.optionalPropertyDegraded(key, error)
            return nil
        }
    }

    @inline(never)
    @_optimize(size)
    func decodeOptionalTriStateLenient<Wrapped: Decodable>(
        _ type: ATProtoNullable<Wrapped>.Type,
        forKey key: StaticString,
        strict: Bool,
        malformedFields: inout Set<String>
    ) throws -> ATProtoNullable<Wrapped>? {
        let codingKey = LexiconCodingKey(key.description)
        do {
            return try decodeTriState(type, forKey: codingKey)
        } catch {
            guard !strict else { throw error }
            _LexiconDecodeDiagnostics.optionalPropertyDegraded(key, error)
            malformedFields.insert(codingKey.stringValue)
            return nil
        }
    }

    @inline(never)
    @_optimize(size)
    func decodeOptionalTriStateLenient<Wrapped: Decodable>(
        _ type: ATProtoNullable<Wrapped>.Type,
        forKey key: StaticString,
        strict: Bool
    ) throws -> ATProtoNullable<Wrapped>? {
        let codingKey = LexiconCodingKey(key.description)
        do {
            return try decodeTriState(type, forKey: codingKey)
        } catch {
            guard !strict else { throw error }
            _LexiconDecodeDiagnostics.optionalPropertyDegraded(key, error)
            return nil
        }
    }
}

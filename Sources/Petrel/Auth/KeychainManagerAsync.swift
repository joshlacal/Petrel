//
//  KeychainManagerAsync.swift
//  Petrel
//
//  Async wrappers for KeychainManager that offload blocking Security framework calls.
//

import Crypto
import Foundation

extension KeychainManager {
    // MARK: - Async Wrappers for CLI/Actor Safety

    /// Async wrapper for retrieve that offloads the blocking Security framework call to a background thread.
    /// This prevents blocking actor executors when called from within actors.
    static func retrieveAsync(
        key: String,
        namespace: String,
        accessGroup: String? = nil,
        bypassCache: Bool = false
    ) async throws -> Data {
        try await retrieveAsyncWithCacheVersion(
            key: key,
            namespace: namespace,
            accessGroup: accessGroup,
            bypassCache: bypassCache
        ).data
    }

    static func retrieveAsyncWithCacheVersion(
        key: String,
        namespace: String,
        accessGroup: String? = nil,
        bypassCache: Bool = false
    ) async throws -> (data: Data, cacheVersion: CacheVersion?) {
        if !bypassCache {
            let cKey = cacheKey(key: key, namespace: namespace, accessGroup: accessGroup)
            switch lookupCache(cKey: cKey, key: key, bypassCache: false) {
            case let .hit(cachedData, version):
                LogManager.logDebug("KeychainManager - Retrieved item from cache for key \(cKey).")
                return (cachedData, version)
            case .negativeHit:
                LogManager.logDebug("KeychainManager - Negative cache hit for key \(cKey).")
                throw KeychainError.itemRetrievalError(status: itemNotFoundStatus)
            case .miss:
                break
            }
        }
        return try await withCheckedThrowingContinuation { continuation in
            DispatchQueue.global(qos: .userInitiated).async {
                do {
                    let result = try retrieveWithCacheVersion(
                        key: key, namespace: namespace, accessGroup: accessGroup, bypassCache: bypassCache
                    )
                    continuation.resume(returning: result)
                } catch {
                    continuation.resume(throwing: error)
                }
            }
        }
    }

    /// Async wrapper for store that offloads the blocking Security framework call to a background thread.
    static func storeAsync(
        key: String,
        value: Data,
        namespace: String,
        accessGroup: String? = nil
    ) async throws {
        try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, Error>) in
            DispatchQueue.global(qos: .userInitiated).async {
                do {
                    try store(key: key, value: value, namespace: namespace, accessGroup: accessGroup)
                    continuation.resume()
                } catch {
                    continuation.resume(throwing: error)
                }
            }
        }
    }

    /// Async wrapper for delete that offloads the blocking Security framework call to a background thread.
    static func deleteAsync(
        key: String,
        namespace: String,
        accessGroup: String? = nil
    ) async throws {
        try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, Error>) in
            DispatchQueue.global(qos: .userInitiated).async {
                do {
                    try delete(key: key, namespace: namespace, accessGroup: accessGroup)
                    continuation.resume()
                } catch {
                    continuation.resume(throwing: error)
                }
            }
        }
    }

    /// Async wrapper that moves only a serialized key representation across the
    /// continuation boundary.
    static func retrieveDPoPKeyRepresentationAsync(
        keyTag: String,
        accessGroup: String? = nil
    ) async throws -> Data {
        try await withCheckedThrowingContinuation { continuation in
            DispatchQueue.global(qos: .userInitiated).async {
                do {
                    let representation = try retrieveDPoPKeyRepresentation(
                        keyTag: keyTag,
                        accessGroup: accessGroup
                    )
                    continuation.resume(returning: representation)
                } catch {
                    continuation.resume(throwing: error)
                }
            }
        }
    }

    /// Async wrapper that reconstructs key material inside the storage closure.
    static func storeDPoPKeyRepresentationAsync(
        _ representation: Data,
        keyTag: String,
        accessGroup: String? = nil
    ) async throws {
        try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, Error>) in
            DispatchQueue.global(qos: .userInitiated).async {
                do {
                    let isolatedKey = try P256.Signing.PrivateKey(x963Representation: representation)
                    try storeDPoPKeyRepresentation(
                        isolatedKey.x963Representation,
                        keyTag: keyTag,
                        accessGroup: accessGroup
                    )
                    continuation.resume()
                } catch {
                    continuation.resume(throwing: error)
                }
            }
        }
    }

    /// Async wrapper for deleteDPoPKey that offloads the blocking Security framework call to a background thread.
    static func deleteDPoPKeyAsync(
        keyTag: String,
        accessGroup: String? = nil
    ) async throws {
        try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, Error>) in
            DispatchQueue.global(qos: .userInitiated).async {
                do {
                    try deleteDPoPKey(keyTag: keyTag, accessGroup: accessGroup)
                    continuation.resume()
                } catch {
                    continuation.resume(throwing: error)
                }
            }
        }
    }
}

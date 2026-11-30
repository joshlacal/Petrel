package blue.catbird.petrel.auth.service

import blue.catbird.petrel.core.crypto.ATProtoCrypto
import kotlinx.coroutines.CompletableDeferred
import kotlinx.coroutines.sync.Mutex
import kotlinx.coroutines.sync.withLock

/**
 * Looks up the public signing key an AT Protocol service-auth JWT must be signed with.
 *
 * Designed as a clean, minimal interface so `IdentityResolver` (or any DID-document source)
 * plugs in directly without cross-package coupling.
 */
interface ServiceAuthKeyResolver {
    suspend fun signingKey(did: String, forceRefresh: Boolean = false): ATProtoCrypto.PublicKey

    suspend fun signingKeyForId(
        did: String,
        keyId: String,
        forceRefresh: Boolean = false,
    ): ATProtoCrypto.PublicKey {
        if (keyId != ServiceJwt.DEFAULT_KEY_ID) {
            throw ServiceAuthException.KeyNotAccepted(keyId)
        }
        return signingKey(did, forceRefresh)
    }
}

/**
 * Fixed table of signing keys for tests, allow-listed callers, or pinned keys.
 */
class StaticServiceAuthKeyResolver private constructor(
    private val keysByDidAndId: Map<String, Map<String, ATProtoCrypto.PublicKey>>,
    @Suppress("UNUSED_PARAMETER") marker: Unit,
) : ServiceAuthKeyResolver {

    constructor(keys: Map<String, ATProtoCrypto.PublicKey>) : this(
        keys.mapValues { (_, pub) -> mapOf(ServiceJwt.DEFAULT_KEY_ID to pub) },
        Unit,
    )

    override suspend fun signingKey(did: String, forceRefresh: Boolean): ATProtoCrypto.PublicKey =
        signingKeyForId(did, ServiceJwt.DEFAULT_KEY_ID, forceRefresh)

    override suspend fun signingKeyForId(
        did: String,
        keyId: String,
        forceRefresh: Boolean,
    ): ATProtoCrypto.PublicKey =
        keysByDidAndId[did]?.get(keyId)
            ?: throw ServiceAuthException.KeyResolutionFailed(did, keyId, "no key on record")

    companion object {
        fun fromKeysById(keys: Map<String, Map<String, ATProtoCrypto.PublicKey>>): StaticServiceAuthKeyResolver =
            StaticServiceAuthKeyResolver(keys.mapValues { it.value.toMap() }, Unit)
    }
}

/**
 * Resolver backed by a suspend lambda `(did, keyId, forceRefresh) -> PublicKey`.
 */
class ClosureServiceAuthKeyResolver(
    private val resolve: suspend (did: String, keyId: String, forceRefresh: Boolean) -> ATProtoCrypto.PublicKey,
) : ServiceAuthKeyResolver {
    override suspend fun signingKey(did: String, forceRefresh: Boolean): ATProtoCrypto.PublicKey =
        signingKeyForId(did, ServiceJwt.DEFAULT_KEY_ID, forceRefresh)

    override suspend fun signingKeyForId(
        did: String,
        keyId: String,
        forceRefresh: Boolean,
    ): ATProtoCrypto.PublicKey = resolve(did, keyId, forceRefresh)
}

/**
 * Caches another [ServiceAuthKeyResolver]'s answers with O(1) LRU eviction, coalesces concurrent
 * in-flight lookups, and rate-limits forced refreshes against DID resolution amplification.
 */
class CachingServiceAuthKeyResolver(
    private val upstream: ServiceAuthKeyResolver,
    val timeToLiveMillis: Long = 15L * 60L * 1000L,
    val minimumRefreshIntervalMillis: Long = 30L * 1000L,
    val capacity: Int = 10_000,
    private val clockMillis: () -> Long = { System.currentTimeMillis() },
) : ServiceAuthKeyResolver {

    private data class CacheKey(val did: String, val keyId: String)
    private data class FetchKey(val cacheKey: CacheKey, val refresh: Boolean)
    private data class CacheEntry(
        val key: ATProtoCrypto.PublicKey,
        val fetchedAtMillis: Long,
        val wasRefreshed: Boolean,
    )

    private val maxEntries = capacity.coerceAtLeast(1)
    private val mutex = Mutex()
    private val entries = object : LinkedHashMap<CacheKey, CacheEntry>(16, 0.75f, true) {
        override fun removeEldestEntry(eldest: MutableMap.MutableEntry<CacheKey, CacheEntry>?): Boolean =
            size > maxEntries
    }
    private val inFlight = HashMap<FetchKey, CompletableDeferred<ATProtoCrypto.PublicKey>>()

    private sealed class Plan {
        data class Cached(val key: ATProtoCrypto.PublicKey) : Plan()
        data class Join(val deferred: CompletableDeferred<ATProtoCrypto.PublicKey>) : Plan()
        data class Drive(
            val fetchKey: FetchKey,
            val deferred: CompletableDeferred<ATProtoCrypto.PublicKey>,
        ) : Plan()
    }

    suspend fun removeAll() {
        mutex.withLock {
            entries.clear()
        }
    }

    override suspend fun signingKey(did: String, forceRefresh: Boolean): ATProtoCrypto.PublicKey =
        signingKeyForId(did, ServiceJwt.DEFAULT_KEY_ID, forceRefresh)

    override suspend fun signingKeyForId(
        did: String,
        keyId: String,
        forceRefresh: Boolean,
    ): ATProtoCrypto.PublicKey {
        val cacheKey = CacheKey(did, keyId)
        val requestedAt = clockMillis()

        val plan = mutex.withLock {
            val existing = entries[cacheKey]
            if (existing != null && requestedAt >= existing.fetchedAtMillis) {
                val age = requestedAt - existing.fetchedAtMillis
                val fresh = age < timeToLiveMillis
                val recentlyFetched = age < minimumRefreshIntervalMillis
                if ((fresh && !forceRefresh) || (recentlyFetched && (!forceRefresh || existing.wasRefreshed))) {
                    return@withLock Plan.Cached(existing.key)
                }
            }

            val refreshingKey = FetchKey(cacheKey, refresh = true)
            val ordinaryKey = FetchKey(cacheKey, refresh = false)
            val pending = inFlight[refreshingKey] ?: if (!forceRefresh) inFlight[ordinaryKey] else null
            if (pending != null) {
                return@withLock Plan.Join(pending)
            }

            val refresh = forceRefresh || entries.containsKey(cacheKey)
            val fk = FetchKey(cacheKey, refresh)
            val deferred = CompletableDeferred<ATProtoCrypto.PublicKey>()
            inFlight[fk] = deferred
            Plan.Drive(fk, deferred)
        }

        return when (plan) {
            is Plan.Cached -> plan.key
            is Plan.Join -> plan.deferred.await()
            is Plan.Drive -> {
                try {
                    val fetched = upstream.signingKeyForId(did, keyId, plan.fetchKey.refresh)
                    val stored = mutex.withLock {
                        val newer = entries[cacheKey]
                        if (!plan.fetchKey.refresh &&
                            newer != null &&
                            newer.wasRefreshed &&
                            newer.fetchedAtMillis >= requestedAt
                        ) {
                            newer.key
                        } else {
                            entries[cacheKey] = CacheEntry(
                                key = fetched,
                                fetchedAtMillis = clockMillis(),
                                wasRefreshed = plan.fetchKey.refresh,
                            )
                            fetched
                        }
                    }
                    plan.deferred.complete(stored)
                    stored
                } catch (t: Throwable) {
                    plan.deferred.completeExceptionally(t)
                    throw t
                } finally {
                    mutex.withLock {
                        if (inFlight[plan.fetchKey] === plan.deferred) {
                            inFlight.remove(plan.fetchKey)
                        }
                    }
                }
            }
        }
    }
}

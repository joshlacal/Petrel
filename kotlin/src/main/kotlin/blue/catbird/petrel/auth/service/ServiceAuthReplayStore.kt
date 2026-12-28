@file:OptIn(blue.catbird.petrel.network.InternalPetrelApi::class)

package blue.catbird.petrel.auth.service

import blue.catbird.petrel.network.SsrfHostPolicy
import java.util.PriorityQueue
import kotlinx.coroutines.sync.Mutex
import kotlinx.coroutines.sync.withLock

/**
 * Thrown when an [InMemoryServiceAuthReplayStore] reaches its configured capacity of unexpired entries.
 */
data class ReplayStoreCapacityExceededException(
    val capacity: Int,
) : Exception("replay store is full ($capacity unexpired tokens)")

/**
 * Remembers which service-auth tokens have been used so each `(issuer, jti)` nonce is accepted at most once.
 */
interface ServiceAuthReplayStore {
    /**
     * Atomically records `(issuer, nonce)` until [expiresAtEpochMillis].
     * Returns `true` if this is the first use and [expiresAtEpochMillis] is strictly in the future,
     * or `false` if already recorded or already expired under the store's clock.
     */
    suspend fun claim(nonce: String, issuer: String, expiresAtEpochMillis: Long): Boolean
}

/**
 * Process-local [ServiceAuthReplayStore] with bounded global, per-issuer, and `did:web` parent-zone
 * capacity limits and `O(k log N)` min-heap expiry eviction. Fails closed on overflow or clock skew.
 */
class InMemoryServiceAuthReplayStore(
    val capacity: Int = DEFAULT_CAPACITY,
    val perIssuerCapacity: Int? = DEFAULT_PER_ISSUER_CAPACITY,
    val perParentZoneCapacity: Int? = DEFAULT_PER_PARENT_ZONE_CAPACITY,
    private val clockMillis: () -> Long = { System.currentTimeMillis() },
) : ServiceAuthReplayStore {

    private data class ExpiryEntry(
        val expiresAtMillis: Long,
        val issuer: String,
        val nonce: String,
    ) : Comparable<ExpiryEntry> {
        override fun compareTo(other: ExpiryEntry): Int =
            expiresAtMillis.compareTo(other.expiresAtMillis)
    }

    private val effectiveCapacity = capacity.coerceAtLeast(1)
    private val effectivePerIssuerCapacity = perIssuerCapacity?.coerceAtLeast(1)
    private val effectivePerParentZoneCapacity = perParentZoneCapacity?.coerceAtLeast(1)

    private val mutex = Mutex()
    private val byIssuer = HashMap<String, HashMap<String, Long>>()
    private val byParentZone = HashMap<String, Int>()
    private val expirations = PriorityQueue<ExpiryEntry>()
    private var total: Int = 0

    suspend fun count(): Int = mutex.withLock { total }

    fun withPerIssuerCapacity(limit: Int): InMemoryServiceAuthReplayStore {
        val coerced = limit.coerceAtLeast(1)
        val zone = if (effectivePerParentZoneCapacity != null && effectivePerParentZoneCapacity < coerced) {
            coerced
        } else {
            effectivePerParentZoneCapacity
        }
        return InMemoryServiceAuthReplayStore(
            capacity = effectiveCapacity,
            perIssuerCapacity = coerced,
            perParentZoneCapacity = zone,
            clockMillis = clockMillis,
        )
    }

    fun withoutPerIssuerCapacity(): InMemoryServiceAuthReplayStore =
        InMemoryServiceAuthReplayStore(
            capacity = effectiveCapacity,
            perIssuerCapacity = null,
            perParentZoneCapacity = null,
            clockMillis = clockMillis,
        )

    fun withPerParentZoneCapacity(limit: Int?): InMemoryServiceAuthReplayStore =
        InMemoryServiceAuthReplayStore(
            capacity = effectiveCapacity,
            perIssuerCapacity = effectivePerIssuerCapacity,
            perParentZoneCapacity = limit?.coerceAtLeast(1),
            clockMillis = clockMillis,
        )

    override suspend fun claim(nonce: String, issuer: String, expiresAtEpochMillis: Long): Boolean =
        mutex.withLock {
            val now = clockMillis()
            evictExpiredLocked(now)

            val recordedUntil = byIssuer[issuer]?.get(nonce)
            if (recordedUntil != null && recordedUntil > now) {
                return@withLock false
            }
            if (expiresAtEpochMillis <= now) {
                // Fail closed: never accept without recording if store clock is ahead of caller clock.
                return@withLock false
            }

            val issuerCount = byIssuer[issuer]?.size ?: 0
            if (effectivePerIssuerCapacity != null && issuerCount >= effectivePerIssuerCapacity) {
                throw ReplayStoreCapacityExceededException(effectivePerIssuerCapacity)
            }

            val parentZone = didWebParentZone(issuer)
            if (effectivePerParentZoneCapacity != null && parentZone != null) {
                val zoneCount = byParentZone[parentZone] ?: 0
                if (zoneCount >= effectivePerParentZoneCapacity) {
                    throw ReplayStoreCapacityExceededException(effectivePerParentZoneCapacity)
                }
            }

            if (total >= effectiveCapacity) {
                throw ReplayStoreCapacityExceededException(effectiveCapacity)
            }

            val issuerMap = byIssuer.getOrPut(issuer) { HashMap() }
            val previous = issuerMap.put(nonce, expiresAtEpochMillis)
            if (previous == null) {
                total++
                if (parentZone != null) {
                    byParentZone[parentZone] = (byParentZone[parentZone] ?: 0) + 1
                }
            }
            expirations.add(ExpiryEntry(expiresAtEpochMillis, issuer, nonce))
            true
        }

    private fun evictExpiredLocked(now: Long) {
        while (true) {
            val head = expirations.peek() ?: break
            if (head.expiresAtMillis > now) break
            expirations.poll()

            var removed = false
            val nonces = byIssuer[head.issuer]
            if (nonces != null) {
                val currentExp = nonces[head.nonce]
                if (currentExp != null && currentExp == head.expiresAtMillis && currentExp <= now) {
                    nonces.remove(head.nonce)
                    removed = true
                }
                if (nonces.isEmpty()) {
                    byIssuer.remove(head.issuer)
                }
            }
            if (removed) {
                if (total > 0) total--
                val zone = didWebParentZone(head.issuer)
                if (zone != null) {
                    val c = (byParentZone[zone] ?: 0) - 1
                    if (c <= 0) byParentZone.remove(zone) else byParentZone[zone] = c
                }
            }
        }
    }

    companion object {
        const val DEFAULT_CAPACITY: Int = 100_000
        const val DEFAULT_PER_ISSUER_CAPACITY: Int = 1_000
        const val DEFAULT_PER_PARENT_ZONE_CAPACITY: Int = 5_000

        private val MULTI_TENANT_HOSTING_SUFFIXES = listOf(
            "github.io",
            "gitlab.io",
            "pages.dev",
            "workers.dev",
            "vercel.app",
            "netlify.app",
            "web.app",
            "firebaseapp.com",
            "herokuapp.com",
            "fly.dev",
            "onrender.com",
            "glitch.me",
            "deno.dev",
            "azurewebsites.net",
            "cloudfront.net",
            "amazonaws.com",
        )

        private val GENERIC_CCTLD_SECOND_LEVELS = setOf("co", "com", "org", "net", "ac", "gov", "edu")

        internal fun didWebParentZone(issuer: String): String? {
            if (!issuer.startsWith("did:web:")) return null
            val rawRest = issuer.substring("did:web:".length)
                .substringBefore('#')
                .substringBefore('?')
            val decoded = decodeDidWebAuthority(rawRest).lowercase()

            if (decoded.startsWith('[')) {
                val inner = decoded.substring(1).substringBefore(']')
                return if (inner.isNotEmpty()) "[$inner]" else null
            }
            if (SsrfHostPolicy.parseIpv6Literal(decoded) != null) {
                return decoded
            }
            if (decoded.count { it == ':' } >= 2) {
                val head = decoded.substringBeforeLast(':')
                if (SsrfHostPolicy.parseIpv6Literal(head) != null) {
                    return head
                }
            }

            val host = decoded.substringBefore(':').trimEnd('.')
            if (host.isEmpty()) return null
            if (SsrfHostPolicy.parseIpv4Literal(host) != null || SsrfHostPolicy.parseIpv6Literal(host) != null) {
                return host
            }

            for (suffix in MULTI_TENANT_HOSTING_SUFFIXES) {
                if (host == suffix) return host
                if (host.endsWith(".$suffix")) {
                    val prefix = host.removeSuffix(".$suffix")
                    val tenant = prefix.substringAfterLast('.')
                    return "$tenant.$suffix"
                }
            }

            val labels = host.split('.').asReversed()
            val take = if (labels.size >= 3 &&
                labels[0].length == 2 &&
                (labels[1] in GENERIC_CCTLD_SECOND_LEVELS || labels[1].length <= 3)
            ) {
                3
            } else {
                2
            }
            return labels.take(take).asReversed().joinToString(".")
        }

        private fun decodeDidWebAuthority(raw: String): String {
            val sb = StringBuilder(raw.length)
            var i = 0
            while (i < raw.length) {
                if (raw[i] == '%' && i + 2 < raw.length) {
                    val esc = raw.substring(i + 1, i + 3).uppercase()
                    when (esc) {
                        "3A" -> {
                            sb.append(':')
                            i += 3
                            continue
                        }
                        "5B" -> {
                            sb.append('[')
                            i += 3
                            continue
                        }
                        "5D" -> {
                            sb.append(']')
                            i += 3
                            continue
                        }
                    }
                }
                sb.append(raw[i])
                i++
            }
            return sb.toString()
        }
    }
}

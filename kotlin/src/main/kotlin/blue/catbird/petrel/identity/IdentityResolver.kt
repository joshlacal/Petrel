package blue.catbird.petrel.identity

import blue.catbird.petrel.core.crypto.ATProtoCrypto
import blue.catbird.petrel.core.types.DID
import blue.catbird.petrel.core.types.Handle
import kotlin.coroutines.cancellation.CancellationException

data class IdentityCachePolicy(
    val maxEntries: Int = 1_024,
    val positiveTtlMillis: Long = 5 * 60 * 1_000L,
    val staleMaxAgeMillis: Long = 60 * 60 * 1_000L,
    val negativeTtlMillis: Long = 30 * 1_000L,
) {
    init {
        require(maxEntries >= 1) { "maxEntries must be >= 1" }
        require(positiveTtlMillis >= 0L && staleMaxAgeMillis >= positiveTtlMillis && negativeTtlMillis >= 0L) {
            "Invalid TTL configuration"
        }
    }
}

sealed class HandleVerification {
    data object Verified : HandleVerification()
    data object NoHandleClaimed : HandleVerification()
    data class ResolvesToDifferentDid(val did: DID) : HandleVerification()
    data object DoesNotResolve : HandleVerification()
    data object LookupFailed : HandleVerification()
}

data class ResolvedIdentity(
    val did: DID,
    val handle: Handle,
    val verification: HandleVerification,
    val document: DidDocument,
) {
    val isHandleVerified: Boolean
        get() = verification == HandleVerification.Verified

    fun claimedHandle(): Handle? = document.claimedHandle()

    fun pdsEndpointOrNull(allowDevelopmentHosts: Boolean = false): String? =
        document.pdsEndpointOrNull(allowDevelopmentHosts)

    fun signingKey(): ATProtoCrypto.PublicKey = document.atprotoSigningKey()
}

/**
 * Thread-safe bounded LRU + TTL cache for DID documents, handle mappings, and negative lookups.
 */
class BoundedTtlIdentityCache(
    val policy: IdentityCachePolicy = IdentityCachePolicy(),
) {
    internal data class TimedEntry<V>(
        val value: V,
        val storedAtMillis: Long,
    )

    private val lock = Any()
    private val documents = createLruMap<String, TimedEntry<DidDocument>>(policy.maxEntries)
    private val negativeDocuments = createLruMap<String, TimedEntry<IdentityException>>(policy.maxEntries)
    private val handles = createLruMap<String, TimedEntry<DID>>(policy.maxEntries)
    private val negativeHandles = createLruMap<String, TimedEntry<IdentityException>>(policy.maxEntries)

    internal fun getFreshDocument(did: String, nowMillis: Long): DidDocument? = synchronized(lock) {
        val entry = documents[did] ?: return null
        if (nowMillis - entry.storedAtMillis <= policy.positiveTtlMillis) entry.value else null
    }

    internal fun getStaleDocument(did: String, nowMillis: Long): DidDocument? = synchronized(lock) {
        val entry = documents[did] ?: return null
        if (nowMillis - entry.storedAtMillis <= policy.staleMaxAgeMillis) entry.value else null
    }

    internal fun getNegativeDocument(did: String, nowMillis: Long): IdentityException? = synchronized(lock) {
        if (policy.negativeTtlMillis <= 0L) return null
        val entry = negativeDocuments[did] ?: return null
        if (nowMillis - entry.storedAtMillis <= policy.negativeTtlMillis) entry.value else {
            negativeDocuments.remove(did)
            null
        }
    }

    internal fun putDocument(doc: DidDocument, nowMillis: Long) = synchronized(lock) {
        negativeDocuments.remove(doc.id.value)
        documents[doc.id.value] = TimedEntry(doc, nowMillis)
    }

    internal fun putNegativeDocument(did: String, error: IdentityException, nowMillis: Long) = synchronized(lock) {
        documents.remove(did)
        if (policy.negativeTtlMillis > 0L) {
            negativeDocuments[did] = TimedEntry(error, nowMillis)
        }
    }

    internal fun getFreshHandle(normalizedHandle: String, nowMillis: Long): DID? = synchronized(lock) {
        val entry = handles[normalizedHandle] ?: return null
        if (nowMillis - entry.storedAtMillis <= policy.positiveTtlMillis) entry.value else null
    }

    internal fun getStaleHandle(normalizedHandle: String, nowMillis: Long): DID? = synchronized(lock) {
        val entry = handles[normalizedHandle] ?: return null
        if (nowMillis - entry.storedAtMillis <= policy.staleMaxAgeMillis) entry.value else null
    }

    internal fun getNegativeHandle(normalizedHandle: String, nowMillis: Long): IdentityException? = synchronized(lock) {
        if (policy.negativeTtlMillis <= 0L) return null
        val entry = negativeHandles[normalizedHandle] ?: return null
        if (nowMillis - entry.storedAtMillis <= policy.negativeTtlMillis) entry.value else {
            negativeHandles.remove(normalizedHandle)
            null
        }
    }

    internal fun putHandle(normalizedHandle: String, did: DID, nowMillis: Long) = synchronized(lock) {
        negativeHandles.remove(normalizedHandle)
        handles[normalizedHandle] = TimedEntry(did, nowMillis)
    }

    internal fun putNegativeHandle(normalizedHandle: String, error: IdentityException, nowMillis: Long) = synchronized(lock) {
        handles.remove(normalizedHandle)
        if (policy.negativeTtlMillis > 0L) {
            negativeHandles[normalizedHandle] = TimedEntry(error, nowMillis)
        }
    }

    fun removeDid(did: String): Unit = synchronized(lock) {
        documents.remove(did)
        negativeDocuments.remove(did)
    }

    fun removeHandle(normalizedHandle: String): Unit = synchronized(lock) {
        handles.remove(normalizedHandle)
        negativeHandles.remove(normalizedHandle)
    }

    fun clear() = synchronized(lock) {
        documents.clear()
        negativeDocuments.clear()
        handles.clear()
        negativeHandles.clear()
    }

    companion object {
        private fun <K, V> createLruMap(maxCapacity: Int): LinkedHashMap<K, V> =
            object : LinkedHashMap<K, V>(minOf(maxCapacity, 64), 0.75f, true) {
                override fun removeEldestEntry(eldest: MutableMap.MutableEntry<K, V>?): Boolean =
                    size > maxCapacity
            }
    }
}

/**
 * Bidirectional AT Protocol identity resolver combining [HandleResolver], [DidResolver],
 * and [BoundedTtlIdentityCache].
 *
 * Guarantees:
 * - Forward `handle -> DID` resolution verifies that the resolved DID document's `alsoKnownAs`
 *   claims `at://<handle>` (case-insensitively normalized), evicting any unverified candidate
 *   from cache before throwing [IdentityException.HandleNotClaimedByDid].
 * - Reverse `DID -> handle` resolution forward-resolves the claimed handle; on mismatch or
 *   failure, degrades `handle` to `handle.invalid` without blocking `#atproto_pds` or `#atproto` key resolution.
 * - Transient reverse handle lookup faults (HTTP 5xx/429/network) are never cached as definitive,
 *   while definitive mismatches (`victim456`, `404`) are cached within [BoundedTtlIdentityCache].
 */
class IdentityResolver(
    val didResolver: DidResolver = DidResolver(),
    val handleResolver: HandleResolver = HandleResolver(),
    val cache: BoundedTtlIdentityCache = BoundedTtlIdentityCache(),
    private val clockMillis: () -> Long = System::currentTimeMillis,
) {
    val allowDevelopmentHosts: Boolean
        get() = didResolver.allowDevelopmentHosts || handleResolver.allowDevelopmentHosts

    /**
     * Resolves [handle] to a bidirectionally verified [DID].
     */
    suspend fun resolveHandle(handle: String, forceRefresh: Boolean = false): DID {
        val parsed = try {
            Handle.parse(handle)
        } catch (_: IllegalArgumentException) {
            throw IdentityException.InvalidHandleSyntax(handle)
        }
        return resolveHandle(parsed, forceRefresh)
    }

    /**
     * Resolves [handle] to a bidirectionally verified [DID].
     */
    suspend fun resolveHandle(handle: Handle, forceRefresh: Boolean = false): DID {
        HandleResolver.validateHandlePolicy(handle, allowDevelopmentHosts)
        val candidateDid = lookupHandleCandidate(handle, forceRefresh)
        val doc = resolveDid(candidateDid, forceRefresh)
        val claimed = doc.claimedHandle()
        if (claimed == null || claimed.normalized != handle.normalized) {
            cache.removeHandle(handle.normalized)
            throw IdentityException.HandleNotClaimedByDid(handle, candidateDid)
        }
        return candidateDid
    }

    /**
     * Alias matching Swift `DIDResolutionService.resolveHandleToDID`.
     */
    suspend fun resolveHandleToDid(handle: String, forceRefresh: Boolean = false): DID =
        resolveHandle(handle, forceRefresh)

    /**
     * Resolves [did] to its validated [DidDocument].
     */
    suspend fun resolveDid(did: String, forceRefresh: Boolean = false): DidDocument {
        val validated = DidResolver.validateStrictAtprotoDid(did, allowDevelopmentHosts)
        return resolveDid(validated, forceRefresh)
    }

    /**
     * Resolves [did] to its validated [DidDocument].
     */
    suspend fun resolveDid(did: DID, forceRefresh: Boolean = false): DidDocument {
        val validated = DidResolver.validateStrictAtprotoDid(did.value, allowDevelopmentHosts)
        val key = validated.value
        val now = clockMillis()

        if (!forceRefresh) {
            cache.getFreshDocument(key, now)?.let { return it }
            cache.getNegativeDocument(key, now)?.let { throw it }
        }

        return try {
            val doc = didResolver.resolve(validated)
            cache.putDocument(doc, clockMillis())
            doc
        } catch (e: CancellationException) {
            throw e
        } catch (e: IdentityException) {
            if (e.isDefinitive) {
                cache.putNegativeDocument(key, e, clockMillis())
            } else if (!forceRefresh) {
                cache.getStaleDocument(key, clockMillis())?.let { return it }
            }
            throw e
        }
    }

    /**
     * Resolves either a DID (`did:...`) or a handle into a [ResolvedIdentity].
     */
    suspend fun resolveIdentity(identifier: String, forceRefresh: Boolean = false): ResolvedIdentity {
        if (identifier.startsWith("did:")) {
            val did = DidResolver.validateStrictAtprotoDid(identifier, allowDevelopmentHosts)
            return resolveIdentity(did, forceRefresh)
        }
        val handle = try {
            Handle.parse(identifier)
        } catch (_: IllegalArgumentException) {
            throw IdentityException.InvalidHandleSyntax(identifier)
        }
        HandleResolver.validateHandlePolicy(handle, allowDevelopmentHosts)
        val did = lookupHandleCandidate(handle, forceRefresh)
        val doc = resolveDid(did, forceRefresh)
        val claimed = doc.claimedHandle()
        if (claimed == null || claimed.normalized != handle.normalized) {
            cache.removeHandle(handle.normalized)
            throw IdentityException.HandleNotClaimedByDid(handle, did)
        }
        return ResolvedIdentity(
            did = did,
            handle = claimed,
            verification = HandleVerification.Verified,
            document = doc,
        )
    }

    /**
     * Resolves [did] and bidirectionally checks its claimed handle, degrading to `handle.invalid`
     * on mismatch or lookup failure without failing the DID resolution itself.
     */
    suspend fun resolveIdentity(did: DID, forceRefresh: Boolean = false): ResolvedIdentity {
        val doc = resolveDid(did, forceRefresh)
        val claimed = doc.claimedHandle()
        if (claimed == null) {
            return ResolvedIdentity(
                did = did,
                handle = INVALID_HANDLE,
                verification = HandleVerification.NoHandleClaimed,
                document = doc,
            )
        }

        val policyCheck = runCatching { HandleResolver.validateHandlePolicy(claimed, allowDevelopmentHosts) }
        if (policyCheck.isFailure) {
            return ResolvedIdentity(
                did = did,
                handle = INVALID_HANDLE,
                verification = HandleVerification.DoesNotResolve,
                document = doc,
            )
        }

        val (verifiedHandle, verification) = try {
            val candidate = lookupHandleCandidate(claimed, forceRefresh)
            if (candidate == did) {
                claimed to HandleVerification.Verified
            } else {
                INVALID_HANDLE to HandleVerification.ResolvesToDifferentDid(candidate)
            }
        } catch (e: CancellationException) {
            throw e
        } catch (e: IdentityException) {
            if (e.isDefinitive) {
                INVALID_HANDLE to HandleVerification.DoesNotResolve
            } else {
                INVALID_HANDLE to HandleVerification.LookupFailed
            }
        }

        return ResolvedIdentity(
            did = did,
            handle = verifiedHandle,
            verification = verification,
            document = doc,
        )
    }

    /**
     * Resolves a DID's required `#atproto_pds` service origin URL.
     */
    suspend fun resolveDidToPdsUrl(did: String, forceRefresh: Boolean = false): String {
        val doc = resolveDid(did, forceRefresh)
        return pdsUrl(doc)
    }

    /**
     * Resolves a DID's bidirectionally verified handle (or `handle.invalid`) and `#atproto_pds` service URL.
     */
    suspend fun resolveDidToHandleAndPdsUrl(
        did: String,
        forceRefresh: Boolean = false,
    ): Pair<Handle, String> {
        val parsed = DidResolver.validateStrictAtprotoDid(did, allowDevelopmentHosts)
        val identity = resolveIdentity(parsed, forceRefresh)
        return identity.handle to pdsUrl(identity.document)
    }

    /**
     * Resolves the `#atproto` (or custom [keyId]) verification public key for [did], suitable for
     * `serviceAuth` JWT verification and repo commit signature verification.
     */
    suspend fun resolveSigningKey(
        did: String,
        keyId: String = "#atproto",
        forceRefresh: Boolean = false,
    ): ATProtoCrypto.PublicKey {
        val doc = resolveDid(did, forceRefresh)
        return doc.serviceAuthSigningKey(did, keyId)
    }

    suspend fun resolveSigningDidKey(
        did: String,
        keyId: String = "#atproto",
        forceRefresh: Boolean = false,
    ): String = resolveSigningKey(did, keyId, forceRefresh).toDidKey()

    fun invalidateDid(did: DID) = cache.removeDid(did.value)

    fun invalidateDid(did: String) = cache.removeDid(did)

    fun invalidateHandle(handle: Handle) = cache.removeHandle(handle.normalized)

    fun invalidateHandle(handle: String) = cache.removeHandle(handle.lowercase(java.util.Locale.ROOT))

    fun clearCache() = cache.clear()

    private suspend fun lookupHandleCandidate(handle: Handle, forceRefresh: Boolean): DID {
        val norm = handle.normalized
        val now = clockMillis()

        if (!forceRefresh) {
            cache.getFreshHandle(norm, now)?.let { return it }
            cache.getNegativeHandle(norm, now)?.let { throw it }
        }

        return try {
            val resolved = handleResolver.resolve(handle)
            cache.putHandle(norm, resolved, clockMillis())
            resolved
        } catch (e: CancellationException) {
            throw e
        } catch (e: IdentityException) {
            if (e.isDefinitive) {
                cache.putNegativeHandle(norm, e, clockMillis())
            } else if (!forceRefresh) {
                cache.getStaleHandle(norm, clockMillis())?.let { return it }
            }
            throw e
        }
    }

    internal fun pdsUrl(document: DidDocument): String = document.pdsUrl(allowsDevServiceEndpoint(document.id))

    private fun allowsDevServiceEndpoint(did: DID): Boolean {
        if (!allowDevelopmentHosts) return false
        return when (did.method) {
            "web" -> runCatching { DidWebIdentifier.parse(did.value, true).isDevelopmentHost }.getOrDefault(false)
            "plc" -> didResolver.plcDirectoryUrl.startsWith("http://localhost") ||
                didResolver.plcDirectoryUrl.startsWith("http://127.") ||
                didResolver.plcDirectoryUrl.startsWith("http://[::1]")
            else -> false
        }
    }

    companion object {
        val INVALID_HANDLE: Handle = Handle("handle.invalid")
    }
}

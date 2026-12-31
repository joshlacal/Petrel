@file:OptIn(blue.catbird.petrel.network.InternalPetrelApi::class)

package blue.catbird.petrel.auth.space

import blue.catbird.petrel.auth.service.StrictJson
import blue.catbird.petrel.client.ATProtoClient
import blue.catbird.petrel.core.crypto.ATProtoCrypto
import blue.catbird.petrel.core.crypto.ATProtoCurve
import blue.catbird.petrel.core.types.ATProtocolURI
import blue.catbird.petrel.core.types.CID
import blue.catbird.petrel.core.types.DID
import blue.catbird.petrel.core.types.SpaceRef
import blue.catbird.petrel.core.types.TID
import blue.catbird.petrel.generated.ComAtprotoSpaceAuthorizeSpaceSyncInput
import blue.catbird.petrel.generated.ComAtprotoSpaceAuthorizeSpaceSyncNotify
import blue.catbird.petrel.generated.ComAtprotoSpaceAuthorizeSpaceSyncOutput
import blue.catbird.petrel.generated.ComAtprotoSpaceGetDelegationTokenParameters
import blue.catbird.petrel.generated.getDelegationToken
import blue.catbird.petrel.identity.DidDocument
import blue.catbird.petrel.network.PublicNetworkHttpClient
import io.ktor.client.HttpClient
import io.ktor.client.request.header
import io.ktor.client.request.preparePost
import io.ktor.client.request.prepareRequest
import io.ktor.client.request.setBody
import io.ktor.client.statement.HttpResponse
import io.ktor.client.statement.bodyAsChannel
import io.ktor.http.HttpHeaders
import io.ktor.http.HttpMethod
import io.ktor.http.URLBuilder
import io.ktor.http.Url
import io.ktor.http.path
import io.ktor.utils.io.readAvailable
import java.io.ByteArrayOutputStream
import java.security.MessageDigest
import java.time.Instant
import java.util.concurrent.ConcurrentHashMap
import java.util.concurrent.atomic.AtomicLong
import kotlin.coroutines.cancellation.CancellationException
import kotlinx.coroutines.sync.Mutex
import kotlinx.coroutines.sync.withLock
import kotlinx.serialization.json.JsonElement
import kotlinx.serialization.json.JsonObject
import kotlinx.serialization.json.JsonPrimitive

/**
 * Active proof-of-possession ATProto Space credential and its bound P-256 `cnf` signing keypair.
 * The raw [jwt] is redacted in [toString].
 */
data class SpaceCredential(
    val jwt: String,
    val space: SpaceRef,
    val issuer: DID,
    val jti: String,
    val proofKey: ATProtoCrypto.KeyPair,
    val cnfKid: String,
    val issuedAt: Long,
    val expiresAt: Long,
    val pdsDid: DID? = null,
    val spaceRev: String? = null,
) {
    /**
     * Recommended refresh deadline: `min(expiresAt - 30, issuedAt + (expiresAt - issuedAt) / 2)`.
     */
    fun refreshDeadline(): Long {
        val halfLife = (expiresAt - issuedAt) / 2L
        val midpoint = issuedAt + halfLife
        val early = expiresAt - CREDENTIAL_REFRESH_MARGIN_SECS
        return minOf(early, midpoint)
    }

    fun isExpired(nowSecs: Long): Boolean = nowSecs >= expiresAt

    fun needsRefresh(nowSecs: Long): Boolean = nowSecs >= refreshDeadline()

    internal fun matchesCredential(other: SpaceCredential): Boolean =
        MessageDigest.isEqual(jwt.encodeToByteArray(), other.jwt.encodeToByteArray()) &&
            jti == other.jti &&
            cnfKid == other.cnfKid

    override fun toString(): String =
        "SpaceCredential(jwt=[REDACTED], space=$space, issuer=$issuer, jti=$jti, cnfKid=$cnfKid, issuedAt=$issuedAt, expiresAt=$expiresAt)"

    companion object {
        const val CREDENTIAL_REFRESH_MARGIN_SECS: Long = 30L

        fun fromIssuedJwt(
            jwt: String,
            proofKey: ATProtoCrypto.KeyPair,
            expectedSpace: SpaceRef,
            pdsDid: DID? = null,
            spaceRev: String? = null,
            nowSecs: Long? = null,
        ): SpaceCredential {
            val (_, claims) = SpaceTokens.inspectCredentialTokenUnverified(jwt)
            return buildFromClaims(jwt, claims, proofKey, expectedSpace, pdsDid, spaceRev, nowSecs)
        }

        suspend fun fromVerifiedJwt(
            jwt: String,
            proofKey: ATProtoCrypto.KeyPair,
            expectedSpace: SpaceRef,
            nowSecs: Long,
            resolver: SpaceSigningKeyResolver,
            pdsDid: DID? = null,
            spaceRev: String? = null,
        ): SpaceCredential {
            val claims = SpaceTokens.verifyCredentialToken(jwt, nowSecs, resolver)
            return buildFromClaims(jwt, claims, proofKey, expectedSpace, pdsDid, spaceRev, nowSecs)
        }

        private fun buildFromClaims(
            jwt: String,
            claims: SpaceCredentialClaims,
            proofKey: ATProtoCrypto.KeyPair,
            expectedSpace: SpaceRef,
            pdsDid: DID?,
            spaceRev: String?,
            nowSecs: Long?,
        ): SpaceCredential {
            SpaceTokens.validateLifetime(claims.iat, claims.exp, SpaceTokens.MAX_CREDENTIAL_LIFETIME_SECS)
            if (nowSecs != null) {
                SpaceTokens.validateTimeBounds(claims.iat, claims.exp, nowSecs, SpaceTokens.MAX_CREDENTIAL_LIFETIME_SECS)
            }
            val claimedSpace = claims.spaceRef()
            if (claimedSpace != expectedSpace) {
                throw SpaceException.InvalidSubject(
                    "credential sub '$claimedSpace' does not match '$expectedSpace'",
                )
            }
            val issuer = claims.issuerDid()
            if (issuer.value != expectedSpace.spaceDID) {
                throw SpaceException.Unauthorized(
                    "credential issuer '${issuer.value}' does not match space authority '${expectedSpace.spaceDID}'",
                )
            }
            val expectedKid = proofKey.toDidKey()
            if (claims.cnf.kid != expectedKid) {
                throw SpaceException.KeyMismatch()
            }
            return SpaceCredential(
                jwt = jwt,
                space = claimedSpace,
                issuer = issuer,
                jti = claims.jti,
                proofKey = proofKey,
                cnfKid = expectedKid,
                issuedAt = claims.iat,
                expiresAt = claims.exp,
                pdsDid = pdsDid,
                spaceRev = spaceRev,
            )
        }
    }
}

/**
 * Obtains a short-lived PDS delegation token (`com.atproto.space.getDelegationToken`) for [space].
 */
interface SpaceDelegationMinter {
    suspend fun getDelegationToken(space: SpaceRef): String?

    /**
     * Account-bound delegation fetch. Implementations that support multi-account routing should
     * override this method; the default fails closed whenever [accountDid] is non-null and does
     * not match [accountDid]().
     */
    suspend fun getDelegationToken(space: SpaceRef, accountDid: DID?): String? {
        if (accountDid != null) {
            val bound = accountDid()
            if (bound == null || bound != accountDid) {
                throw SpaceException.Unauthorized(
                    "delegation minter active account '${bound?.value ?: "none"}' does not match requested '${accountDid.value}'",
                )
            }
        }
        return getDelegationToken(space)
    }

    fun accountDid(): DID? = null
    fun credentialEpoch(): Long = 0L
}

/**
 * Provides an optional `atproto-client-attestation+jwt` for a space authority DID.
 */
fun interface SpaceClientAttestationProvider {
    suspend fun getClientAttestation(spaceDid: DID): String?
}

/**
 * Exchanges `(space, proofKey)` with a space host (`com.atproto.space.authorizeSpaceSync`)
 * for a verified [SpaceCredential].
 */
interface SpaceCredentialExchanger {
    suspend fun exchange(space: SpaceRef, proofKey: ATProtoCrypto.KeyPair, nowSecs: Long): SpaceCredential

    /**
     * Account-bound credential exchange. Implementations that support multi-account routing should
     * override this method; the default fails closed whenever [accountDid] is non-null and does
     * not match [accountDid]().
     */
    suspend fun exchange(
        space: SpaceRef,
        proofKey: ATProtoCrypto.KeyPair,
        nowSecs: Long,
        accountDid: DID?,
    ): SpaceCredential {
        if (accountDid != null) {
            val bound = accountDid()
            if (bound == null || bound != accountDid) {
                throw SpaceException.Unauthorized(
                    "space credential exchanger active account '${bound?.value ?: "none"}' does not match requested '${accountDid.value}'",
                )
            }
        }
        return exchange(space, proofKey, nowSecs)
    }

    fun accountDid(): DID? = null
    fun credentialEpoch(): Long = 0L
}

/**
 * [SpaceDelegationMinter] backed by an authenticated [ATProtoClient] calling `com.atproto.space.getDelegationToken`.
 */
class ATProtoClientDelegationMinter(
    private val client: ATProtoClient,
    private val explicitAccountDid: DID? = null,
) : SpaceDelegationMinter {
    private val epoch = AtomicLong(0L)

    fun bumpCredentialEpoch() {
        epoch.incrementAndGet()
    }

    override fun accountDid(): DID? =
        explicitAccountDid ?: client.getDid()?.let { runCatching { DID.parse(it) }.getOrNull() }

    override fun credentialEpoch(): Long = epoch.get()

    override suspend fun getDelegationToken(space: SpaceRef): String =
        getDelegationToken(space, accountDid = explicitAccountDid)

    override suspend fun getDelegationToken(space: SpaceRef, accountDid: DID?): String {
        val expectedAccount = accountDid ?: explicitAccountDid
        val activeDid = client.getDid()?.let { runCatching { DID.parse(it) }.getOrNull() }
        if (expectedAccount != null && activeDid != expectedAccount) {
            throw SpaceException.Unauthorized(
                "ATProtoClient active account '${activeDid?.value ?: "none"}' does not match requested '${expectedAccount.value}'",
            )
        }
        val resp = client.com.atproto.space.getDelegationToken(
            ComAtprotoSpaceGetDelegationTokenParameters(space = space),
        )
        if (resp.responseCode !in 200..299) {
            throw SpaceErrorClassifier.classifyAuthorizeSpaceSyncError(
                space = space,
                statusCode = resp.responseCode,
                body = resp.errorBody?.encodeToByteArray() ?: ByteArray(0),
            )
        }
        val token = resp.data?.token?.takeIf { it.isNotEmpty() }
            ?: throw SpaceException.MalformedPayload("getDelegationToken response missing token")
        val expectedIssuer = expectedAccount ?: activeDid
        if (expectedIssuer != null) {
            val (_, claims) = SpaceTokens.inspectDelegationTokenUnverified(token)
            if (claims.issuerDid() != expectedIssuer) {
                throw SpaceException.Unauthorized(
                    "delegation token issuer '${claims.iss}' does not match requested account '${expectedIssuer.value}'",
                )
            }
            if (claims.spaceRef() != space) {
                throw SpaceException.InvalidSubject(
                    "delegation token sub '${claims.sub}' does not match '$space'",
                )
            }
        }
        return token
    }
}

/**
 * HTTP-backed [SpaceCredentialExchanger] executing `com.atproto.space.authorizeSpaceSync` against
 * the host resolved for `space.spaceDID` via [SpaceHostResolver] and cryptographically verifying
 * the returned credential JWT against the space authority's `#atproto` signing key.
 */
class HttpSpaceCredentialExchanger(
    private val hostResolver: SpaceHostResolver,
    private val delegationMinter: SpaceDelegationMinter? = null,
    private val clientAttestationProvider: SpaceClientAttestationProvider? = null,
    private val notify: ComAtprotoSpaceAuthorizeSpaceSyncNotify? = null,
    httpClient: HttpClient? = null,
) : SpaceCredentialExchanger {

    private val http: HttpClient = httpClient?.config {
        followRedirects = false
    } ?: PublicNetworkHttpClient.create(hostResolver.allowDevelopmentHosts)

    override fun accountDid(): DID? = delegationMinter?.accountDid()
    override fun credentialEpoch(): Long = delegationMinter?.credentialEpoch() ?: 0L

    override suspend fun exchange(
        space: SpaceRef,
        proofKey: ATProtoCrypto.KeyPair,
        nowSecs: Long,
    ): SpaceCredential = exchange(space, proofKey, nowSecs, accountDid = null)

    override suspend fun exchange(
        space: SpaceRef,
        proofKey: ATProtoCrypto.KeyPair,
        nowSecs: Long,
        accountDid: DID?,
    ): SpaceCredential {
        val spaceDid = parseDidStrict(space.spaceDID)
        val delegation = if (accountDid != null) {
            val minter = delegationMinter
                ?: throw SpaceException.Unauthorized(
                    "cannot acquire account-scoped space credential for '${accountDid.value}' without a SpaceDelegationMinter",
                )
            val tok = minter.getDelegationToken(space, accountDid)?.takeIf { it.isNotEmpty() }
                ?: throw SpaceException.Unauthorized(
                    "delegation minter returned no delegation token for '${accountDid.value}'",
                )
            val (_, claims) = SpaceTokens.inspectDelegationTokenUnverified(tok)
            if (claims.issuerDid() != accountDid) {
                throw SpaceException.Unauthorized(
                    "delegation token issuer '${claims.iss}' does not match requested account '${accountDid.value}'",
                )
            }
            if (claims.spaceRef() != space) {
                throw SpaceException.InvalidSubject(
                    "delegation token sub '${claims.sub}' does not match '$space'",
                )
            }
            tok
        } else {
            delegationMinter?.getDelegationToken(space, null)
        }
        val endpoints = hostResolver.resolveAuthorityEndpoints(spaceDid, forceRefresh = false)
        val attestation = clientAttestationProvider?.getClientAttestation(spaceDid)
        val credKey = proofKey.toDidKey()

        val url = URLBuilder(endpoints.serviceUrl).apply {
            path("xrpc", "com.atproto.space.authorizeSpaceSync")
        }.buildString()

        val input = ComAtprotoSpaceAuthorizeSpaceSyncInput(
            space = space,
            credentialKey = credKey,
            delegationToken = delegation,
            clientAttestation = attestation,
            notify = notify,
        )
        val requestBody = StrictJson.STRICT_JSON.encodeToString(
            ComAtprotoSpaceAuthorizeSpaceSyncInput.serializer(),
            input,
        )

        val (resp, respBytes) = try {
            http.preparePost(url) {
                header(HttpHeaders.ContentType, "application/json")
                header(HttpHeaders.Accept, "application/json")
                setBody(requestBody)
            }.execute { it to readBoundedBytes(it, MAX_CONTROL_RESPONSE_BYTES) }
        } catch (e: CancellationException) {
            throw e
        } catch (t: Throwable) {
            throw SpaceException.Transport("authorizeSpaceSync transport failed: ${t.message}", t)
        }

        val status = resp.status.value
        if (status in 300..399) {
            throw SpaceException.Transport("authorizeSpaceSync refused redirect HTTP $status")
        }
        if (status !in 200..299) {
            val retryAfter = resp.headers[HttpHeaders.RetryAfter]?.toLongOrNull()
            throw SpaceErrorClassifier.classifyAuthorizeSpaceSyncError(space, status, respBytes, retryAfter)
        }

        val output = try {
            StrictJson.decode(respBytes, ComAtprotoSpaceAuthorizeSpaceSyncOutput.serializer()).first
        } catch (e: IllegalArgumentException) {
            throw SpaceException.MalformedPayload("invalid authorizeSpaceSync output: ${e.message}")
        }

        return SpaceCredential.fromVerifiedJwt(
            jwt = output.credential,
            proofKey = proofKey,
            expectedSpace = space,
            nowSecs = nowSecs,
            resolver = hostResolver,
            pdsDid = null,
            spaceRev = output.spaceRev,
        )
    }

    companion object {
        private const val MAX_CONTROL_RESPONSE_BYTES = 256 * 1024
    }
}

/**
 * HTTP response from a Space host read request.
 */
data class SpaceHttpResponse(
    val statusCode: Int,
    val headers: Map<String, List<String>>,
    val body: ByteArray,
) {
    fun firstHeader(name: String): String? =
        headers.entries.firstOrNull { it.key.equals(name, ignoreCase = true) }?.value?.firstOrNull()

    fun allHeaders(name: String): List<String> =
        headers.entries.firstOrNull { it.key.equals(name, ignoreCase = true) }?.value.orEmpty()

    override fun equals(other: Any?): Boolean =
        this === other || (other is SpaceHttpResponse && statusCode == other.statusCode && headers == other.headers && body.contentEquals(other.body))

    override fun hashCode(): Int = 31 * statusCode + body.contentHashCode()
}

/**
 * Verified `getRecord` response from a space host.
 */
data class VerifiedSpaceRecord(
    val uri: ATProtocolURI,
    val cid: CID,
    val value: JsonElement,
    val cbor: ByteArray,
    val mac: VerifiedRecordMac,
) {
    override fun equals(other: Any?): Boolean =
        this === other || (other is VerifiedSpaceRecord && uri == other.uri && cid == other.cid && value == other.value && cbor.contentEquals(other.cbor))

    override fun hashCode(): Int = 31 * uri.hashCode() + cid.hashCode()
}

/**
 * Manages proof-of-possession ATProto Space credentials with `(accountDid, spaceRef)` isolation,
 * single-flight coalescing, generation-safe invalidation, `401 CredentialRevoked` eviction + retry,
 * and MAC/STAR-verified space read helpers.
 */
class SpaceCredentialManager(
    private val exchanger: SpaceCredentialExchanger,
    private val hostResolver: SpaceHostResolver? = null,
    httpClient: HttpClient? = null,
    private val explicitAccountDid: DID? = null,
    val maxArchiveBytes: Int = SpaceStar.DEFAULT_MAX_ARCHIVE_BYTES,
    val maxBlobBytes: Int = DEFAULT_MAX_BLOB_BYTES,
    private val clockEpochSeconds: () -> Long = { Instant.now().epochSecond },
) {
    private val http: HttpClient = httpClient?.config {
        followRedirects = false
    } ?: PublicNetworkHttpClient.create(hostResolver?.allowDevelopmentHosts == true)

    private data class CacheKey(val accountDid: DID?, val space: SpaceRef)

    private class SlotState {
        val mutex = Mutex()
        var generation: Long = 0L
        var inFlight: Int = 0
    }

    private val stateLock = Any()
    private val cache = HashMap<CacheKey, SpaceCredential>()
    private val slots = HashMap<CacheKey, SlotState>()
    private var globalGeneration: Long = 0L
    private var lastExchangerEpoch: Long = exchanger.credentialEpoch()

    private fun effectiveAccount(explicit: DID?): DID? =
        explicit ?: explicitAccountDid ?: exchanger.accountDid()

    private fun syncEpochLocked(currentEpoch: Long) {
        if (currentEpoch != lastExchangerEpoch) {
            lastExchangerEpoch = currentEpoch
            cache.clear()
            globalGeneration++
        }
    }

    suspend fun credential(
        space: SpaceRef,
        forceRefresh: Boolean = false,
        nowSecs: Long = clockEpochSeconds(),
    ): SpaceCredential = credentialScoped(null, space, forceRefresh, nowSecs)

    suspend fun credentialForAccount(
        accountDid: DID,
        space: SpaceRef,
        forceRefresh: Boolean = false,
        nowSecs: Long = clockEpochSeconds(),
    ): SpaceCredential = credentialScoped(accountDid, space, forceRefresh, nowSecs)

    private suspend fun credentialScoped(
        explicitAccount: DID?,
        space: SpaceRef,
        forceRefresh: Boolean,
        nowSecs: Long,
    ): SpaceCredential {
        val requestedAccount = effectiveAccount(explicitAccount)
        val key = CacheKey(requestedAccount, space)
        val slot = synchronized(stateLock) {
            syncEpochLocked(exchanger.credentialEpoch())
            if (!forceRefresh) {
                val cached = cache[key]
                if (cached != null && !cached.needsRefresh(nowSecs)) {
                    return cached
                }
            }
            slots.getOrPut(key) { SlotState() }
        }

        return slot.mutex.withLock {
            val (startGen, startGlobal, startEpoch) = synchronized(stateLock) {
                val curEpoch = exchanger.credentialEpoch()
                syncEpochLocked(curEpoch)
                if (!forceRefresh) {
                    val cached = cache[key]
                    if (cached != null && !cached.needsRefresh(nowSecs)) {
                        return@withLock cached
                    }
                }
                slot.inFlight++
                Triple(slot.generation, globalGeneration, curEpoch)
            }

            try {
                val proofKey = ATProtoCrypto.generateKeyPair(ATProtoCurve.P256)
                val cred = exchanger.exchange(space, proofKey, nowSecs, accountDid = requestedAccount)
                SpaceTokens.validateTimeBounds(
                    cred.issuedAt,
                    cred.expiresAt,
                    nowSecs,
                    SpaceTokens.MAX_CREDENTIAL_LIFETIME_SECS,
                )
                synchronized(stateLock) {
                    val endEpoch = exchanger.credentialEpoch()
                    syncEpochLocked(endEpoch)
                    if (slot.generation != startGen ||
                        globalGeneration != startGlobal ||
                        endEpoch != startEpoch ||
                        (explicitAccount == null && requestedAccount != null && exchanger.accountDid() != requestedAccount)
                    ) {
                        throw SpaceException.InvalidationDuringExchange()
                    }
                    cache[key] = cred
                }
                cred
            } finally {
                synchronized(stateLock) {
                    slot.inFlight = (slot.inFlight - 1).coerceAtLeast(0)
                }
            }
        }
    }

    fun invalidate(space: SpaceRef) {
        invalidateKey(CacheKey(effectiveAccount(null), space))
    }

    fun invalidateForAccount(accountDid: DID, space: SpaceRef) {
        invalidateKey(CacheKey(accountDid, space))
    }

    fun invalidateAccount(accountDid: DID) {
        synchronized(stateLock) {
            cache.entries.removeIf { it.key.accountDid == accountDid }
            for ((k, slot) in slots) {
                if (k.accountDid == accountDid && slot.inFlight > 0) {
                    slot.generation++
                }
            }
        }
    }

    fun invalidateAll() {
        synchronized(stateLock) {
            cache.clear()
            globalGeneration++
        }
    }

    fun invalidateIfCredentialMatches(cred: SpaceCredential): Boolean {
        synchronized(stateLock) {
            val matched = cache.entries.firstOrNull { (k, cached) ->
                k.space == cred.space && cached.matchesCredential(cred)
            }?.key ?: return false
            cache.remove(matched)
            return true
        }
    }

    fun evictIfRevoked(space: SpaceRef, statusCode: Int, body: ByteArray): Boolean {
        if (SpaceErrorClassifier.isCredentialRevoked(statusCode, body)) {
            invalidate(space)
            return true
        }
        return false
    }

    fun evictCredentialIfRevoked(cred: SpaceCredential, statusCode: Int, body: ByteArray): Boolean {
        if (!SpaceErrorClassifier.isCredentialRevoked(statusCode, body)) return false
        invalidateIfCredentialMatches(cred)
        return true
    }

    private fun invalidateKey(key: CacheKey) {
        synchronized(stateLock) {
            cache.remove(key)
            val slot = slots[key]
            if (slot != null && slot.inFlight > 0) {
                slot.generation++
            }
        }
    }

    suspend fun signRequest(
        space: SpaceRef,
        requestUrl: String,
        explicitServerDid: DID? = null,
        forceRefresh: Boolean = false,
        nowSecs: Long = clockEpochSeconds(),
        nonce: String? = null,
    ): Pair<SpaceCredential, SpaceRequestHeaders> {
        val cred = credential(space, forceRefresh, nowSecs)
        val aud = explicitServerDid
            ?: extractRepoQueryDid(requestUrl)
            ?: SpaceHttpSignature.deriveAudience(requestUrl, cred.pdsDid)
        val headers = SpaceHttpSignature.signCredentialRequest(
            credentialJwt = cred.jwt,
            proofKey = cred.proofKey,
            audienceDid = aud.value,
            created = nowSecs,
            nonce = nonce,
        )
        return cred to headers
    }

    /**
     * Executes an RFC 9421 signed HTTP request against [url], automatically evicting and retrying
     * once with a fresh credential if the server responds with `401 CredentialRevoked`.
     */
    suspend fun sendSignedRequest(
        space: SpaceRef,
        method: HttpMethod,
        url: String,
        explicitServerDid: DID? = null,
        extraHeaders: Map<String, String> = emptyMap(),
        body: ByteArray? = null,
        maxResponseBytes: Int = maxArchiveBytes,
        nowSecs: Long = clockEpochSeconds(),
        nonce: String? = null,
    ): SpaceHttpResponse {
        for (attempt in 0..1) {
            val effectiveNonce = nonce ?: SpaceTokens.generateJti()
            val (cred, sigHeaders) = signRequest(
                space = space,
                requestUrl = url,
                explicitServerDid = explicitServerDid,
                forceRefresh = false,
                nowSecs = nowSecs,
                nonce = effectiveNonce,
            )

            val (resp, respBytes) = try {
                http.prepareRequest(url) {
                    this.method = method
                    extraHeaders.forEach { (k, v) ->
                        if (!k.equals(HttpHeaders.Authorization, ignoreCase = true) &&
                            !k.equals(SpaceHttpSignature.AUDIENCE_HEADER, ignoreCase = true) &&
                            !k.equals("Signature-Input", ignoreCase = true) &&
                            !k.equals("Signature", ignoreCase = true)
                        ) {
                            header(k, v)
                        }
                    }
                    sigHeaders.toHeaderMap().forEach { (k, v) -> header(k, v) }
                    if (body != null) setBody(body)
                }.execute { it to readBoundedBytes(it, maxResponseBytes) }
            } catch (e: CancellationException) {
                throw e
            } catch (t: Throwable) {
                throw SpaceException.Transport("space HTTP request failed: ${t.message}", t)
            }

            if (resp.status.value in 300..399) {
                throw SpaceException.Transport("space HTTP request refused redirect HTTP ${resp.status.value}")
            }
            if (attempt == 0 && evictCredentialIfRevoked(cred, resp.status.value, respBytes)) {
                continue
            }
            val headerMap = LinkedHashMap<String, List<String>>()
            resp.headers.forEach { k, vals -> headerMap[k] = vals }
            return SpaceHttpResponse(
                statusCode = resp.status.value,
                headers = headerMap,
                body = respBytes,
            )
        }
        error("unreachable")
    }

    /**
     * Fetches and MAC-verifies a writer's STAR archive (`com.atproto.space.getRepo`) from the
     * writer's PDS (`repoDid`'s `#atproto_pds` or [repoPdsUrl] override), binding
     * `Atproto-Space-Audience` to `repoDid`, encapsulating an ephemeral HPKE P-256 MAC key share
     * toward `repoDid`'s `#atproto_kem` key, and retrying once with a forced DID refresh on
     * `400 InvalidSpaceMac` or MAC tag mismatch (KEM key rotation).
     */
    suspend fun fetchVerifiedRepo(
        space: SpaceRef,
        repoDid: DID,
        repoPdsUrl: String? = null,
        nowSecs: Long = clockEpochSeconds(),
    ): Pair<StarRepo, VerifiedCommitMac> {
        val resolver = hostResolver
            ?: throw SpaceException.Configuration("SpaceHostResolver is required for fetchVerifiedRepo")
        val serviceOrigin = resolveRepoPdsOrigin(resolver, repoDid, repoPdsUrl)
        val url = URLBuilder(serviceOrigin).apply {
            path("xrpc", "com.atproto.space.getRepo")
            parameters.append("space", space.value)
            parameters.append("repo", repoDid.value)
        }.buildString()

        var forceKemRefresh = false
        for (attempt in 0..1) {
            val kemKey = resolver.resolveKemKey(repoDid, forceRefresh = forceKemRefresh)
            val encap = SpaceMac.encapsulate(kemKey)
            val acceptSig = SpaceMacHeader.formatAcceptSignature(SpaceMacProfile.Commit, encap.keyShare)
            val resp = sendSignedRequest(
                space = space,
                method = HttpMethod.Get,
                url = url,
                explicitServerDid = repoDid,
                extraHeaders = mapOf(
                    "Accept" to "application/vnd.dasl.star",
                    "Accept-Signature" to acceptSig,
                ),
                maxResponseBytes = maxArchiveBytes,
                nowSecs = nowSecs,
            )
            if (resp.statusCode !in 200..299) {
                if (attempt == 0 && SpaceErrorClassifier.isInvalidSpaceMac(resp.statusCode, resp.body)) {
                    forceKemRefresh = true
                    continue
                }
                throw SpaceErrorClassifier.classifyAuthorizeSpaceSyncError(space, resp.statusCode, resp.body)
            }
            val covered = resp.firstHeader(SpaceMacProfile.Commit.responseHeaderName)
                ?: throw SpaceException.MissingHeader(SpaceMacProfile.Commit.responseHeaderName)
            val sigInput = resp.firstHeader("Signature-Input")
                ?: throw SpaceException.MissingHeader("Signature-Input")
            val sig = resp.firstHeader("Signature")
                ?: throw SpaceException.MissingHeader("Signature")

            val verifiedMac = try {
                SpaceMacHeader.verifyCommitMac(encap.sharedSecret, covered, sigInput, sig)
            } catch (e: SpaceException.MacMismatch) {
                if (attempt == 0) {
                    forceKemRefresh = true
                    continue
                }
                throw e
            }
            // Bind MAC payload and keyid to the requested (space, repo, ephemeral key share) to
            // prevent cross-space or cross-repo MAC replay attacks.
            if (verifiedMac.space != space || verifiedMac.repo != repoDid || verifiedMac.keyId != encap.keyShare) {
                throw SpaceException.MacMismatch()
            }
            val starRepo = SpaceStar.readStarRepoAuthenticated(
                bytes = resp.body,
                expectedSpace = space,
                expectedRepo = repoDid,
                expectedRev = verifiedMac.rev,
                expectedData = verifiedMac.data,
                maxArchiveBytes = maxArchiveBytes,
            )
            return starRepo to verifiedMac
        }
        error("unreachable")
    }

    /**
     * Fetches and MAC+CID-verifies a single space record (`com.atproto.space.getRecord`) from the
     * writer's PDS (`repoDid`'s `#atproto_pds` or [repoPdsUrl] override), binding
     * `Atproto-Space-Audience` to `repoDid` and retrying once on KEM key rotation
     * (`400 InvalidSpaceMac` or MAC tag mismatch).
     */
    suspend fun fetchVerifiedRecord(
        space: SpaceRef,
        repoDid: DID,
        collection: String,
        rkey: String,
        repoPdsUrl: String? = null,
        nowSecs: Long = clockEpochSeconds(),
    ): VerifiedSpaceRecord {
        val resolver = hostResolver
            ?: throw SpaceException.Configuration("SpaceHostResolver is required for fetchVerifiedRecord")
        val serviceOrigin = resolveRepoPdsOrigin(resolver, repoDid, repoPdsUrl)
        val url = URLBuilder(serviceOrigin).apply {
            path("xrpc", "com.atproto.space.getRecord")
            parameters.append("space", space.value)
            parameters.append("repo", repoDid.value)
            parameters.append("collection", collection)
            parameters.append("rkey", rkey)
        }.buildString()
        val expectedUri = ATProtocolURI.parse(
            "${space.value}/${repoDid.value}/$collection/$rkey",
            ATProtocolURI.Grammar.RESTRICTED_OR_SPACE,
        )

        var forceKemRefresh = false
        for (attempt in 0..1) {
            val kemKey = resolver.resolveKemKey(repoDid, forceRefresh = forceKemRefresh)
            val encap = SpaceMac.encapsulate(kemKey)
            val acceptSig = SpaceMacHeader.formatAcceptSignature(SpaceMacProfile.Record, encap.keyShare)
            val resp = sendSignedRequest(
                space = space,
                method = HttpMethod.Get,
                url = url,
                explicitServerDid = repoDid,
                extraHeaders = mapOf(
                    "Accept" to "application/json",
                    "Accept-Signature" to acceptSig,
                ),
                maxResponseBytes = maxArchiveBytes,
                nowSecs = nowSecs,
            )
            if (resp.statusCode !in 200..299) {
                if (attempt == 0 && SpaceErrorClassifier.isInvalidSpaceMac(resp.statusCode, resp.body)) {
                    forceKemRefresh = true
                    continue
                }
                throw SpaceErrorClassifier.classifyAuthorizeSpaceSyncError(space, resp.statusCode, resp.body)
            }
            val covered = resp.firstHeader(SpaceMacProfile.Record.responseHeaderName)
                ?: throw SpaceException.MissingHeader(SpaceMacProfile.Record.responseHeaderName)
            val sigInput = resp.firstHeader("Signature-Input")
                ?: throw SpaceException.MissingHeader("Signature-Input")
            val sig = resp.firstHeader("Signature")
                ?: throw SpaceException.MissingHeader("Signature")

            val verifiedMac = try {
                SpaceMacHeader.verifyRecordMac(encap.sharedSecret, covered, sigInput, sig)
            } catch (e: SpaceException.MacMismatch) {
                if (attempt == 0) {
                    forceKemRefresh = true
                    continue
                }
                throw e
            }
            if (verifiedMac.uri != expectedUri || verifiedMac.keyId != encap.keyShare) {
                throw SpaceException.MacMismatch()
            }
            val (bodyObj, _) = try {
                StrictJson.decodeObject(resp.body)
            } catch (e: IllegalArgumentException) {
                throw SpaceException.MalformedPayload("invalid getRecord JSON: ${e.message}")
            }
            val bodyUriRaw = (bodyObj["uri"] as? JsonPrimitive)?.takeIf { it.isString }?.content
                ?: throw SpaceException.MalformedPayload("getRecord response missing string 'uri'")
            if (SpaceRef.fromLegacySpaceUri(bodyUriRaw) != null) {
                throw SpaceException.LegacySpaceUriRejected(bodyUriRaw)
            }
            val bodyUri = try {
                ATProtocolURI.parse(bodyUriRaw, ATProtocolURI.Grammar.RESTRICTED_OR_SPACE)
            } catch (e: IllegalArgumentException) {
                throw SpaceException.InvalidUri("invalid getRecord response uri '$bodyUriRaw': ${e.message}")
            }
            SpaceMacHeader.validateSpaceRecordUri(bodyUri)
            if (bodyUri != expectedUri) {
                throw SpaceException.InvalidUri(
                    "getRecord response uri '$bodyUri' does not match requested '$expectedUri'",
                )
            }
            val bodyCid = (bodyObj["cid"] as? JsonPrimitive)?.takeIf { it.isString }?.content
                ?.let { runCatching { CID.parse(it) }.getOrNull() }
                ?: throw SpaceException.MalformedPayload("getRecord response missing valid 'cid'")
            if (bodyCid != verifiedMac.cid) {
                throw SpaceException.DataHashMismatch(expected = verifiedMac.cid.value, actual = bodyCid.value)
            }
            val recordValue = bodyObj["value"]
                ?: throw SpaceException.MalformedPayload("getRecord response missing 'value'")
            val cbor = SpaceStar.verifyRecordCid(recordValue, verifiedMac.cid)
            return VerifiedSpaceRecord(
                uri = verifiedMac.uri,
                cid = verifiedMac.cid,
                value = recordValue,
                cbor = cbor,
                mac = verifiedMac,
            )
        }
        error("unreachable")
    }

    private suspend fun resolveRepoPdsOrigin(
        resolver: SpaceHostResolver,
        repoDid: DID,
        repoPdsUrl: String?,
    ): String {
        if (repoPdsUrl != null) {
            return DidDocument.validateServiceOrigin(repoPdsUrl, resolver.allowDevelopmentHosts)
                ?: throw SpaceException.InvalidUri("unsafe or invalid repoPdsUrl '$repoPdsUrl'")
        }
        return resolver.resolveAuthorityEndpoints(repoDid, forceRefresh = false).serviceUrl
    }

    companion object {
        const val DEFAULT_MAX_BLOB_BYTES: Int = 50 * 1024 * 1024

        private fun extractRepoQueryDid(requestUrl: String): DID? {
            val repoParam = runCatching { Url(requestUrl).parameters["repo"] }.getOrNull()
                ?.takeIf { it.isNotEmpty() }
                ?: return null
            return runCatching { DID.parse(repoParam) }.getOrNull()
        }
    }
}

private suspend fun readBoundedBytes(response: HttpResponse, maxBytes: Int): ByteArray {
    val declared = response.headers[HttpHeaders.ContentLength]?.toLongOrNull()
    if (declared != null && declared > maxBytes) {
        throw SpaceException.ArchiveTooLarge(declared.coerceAtMost(Int.MAX_VALUE.toLong()).toInt(), maxBytes)
    }
    val channel = response.bodyAsChannel()
    val out = ByteArrayOutputStream()
    val buf = ByteArray(8192)
    var total = 0
    while (!channel.isClosedForRead) {
        val n = channel.readAvailable(buf, 0, buf.size)
        if (n < 0) break
        if (n > 0) {
            total += n
            if (total > maxBytes) {
                throw SpaceException.ArchiveTooLarge(total, maxBytes)
            }
            out.write(buf, 0, n)
        }
    }
    return out.toByteArray()
}

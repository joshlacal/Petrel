package blue.catbird.petrel.auth.space

import blue.catbird.petrel.auth.service.StrictJson
import blue.catbird.petrel.core.crypto.ATProtoCrypto
import blue.catbird.petrel.core.crypto.ATProtoCurve
import blue.catbird.petrel.core.types.DID
import blue.catbird.petrel.identity.DidDocument
import blue.catbird.petrel.identity.DidResolver
import blue.catbird.petrel.identity.DidWebIdentifier
import blue.catbird.petrel.identity.IdentityException
import io.ktor.client.HttpClient
import java.util.concurrent.ConcurrentHashMap
import kotlinx.serialization.SerialName
import kotlinx.serialization.Serializable
import kotlinx.serialization.json.JsonObject

/**
 * Resolved service endpoints and cryptographic keys for a space authority DID.
 */
data class SpaceAuthorityEndpoints(
    val spaceDid: DID,
    val serviceUrl: String,
    val serviceType: String,
    val signingKey: ATProtoCrypto.PublicKey? = null,
    val kemKey: String? = null,
    val kemKeyId: String? = null,
)

@Serializable
data class SpaceDidService(
    val id: String,
    val type: String,
    val serviceEndpoint: String? = null,
)

@Serializable
data class SpaceVerificationMethod(
    val id: String,
    val type: String,
    val controller: DID,
    val publicKeyMultibase: String? = null,
    val publicKeyJwk: JsonObject? = null,
)

/**
 * Full AT Protocol DID document retaining both `publicKeyMultibase` and `publicKeyJwk`
 * verification material for Space host resolution (`#atproto_pds`, `#atproto`, `#atproto_kem`).
 */
@Serializable
data class SpaceDidDocument(
    val id: DID,
    @SerialName("@context")
    val context: List<String> = listOf("https://www.w3.org/ns/did/v1"),
    val alsoKnownAs: List<String> = emptyList(),
    val service: List<SpaceDidService> = emptyList(),
    val verificationMethod: List<SpaceVerificationMethod> = emptyList(),
) {
    fun service(fragment: String, expectedType: String? = null): SpaceDidService? =
        service.firstOrNull { svc ->
            matchesFragment(svc.id, fragment) && (expectedType == null || svc.type == expectedType)
        }

    fun verificationMethod(fragment: String): SpaceVerificationMethod? =
        verificationMethod.firstOrNull { vm ->
            vm.controller == id && matchesFragment(vm.id, fragment)
        }

    internal fun normalizeIdAgainstDoc(raw: String): String? {
        val stripped = if (raw.startsWith(id.value)) raw.substring(id.value.length) else raw
        return stripped.takeIf { it.startsWith('#') }
    }

    private fun matchesFragment(rawId: String, targetId: String): Boolean {
        val a = normalizeIdAgainstDoc(rawId) ?: return false
        val b = normalizeIdAgainstDoc(targetId) ?: return false
        return a == b
    }

    companion object {
        fun fromJsonBytes(bytes: ByteArray): SpaceDidDocument = try {
            StrictJson.decode(bytes, serializer()).first
        } catch (e: IllegalArgumentException) {
            throw SpaceException.DidResolutionFailed("invalid DID document JSON: ${e.message}", e)
        }
    }
}

interface SpaceDidResolver {
    suspend fun resolveDidDocument(did: DID, forceRefresh: Boolean = false): SpaceDidDocument
}

/**
 * Extracts validated Space host endpoints, `#atproto` signing keys, and `#atproto_kem` P-256 KEM keys
 * from DID documents.
 */
object SpaceDidDocumentExtractor {
    fun extractServiceEndpoint(doc: SpaceDidDocument, allowDevelopmentHosts: Boolean = false): Pair<String, String> {
        val svc = doc.service("#atproto_pds", "AtprotoPersonalDataServer")
            ?: doc.service("#atproto_space", "AtprotoSpaceHost")
            ?: throw SpaceException.Configuration(
                "DID document for ${doc.id} has neither #atproto_pds nor #atproto_space service",
            )
        val rawEndpoint = svc.serviceEndpoint
            ?: throw SpaceException.Configuration("service ${svc.id} in ${doc.id} missing serviceEndpoint")
        val validated = DidDocument.validateServiceOrigin(rawEndpoint, allowDevelopmentHosts)
            ?: throw SpaceException.InvalidUri("unsafe or invalid serviceEndpoint '$rawEndpoint'")
        return validated to svc.type
    }

    fun extractKemKey(doc: SpaceDidDocument): Pair<String, String> {
        val vm = doc.verificationMethod("#atproto_kem")
            ?: throw SpaceException.SigningKeyNotFound("${doc.id} missing self-controlled #atproto_kem verificationMethod")
        if (vm.controller != doc.id) {
            throw SpaceException.InvalidKemKey("#atproto_kem controller '${vm.controller}' does not match DID '${doc.id}'")
        }
        return vm.id to verificationMethodToP256KemDidKey(vm)
    }

    fun extractSigningKey(doc: SpaceDidDocument, kid: String = "#atproto"): ATProtoCrypto.PublicKey {
        if (doc.normalizeIdAgainstDoc(kid) == "#atproto_kem" || kid.endsWith("#atproto_kem")) {
            throw SpaceException.Unauthorized("cannot verify JWT signature with key-agreement method '$kid'")
        }
        val vm = doc.verificationMethod(kid)
            ?: throw SpaceException.SigningKeyNotFound("${doc.id} missing self-controlled $kid verificationMethod")
        if (vm.controller != doc.id) {
            throw SpaceException.Unauthorized(
                "verificationMethod '${vm.id}' controller '${vm.controller}' does not match DID '${doc.id}'",
            )
        }
        if (doc.normalizeIdAgainstDoc(vm.id) == "#atproto_kem") {
            throw SpaceException.Unauthorized("cannot verify JWT signature with key-agreement method '${vm.id}'")
        }
        return verificationMethodToSigningKey(vm)
    }

    fun extractAuthorityEndpoints(
        doc: SpaceDidDocument,
        allowDevelopmentHosts: Boolean = false,
    ): SpaceAuthorityEndpoints {
        val (serviceUrl, serviceType) = extractServiceEndpoint(doc, allowDevelopmentHosts)
        val signingKey = runCatching { extractSigningKey(doc, "#atproto") }.getOrNull()
        val kem = runCatching { extractKemKey(doc) }.getOrNull()
        return SpaceAuthorityEndpoints(
            spaceDid = doc.id,
            serviceUrl = serviceUrl,
            serviceType = serviceType,
            signingKey = signingKey,
            kemKey = kem?.second,
            kemKeyId = kem?.first,
        )
    }

    private fun verificationMethodToP256KemDidKey(vm: SpaceVerificationMethod): String {
        when (vm.type) {
            "Multikey", "P256KeyAgreement", "EcdsaSecp256r1VerificationKey2019" -> {
                val mb = vm.publicKeyMultibase?.takeIf { it.isNotEmpty() }
                if (mb != null) {
                    val pub = try {
                        when {
                            mb.startsWith("did:key:") -> ATProtoCrypto.decodeDidKey(mb)
                            vm.type == "EcdsaSecp256r1VerificationKey2019" ->
                                ATProtoCrypto.decodeLegacyMultibase(mb, ATProtoCurve.P256)
                            else -> ATProtoCrypto.decodeMultikey(mb)
                        }
                    } catch (e: IllegalArgumentException) {
                        throw SpaceException.InvalidKemKey("invalid multibase KEM key: ${e.message}")
                    }
                    if (pub.curve != ATProtoCurve.P256) {
                        throw SpaceException.InvalidKemKey("#atproto_kem must be P-256, found ${pub.curve}")
                    }
                    return pub.toDidKey()
                }
                val jwk = vm.publicKeyJwk
                if (jwk != null) {
                    return decodeP256KemJwk(jwk)
                }
                throw SpaceException.InvalidKemKey("#atproto_kem missing publicKeyMultibase and publicKeyJwk")
            }
            "JsonWebKey2020" -> {
                val jwk = vm.publicKeyJwk
                    ?: throw SpaceException.InvalidKemKey("JsonWebKey2020 missing publicKeyJwk")
                return decodeP256KemJwk(jwk)
            }
            else -> throw SpaceException.InvalidKemKey("unsupported #atproto_kem verificationMethod type '${vm.type}'")
        }
    }

    private fun decodeP256KemJwk(jwk: JsonObject): String {
        val kty = (jwk["kty"] as? kotlinx.serialization.json.JsonPrimitive)?.takeIf { it.isString }?.content
        val crv = (jwk["crv"] as? kotlinx.serialization.json.JsonPrimitive)?.takeIf { it.isString }?.content
        if (kty != "EC" || crv != "P-256") {
            throw SpaceException.InvalidKemKey("#atproto_kem JWK curve must be P-256 (got kty=$kty, crv=$crv)")
        }
        return SpaceClientJwks.decodeEcJwkPoint(jwk, ATProtoCurve.P256).toDidKey()
    }

    private fun verificationMethodToSigningKey(vm: SpaceVerificationMethod): ATProtoCrypto.PublicKey {
        if (vm.type == "P256KeyAgreement" || vm.type.contains("KeyAgreement")) {
            throw SpaceException.Unauthorized(
                "cannot verify JWT signature with key-agreement verificationMethod '${vm.id}' (${vm.type})",
            )
        }
        val mb = vm.publicKeyMultibase?.takeIf { it.isNotEmpty() }
        if (mb != null) {
            return try {
                when (vm.type) {
                    "Multikey" -> ATProtoCrypto.decodeMultikey(mb)
                    "EcdsaSecp256r1VerificationKey2019" ->
                        ATProtoCrypto.decodeLegacyMultibase(mb, ATProtoCurve.P256)
                    "EcdsaSecp256k1VerificationKey2019" ->
                        ATProtoCrypto.decodeLegacyMultibase(mb, ATProtoCurve.K256)
                    else -> ATProtoCrypto.decodeDidKeyOrMultikey(mb)
                }
            } catch (e: IllegalArgumentException) {
                throw SpaceException.InvalidKeyMaterial(e.message ?: "invalid verificationMethod multibase")
            }
        }
        val jwk = vm.publicKeyJwk
            ?: throw SpaceException.InvalidKeyMaterial("verificationMethod ${vm.id} missing key material")
        val kty = (jwk["kty"] as? kotlinx.serialization.json.JsonPrimitive)?.takeIf { it.isString }?.content
        if (kty != "EC") throw SpaceException.InvalidKeyMaterial("unsupported JWK kty '$kty'")
        val crv = (jwk["crv"] as? kotlinx.serialization.json.JsonPrimitive)?.takeIf { it.isString }?.content
        val curve = when (crv) {
            "P-256" -> ATProtoCurve.P256
            "secp256k1" -> ATProtoCurve.K256
            else -> throw SpaceException.InvalidKeyMaterial("unsupported JWK crv '$crv'")
        }
        return SpaceClientJwks.decodeEcJwkPoint(jwk, curve)
    }
}

/**
 * In-memory static DID & signing key resolver for deterministic unit testing and pinned fixtures.
 */
class StaticSpaceDidResolver : SpaceDidResolver, SpaceSigningKeyResolver {
    private val docs = ConcurrentHashMap<DID, SpaceDidDocument>()
    private val signingKeys = ConcurrentHashMap<Pair<DID, String>, ATProtoCrypto.PublicKey>()

    fun putDocument(doc: SpaceDidDocument) {
        docs[doc.id] = doc
    }

    fun putSigningKey(did: DID, kid: String = "#atproto", key: ATProtoCrypto.PublicKey) {
        signingKeys[did to kid] = key
        docs.compute(did) { _, existing ->
            val base = existing ?: SpaceDidDocument(id = did)
            val fullId = if (kid.startsWith('#')) "${did.value}$kid" else kid
            val vm = SpaceVerificationMethod(
                id = fullId,
                type = "Multikey",
                controller = did,
                publicKeyMultibase = key.toMultikey(),
            )
            base.copy(verificationMethod = base.verificationMethod + vm)
        }
    }

    fun putKeyPair(
        did: DID,
        keyPair: ATProtoCrypto.KeyPair,
        serviceUrl: String? = null,
        kemPublicKey: ATProtoCrypto.PublicKey? = null,
    ) {
        putSigningKey(did, "#atproto", keyPair.publicKey)
        docs.compute(did) { _, existing ->
            var doc = existing ?: SpaceDidDocument(id = did)
            if (serviceUrl != null) {
                doc = doc.copy(
                    service = doc.service + SpaceDidService(
                        id = "#atproto_pds",
                        type = "AtprotoPersonalDataServer",
                        serviceEndpoint = serviceUrl,
                    ),
                )
            }
            if (kemPublicKey != null) {
                doc = doc.copy(
                    verificationMethod = doc.verificationMethod + SpaceVerificationMethod(
                        id = "${did.value}#atproto_kem",
                        type = "Multikey",
                        controller = did,
                        publicKeyMultibase = kemPublicKey.toMultikey(),
                    ),
                )
            }
            doc
        }
    }

    override suspend fun resolveDidDocument(did: DID, forceRefresh: Boolean): SpaceDidDocument =
        docs[did] ?: throw SpaceException.DidDocumentNotFound(did.value)

    override suspend fun resolveSigningKey(
        did: DID,
        kid: String,
        forceRefresh: Boolean,
    ): ATProtoCrypto.PublicKey {
        signingKeys[did to kid]?.let { return it }
        val doc = docs[did] ?: throw SpaceException.DidDocumentNotFound(did.value)
        return SpaceDidDocumentExtractor.extractSigningKey(doc, kid)
    }
}

/**
 * HTTP-backed Space host DID resolver supporting `did:plc:` and `did:web:`, positive/negative
 * TTL caching, force-refresh cooldown, `#atproto_pds`/`#atproto_space` endpoint extraction,
 * `#atproto` signing key verification, and `#atproto_kem` P-256 KEM key resolution.
 */
class SpaceHostResolver(
    val plcDirectoryUrl: String = DidResolver.DEFAULT_PLC_DIRECTORY_URL,
    httpClient: HttpClient? = null,
    val allowDevelopmentHosts: Boolean = false,
    val cacheTtlMillis: Long = DEFAULT_CACHE_TTL_MILLIS,
    val negativeCacheTtlMillis: Long = DEFAULT_NEGATIVE_CACHE_TTL_MILLIS,
    val forceRefreshCooldownMillis: Long = DEFAULT_FORCE_REFRESH_COOLDOWN_MILLIS,
    val maxCacheEntries: Int = DEFAULT_MAX_CACHE_ENTRIES,
    private val clockMillis: () -> Long = { System.currentTimeMillis() },
) : SpaceDidResolver, SpaceSigningKeyResolver {

    private val http: HttpClient = httpClient ?: DidResolver.anonymousClient(allowDevelopmentHosts)
    private val normalizedPlcOrigin: String = DidResolver.normalizeOriginUrl(plcDirectoryUrl, allowDevelopmentHosts)

    private sealed class CachedState {
        data class Doc(val document: SpaceDidDocument) : CachedState()
        data class Negative(val message: String, val notFound: Boolean) : CachedState()
    }

    private data class CacheEntry(
        val state: CachedState,
        val cachedAtMillis: Long,
        val lastForcedRefreshMillis: Long? = null,
    )

    private val cacheLock = Any()
    private val cache = HashMap<DID, CacheEntry>()

    fun invalidate(did: DID) {
        synchronized(cacheLock) { cache.remove(did) }
    }

    fun clearCache() {
        synchronized(cacheLock) { cache.clear() }
    }

    fun didDocumentUrl(did: DID): String {
        val raw = did.value
        val target = when {
            raw.startsWith("did:plc:") -> {
                if (!DID.isCanonicalPlcDid(raw) && !allowDevelopmentHosts) {
                    throw SpaceException.InvalidDid("invalid did:plc identifier '$raw'")
                }
                "$normalizedPlcOrigin/$raw"
            }
            raw.startsWith("did:web:") -> {
                val parsed = try {
                    DidWebIdentifier.parse(raw, allowDevelopmentHosts)
                } catch (e: IdentityException) {
                    throw SpaceException.DidResolutionFailed(e.message ?: "invalid did:web '$raw'", e)
                }
                parsed.documentUrl()
            }
            else -> throw SpaceException.DidResolutionFailed("unsupported DID method for '$raw'")
        }
        try {
            DidResolver.enforceAnonymousUrlPolicy(target, allowDevelopmentHosts)
        } catch (e: IdentityException) {
            throw SpaceException.DidResolutionFailed(e.message ?: "blocked DID URL '$target'", e)
        }
        return target
    }

    suspend fun resolveAuthorityEndpoints(did: DID, forceRefresh: Boolean = false): SpaceAuthorityEndpoints {
        val doc = resolveDidDocument(did, forceRefresh)
        return SpaceDidDocumentExtractor.extractAuthorityEndpoints(doc, allowDevelopmentHosts)
    }

    suspend fun resolveKemKey(did: DID, forceRefresh: Boolean = false): String {
        val doc = resolveDidDocument(did, forceRefresh)
        return SpaceDidDocumentExtractor.extractKemKey(doc).second
    }

    override suspend fun resolveSigningKey(
        did: DID,
        kid: String,
        forceRefresh: Boolean,
    ): ATProtoCrypto.PublicKey {
        val doc = resolveDidDocument(did, forceRefresh)
        return SpaceDidDocumentExtractor.extractSigningKey(doc, kid)
    }

    override suspend fun resolveDidDocument(did: DID, forceRefresh: Boolean): SpaceDidDocument {
        lookupCached(did, forceRefresh)?.let { return it }

        val url = didDocumentUrl(did)
        val rawResp = try {
            DidResolver.executeAnonymousBoundedGetWithHeaders(
                client = http,
                urlString = url,
                accept = "application/did+ld+json, application/json",
                maxBytes = DEFAULT_DID_DOCUMENT_MAX_BYTES,
            )
        } catch (e: IdentityException) {
            val msg = e.message ?: "DID resolution transport failed"
            storeCacheEntry(did, CachedState.Negative(msg, notFound = false), forceRefresh)
            throw SpaceException.Transport(msg, e)
        }

        if (rawResp.statusCode == 404) {
            storeCacheEntry(did, CachedState.Negative("HTTP 404 for ${did.value}", notFound = true), forceRefresh)
            throw SpaceException.DidDocumentNotFound(did.value)
        }
        if (rawResp.statusCode !in 200..299) {
            val msg = "HTTP ${rawResp.statusCode} fetching DID document for ${did.value}"
            storeCacheEntry(did, CachedState.Negative(msg, notFound = false), forceRefresh)
            throw SpaceException.DidResolutionFailed(msg)
        }

        val doc = try {
            SpaceDidDocument.fromJsonBytes(rawResp.body)
        } catch (e: SpaceException) {
            storeCacheEntry(did, CachedState.Negative(e.message ?: "malformed DID document", notFound = false), forceRefresh)
            throw e
        }
        if (doc.id != did) {
            val msg = "DID document id '${doc.id}' does not match requested '$did'"
            storeCacheEntry(did, CachedState.Negative(msg, notFound = false), forceRefresh)
            throw SpaceException.DidResolutionFailed(msg)
        }
        storeCacheEntry(did, CachedState.Doc(doc), forceRefresh)
        return doc
    }

    private fun isFresh(entry: CacheEntry, now: Long): Boolean {
        val ttl = when (entry.state) {
            is CachedState.Doc -> cacheTtlMillis
            is CachedState.Negative -> negativeCacheTtlMillis
        }
        return (now - entry.cachedAtMillis) < ttl
    }

    private fun unwrapState(did: DID, state: CachedState): SpaceDidDocument = when (state) {
        is CachedState.Doc -> state.document
        is CachedState.Negative -> {
            if (state.notFound) throw SpaceException.DidDocumentNotFound(did.value)
            throw SpaceException.DidResolutionFailed(state.message)
        }
    }

    private fun lookupCached(did: DID, forceRefresh: Boolean): SpaceDidDocument? {
        val now = clockMillis()
        val entry = synchronized(cacheLock) { cache[did] } ?: return null
        if (!forceRefresh) {
            return if (isFresh(entry, now)) unwrapState(did, entry.state) else null
        }
        val throttled = entry.lastForcedRefreshMillis != null &&
            (now - entry.lastForcedRefreshMillis) < forceRefreshCooldownMillis
        if (throttled && isFresh(entry, now)) {
            return unwrapState(did, entry.state)
        }
        return null
    }

    private fun storeCacheEntry(did: DID, state: CachedState, forced: Boolean) {
        val now = clockMillis()
        synchronized(cacheLock) {
            val prevForced = cache[did]?.lastForcedRefreshMillis
            if (!cache.containsKey(did) && cache.size >= maxCacheEntries.coerceAtLeast(1)) {
                val iter = cache.entries.iterator()
                while (iter.hasNext()) {
                    if (!isFresh(iter.next().value, now)) iter.remove()
                }
                while (cache.size >= maxCacheEntries.coerceAtLeast(1)) {
                    val oldest = cache.entries.minByOrNull { it.value.cachedAtMillis }?.key ?: break
                    cache.remove(oldest)
                }
            }
            cache[did] = CacheEntry(
                state = state,
                cachedAtMillis = now,
                lastForcedRefreshMillis = if (forced) now else prevForced,
            )
        }
    }

    companion object {
        const val DEFAULT_CACHE_TTL_MILLIS: Long = 300_000L
        const val DEFAULT_NEGATIVE_CACHE_TTL_MILLIS: Long = 15_000L
        const val DEFAULT_FORCE_REFRESH_COOLDOWN_MILLIS: Long = 10_000L
        const val DEFAULT_MAX_CACHE_ENTRIES: Int = 4_096
        const val DEFAULT_DID_DOCUMENT_MAX_BYTES: Long = 64L * 1024L
    }
}

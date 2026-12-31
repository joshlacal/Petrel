@file:OptIn(blue.catbird.petrel.network.InternalPetrelApi::class)

package blue.catbird.petrel.oauth.server

import blue.catbird.petrel.auth.dpop.DpopProof
import blue.catbird.petrel.auth.service.JwtBase64Url
import blue.catbird.petrel.auth.service.SignatureVerificationOptions
import blue.catbird.petrel.auth.service.StrictJson
import blue.catbird.petrel.core.crypto.ATProtoCrypto
import blue.catbird.petrel.core.crypto.ATProtoCurve
import blue.catbird.petrel.identity.DidResolver
import blue.catbird.petrel.identity.IdentityException
import blue.catbird.petrel.network.PublicNetworkHttpClient
import blue.catbird.petrel.network.SsrfHostPolicy
import blue.catbird.petrel.oauth.scopes.AtProtoScope
import blue.catbird.petrel.oauth.scopes.OAuthScopeTokenizer
import io.ktor.client.HttpClient
import java.math.BigInteger
import java.net.InetAddress
import java.net.URI
import java.net.URLDecoder
import java.nio.charset.StandardCharsets
import java.security.MessageDigest
import java.util.concurrent.ConcurrentHashMap
import kotlinx.serialization.Serializable
import kotlinx.serialization.json.JsonArray
import kotlinx.serialization.json.JsonObject
import kotlinx.serialization.json.JsonPrimitive
import kotlinx.serialization.json.booleanOrNull
import kotlinx.serialization.json.contentOrNull
import kotlinx.serialization.json.longOrNull

/**
 * Errors raised during client metadata resolution, SSRF validation, or `private_key_jwt` authentication.
 */
sealed class OAuthClientResolutionException(message: String, cause: Throwable? = null) : Exception(message, cause) {
    class InvalidClient(detail: String) : OAuthClientResolutionException(detail)
    class SsrfBlocked(detail: String) : OAuthClientResolutionException(detail)
    class TemporarilyUnavailable(detail: String, cause: Throwable? = null) : OAuthClientResolutionException(detail, cause)
}

/**
 * Public EC JWK supporting both `P-256` (`ES256`) and `secp256k1` (`ES256K`) for OAuth server JWKS and client keys.
 */
@Serializable
data class ServerJwk(
    val kty: String,
    val crv: String,
    val x: String,
    val y: String,
    val kid: String? = null,
    val use: String? = null,
    val alg: String? = null,
) {
    fun toPublicKey(): ATProtoCrypto.PublicKey {
        if (kty != "EC") {
            throw OAuthClientResolutionException.InvalidClient("unsupported JWK kty '$kty'")
        }
        val curve = when (crv) {
            "P-256" -> ATProtoCurve.P256
            "secp256k1" -> ATProtoCurve.K256
            else -> throw OAuthClientResolutionException.InvalidClient("unsupported EC curve '$crv'")
        }
        if (alg != null && alg != curve.jwtAlgorithm) {
            throw OAuthClientResolutionException.InvalidClient("JWK alg '$alg' mismatches curve '$crv'")
        }
        if (use != null && use != "sig") {
            throw OAuthClientResolutionException.InvalidClient("JWK use '$use' is not 'sig'")
        }
        val xBytes = runCatching { JwtBase64Url.decode(x, 32) }.getOrNull()
            ?.takeIf { it.size == 32 }
            ?: throw OAuthClientResolutionException.InvalidClient("invalid JWK x coordinate")
        val yBytes = runCatching { JwtBase64Url.decode(y, 32) }.getOrNull()
            ?.takeIf { it.size == 32 }
            ?: throw OAuthClientResolutionException.InvalidClient("invalid JWK y coordinate")

        val sec1 = ByteArray(65)
        sec1[0] = 0x04
        System.arraycopy(xBytes, 0, sec1, 1, 32)
        System.arraycopy(yBytes, 0, sec1, 33, 32)
        return try {
            ATProtoCrypto.publicKeyFromSec1(curve, sec1)
        } catch (e: IllegalArgumentException) {
            throw OAuthClientResolutionException.InvalidClient("JWK point is not on curve $crv")
        }
    }

    /**
     * Computes RFC 7638 JWK SHA-256 thumbprint (`crv`, `kty`, `x`, `y` in lexicographical key order).
     */
    fun thumbprint(): String {
        toPublicKey()
        val canonical = """{"crv":"$crv","kty":"EC","x":"$x","y":"$y"}"""
        val sha = MessageDigest.getInstance("SHA-256").digest(canonical.encodeToByteArray())
        return JwtBase64Url.encode(sha)
    }

    companion object {
        fun fromPublicKey(
            publicKey: ATProtoCrypto.PublicKey,
            kid: String? = null,
            includeUseAndAlg: Boolean = true,
        ): ServerJwk {
            val compressed = publicKey.compressedBytes
            val xBytes = compressed.copyOfRange(1, 33)
            val yBytes = decompressY(publicKey.curve, compressed[0].toInt() and 0xFF, xBytes)
            val crvName = when (publicKey.curve) {
                ATProtoCurve.P256 -> "P-256"
                ATProtoCurve.K256 -> "secp256k1"
            }
            return ServerJwk(
                kty = "EC",
                crv = crvName,
                x = JwtBase64Url.encode(xBytes),
                y = JwtBase64Url.encode(yBytes),
                kid = kid,
                use = if (includeUseAndAlg) "sig" else null,
                alg = if (includeUseAndAlg) publicKey.curve.jwtAlgorithm else null,
            )
        }

        private val P256_P = BigInteger("FFFFFFFF00000001000000000000000000000000FFFFFFFFFFFFFFFFFFFFFFFF", 16)
        private val P256_A = BigInteger("FFFFFFFF00000001000000000000000000000000FFFFFFFFFFFFFFFFFFFFFFFC", 16)
        private val P256_B = BigInteger("5AC635D8AA3A93E7B3EBBD55769886BC651D06B0CC53B0F63BCE3C3E27D2604B", 16)

        private val K256_P = BigInteger("FFFFFFFFFFFFFFFFFFFFFFFFFFFFFFFFFFFFFFFFFFFFFFFFFFFFFFFEFFFFFC2F", 16)
        private val K256_A = BigInteger.ZERO
        private val K256_B = BigInteger.valueOf(7)

        private fun decompressY(curve: ATProtoCurve, prefix: Int, xBytes: ByteArray): ByteArray {
            val (p, a, b) = when (curve) {
                ATProtoCurve.P256 -> Triple(P256_P, P256_A, P256_B)
                ATProtoCurve.K256 -> Triple(K256_P, K256_A, K256_B)
            }
            val x = BigInteger(1, xBytes)
            val rhs = x.multiply(x).mod(p).multiply(x).add(a.multiply(x)).add(b).mod(p)
            var y = rhs.modPow(p.add(BigInteger.ONE).shiftRight(2), p)
            if (y.testBit(0) != (prefix == 0x03)) {
                y = p.subtract(y).mod(p)
            }
            val raw = y.toByteArray()
            val out = ByteArray(32)
            when {
                raw.size == 32 -> System.arraycopy(raw, 0, out, 0, 32)
                raw.size == 33 && raw[0].toInt() == 0 -> System.arraycopy(raw, 1, out, 0, 32)
                else -> System.arraycopy(raw, 0, out, 32 - raw.size, raw.size)
            }
            return out
        }
    }
}

@Serializable
data class ServerJwks(
    val keys: List<ServerJwk>,
)

/**
 * Validated OAuth 2.1 client metadata document (loopback, pre-registered, or HTTPS-discovered).
 */
data class OAuthClientMetadataDocument(
    val clientId: String,
    val clientName: String? = null,
    val clientUri: String? = null,
    val redirectUris: List<String>,
    val grantTypes: Set<String>,
    val responseTypes: Set<String>,
    val scope: String,
    val tokenEndpointAuthMethod: String,
    val tokenEndpointAuthSigningAlg: String? = null,
    val dpopBoundAccessTokens: Boolean = true,
    val jwks: ServerJwks? = null,
    val jwksUri: String? = null,
    val isLoopbackDevelopmentClient: Boolean = false,
) {
    val isConfidential: Boolean get() = tokenEndpointAuthMethod == "private_key_jwt"

    /**
     * Checks whether [candidate] matches one of this client's registered `redirect_uris`.
     * For `http://localhost` development clients whose registered loopback URI omits a port,
     * any ephemeral port (`1..65535`) on that exact loopback IP and path is accepted per RFC 8252 §7.3.
     */
    fun matchesRedirectUri(candidate: String): Boolean {
        if (candidate.isEmpty() || candidate.length > 2048 || candidate.contains('#')) return false
        if (redirectUris.contains(candidate)) return true
        if (!isLoopbackDevelopmentClient) return false

        val candUri = runCatching { URI(candidate) }.getOrNull() ?: return false
        if (candUri.scheme?.lowercase() != "http" || candUri.rawUserInfo != null || candUri.rawFragment != null) {
            return false
        }
        if (candUri.port !in 1..65535 && candUri.port != -1) return false
        val candHost = candUri.host?.lowercase() ?: return false
        if (candHost != "127.0.0.1" && candHost != "[::1]" && candHost != "::1") return false
        val candPath = candUri.rawPath?.takeIf { it.isNotEmpty() } ?: "/"

        for (reg in redirectUris) {
            val regUri = runCatching { URI(reg) }.getOrNull() ?: continue
            if (regUri.scheme?.lowercase() != "http") continue
            val regHost = regUri.host?.lowercase() ?: continue
            val regPath = regUri.rawPath?.takeIf { it.isNotEmpty() } ?: "/"
            if (normalizeLoopbackIp(regHost) == normalizeLoopbackIp(candHost) &&
                regPath == candPath &&
                regUri.rawQuery == candUri.rawQuery
            ) {
                return true
            }
        }
        return false
    }

    companion object {
        private fun normalizeLoopbackIp(host: String): String =
            host.removePrefix("[").removeSuffix("]")

        /**
         * Parses an ATProto `http://localhost` loopback development `client_id` into synthetic client metadata.
         */
        fun parseLoopbackClientId(clientId: String): OAuthClientMetadataDocument {
            if (!clientId.startsWith("http://localhost")) {
                throw OAuthClientResolutionException.InvalidClient("not a loopback client_id")
            }
            val uri = runCatching { URI(clientId) }.getOrNull()
                ?: throw OAuthClientResolutionException.InvalidClient("malformed loopback client_id URI")
            if (uri.scheme != "http" || uri.rawAuthority != "localhost" || uri.rawFragment != null) {
                throw OAuthClientResolutionException.InvalidClient(
                    "loopback client_id must use exact authority 'http://localhost' without port, userinfo, or fragment",
                )
            }
            val rawPath = uri.rawPath ?: ""
            if (rawPath.isNotEmpty() && rawPath != "/") {
                throw OAuthClientResolutionException.InvalidClient("loopback client_id path must be empty or '/'")
            }

            val redirects = ArrayList<String>()
            var scopeParam: String? = null
            val rawQuery = uri.rawQuery
            if (!rawQuery.isNullOrEmpty()) {
                for (pair in rawQuery.split('&')) {
                    if (pair.isEmpty()) {
                        throw OAuthClientResolutionException.InvalidClient("empty query segment in loopback client_id")
                    }
                    val eq = pair.indexOf('=')
                    if (eq <= 0) {
                        throw OAuthClientResolutionException.InvalidClient("malformed query parameter in loopback client_id")
                    }
                    val key = decodeQueryComponentStrict(pair.substring(0, eq))
                    val value = decodeQueryComponentStrict(pair.substring(eq + 1))
                    when (key) {
                        "redirect_uri" -> {
                            validateLoopbackRedirectUri(value)
                            redirects.add(value)
                        }
                        "scope" -> {
                            if (scopeParam != null) {
                                throw OAuthClientResolutionException.InvalidClient("duplicate scope parameter in loopback client_id")
                            }
                            scopeParam = value
                        }
                        else -> throw OAuthClientResolutionException.InvalidClient("unsupported loopback client_id parameter '$key'")
                    }
                }
            }

            val effectiveRedirects = if (redirects.isEmpty()) {
                listOf("http://127.0.0.1/", "http://[::1]/")
            } else {
                redirects
            }
            val effectiveScope = scopeParam ?: "atproto"
            validateDeclaredClientScope(effectiveScope)

            return OAuthClientMetadataDocument(
                clientId = clientId,
                clientName = "Loopback development client",
                redirectUris = effectiveRedirects,
                grantTypes = setOf("authorization_code", "refresh_token"),
                responseTypes = setOf("code"),
                scope = effectiveScope,
                tokenEndpointAuthMethod = "none",
                dpopBoundAccessTokens = true,
                isLoopbackDevelopmentClient = true,
            )
        }

        private fun decodeQueryComponentStrict(raw: String): String {
            // Do not treat '+' as space in URI query components unless form-encoded; URLDecoder decodes '+',
            // so preserve literal '+' as '%2B' first per RFC 3986 URI query rules.
            return try {
                URLDecoder.decode(raw.replace("+", "%2B"), StandardCharsets.UTF_8)
            } catch (e: IllegalArgumentException) {
                throw OAuthClientResolutionException.InvalidClient("invalid percent-encoding in loopback client_id")
            }
        }

        private fun validateLoopbackRedirectUri(uriStr: String) {
            val u = runCatching { URI(uriStr) }.getOrNull()
                ?: throw OAuthClientResolutionException.InvalidClient("invalid loopback redirect_uri: $uriStr")
            if (u.rawFragment != null || u.rawUserInfo != null) {
                throw OAuthClientResolutionException.InvalidClient("loopback redirect_uri must not contain userinfo or fragment")
            }
            val host = u.host?.lowercase()?.removePrefix("[")?.removeSuffix("]")
            if (u.scheme != "http" || (host != "127.0.0.1" && host != "::1") ||
                (u.port != -1 && u.port !in 1..65535)
            ) {
                throw OAuthClientResolutionException.InvalidClient("expected an HTTP loopback IP redirect")
            }
        }

        /**
         * Decodes and strictly validates an HTTPS client metadata JSON document against [expectedClientId].
         */
        fun decodeValidatedJson(jsonText: String, expectedClientId: String): OAuthClientMetadataDocument {
            validateDiscoverableHttpsClientId(expectedClientId)
            val (obj, _) = try {
                StrictJson.decodeObject(jsonText.encodeToByteArray())
            } catch (e: Exception) {
                throw OAuthClientResolutionException.InvalidClient("malformed client metadata JSON: ${e.message}")
            }
            val docClientId = obj.stringField("client_id")
                ?: throw OAuthClientResolutionException.InvalidClient("client metadata missing client_id")
            if (docClientId != expectedClientId) {
                throw OAuthClientResolutionException.InvalidClient(
                    "client_id mismatch: expected '$expectedClientId', got '$docClientId'",
                )
            }

            val dpopBound = (obj["dpop_bound_access_tokens"] as? JsonPrimitive)?.takeUnless { it.isString }?.booleanOrNull
            if (dpopBound != true) {
                throw OAuthClientResolutionException.InvalidClient("ATProto clients must set dpop_bound_access_tokens = true")
            }

            val redirectsJson = obj["redirect_uris"] as? JsonArray
                ?: throw OAuthClientResolutionException.InvalidClient("client metadata missing redirect_uris")
            if (redirectsJson.isEmpty() || redirectsJson.size > 32) {
                throw OAuthClientResolutionException.InvalidClient("redirect_uris must contain 1..32 entries")
            }
            val applicationType = obj.stringField("application_type") ?: "web"
            if (applicationType !in setOf("web", "native")) {
                throw OAuthClientResolutionException.InvalidClient("application_type must be web or native")
            }
            val redirects = redirectsJson.map { el ->
                val uriStr = (el as? JsonPrimitive)?.takeIf { it.isString }?.contentOrNull
                    ?: throw OAuthClientResolutionException.InvalidClient("redirect_uris entry must be string")
                validateClientRedirectUri(uriStr, URI(expectedClientId), applicationType)
                uriStr
            }

            val grantTypes = (obj["grant_types"] as? JsonArray)?.map { el ->
                (el as? JsonPrimitive)?.takeIf { it.isString }?.contentOrNull
                    ?: throw OAuthClientResolutionException.InvalidClient("grant_types entry must be string")
            }?.toSet() ?: throw OAuthClientResolutionException.InvalidClient("grant_types is required")
            if ("authorization_code" !in grantTypes) {
                throw OAuthClientResolutionException.InvalidClient("grant_types must include authorization_code")
            }

            val responseTypes = (obj["response_types"] as? JsonArray)?.map { el ->
                (el as? JsonPrimitive)?.takeIf { it.isString }?.contentOrNull
                    ?: throw OAuthClientResolutionException.InvalidClient("response_types entry must be string")
            }?.toSet() ?: throw OAuthClientResolutionException.InvalidClient("response_types is required")
            if ("code" !in responseTypes) {
                throw OAuthClientResolutionException.InvalidClient("response_types must include code")
            }

            val scope = obj.stringField("scope")
                ?: throw OAuthClientResolutionException.InvalidClient("client metadata must declare scope")
            validateDeclaredClientScope(scope)

            val authMethod = obj.stringField("token_endpoint_auth_method") ?: "none"
            val authSigningAlg = obj.stringField("token_endpoint_auth_signing_alg")
            val jwksUri = obj.stringField("jwks_uri")
            val inlineJwks = obj["jwks"]?.let { jwksEl ->
                try {
                    StrictJson.STRICT_JSON.decodeFromJsonElement(ServerJwks.serializer(), jwksEl)
                } catch (e: Exception) {
                    throw OAuthClientResolutionException.InvalidClient("malformed inline jwks: ${e.message}")
                }
            }

            when (authMethod) {
                "none" -> {
                    if (inlineJwks != null || jwksUri != null) {
                        throw OAuthClientResolutionException.InvalidClient("public client ('none') must not declare jwks or jwks_uri")
                    }
                }
                "private_key_jwt" -> {
                    if (authSigningAlg != null && authSigningAlg != "ES256" && authSigningAlg != "ES256K") {
                        throw OAuthClientResolutionException.InvalidClient("unsupported token_endpoint_auth_signing_alg '$authSigningAlg'")
                    }
                    if ((inlineJwks == null && jwksUri == null) || (inlineJwks != null && jwksUri != null)) {
                        throw OAuthClientResolutionException.InvalidClient(
                            "private_key_jwt client must provide exactly one of jwks or jwks_uri",
                        )
                    }
                    if (inlineJwks != null) {
                        validateJwks(inlineJwks)
                    }
                    if (jwksUri != null) {
                        validateHttpsFetchUrl(jwksUri, role = "jwks_uri")
                    }
                }
                else -> throw OAuthClientResolutionException.InvalidClient(
                    "unsupported token_endpoint_auth_method '$authMethod' (expected 'none' or 'private_key_jwt')",
                )
            }

            return OAuthClientMetadataDocument(
                clientId = docClientId,
                clientName = obj.stringField("client_name"),
                clientUri = obj.stringField("client_uri"),
                redirectUris = redirects,
                grantTypes = grantTypes,
                responseTypes = responseTypes,
                scope = scope,
                tokenEndpointAuthMethod = authMethod,
                tokenEndpointAuthSigningAlg = authSigningAlg,
                dpopBoundAccessTokens = true,
                jwks = inlineJwks,
                jwksUri = jwksUri,
                isLoopbackDevelopmentClient = false,
            )
        }

        internal fun validateJwks(jwks: ServerJwks) {
            if (jwks.keys.isEmpty() || jwks.keys.size > 32) {
                throw OAuthClientResolutionException.InvalidClient("JWKS must contain 1..32 keys")
            }
            for (k in jwks.keys) {
                k.toPublicKey()
            }
        }

        internal fun validateDiscoverableHttpsClientId(clientId: String) {
            validateHttpsFetchUrl(clientId, role = "client_id")
            val uri = URI(clientId)
            if (uri.port != -1) {
                throw OAuthClientResolutionException.InvalidClient("HTTPS client_id must not specify a port")
            }
            val path = uri.rawPath ?: ""
            if (path.isEmpty()) {
                throw OAuthClientResolutionException.InvalidClient("HTTPS client_id must have an explicit path (e.g. '/client-metadata.json')")
            }
            if (path.contains("/.") || path.endsWith("/..")) {
                throw OAuthClientResolutionException.InvalidClient("HTTPS client_id path must not contain dot segments")
            }
        }

        internal fun validateHttpsFetchUrl(url: String, role: String) {
            if (url.isEmpty() || url.length > 2048) {
                throw OAuthClientResolutionException.InvalidClient("$role URL length invalid")
            }
            val uri = runCatching { URI(url) }.getOrNull()
                ?: throw OAuthClientResolutionException.InvalidClient("malformed $role URL")
            if (uri.scheme != "https" || uri.rawUserInfo != null || uri.rawFragment != null || uri.port == 443) {
                throw OAuthClientResolutionException.InvalidClient(
                    "$role must use canonical https:// without userinfo, fragment, or default port :443",
                )
            }
            val host = uri.host?.lowercase()
                ?: throw OAuthClientResolutionException.InvalidClient("$role missing host")
            if (host.startsWith("[") || SsrfIpGuard.isLiteralIpAddress(host)) {
                throw OAuthClientResolutionException.SsrfBlocked("$role must be a DNS hostname, not an IP literal")
            }
            if (SsrfHostPolicy.isBlockedTargetHost(host, allowLoopback = false)) {
                throw OAuthClientResolutionException.SsrfBlocked("$role host '$host' is blocked by SSRF policy")
            }
        }

        private fun validateClientRedirectUri(uriStr: String, clientId: URI, applicationType: String) {
            if (uriStr.isEmpty() || uriStr.length > 2048) {
                throw OAuthClientResolutionException.InvalidClient("redirect_uri length invalid")
            }
            val u = runCatching { URI(uriStr) }.getOrNull()
                ?: throw OAuthClientResolutionException.InvalidClient("invalid redirect_uri: $uriStr")
            if (u.rawFragment != null || u.rawUserInfo != null) {
                throw OAuthClientResolutionException.InvalidClient("redirect_uri must not contain userinfo or fragment")
            }
            val valid = when {
                u.scheme == "https" -> !u.host.isNullOrEmpty() && (u.port == -1 || u.port in 1..65535) &&
                    u.port != 443 && (applicationType == "web" ||
                    (u.host.equals(clientId.host, ignoreCase = true) && u.port == clientId.port))
                applicationType == "native" -> {
                    val appScheme = clientId.host.lowercase().split('.').asReversed().joinToString(".")
                    u.scheme == appScheme && uriStr.startsWith("$appScheme:/") &&
                        !uriStr.startsWith("$appScheme://") && !u.rawPath.isNullOrEmpty() && u.rawPath != "/"
                }
                else -> false
            }
            if (!valid) {
                throw OAuthClientResolutionException.InvalidClient("redirect_uri is invalid for this $applicationType client")
            }
        }

        private fun validateDeclaredClientScope(scope: String) {
            val tokenized = try {
                OAuthScopeTokenizer.tokenize(scope)
            } catch (e: Exception) {
                throw OAuthClientResolutionException.InvalidClient("invalid client scope syntax: ${e.message}")
            }
            if (!tokenized.includesAtproto()) {
                throw OAuthClientResolutionException.InvalidClient("client metadata scope must include 'atproto'")
            }
        }

        private fun JsonObject.stringField(name: String): String? {
            val el = this[name] ?: return null
            val prim = el as? JsonPrimitive
                ?: throw OAuthClientResolutionException.InvalidClient("field '$name' must be a string")
            if (!prim.isString) {
                throw OAuthClientResolutionException.InvalidClient("field '$name' must be a string")
            }
            return prim.contentOrNull
        }
    }
}

/**
 * Resolved client metadata paired with its verified signing key set (inline or fetched from `jwks_uri`).
 */
data class OAuthResolvedClient(
    val metadata: OAuthClientMetadataDocument,
    val keySet: ServerJwks? = null,
)

/**
 * Outbound JSON document fetcher used to retrieve discoverable HTTPS client metadata and `jwks_uri` documents.
 */
fun interface OAuthRemoteDocumentFetcher {
    suspend fun fetchJson(url: String): String
}

/**
 * SSRF IP-range guard verifying both hostname rules and resolved DNS `InetAddress` records before outbound HTTPS fetches.
 */
object SsrfIpGuard {
    private val RESERVED_TLDS = setOf("localhost", "local", "internal", "invalid", "test", "example")

    fun isLiteralIpAddress(host: String): Boolean {
        val h = host.removePrefix("[").removeSuffix("]")
        if (h.contains(':')) return true
        val parts = h.split('.')
        return parts.size == 4 && parts.all { p -> p.isNotEmpty() && p.all { it.isDigit() } }
    }

    fun validatePublicDnsHostname(host: String) {
        val lower = host.lowercase().trimEnd('.')
        if (lower.isEmpty() || !lower.contains('.')) {
            throw OAuthClientResolutionException.SsrfBlocked("hostname '$host' is not a public multi-label domain")
        }
        val tld = lower.substringAfterLast('.')
        if (tld in RESERVED_TLDS || SsrfHostPolicy.isBlockedTargetHost(lower, allowLoopback = false)) {
            throw OAuthClientResolutionException.SsrfBlocked("hostname '$host' uses a reserved or private domain")
        }
    }

    fun isBlockedInetAddress(addr: InetAddress): Boolean =
        SsrfHostPolicy.isBlockedAddress(addr.address, allowLoopback = false)

    internal fun isBlockedIpv6(bytes: ByteArray): Boolean =
        bytes.size != 16 || SsrfHostPolicy.isBlockedAddress(bytes, allowLoopback = false)
}

/** Fetches public HTTPS metadata without redirects or ambient credentials, with a bounded streaming read. */
class SsrfSafeKtorDocumentFetcher(
    private val maxResponseBytes: Int = 64 * 1024,
) : OAuthRemoteDocumentFetcher {
    init {
        require(maxResponseBytes in 1..(1024 * 1024))
    }

    override suspend fun fetchJson(url: String): String {
        OAuthClientMetadataDocument.validateHttpsFetchUrl(url, role = "remote document")
        SsrfIpGuard.validatePublicDnsHostname(URI(url).host)
        val response = try {
            DidResolver.executeAnonymousBoundedGetWithHeaders(httpClient, url, "application/json", maxResponseBytes.toLong())
        } catch (e: IdentityException.Transport) {
            throw OAuthClientResolutionException.TemporarilyUnavailable("client metadata transport failed", e)
        } catch (e: IdentityException) {
            throw OAuthClientResolutionException.InvalidClient("client metadata response rejected")
        }
        if (response.statusCode != 200) {
            throw OAuthClientResolutionException.InvalidClient("unexpected HTTP ${response.statusCode} for client metadata")
        }
        if (!response.contentType?.substringBefore(';')?.trim().equals("application/json", ignoreCase = true)) {
            throw OAuthClientResolutionException.InvalidClient("client metadata must be application/json")
        }
        return try {
            response.body.decodeToString(throwOnInvalidSequence = true)
        } catch (_: java.nio.charset.CharacterCodingException) {
            throw OAuthClientResolutionException.InvalidClient("client metadata must be UTF-8")
        }
    }

    companion object {
        private val httpClient: HttpClient by lazy { PublicNetworkHttpClient.create() }
    }
}

/**
 * Resolves OAuth `client_id` identifiers into [OAuthResolvedClient] records.
 */
interface OAuthClientResolver {
    suspend fun resolve(clientId: String, revalidate: Boolean = false, nowEpochSeconds: Long): OAuthResolvedClient
}

/**
 * Default client resolver supporting:
 * 1. `http://localhost` loopback development clients (when [allowLoopbackClients] is `true`)
 * 2. Pre-registered static clients (e.g., loaded via [loadRegisteredClientFromJson])
 * 3. Discoverable `https://...` client metadata + `jwks_uri` documents with bounded TTL caching
 */
class CompositeOAuthClientResolver(
    registeredClients: List<OAuthResolvedClient> = emptyList(),
    private val remoteFetcher: OAuthRemoteDocumentFetcher = SsrfSafeKtorDocumentFetcher(),
    private val allowLoopbackClients: Boolean = true,
    private val enableHttpsDiscovery: Boolean = true,
    private val cacheTtlSeconds: Long = 300L,
    private val maxCachedClients: Int = 1_024,
) : OAuthClientResolver {
    private val staticById = registeredClients.associateBy { it.metadata.clientId }

    private data class CachedEntry(
        val client: OAuthResolvedClient,
        val expiresAtEpochSeconds: Long,
    )

    private val cache = ConcurrentHashMap<String, CachedEntry>()

    override suspend fun resolve(
        clientId: String,
        revalidate: Boolean,
        nowEpochSeconds: Long,
    ): OAuthResolvedClient {
        staticById[clientId]?.let { return it }

        if (clientId.startsWith("http://localhost")) {
            if (!allowLoopbackClients) {
                throw OAuthClientResolutionException.InvalidClient("loopback development clients are disabled")
            }
            val meta = OAuthClientMetadataDocument.parseLoopbackClientId(clientId)
            return OAuthResolvedClient(metadata = meta, keySet = null)
        }

        if (!enableHttpsDiscovery) {
            throw OAuthClientResolutionException.InvalidClient("unknown client_id '$clientId'")
        }

        OAuthClientMetadataDocument.validateDiscoverableHttpsClientId(clientId)
        if (!revalidate) {
            cache[clientId]?.let { cached ->
                if (nowEpochSeconds < cached.expiresAtEpochSeconds) {
                    return cached.client
                }
            }
        }

        val metadataJson = remoteFetcher.fetchJson(clientId)
        val metadata = OAuthClientMetadataDocument.decodeValidatedJson(metadataJson, expectedClientId = clientId)
        val resolvedKeySet = when {
            metadata.jwks != null -> metadata.jwks
            metadata.jwksUri != null -> {
                val jwksJson = remoteFetcher.fetchJson(metadata.jwksUri)
                val parsed = try {
                    StrictJson.decode(jwksJson.encodeToByteArray(), ServerJwks.serializer()).first
                } catch (e: Exception) {
                    throw OAuthClientResolutionException.InvalidClient("malformed JWKS at jwks_uri: ${e.message}")
                }
                OAuthClientMetadataDocument.validateJwks(parsed)
                parsed
            }
            else -> null
        }

        val resolved = OAuthResolvedClient(metadata = metadata, keySet = resolvedKeySet)
        if (cache.size >= maxCachedClients) {
            cache.entries.removeIf { it.value.expiresAtEpochSeconds <= nowEpochSeconds }
        }
        if (cache.size < maxCachedClients) {
            cache[clientId] = CachedEntry(resolved, nowEpochSeconds + cacheTtlSeconds)
        }
        return resolved
    }

    companion object {
        fun loadRegisteredClientFromJson(jsonText: String): OAuthResolvedClient {
            val (parsed, _) = try {
                StrictJson.decodeObject(jsonText.encodeToByteArray())
            } catch (e: Exception) {
                throw OAuthClientResolutionException.InvalidClient("invalid client metadata JSON: ${e.message}")
            }
            val clientId = (parsed["client_id"] as? JsonPrimitive)?.takeIf { it.isString }?.contentOrNull
                ?: throw OAuthClientResolutionException.InvalidClient("client metadata missing client_id")
            val metadata = OAuthClientMetadataDocument.decodeValidatedJson(jsonText, expectedClientId = clientId)
            return OAuthResolvedClient(metadata = metadata, keySet = metadata.jwks)
        }
    }
}

/**
 * Authenticates public (`none`) and confidential (`private_key_jwt`) clients at PAR, Token, and Revocation endpoints.
 */
class OAuthClientAssertionValidator(
    private val issuer: String,
    private val keyedDigest: OAuthKeyedDigest,
    private val store: OAuthServerStore,
    private val clockSkewSeconds: Long = 30L,
    private val maxAssertionLifetimeSeconds: Long = 300L,
) {
    companion object {
        const val JWT_BEARER_ASSERTION_TYPE = "urn:ietf:params:oauth:client-assertion-type:jwt-bearer"
    }

    suspend fun authenticate(
        resolvedClient: OAuthResolvedClient,
        clientAssertionType: String?,
        clientAssertion: String?,
        nowEpochSeconds: Long,
    ): OAuthClientKeyBinding? {
        val metadata = resolvedClient.metadata
        if (!metadata.isConfidential) {
            if (clientAssertionType != null || clientAssertion != null) {
                throw OAuthClientResolutionException.InvalidClient("public client must not send client_assertion")
            }
            return null
        }

        if (clientAssertionType != JWT_BEARER_ASSERTION_TYPE || clientAssertion.isNullOrEmpty()) {
            throw OAuthClientResolutionException.InvalidClient(
                "confidential client requires private_key_jwt client_assertion",
            )
        }
        if (clientAssertion.length > 8 * 1024) {
            throw OAuthClientResolutionException.InvalidClient("client_assertion exceeds maximum length")
        }

        val parts = clientAssertion.split('.')
        if (parts.size != 3 || parts.any { it.isEmpty() }) {
            throw OAuthClientResolutionException.InvalidClient("client_assertion must be a 3-segment JWS")
        }
        val headerBytes = runCatching { JwtBase64Url.decode(parts[0], 4 * 1024) }.getOrNull()
            ?: throw OAuthClientResolutionException.InvalidClient("malformed client_assertion header base64url")
        val payloadBytes = runCatching { JwtBase64Url.decode(parts[1], 8 * 1024) }.getOrNull()
            ?: throw OAuthClientResolutionException.InvalidClient("malformed client_assertion payload base64url")
        val sigBytes = runCatching { JwtBase64Url.decode(parts[2], 64) }.getOrNull()
            ?: throw OAuthClientResolutionException.InvalidClient("malformed client_assertion signature")

        val (hdr, hdrKeys) = runCatching { StrictJson.decodeObject(headerBytes) }.getOrNull()
            ?: throw OAuthClientResolutionException.InvalidClient("malformed client_assertion header JSON")
        if ("crit" in hdrKeys || "b64" in hdrKeys) {
            throw OAuthClientResolutionException.InvalidClient("unsupported critical header in client_assertion")
        }
        val alg = (hdr["alg"] as? JsonPrimitive)?.takeIf { it.isString }?.contentOrNull
            ?: throw OAuthClientResolutionException.InvalidClient("client_assertion missing alg")
        if (alg != "ES256" && alg != "ES256K") {
            throw OAuthClientResolutionException.InvalidClient("unsupported client_assertion alg '$alg'")
        }
        if (metadata.tokenEndpointAuthSigningAlg != null && metadata.tokenEndpointAuthSigningAlg != alg) {
            throw OAuthClientResolutionException.InvalidClient("client_assertion alg mismatches client metadata")
        }

        val typ = (hdr["typ"] as? JsonPrimitive)?.takeIf { it.isString }?.contentOrNull
        if (typ != null) {
            val normTyp = typ.lowercase()
            if (normTyp != "jwt" && normTyp != "client-authentication+jwt") {
                throw OAuthClientResolutionException.InvalidClient("rejected client_assertion typ '$typ'")
            }
        }
        val kid = (hdr["kid"] as? JsonPrimitive)?.takeIf { it.isString }?.contentOrNull

        val (claims, _) = runCatching {
            StrictJson.decodeObject(payloadBytes, setOf("exp", "iat", "nbf"))
        }.getOrNull() ?: throw OAuthClientResolutionException.InvalidClient("malformed client_assertion payload JSON")

        val iss = (claims["iss"] as? JsonPrimitive)?.takeIf { it.isString }?.contentOrNull
        val sub = (claims["sub"] as? JsonPrimitive)?.takeIf { it.isString }?.contentOrNull
        if (iss == null || sub == null ||
            !OAuthKeyedDigest.constantTimeEquals(iss, metadata.clientId) ||
            !OAuthKeyedDigest.constantTimeEquals(sub, metadata.clientId)
        ) {
            throw OAuthClientResolutionException.InvalidClient("client_assertion iss and sub must equal client_id")
        }

        val aud = (claims["aud"] as? JsonPrimitive)?.takeIf { it.isString }?.contentOrNull
        if (aud != issuer) {
            throw OAuthClientResolutionException.InvalidClient("client_assertion aud does not match authorization server")
        }

        val jti = (claims["jti"] as? JsonPrimitive)?.takeIf { it.isString }?.contentOrNull
        if (jti.isNullOrEmpty() || jti.length > 256 || jti.any { it.code !in 0x21..0x7E }) {
            throw OAuthClientResolutionException.InvalidClient("client_assertion requires a valid jti")
        }

        val exp = (claims["exp"] as? JsonPrimitive)?.takeIf { !it.isString }?.longOrNull
            ?: throw OAuthClientResolutionException.InvalidClient("client_assertion requires integer exp")
        if (exp <= nowEpochSeconds - clockSkewSeconds) {
            throw OAuthClientResolutionException.InvalidClient("client_assertion has expired")
        }
        if (exp - nowEpochSeconds > maxAssertionLifetimeSeconds + clockSkewSeconds) {
            throw OAuthClientResolutionException.InvalidClient("client_assertion lifetime exceeds maximum")
        }
        val iat = (claims["iat"] as? JsonPrimitive)?.takeIf { !it.isString }?.longOrNull
            ?: throw OAuthClientResolutionException.InvalidClient("client_assertion requires integer iat")
        if (iat > nowEpochSeconds + clockSkewSeconds || exp <= iat || iat < exp - maxAssertionLifetimeSeconds - clockSkewSeconds) {
            throw OAuthClientResolutionException.InvalidClient("client_assertion iat is invalid")
        }
        val nbf = (claims["nbf"] as? JsonPrimitive)?.takeIf { !it.isString }?.longOrNull
        if (nbf != null && nbf > nowEpochSeconds + clockSkewSeconds) {
            throw OAuthClientResolutionException.InvalidClient("client_assertion nbf is in the future")
        }

        val keySet = resolvedClient.keySet
            ?: throw OAuthClientResolutionException.InvalidClient("confidential client has no JWKS")
        val expectedCurve = if (alg == "ES256") ATProtoCurve.P256 else ATProtoCurve.K256
        val candidates = keySet.keys.filter { candidate ->
            val pub = candidate.toPublicKey()
            pub.curve == expectedCurve && (kid == null || candidate.kid == kid)
        }
        val signingInput = "${parts[0]}.${parts[1]}".encodeToByteArray()
        val matchedJwk = candidates.firstOrNull { candidate ->
            SignatureVerificationOptions.JWT.verify(candidate.toPublicKey(), signingInput, sigBytes)
        } ?: throw OAuthClientResolutionException.InvalidClient("client_assertion signature verification failed")

        val jtiDigest = keyedDigest.digest("${metadata.clientId}\u0000$jti", OAuthKeyedDigest.Purpose.REPLAY_JTI)
        val fresh = store.reserveReplay(
            namespace = "client_assertion",
            jtiDigest = jtiDigest,
            nowEpochSeconds = nowEpochSeconds,
            expiresAtEpochSeconds = exp + clockSkewSeconds,
        )
        if (!fresh) {
            throw OAuthClientResolutionException.InvalidClient("client_assertion jti was replayed")
        }

        return OAuthClientKeyBinding(
            keyId = matchedJwk.kid,
            thumbprint = matchedJwk.thumbprint(),
            algorithm = alg,
        )
    }

}

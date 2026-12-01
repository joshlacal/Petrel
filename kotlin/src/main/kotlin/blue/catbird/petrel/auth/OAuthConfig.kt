package blue.catbird.petrel.auth

import blue.catbird.petrel.auth.dpop.DpopProof
import blue.catbird.petrel.auth.oauth.OAuthException
import blue.catbird.petrel.core.crypto.ATProtoCrypto
import blue.catbird.petrel.core.crypto.ATProtoCurve
import blue.catbird.petrel.oauth.scopes.ScopeEncoding
import blue.catbird.petrel.oauth.scopes.ScopeSet
import java.net.URI

/**
 * Signs OAuth 2.1 `private_key_jwt` client assertions (`ES256`).
 */
interface AssertionSigner {
    /** The `kid` placed in the client assertion JOSE header; must match the client metadata JWKS. */
    val keyId: String

    /** Signs the JWS signing input with `ES256`, returning canonical 64-byte low-S `r || s`. */
    suspend fun sign(signingInput: ByteArray): ByteArray
}

/**
 * Software [AssertionSigner] backed by an [ATProtoCrypto.KeyPair] (`P-256` / `ES256`).
 */
class KeyPairAssertionSigner(
    override val keyId: String,
    val keyPair: ATProtoCrypto.KeyPair,
) : AssertionSigner {
    init {
        require(keyPair.curve == ATProtoCurve.P256) { "private_key_jwt AssertionSigner requires a P-256 keypair" }
        require(keyId.isNotEmpty()) { "AssertionSigner keyId must not be empty" }
    }

    override suspend fun sign(signingInput: ByteArray): ByteArray = keyPair.sign(signingInput)
}

/**
 * How an OAuth client authenticates to the authorization server.
 * Evaluated freshly on every request attempt (never cached across retries).
 */
sealed class ClientAuth {
    /** Public client (`token_endpoint_auth_method = "none"`). */
    data object Public : ClientAuth()

    /** Confidential client signing its own `private_key_jwt` assertions (`ES256`). */
    data class PrivateKeyJwt(val signer: AssertionSigner) : ClientAuth()

    /**
     * Confidential client delegating assertion signing to a Client Assertion Backend (CAB)
     * at `{backendUrl}/oauth/client-assertion`.
     */
    data class Cab(
        val backendUrl: String,
        val clientId: String,
    ) : ClientAuth()
}

data class OAuthConfig(
    val clientId: String,
    val redirectUri: String,
    val scope: String = "atproto transition:generic",
    val authorizationEndpoint: String? = null,
    val tokenEndpoint: String? = null,
    val authentication: ClientAuth = ClientAuth.Public,
    val allowLoopback: Boolean = false,
) {
    /**
     * Validates this [OAuthConfig] against AT Protocol OAuth 2.1 client metadata rules.
     */
    fun validate(): ScopeSet {
        val clientOrigin = DpopProof.canonicalOrigin(clientId, allowFragment = false)
            ?: throw OAuthException.InvalidClientId()
        val parsedClient = runCatching { URI(clientId) }.getOrNull()
            ?: throw OAuthException.InvalidClientId()

        val rawAuthority = clientId.substringAfter("://").substringBefore('/').substringBefore('?').substringBefore('#')
        if (rawAuthority.contains(':')) {
            throw OAuthException.InvalidClientId()
        }

        val isDevLoopbackId = parsedClient.scheme.equals("http", ignoreCase = true) &&
            parsedClient.host.equals("localhost", ignoreCase = true)
        if (isDevLoopbackId) {
            val path = parsedClient.rawPath ?: ""
            if ((path.isNotEmpty() && path != "/") || authentication !is ClientAuth.Public) {
                throw OAuthException.InvalidClientId()
            }
            if (!allowLoopback) {
                throw OAuthException.InvalidClientId()
            }
        } else {
            if (!parsedClient.scheme.equals("https", ignoreCase = true) ||
                parsedClient.rawQuery != null ||
                clientOrigin.startsWith("http://") ||
                parsedClient.host.lowercase() in setOf("localhost", "127.0.0.1", "[::1]")
            ) {
                throw OAuthException.InvalidClientId()
            }
        }

        if (authentication is ClientAuth.Cab && authentication.clientId != clientId) {
            throw OAuthException.InvalidClientId()
        }

        val parsedRedirect = runCatching { URI(redirectUri) }.getOrNull()
            ?: throw OAuthException.InvalidRedirectUri()
        if (parsedRedirect.rawUserInfo != null || parsedRedirect.rawFragment != null) {
            throw OAuthException.InvalidRedirectUri()
        }
        val reversedHost = (parsedClient.host ?: throw OAuthException.InvalidClientId())
            .lowercase()
            .split('.')
            .asReversed()
            .joinToString(".")
        val redirScheme = parsedRedirect.scheme?.lowercase() ?: throw OAuthException.InvalidRedirectUri()
        val redirectMatches = when (redirScheme) {
            "https" -> {
                !isDevLoopbackId && DpopProof.canonicalOrigin(redirectUri, allowFragment = false) != null &&
                    parsedRedirect.host?.lowercase() !in setOf("localhost", "127.0.0.1", "[::1]")
            }
            "http" -> {
                isDevLoopbackId && parsedRedirect.host in setOf("127.0.0.1", "[::1]")
            }
            else -> {
                !isDevLoopbackId &&
                    redirScheme == reversedHost &&
                    parsedRedirect.host == null &&
                    (parsedRedirect.rawPath ?: "").startsWith("/") &&
                    !(parsedRedirect.rawPath ?: "").startsWith("//")
            }
        }
        if (!redirectMatches) {
            throw OAuthException.InvalidRedirectUri()
        }
        val query = parsedRedirect.rawQuery
        if (query != null) {
            val reserved = setOf("state", "iss", "code", "error", "error_description", "error_uri")
            for (pair in query.split('&')) {
                if (pair.isEmpty()) continue
                val key = java.net.URLDecoder.decode(pair.substringBefore('='), Charsets.UTF_8)
                if (key in reserved) {
                    throw OAuthException.InvalidRedirectUri()
                }
            }
        }

        val parsedScope = try {
            ScopeSet.parse(scope)
        } catch (_: Exception) {
            throw OAuthException.InvalidScope()
        }
        if (!parsedScope.includesAtproto()) {
            throw OAuthException.InvalidScope()
        }
        return parsedScope
    }

    fun withLoopbackDevelopment(): OAuthConfig = copy(allowLoopback = true)

    companion object {
        fun validated(
            clientId: String,
            redirectUri: String,
            scope: String = "atproto transition:generic",
            authentication: ClientAuth = ClientAuth.Public,
            allowLoopback: Boolean = false,
        ): OAuthConfig {
            val cfg = OAuthConfig(
                clientId = clientId,
                redirectUri = redirectUri,
                scope = scope,
                authentication = authentication,
                allowLoopback = allowLoopback,
            )
            cfg.validate()
            return cfg
        }

        fun loopback(
            port: Int,
            path: String = "/callback",
            scope: String = "atproto transition:generic",
        ): OAuthConfig {
            if (port !in 1..65535 || !path.startsWith("/") || path.startsWith("//")) {
                throw OAuthException.InvalidRedirectUri()
            }
            val redirect = "http://127.0.0.1:$port$path"
            val encRedirect = ScopeEncoding.encodeUriComponent(redirect)
            val encScope = ScopeEncoding.encodeUriComponent(scope)
            val clientId = "http://localhost?redirect_uri=$encRedirect&scope=$encScope"
            return validated(
                clientId = clientId,
                redirectUri = redirect,
                scope = scope,
                authentication = ClientAuth.Public,
                allowLoopback = true,
            )
        }
    }
}

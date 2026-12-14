package blue.catbird.petrel.auth.oauth

import blue.catbird.petrel.auth.dpop.DpopProof
import blue.catbird.petrel.network.SsrfHostPolicy
import java.net.URI
import kotlinx.serialization.Serializable

enum class ClientAuthenticationMethod(val wireValue: String) {
    Public("none"),
    PrivateKeyJwt("private_key_jwt"),
}

enum class MetadataDocument(val wellKnownName: String) {
    ProtectedResource("oauth-protected-resource"),
    AuthorizationServer("oauth-authorization-server"),
}

sealed class OAuthMetadataException(message: String, cause: Throwable? = null) : Exception(message, cause) {
    class InvalidOrigin : OAuthMetadataException("expected a canonical HTTPS or loopback HTTP origin")
    class IssuerMismatch : OAuthMetadataException("metadata issuer differs from the discovery origin")
    class ResourceMismatch : OAuthMetadataException("metadata resource differs from the discovery origin")
    data class AuthorizationServerCount(val count: Int) :
        OAuthMetadataException("protected resource metadata names $count authorization servers, expected one")
    data class InvalidEndpoint(val endpointName: String) :
        OAuthMetadataException("invalid or missing OAuth endpoint: $endpointName")
    data class MissingValue(val field: String, val value: String) :
        OAuthMetadataException("metadata field $field is missing required value $value")
    data class ForbiddenValue(val field: String, val value: String) :
        OAuthMetadataException("metadata field $field contains forbidden value $value")
    data class RequirementNotMet(val field: String) :
        OAuthMetadataException("metadata does not declare required capability $field")
    class ResourceNotProtected :
        OAuthMetadataException("authorization server does not claim the protected resource")
    data class UnexpectedStatus(val document: MetadataDocument, val status: Int) :
        OAuthMetadataException("${document.name} metadata returned HTTP $status, expected 200")
    data class InvalidContentType(val document: MetadataDocument) :
        OAuthMetadataException("${document.name} metadata was not served as application/json")
    data class MalformedDocument(val document: MetadataDocument) :
        OAuthMetadataException("${document.name} metadata document is malformed")
    data class Transport(val document: MetadataDocument, override val cause: Throwable? = null) :
        OAuthMetadataException("${document.name} metadata request failed", cause)
}

internal object OAuthOriginPolicy {

    fun isCanonicalLoopbackOriginOrUrl(urlString: String): Boolean {
        val sep = urlString.indexOf("://")
        if (sep <= 0) return false
        val rest = urlString.substring(sep + 3)
        val authEnd = rest.indexOfFirst { it == '/' || it == '?' || it == '#' }
        val authority = if (authEnd >= 0) rest.substring(0, authEnd) else rest
        val rawHost = if (authority.startsWith('[')) {
            val end = authority.indexOf(']')
            if (end < 0) return false
            authority.substring(0, end + 1)
        } else {
            authority.substringBefore(':')
        }
        return rawHost.lowercase() in setOf("localhost", "127.0.0.1", "[::1]")
    }

    /**
     * Validates an OAuth endpoint URL (no userinfo, no fragment, canonical scheme/host, SSRF check,
     * and loopback allowed only when [allowLoopback] is `true`).
     */
    fun validateEndpointUrl(input: String, allowLoopback: Boolean): String? {
        if (input.any { it.code <= 0x20 || it.code == 0x7F || it == '\\' }) return null
        val sep = input.indexOf("://")
        if (sep <= 0) return null
        val schemeRaw = input.substring(0, sep)
        if (schemeRaw != schemeRaw.lowercase()) return null

        val rest = input.substring(sep + 3)
        val authEnd = rest.indexOfFirst { it == '/' || it == '?' || it == '#' }
        val authority = if (authEnd >= 0) rest.substring(0, authEnd) else rest
        if (authority.isEmpty() || authority.contains('@')) return null

        val rawHost = if (authority.startsWith('[')) {
            val end = authority.indexOf(']')
            if (end < 0) return null
            authority.substring(0, end + 1)
        } else {
            authority.substringBefore(':')
        }
        if (rawHost.isEmpty() || DpopProof.isNonCanonicalLocalhost(rawHost)) return null

        val origin = DpopProof.canonicalOrigin(input, allowFragment = false) ?: return null
        val isLoop = isCanonicalLoopbackOriginOrUrl(input)
        if (isLoop && !allowLoopback) return null

        val unbracketed = rawHost.lowercase().removePrefix("[").removeSuffix("]")
        // Remote OAuth endpoints must use DNS names, not raw IP literals (except canonical loopback when allowed)
        if (!isLoop && (SsrfHostPolicy.parseIpv4Literal(unbracketed) != null || SsrfHostPolicy.parseIpv6Literal(unbracketed) != null)) {
            return null
        }

        val uri = runCatching { URI(input) }.getOrNull() ?: return null
        if (uri.rawFragment != null || uri.rawUserInfo != null) return null
        // Preserve path and query
        val path = uri.rawPath?.takeIf { it.isNotEmpty() } ?: "/"
        val query = uri.rawQuery?.let { "?$it" } ?: ""
        return "$origin$path$query"
    }

    fun requireCanonicalOrigin(input: String): String {
        if (input.any { it.code <= 0x20 || it.code == 0x7F || it == '\\' }) {
            throw OAuthMetadataException.InvalidOrigin()
        }
        val sep = input.indexOf("://")
        if (sep <= 0) throw OAuthMetadataException.InvalidOrigin()
        val scheme = input.substring(0, sep)
        if (scheme != scheme.lowercase()) throw OAuthMetadataException.InvalidOrigin()
        val rest = input.substring(sep + 3)
        if (rest.isEmpty() || rest.any { it == '/' || it == '?' || it == '#' || it == '@' }) {
            throw OAuthMetadataException.InvalidOrigin()
        }
        val rawHost = if (rest.startsWith('[')) {
            val end = rest.indexOf(']')
            if (end < 0) throw OAuthMetadataException.InvalidOrigin()
            rest.substring(0, end + 1)
        } else {
            rest.substringBefore(':')
        }
        if (rawHost != rawHost.lowercase()) {
            throw OAuthMetadataException.InvalidOrigin()
        }
        val isLoop = isCanonicalLoopbackOriginOrUrl(input)
        val unbracketed = rawHost.removePrefix("[").removeSuffix("]")
        if (!isLoop && (SsrfHostPolicy.parseIpv4Literal(unbracketed) != null || SsrfHostPolicy.parseIpv6Literal(unbracketed) != null)) {
            throw OAuthMetadataException.InvalidOrigin()
        }
        val canonical = DpopProof.canonicalOrigin(input, allowFragment = false)
            ?: throw OAuthMetadataException.InvalidOrigin()
        if (canonical != input) {
            throw OAuthMetadataException.InvalidOrigin()
        }
        return canonical
    }
}

@Serializable
data class ProtectedResourceMetadata(
    val resource: String,
    val authorization_servers: List<String> = emptyList(),
) {
    fun validate(resourceOrigin: String): String {
        val canonicalResource = OAuthOriginPolicy.requireCanonicalOrigin(resourceOrigin)
        if (resource != canonicalResource) {
            throw OAuthMetadataException.ResourceMismatch()
        }
        if (authorization_servers.size != 1) {
            throw OAuthMetadataException.AuthorizationServerCount(authorization_servers.size)
        }
        val issuer = authorization_servers[0]
        val canonicalIssuer = OAuthOriginPolicy.requireCanonicalOrigin(issuer)
        if (OAuthOriginPolicy.isCanonicalLoopbackOriginOrUrl(canonicalIssuer) &&
            !OAuthOriginPolicy.isCanonicalLoopbackOriginOrUrl(canonicalResource)
        ) {
            throw OAuthMetadataException.InvalidOrigin()
        }
        return canonicalIssuer
    }
}

@Serializable
data class AuthorizationServerMetadata(
    val issuer: String,
    val authorization_endpoint: String? = null,
    val token_endpoint: String? = null,
    val pushed_authorization_request_endpoint: String? = null,
    val revocation_endpoint: String? = null,
    val atproto_device_delegation_endpoint: String? = null,
    val response_types_supported: List<String> = emptyList(),
    val grant_types_supported: List<String> = emptyList(),
    val code_challenge_methods_supported: List<String> = emptyList(),
    val token_endpoint_auth_methods_supported: List<String> = emptyList(),
    val token_endpoint_auth_signing_alg_values_supported: List<String> = emptyList(),
    val scopes_supported: List<String> = emptyList(),
    val dpop_signing_alg_values_supported: List<String> = emptyList(),
    val authorization_response_iss_parameter_supported: Boolean? = null,
    val require_pushed_authorization_requests: Boolean? = null,
    val client_id_metadata_document_supported: Boolean? = null,
    val require_request_uri_registration: Boolean? = null,
    val protected_resources: List<String>? = null,
) {
    fun validate(
        expectedIssuer: String,
        clientAuth: ClientAuthenticationMethod,
    ): ValidatedAuthorizationServer {
        val canonicalIssuer = OAuthOriginPolicy.requireCanonicalOrigin(issuer)
        if (canonicalIssuer != expectedIssuer) {
            throw OAuthMetadataException.IssuerMismatch()
        }
        val allowLoopback = OAuthOriginPolicy.isCanonicalLoopbackOriginOrUrl(canonicalIssuer)

        fun requireEndpoint(raw: String?, fieldName: String): String {
            val v = raw ?: throw OAuthMetadataException.InvalidEndpoint(fieldName)
            return OAuthOriginPolicy.validateEndpointUrl(v, allowLoopback = allowLoopback)
                ?: throw OAuthMetadataException.InvalidEndpoint(fieldName)
        }

        val authEndpoint = requireEndpoint(authorization_endpoint, "authorization_endpoint")
        val tokEndpoint = requireEndpoint(token_endpoint, "token_endpoint")
        val parEndpoint = requireEndpoint(pushed_authorization_request_endpoint, "pushed_authorization_request_endpoint")
        val revEndpoint = revocation_endpoint?.let { requireEndpoint(it, "revocation_endpoint") }
        val delegEndpoint = atproto_device_delegation_endpoint?.let { raw ->
            val validated = requireEndpoint(raw, OAuthDeviceDelegation.METADATA_ENDPOINT_FIELD)
            val parsedUri = runCatching { URI(validated) }.getOrNull()
                ?: throw OAuthMetadataException.InvalidEndpoint(OAuthDeviceDelegation.METADATA_ENDPOINT_FIELD)
            if (parsedUri.rawQuery != null) {
                throw OAuthMetadataException.InvalidEndpoint(OAuthDeviceDelegation.METADATA_ENDPOINT_FIELD)
            }
            validated
        }

        protected_resources?.forEach { item ->
            val canon = OAuthOriginPolicy.requireCanonicalOrigin(item)
            if (!allowLoopback && OAuthOriginPolicy.isCanonicalLoopbackOriginOrUrl(canon)) {
                throw OAuthMetadataException.InvalidOrigin()
            }
        }

        validateCapabilities(clientAuth)

        return ValidatedAuthorizationServer(
            metadata = this,
            authorizationEndpoint = authEndpoint,
            tokenEndpoint = tokEndpoint,
            parEndpoint = parEndpoint,
            revocationEndpoint = revEndpoint,
            deviceDelegationEndpoint = delegEndpoint,
        )
    }

    private fun validateCapabilities(clientAuth: ClientAuthenticationMethod) {
        fun requireValue(items: List<String>, field: String, value: String) {
            if (value !in items) throw OAuthMetadataException.MissingValue(field, value)
        }

        requireValue(response_types_supported, "response_types_supported", "code")
        requireValue(grant_types_supported, "grant_types_supported", "authorization_code")
        requireValue(grant_types_supported, "grant_types_supported", "refresh_token")
        requireValue(code_challenge_methods_supported, "code_challenge_methods_supported", "S256")
        requireValue(token_endpoint_auth_methods_supported, "token_endpoint_auth_methods_supported", clientAuth.wireValue)

        val algField = "token_endpoint_auth_signing_alg_values_supported"
        if ("none" in token_endpoint_auth_signing_alg_values_supported) {
            throw OAuthMetadataException.ForbiddenValue(algField, "none")
        }
        if (clientAuth == ClientAuthenticationMethod.PrivateKeyJwt) {
            requireValue(token_endpoint_auth_signing_alg_values_supported, algField, "ES256")
        }

        requireValue(scopes_supported, "scopes_supported", "atproto")
        requireValue(dpop_signing_alg_values_supported, "dpop_signing_alg_values_supported", "ES256")

        val flags = listOf(
            (authorization_response_iss_parameter_supported == true) to "authorization_response_iss_parameter_supported",
            (require_pushed_authorization_requests == true) to "require_pushed_authorization_requests",
            (client_id_metadata_document_supported == true) to "client_id_metadata_document_supported",
            (require_request_uri_registration != false) to "require_request_uri_registration",
        )
        for ((ok, field) in flags) {
            if (!ok) throw OAuthMetadataException.RequirementNotMet(field)
        }
    }
}

data class ValidatedAuthorizationServer(
    val metadata: AuthorizationServerMetadata,
    val authorizationEndpoint: String,
    val tokenEndpoint: String,
    val parEndpoint: String,
    val revocationEndpoint: String?,
    val deviceDelegationEndpoint: String? = null,
) {
    val issuer: String get() = metadata.issuer

    val validatedDeviceDelegationEndpoint: String?
        get() = deviceDelegationEndpoint?.takeIf {
            OAuthDeviceDelegation.GRANT_TYPE in metadata.grant_types_supported
        }

    val supportsDeviceDelegation: Boolean
        get() = validatedDeviceDelegationEndpoint != null

    fun validatesResource(resourceOrigin: String) {
        OAuthOriginPolicy.requireCanonicalOrigin(resourceOrigin)
        val pr = metadata.protected_resources
        if (pr != null && resourceOrigin !in pr) {
            throw OAuthMetadataException.ResourceNotProtected()
        }
    }

    fun validatesResourceStrict(resourceOrigin: String) {
        OAuthOriginPolicy.requireCanonicalOrigin(resourceOrigin)
        if (metadata.issuer == resourceOrigin) {
            validatesResource(resourceOrigin)
            return
        }
        val pr = metadata.protected_resources
        if (pr == null || resourceOrigin !in pr) {
            throw OAuthMetadataException.ResourceNotProtected()
        }
    }
}

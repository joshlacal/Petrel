package blue.catbird.petrel.auth.service

import blue.catbird.petrel.auth.AccountStatusException
import blue.catbird.petrel.client.ATProtoClient
import blue.catbird.petrel.core.types.NSID
import blue.catbird.petrel.generated.ComAtprotoServerGetServiceAuthParameters
import blue.catbird.petrel.generated.getServiceAuth
import java.time.Instant
import kotlinx.serialization.Serializable
import kotlinx.serialization.json.Json

/**
 * Verified-shape inter-service authentication JWT returned by `com.atproto.server.getServiceAuth`.
 *
 * The raw [token] is omitted from [toString] so bearer tokens are never leaked into logs.
 */
data class ServiceAuthToken(
    val token: String,
    val claims: ServiceJwtClaims,
) {
    val issuer: String get() = claims.iss
    val audience: String get() = claims.aud
    val lexiconMethod: String? get() = claims.lxm
    val expiresAtEpochSeconds: Long get() = claims.exp

    fun bearerAuthorizationHeader(): String = ServiceJwt.bearerAuthorization(token)

    override fun toString(): String =
        "ServiceAuthToken(iss=${claims.iss}, aud=${claims.aud}, lxm=${claims.lxm}, exp=${claims.exp})"
}

/**
 * Errors raised while requesting or validating a service-auth token via `com.atproto.server.getServiceAuth`.
 */
sealed class ServiceAuthRequestException(message: String, cause: Throwable? = null) :
    Exception(message, cause) {
    class InvalidAudience(detail: String) : ServiceAuthRequestException(detail)
    class InvalidLexiconMethod(detail: String) : ServiceAuthRequestException(detail)
    class InvalidLifetime(detail: String) : ServiceAuthRequestException(detail)
    data class HttpError(
        val statusCode: Int,
        val errorName: String? = null,
        val serverMessage: String? = null,
    ) : ServiceAuthRequestException(
        buildString {
            append("com.atproto.server.getServiceAuth failed with HTTP $statusCode")
            if (!errorName.isNullOrBlank()) append(" ($errorName)")
            if (!serverMessage.isNullOrBlank()) append(": $serverMessage")
        },
    )

    class MalformedResponse(detail: String, cause: Throwable? = null) :
        ServiceAuthRequestException(detail, cause)

    class ClaimMismatch(detail: String) : ServiceAuthRequestException(detail)
}

@Serializable
private data class ServiceAuthErrorPayload(
    val error: String? = null,
    val message: String? = null,
)

private val SERVICE_AUTH_ERROR_JSON = Json { ignoreUnknownKeys = true }

/**
 * Requests a short-lived inter-service authentication JWT from the active account's PDS via
 * `com.atproto.server.getServiceAuth`, validates its structure, and confirms that the issued
 * `aud` and `lxm` claims match the requested values.
 *
 * @param audience Target service DID or `did#serviceFragment` (e.g. `did:web:groups.example#atgrp`).
 * @param lexiconMethod Optional XRPC NSID to bind the token to (`lxm` claim).
 * @param lifetimeSeconds Optional lifetime in seconds (`1..3600`). When omitted, the PDS default (60s) applies.
 * @param nowEpochSeconds Reference clock used when computing `exp` from [lifetimeSeconds].
 */
suspend fun ATProtoClient.getServiceAuthToken(
    audience: String,
    lexiconMethod: String? = null,
    lifetimeSeconds: Long? = null,
    nowEpochSeconds: Long = Instant.now().epochSecond,
): ServiceAuthToken {
    if (ServiceAuthSyntax.splitDidReference(audience, allowDevelopmentHosts = true) == null) {
        throw ServiceAuthRequestException.InvalidAudience(
            "service auth audience must be a DID with an optional #service fragment",
        )
    }
    val parsedLxm = lexiconMethod?.let {
        try {
            NSID.parse(it)
        } catch (e: IllegalArgumentException) {
            throw ServiceAuthRequestException.InvalidLexiconMethod("invalid lexicon method '$it'")
        }
    }
    val exp = lifetimeSeconds?.let { ttl ->
        if (ttl !in 1L..ServiceJwt.MAXIMUM_LIFETIME_SECONDS) {
            throw ServiceAuthRequestException.InvalidLifetime(
                "service auth lifetime must be in 1..${ServiceJwt.MAXIMUM_LIFETIME_SECONDS} seconds",
            )
        }
        try {
            Math.addExact(nowEpochSeconds, ttl)
        } catch (_: ArithmeticException) {
            throw ServiceAuthRequestException.InvalidLifetime("service auth expiry overflows 64-bit epoch seconds")
        }
    }

    val response = com.atproto.server.getServiceAuth(
        ComAtprotoServerGetServiceAuthParameters(
            aud = audience,
            exp = exp,
            lxm = parsedLxm,
        ),
    )

    if (response.responseCode !in 200..299) {
        AccountStatusException.fromXrpcErrorBody(response.errorBody)?.let { throw it }
        val err = response.errorBody?.let { raw ->
            runCatching { SERVICE_AUTH_ERROR_JSON.decodeFromString(ServiceAuthErrorPayload.serializer(), raw) }.getOrNull()
        }
        throw ServiceAuthRequestException.HttpError(
            statusCode = response.responseCode,
            errorName = err?.error,
            serverMessage = err?.message,
        )
    }

    val rawToken = response.data?.token?.takeIf { it.isNotEmpty() }
        ?: throw ServiceAuthRequestException.MalformedResponse("getServiceAuth response missing token")

    val inspection = try {
        inspectServiceAuthResponseJwt(rawToken)
    } catch (e: ServiceAuthException) {
        throw ServiceAuthRequestException.MalformedResponse(
            "PDS returned malformed service auth token: ${e.message}",
            e,
        )
    }

    if (inspection.claims.aud != audience) {
        throw ServiceAuthRequestException.ClaimMismatch(
            "service auth token aud '${inspection.claims.aud}' does not match requested '$audience'",
        )
    }
    if (lexiconMethod != null && inspection.claims.lxm != lexiconMethod) {
        throw ServiceAuthRequestException.ClaimMismatch(
            "service auth token lxm '${inspection.claims.lxm}' does not match requested '$lexiconMethod'",
        )
    }

    return ServiceAuthToken(token = rawToken, claims = inspection.claims)
}

/**
 * Inspects a returned service-auth JWT, allowing development/test DIDs (such as `did:web:localhost`)
 * in addition to production DIDs so loopback test PDSes work identically.
 */
private fun inspectServiceAuthResponseJwt(compact: String): ServiceJwtInspection {
    val parsed = ServiceJwt.parse(compact, allowDerSignature = false)
    if (!ServiceJwt.isAllowedAlgorithm(parsed.header.alg)) {
        throw ServiceAuthException.UnsupportedAlgorithm(parsed.header.alg)
    }
    ServiceJwt.shapeFailure(parsed, allowDevelopmentDids = true)?.let { throw it }
    return ServiceJwtInspection(
        issuer = parsed.claims.iss,
        algorithm = parsed.header.alg,
        claims = parsed.claims,
        tokenType = parsed.header.typ,
        keyId = parsed.header.kid,
    )
}

/**
 * Configures the `atproto-proxy` service DID reference (e.g. `did:web:groups.example#atgrp`)
 * for all XRPC endpoints under [namespacePrefix] (e.g. `org.atgrp`).
 */
fun ATProtoClient.setServiceProxy(serviceRef: String, namespacePrefix: String) {
    require(ServiceAuthSyntax.splitDidReference(serviceRef, allowDevelopmentHosts = true) != null) {
        "Invalid atproto-proxy service reference: $serviceRef"
    }
    setServiceDID(serviceRef, namespacePrefix)
}

/**
 * Returns the configured `atproto-proxy` service DID reference for [endpoint], if any.
 */
suspend fun ATProtoClient.serviceProxy(endpoint: String): String? =
    networkService.getServiceDID(endpoint)

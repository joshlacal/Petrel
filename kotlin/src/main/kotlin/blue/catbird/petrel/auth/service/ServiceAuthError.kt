package blue.catbird.petrel.auth.service

/**
 * Why a request's AT Protocol service authentication was refused.
 * Every variant maps to the reference implementation's XRPC error name via [xrpcErrorName].
 */
sealed class ServiceAuthException(
    val xrpcErrorName: String,
    val xrpcMessage: String,
    val internalDetail: String? = null,
    cause: Throwable? = null,
) : Exception("$xrpcErrorName: $xrpcMessage", cause) {

    val httpStatus: Int get() = 401

    class MissingAuthorization : ServiceAuthException(
        xrpcErrorName = "MissingJwt",
        xrpcMessage = "missing jwt",
    ) {
        override fun equals(other: Any?): Boolean = other is MissingAuthorization
        override fun hashCode(): Int = MissingAuthorization::class.hashCode()
    }

    class UnsupportedAuthorizationScheme : ServiceAuthException(
        xrpcErrorName = "MissingJwt",
        xrpcMessage = "authorization header is not a bearer token",
    ) {
        override fun equals(other: Any?): Boolean = other is UnsupportedAuthorizationScheme
        override fun hashCode(): Int = UnsupportedAuthorizationScheme::class.hashCode()
    }

    data class MalformedToken(val detail: String) : ServiceAuthException(
        xrpcErrorName = "BadJwt",
        xrpcMessage = "poorly formatted jwt: $detail",
    )

    data class DisallowedTokenType(val tokenType: String) : ServiceAuthException(
        xrpcErrorName = "BadJwtType",
        xrpcMessage = "invalid jwt type \"$tokenType\"",
    )

    class Expired : ServiceAuthException(
        xrpcErrorName = "JwtExpired",
        xrpcMessage = "jwt expired",
    ) {
        override fun equals(other: Any?): Boolean = other is Expired
        override fun hashCode(): Int = Expired::class.hashCode()
    }

    data class ExcessiveLifetime(val maximumSecs: Long) : ServiceAuthException(
        xrpcErrorName = "BadJwt",
        xrpcMessage = "jwt lifetime exceeds $maximumSecs seconds",
    )

    data class AudienceMismatch(val actual: String) : ServiceAuthException(
        xrpcErrorName = "BadJwtAudience",
        xrpcMessage = "jwt audience does not match service did",
    )

    data class LexiconMethodMismatch(
        val expected: String?,
        val actual: String?,
    ) : ServiceAuthException(
        xrpcErrorName = "BadJwtLexiconMethod",
        xrpcMessage = run {
            val wanted = expected?.let { " must match: $it" } ?: ""
            if (actual == null) {
                "missing jwt lexicon method (\"lxm\").$wanted"
            } else {
                "bad jwt lexicon method (\"lxm\").$wanted"
            }
        },
    )

    data class InvalidIssuer(val issuer: String) : ServiceAuthException(
        xrpcErrorName = "BadJwtIss",
        xrpcMessage = "jwt iss is not a valid did",
    )

    data class KeyNotAccepted(val keyId: String) : ServiceAuthException(
        xrpcErrorName = "BadJwt",
        xrpcMessage = "jwt signing key $keyId is not accepted by this service",
    )

    data class UnsupportedAlgorithm(val algorithm: String) : ServiceAuthException(
        xrpcErrorName = "BadJwtSignature",
        xrpcMessage = "unsupported jwt algorithm \"$algorithm\"",
    )

    data class KeyResolutionFailed(
        val did: String,
        val keyId: String,
        val reason: String,
    ) : ServiceAuthException(
        xrpcErrorName = "BadJwtSignature",
        xrpcMessage = "could not resolve signing key $keyId of $did",
        internalDetail = reason,
    )

    class InvalidSignature : ServiceAuthException(
        xrpcErrorName = "BadJwtSignature",
        xrpcMessage = "jwt signature does not match jwt issuer",
    ) {
        override fun equals(other: Any?): Boolean = other is InvalidSignature
        override fun hashCode(): Int = InvalidSignature::class.hashCode()
    }

    data class MissingClaim(val claimName: String) : ServiceAuthException(
        xrpcErrorName = "BadJwt",
        xrpcMessage = "jwt is missing required claim \"$claimName\"",
    )

    class Replayed : ServiceAuthException(
        xrpcErrorName = "BadJwt",
        xrpcMessage = "jwt was already used",
    ) {
        override fun equals(other: Any?): Boolean = other is Replayed
        override fun hashCode(): Int = Replayed::class.hashCode()
    }

    data class ReplayStoreFailed(val reason: String) : ServiceAuthException(
        xrpcErrorName = "BadJwt",
        xrpcMessage = "could not check jwt for reuse",
        internalDetail = reason,
    )
}

typealias ServiceAuthError = ServiceAuthException

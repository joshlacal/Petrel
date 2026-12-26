package blue.catbird.petrel.auth.space

import blue.catbird.petrel.core.types.SpaceRef
import kotlinx.serialization.Serializable
import kotlinx.serialization.json.Json

/**
 * Typed errors for the ATProto Spaces runtime (`at:space/<authority>/<type>/<skey>`).
 *
 * Exception messages never include bearer JWTs, credential tokens, private keys, or MAC secrets.
 */
sealed class SpaceException(message: String, cause: Throwable? = null) : Exception(message, cause) {
    class InvalidUri(detail: String) : SpaceException(detail)
    class LegacySpaceUriRejected(uri: String) : SpaceException("legacy alpha space URI is not accepted: $uri")
    class InvalidDid(detail: String) : SpaceException(detail)
    class InvalidNsid(detail: String) : SpaceException(detail)
    class InvalidRecordKey(detail: String) : SpaceException(detail)
    class InvalidTid(detail: String) : SpaceException(detail)
    class InvalidCid(detail: String) : SpaceException(detail)

    class InvalidTokenFormat : SpaceException("invalid compact JWT token format")
    class UnsupportedTokenType(typ: String) : SpaceException("unsupported space JWT typ '$typ'")
    class UnsupportedAlgorithm(alg: String) : SpaceException("unsupported space JWT alg '$alg'")
    class InvalidSignature : SpaceException("invalid cryptographic signature")
    class InvalidSignatureHeader(detail: String) : SpaceException(detail)
    class UnsupportedSignatureComponent(detail: String) : SpaceException(detail)
    data class InvalidAudience(val expected: String, val actual: String) :
        SpaceException("audience mismatch: expected '$expected', got '$actual'")
    class InvalidSubject(detail: String) : SpaceException(detail)
    class InvalidTimestamp(detail: String) : SpaceException(detail)
    data class TokenExpired(val now: Long, val exp: Long) :
        SpaceException("token expired (exp=$exp, now=$now)")
    data class TokenNotYetValid(val now: Long, val iat: Long) :
        SpaceException("token not yet valid (iat=$iat, now=$now)")
    data class TokenLifetimeTooLong(val lifetime: Long, val max: Long) :
        SpaceException("token lifetime ${lifetime}s exceeds maximum ${max}s")

    class MalformedHeader(detail: String) : SpaceException(detail)
    class MalformedPayload(detail: String) : SpaceException(detail)
    class MissingHeader(name: String) : SpaceException("missing required header '$name'")

    class InvalidKeyMaterial(detail: String) : SpaceException(detail)
    class InvalidKemKey(detail: String) : SpaceException(detail)
    class KemFailure(detail: String, cause: Throwable? = null) : SpaceException(detail, cause)
    class InvalidAcceptSignature(detail: String) : SpaceException(detail)
    class InvalidMacHeader(detail: String) : SpaceException(detail)
    class MacMismatch : SpaceException("space MAC verification failed")

    class InvalidArchive(detail: String) : SpaceException(detail)
    data class ArchiveTooLarge(val actual: Int, val max: Int) :
        SpaceException("STAR archive size $actual exceeds limit $max")
    class BlobNotSupported(detail: String) : SpaceException(detail)
    class InvalidCbor(detail: String, cause: Throwable? = null) : SpaceException(detail, cause)
    class UnsafeInteger(detail: String) : SpaceException("integer outside ATProto safe range: $detail")
    data class DataHashMismatch(val expected: String, val actual: String) :
        SpaceException("space data hash mismatch: expected $expected, got $actual")

    class DidDocumentNotFound(did: String) : SpaceException("DID document not found for $did")
    class DidResolutionFailed(detail: String, cause: Throwable? = null) : SpaceException(detail, cause)
    class SigningKeyNotFound(detail: String) : SpaceException(detail)
    class Configuration(detail: String) : SpaceException(detail)
    class KeyMismatch : SpaceException("space credential key binding mismatch")

    class Unauthorized(detail: String) : SpaceException(detail)
    class SpaceNotFound(space: String) : SpaceException("space not found: $space")
    class SpaceDeleted(space: String) : SpaceException("space deleted: $space")
    class RepoDeactivated(space: String, detail: String? = null) :
        SpaceException(detail ?: "space authority repository is deactivated: $space")
    class RepoTakendown(space: String, detail: String? = null) :
        SpaceException(detail ?: "space authority repository has been taken down: $space")
    data class TokenRejected(val space: String, val detail: String? = null) :
        SpaceException(detail ?: "token rejected for space $space")
    data class AuthorizationRefused(val space: String, val detail: String? = null) :
        SpaceException(detail ?: "space authorization refused for $space")
    class InvalidDelegationToken(detail: String? = null) :
        SpaceException(detail ?: "invalid space delegation token")
    class InvalidClientAttestation(detail: String? = null) :
        SpaceException(detail ?: "invalid space client attestation")
    data class TooManyRequests(val retryAfterSeconds: Long? = null) :
        SpaceException("space host rate limited request")
    class InvalidationDuringExchange : SpaceException("space credential invalidated during exchange")
    class Transport(detail: String, cause: Throwable? = null) : SpaceException(detail, cause)
    data class HttpStatus(
        val statusCode: Int,
        val error: String? = null,
        val detail: String? = null,
    ) : SpaceException(
        buildString {
            append("space host returned HTTP $statusCode")
            if (!error.isNullOrBlank()) append(" ($error)")
            if (!detail.isNullOrBlank()) append(": $detail")
        },
    )
    class Storage(detail: String) : SpaceException(detail)
}

internal object SpaceErrorClassifier {
    const val CREDENTIAL_REVOKED_ERROR = "CredentialRevoked"
    const val INVALID_SPACE_MAC_ERROR = "InvalidSpaceMac"

    private val LENIENT_JSON = Json { ignoreUnknownKeys = true }

    @Serializable
    internal data class XrpcErrorPayload(
        val error: String? = null,
        val message: String? = null,
    )

    internal fun parsePayload(body: ByteArray): XrpcErrorPayload? {
        if (body.isEmpty()) return null
        return runCatching {
            LENIENT_JSON.decodeFromString(XrpcErrorPayload.serializer(), body.decodeToString())
        }.getOrNull()
    }

    fun isCredentialRevoked(statusCode: Int, body: ByteArray): Boolean {
        if (statusCode != 401) return false
        return parsePayload(body)?.error == CREDENTIAL_REVOKED_ERROR
    }

    fun isInvalidSpaceMac(statusCode: Int, body: ByteArray): Boolean {
        if (statusCode != 400) return false
        return parsePayload(body)?.error == INVALID_SPACE_MAC_ERROR
    }

    fun classifyAuthorizeSpaceSyncError(
        space: SpaceRef,
        statusCode: Int,
        body: ByteArray,
        retryAfterSeconds: Long? = null,
    ): SpaceException {
        val parsed = parsePayload(body)
        val errorName = parsed?.error
        val detail = parsed?.message
        val spaceStr = space.value

        return when {
            errorName == "RepoDeactivated" -> SpaceException.RepoDeactivated(spaceStr, detail)
            errorName == "RepoTakendown" -> SpaceException.RepoTakendown(spaceStr, detail)
            errorName == "InvalidDelegationToken" -> SpaceException.InvalidDelegationToken(detail)
            errorName == "InvalidClientAttestation" -> SpaceException.InvalidClientAttestation(detail)
            statusCode == 410 || errorName == "SpaceDeleted" -> SpaceException.SpaceDeleted(spaceStr)
            statusCode == 404 || errorName == "SpaceNotFound" -> SpaceException.SpaceNotFound(spaceStr)
            statusCode == 401 || errorName == "InvalidToken" || errorName == "ExpiredToken" ||
                errorName == CREDENTIAL_REVOKED_ERROR ->
                SpaceException.TokenRejected(spaceStr, detail ?: errorName)
            statusCode == 403 || errorName == "NotAuthorized" || errorName == "AccountNotAuthorized" ||
                errorName == "AppNotAuthorized" || errorName == "AuthorizationRefused" ->
                SpaceException.AuthorizationRefused(spaceStr, detail ?: errorName)
            statusCode == 429 -> SpaceException.TooManyRequests(retryAfterSeconds)
            else -> SpaceException.HttpStatus(statusCode, errorName, detail)
        }
    }
}

internal fun parseSpaceRefStrict(raw: String): SpaceRef {
    if (SpaceRef.fromLegacySpaceUri(raw) != null) {
        throw SpaceException.LegacySpaceUriRejected(raw)
    }
    return try {
        SpaceRef.parse(raw)
    } catch (e: IllegalArgumentException) {
        throw SpaceException.InvalidUri(e.message ?: "invalid space ref '$raw'")
    }
}

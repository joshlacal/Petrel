package blue.catbird.petrel.groups

import blue.catbird.petrel.auth.AccountStatusException
import kotlinx.serialization.Serializable
import kotlinx.serialization.json.Json

/**
 * Typed errors raised by [GroupHostClient] operations.
 *
 * Exception messages never include bearer tokens, refresh tokens, DPoP proofs, or client assertions.
 */
sealed class GroupHostException(message: String, cause: Throwable? = null) : Exception(message, cause) {
    class InvalidConfiguration(detail: String) : GroupHostException(detail)
    class InvalidScope(detail: String) : GroupHostException(detail)
    class UntrustedApp(detail: String? = null) : GroupHostException(detail ?: "app is not permitted to provision groups on this host")
    class HandleTaken(detail: String? = null) : GroupHostException(detail ?: "group handle is already taken or reserved")
    class NotAllowed(detail: String? = null) : GroupHostException(detail ?: "founder admission required to create groups on this host")
    class InvalidAdmission(detail: String? = null) : GroupHostException(detail ?: "founder admission token was rejected")
    class AdmissionForAnother(detail: String? = null) : GroupHostException(detail ?: "founder admission token was issued for another account")
    class GroupNotFound(detail: String? = null) : GroupHostException(detail ?: "group not found")
    class Forbidden(detail: String? = null) : GroupHostException(detail ?: "not authorized for group operation")

    /**
     * Raised when the provisioned group's DID document did not confirm `#atproto_pds == hostOrigin`
     * within the retry window. The ephemeral DPoP key is discarded and any returned token is
     * revoked best-effort; no session is adopted.
     */
    data class PdsVerificationFailed(
        val groupDid: String,
        val expectedPds: String,
        val observedPds: String?,
        override val cause: Throwable? = null,
    ) : GroupHostException(
        "provisioned group $groupDid did not verify #atproto_pds == $expectedPds (observed=$observedPds)",
        cause,
    )

    data class InsufficientGroupScope(
        val requestedScope: String,
        val grantedScope: String,
    ) : GroupHostException("group session granted scope does not cover requested scope")

    class MalformedResponse(detail: String, cause: Throwable? = null) : GroupHostException(detail, cause)

    data class HttpError(
        val statusCode: Int,
        val errorName: String? = null,
        val serverMessage: String? = null,
    ) : GroupHostException(
        buildString {
            append("group host returned HTTP $statusCode")
            if (!errorName.isNullOrBlank()) append(" ($errorName)")
            if (!serverMessage.isNullOrBlank()) append(": $serverMessage")
        },
    )

    companion object {
        private val LENIENT_JSON = Json { ignoreUnknownKeys = true }

        @Serializable
        private data class XrpcErrorBody(
            val error: String? = null,
            val message: String? = null,
        )

        internal fun classifyHttpError(statusCode: Int, body: String?): Exception {
            AccountStatusException.fromXrpcErrorBody(body)?.let { return it }
            val parsed = body?.takeIf { it.isNotBlank() }?.let { raw ->
                runCatching { LENIENT_JSON.decodeFromString(XrpcErrorBody.serializer(), raw) }.getOrNull()
            }
            val name = parsed?.error
            val msg = parsed?.message
            return when (name) {
                "UntrustedApp" -> UntrustedApp(msg)
                "InvalidScope" -> InvalidScope(msg ?: "invalid group scope")
                "HandleTaken" -> HandleTaken(msg)
                "NotAllowed" -> NotAllowed(msg)
                "InvalidAdmission" -> InvalidAdmission(msg)
                "AdmissionForAnother" -> AdmissionForAnother(msg)
                "GroupNotFound", "NotFound" -> GroupNotFound(msg)
                "Forbidden", "NotAuthorized" -> Forbidden(msg)
                else -> HttpError(statusCode = statusCode, errorName = name, serverMessage = msg)
            }
        }
    }
}

package blue.catbird.petrel.auth

import kotlinx.serialization.Serializable
import kotlinx.serialization.json.Json

/**
 * Hosting status of an account or repository at a service, as carried by the `active` flag and
 * `status` string of `com.atproto.server.getSession`, `com.atproto.sync.getRepoStatus`, `#account`
 * events, and space/account status errors (`AccountDeactivated`, `AccountTakedown`,
 * `RepoDeactivated`, `RepoTakendown`, etc.).
 */
data class AccountStatus(
    val isActive: Boolean,
    val reason: Reason? = null,
) {
    sealed class Reason(val rawValue: String) {
        data object Takendown : Reason("takendown")
        data object Suspended : Reason("suspended")
        data object Deleted : Reason("deleted")
        data object Deactivated : Reason("deactivated")
        data object Desynchronized : Reason("desynchronized")
        data object Throttled : Reason("throttled")
        data class Other(val status: String) : Reason(status)

        companion object {
            fun parse(status: String): Reason = when (status) {
                "takendown" -> Takendown
                "suspended" -> Suspended
                "deleted" -> Deleted
                "deactivated" -> Deactivated
                "desynchronized" -> Desynchronized
                "throttled" -> Throttled
                else -> Other(status)
            }
        }
    }

    override fun toString(): String {
        val state = if (isActive) "active" else "inactive"
        return reason?.let { "$state (${it.rawValue})" } ?: state
    }

    companion object {
        val ACTIVE: AccountStatus = AccountStatus(isActive = true, reason = null)

        fun fromWire(active: Boolean?, status: String?): AccountStatus =
            AccountStatus(isActive = active ?: true, reason = status?.let(Reason::parse))
    }
}

/**
 * Error raised when a service refuses a request because of the account's or space authority's
 * hosting status (`AccountTakedown`, `AccountSuspended`, `AccountDeactivated`, `AccountDeleted`,
 * `RepoTakendown`, `RepoDeactivated`) rather than invalid credentials.
 */
class AccountStatusException(
    val status: AccountStatus,
    val errorName: String? = null,
    val serverMessage: String? = null,
) : Exception(buildDescription(status, serverMessage)) {

    val userMessage: String
        get() = when (status.reason) {
            AccountStatus.Reason.Takendown -> "This account has been taken down."
            AccountStatus.Reason.Suspended -> "This account has been suspended."
            AccountStatus.Reason.Deactivated -> "This account is deactivated."
            AccountStatus.Reason.Deleted -> "This account has been deleted."
            else -> "This account is not active."
        }

    companion object {
        private val LENIENT_JSON = Json { ignoreUnknownKeys = true }

        @Serializable
        private data class XrpcErrorPayload(
            val error: String? = null,
            val message: String? = null,
        )

        /**
         * Recognizes XRPC error names used for account and repository hosting status refusals,
         * including space-host `RepoDeactivated` and `RepoTakendown`.
         */
        fun fromXrpcErrorName(name: String, message: String? = null): AccountStatusException? {
            val reason = when (name) {
                "AccountTakedown", "RepoTakendown" -> AccountStatus.Reason.Takendown
                "AccountSuspended" -> AccountStatus.Reason.Suspended
                "AccountDeactivated", "RepoDeactivated" -> AccountStatus.Reason.Deactivated
                "AccountDeleted" -> AccountStatus.Reason.Deleted
                else -> return null
            }
            return AccountStatusException(
                status = AccountStatus(isActive = false, reason = reason),
                errorName = name,
                serverMessage = message,
            )
        }

        /**
         * Parses an XRPC JSON `{error, message}` body and returns an [AccountStatusException] if
         * it names a hosting-status refusal, or `null` otherwise.
         */
        fun fromXrpcErrorBody(body: String?): AccountStatusException? {
            if (body.isNullOrBlank()) return null
            val payload = runCatching {
                LENIENT_JSON.decodeFromString(XrpcErrorPayload.serializer(), body)
            }.getOrNull() ?: return null
            val name = payload.error ?: return null
            return fromXrpcErrorName(name, payload.message)
        }

        fun fromXrpcErrorBody(bodyBytes: ByteArray): AccountStatusException? =
            fromXrpcErrorBody(runCatching { bodyBytes.decodeToString() }.getOrNull())

        private fun buildDescription(status: AccountStatus, serverMessage: String?): String =
            if (!serverMessage.isNullOrBlank()) {
                "Account status $status: $serverMessage"
            } else {
                "Account status $status"
            }
    }
}

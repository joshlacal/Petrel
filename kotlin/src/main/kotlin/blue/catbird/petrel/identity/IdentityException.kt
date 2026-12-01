package blue.catbird.petrel.identity

import blue.catbird.petrel.core.types.DID
import blue.catbird.petrel.core.types.Handle

/**
 * Typed exceptions thrown during AT Protocol DID & Handle resolution and verification.
 */
sealed class IdentityException(
    message: String,
    cause: Throwable? = null,
) : RuntimeException(message, cause) {

    /**
     * `true` when the failure represents a deterministic protocol/identity rejection
     * (syntax, missing record, mismatch, tombstone), as opposed to a transient network/HTTP fault.
     */
    abstract val isDefinitive: Boolean

    class InvalidDidSyntax(val did: String, reason: String? = null) :
        IdentityException("Invalid DID syntax '$did'${reason?.let { ": $it" } ?: ""}") {
        override val isDefinitive: Boolean = true
    }

    class InvalidHandleSyntax(val handle: String) :
        IdentityException("Invalid handle syntax: $handle") {
        override val isDefinitive: Boolean = true
    }

    class UnsupportedDidMethod(val did: DID) :
        IdentityException("Unsupported AT Protocol DID method: $did") {
        override val isDefinitive: Boolean = true
    }

    class UnsupportedDidWebPath(val did: String) :
        IdentityException("AT Protocol does not support path-based did:web identifiers: $did") {
        override val isDefinitive: Boolean = true
    }

    class InvalidDidWeb(val did: String, val reason: String) :
        IdentityException("Invalid did:web identifier '$did': $reason") {
        override val isDefinitive: Boolean = true
    }

    class DidNotFound(val did: DID) :
        IdentityException("DID not found: $did") {
        override val isDefinitive: Boolean = true
    }

    class DidTombstoned(val did: DID) :
        IdentityException("DID was deactivated (tombstoned): $did") {
        override val isDefinitive: Boolean = true
    }

    class DocumentIdMismatch(val expected: DID, val actual: DID) :
        IdentityException("DID document for $expected declared mismatched id $actual") {
        override val isDefinitive: Boolean = true
    }

    class InvalidDidDocument(val did: DID, reason: String? = null, cause: Throwable? = null) :
        IdentityException("Invalid DID document for $did${reason?.let { ": $it" } ?: ""}", cause) {
        override val isDefinitive: Boolean = true
    }

    class MissingSigningKey(val did: DID) :
        IdentityException("$did has no valid #atproto signing key") {
        override val isDefinitive: Boolean = true
    }

    class MissingVerificationMethod(val did: DID, val fragment: String) :
        IdentityException("$did has no valid $fragment verification method") {
        override val isDefinitive: Boolean = true
    }

    class MissingService(val did: DID, val fragment: String) :
        IdentityException("$did has no matching $fragment service") {
        override val isDefinitive: Boolean = true
    }

    class InvalidServiceEndpoint(val did: DID, val fragment: String) :
        IdentityException("$did has an invalid $fragment service endpoint") {
        override val isDefinitive: Boolean = true
    }

    class ReservedHandleTld(val handle: Handle) :
        IdentityException("Reserved handle top-level domain: $handle") {
        override val isDefinitive: Boolean = true
    }

    class HandleNotFound(val handle: Handle) :
        IdentityException("Handle not found: $handle") {
        override val isDefinitive: Boolean = true
    }

    class HandleAmbiguous(val handle: Handle, val dids: List<DID>) :
        IdentityException("Conflicting DID candidates for $handle: $dids") {
        override val isDefinitive: Boolean = true
    }

    class HandleNotClaimedByDid(val handle: Handle, val did: DID) :
        IdentityException("$did does not claim handle $handle in alsoKnownAs") {
        override val isDefinitive: Boolean = true
    }

    class HandleLookupFailed(val handle: Handle, val reason: String, cause: Throwable? = null) :
        IdentityException("Handle lookup failed for $handle: $reason", cause) {
        override val isDefinitive: Boolean = false
    }

    class UnexpectedStatus(val url: String, val statusCode: Int) :
        IdentityException("Identity service returned HTTP $statusCode at $url") {
        override val isDefinitive: Boolean = false
    }

    class ResponseTooLarge(val url: String, val maxBytes: Long) :
        IdentityException("Identity response from $url exceeded limit of $maxBytes bytes") {
        override val isDefinitive: Boolean = false
    }

    class RedirectBlocked(val url: String, val statusCode: Int) :
        IdentityException("Redirects are forbidden on identity endpoint $url (HTTP $statusCode)") {
        override val isDefinitive: Boolean = false
    }

    class BlockedByNetworkPolicy(val url: String, val reason: String) :
        IdentityException("Identity request blocked by SSRF/network policy ($url): $reason") {
        override val isDefinitive: Boolean = false
    }

    class TimedOut(val target: String, cause: Throwable? = null) :
        IdentityException("Identity lookup timed out: $target", cause) {
        override val isDefinitive: Boolean = false
    }

    class Transport(val url: String, val reason: String, cause: Throwable? = null) :
        IdentityException("Identity transport error for $url: $reason", cause) {
        override val isDefinitive: Boolean = false
    }
}

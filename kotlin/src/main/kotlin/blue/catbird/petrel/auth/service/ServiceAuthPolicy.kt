package blue.catbird.petrel.auth.service

import blue.catbird.petrel.core.crypto.ATProtoCrypto
import java.time.Instant

/**
 * Which `aud` claims a receiving service accepts.
 */
class ServiceAuthAudience private constructor(
    val acceptedValues: Set<String>?,
) {
    fun accepts(audience: String): Boolean =
        acceptedValues == null || audience in acceptedValues

    override fun equals(other: Any?): Boolean =
        this === other || (other is ServiceAuthAudience && acceptedValues == other.acceptedValues)

    override fun hashCode(): Int = acceptedValues?.hashCode() ?: 0

    override fun toString(): String =
        acceptedValues?.joinToString(", ", "ServiceAuthAudience(", ")") ?: "ServiceAuthAudience(unchecked)"

    companion object {
        fun exactly(value: String): ServiceAuthAudience =
            ServiceAuthAudience(setOf(value))

        fun anyOf(values: Collection<String>): ServiceAuthAudience =
            ServiceAuthAudience(values.toSet())

        fun service(did: String, id: String, acceptBareDid: Boolean = false): ServiceAuthAudience {
            val fragment = id.removePrefix("#")
            val values = LinkedHashSet<String>(2)
            values.add("$did#$fragment")
            if (acceptBareDid) {
                values.add(did)
            }
            return ServiceAuthAudience(values)
        }

        fun unchecked(): ServiceAuthAudience =
            ServiceAuthAudience(null)
    }
}

/**
 * How a receiving service checks the `lxm` ("lexicon method") claim.
 */
sealed class ServiceAuthMethodPolicy {
    data class Exactly(val method: String) : ServiceAuthMethodPolicy()
    data class ExactlyIfPresent(val method: String) : ServiceAuthMethodPolicy()
    data object Required : ServiceAuthMethodPolicy()
    data object Optional : ServiceAuthMethodPolicy()
    data object MatchRoute : ServiceAuthMethodPolicy()

    fun check(lexiconMethod: String?) {
        when (this) {
            is Exactly -> {
                if (lexiconMethod != method) {
                    throw ServiceAuthException.LexiconMethodMismatch(expected = method, actual = lexiconMethod)
                }
            }
            is ExactlyIfPresent -> {
                if (lexiconMethod != null && lexiconMethod != method) {
                    throw ServiceAuthException.LexiconMethodMismatch(expected = method, actual = lexiconMethod)
                }
            }
            is Required -> {
                if (lexiconMethod == null) {
                    throw ServiceAuthException.LexiconMethodMismatch(expected = null, actual = null)
                }
            }
            is Optional -> Unit
            is MatchRoute -> {
                throw ServiceAuthException.LexiconMethodMismatch(expected = null, actual = lexiconMethod)
            }
        }
    }
}

/**
 * Claims and header fields the ATProto specification marks required beyond the reference verifier defaults.
 */
@JvmInline
value class ServiceAuthRequiredClaims(val bits: Int = 0) {
    fun contains(other: ServiceAuthRequiredClaims): Boolean =
        (bits and other.bits) == other.bits

    infix fun or(other: ServiceAuthRequiredClaims): ServiceAuthRequiredClaims =
        ServiceAuthRequiredClaims(bits or other.bits)

    companion object {
        val REFERENCE = ServiceAuthRequiredClaims(0)
        val TYPE = ServiceAuthRequiredClaims(1 shl 0)
        val ISSUED_AT = ServiceAuthRequiredClaims(1 shl 1)
        val NONCE = ServiceAuthRequiredClaims(1 shl 2)
        val SPECIFICATION = ServiceAuthRequiredClaims(TYPE.bits or ISSUED_AT.bits or NONCE.bits)
    }
}

/**
 * Outcome of a successful service-auth verification.
 */
data class VerifiedServiceAuth(
    val issuer: String,
    val issuerFragment: String?,
    val keyId: String,
    val audience: String,
    val lexiconMethod: String?,
    val nonce: String?,
    val expiresAt: Instant,
    val issuedAt: Instant?,
    val algorithm: String,
    val signingKey: ATProtoCrypto.PublicKey,
    val claims: ServiceJwtClaims,
)

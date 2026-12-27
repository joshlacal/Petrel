package blue.catbird.petrel.auth.space

import blue.catbird.petrel.core.crypto.ATProtoCrypto
import blue.catbird.petrel.core.crypto.ATProtoCurve
import java.io.ByteArrayOutputStream
import java.security.MessageDigest
import javax.crypto.KeyAgreement
import javax.crypto.Mac
import javax.crypto.spec.SecretKeySpec

/**
 * Ephemeral HPKE P-256 key share (`did:key:zDn...`) and derived 32-byte MAC shared secret.
 */
data class SpaceMacEncapsulation(
    val keyShare: String,
    val sharedSecret: ByteArray,
) {
    override fun equals(other: Any?): Boolean =
        this === other || (other is SpaceMacEncapsulation && keyShare == other.keyShare && sharedSecret.contentEquals(other.sharedSecret))

    override fun hashCode(): Int = 31 * keyShare.hashCode() + sharedSecret.contentHashCode()

    override fun toString(): String = "SpaceMacEncapsulation(keyShare=$keyShare, sharedSecret=[REDACTED])"
}

/**
 * ATProto Spaces response authentication with HPKE secret export
 * (DHKEM P-256 / HKDF-SHA256 / Export-only, info = `"atproto-mac"`) and HMAC-SHA256.
 */
object SpaceMac {
    private const val HASH_BYTE_COUNT = 32
    private val HPKE_V1 = "HPKE-v1".encodeToByteArray()
    private val KEM_ID = concat("KEM".encodeToByteArray(), uint16(0x0010))
    private val SUITE_ID = concat(
        "HPKE".encodeToByteArray(),
        uint16(0x0010),
        uint16(0x0001),
        uint16(0xFFFF),
    )
    private val INFO_BYTES = "atproto-mac".encodeToByteArray()

    /**
     * Generates a fresh ephemeral P-256 keypair and derives a 32-byte shared MAC secret
     * toward [recipientDidKey] (the writer/author's `#atproto_kem` P-256 `did:key:`).
     */
    fun encapsulate(recipientDidKey: String): SpaceMacEncapsulation {
        val ephemeral = ATProtoCrypto.generateKeyPair(ATProtoCurve.P256)
        return encapsulateWithKeyPair(recipientDidKey, ephemeral)
    }

    /**
     * Deterministic HPKE P-256 encapsulation using a fixed 32-byte ephemeral private scalar
     * (for conformance vector testing).
     */
    fun encapsulateWithEphemeral(recipientDidKey: String, ephemeralSecret: ByteArray): SpaceMacEncapsulation {
        val ephemeral = try {
            ATProtoCrypto.keyPairFromPrivateBytes(ATProtoCurve.P256, ephemeralSecret)
        } catch (e: IllegalArgumentException) {
            throw SpaceException.InvalidKeyMaterial("invalid ephemeral P-256 key: ${e.message}")
        }
        return encapsulateWithKeyPair(recipientDidKey, ephemeral)
    }

    private fun encapsulateWithKeyPair(
        recipientDidKey: String,
        ephemeral: ATProtoCrypto.KeyPair,
    ): SpaceMacEncapsulation {
        val recipient = parseP256DidKey(recipientDidKey)
        val secret = derive(
            privateKeyPair = ephemeral,
            peerPublicKey = recipient,
            senderPublicKey = ephemeral.publicKey,
            recipientPublicKey = recipient,
        )
        return SpaceMacEncapsulation(
            keyShare = ephemeral.publicKey.toDidKey(),
            sharedSecret = secret,
        )
    }

    /**
     * Decapsulates the 32-byte shared MAC secret from an ephemeral [keyShareDidKey] using the
     * recipient's 32-byte P-256 private scalar [recipientSecret].
     */
    fun decapsulate(recipientSecret: ByteArray, keyShareDidKey: String): ByteArray {
        val recipientKeyPair = try {
            ATProtoCrypto.keyPairFromPrivateBytes(ATProtoCurve.P256, recipientSecret)
        } catch (e: IllegalArgumentException) {
            throw SpaceException.InvalidKeyMaterial("invalid recipient P-256 key: ${e.message}")
        }
        val sender = parseP256DidKey(keyShareDidKey)
        return derive(
            privateKeyPair = recipientKeyPair,
            peerPublicKey = sender,
            senderPublicKey = sender,
            recipientPublicKey = recipientKeyPair.publicKey,
        )
    }

    /** Computes the 32-byte HMAC-SHA256 authentication code over [message] using [sharedSecret]. */
    fun authenticationCode(message: ByteArray, sharedSecret: ByteArray): ByteArray {
        if (sharedSecret.size != HASH_BYTE_COUNT) {
            throw SpaceException.InvalidKeyMaterial("shared MAC secret must be 32 bytes")
        }
        return hmacSha256(sharedSecret, message)
    }

    /** Verifies [authenticationCode] over [message] in constant time, throwing [SpaceException.MacMismatch] on mismatch. */
    fun verify(authenticationCode: ByteArray, message: ByteArray, sharedSecret: ByteArray) {
        if (authenticationCode.size != HASH_BYTE_COUNT) {
            throw SpaceException.MacMismatch()
        }
        val expected = authenticationCode(message, sharedSecret)
        if (!MessageDigest.isEqual(authenticationCode, expected)) {
            throw SpaceException.MacMismatch()
        }
    }

    internal fun parseP256DidKey(didKey: String): ATProtoCrypto.PublicKey {
        if (!didKey.startsWith("did:key:z")) {
            throw SpaceException.InvalidKemKey("KEM key must be a P-256 did:key:z..., got '$didKey'")
        }
        val pub = try {
            ATProtoCrypto.decodeDidKey(didKey)
        } catch (e: IllegalArgumentException) {
            throw SpaceException.InvalidKemKey("invalid did:key '$didKey': ${e.message}")
        }
        if (pub.curve != ATProtoCurve.P256) {
            throw SpaceException.InvalidKemKey("KEM key must use P-256 curve, got ${pub.curve}")
        }
        return pub
    }

    private fun derive(
        privateKeyPair: ATProtoCrypto.KeyPair,
        peerPublicKey: ATProtoCrypto.PublicKey,
        senderPublicKey: ATProtoCrypto.PublicKey,
        recipientPublicKey: ATProtoCrypto.PublicKey,
    ): ByteArray {
        val rawDh = try {
            val agreement = KeyAgreement.getInstance("ECDH")
            agreement.init(privateKeyPair.jcaP256PrivateKey())
            agreement.doPhase(peerPublicKey.jcaP256Key(), true)
            agreement.generateSecret()
        } catch (e: Exception) {
            throw SpaceException.KemFailure("P-256 ECDH key agreement failed: ${e.message}", e)
        }
        val dh = normalizeScalar32(rawDh)

        val eaePrk = labeledExtract(KEM_ID, ByteArray(0), "eae_prk", dh)
        val kemContext = concat(uncompressed65(senderPublicKey), uncompressed65(recipientPublicKey))
        val kemSecret = labeledExpand(KEM_ID, eaePrk, "shared_secret", kemContext, 32)

        val pskIdHash = labeledExtract(SUITE_ID, ByteArray(0), "psk_id_hash", ByteArray(0))
        val infoHash = labeledExtract(SUITE_ID, ByteArray(0), "info_hash", INFO_BYTES)
        val keyScheduleContext = concat(byteArrayOf(0x00), pskIdHash, infoHash)
        val secret = labeledExtract(SUITE_ID, kemSecret, "secret", ByteArray(0))
        val exporterSecret = labeledExpand(SUITE_ID, secret, "exp", keyScheduleContext, 32)
        return labeledExpand(SUITE_ID, exporterSecret, "sec", ByteArray(0), 32)
    }

    private fun uncompressed65(pub: ATProtoCrypto.PublicKey): ByteArray {
        val out = ByteArray(65)
        out[0] = 0x04
        val x = ATProtoCrypto.unsignedBigIntTo32Bytes(pub.affineX)
        val y = ATProtoCrypto.unsignedBigIntTo32Bytes(pub.affineY)
        System.arraycopy(x, 0, out, 1, 32)
        System.arraycopy(y, 0, out, 33, 32)
        return out
    }

    private fun normalizeScalar32(raw: ByteArray): ByteArray {
        if (raw.size == 32) return raw
        if (raw.size < 32) {
            val out = ByteArray(32)
            System.arraycopy(raw, 0, out, 32 - raw.size, raw.size)
            return out
        }
        if (raw.size == 33 && raw[0].toInt() == 0) {
            return raw.copyOfRange(1, 33)
        }
        throw SpaceException.KemFailure("unexpected P-256 ECDH output length: ${raw.size}")
    }

    private fun labeledExtract(suiteOrKemId: ByteArray, salt: ByteArray, label: String, ikm: ByteArray): ByteArray =
        hkdfExtract(
            salt = salt,
            ikm = concat(HPKE_V1, suiteOrKemId, label.encodeToByteArray(), ikm),
        )

    private fun labeledExpand(
        suiteOrKemId: ByteArray,
        prk: ByteArray,
        label: String,
        info: ByteArray,
        length: Int,
    ): ByteArray {
        if (length !in 0..0xFFFF) {
            throw SpaceException.KemFailure("invalid HPKE LabeledExpand length $length")
        }
        return hkdfExpand(
            prk = prk,
            info = concat(uint16(length), HPKE_V1, suiteOrKemId, label.encodeToByteArray(), info),
            length = length,
        )
    }

    private fun hkdfExtract(salt: ByteArray, ikm: ByteArray): ByteArray {
        val key = if (salt.isEmpty()) ByteArray(HASH_BYTE_COUNT) else salt
        return hmacSha256(key, ikm)
    }

    private fun hkdfExpand(prk: ByteArray, info: ByteArray, length: Int): ByteArray {
        if (length > 255 * HASH_BYTE_COUNT) {
            throw SpaceException.KemFailure("HKDF-Expand length exceeds maximum")
        }
        if (length == 0) return ByteArray(0)
        val out = ByteArray(length)
        var offset = 0
        var prev = ByteArray(0)
        var counter = 1
        while (offset < length) {
            val input = concat(prev, info, byteArrayOf(counter.toByte()))
            prev = hmacSha256(prk, input)
            val take = minOf(prev.size, length - offset)
            System.arraycopy(prev, 0, out, offset, take)
            offset += take
            counter++
        }
        return out
    }

    private fun hmacSha256(key: ByteArray, message: ByteArray): ByteArray {
        val mac = Mac.getInstance("HmacSHA256")
        mac.init(SecretKeySpec(key, "HmacSHA256"))
        return mac.doFinal(message)
    }

    private fun uint16(v: Int): ByteArray = byteArrayOf(((v ushr 8) and 0xFF).toByte(), (v and 0xFF).toByte())

    private fun concat(vararg parts: ByteArray): ByteArray {
        var total = 0
        for (p in parts) total += p.size
        val out = ByteArrayOutputStream(total)
        for (p in parts) out.write(p)
        return out.toByteArray()
    }
}

package blue.catbird.petrel.plc

import blue.catbird.petrel.core.cbor.AtprotoDataValue
import blue.catbird.petrel.core.cbor.CidV1
import blue.catbird.petrel.core.cbor.DagCbor
import blue.catbird.petrel.core.crypto.ATProtoCrypto
import blue.catbird.petrel.core.crypto.ATProtoCurve
import blue.catbird.petrel.core.types.DID
import blue.catbird.petrel.core.types.Handle
import blue.catbird.petrel.identity.DidDocument
import kotlinx.serialization.Serializable
import kotlinx.serialization.json.JsonArray
import kotlinx.serialization.json.JsonElement
import kotlinx.serialization.json.JsonNull
import kotlinx.serialization.json.JsonObject
import kotlinx.serialization.json.JsonPrimitive
import java.security.MessageDigest
import java.util.Base64
import java.util.TreeMap

sealed class PlcException(message: String, cause: Throwable? = null) : RuntimeException(message, cause) {
    class Malformed(message: String, cause: Throwable? = null) : PlcException(message, cause)
    class InvalidIdentifier(message: String) : PlcException(message)
    class Unauthorized(message: String) : PlcException(message)
    class Tombstoned(val did: String) : PlcException("PLC identity is tombstoned: $did")
    class NotFound(val did: String) : PlcException("PLC identity not found: $did")
    class Unavailable(message: String, cause: Throwable? = null) : PlcException(message, cause)
}

data class PlcOperationLimits(
    val maxDagCborBytes: Int = 7_500,
    val maxRotationKeys: Int = 5,
    val maxVerificationMethods: Int = 10,
    val maxAlsoKnownAs: Int = 10,
    val maxAlsoKnownAsLength: Int = 256,
    val maxServices: Int = 10,
    val maxIdentifierLength: Int = 64,
    val maxDidKeyLength: Int = 256,
    val maxServiceTypeLength: Int = 256,
    val maxServiceEndpointLength: Int = 512,
    val allowsDuplicateAlsoKnownAs: Boolean = false,
) {
    companion object {
        val SPECIFICATION = PlcOperationLimits()
        val REFERENCE_DIRECTORY = PlcOperationLimits(maxRotationKeys = 10, allowsDuplicateAlsoKnownAs = true)
    }
}

@Serializable
data class PlcService(
    val type: String,
    val endpoint: String,
)

@Serializable
data class PlcDocumentData(
    val did: String,
    val rotationKeys: List<String>,
    val verificationMethods: Map<String, String>,
    val alsoKnownAs: List<String>,
    val services: Map<String, PlcService>,
) {
    fun handle(): String? =
        alsoKnownAs.firstOrNull { it.startsWith("at://") }?.removePrefix("at://")

    fun pdsEndpoint(): String? {
        val svc = services[PDS_SERVICE_ID] ?: return null
        if (svc.type != PDS_SERVICE_TYPE) return null
        return DidDocument.validateServiceOrigin(svc.endpoint, allowDevelopmentHosts = false)
    }

    fun atprotoSigningKey(): String? = verificationMethods[SIGNING_KEY_ID]

    companion object {
        const val SIGNING_KEY_ID = "atproto"
        const val PDS_SERVICE_ID = "atproto_pds"
        const val PDS_SERVICE_TYPE = "AtprotoPersonalDataServer"
    }
}

/**
 * Unsigned regular `plc_operation` validated against write-time PLC limits (`<= 7,500` DAG-CBOR bytes).
 */
data class UnsignedPlcRegularOperation(
    val rotationKeys: List<String>,
    val verificationMethods: Map<String, String>,
    val alsoKnownAs: List<String>,
    val services: Map<String, PlcService>,
    val prev: String? = null,
) {
    init {
        PlcOperation.validateWriteFields(
            rotationKeys = rotationKeys,
            verificationMethods = verificationMethods,
            alsoKnownAs = alsoKnownAs,
            services = services,
            prev = prev,
            limits = PlcOperationLimits.SPECIFICATION,
        )
        val cbor = PlcOperation.encodeRegularDagCbor(rotationKeys, verificationMethods, alsoKnownAs, services, prev, null)
        if (cbor.size > PlcOperationLimits.SPECIFICATION.maxDagCborBytes) {
            throw PlcException.Malformed("PLC operation exceeds 7,500 DAG-CBOR bytes (${cbor.size})")
        }
    }

    fun signingDagCbor(): ByteArray =
        PlcOperation.encodeRegularDagCbor(rotationKeys, verificationMethods, alsoKnownAs, services, prev, null)

    fun sign(keyPair: ATProtoCrypto.KeyPair): PlcOperation.Regular =
        PlcOperation.signRegular(this, keyPair)
}

/**
 * Unsigned `plc_tombstone` operation deactivating a `did:plc` identity.
 */
data class UnsignedPlcTombstone(
    val prev: String,
) {
    init {
        PlcOperation.validatePreviousCid(prev)
    }

    fun signingDagCbor(): ByteArray =
        PlcOperation.encodeTombstoneDagCbor(prev, null)

    fun sign(keyPair: ATProtoCrypto.KeyPair): PlcOperation.Tombstone =
        PlcOperation.signTombstone(this, keyPair)
}

sealed class UnsignedPlcOperation {
    abstract val prev: String?
    abstract fun signingDagCbor(): ByteArray
    abstract fun sign(keyPair: ATProtoCrypto.KeyPair): PlcOperation

    data class Regular(val operation: UnsignedPlcRegularOperation) : UnsignedPlcOperation() {
        override val prev: String? get() = operation.prev
        override fun signingDagCbor(): ByteArray = operation.signingDagCbor()
        override fun sign(keyPair: ATProtoCrypto.KeyPair): PlcOperation = operation.sign(keyPair)
    }

    data class Tombstone(val tombstone: UnsignedPlcTombstone) : UnsignedPlcOperation() {
        override val prev: String get() = tombstone.prev
        override fun signingDagCbor(): ByteArray = tombstone.signingDagCbor()
        override fun sign(keyPair: ATProtoCrypto.KeyPair): PlcOperation = tombstone.sign(keyPair)
    }
}

/**
 * Signed `plc_tombstone` operation (`{"type":"plc_tombstone","prev":"...","sig":"..."}`).
 */
data class PlcTombstone(
    val prev: String,
    val sig: String,
)

/**
 * Legacy pre-March 2023 `create` genesis operation.
 */
data class PlcLegacyCreateOp(
    val signingKey: String,
    val recoveryKey: String,
    val handle: String,
    val service: String,
    val sig: String,
) {
    fun rotationKeys(): List<String> = listOf(recoveryKey, signingKey)

    fun verificationMethods(): Map<String, String> =
        mapOf(PlcDocumentData.SIGNING_KEY_ID to signingKey)

    fun alsoKnownAs(): List<String> =
        listOf(if (handle.startsWith("at://")) handle else "at://$handle")

    fun services(): Map<String, PlcService> {
        val endpoint = if (service.contains("://")) service else "https://$service"
        return mapOf(
            PlcDocumentData.PDS_SERVICE_ID to PlcService(
                type = PlcDocumentData.PDS_SERVICE_TYPE,
                endpoint = endpoint,
            )
        )
    }

    fun normalize(did: String): PlcDocumentData = PlcDocumentData(
        did = did,
        rotationKeys = rotationKeys(),
        verificationMethods = verificationMethods(),
        alsoKnownAs = alsoKnownAs(),
        services = services(),
    )
}

/**
 * Signed `did:plc` operation (`plc_operation`, `plc_tombstone`, or legacy `create`).
 */
sealed class PlcOperation {
    abstract val prev: String?
    abstract val sig: String

    data class Regular(
        val rotationKeys: List<String>,
        val verificationMethods: Map<String, String>,
        val alsoKnownAs: List<String>,
        val services: Map<String, PlcService>,
        override val prev: String?,
        override val sig: String,
    ) : PlcOperation()

    data class Tombstone(
        val value: PlcTombstone,
    ) : PlcOperation() {
        constructor(prev: String, sig: String) : this(PlcTombstone(prev, sig))
        override val prev: String get() = value.prev
        override val sig: String get() = value.sig
    }

    data class LegacyCreate(
        val value: PlcLegacyCreateOp,
    ) : PlcOperation() {
        override val prev: String? get() = null
        override val sig: String get() = value.sig
    }

    val isTombstone: Boolean get() = this is Tombstone
    val isLegacy: Boolean get() = this is LegacyCreate

    /**
     * Effective rotation keys authorized to sign the next operation, or `null` if tombstoned.
     */
    fun rotationKeys(): List<String>? = when (this) {
        is Regular -> rotationKeys
        is Tombstone -> null
        is LegacyCreate -> value.rotationKeys()
    }

    /**
     * Normalized [PlcDocumentData] state after applying this operation, or `null` if tombstoned.
     */
    fun documentData(did: String): PlcDocumentData? = when (this) {
        is Regular -> PlcDocumentData(
            did = did,
            rotationKeys = rotationKeys,
            verificationMethods = TreeMap(verificationMethods),
            alsoKnownAs = alsoKnownAs,
            services = TreeMap(services),
        )
        is Tombstone -> null
        is LegacyCreate -> value.normalize(did)
    }

    /**
     * Canonical DAG-CBOR bytes covered by [sig] (`sig` omitted).
     */
    fun signingDagCbor(): ByteArray = encodeDagCbor(this, includeSignature = false)

    /**
     * Canonical DAG-CBOR bytes of the complete signed operation (`sig` included).
     */
    fun canonicalDagCbor(): ByteArray = encodeDagCbor(this, includeSignature = true)

    /**
     * Canonical `dag-cbor` SHA-256 CIDv1 of [canonicalDagCbor].
     */
    fun cid(): CidV1 = CidV1.forDagCbor(canonicalDagCbor())

    /**
     * Canonical lowercase base32 CIDv1 string (`b...`).
     */
    fun cidString(): String = cid().toBase32()

    /**
     * Derives `did:plc:<24-char-base32(sha256(canonicalDagCbor))>` for a genesis operation (`prev == null`).
     */
    fun genesisDid(): String = deriveGenesisDid(this)

    /**
     * Verifies this operation's signature against [authorizedRotationKeys], returning the matching
     * rotation key index (`0` = highest authority).
     */
    fun verify(authorizedRotationKeys: List<String>): Int =
        verifyReturningKey(this, authorizedRotationKeys).first

    /**
     * Canonical sorted-key JSON string suitable for `POST /:did`.
     */
    fun canonicalJson(): String = encodeCanonicalJson(this)

    fun canonicalJsonBytes(): ByteArray = canonicalJson().toByteArray(Charsets.UTF_8)

    companion object {
        const val MAXIMUM_OPERATION_JSON_BYTES = 64 * 1024
        const val MAXIMUM_READ_ROTATION_KEYS = 32
        private val BASE32_LOWER = "abcdefghijklmnopqrstuvwxyz234567".toCharArray()
        private val B64URL_ENCODER = Base64.getUrlEncoder().withoutPadding()
        private val B64URL_DECODER = Base64.getUrlDecoder()

        fun genesisUnsigned(
            handle: String,
            signingDidKey: String,
            rotationKeys: List<String>,
            pdsEndpoint: String,
        ): UnsignedPlcRegularOperation {
            val cleanHandle = handle.removePrefix("at://").lowercase()
            if (!Handle.isValidTLD(cleanHandle) && !cleanHandle.endsWith(".test")) {
                if (!Handle.isValid(cleanHandle)) {
                    throw PlcException.InvalidIdentifier("Invalid handle for PLC genesis: $handle")
                }
                throw PlcException.InvalidIdentifier("Reserved handle TLD for PLC genesis: $handle")
            }
            val validSigning = runCatching { ATProtoCrypto.decodeDidKey(signingDidKey).toDidKey() }.getOrElse {
                throw PlcException.InvalidIdentifier("PLC signingKey must be a P-256 or K-256 did:key")
            }
            val cleanPds = pdsEndpoint.trimEnd('/')
            return UnsignedPlcRegularOperation(
                rotationKeys = rotationKeys,
                verificationMethods = mapOf(PlcDocumentData.SIGNING_KEY_ID to validSigning),
                alsoKnownAs = listOf("at://$cleanHandle"),
                services = mapOf(
                    PlcDocumentData.PDS_SERVICE_ID to PlcService(
                        type = PlcDocumentData.PDS_SERVICE_TYPE,
                        endpoint = cleanPds,
                    )
                ),
                prev = null,
            )
        }

        fun signRegular(unsigned: UnsignedPlcRegularOperation, keyPair: ATProtoCrypto.KeyPair): Regular {
            val signingBytes = unsigned.signingDagCbor()
            val sigBytes = keyPair.sign(signingBytes)
            if (!ATProtoCrypto.isLowS(sigBytes, keyPair.curve)) {
                throw PlcException.Malformed("PLC signer produced non-low-S signature")
            }
            if (!keyPair.verify(signingBytes, sigBytes)) {
                throw PlcException.Unauthorized("PLC signature failed self-verification")
            }
            val signed = Regular(
                rotationKeys = unsigned.rotationKeys,
                verificationMethods = TreeMap(unsigned.verificationMethods),
                alsoKnownAs = unsigned.alsoKnownAs,
                services = TreeMap(unsigned.services),
                prev = unsigned.prev,
                sig = encodeBase64UrlUnpadded(sigBytes),
            )
            validateForSubmission(signed, PlcOperationLimits.SPECIFICATION)
            return signed
        }

        fun signTombstone(unsigned: UnsignedPlcTombstone, keyPair: ATProtoCrypto.KeyPair): Tombstone {
            val signingBytes = unsigned.signingDagCbor()
            val sigBytes = keyPair.sign(signingBytes)
            if (!ATProtoCrypto.isLowS(sigBytes, keyPair.curve)) {
                throw PlcException.Malformed("PLC signer produced non-low-S signature")
            }
            val signed = Tombstone(prev = unsigned.prev, sig = encodeBase64UrlUnpadded(sigBytes))
            validateForSubmission(signed, PlcOperationLimits.SPECIFICATION)
            return signed
        }

        fun update(last: PlcOperation, mutate: (PlcOperationDraft) -> Unit): UnsignedPlcRegularOperation {
            val data = last.documentData("did:plc:placeholderplaceholder")
                ?: throw PlcException.Malformed("Cannot update after a PLC tombstone operation")
            val draft = PlcOperationDraft.fromData(data)
            mutate(draft)
            return UnsignedPlcRegularOperation(
                rotationKeys = draft.rotationKeys.toList(),
                verificationMethods = TreeMap(draft.verificationMethods),
                alsoKnownAs = draft.alsoKnownAs.toList(),
                services = TreeMap(draft.services),
                prev = last.cidString(),
            )
        }

        fun deriveGenesisDid(operation: PlcOperation): String {
            if (operation.prev != null || operation.isTombstone) {
                throw PlcException.Malformed("PLC genesis must be a regular or legacy create operation with null prev")
            }
            val digest = MessageDigest.getInstance("SHA-256").digest(operation.canonicalDagCbor())
            val b32 = encodeBase32Lower(digest)
            return "did:plc:${b32.substring(0, 24)}"
        }

        fun verifyGenesis(operation: PlcOperation, expectedDid: String) {
            validateCanonicalPlcDid(expectedDid)
            val actualDid = deriveGenesisDid(operation)
            val keys = operation.rotationKeys()
                ?: throw PlcException.Unauthorized("PLC genesis operation has no rotation keys")
            if (actualDid != expectedDid) {
                throw PlcException.Unauthorized("PLC genesis DID mismatch: expected $expectedDid, got $actualDid")
            }
            operation.verify(keys)
        }

        internal fun verifyReturningKey(
            operation: PlcOperation,
            authorizedRotationKeys: List<String>,
        ): Pair<Int, ATProtoCrypto.PublicKey> {
            if (authorizedRotationKeys.size > MAXIMUM_READ_ROTATION_KEYS) {
                throw PlcException.Malformed("PLC operation exceeds maximum rotation keys (${authorizedRotationKeys.size})")
            }
            val sigBytes = decodeCanonicalSignature(operation.sig)
            val signingBytes = operation.signingDagCbor()
            for ((index, keyStr) in authorizedRotationKeys.withIndex()) {
                val pub = try {
                    ATProtoCrypto.decodeDidKey(keyStr)
                } catch (_: IllegalArgumentException) {
                    continue
                }
                if (pub.verify(signingBytes, sigBytes)) {
                    return index to pub
                }
            }
            throw PlcException.Unauthorized("PLC operation signature is not authorized by any rotation key")
        }

        fun validateCanonicalPlcDid(did: String) {
            if (!DID.isCanonicalPlcDid(did)) {
                throw PlcException.InvalidIdentifier("Invalid canonical did:plc: $did")
            }
        }

        fun validatePreviousCid(cidText: String) {
            val cid = try {
                CidV1.parse(cidText)
            } catch (_: IllegalArgumentException) {
                throw PlcException.InvalidIdentifier("Invalid PLC prev CID: $cidText")
            }
            if (cid.toBase32() != cidText ||
                cid.codec != CidV1.CODEC_DAG_CBOR ||
                cid.hashCodeId != CidV1.HASH_SHA2_256 ||
                cid.digestLength != 32
            ) {
                throw PlcException.InvalidIdentifier("PLC prev CID must be canonical dag-cbor sha2-256 CIDv1: $cidText")
            }
        }

        fun validateForSubmission(
            operation: PlcOperation,
            limits: PlcOperationLimits = PlcOperationLimits.SPECIFICATION,
        ) {
            when (operation) {
                is Regular -> validateWriteFields(
                    rotationKeys = operation.rotationKeys,
                    verificationMethods = operation.verificationMethods,
                    alsoKnownAs = operation.alsoKnownAs,
                    services = operation.services,
                    prev = operation.prev,
                    limits = limits,
                )
                is Tombstone -> validatePreviousCid(operation.prev)
                is LegacyCreate ->
                    throw PlcException.Malformed("Legacy create operations cannot be submitted; use plc_operation")
            }
            val sigBytes = decodeCanonicalSignature(operation.sig)
            if (!isCanonicalOnAnyCurve(sigBytes)) {
                throw PlcException.Malformed("PLC signature is not canonical 64-byte low-S")
            }
            val cbor = operation.canonicalDagCbor()
            if (cbor.size > limits.maxDagCborBytes) {
                throw PlcException.Malformed("PLC operation exceeds ${limits.maxDagCborBytes} DAG-CBOR bytes")
            }
        }

        internal fun validateWriteFields(
            rotationKeys: List<String>,
            verificationMethods: Map<String, String>,
            alsoKnownAs: List<String>,
            services: Map<String, PlcService>,
            prev: String?,
            limits: PlcOperationLimits,
        ) {
            if (rotationKeys.isEmpty() ||
                rotationKeys.size > limits.maxRotationKeys ||
                rotationKeys.toSet().size != rotationKeys.size
            ) {
                throw PlcException.Malformed("PLC operation must contain 1..${limits.maxRotationKeys} unique rotation keys")
            }
            for (rk in rotationKeys) {
                if (rk.length > limits.maxDidKeyLength || runCatching { ATProtoCrypto.decodeDidKey(rk) }.isFailure) {
                    throw PlcException.InvalidIdentifier("PLC rotation key must be a valid P-256 or K-256 did:key: $rk")
                }
            }
            if (verificationMethods.size > limits.maxVerificationMethods) {
                throw PlcException.Malformed("Too many verificationMethods (${verificationMethods.size})")
            }
            for ((name, didKey) in verificationMethods) {
                validateMapKey(name, limits.maxIdentifierLength)
                if (didKey.length > limits.maxDidKeyLength || !isSyntacticDidKey(didKey)) {
                    throw PlcException.InvalidIdentifier("Invalid verificationMethod did:key: $didKey")
                }
            }
            if (alsoKnownAs.size > limits.maxAlsoKnownAs) {
                throw PlcException.Malformed("Too many alsoKnownAs entries (${alsoKnownAs.size})")
            }
            if (!limits.allowsDuplicateAlsoKnownAs && alsoKnownAs.toSet().size != alsoKnownAs.size) {
                throw PlcException.Malformed("Duplicate alsoKnownAs entries are not permitted")
            }
            for (aka in alsoKnownAs) {
                validateWireString(aka, "alsoKnownAs", limits.maxAlsoKnownAsLength)
            }
            if (services.size > limits.maxServices) {
                throw PlcException.Malformed("Too many services (${services.size})")
            }
            for ((name, svc) in services) {
                validateMapKey(name, limits.maxIdentifierLength)
                validateWireString(svc.type, "service.type", limits.maxServiceTypeLength)
                validateWireString(svc.endpoint, "service.endpoint", limits.maxServiceEndpointLength)
            }
            if (prev != null) {
                validatePreviousCid(prev)
            }
        }

        private fun validateMapKey(key: String, maxLen: Int) {
            if (key.isEmpty() || key.length > maxLen || !key.all { it.code in 0x21..0x7E }) {
                throw PlcException.Malformed("Invalid PLC map key '$key'")
            }
        }

        private fun validateWireString(value: String, field: String, maxBytes: Int) {
            val utf8Len = value.toByteArray(Charsets.UTF_8).size
            if (value.isEmpty() || utf8Len > maxBytes || value.any { it.isISOControl() }) {
                throw PlcException.Malformed("Invalid PLC $field")
            }
        }

        private fun isSyntacticDidKey(value: String): Boolean {
            if (!value.startsWith("did:key:z") || value.length <= 9) return false
            for (i in 9 until value.length) {
                val c = value[i]
                val ok = (c in '1'..'9') || (c in 'A'..'H') || (c in 'J'..'N') ||
                    (c in 'P'..'Z') || (c in 'a'..'k') || (c in 'm'..'z')
                if (!ok) return false
            }
            return true
        }

        fun decodeSignedJson(bytes: ByteArray): PlcOperation {
            if (bytes.isEmpty() || bytes.size > MAXIMUM_OPERATION_JSON_BYTES) {
                throw PlcException.Malformed("PLC operation JSON out of byte bounds (${bytes.size})")
            }
            val element = PlcStrictJson.parse(bytes)
            return decodeSignedJsonElement(element)
        }

        fun decodeSignedJson(jsonText: String): PlcOperation =
            decodeSignedJson(jsonText.toByteArray(Charsets.UTF_8))

        internal fun decodeSignedJsonElement(element: JsonElement): PlcOperation {
            val obj = element as? JsonObject
                ?: throw PlcException.Malformed("PLC operation JSON must be an object")
            val kind = (obj["type"] as? JsonPrimitive)?.takeIf { it.isString }?.content
                ?: throw PlcException.Malformed("PLC operation missing string 'type'")

            val op = when (kind) {
                "plc_operation" -> decodeRegularObj(obj)
                "plc_tombstone" -> decodeTombstoneObj(obj)
                "create" -> decodeLegacyCreateObj(obj)
                else -> throw PlcException.Malformed("Unsupported PLC operation type '$kind'")
            }

            val sigBytes = decodeCanonicalSignature(op.sig)
            if (!isCanonicalOnAnyCurve(sigBytes)) {
                throw PlcException.Malformed("PLC operation signature is not canonical low-S")
            }
            return op
        }

        private fun decodeRegularObj(obj: JsonObject): Regular {
            val expected = setOf("type", "rotationKeys", "verificationMethods", "alsoKnownAs", "services", "prev", "sig")
            if (obj.size != expected.size || !obj.keys.containsAll(expected)) {
                throw PlcException.Malformed("PLC regular operation has missing or unexpected fields: ${obj.keys}")
            }
            val rotKeys = parseStrictStringArray(obj["rotationKeys"])
                ?: throw PlcException.Malformed("Invalid rotationKeys")
            if (rotKeys.size > MAXIMUM_READ_ROTATION_KEYS) {
                throw PlcException.Malformed("Too many rotationKeys (${rotKeys.size})")
            }
            val vmMap = parseStrictStringMap(obj["verificationMethods"])
                ?: throw PlcException.Malformed("Invalid verificationMethods")
            val aka = parseStrictStringArray(obj["alsoKnownAs"])
                ?: throw PlcException.Malformed("Invalid alsoKnownAs")
            val rawServices = obj["services"] as? JsonObject
                ?: throw PlcException.Malformed("Invalid services map")
            val services = TreeMap<String, PlcService>()
            for ((k, v) in rawServices) {
                val sObj = v as? JsonObject ?: throw PlcException.Malformed("Invalid service entry '$k'")
                if (sObj.size != 2) throw PlcException.Malformed("Service '$k' must have exactly type and endpoint")
                val sType = (sObj["type"] as? JsonPrimitive)?.takeIf { it.isString }?.content
                    ?: throw PlcException.Malformed("Missing service.type")
                val sEndpoint = (sObj["endpoint"] as? JsonPrimitive)?.takeIf { it.isString }?.content
                    ?: throw PlcException.Malformed("Missing service.endpoint")
                services[k] = PlcService(type = sType, endpoint = sEndpoint)
            }
            val prevVal = obj["prev"]
            val prev = when {
                prevVal is JsonNull -> null
                prevVal is JsonPrimitive && prevVal.isString -> prevVal.content
                else -> throw PlcException.Malformed("Invalid PLC prev field")
            }
            val sig = (obj["sig"] as? JsonPrimitive)?.takeIf { it.isString }?.content
                ?: throw PlcException.Malformed("Invalid PLC sig field")

            return Regular(
                rotationKeys = rotKeys,
                verificationMethods = vmMap,
                alsoKnownAs = aka,
                services = services,
                prev = prev,
                sig = sig,
            )
        }

        private fun decodeTombstoneObj(obj: JsonObject): Tombstone {
            if (obj.size != 3 || !obj.containsKey("type") || !obj.containsKey("prev") || !obj.containsKey("sig")) {
                throw PlcException.Malformed("Invalid PLC tombstone fields")
            }
            val prev = (obj["prev"] as? JsonPrimitive)?.takeIf { it.isString }?.content
                ?: throw PlcException.Malformed("Invalid tombstone prev")
            val sig = (obj["sig"] as? JsonPrimitive)?.takeIf { it.isString }?.content
                ?: throw PlcException.Malformed("Invalid tombstone sig")
            return Tombstone(prev = prev, sig = sig)
        }

        private fun decodeLegacyCreateObj(obj: JsonObject): LegacyCreate {
            val expected = setOf("type", "signingKey", "recoveryKey", "handle", "service", "prev", "sig")
            if (obj.size != expected.size || !obj.keys.containsAll(expected)) {
                throw PlcException.Malformed("Invalid legacy create fields")
            }
            if (obj["prev"] !is JsonNull) {
                throw PlcException.Malformed("Legacy create operation must have prev: null")
            }
            fun str(key: String): String =
                (obj[key] as? JsonPrimitive)?.takeIf { it.isString }?.content
                    ?: throw PlcException.Malformed("Legacy create missing string '$key'")

            return LegacyCreate(
                PlcLegacyCreateOp(
                    signingKey = str("signingKey"),
                    recoveryKey = str("recoveryKey"),
                    handle = str("handle"),
                    service = str("service"),
                    sig = str("sig"),
                )
            )
        }

        private fun parseStrictStringArray(el: JsonElement?): List<String>? {
            val arr = el as? JsonArray ?: return null
            val out = ArrayList<String>(arr.size)
            for (item in arr) {
                val s = (item as? JsonPrimitive)?.takeIf { it.isString }?.content ?: return null
                out.add(s)
            }
            return out
        }

        private fun parseStrictStringMap(el: JsonElement?): Map<String, String>? {
            val obj = el as? JsonObject ?: return null
            val out = TreeMap<String, String>()
            for ((k, v) in obj) {
                val s = (v as? JsonPrimitive)?.takeIf { it.isString }?.content ?: return null
                out[k] = s
            }
            return out
        }

        internal fun encodeDagCbor(op: PlcOperation, includeSignature: Boolean): ByteArray {
            val sig = if (includeSignature) op.sig else null
            return when (op) {
                is Regular -> encodeRegularDagCbor(
                    op.rotationKeys,
                    op.verificationMethods,
                    op.alsoKnownAs,
                    op.services,
                    op.prev,
                    sig,
                )
                is Tombstone -> encodeTombstoneDagCbor(op.prev, sig)
                is LegacyCreate -> encodeLegacyDagCbor(op.value, sig)
            }
        }

        internal fun encodeRegularDagCbor(
            rotationKeys: List<String>,
            verificationMethods: Map<String, String>,
            alsoKnownAs: List<String>,
            services: Map<String, PlcService>,
            prev: String?,
            sig: String?,
        ): ByteArray {
            val map = LinkedHashMap<String, AtprotoDataValue>(8)
            map["type"] = AtprotoDataValue.Text("plc_operation")
            map["rotationKeys"] = AtprotoDataValue.Array(rotationKeys.map { AtprotoDataValue.Text(it) })
            map["verificationMethods"] = AtprotoDataValue.Map(
                verificationMethods.mapValues { (_, v) -> AtprotoDataValue.Text(v) }
            )
            map["alsoKnownAs"] = AtprotoDataValue.Array(alsoKnownAs.map { AtprotoDataValue.Text(it) })
            map["services"] = AtprotoDataValue.Map(
                services.mapValues { (_, svc) ->
                    AtprotoDataValue.Map(
                        mapOf(
                            "type" to AtprotoDataValue.Text(svc.type),
                            "endpoint" to AtprotoDataValue.Text(svc.endpoint),
                        )
                    )
                }
            )
            map["prev"] = if (prev != null) AtprotoDataValue.Text(prev) else AtprotoDataValue.Null
            if (sig != null) {
                map["sig"] = AtprotoDataValue.Text(sig)
            }
            return DagCbor.encode(AtprotoDataValue.Map(map))
        }

        internal fun encodeTombstoneDagCbor(prev: String, sig: String?): ByteArray {
            val map = LinkedHashMap<String, AtprotoDataValue>(3)
            map["type"] = AtprotoDataValue.Text("plc_tombstone")
            map["prev"] = AtprotoDataValue.Text(prev)
            if (sig != null) {
                map["sig"] = AtprotoDataValue.Text(sig)
            }
            return DagCbor.encode(AtprotoDataValue.Map(map))
        }

        internal fun encodeLegacyDagCbor(op: PlcLegacyCreateOp, sig: String?): ByteArray {
            val map = LinkedHashMap<String, AtprotoDataValue>(7)
            map["type"] = AtprotoDataValue.Text("create")
            map["signingKey"] = AtprotoDataValue.Text(op.signingKey)
            map["recoveryKey"] = AtprotoDataValue.Text(op.recoveryKey)
            map["handle"] = AtprotoDataValue.Text(op.handle)
            map["service"] = AtprotoDataValue.Text(op.service)
            map["prev"] = AtprotoDataValue.Null
            if (sig != null) {
                map["sig"] = AtprotoDataValue.Text(sig)
            }
            return DagCbor.encode(AtprotoDataValue.Map(map))
        }

        private fun encodeCanonicalJson(op: PlcOperation): String {
            val sb = StringBuilder(256)
            fun writeStr(s: String) {
                sb.append('"')
                for (c in s) {
                    when (c) {
                        '"' -> sb.append("\\\"")
                        '\\' -> sb.append("\\\\")
                        '\b' -> sb.append("\\b")
                        '\u000C' -> sb.append("\\f")
                        '\n' -> sb.append("\\n")
                        '\r' -> sb.append("\\r")
                        '\t' -> sb.append("\\t")
                        else -> if (c.code < 0x20) {
                            sb.append("\\u%04x".format(c.code))
                        } else {
                            sb.append(c)
                        }
                    }
                }
                sb.append('"')
            }
            fun writeStrList(list: List<String>) {
                sb.append('[')
                for ((i, item) in list.withIndex()) {
                    if (i > 0) sb.append(',')
                    writeStr(item)
                }
                sb.append(']')
            }

            when (op) {
                is Regular -> {
                    // Keys sorted ASCII-lexicographically: alsoKnownAs, prev, rotationKeys, services, sig, type, verificationMethods
                    sb.append('{')
                    writeStr("alsoKnownAs"); sb.append(':'); writeStrList(op.alsoKnownAs); sb.append(',')
                    writeStr("prev"); sb.append(':')
                    if (op.prev != null) writeStr(op.prev) else sb.append("null")
                    sb.append(',')
                    writeStr("rotationKeys"); sb.append(':'); writeStrList(op.rotationKeys); sb.append(',')
                    writeStr("services"); sb.append(":{")
                    var firstSvc = true
                    for ((k, svc) in TreeMap(op.services)) {
                        if (!firstSvc) sb.append(',')
                        firstSvc = false
                        writeStr(k); sb.append(":{")
                        writeStr("endpoint"); sb.append(':'); writeStr(svc.endpoint); sb.append(',')
                        writeStr("type"); sb.append(':'); writeStr(svc.type)
                        sb.append('}')
                    }
                    sb.append("},")
                    writeStr("sig"); sb.append(':'); writeStr(op.sig); sb.append(',')
                    writeStr("type"); sb.append(':'); writeStr("plc_operation"); sb.append(',')
                    writeStr("verificationMethods"); sb.append(":{")
                    var firstVm = true
                    for ((k, v) in TreeMap(op.verificationMethods)) {
                        if (!firstVm) sb.append(',')
                        firstVm = false
                        writeStr(k); sb.append(':'); writeStr(v)
                    }
                    sb.append("}}")
                }
                is Tombstone -> {
                    sb.append('{')
                    writeStr("prev"); sb.append(':'); writeStr(op.prev); sb.append(',')
                    writeStr("sig"); sb.append(':'); writeStr(op.sig); sb.append(',')
                    writeStr("type"); sb.append(':'); writeStr("plc_tombstone")
                    sb.append('}')
                }
                is LegacyCreate -> {
                    val l = op.value
                    sb.append('{')
                    writeStr("handle"); sb.append(':'); writeStr(l.handle); sb.append(',')
                    writeStr("prev"); sb.append(":null,")
                    writeStr("recoveryKey"); sb.append(':'); writeStr(l.recoveryKey); sb.append(',')
                    writeStr("service"); sb.append(':'); writeStr(l.service); sb.append(',')
                    writeStr("sig"); sb.append(':'); writeStr(l.sig); sb.append(',')
                    writeStr("signingKey"); sb.append(':'); writeStr(l.signingKey); sb.append(',')
                    writeStr("type"); sb.append(':'); writeStr("create")
                    sb.append('}')
                }
            }
            return sb.toString()
        }

        internal fun encodeBase64UrlUnpadded(bytes: ByteArray): String =
            B64URL_ENCODER.encodeToString(bytes)

        internal fun decodeCanonicalSignature(sigText: String): ByteArray {
            // 64 bytes in unpadded base64url is always exactly 86 chars
            if (sigText.length != 86) {
                throw PlcException.Malformed("PLC signature must be 86-char unpadded base64url (got len=${sigText.length})")
            }
            val bytes = try {
                B64URL_DECODER.decode(sigText)
            } catch (e: IllegalArgumentException) {
                throw PlcException.Malformed("Invalid base64url in PLC signature", e)
            }
            if (bytes.size != 64 || encodeBase64UrlUnpadded(bytes) != sigText) {
                throw PlcException.Malformed("Non-canonical base64url PLC signature")
            }
            return bytes
        }

        private fun isCanonicalOnAnyCurve(sig: ByteArray): Boolean =
            ATProtoCrypto.isLowS(sig, ATProtoCurve.P256) || ATProtoCrypto.isLowS(sig, ATProtoCurve.K256)

        private fun encodeBase32Lower(bytes: ByteArray): String {
            val out = CharArray((bytes.size * 8 + 4) / 5)
            var outIdx = 0
            var buffer = 0
            var bits = 0
            for (b in bytes) {
                buffer = (buffer shl 8) or (b.toInt() and 0xFF)
                bits += 8
                while (bits >= 5) {
                    bits -= 5
                    out[outIdx++] = BASE32_LOWER[(buffer ushr bits) and 0x1F]
                }
            }
            if (bits > 0) {
                out[outIdx++] = BASE32_LOWER[(buffer shl (5 - bits)) and 0x1F]
            }
            return String(out, 0, outIdx)
        }
    }
}

class PlcOperationDraft(
    val rotationKeys: MutableList<String>,
    val verificationMethods: MutableMap<String, String>,
    val alsoKnownAs: MutableList<String>,
    val services: MutableMap<String, PlcService>,
) {
    fun setHandle(handle: String) {
        val clean = handle.removePrefix("at://").lowercase()
        val uri = "at://$clean"
        val idx = alsoKnownAs.indexOfFirst { it.startsWith("at://") }
        if (idx >= 0) alsoKnownAs[idx] = uri else alsoKnownAs.add(0, uri)
    }

    fun setPds(endpoint: String) {
        services[PlcDocumentData.PDS_SERVICE_ID] = PlcService(
            type = PlcDocumentData.PDS_SERVICE_TYPE,
            endpoint = endpoint.trimEnd('/'),
        )
    }

    fun setAtprotoKey(signingDidKey: String) {
        val valid = runCatching { ATProtoCrypto.decodeDidKey(signingDidKey).toDidKey() }.getOrElse {
            throw PlcException.InvalidIdentifier("Invalid #atproto did:key: $signingDidKey")
        }
        verificationMethods[PlcDocumentData.SIGNING_KEY_ID] = valid
    }

    companion object {
        fun fromData(data: PlcDocumentData): PlcOperationDraft = PlcOperationDraft(
            rotationKeys = data.rotationKeys.distinct().toMutableList(),
            verificationMethods = TreeMap(data.verificationMethods),
            alsoKnownAs = data.alsoKnownAs.distinct().toMutableList(),
            services = TreeMap(data.services),
        )
    }
}

/**
 * Strict RFC 8259 JSON parser used for PLC wire payloads: rejects duplicate object keys,
 * invalid UTF-8, lone UTF-16 surrogates, trailing commas, and depth > 64.
 */
internal object PlcStrictJson {
    private const val MAX_DEPTH = 64

    fun parse(bytes: ByteArray): JsonElement {
        val decoder = Charsets.UTF_8.newDecoder()
            .onMalformedInput(java.nio.charset.CodingErrorAction.REPORT)
            .onUnmappableCharacter(java.nio.charset.CodingErrorAction.REPORT)
        val text = try {
            decoder.decode(java.nio.ByteBuffer.wrap(bytes)).toString()
        } catch (e: Exception) {
            throw PlcException.Malformed("Invalid UTF-8 in PLC JSON", e)
        }
        return Parser(text).parseRoot()
    }

    private class Parser(private val src: String) {
        private var pos = 0
        private val len = src.length

        fun parseRoot(): JsonElement {
            skipWs()
            if (pos >= len) throw PlcException.Malformed("Empty PLC JSON")
            val v = parseValue(0)
            skipWs()
            if (pos != len) throw PlcException.Malformed("Trailing tokens in PLC JSON at $pos")
            return v
        }

        private fun skipWs() {
            while (pos < len) {
                when (src[pos]) {
                    ' ', '\t', '\r', '\n' -> pos++
                    else -> return
                }
            }
        }

        private fun parseValue(depth: Int): JsonElement {
            if (depth > MAX_DEPTH) throw PlcException.Malformed("PLC JSON exceeded depth limit")
            skipWs()
            if (pos >= len) throw PlcException.Malformed("Unexpected EOF in PLC JSON")
            return when (src[pos]) {
                '{' -> parseObject(depth + 1)
                '[' -> parseArray(depth + 1)
                '"' -> JsonPrimitive(parseString())
                't' -> { expect("true"); JsonPrimitive(true) }
                'f' -> { expect("false"); JsonPrimitive(false) }
                'n' -> { expect("null"); JsonNull }
                '-', in '0'..'9' -> parseNumber()
                else -> throw PlcException.Malformed("Unexpected JSON token '${src[pos]}' at $pos")
            }
        }

        private fun expect(lit: String) {
            if (!src.startsWith(lit, pos)) throw PlcException.Malformed("Invalid literal at $pos")
            pos += lit.length
        }

        private fun parseObject(depth: Int): JsonObject {
            pos++ // '{'
            skipWs()
            val map = LinkedHashMap<String, JsonElement>()
            if (pos < len && src[pos] == '}') {
                pos++
                return JsonObject(map)
            }
            while (true) {
                skipWs()
                if (pos >= len || src[pos] != '"') throw PlcException.Malformed("Expected string key at $pos")
                val key = parseString()
                if (map.containsKey(key)) {
                    throw PlcException.Malformed("Duplicate JSON key '$key' in PLC payload")
                }
                skipWs()
                if (pos >= len || src[pos] != ':') throw PlcException.Malformed("Expected ':' at $pos")
                pos++
                map[key] = parseValue(depth)
                skipWs()
                if (pos >= len) throw PlcException.Malformed("Unterminated JSON object")
                when (src[pos]) {
                    ',' -> {
                        pos++
                        skipWs()
                        if (pos < len && src[pos] == '}') throw PlcException.Malformed("Trailing comma in object")
                    }
                    '}' -> {
                        pos++
                        return JsonObject(map)
                    }
                    else -> throw PlcException.Malformed("Expected ',' or '}' at $pos")
                }
            }
        }

        private fun parseArray(depth: Int): JsonArray {
            pos++ // '['
            skipWs()
            val list = ArrayList<JsonElement>()
            if (pos < len && src[pos] == ']') {
                pos++
                return JsonArray(list)
            }
            while (true) {
                list.add(parseValue(depth))
                skipWs()
                if (pos >= len) throw PlcException.Malformed("Unterminated JSON array")
                when (src[pos]) {
                    ',' -> {
                        pos++
                        skipWs()
                        if (pos < len && src[pos] == ']') throw PlcException.Malformed("Trailing comma in array")
                    }
                    ']' -> {
                        pos++
                        return JsonArray(list)
                    }
                    else -> throw PlcException.Malformed("Expected ',' or ']' at $pos")
                }
            }
        }

        private fun parseString(): String {
            pos++ // '"'
            val sb = StringBuilder()
            while (pos < len) {
                val c = src[pos++]
                if (c == '"') {
                    validateSurrogates(sb)
                    return sb.toString()
                }
                if (c.code < 0x20) throw PlcException.Malformed("Unescaped control char in JSON string")
                if (c == '\\') {
                    if (pos >= len) throw PlcException.Malformed("Unterminated escape in JSON string")
                    when (val esc = src[pos++]) {
                        '"' -> sb.append('"')
                        '\\' -> sb.append('\\')
                        '/' -> sb.append('/')
                        'b' -> sb.append('\b')
                        'f' -> sb.append('\u000C')
                        'n' -> sb.append('\n')
                        'r' -> sb.append('\r')
                        't' -> sb.append('\t')
                        'u' -> {
                            if (pos + 4 > len) throw PlcException.Malformed("Truncated \\uXXXX escape")
                            val hex = src.substring(pos, pos + 4)
                            val code = hex.toIntOrNull(16)
                                ?: throw PlcException.Malformed("Invalid \\u$hex escape")
                            pos += 4
                            sb.append(code.toChar())
                        }
                        else -> throw PlcException.Malformed("Invalid JSON escape '\\$esc'")
                    }
                } else {
                    sb.append(c)
                }
            }
            throw PlcException.Malformed("Unterminated JSON string")
        }

        private fun validateSurrogates(sb: CharSequence) {
            var i = 0
            while (i < sb.length) {
                val ch = sb[i]
                if (ch.isHighSurrogate()) {
                    if (i + 1 >= sb.length || !sb[i + 1].isLowSurrogate()) {
                        throw PlcException.Malformed("Lone high surrogate in PLC JSON string")
                    }
                    i += 2
                } else if (ch.isLowSurrogate()) {
                    throw PlcException.Malformed("Lone low surrogate in PLC JSON string")
                } else {
                    i++
                }
            }
        }

        private fun parseNumber(): JsonPrimitive {
            val start = pos
            if (src[pos] == '-') pos++
            if (pos >= len || src[pos] !in '0'..'9') throw PlcException.Malformed("Invalid JSON number")
            if (src[pos] == '0') {
                pos++
                if (pos < len && src[pos] in '0'..'9') throw PlcException.Malformed("Leading zero in JSON number")
            } else {
                while (pos < len && src[pos] in '0'..'9') pos++
            }
            if (pos < len && (src[pos] == '.' || src[pos] == 'e' || src[pos] == 'E')) {
                throw PlcException.Malformed("Fractional or exponent numbers not allowed in PLC JSON")
            }
            val token = src.substring(start, pos)
            val longVal = token.toLongOrNull() ?: throw PlcException.Malformed("Integer out of range: $token")
            return JsonPrimitive(longVal)
        }
    }
}

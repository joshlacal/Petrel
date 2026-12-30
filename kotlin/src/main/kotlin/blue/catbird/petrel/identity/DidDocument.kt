@file:OptIn(blue.catbird.petrel.network.InternalPetrelApi::class)

package blue.catbird.petrel.identity

import blue.catbird.petrel.core.crypto.ATProtoCrypto
import blue.catbird.petrel.core.crypto.ATProtoCurve
import blue.catbird.petrel.core.types.DID
import blue.catbird.petrel.core.types.Handle
import blue.catbird.petrel.network.SsrfHostPolicy
import io.ktor.http.Url
import kotlinx.serialization.KSerializer
import kotlinx.serialization.SerialName
import kotlinx.serialization.Serializable
import kotlinx.serialization.SerializationException
import kotlinx.serialization.descriptors.SerialDescriptor
import kotlinx.serialization.descriptors.buildClassSerialDescriptor
import kotlinx.serialization.encoding.Decoder
import kotlinx.serialization.encoding.Encoder
import kotlinx.serialization.json.Json
import kotlinx.serialization.json.JsonArray
import kotlinx.serialization.json.JsonDecoder
import kotlinx.serialization.json.JsonElement
import kotlinx.serialization.json.JsonEncoder
import kotlinx.serialization.json.JsonNull
import kotlinx.serialization.json.JsonObject
import kotlinx.serialization.json.JsonPrimitive
import kotlinx.serialization.json.buildJsonArray
import kotlinx.serialization.json.buildJsonObject

@Serializable
data class VerificationMethod(
    val id: String,
    val type: String,
    val controller: DID,
    val publicKeyMultibase: String = "",
)

@Serializable
data class DidService(
    val id: String,
    val type: String,
    val serviceEndpoint: String? = null,
)

enum class ServiceKind(val fragment: String, val requiredType: String) {
    PDS("#atproto_pds", "AtprotoPersonalDataServer"),
    LABELER("#atproto_labeler", "AtprotoLabeler"),
    FEED_GENERATOR("#bsky_fg", "BskyFeedGenerator"),
    NOTIFICATIONS("#bsky_notif", "BskyNotificationService"),
    CHAT("#bsky_chat", "BskyChatService"),
    APP_VIEW("#bsky_appview", "BskyAppView"),
}

data class DidServiceIdentifier(
    val id: String,
    val type: String? = null,
) {
    val normalizedId: String = if (id.startsWith('#')) id else "#$id"

    companion object {
        fun pds(): DidServiceIdentifier = fromKind(ServiceKind.PDS)
        fun labeler(): DidServiceIdentifier = fromKind(ServiceKind.LABELER)
        fun feedGenerator(): DidServiceIdentifier = fromKind(ServiceKind.FEED_GENERATOR)
        fun notifications(): DidServiceIdentifier = fromKind(ServiceKind.NOTIFICATIONS)
        fun chat(): DidServiceIdentifier = fromKind(ServiceKind.CHAT)
        fun appView(): DidServiceIdentifier = fromKind(ServiceKind.APP_VIEW)

        fun fromKind(kind: ServiceKind): DidServiceIdentifier =
            DidServiceIdentifier(id = kind.fragment, type = kind.requiredType)
    }
}

internal data class UnreadableServiceEntry(
    val position: Int,
    val id: String,
    val type: String?,
)

/**
 * AT Protocol W3C DID Document representation with strict `#atproto` verification key
 * decoding (P-256 & K-256 `Multikey` and legacy W3C multibase) and `#atproto_pds`
 * service origin validation.
 */
@Serializable(with = DidDocumentSerializer::class)
class DidDocument internal constructor(
    val id: DID,
    @SerialName("@context")
    val context: List<String> = DEFAULT_CONTEXT,
    val alsoKnownAs: List<String> = emptyList(),
    val verificationMethod: List<VerificationMethod> = emptyList(),
    val service: List<DidService> = emptyList(),
    internal val unreadableServices: List<UnreadableServiceEntry> = emptyList(),
) {
    constructor(
        id: DID,
        context: List<String> = DEFAULT_CONTEXT,
        alsoKnownAs: List<String> = emptyList(),
        verificationMethod: List<VerificationMethod> = emptyList(),
        service: List<DidService> = emptyList(),
    ) : this(
        id = id,
        context = context,
        alsoKnownAs = alsoKnownAs,
        verificationMethod = verificationMethod,
        service = service,
        unreadableServices = emptyList(),
    )

    /**
     * First syntactically valid `at://<handle>` alias in [alsoKnownAs] (unverified until forward check).
     */
    fun claimedHandle(): Handle? {
        for (alias in alsoKnownAs) {
            if (!alias.startsWith("at://")) continue
            val candidate = alias.substring(5)
            if (Handle.isValid(candidate)) {
                return Handle(candidate)
            }
        }
        return null
    }

    /**
     * Returns the first [VerificationMethod] matching [fragment] (`#id` or `<did>#id`), regardless of controller.
     */
    fun verificationMethod(fragment: String): VerificationMethod? {
        val norm = normalizeFragment(fragment)
        return verificationMethod.firstOrNull { matchesFragment(it.id, norm) }
    }

    /**
     * Extracts the first valid P-256 or K-256 [ATProtoCrypto.PublicKey] at `#atproto` controlled by [id].
     */
    fun atprotoSigningKey(): ATProtoCrypto.PublicKey =
        validVerificationKeys("#atproto").firstOrNull()
            ?: throw IdentityException.MissingSigningKey(id)

    /**
     * Extracts the `#atproto` verification key formatted as canonical `did:key:z...`.
     */
    fun atprotoSigningDidKey(): String = atprotoSigningKey().toDidKey()

    /**
     * Extracts the first valid P-256 or K-256 [ATProtoCrypto.PublicKey] at [fragment] controlled by [id].
     */
    fun verificationKey(fragment: String): ATProtoCrypto.PublicKey {
        val norm = normalizeFragment(fragment)
        return validVerificationKeys(norm).firstOrNull()
            ?: throw IdentityException.MissingVerificationMethod(id, norm)
    }

    /**
     * Resolves a `serviceAuth` verification key for [expectedDid] and [keyId] (`#atproto`, `<did>#atproto`, or `atproto`),
     * rejecting foreign DID prefixes and malformed fragments.
     */
    fun serviceAuthSigningKey(expectedDid: String, keyId: String = "#atproto"): ATProtoCrypto.PublicKey {
        if (id.value != expectedDid) {
            throw IdentityException.DocumentIdMismatch(
                expected = runCatching { DID.parse(expectedDid) }.getOrElse { id },
                actual = id,
            )
        }
        val fragment = parseServiceAuthKeyFragment(expectedDid, keyId)
            ?: throw IdentityException.MissingVerificationMethod(id, keyId)
        return if (fragment == "#atproto") atprotoSigningKey() else verificationKey(fragment)
    }

    /**
     * Extracts and validates the required `#atproto_pds` (`AtprotoPersonalDataServer`) origin URL.
     */
    fun pdsUrl(allowDevelopmentHosts: Boolean = false): String =
        serviceEndpoint(DidServiceIdentifier.pds(), allowDevelopmentHosts)

    /**
     * Returns the validated `#atproto_pds` origin URL, or `null` if absent or invalid.
     */
    fun pdsEndpointOrNull(allowDevelopmentHosts: Boolean = false): String? =
        runCatching { validatedServiceEndpoint(DidServiceIdentifier.pds(), allowDevelopmentHosts) }.getOrNull()

    fun service(kind: ServiceKind): DidService? =
        serviceFor(DidServiceIdentifier.fromKind(kind))

    fun serviceFor(identifier: DidServiceIdentifier): DidService? =
        when (val entry = firstServiceEntry(identifier)) {
            is ServiceLookup.Readable -> entry.service
            else -> null
        }

    /**
     * Validates a service endpoint for [identifier], returning `null` when no matching service exists,
     * or throwing [IdentityException.InvalidServiceEndpoint] when the first matching entry is malformed or unsafe.
     */
    fun validatedServiceEndpoint(
        identifier: DidServiceIdentifier,
        allowDevelopmentHosts: Boolean = false,
    ): String? {
        val svc = when (val entry = firstServiceEntry(identifier)) {
            ServiceLookup.None -> return null
            ServiceLookup.Unreadable ->
                throw IdentityException.InvalidServiceEndpoint(id, identifier.normalizedId)
            is ServiceLookup.Readable -> entry.service
        }
        val rawEndpoint = svc.serviceEndpoint
            ?: throw IdentityException.InvalidServiceEndpoint(id, identifier.normalizedId)
        return validateServiceOrigin(rawEndpoint, allowDevelopmentHosts)
            ?: throw IdentityException.InvalidServiceEndpoint(id, identifier.normalizedId)
    }

    /**
     * Resolves and validates a required service endpoint, throwing [IdentityException.MissingService] if absent.
     */
    fun serviceEndpoint(
        identifier: DidServiceIdentifier,
        allowDevelopmentHosts: Boolean = false,
    ): String =
        validatedServiceEndpoint(identifier, allowDevelopmentHosts)
            ?: throw IdentityException.MissingService(id, identifier.normalizedId)

    private sealed interface ServiceLookup {
        data object None : ServiceLookup
        data object Unreadable : ServiceLookup
        data class Readable(val service: DidService) : ServiceLookup
    }

    private fun firstServiceEntry(identifier: DidServiceIdentifier): ServiceLookup {
        fun matches(entryId: String, entryType: String?): Boolean {
            if (!matchesFragment(entryId, identifier.normalizedId)) return false
            return identifier.type == null || identifier.type == entryType
        }

        var rIdx = 0
        var uIdx = 0
        val total = service.size + unreadableServices.size
        for (pos in 0 until total) {
            if (uIdx < unreadableServices.size && unreadableServices[uIdx].position == pos) {
                val u = unreadableServices[uIdx++]
                if (matches(u.id, u.type)) return ServiceLookup.Unreadable
            } else if (rIdx < service.size) {
                val s = service[rIdx++]
                if (matches(s.id, s.type)) return ServiceLookup.Readable(s)
            }
        }
        return ServiceLookup.None
    }

    private fun validVerificationKeys(normalizedFragment: String): Sequence<ATProtoCrypto.PublicKey> =
        verificationMethod.asSequence()
            .filter { it.controller == id && matchesFragment(it.id, normalizedFragment) }
            .mapNotNull { decodeVerificationMethodKey(it) }

    private fun matchesFragment(candidateId: String, normalizedFragment: String): Boolean {
        if (candidateId == normalizedFragment) return true
        if (candidateId.startsWith(id.value) && candidateId.substring(id.value.length) == normalizedFragment) {
            return true
        }
        return false
    }

    override fun equals(other: Any?): Boolean {
        if (this === other) return true
        if (other !is DidDocument) return false
        return id == other.id &&
            context == other.context &&
            alsoKnownAs == other.alsoKnownAs &&
            verificationMethod == other.verificationMethod &&
            service == other.service
    }

    override fun hashCode(): Int {
        var result = id.hashCode()
        result = 31 * result + context.hashCode()
        result = 31 * result + alsoKnownAs.hashCode()
        result = 31 * result + verificationMethod.hashCode()
        result = 31 * result + service.hashCode()
        return result
    }

    override fun toString(): String =
        "DidDocument(id=$id, alsoKnownAs=$alsoKnownAs, services=${service.size}, keys=${verificationMethod.size})"

    companion object {
        val DEFAULT_CONTEXT: List<String> = listOf("https://www.w3.org/ns/did/v1")

        private val JSON = Json {
            ignoreUnknownKeys = true
            isLenient = false
        }

        fun parseJson(jsonText: String): DidDocument =
            JSON.decodeFromString(DidDocumentSerializer, jsonText)

        fun parseBytes(bytes: ByteArray): DidDocument =
            parseJson(bytes.toString(Charsets.UTF_8))

        fun encodeJson(doc: DidDocument): String =
            JSON.encodeToString(DidDocumentSerializer, doc)

        internal fun normalizeFragment(fragment: String): String =
            if (fragment.startsWith('#')) fragment else "#$fragment"

        internal fun parseServiceAuthKeyFragment(did: String, keyId: String): String? {
            fun validBody(body: String): Boolean =
                body.isNotEmpty() &&
                    body.none { it == '#' || it == '?' || it == '/' || it.code <= 0x20 || it.code == 0x7F }

            if (keyId.startsWith('#')) {
                return if (validBody(keyId.substring(1))) keyId else null
            }
            val hashIdx = keyId.indexOf('#')
            if (hashIdx >= 0) {
                val prefix = keyId.substring(0, hashIdx)
                val frag = keyId.substring(hashIdx + 1)
                return if (prefix == did && validBody(frag)) "#$frag" else null
            }
            return if (!keyId.contains(':') && validBody(keyId)) "#$keyId" else null
        }

        internal fun decodeVerificationMethodKey(method: VerificationMethod): ATProtoCrypto.PublicKey? {
            val mb = method.publicKeyMultibase
            if (!mb.startsWith('z') || mb.length !in 2..256) return null
            return try {
                when (method.type) {
                    "Multikey" -> ATProtoCrypto.decodeMultikey(mb)
                    "EcdsaSecp256r1VerificationKey2019" ->
                        ATProtoCrypto.decodeLegacyMultibase(mb, ATProtoCurve.P256)
                    "EcdsaSecp256k1VerificationKey2019" ->
                        ATProtoCrypto.decodeLegacyMultibase(mb, ATProtoCurve.K256)
                    else -> null
                }
            } catch (_: IllegalArgumentException) {
                null
            }
        }

        /**
         * Validates that [endpoint] is a strict bare `https://` origin (or `http://` on `localhost`/`.test`
         * when [allowDevelopmentHosts] is enabled) with no path segments, query, fragment, userinfo,
         * control/whitespace characters, or disallowed SSRF addresses.
         */
        internal fun validateServiceOrigin(endpoint: String, allowDevelopmentHosts: Boolean): String? {
            if (endpoint.isEmpty() || endpoint.any { it.code <= 0x20 || it.code == 0x7F }) return null
            val schemeSep = endpoint.indexOf("://")
            if (schemeSep <= 0) return null
            val rawScheme = endpoint.substring(0, schemeSep).lowercase()
            if (rawScheme != "https" && rawScheme != "http") return null

            val afterScheme = endpoint.substring(schemeSep + 3)
            val authority = if (afterScheme.endsWith('/')) afterScheme.dropLast(1) else afterScheme
            if (authority.isEmpty() || authority.any { it == '/' || it == '\\' || it == '@' || it == '?' || it == '#' }) {
                return null
            }

            val url = runCatching { Url(endpoint) }.getOrNull() ?: return null
            val host = url.host.lowercase().removePrefix("[").removeSuffix("]")
            if (host.isEmpty()) return null
            if (!url.user.isNullOrEmpty() || !url.password.isNullOrEmpty()) return null
            if (url.encodedQuery.isNotEmpty() || url.encodedFragment.isNotEmpty()) return null
            if (url.encodedPath.isNotEmpty() && url.encodedPath != "/") return null

            val isDevHost = host == "localhost" || host.endsWith(".localhost") ||
                host == "127.0.0.1" || host == "::1" || host.endsWith(".test")

            if (rawScheme == "http" && !(allowDevelopmentHosts && isDevHost)) {
                return null
            }
            if (SsrfHostPolicy.isBlockedTargetHost(host, allowLoopback = allowDevelopmentHosts)) {
                return null
            }
            // Also block IP literals on public HTTPS endpoints when !allowDevelopmentHosts (e.g. https://127.0.0.1)
            if (!allowDevelopmentHosts && (host == "localhost" || host.endsWith(".localhost"))) {
                return null
            }
            val defaultPort = if (rawScheme == "https") 443 else 80
            val portSuffix = if (url.specifiedPort != 0 && url.specifiedPort != defaultPort) {
                ":${url.specifiedPort}"
            } else {
                ""
            }
            val formattedHost = if (host.contains(':')) "[$host]" else host
            return "$rawScheme://$formattedHost$portSuffix"
        }
    }
}

object DidDocumentSerializer : KSerializer<DidDocument> {
    override val descriptor: SerialDescriptor =
        buildClassSerialDescriptor("blue.catbird.petrel.identity.DidDocument")

    override fun serialize(encoder: Encoder, value: DidDocument) {
        val jsonEncoder = encoder as? JsonEncoder
            ?: throw SerializationException("DidDocument supports JSON serialization only")
        val obj = buildJsonObject {
            put("@context", buildJsonArray { value.context.forEach { add(JsonPrimitive(it)) } })
            put("id", JsonPrimitive(value.id.value))
            put("alsoKnownAs", buildJsonArray { value.alsoKnownAs.forEach { add(JsonPrimitive(it)) } })
            put(
                "verificationMethod",
                buildJsonArray {
                    for (vm in value.verificationMethod) {
                        add(
                            buildJsonObject {
                                put("id", JsonPrimitive(vm.id))
                                put("type", JsonPrimitive(vm.type))
                                put("controller", JsonPrimitive(vm.controller.value))
                                put("publicKeyMultibase", JsonPrimitive(vm.publicKeyMultibase))
                            }
                        )
                    }
                }
            )
            put(
                "service",
                buildJsonArray {
                    for (svc in value.service) {
                        add(
                            buildJsonObject {
                                put("id", JsonPrimitive(svc.id))
                                put("type", JsonPrimitive(svc.type))
                                if (svc.serviceEndpoint != null) {
                                    put("serviceEndpoint", JsonPrimitive(svc.serviceEndpoint))
                                }
                            }
                        )
                    }
                }
            )
        }
        jsonEncoder.encodeJsonElement(obj)
    }

    override fun deserialize(decoder: Decoder): DidDocument {
        val jsonDecoder = decoder as? JsonDecoder
            ?: throw SerializationException("DidDocument supports JSON deserialization only")
        val obj = jsonDecoder.decodeJsonElement() as? JsonObject
            ?: throw SerializationException("DID document must be a JSON object")

        val idStr = (obj["id"] as? JsonPrimitive)?.takeIf { it.isString }?.content
            ?: throw SerializationException("DID document missing string 'id'")
        val id = try {
            DID.parse(idStr)
        } catch (e: IllegalArgumentException) {
            throw SerializationException("Invalid DID document 'id': $idStr", e)
        }

        val context = parseStringListFlexible(obj["@context"]).ifEmpty { DidDocument.DEFAULT_CONTEXT }
        val alsoKnownAs = parseStringListFlexible(obj["alsoKnownAs"])

        val verificationMethods = ArrayList<VerificationMethod>()
        (obj["verificationMethod"] as? JsonArray)?.forEach { item ->
            val vmObj = item as? JsonObject ?: return@forEach
            val vmId = (vmObj["id"] as? JsonPrimitive)?.takeIf { it.isString }?.content ?: return@forEach
            val vmType = (vmObj["type"] as? JsonPrimitive)?.takeIf { it.isString }?.content ?: return@forEach
            val ctrlStr = (vmObj["controller"] as? JsonPrimitive)?.takeIf { it.isString }?.content ?: return@forEach
            val ctrl = runCatching { DID.parse(ctrlStr) }.getOrNull() ?: return@forEach
            val mbVal = vmObj["publicKeyMultibase"]
            val mb = when {
                mbVal == null || mbVal is JsonNull -> ""
                mbVal is JsonPrimitive && mbVal.isString -> mbVal.content
                else -> return@forEach
            }
            verificationMethods.add(
                VerificationMethod(
                    id = vmId,
                    type = vmType,
                    controller = ctrl,
                    publicKeyMultibase = mb,
                )
            )
        }

        val services = ArrayList<DidService>()
        val unreadable = ArrayList<UnreadableServiceEntry>()
        (obj["service"] as? JsonArray)?.forEach { item ->
            val svcObj = item as? JsonObject ?: return@forEach
            val svcId = (svcObj["id"] as? JsonPrimitive)?.takeIf { it.isString }?.content ?: return@forEach
            val svcType = (svcObj["type"] as? JsonPrimitive)?.takeIf { it.isString }?.content
            val svcEndpoint = (svcObj["serviceEndpoint"] as? JsonPrimitive)?.takeIf { it.isString }?.content
            if (svcType != null && svcEndpoint != null) {
                services.add(DidService(id = svcId, type = svcType, serviceEndpoint = svcEndpoint))
            } else {
                val pos = services.size + unreadable.size
                unreadable.add(UnreadableServiceEntry(position = pos, id = svcId, type = svcType))
            }
        }

        return DidDocument(
            id = id,
            context = context,
            alsoKnownAs = alsoKnownAs,
            verificationMethod = verificationMethods,
            service = services,
            unreadableServices = unreadable,
        )
    }

    private fun parseStringListFlexible(element: JsonElement?): List<String> = when (element) {
        is JsonArray -> element.mapNotNull { (it as? JsonPrimitive)?.takeIf(JsonPrimitive::isString)?.content }
        is JsonPrimitive -> if (element.isString) listOf(element.content) else emptyList()
        else -> emptyList()
    }
}

@file:OptIn(blue.catbird.petrel.network.InternalPetrelApi::class)

package blue.catbird.petrel.identity

import blue.catbird.petrel.core.types.DID
import blue.catbird.petrel.network.PublicNetworkHttpClient
import blue.catbird.petrel.network.SsrfHostPolicy
import io.ktor.client.HttpClient
import io.ktor.client.request.header
import io.ktor.client.request.prepareGet
import io.ktor.client.statement.bodyAsChannel
import io.ktor.http.HttpHeaders
import io.ktor.http.Url
import io.ktor.utils.io.ByteReadChannel
import io.ktor.utils.io.readAvailable
import java.io.ByteArrayOutputStream
import kotlin.coroutines.cancellation.CancellationException

/**
 * Validated AT Protocol host-only `did:web` identifier.
 *
 * Strictly rejects path segments (`did:web:example.com:user` -> [IdentityException.UnsupportedDidWebPath]),
 * non-localhost ports (`did:web:example.com%3A8443` -> [IdentityException.InvalidDidWeb]),
 * IP literals, uppercase characters, and reserved special-use TLDs.
 */
data class DidWebIdentifier(
    val did: String,
    val host: String,
    val port: Int? = null,
) {
    val isDevelopmentHost: Boolean
        get() = host == "localhost" || host.endsWith(".test")

    fun documentUrl(): String {
        val scheme = if (host == "localhost") "http" else "https"
        val portPart = if (port != null) ":$port" else ""
        return "$scheme://$host$portPart/.well-known/did.json"
    }

    companion object {
        private val RESERVED_TLDS = setOf(
            "alt",
            "arpa",
            "example",
            "internal",
            "invalid",
            "local",
            "localhost",
            "onion",
        )

        fun isValid(did: String, allowDevelopmentHosts: Boolean = false): Boolean =
            runCatching { parse(did, allowDevelopmentHosts) }.isSuccess

        fun parse(did: String, allowDevelopmentHosts: Boolean = false): DidWebIdentifier {
            if (!did.startsWith("did:web:")) {
                throw IdentityException.InvalidDidWeb(did, "not a did:web identifier")
            }
            val authority = did.substring("did:web:".length)
            if (did.length > 2048 || authority.isEmpty() || authority.endsWith(':') || authority.endsWith('%')) {
                throw IdentityException.InvalidDidWeb(did, "malformed did:web syntax")
            }
            for (c in authority) {
                val ok = (c in 'a'..'z') || (c in 'A'..'Z') || (c in '0'..'9') ||
                    c == '.' || c == '_' || c == ':' || c == '%' || c == '-'
                if (!ok) {
                    throw IdentityException.InvalidDidWeb(did, "disallowed character in did:web")
                }
            }
            if (authority.contains(':')) {
                throw IdentityException.UnsupportedDidWebPath(did)
            }

            // Locate optional %3A / %3a port separator
            var portSepIdx = -1
            var i = 0
            while (i + 2 < authority.length) {
                if (authority[i] == '%' &&
                    authority[i + 1] == '3' &&
                    (authority[i + 2] == 'A' || authority[i + 2] == 'a')
                ) {
                    portSepIdx = i
                    break
                }
                i++
            }

            val hostPart: String
            val portStr: String?
            if (portSepIdx >= 0) {
                hostPart = authority.substring(0, portSepIdx)
                portStr = authority.substring(portSepIdx + 3)
            } else {
                hostPart = authority
                portStr = null
            }

            if (hostPart.isEmpty() || hostPart.contains('%')) {
                throw IdentityException.InvalidDidWeb(did, "invalid did:web hostname")
            }

            if (hostPart == "localhost") {
                if (!allowDevelopmentHosts) {
                    throw IdentityException.InvalidDidWeb(did, "did:web:localhost requires allowDevelopmentHosts=true")
                }
            } else {
                if (portStr != null) {
                    throw IdentityException.InvalidDidWeb(did, "ports are only permitted on did:web:localhost")
                }
                val tld = validateLowercaseHostname(hostPart)
                    ?: throw IdentityException.InvalidDidWeb(did, "invalid did:web hostname")
                if (tld in RESERVED_TLDS) {
                    throw IdentityException.InvalidDidWeb(did, "reserved TLD .$tld")
                }
                if (tld == "test" && !allowDevelopmentHosts) {
                    throw IdentityException.InvalidDidWeb(did, ".test TLD requires allowDevelopmentHosts=true")
                }
            }

            val parsedPort = if (portStr != null) {
                if (portStr.isEmpty() || portStr.length > 5 || (portStr.length > 1 && portStr[0] == '0') ||
                    !portStr.all { it in '0'..'9' }
                ) {
                    throw IdentityException.InvalidDidWeb(did, "invalid did:web port '$portStr'")
                }
                val p = portStr.toIntOrNull() ?: throw IdentityException.InvalidDidWeb(did, "invalid did:web port")
                if (p !in 1..65535) {
                    throw IdentityException.InvalidDidWeb(did, "did:web port out of range 1..65535")
                }
                p
            } else {
                null
            }

            return DidWebIdentifier(did = did, host = hostPart, port = parsedPort)
        }

        private fun validateLowercaseHostname(host: String): String? {
            if (host.length > 253) return null
            val labels = host.split('.')
            if (labels.size < 2) return null
            val tld = labels.last()
            if (tld.isEmpty() || tld[0] !in 'a'..'z') return null
            for (label in labels) {
                if (label.isEmpty() || label.length > 63 || label.startsWith('-') || label.endsWith('-')) {
                    return null
                }
                if (!label.all { (it in 'a'..'z') || (it in '0'..'9') || it == '-' }) {
                    return null
                }
            }
            return tld
        }
    }
}

/**
 * Resolves `did:plc` (via configurable [plcDirectoryUrl]) and bare-hostname `did:web`
 * (`/.well-known/did.json`) documents with SSRF protection, bounded reads, redirect refusal,
 * and zero ambient credentials.
 */
class DidResolver(
    val plcDirectoryUrl: String = DEFAULT_PLC_DIRECTORY_URL,
    httpClient: HttpClient? = null,
    val maxDocumentBytes: Int = DEFAULT_MAX_DOCUMENT_BYTES,
    val allowDevelopmentHosts: Boolean = false,
) {
    private val httpClient = httpClient ?: anonymousClient(allowDevelopmentHosts)
    private val normalizedPlcOrigin: String = normalizeOriginUrl(plcDirectoryUrl, allowDevelopmentHosts)

    suspend fun resolve(did: String): DidDocument {
        val parsed = validateStrictAtprotoDid(did, allowDevelopmentHosts)
        return resolve(parsed)
    }

    suspend fun resolve(did: DID): DidDocument {
        val validated = validateStrictAtprotoDid(did.value, allowDevelopmentHosts)
        val (targetUrl, isPlc) = when (validated.method) {
            "plc" -> "$normalizedPlcOrigin/${validated.value}" to true
            "web" -> {
                val web = DidWebIdentifier.parse(validated.value, allowDevelopmentHosts)
                web.documentUrl() to false
            }
            else -> throw IdentityException.UnsupportedDidMethod(validated)
        }

        enforceAnonymousUrlPolicy(targetUrl, allowDevelopmentHosts)

        val (statusCode, bodyBytes) = executeAnonymousBoundedGet(
            client = httpClient,
            urlString = targetUrl,
            accept = "application/did+ld+json, application/json",
            maxBytes = maxDocumentBytes.toLong(),
        )

        when {
            statusCode in 200..299 -> {
                val doc = try {
                    DidDocument.parseBytes(bodyBytes)
                } catch (e: Exception) {
                    if (e is CancellationException) throw e
                    throw IdentityException.InvalidDidDocument(validated, e.message, e)
                }
                if (doc.id != validated) {
                    throw IdentityException.DocumentIdMismatch(expected = validated, actual = doc.id)
                }
                return doc
            }
            statusCode == 404 -> throw IdentityException.DidNotFound(validated)
            statusCode == 410 && isPlc -> throw IdentityException.DidTombstoned(validated)
            statusCode in 300..399 -> throw IdentityException.RedirectBlocked(targetUrl, statusCode)
            else -> throw IdentityException.UnexpectedStatus(targetUrl, statusCode)
        }
    }

    companion object {
        const val DEFAULT_PLC_DIRECTORY_URL = "https://plc.directory"
        const val DEFAULT_MAX_DOCUMENT_BYTES = 256 * 1024

        private val publicClient by lazy { PublicNetworkHttpClient.create() }
        private val developmentClient by lazy { PublicNetworkHttpClient.create(allowDevelopmentLoopback = true) }

        internal fun anonymousClient(allowDevelopmentHosts: Boolean = false): HttpClient =
            if (allowDevelopmentHosts) developmentClient else publicClient

        internal fun validateStrictAtprotoDid(raw: String, allowDevelopmentHosts: Boolean): DID {
            if (raw.startsWith("did:web:")) {
                // Validate did:web rules first so UnsupportedDidWebPath / InvalidDidWeb fire specifically
                DidWebIdentifier.parse(raw, allowDevelopmentHosts)
            }
            val parsed = try {
                DID.parse(raw)
            } catch (e: IllegalArgumentException) {
                throw IdentityException.InvalidDidSyntax(raw, e.message)
            }
            return when (parsed.method) {
                "plc" -> {
                    if (!DID.isCanonicalPlcDid(raw)) {
                        throw IdentityException.InvalidDidSyntax(raw, "invalid did:plc identifier")
                    }
                    parsed
                }
                "web" -> parsed
                else -> throw IdentityException.UnsupportedDidMethod(parsed)
            }
        }

        internal fun normalizeOriginUrl(rawOrigin: String, allowDevelopmentHosts: Boolean): String {
            val trimmed = rawOrigin.trim().trimEnd('/')
            val url = runCatching { Url(trimmed) }.getOrNull()
                ?: throw IllegalArgumentException("Invalid origin URL: $rawOrigin")
            val scheme = url.protocol.name.lowercase()
            val host = url.host.lowercase().removePrefix("[").removeSuffix("]")
            require(scheme == "https" || (scheme == "http" && allowDevelopmentHosts && SsrfHostPolicy.isLoopbackHost(host))) {
                "Identity origin must use HTTPS (or loopback HTTP with allowDevelopmentHosts=true): $rawOrigin"
            }
            require(url.user.isNullOrEmpty() && url.password.isNullOrEmpty() && url.encodedQuery.isEmpty() && url.encodedFragment.isEmpty()) {
                "Identity origin must not include userinfo, query, or fragment: $rawOrigin"
            }
            return trimmed
        }

        internal fun enforceAnonymousUrlPolicy(urlString: String, allowDevelopmentHosts: Boolean) {
            val url = runCatching { Url(urlString) }.getOrNull()
                ?: throw IdentityException.BlockedByNetworkPolicy(urlString, "Malformed URL")
            val scheme = url.protocol.name.lowercase()
            val host = url.host.lowercase().removePrefix("[").removeSuffix("]")
            val isDevTarget = host == "localhost" || host.endsWith(".localhost") ||
                host == "127.0.0.1" || host == "::1" || host.endsWith(".test")
            if (scheme != "https" && !(scheme == "http" && allowDevelopmentHosts && isDevTarget)) {
                throw IdentityException.BlockedByNetworkPolicy(urlString, "Cleartext HTTP forbidden")
            }
            if (SsrfHostPolicy.isBlockedTargetHost(host, allowLoopback = allowDevelopmentHosts)) {
                throw IdentityException.BlockedByNetworkPolicy(urlString, "Blocked private or loopback SSRF target")
            }
        }

        internal suspend fun executeAnonymousBoundedGet(
            client: HttpClient,
            urlString: String,
            accept: String,
            maxBytes: Long,
        ): Pair<Int, ByteArray> {
            return executeAnonymousBoundedGetWithHeaders(client, urlString, accept, maxBytes).let {
                it.statusCode to it.body
            }
        }

        internal data class RawHttpResponse(
            val statusCode: Int,
            val contentType: String?,
            val body: ByteArray,
        )

        internal suspend fun executeAnonymousBoundedGetWithHeaders(
            client: HttpClient,
            urlString: String,
            accept: String,
            maxBytes: Long,
        ): RawHttpResponse {
            try {
                return client.prepareGet(urlString) {
                    header(HttpHeaders.Accept, accept)
                    // Explicitly ensure no ambient credentials can ever be attached
                    headers.remove(HttpHeaders.Authorization)
                    headers.remove("DPoP")
                    headers.remove(HttpHeaders.Cookie)
                    headers.remove("atproto-proxy")
                }.execute { response ->
                    val status = response.status.value
                    if (status in 300..399) throw IdentityException.RedirectBlocked(urlString, status)
                    val contentType = response.headers[HttpHeaders.ContentType]
                    // Callers classify error statuses without inspecting a response body.
                    if (status !in 200..299) return@execute RawHttpResponse(status, contentType, byteArrayOf())
                    val declaredLen = response.headers[HttpHeaders.ContentLength]?.toLongOrNull()
                    if (declaredLen != null && declaredLen > maxBytes) {
                        throw IdentityException.ResponseTooLarge(urlString, maxBytes)
                    }
                    val bytes = readChannelBounded(response.bodyAsChannel(), maxBytes, urlString)
                    RawHttpResponse(
                        statusCode = status,
                        contentType = contentType,
                        body = bytes,
                    )
                }
            } catch (e: IdentityException) {
                throw e
            } catch (e: CancellationException) {
                throw e
            } catch (e: Exception) {
                throw IdentityException.Transport(urlString, e.message ?: e::class.simpleName.orEmpty(), e)
            }
        }

        private suspend fun readChannelBounded(
            channel: ByteReadChannel,
            maxBytes: Long,
            urlString: String,
        ): ByteArray {
            val out = ByteArrayOutputStream(minOf(maxBytes, 8192L).toInt())
            val buf = ByteArray(4096)
            var total = 0L
            while (!channel.isClosedForRead) {
                val n = channel.readAvailable(buf, 0, buf.size)
                if (n < 0) break
                if (n > 0) {
                    total += n
                    if (total > maxBytes) {
                        throw IdentityException.ResponseTooLarge(urlString, maxBytes)
                    }
                    out.write(buf, 0, n)
                }
            }
            return out.toByteArray()
        }
    }
}

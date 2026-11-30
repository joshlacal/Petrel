package blue.catbird.petrel.identity

import blue.catbird.petrel.core.types.DID
import blue.catbird.petrel.core.types.Handle
import io.ktor.client.HttpClient
import io.ktor.http.URLBuilder
import io.ktor.http.path
import kotlinx.coroutines.CancellationException
import kotlinx.coroutines.Dispatchers
import kotlinx.coroutines.async
import kotlinx.coroutines.coroutineScope
import kotlinx.coroutines.withContext
import kotlinx.serialization.json.Json
import kotlinx.serialization.json.JsonObject
import kotlinx.serialization.json.intOrNull
import kotlinx.serialization.json.jsonArray
import kotlinx.serialization.json.jsonObject
import kotlinx.serialization.json.jsonPrimitive
import java.util.Hashtable

/**
 * Pluggable DNS `TXT` record resolver (`_atproto.<handle>`).
 */
fun interface DnsTxtResolver {
    suspend fun lookupTxt(fqdn: String): List<String>
}

enum class DirectLookupOrder {
    DNS_FIRST,
    HTTP_FIRST,
    RACE,
}

enum class HandleConflictPolicy {
    PREFER_DNS,
    REJECT,
}

/**
 * Pure-JDK JNDI DNS `TXT` resolver (`com.sun.jndi.dns.DnsContextFactory`), invoked reflectively so
 * classloading remains 100% safe on Android runtimes where `javax.naming` is absent.
 */
class JndiDnsTxtResolver(
    private val timeoutMillis: Int = 3_000,
    private val retries: Int = 1,
) : DnsTxtResolver {

    override suspend fun lookupTxt(fqdn: String): List<String> = withContext(Dispatchers.IO) {
        val cleanName = fqdn.trimEnd('.') + "."
        val env = Hashtable<String, String>().apply {
            put("java.naming.factory.initial", "com.sun.jndi.dns.DnsContextFactory")
            put("com.sun.jndi.dns.timeout.initial", timeoutMillis.toString())
            put("com.sun.jndi.dns.timeout.retries", retries.toString())
        }
        val ctxClass = Class.forName("javax.naming.directory.InitialDirContext")
        val nameNotFoundClass = runCatching { Class.forName("javax.naming.NameNotFoundException") }.getOrNull()
        val ctx = ctxClass.getConstructor(Hashtable::class.java).newInstance(env)
        try {
            val getAttributes = ctxClass.getMethod("getAttributes", String::class.java, Array<String>::class.java)
            val attrs = try {
                getAttributes.invoke(ctx, cleanName, arrayOf("TXT"))
            } catch (e: java.lang.reflect.InvocationTargetException) {
                val target = e.targetException
                if (nameNotFoundClass != null && nameNotFoundClass.isInstance(target)) {
                    return@withContext emptyList()
                }
                throw target
            } ?: return@withContext emptyList()

            val getAttr = attrs.javaClass.getMethod("get", String::class.java)
            val txtAttr = getAttr.invoke(attrs, "TXT") ?: return@withContext emptyList()
            val getAll = txtAttr.javaClass.getMethod("getAll")
            val enumeration = getAll.invoke(txtAttr) as? java.util.Enumeration<*> ?: return@withContext emptyList()
            val out = ArrayList<String>()
            while (enumeration.hasMoreElements()) {
                val raw = enumeration.nextElement()?.toString() ?: continue
                out.add(HandleResolver.unquoteDnsTxtRecord(raw))
            }
            out
        } finally {
            runCatching { ctxClass.getMethod("close").invoke(ctx) }
        }
    }
}

/**
 * RFC 8484 JSON DNS-over-HTTPS `TXT` resolver (defaulting to Cloudflare `https://cloudflare-dns.com/dns-query`).
 */
class DohDnsTxtResolver(
    val endpointUrl: String = DEFAULT_DOH_JSON_URL,
    private val httpClient: HttpClient = DidResolver.anonymousClient(),
) : DnsTxtResolver {

    override suspend fun lookupTxt(fqdn: String): List<String> {
        val queryUrl = URLBuilder(endpointUrl).apply {
            parameters.append("name", fqdn.trimEnd('.'))
            parameters.append("type", "TXT")
        }.buildString()
        DidResolver.enforceAnonymousUrlPolicy(queryUrl, allowDevelopmentHosts = false)
        val resp = DidResolver.executeAnonymousBoundedGetWithHeaders(
            client = httpClient,
            urlString = queryUrl,
            accept = "application/dns-json",
            maxBytes = 16 * 1024L,
        )
        if (resp.statusCode !in 200..299) {
            throw IllegalStateException("DoH returned HTTP ${resp.statusCode}")
        }
        val root = JSON.parseToJsonElement(resp.body.toString(Charsets.UTF_8)).jsonObject
        val status = root["Status"]?.jsonPrimitive?.intOrNull ?: 2
        if (status == 3) return emptyList() // NXDOMAIN
        if (status != 0) {
            throw IllegalStateException("DoH returned DNS RCODE $status")
        }
        val answers = root["Answer"]?.jsonArray ?: return emptyList()
        val out = ArrayList<String>(answers.size)
        for (item in answers) {
            val obj = item as? JsonObject ?: continue
            val rrType = obj["type"]?.jsonPrimitive?.intOrNull ?: continue
            if (rrType != 16) continue
            val data = obj["data"]?.jsonPrimitive?.takeIf { it.isString }?.content ?: continue
            out.add(HandleResolver.unquoteDnsTxtRecord(data))
        }
        return out
    }

    companion object {
        const val DEFAULT_DOH_JSON_URL = "https://cloudflare-dns.com/dns-query"
        private val JSON = Json { ignoreUnknownKeys = true }
    }
}

/**
 * Default system DNS `TXT` resolver: tries JNDI system DNS first and falls back to DNS-over-HTTPS
 * when JNDI is unavailable (e.g. Android) or blocked.
 */
class FallbackDnsTxtResolver(
    private val primary: DnsTxtResolver = JndiDnsTxtResolver(),
    private val fallback: DnsTxtResolver = DohDnsTxtResolver(),
) : DnsTxtResolver {
    override suspend fun lookupTxt(fqdn: String): List<String> {
        return try {
            primary.lookupTxt(fqdn)
        } catch (e: CancellationException) {
            throw e
        } catch (_: Throwable) {
            fallback.lookupTxt(fqdn)
        }
    }
}

/**
 * Resolves AT Protocol handles to candidate DIDs via:
 * 1. DNS `TXT` at `_atproto.<handle>` (`did=did:...`), and
 * 2. HTTPS `GET https://<handle>/.well-known/atproto-did` (8 KiB cap, SSRF guard, no redirects, no credentials),
 * plus optional XRPC `com.atproto.identity.resolveHandle` delegation.
 *
 * Note: Handle resolution alone is NOT bidirectionally verified; use [IdentityResolver] to enforce
 * forward + reverse DID document `alsoKnownAs` verification.
 */
class HandleResolver(
    private val dnsResolver: DnsTxtResolver = FallbackDnsTxtResolver(),
    httpClient: HttpClient? = null,
    val directOrder: DirectLookupOrder = DirectLookupOrder.DNS_FIRST,
    val conflictPolicy: HandleConflictPolicy = HandleConflictPolicy.PREFER_DNS,
    val xrpcServiceUrl: String? = null,
    val xrpcFallbackToDirect: Boolean = true,
    val allowDevelopmentHosts: Boolean = false,
    val wellKnownMaxBytes: Int = DEFAULT_WELL_KNOWN_MAX_BYTES,
) {
    private val httpClient = httpClient ?: DidResolver.anonymousClient(allowDevelopmentHosts)

    init {
        require(wellKnownMaxBytes in 64..(64 * 1024)) {
            "wellKnownMaxBytes must be within 64..65536 (got $wellKnownMaxBytes)"
        }
    }

    suspend fun resolve(handle: String): DID {
        val parsed = try {
            Handle.parse(handle)
        } catch (_: IllegalArgumentException) {
            throw IdentityException.InvalidHandleSyntax(handle)
        }
        return resolve(parsed)
    }

    suspend fun resolve(handle: Handle): DID {
        validateHandlePolicy(handle, allowDevelopmentHosts)

        val xrpcOrigin = xrpcServiceUrl
        if (xrpcOrigin != null) {
            val delegated = runCatching { resolveViaXrpc(handle, xrpcOrigin) }
            delegated.onSuccess { candidate ->
                if (candidate != null) return candidate
                if (!xrpcFallbackToDirect) throw IdentityException.HandleNotFound(handle)
            }
            delegated.onFailure { err ->
                if (err is CancellationException) throw err
                if (!xrpcFallbackToDirect) {
                    if (err is IdentityException) throw err
                    throw IdentityException.HandleLookupFailed(handle, err.message ?: "XRPC failure", err)
                }
            }
        }

        return resolveDirect(handle)
    }

    suspend fun resolveViaDns(handle: Handle): DID? {
        validateHandlePolicy(handle, allowDevelopmentHosts)
        val fqdn = "_atproto.${handle.normalized}"
        if (fqdn.length > 253) return null
        val records = try {
            dnsResolver.lookupTxt(fqdn)
        } catch (e: CancellationException) {
            throw e
        } catch (e: IdentityException) {
            throw e
        } catch (e: Throwable) {
            throw IdentityException.HandleLookupFailed(handle, e.message ?: "DNS TXT lookup failed", e)
        }
        val dids = extractDidsFromTxtRecords(records, allowDevelopmentHosts)
        if (dids.size > 1) {
            throw IdentityException.HandleAmbiguous(handle, dids)
        }
        return dids.firstOrNull()
    }

    suspend fun resolveViaHttpsWellKnown(handle: Handle): DID? {
        validateHandlePolicy(handle, allowDevelopmentHosts)
        val normalized = handle.normalized
        val isDevHost = normalized == "localhost" || normalized.endsWith(".test")
        val scheme = if (allowDevelopmentHosts && normalized == "localhost") "http" else "https"
        val urlString = "$scheme://$normalized/.well-known/atproto-did"

        DidResolver.enforceAnonymousUrlPolicy(urlString, allowDevelopmentHosts && isDevHost)

        val resp = DidResolver.executeAnonymousBoundedGetWithHeaders(
            client = httpClient,
            urlString = urlString,
            accept = "text/plain",
            maxBytes = wellKnownMaxBytes.toLong(),
        )

        return when {
            resp.statusCode in 200..299 -> {
                val contentTypeEssence = resp.contentType
                    ?.substringBefore(';')
                    ?.trim()
                    ?.lowercase()
                if (contentTypeEssence != null && contentTypeEssence != "text/plain") {
                    return null
                }
                val text = try {
                    Charsets.UTF_8.newDecoder().decode(java.nio.ByteBuffer.wrap(resp.body)).toString().trim()
                } catch (_: Exception) {
                    return null
                }
                runCatching { DidResolver.validateStrictAtprotoDid(text, allowDevelopmentHosts) }.getOrNull()
            }
            resp.statusCode == 429 || resp.statusCode in 500..599 ->
                throw IdentityException.UnexpectedStatus(urlString, resp.statusCode)
            else -> null
        }
    }

    suspend fun resolveViaXrpc(handle: Handle, serviceOrigin: String): DID? {
        validateHandlePolicy(handle, allowDevelopmentHosts)
        val cleanOrigin = DidResolver.normalizeOriginUrl(serviceOrigin, allowDevelopmentHosts)
        val urlString = URLBuilder(cleanOrigin).apply {
            path("xrpc", "com.atproto.identity.resolveHandle")
            parameters.append("handle", handle.normalized)
        }.buildString()
        DidResolver.enforceAnonymousUrlPolicy(urlString, allowDevelopmentHosts)

        val resp = DidResolver.executeAnonymousBoundedGetWithHeaders(
            client = httpClient,
            urlString = urlString,
            accept = "application/json",
            maxBytes = 16 * 1024L,
        )
        return when {
            resp.statusCode in 200..299 -> {
                val obj = try {
                    JSON.parseToJsonElement(resp.body.toString(Charsets.UTF_8)).jsonObject
                } catch (e: Exception) {
                    throw IdentityException.HandleLookupFailed(handle, "Malformed resolveHandle JSON", e)
                }
                val didStr = obj["did"]?.jsonPrimitive?.takeIf { it.isString }?.content
                    ?: throw IdentityException.HandleLookupFailed(handle, "Missing 'did' in resolveHandle output")
                DidResolver.validateStrictAtprotoDid(didStr, allowDevelopmentHosts)
            }
            resp.statusCode == 400 || resp.statusCode == 404 -> null
            else -> throw IdentityException.UnexpectedStatus(urlString, resp.statusCode)
        }
    }

    private suspend fun resolveDirect(handle: Handle): DID {
        return when (directOrder) {
            DirectLookupOrder.DNS_FIRST -> {
                val dnsOutcome = runCatching { resolveViaDns(handle) }
                dnsOutcome.exceptionOrNull()?.let { err ->
                    if (err is CancellationException) throw err
                    if (err is IdentityException.HandleAmbiguous) throw err
                }
                if (dnsOutcome.isSuccess && dnsOutcome.getOrNull() != null && conflictPolicy == HandleConflictPolicy.PREFER_DNS) {
                    return dnsOutcome.getOrThrow()!!
                }
                val httpOutcome = runCatching { resolveViaHttpsWellKnown(handle) }
                httpOutcome.exceptionOrNull()?.let { if (it is CancellationException) throw it }
                combineDirectOutcomes(handle, dnsOutcome, httpOutcome, conflictPolicy)
            }
            DirectLookupOrder.HTTP_FIRST -> {
                // Consult both when conflictPolicy == REJECT or PREFER_DNS so DNS cannot be silently overridden
                val httpOutcome = runCatching { resolveViaHttpsWellKnown(handle) }
                httpOutcome.exceptionOrNull()?.let { if (it is CancellationException) throw it }
                val dnsOutcome = runCatching { resolveViaDns(handle) }
                dnsOutcome.exceptionOrNull()?.let { err ->
                    if (err is CancellationException) throw err
                    if (err is IdentityException.HandleAmbiguous) throw err
                }
                combineDirectOutcomes(handle, dnsOutcome, httpOutcome, conflictPolicy)
            }
            DirectLookupOrder.RACE -> coroutineScope {
                val dnsDeferred = async { runCatching { resolveViaDns(handle) } }
                val httpDeferred = async { runCatching { resolveViaHttpsWellKnown(handle) } }
                val dnsOutcome = dnsDeferred.await()
                dnsOutcome.exceptionOrNull()?.let { err ->
                    if (err is CancellationException) throw err
                    if (err is IdentityException.HandleAmbiguous) {
                        httpDeferred.cancel()
                        throw err
                    }
                }
                if (dnsOutcome.isSuccess && dnsOutcome.getOrNull() != null && conflictPolicy == HandleConflictPolicy.PREFER_DNS) {
                    httpDeferred.cancel()
                    return@coroutineScope dnsOutcome.getOrThrow()!!
                }
                val httpOutcome = httpDeferred.await()
                httpOutcome.exceptionOrNull()?.let { if (it is CancellationException) throw it }
                combineDirectOutcomes(handle, dnsOutcome, httpOutcome, conflictPolicy)
            }
        }
    }

    companion object {
        const val DEFAULT_WELL_KNOWN_MAX_BYTES: Int = 8 * 1024 // 8 KiB cap per ATProto spec

        private val JSON = Json { ignoreUnknownKeys = true }

        internal fun validateHandlePolicy(handle: Handle, allowDevelopmentHosts: Boolean) {
            val norm = handle.normalized
            val isTestTld = norm.endsWith(".test")
            if (!handle.isValidTLD() || (isTestTld && !allowDevelopmentHosts)) {
                throw IdentityException.ReservedHandleTld(handle)
            }
        }

        internal fun extractDidsFromTxtRecords(
            records: List<String>,
            allowDevelopmentHosts: Boolean,
        ): List<DID> {
            val out = LinkedHashSet<DID>()
            for (raw in records) {
                val trimmed = unquoteDnsTxtRecord(raw).trim()
                if (!trimmed.startsWith("did=")) continue
                val candidateStr = trimmed.substring(4)
                val did = runCatching {
                    DidResolver.validateStrictAtprotoDid(candidateStr, allowDevelopmentHosts)
                }.getOrNull()
                if (did != null) {
                    out.add(did)
                }
            }
            return out.toList()
        }

        /**
         * Unquotes RFC 1035 / JNDI / DoH `TXT` character-strings (including multi-segment `"part1" "part2"`).
         */
        internal fun unquoteDnsTxtRecord(raw: String): String {
            val s = raw.trim()
            if (!s.startsWith('"')) return s
            val sb = StringBuilder(s.length)
            var i = 0
            var inQuotes = false
            while (i < s.length) {
                val c = s[i]
                if (!inQuotes) {
                    if (c == '"') {
                        inQuotes = true
                    } else if (!c.isWhitespace()) {
                        sb.append(c)
                    }
                    i++
                } else {
                    if (c == '\\' && i + 1 < s.length) {
                        sb.append(s[i + 1])
                        i += 2
                    } else if (c == '"') {
                        inQuotes = false
                        i++
                    } else {
                        sb.append(c)
                        i++
                    }
                }
            }
            return sb.toString()
        }

        private fun combineDirectOutcomes(
            handle: Handle,
            dnsOutcome: Result<DID?>,
            httpOutcome: Result<DID?>,
            conflictPolicy: HandleConflictPolicy,
        ): DID {
            dnsOutcome.exceptionOrNull()?.let { if (it is IdentityException.HandleAmbiguous) throw it }

            val dnsDid = dnsOutcome.getOrNull()
            val httpDid = httpOutcome.getOrNull()

            if (dnsDid != null && httpDid != null) {
                if (dnsDid == httpDid || conflictPolicy == HandleConflictPolicy.PREFER_DNS) {
                    return dnsDid
                }
                throw IdentityException.HandleAmbiguous(handle, listOf(dnsDid, httpDid))
            }
            if (dnsDid != null) return dnsDid
            if (httpDid != null) return httpDid

            // Both returned null or failed: surface transient error if either failed transiently
            val err = httpOutcome.exceptionOrNull() ?: dnsOutcome.exceptionOrNull()
            if (err != null) {
                if (err is IdentityException) throw err
                throw IdentityException.HandleLookupFailed(handle, err.message ?: "Lookup failed", err)
            }
            throw IdentityException.HandleNotFound(handle)
        }
    }
}

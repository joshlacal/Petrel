package blue.catbird.petrel.plc

import blue.catbird.petrel.identity.DidDocument
import blue.catbird.petrel.identity.DidResolver
import blue.catbird.petrel.identity.IdentityException
import io.ktor.client.HttpClient
import io.ktor.client.request.header
import io.ktor.client.request.preparePost
import io.ktor.client.request.setBody
import io.ktor.client.statement.bodyAsChannel
import io.ktor.http.ContentType
import io.ktor.http.HttpHeaders
import io.ktor.http.URLBuilder
import io.ktor.http.contentType
import io.ktor.http.path
import io.ktor.utils.io.readAvailable
import java.io.ByteArrayOutputStream
import kotlin.coroutines.cancellation.CancellationException
import kotlinx.serialization.json.Json
import kotlinx.serialization.json.JsonArray

/**
 * HTTP client for `did:plc` directories (`https://plc.directory` or local laboratory servers)
 * enforcing SSRF guards, response size caps, redirect refusal, and offline audit verification.
 */
class PlcDirectoryClient(
    val directoryUrl: String = DEFAULT_DIRECTORY_URL,
    httpClient: HttpClient? = null,
    val allowDevelopmentHosts: Boolean = false,
    val operationLimits: PlcOperationLimits = PlcOperationLimits.REFERENCE_DIRECTORY,
    val maxDocumentBytes: Int = 256 * 1024,
    val maxAuditBytes: Int = 4 * 1024 * 1024,
    val maxSubmitResponseBytes: Int = 64 * 1024,
    val maxExportBytes: Int = 16 * 1024 * 1024,
) {
    private val httpClient = httpClient ?: DidResolver.anonymousClient(allowDevelopmentHosts)
    private val normalizedOrigin: String =
        DidResolver.normalizeOriginUrl(directoryUrl, allowDevelopmentHosts)

    /**
     * `GET /:did` — fetches and validates the rendered W3C [DidDocument].
     */
    suspend fun getDocument(did: String): DidDocument {
        PlcOperation.validateCanonicalPlcDid(did)
        val url = "$normalizedOrigin/$did"
        val body = getJsonBytes(url, maxDocumentBytes.toLong(), did, "application/did+ld+json, application/json")
        val doc = try {
            DidDocument.parseBytes(body)
        } catch (e: Exception) {
            if (e is CancellationException) throw e
            throw PlcException.Malformed("Malformed PLC DID document", e)
        }
        if (doc.id.value != did) {
            throw PlcException.Unauthorized("PLC DID document id '${doc.id.value}' does not match '$did'")
        }
        return doc
    }

    /**
     * `GET /:did/data` — fetches raw PLC identity state.
     */
    suspend fun getDocumentData(did: String): PlcDocumentData {
        PlcOperation.validateCanonicalPlcDid(did)
        val url = "$normalizedOrigin/$did/data"
        val body = getJsonBytes(url, maxDocumentBytes.toLong(), did)
        val data = try {
            JSON.decodeFromString(PlcDocumentData.serializer(), body.toString(Charsets.UTF_8))
        } catch (e: Exception) {
            if (e is CancellationException) throw e
            throw PlcException.Malformed("Malformed PLC document data", e)
        }
        if (data.did != did) {
            throw PlcException.Malformed("PLC document data DID '${data.did}' does not match '$did'")
        }
        return data
    }

    /**
     * `GET /:did/log` — fetches the linear active operation log.
     */
    suspend fun getOperationLog(did: String): List<PlcOperation> {
        PlcOperation.validateCanonicalPlcDid(did)
        val url = "$normalizedOrigin/$did/log"
        val body = getJsonBytes(url, maxAuditBytes.toLong(), did)
        val arr = PlcStrictJson.parse(body) as? JsonArray
            ?: throw PlcException.Malformed("PLC operation log must be a JSON array")
        if (arr.isEmpty() || arr.size > PlcAuditLogVerifier.MAXIMUM_ENTRIES) {
            throw PlcException.Malformed("PLC operation log size out of bounds")
        }
        return arr.map { PlcOperation.decodeSignedJsonElement(it) }
    }

    /**
     * `GET /:did/log/audit` — fetches and decodes the audit log (verifying per-entry CIDs).
     */
    suspend fun getAuditLog(did: String): List<PlcAuditEntry> {
        PlcOperation.validateCanonicalPlcDid(did)
        val url = "$normalizedOrigin/$did/log/audit"
        val body = getJsonBytes(url, maxAuditBytes.toLong(), did)
        return PlcAuditLogVerifier.decode(body, did)
    }

    /**
     * `GET /:did/log/audit` — fetches and cryptographically verifies the entire audit log
     * (genesis DID, hash chain, rotation key signatures, and 72-hour recovery nullifications).
     */
    suspend fun getVerifiedAuditLog(did: String): PlcVerifiedAuditLog {
        val entries = getAuditLog(did)
        return PlcAuditLogVerifier.verify(entries, did)
    }

    /**
     * `GET /:did/log/last` — fetches the latest active operation.
     */
    suspend fun getLastOperation(did: String): PlcOperation {
        PlcOperation.validateCanonicalPlcDid(did)
        val url = "$normalizedOrigin/$did/log/last"
        val body = getJsonBytes(url, maxDocumentBytes.toLong(), did)
        return PlcOperation.decodeSignedJson(body)
    }

    /**
     * `GET /export` — fetches a page of JSON-lines directory export records.
     */
    suspend fun export(after: PlcExportCursor? = null, count: Int = 100): List<PlcExportEntry> {
        if (count !in 1..1_000) {
            throw PlcException.Malformed("PLC export count must be in 1..1000 (got $count)")
        }
        if (after is PlcExportCursor.Timestamp && PlcAuditLogVerifier.parsePlcTimestampMillis(after.timestamp) == null) {
            throw PlcException.Malformed("Invalid export timestamp cursor '${after.timestamp}'")
        }
        val url = URLBuilder(normalizedOrigin).apply {
            path("export")
            parameters.append("count", count.toString())
            if (after != null) {
                parameters.append("after", after.toString())
            }
        }.buildString()
        val body = getJsonBytes(url, maxExportBytes.toLong(), didForErrors = "export", accept = "application/jsonlines, application/json")
        return PlcExportEntry.decodeJsonLines(body, maxEntries = count)
    }

    /**
     * `POST /:did` — validates and submits a signed [PlcOperation] (`plc_operation` or `plc_tombstone`).
     */
    suspend fun submitOperation(did: String, operation: PlcOperation) {
        PlcOperation.validateCanonicalPlcDid(did)
        PlcOperation.validateForSubmission(operation, operationLimits)
        if (operation.prev == null) {
            PlcOperation.verifyGenesis(operation, did)
        }
        val jsonBytes = operation.canonicalJsonBytes()
        if (PlcOperation.decodeSignedJson(jsonBytes) != operation) {
            throw PlcException.Malformed("PLC operation failed canonical JSON round-trip check")
        }

        val url = "$normalizedOrigin/$did"
        try {
            DidResolver.enforceAnonymousUrlPolicy(url, allowDevelopmentHosts)
            httpClient.preparePost(url) {
                header(HttpHeaders.Accept, "application/json, text/plain")
                contentType(ContentType.Application.Json)
                headers.remove(HttpHeaders.Authorization)
                headers.remove("DPoP")
                headers.remove(HttpHeaders.Cookie)
                headers.remove("atproto-proxy")
                setBody(jsonBytes)
            }.execute { response ->
                val status = response.status.value
                if (status in 300..399) {
                    throw PlcException.Unavailable("Redirects are forbidden on PLC submit ($url: HTTP $status)")
                }
                val ch = response.bodyAsChannel()
                val baos = ByteArrayOutputStream(256)
                val buf = ByteArray(1024)
                var total = 0
                while (!ch.isClosedForRead) {
                    val n = ch.readAvailable(buf, 0, buf.size)
                    if (n < 0) break
                    if (n > 0) {
                        total += n
                        if (total > maxSubmitResponseBytes) {
                            throw PlcException.Malformed("PLC submit response exceeded $maxSubmitResponseBytes bytes")
                        }
                        baos.write(buf, 0, n)
                    }
                }
                when {
                    status in 200..299 -> return@execute
                    status == 400 -> throw PlcException.Malformed("PLC directory rejected operation (HTTP 400): ${baos.toString(Charsets.UTF_8)}")
                    status == 401 || status == 403 || status == 409 ->
                        throw PlcException.Unauthorized("PLC directory rejected unauthorized/conflicting operation (HTTP $status)")
                    status == 404 -> throw PlcException.NotFound(did)
                    status == 410 -> throw PlcException.Tombstoned(did)
                    else -> throw PlcException.Unavailable("PLC directory returned HTTP $status")
                }
            }
        } catch (e: PlcException) {
            throw e
        } catch (e: CancellationException) {
            throw e
        } catch (e: IdentityException) {
            throw PlcException.Unavailable(e.message ?: "Network policy error", e)
        } catch (e: Exception) {
            throw PlcException.Unavailable("PLC submit transport error: ${e.message}", e)
        }
    }

    private suspend fun getJsonBytes(
        url: String,
        maxBytes: Long,
        didForErrors: String,
        accept: String = "application/json",
    ): ByteArray {
        val resp = try {
            DidResolver.enforceAnonymousUrlPolicy(url, allowDevelopmentHosts)
            DidResolver.executeAnonymousBoundedGetWithHeaders(
                client = httpClient,
                urlString = url,
                accept = accept,
                maxBytes = maxBytes,
            )
        } catch (e: CancellationException) {
            throw e
        } catch (e: IdentityException.ResponseTooLarge) {
            throw PlcException.Malformed(e.message ?: "PLC response exceeded byte limit", e)
        } catch (e: IdentityException) {
            throw PlcException.Unavailable(e.message ?: "PLC transport error", e)
        }

        return when {
            resp.statusCode in 200..299 -> resp.body
            resp.statusCode == 404 -> throw PlcException.NotFound(didForErrors)
            resp.statusCode == 410 -> throw PlcException.Tombstoned(didForErrors)
            else -> throw PlcException.Unavailable("PLC directory returned HTTP ${resp.statusCode} at $url")
        }
    }

    companion object {
        const val DEFAULT_DIRECTORY_URL = "https://plc.directory"
        private val JSON = Json { ignoreUnknownKeys = true }
    }
}

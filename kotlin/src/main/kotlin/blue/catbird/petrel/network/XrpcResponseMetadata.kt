package blue.catbird.petrel.network

import io.ktor.http.Headers
import io.ktor.http.HttpHeaders
import kotlinx.coroutines.withContext
import kotlin.coroutines.AbstractCoroutineContextElement
import kotlin.coroutines.CoroutineContext

/** Quota and Unix reset time for the service's current request window. */
data class XrpcRateLimit(
    val limit: Long,
    val remaining: Long,
    val resetEpochSeconds: Long,
    val policy: String?,
)

/** Response metadata from a generated or untyped XRPC call, including terminal HTTP errors. */
class XrpcResponseMetadata internal constructor(val statusCode: Int, val headers: Headers) {
    val rateLimit: XrpcRateLimit?
        get() {
            return XrpcRateLimit(
                limit = headers["ratelimit-limit"]?.trim()?.toLongOrNull() ?: return null,
                remaining = headers["ratelimit-remaining"]?.trim()?.toLongOrNull() ?: return null,
                resetEpochSeconds = headers["ratelimit-reset"]?.trim()?.toLongOrNull() ?: return null,
                policy = headers["ratelimit-policy"],
            )
        }

    /** Numeric Retry-After in seconds. A date-valued header is available through [headers]. */
    val retryAfterSeconds: Double?
        get() = headers[HttpHeaders.RetryAfter]?.trim()?.toDoubleOrNull()?.takeIf { it.isFinite() && it >= 0 }
}

internal class ResponseMetadataCollector : AbstractCoroutineContextElement(Key) {
    companion object Key : CoroutineContext.Key<ResponseMetadataCollector>

    @Volatile var latest: XrpcResponseMetadata? = null
}

/**
 * Run [operation] and return its result with the last HTTP response observed in its coroutine
 * scope, or null metadata if the call never reached a server. Wrap calls individually to associate
 * each response with its own headers when launching concurrent requests.
 */
suspend fun <T> withResponseMetadata(operation: suspend () -> T): Pair<T, XrpcResponseMetadata?> {
    val collector = ResponseMetadataCollector()
    val result = withContext(collector) { operation() }
    return result to collector.latest
}

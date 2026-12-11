package blue.catbird.petrel.network

import kotlinx.coroutines.currentCoroutineContext
import kotlinx.coroutines.ensureActive
import kotlinx.coroutines.flow.Flow
import kotlinx.coroutines.flow.flow

/** Generated for queries with an optional opaque string cursor in both input and output. */
interface XrpcCursorParameters<P> {
    val cursor: String?
    fun withCursor(cursor: String?): P
}

interface XrpcCursorPage {
    val cursor: String?
}

/** A page request failed. [errorBody] has the same bounds as [ATProtoResponse.errorBody]. */
class XrpcPageException(val responseCode: Int, val errorBody: String?) :
    Exception("XRPC page request failed (status $responseCode)")

/**
 * Fetch pages on demand, preserving every other parameter from [first]. Each collector
 * starts at [first]'s cursor. A missing, empty or repeated next cursor ends the flow.
 */
fun <P : XrpcCursorParameters<P>, O : XrpcCursorPage> xrpcPages(
    first: P,
    maxPages: Int? = null,
    fetch: suspend (P) -> ATProtoResponse<O>,
): Flow<O> {
    require(maxPages == null || maxPages >= 0) { "maxPages must be non-negative" }
    return flow {
        val seen = mutableSetOf<String>()
        first.cursor?.let(seen::add)
        var parameters = first
        var remaining = maxPages
        while (remaining != 0) {
            currentCoroutineContext().ensureActive()
            val response = fetch(parameters)
            if (response.responseCode !in 200..299) throw XrpcPageException(response.responseCode, response.errorBody)
            val page = response.data ?: break
            emit(page)
            remaining = remaining?.minus(1)
            val cursor = page.cursor
            if (cursor.isNullOrEmpty() || !seen.add(cursor)) break
            parameters = parameters.withCursor(cursor)
        }
    }
}

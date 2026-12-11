package blue.catbird.petrel.network

import blue.catbird.petrel.generated.AppBskyFeedGetTimelineOutput
import blue.catbird.petrel.generated.AppBskyFeedGetTimelineParameters
import kotlinx.coroutines.flow.take
import kotlinx.coroutines.flow.toList
import kotlinx.coroutines.test.runTest
import kotlin.test.Test
import kotlin.test.assertEquals
import kotlin.test.assertFailsWith

class XrpcPagesTest {
    private val first = AppBskyFeedGetTimelineParameters(algorithm = "example", limit = 4, cursor = "start+/=", since = "anchor")

    @Test
    fun `flow is cold and keeps other parameters when resuming with opaque cursors`() = runTest {
        val requests = mutableListOf<AppBskyFeedGetTimelineParameters>()
        val pages = xrpcPages(first) { params ->
            requests += params
            val next = if (params.cursor == first.cursor) "next:%" else first.cursor
            ATProtoResponse(200, AppBskyFeedGetTimelineOutput(cursor = next, feed = emptyList()))
        }
        assertEquals(emptyList(), requests)
        assertEquals(1, pages.take(1).toList().size)
        assertEquals(listOf(first), requests)
        assertEquals(2, pages.toList().size)
        assertEquals(listOf(first, first, first.copy(cursor = "next:%")), requests)
    }

    @Test
    fun `page limit missing cursors empty output and HTTP errors terminate collection`() = runTest {
        fun pages(cursor: String?, limit: Int?) = xrpcPages(first, limit) {
            ATProtoResponse(200, AppBskyFeedGetTimelineOutput(cursor = cursor, feed = emptyList()))
        }
        assertEquals(0, pages("next", 0).toList().size)
        assertEquals(1, pages("next", 1).toList().size)
        assertEquals(1, pages("", null).toList().size)
        assertEquals(1, pages(null, null).toList().size)
        assertFailsWith<IllegalArgumentException> { pages(null, -1) }
        assertEquals(0, xrpcPages(first) { ATProtoResponse<AppBskyFeedGetTimelineOutput>(204, null) }.toList().size)
        val error = assertFailsWith<XrpcPageException> {
            xrpcPages(first) { ATProtoResponse<AppBskyFeedGetTimelineOutput>(429, null, "limited") }.toList()
        }
        assertEquals(429, error.responseCode)
        assertEquals("limited", error.errorBody)
    }
}

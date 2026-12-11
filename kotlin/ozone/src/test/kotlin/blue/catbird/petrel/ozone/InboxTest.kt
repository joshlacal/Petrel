package blue.catbird.petrel.ozone

import blue.catbird.petrel.client.ATProtoClient
import blue.catbird.petrel.generated.ToolsOzoneInboxDefsNotificationTargetUnion
import blue.catbird.petrel.generated.ToolsOzoneInboxListNotificationsParameters
import blue.catbird.petrel.generated.listNotifications
import blue.catbird.petrel.generated.tools
import blue.catbird.petrel.network.NetworkService
import io.ktor.client.HttpClient
import io.ktor.client.engine.mock.MockEngine
import io.ktor.client.engine.mock.respond
import io.ktor.http.HttpHeaders
import io.ktor.http.headersOf
import kotlinx.coroutines.test.runTest
import kotlinx.serialization.json.Json
import kotlin.test.Test
import kotlin.test.assertEquals
import kotlin.test.assertIs
import kotlin.test.assertNotNull

class InboxTest {
    @Test
    fun `generated inbox transports opaque cursors and decodes new notification targets`() = runTest {
        val cursor = "previous+/=&next"
        val target = """{"${'$'}type":"tools.ozone.inbox.defs#future","detail":{"code":4}}"""
        val engine = MockEngine { request ->
            assertEquals("/xrpc/tools.ozone.inbox.listNotifications", request.url.encodedPath)
            assertEquals(cursor, request.url.parameters["cursor"])
            assertEquals(listOf("reportResolved", "appeal"), request.url.parameters.getAll("reasons"))
            assertEquals("did:web:moderator.example#atproto_labeler", request.headers["atproto-proxy"])
            respond(
                """{"cursor":"end+1","notifications":[{"id":2,"reason":"appeal","target":$target,"isRead":false,"createdAt":"2026-12-10T12:00:00Z","extra":true}]}""",
                headers = headersOf(HttpHeaders.ContentType, "application/json"),
            )
        }
        val client = ATProtoClient(NetworkService(baseUrl = "https://pds.example", client = HttpClient(engine)))
        try {
            client.setServiceDID("did:web:moderator.example#atproto_labeler", "tools.ozone")
            val response = client.tools.ozone.inbox.listNotifications(
                ToolsOzoneInboxListNotificationsParameters(cursor = cursor, reasons = listOf("reportResolved", "appeal")),
            )
            val page = assertNotNull(response.data)
            assertEquals("end+1", page.cursor)
            val unknown = assertIs<ToolsOzoneInboxDefsNotificationTargetUnion.Unexpected>(page.notifications.single().target)
            assertEquals(Json.parseToJsonElement(target), unknown.value)
        } finally {
            client.close()
        }
    }
}

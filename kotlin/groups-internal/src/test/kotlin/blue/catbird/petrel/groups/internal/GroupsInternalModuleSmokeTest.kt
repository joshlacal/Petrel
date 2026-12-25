package blue.catbird.petrel.groups.internal

import blue.catbird.petrel.client.ATProtoClient
import blue.catbird.petrel.core.types.DID
import blue.catbird.petrel.generated.OrgAtgrpInternalGetGroupParameters
import blue.catbird.petrel.generated.getGroup
import blue.catbird.petrel.generated.org
import blue.catbird.petrel.network.NetworkService
import io.ktor.client.HttpClient
import io.ktor.client.engine.mock.MockEngine
import io.ktor.client.engine.mock.respond
import io.ktor.http.HttpHeaders
import io.ktor.http.HttpStatusCode
import io.ktor.http.headersOf
import kotlin.test.Test
import kotlin.test.assertEquals
import kotlin.test.assertNotNull
import kotlinx.coroutines.test.runTest

class GroupsInternalModuleSmokeTest {
    @Test
    fun `opt-in petrel-groups-internal-kotlin module compiles and calls internal endpoints`() = runTest {
        val groupDid = DID.parse("did:plc:z72i7hdynmk6r22z27h6tvur")
        val mockHttp = HttpClient(MockEngine { req ->
            assertEquals("/xrpc/org.atgrp.internal.getGroup", req.url.encodedPath)
            assertEquals(groupDid.value, req.url.parameters["group"])
            respond(
                """{"group":{"did":"${groupDid.value}","handle":"internal.groups.catbird.blue","displayName":"Internal Group"}}""",
                HttpStatusCode.OK,
                headersOf(HttpHeaders.ContentType, "application/json"),
            )
        })
        val client = ATProtoClient(NetworkService(baseUrl = "https://groups.catbird.blue", client = mockHttp))
        val resp = client.org.atgrp.internal.getGroup(OrgAtgrpInternalGetGroupParameters(group = groupDid))
        assertEquals(200, resp.responseCode)
        assertEquals("Internal Group", assertNotNull(resp.data).group.displayName)
    }
}

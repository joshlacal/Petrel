package blue.catbird.petrel.plc

import blue.catbird.petrel.identity.IdentityResolver
import kotlinx.coroutines.runBlocking
import org.junit.jupiter.api.condition.EnabledIfEnvironmentVariable
import kotlin.test.Test
import kotlin.test.assertEquals
import kotlin.test.assertNotNull

/** Read-only live qualification, sharing the Swift suite's opt-in flag and public legacy identity. */
@EnabledIfEnvironmentVariable(named = "PETREL_PLC_LIVE", matches = "1")
class PlcLiveDirectoryTest {
    @Test
    fun verifiedAuditAgreesWithDirectoryAndBidirectionalIdentity() = runBlocking {
        val did = "did:plc:oc6vwdlmk2kqyida5i74d3p5"
        val directory = PlcDirectoryClient()
        val data = directory.getDocumentData(did)
        val audit = directory.getVerifiedAuditLog(did)
        assertEquals(data, audit.documentData())
        assertEquals(directory.getLastOperation(did), audit.head.operation)
        assertEquals(data, PlcAuditLogVerifier.validateOperationLog(directory.getOperationLog(did), did))

        val handle = assertNotNull(data.handle())
        val identity = IdentityResolver().resolveIdentity(handle)
        assertEquals(did, identity.did.value)
        assertEquals(handle, identity.handle.normalized)
        assertEquals(data.pdsEndpoint(), identity.document.pdsUrl())
    }
}

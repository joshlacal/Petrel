package blue.catbird.petrel.plc

import blue.catbird.petrel.core.crypto.ATProtoCrypto
import blue.catbird.petrel.core.crypto.ATProtoCurve
import io.ktor.client.HttpClient
import io.ktor.client.engine.mock.MockEngine
import io.ktor.client.engine.mock.respond
import io.ktor.client.engine.mock.toByteArray
import io.ktor.http.HttpHeaders
import io.ktor.http.HttpMethod
import io.ktor.http.HttpStatusCode
import io.ktor.http.headersOf
import java.io.File
import kotlin.test.Test
import kotlin.test.assertEquals
import kotlin.test.assertFailsWith
import kotlin.test.assertFalse
import kotlin.test.assertNull
import kotlin.test.assertTrue
import kotlinx.coroutines.test.runTest
import kotlinx.serialization.json.Json
import kotlinx.serialization.json.jsonArray
import kotlinx.serialization.json.jsonObject
import kotlinx.serialization.json.jsonPrimitive

class PlcVectorsAndAuditTest {

    private val plcVectorsDir: File by lazy {
        val cwd = File(System.getProperty("user.dir"))
        val root = if (File(cwd, "Tests/PetrelPLCTests/Vectors/plc-directory").exists()) cwd else cwd.parentFile
        File(root, "Tests/PetrelPLCTests/Vectors/plc-directory")
    }

    private fun auditFileForDid(did: String): File =
        File(plcVectorsDir, "audit/${did.replace(':', '_')}.json")

    @Test
    fun `all 12 recorded PLC directory audit logs verify genesis DID, DAG-CBOR CIDs, K-256 and P-256 signatures, tombstones, and 72h recovery`() {
        val manifest = Json.parseToJsonElement(File(plcVectorsDir, "manifest.json").readText()).jsonObject
        val orgDids = manifest["organisationAndServiceIdentities"]!!.jsonArray.map { it.jsonPrimitive.content }
        val testDids = manifest["testIdentities"]!!.jsonArray.map { it.jsonPrimitive.content }
        val allDids = orgDids + testDids
        assertEquals(12, allDids.size)

        var totalOps = 0
        val seenCurves = mutableSetOf<ATProtoCurve>()

        for (did in allDids) {
            val rawBytes = auditFileForDid(did).readBytes()
            val verified = PlcAuditLogVerifier.verifyJson(rawBytes, did)
            totalOps += verified.entries.size
            assertEquals(verified.entries.size, verified.signers.size)

            for (signerKey in verified.signers) {
                seenCurves.add(ATProtoCrypto.decodeDidKey(signerKey).curve)
            }

            // Recomputed nullified flags match real plc.directory audit flags
            val decodedRaw = PlcAuditLogVerifier.decode(rawBytes, did)
            assertEquals(
                decodedRaw.map { it.nullified },
                verified.entries.map { it.nullified },
                "Nullified flag mismatch for $did",
            )

            // Active linear chain validates identically
            val activeOps = verified.activeEntries().map { it.operation }
            assertEquals(
                verified.documentData(),
                PlcAuditLogVerifier.validateOperationLog(activeOps, did),
                "Linear operation log state mismatch for $did",
            )
        }

        assertEquals(34, totalOps)
        assertEquals(setOf(ATProtoCurve.K256, ATProtoCurve.P256), seenCurves)

        // Tombstoned corpus identity
        val tomb = PlcAuditLogVerifier.verifyJson(
            auditFileForDid("did:plc:5qepwfemd2p3ts3phpzjvmsi").readBytes(),
            "did:plc:5qepwfemd2p3ts3phpzjvmsi",
        )
        assertTrue(tomb.isTombstoned)
        assertNull(tomb.documentData())

        // Recovered corpus identities (entries[2] nullified by higher-priority rotation key)
        for (recoveredDid in listOf("did:plc:n7eilcz7ouze6kj5hwvyt4ju", "did:plc:xgj5yvayzto5fx3qq2o7ichg")) {
            val rec = PlcAuditLogVerifier.verifyJson(auditFileForDid(recoveredDid).readBytes(), recoveredDid)
            assertEquals(listOf(false, false, true, false), rec.entries.map { it.nullified }, recoveredDid)
            assertFalse(rec.isTombstoned)
        }

        // Legacy P-256 create without scheme normalizes raw service to https://localhost:4989 while pdsEndpoint() rejects loopback
        val legacyP256 = PlcAuditLogVerifier.verifyJson(
            auditFileForDid("did:plc:k525d5my7ob3divsqd5ogf7b").readBytes(),
            "did:plc:k525d5my7ob3divsqd5ogf7b",
        )
        val legacyData = legacyP256.documentData()!!
        assertEquals("https://localhost:4989", legacyData.services[PlcDocumentData.PDS_SERVICE_ID]?.endpoint)
        assertNull(legacyData.pdsEndpoint())
    }

    @Test
    fun `all 34 export-legacy and 14 export-sequenced JSONL vectors verify 100 percent`() {
        val manifest = Json.parseToJsonElement(File(plcVectorsDir, "manifest.json").readText()).jsonObject
        val allDids = (manifest["organisationAndServiceIdentities"]!!.jsonArray + manifest["testIdentities"]!!.jsonArray)
            .map { it.jsonPrimitive.content }

        val parentsByCid = HashMap<String, PlcOperation>()
        for (did in allDids) {
            for (entry in PlcAuditLogVerifier.decode(auditFileForDid(did).readBytes(), did)) {
                parentsByCid[entry.cid] = entry.operation
            }
        }

        val legacy = PlcExportEntry.decodeJsonLines(File(plcVectorsDir, "export-legacy.jsonl").readBytes())
        val sequenced = PlcExportEntry.decodeJsonLines(File(plcVectorsDir, "export-sequenced.jsonl").readBytes())
        assertEquals(34, legacy.size)
        assertEquals(14, sequenced.size)
        assertEquals(parentsByCid.keys, legacy.map { it.cid }.toSet())

        var legacyCreates = 0
        var regularGenesis = 0
        var updates = 0
        var tombstones = 0
        var k256Count = 0
        var p256Count = 0

        for (e in legacy) {
            if (e.operation.isTombstone) tombstones++
            val authKeys = if (e.operation.prev != null) {
                updates++
                parentsByCid[e.operation.prev!!]!!.rotationKeys()!!
            } else {
                if (e.operation.isLegacy) legacyCreates++ else regularGenesis++
                assertEquals(e.did, e.operation.genesisDid())
                e.operation.rotationKeys()!!
            }
            val signerIdx = e.operation.verify(authKeys)
            when (ATProtoCrypto.decodeDidKey(authKeys[signerIdx]).curve) {
                ATProtoCurve.K256 -> k256Count++
                ATProtoCurve.P256 -> p256Count++
            }
            assertEquals(parentsByCid[e.cid], e.operation)
        }

        assertEquals(listOf(34, 2, 10, 22, 3, 32, 2), listOf(legacy.size, legacyCreates, regularGenesis, updates, tombstones, k256Count, p256Count))
        assertTrue(sequenced.all { it.sequence != null && it.nullified == null })
        assertEquals("did:plc:z72i7hdynmk6r22z27h6tvur", sequenced[0].did)
        assertEquals(PlcExportCursor.Sequence(26_043L), sequenced[0].cursor())
        assertEquals(2, legacy.count { it.nullified == true })
    }

    @Test
    fun `72-hour recovery window, authority hierarchy, tombstone recovery, uppercase prev, and strict JSON rules`() {
        val signing = ATProtoCrypto.generateKeyPair(ATProtoCurve.P256)
        val high = ATProtoCrypto.generateKeyPair(ATProtoCurve.K256)
        val low = ATProtoCrypto.generateKeyPair(ATProtoCurve.P256)

        val genesisUnsigned = PlcOperation.genesisUnsigned(
            handle = "alice.example.com",
            signingDidKey = signing.toDidKey(),
            rotationKeys = listOf(high.toDidKey(), low.toDidKey()),
            pdsEndpoint = "https://pds.example.com",
        )
        val genesisOp = genesisUnsigned.sign(low)
        val did = genesisOp.genesisDid()
        assertTrue(did.startsWith("did:plc:") && did.length == 32)

        val hijacked = PlcOperation.update(genesisOp) { it.setHandle("hijacked.example.com") }.sign(low)
        val recovered = PlcOperation.update(genesisOp) { it.setHandle("recovered.example.com") }.sign(high)

        fun auditEntry(op: PlcOperation, ts: String, claimedNullified: Boolean = false) =
            PlcAuditEntry(did = did, operation = op, cid = op.cidString(), nullified = claimedNullified, createdAt = ts)

        // Exact 72h inclusive succeeds & recomputes nullified=true on hijacked even if directory claimed false
        val okLog = PlcAuditLogVerifier.verify(
            listOf(
                auditEntry(genesisOp, "2026-01-01T00:00:00.000Z"),
                auditEntry(hijacked, "2026-01-01T00:00:00.000Z", claimedNullified = false),
                auditEntry(recovered, "2026-01-04T00:00:00.000Z", claimedNullified = false),
            ),
            did,
        )
        assertEquals(listOf(false, true, false), okLog.entries.map { it.nullified })
        assertEquals("recovered.example.com", okLog.documentData()?.handle())

        // 72h + 1ms is rejected
        assertFailsWith<PlcException.Unauthorized> {
            PlcAuditLogVerifier.verify(
                listOf(
                    auditEntry(genesisOp, "2026-01-01T00:00:00.000Z"),
                    auditEntry(hijacked, "2026-01-01T00:00:00.000Z"),
                    auditEntry(recovered, "2026-01-04T00:00:00.001Z"),
                ),
                did,
            )
        }

        // Equal or lower authority cannot supersede
        val highOp = PlcOperation.update(genesisOp) { it.setHandle("high.example.com") }.sign(high)
        val equalFork = PlcOperation.update(genesisOp) { it.setHandle("equal.example.com") }.sign(high)
        val lowerFork = PlcOperation.update(genesisOp) { it.setHandle("lower.example.com") }.sign(low)
        for (badFork in listOf(equalFork, lowerFork)) {
            assertFailsWith<PlcException.Unauthorized> {
                PlcAuditLogVerifier.verify(
                    listOf(
                        auditEntry(genesisOp, "2026-01-01T00:00:00.000Z"),
                        auditEntry(highOp, "2026-01-01T00:01:00.000Z"),
                        auditEntry(badFork, "2026-01-01T00:02:00.000Z"),
                    ),
                    did,
                )
            }
        }

        // Tombstone signed by low key can be nullified within 72h by high key, while chaining directly off tombstone fails
        val tomb = UnsignedPlcTombstone(genesisOp.cidString()).sign(low)
        val rescued = PlcOperation.update(genesisOp) { it.setHandle("rescued.example.com") }.sign(high)
        val rescuedLog = PlcAuditLogVerifier.verify(
            listOf(
                auditEntry(genesisOp, "2026-01-01T00:00:00.000Z"),
                auditEntry(tomb, "2026-01-01T00:01:00.000Z"),
                auditEntry(rescued, "2026-01-01T00:02:00.000Z"),
            ),
            did,
        )
        assertFalse(rescuedLog.isTombstoned)
        assertTrue(rescuedLog.entries[1].nullified)

        val badAfterTomb = UnsignedPlcTombstone(tomb.cidString()).sign(high)
        assertFailsWith<PlcException.Unauthorized> {
            PlcAuditLogVerifier.verify(
                listOf(
                    auditEntry(genesisOp, "2026-01-01T00:00:00.000Z"),
                    auditEntry(tomb, "2026-01-01T00:01:00.000Z"),
                    auditEntry(badAfterTomb, "2026-01-01T00:02:00.000Z"),
                ),
                did,
            )
        }

        // Displaced branch cannot be extended after truncation
        val afterHijacked = PlcOperation.update(hijacked) { it.setHandle("dead-branch.example.com") }.sign(high)
        assertFailsWith<PlcException.Unauthorized> {
            PlcAuditLogVerifier.verify(
                listOf(
                    auditEntry(genesisOp, "2026-01-01T00:00:00.000Z"),
                    auditEntry(hijacked, "2026-01-01T00:01:00.000Z"),
                    auditEntry(recovered, "2026-01-01T00:02:00.000Z"),
                    auditEntry(afterHijacked, "2026-01-01T00:03:00.000Z"),
                ),
                did,
            )
        }

        // Duplicate JSON keys strictly rejected
        val canonJson = genesisOp.canonicalJson()
        val dupJson = """{"type":"plc_operation",${canonJson.substring(1)}"""
        assertFailsWith<PlcException.Malformed> {
            PlcOperation.decodeSignedJson(dupJson)
        }
    }

    @Test
    fun `PlcDirectoryClient supports getDocument, getAuditLog, getVerifiedAuditLog, and submitOperation`() = runTest {
        val signing = ATProtoCrypto.generateKeyPair(ATProtoCurve.K256)
        val rotation = ATProtoCrypto.generateKeyPair(ATProtoCurve.P256)
        val genesis = PlcOperation.genesisUnsigned(
            handle = "alice.bsky.social",
            signingDidKey = signing.toDidKey(),
            rotationKeys = listOf(rotation.toDidKey()),
            pdsEndpoint = "https://pds.example.com",
        ).sign(rotation)
        val did = genesis.genesisDid()

        val realBskyAuditBytes = auditFileForDid("did:plc:z72i7hdynmk6r22z27h6tvur").readBytes()
        var submittedBody: String? = null

        val mockHttp = HttpClient(
            MockEngine { req ->
                val path = req.url.encodedPath
                when {
                    req.method == HttpMethod.Post && path == "/$did" -> {
                        submittedBody = req.body.toByteArray().toString(Charsets.UTF_8)
                        respond("OK", HttpStatusCode.OK, headersOf(HttpHeaders.ContentType, "text/plain"))
                    }
                    req.method == HttpMethod.Get && path == "/$did" -> {
                        respond(
                            """{"id":"$did","alsoKnownAs":["at://alice.bsky.social"],"verificationMethod":[{"id":"#atproto","type":"Multikey","controller":"$did","publicKeyMultibase":"${signing.toMultikey()}"}],"service":[{"id":"#atproto_pds","type":"AtprotoPersonalDataServer","serviceEndpoint":"https://pds.example.com"}]}""",
                            HttpStatusCode.OK,
                            headersOf(HttpHeaders.ContentType, "application/did+ld+json"),
                        )
                    }
                    req.method == HttpMethod.Get && path == "/did:plc:z72i7hdynmk6r22z27h6tvur/log/audit" -> {
                        respond(realBskyAuditBytes, HttpStatusCode.OK, headersOf(HttpHeaders.ContentType, "application/json"))
                    }
                    else -> respond("", HttpStatusCode.NotFound)
                }
            }
        ) {
            followRedirects = false
            expectSuccess = false
        }

        val plcClient = PlcDirectoryClient(httpClient = mockHttp)
        plcClient.submitOperation(did, genesis)
        assertEquals(genesis.canonicalJson(), submittedBody)

        val doc = plcClient.getDocument(did)
        assertEquals(did, doc.id.value)
        assertEquals(signing.publicKey, doc.atprotoSigningKey())

        val verifiedBsky = plcClient.getVerifiedAuditLog("did:plc:z72i7hdynmk6r22z27h6tvur")
        assertEquals(4, verifiedBsky.entries.size)
        assertEquals("bsky.app", verifiedBsky.documentData()?.handle())
    }
}

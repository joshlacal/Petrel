package blue.catbird.petrel.auth.space

import blue.catbird.petrel.auth.service.HexCodec
import blue.catbird.petrel.core.cbor.CidV1
import blue.catbird.petrel.core.cbor.DagCbor
import blue.catbird.petrel.core.crypto.ATProtoCrypto
import blue.catbird.petrel.core.crypto.ATProtoCurve
import blue.catbird.petrel.core.types.ATProtocolURI
import blue.catbird.petrel.core.types.CID
import blue.catbird.petrel.core.types.DID
import blue.catbird.petrel.core.types.SpaceRef
import blue.catbird.petrel.core.types.TID
import java.io.File
import java.security.MessageDigest
import kotlin.test.Test
import kotlin.test.assertContentEquals
import kotlin.test.assertEquals
import kotlin.test.assertFailsWith
import kotlin.test.assertTrue
import kotlinx.coroutines.test.runTest
import kotlinx.serialization.json.Json
import kotlinx.serialization.json.JsonObject
import kotlinx.serialization.json.jsonArray
import kotlinx.serialization.json.jsonObject
import kotlinx.serialization.json.jsonPrimitive
import kotlinx.serialization.json.long

class SpacesConformanceVectorsTest {

    private val repoRoot: File by lazy {
        var dir: File? = File(System.getProperty("user.dir")).absoluteFile
        while (dir != null) {
            if (File(dir, "rust/petrel-spaces/tests/vectors/atproto_spaces_v1.json").exists()) {
                return@lazy dir
            }
            dir = dir.parentFile
        }
        error("Could not locate rust/petrel-spaces/tests/vectors/ from ${System.getProperty("user.dir")}")
    }

    private fun loadJson(relPath: String): JsonObject =
        Json.parseToJsonElement(File(repoRoot, relPath).readText(Charsets.UTF_8)).jsonObject

    private fun JsonObject.str(key: String): String = getValue(key).jsonPrimitive.content
    private fun JsonObject.hex(key: String): ByteArray = HexCodec.decode(str(key))!!

    @Test
    fun `lthash vectors match byte for byte including multi-chunk elements`() {
        val v = loadJson("rust/petrel-spaces/tests/vectors/atproto_spaces_v1.json")
            .getValue("lthash").jsonObject
        val recA = v.getValue("record_a").jsonObject
        val recB = v.getValue("record_b").jsonObject

        // Verify CIDs from DAG-CBOR
        val cborA = recA.hex("dagcbor_hex")
        val cidA = CidV1.forDagCbor(cborA)
        assertEquals(recA.str("cid"), cidA.toBase32())
        assertContentEquals(recA.hex("cid_bytes_hex"), cidA.bytes)

        val cborB = recB.hex("dagcbor_hex")
        val cidB = CidV1.forDagCbor(cborB)
        assertEquals(recB.str("cid"), cidB.toBase32())
        assertContentEquals(recB.hex("cid_bytes_hex"), cidB.bytes)

        // Verify BLAKE3 XOF element hashes
        val hashA = SpaceSetHash.elementHash(recA.str("path"), recA.str("cid"))
        assertContentEquals(recA.hex("element_hash_first32_hex"), hashA.copyOfRange(0, 32))
        assertContentEquals(recA.hex("element_hash_sha256_hex"), MessageDigest.getInstance("SHA-256").digest(hashA))

        val hashB = SpaceSetHash.elementHash(recB.str("path"), recB.str("cid"))
        assertContentEquals(recB.hex("element_hash_first32_hex"), hashB.copyOfRange(0, 32))
        assertContentEquals(recB.hex("element_hash_sha256_hex"), MessageDigest.getInstance("SHA-256").digest(hashB))

        // Verify incremental add / remove commitments
        val set = SpaceSetHash()
        assertContentEquals(v.hex("empty_commitment_hex"), set.digest())

        set.add(recA.str("path"), recA.str("cid"))
        assertContentEquals(v.hex("only_a_commitment_hex"), set.digest())

        set.add(recB.str("path"), recB.str("cid"))
        assertContentEquals(v.hex("combined_ab_commitment_hex"), set.digest())

        set.remove(recA.str("path"), recA.str("cid"))
        assertContentEquals(v.hex("after_remove_a_commitment_hex"), set.digest())

        // Verify multi-chunk BLAKE3 (> 1024 bytes) add/remove cancellation
        val longInput = ByteArray(2500) { (it * 31).toByte() }
        val before = set.digest()
        set.addElement(longInput)
        set.removeElement(longInput)
        assertContentEquals(before, set.digest())
    }

    @Test
    fun `hpke p256 kem and commit and record mac vectors match byte for byte`() {
        val root = loadJson("rust/petrel-spaces/tests/vectors/atproto_spaces_v1.json")
        val kem = root.getValue("kem_p256").jsonObject

        val authorKp = ATProtoCrypto.keyPairFromPrivateBytes(ATProtoCurve.P256, kem.hex("author_secret_hex"))
        assertEquals(kem.str("author_kem_did_key"), authorKp.toDidKey())

        val encap = SpaceMac.encapsulateWithEphemeral(kem.str("author_kem_did_key"), kem.hex("ephemeral_secret_hex"))
        assertEquals(kem.str("key_share_did_key"), encap.keyShare)
        assertContentEquals(kem.hex("shared_secret_hex"), encap.sharedSecret)

        val decap = SpaceMac.decapsulate(kem.hex("author_secret_hex"), encap.keyShare)
        assertContentEquals(encap.sharedSecret, decap)

        assertEquals(
            kem.str("want_commit_mac_header"),
            SpaceMacHeader.formatAcceptSignature(SpaceMacProfile.Commit, encap.keyShare),
        )
        assertEquals(
            kem.str("want_record_mac_header"),
            SpaceMacHeader.formatAcceptSignature(SpaceMacProfile.Record, encap.keyShare),
        )

        // Commit MAC vector
        val cm = root.getValue("commit_mac").jsonObject
        val commitHeaders = SpaceMacHeader.signCommitMac(
            sharedSecret = cm.hex("shared_secret_hex"),
            space = SpaceRef.parse(cm.str("space")),
            repo = DID.parse(cm.str("repo")),
            rev = TID.parse(cm.str("rev")),
            data = cm.hex("data_hex"),
            keyIdDidKey = encap.keyShare,
        )
        assertEquals(cm.str("covered_header"), commitHeaders.coveredHeader)
        assertEquals(cm.str("signature_input"), commitHeaders.signatureInput)
        assertEquals(cm.str("signature"), commitHeaders.signature)
        assertContentEquals(cm.hex("mac_hex"), commitHeaders.mac)

        val verifiedCommit = SpaceMacHeader.verifyCommitMac(
            sharedSecret = cm.hex("shared_secret_hex"),
            coveredHeader = cm.str("covered_header"),
            signatureInput = cm.str("signature_input"),
            signature = cm.str("signature"),
        )
        assertEquals(SpaceRef.parse(cm.str("space")), verifiedCommit.space)
        assertEquals(DID.parse(cm.str("repo")), verifiedCommit.repo)
        assertEquals(TID.parse(cm.str("rev")), verifiedCommit.rev)
        assertContentEquals(cm.hex("data_hex"), verifiedCommit.data)

        // Tampered commit MAC must fail
        val badSecret = cm.hex("shared_secret_hex").copyOf().also { it[0] = (it[0].toInt() xor 0xFF).toByte() }
        assertFailsWith<SpaceException.MacMismatch> {
            SpaceMacHeader.verifyCommitMac(badSecret, cm.str("covered_header"), cm.str("signature_input"), cm.str("signature"))
        }

        // Record MAC vector
        val rm = root.getValue("record_mac").jsonObject
        val recordHeaders = SpaceMacHeader.signRecordMac(
            sharedSecret = rm.hex("shared_secret_hex"),
            recordUri = ATProtocolURI.parse(rm.str("record_uri"), ATProtocolURI.Grammar.RESTRICTED_OR_SPACE),
            cid = CID.parse(rm.str("cid")),
            keyIdDidKey = encap.keyShare,
        )
        assertEquals(rm.str("covered_header"), recordHeaders.coveredHeader)
        assertEquals(rm.str("signature_input"), recordHeaders.signatureInput)
        assertEquals(rm.str("signature"), recordHeaders.signature)
        assertContentEquals(rm.hex("mac_hex"), recordHeaders.mac)

        val verifiedRecord = SpaceMacHeader.verifyRecordMac(
            sharedSecret = rm.hex("shared_secret_hex"),
            coveredHeader = rm.str("covered_header"),
            signatureInput = rm.str("signature_input"),
            signature = rm.str("signature"),
        )
        assertEquals(rm.str("record_uri"), verifiedRecord.uri.value)
        assertEquals(rm.str("cid"), verifiedRecord.cid.value)
    }

    @Test
    fun `delegation credential and rfc9421 low-s and high-s vectors verify cleanly`() = runTest {
        val root = loadJson("rust/petrel-spaces/tests/vectors/atproto_spaces_v1.json")

        // Delegation JWT vector
        val del = root.getValue("delegation_jwt_did_plc").jsonObject
        val delSigner = ATProtoCrypto.keyPairFromPrivateBytes(ATProtoCurve.P256, del.hex("signer_secret_hex"))
        assertEquals(del.str("signer_did_key"), delSigner.toDidKey())
        val delResolver = StaticSpaceDidResolver().apply {
            putKeyPair(DID.parse(del.str("iss")), delSigner)
        }
        val delClaims = SpaceTokens.verifyDelegationToken(
            token = del.str("jwt"),
            expectedAudience = del.str("aud"),
            nowSecs = del.getValue("verify_now_sec").jsonPrimitive.long,
            resolver = delResolver,
        )
        assertEquals(del.str("iss"), delClaims.iss)
        assertEquals(del.str("sub"), delClaims.sub)
        assertEquals(del.str("jti"), delClaims.jti)

        // Credential JWT vector
        val cred = root.getValue("credential_jwt_did_web").jsonObject
        val authKp = ATProtoCrypto.keyPairFromPrivateBytes(ATProtoCurve.P256, cred.hex("authority_secret_hex"))
        assertEquals(cred.str("authority_did_key"), authKp.toDidKey())
        val credResolver = StaticSpaceDidResolver().apply {
            putKeyPair(DID.parse(cred.str("iss")), authKp)
        }
        val credClaims = SpaceTokens.verifyCredentialToken(
            token = cred.str("jwt"),
            nowSecs = cred.getValue("verify_now_sec").jsonPrimitive.long,
            resolver = credResolver,
        )
        assertEquals(cred.str("iss"), credClaims.iss)
        assertEquals(cred.str("sub"), credClaims.sub)
        assertEquals(cred.str("cnf_kid"), credClaims.cnf.kid)

        // RFC 9421 low-S AND high-S vectors
        for (key in listOf("rfc9421_low_s", "rfc9421_high_s")) {
            val sigVec = root.getValue(key).jsonObject
            val verified = SpaceHttpSignature.verifyCredentialHeaders(
                authorizationHeader = sigVec.str("authorization"),
                audienceHeader = sigVec.str("atproto_space_audience"),
                signatureInputHeaders = listOf(sigVec.str("signature_input")),
                signatureHeaders = listOf(sigVec.str("signature")),
                expectedAudience = sigVec.str("audience_did"),
                nowSecs = sigVec.getValue("created").jsonPrimitive.long + 10L,
                resolver = credResolver,
            )
            assertEquals(sigVec.str("audience_did"), verified.audience, key)
            assertEquals(sigVec.str("nonce"), verified.nonce, key)
            assertEquals(cred.str("sub"), verified.claims.sub, key)
        }

        // Round-trip mint + verify client attestation JWT
        val clientKp = ATProtoCrypto.generateKeyPair(ATProtoCurve.P256)
        val clientId = "https://app.example.com/client-metadata.json"
        val spaceDid = DID.parse("did:web:ds.catbird.blue")
        val attJwt = SpaceTokens.mintClientAttestationToken(
            signingKey = clientKp,
            clientId = clientId,
            spaceDid = spaceDid,
            kid = "app-key-1",
            iat = 1_800_000_000L,
        )
        val jwks = SpaceClientJwks().apply { addKeyPair("app-key-1", clientKp) }
        val attClaims = SpaceTokens.verifyClientAttestationWithJwks(
            token = attJwt,
            expectedAudience = spaceDid.value,
            nowSecs = 1_800_000_010L,
            jwks = jwks,
        )
        assertEquals(clientId, attClaims.iss)
        assertEquals("${spaceDid.value}#atproto_pds", attClaims.aud)
    }

    @Test
    fun `all 24 space credential signature freshness and duplicate-key vectors pass`() {
        val doc = loadJson("rust/petrel-spaces/tests/vectors/space_credential_signature_v1.json")
        val cnfDidKey = doc.str("cnf_did_key")
        val auth = doc.str("authorization")
        val audience = doc.str("atproto_space_audience")
        val maxAge = doc.getValue("max_signature_age_secs").jsonPrimitive.long
        val maxSkew = doc.getValue("max_clock_skew_secs").jsonPrimitive.long
        val maxNonce = doc.getValue("max_nonce_bytes").jsonPrimitive.long.toInt()
        val cases = doc.getValue("cases").jsonArray
        assertTrue(cases.size >= 24)

        for (elem in cases) {
            val c = elem.jsonObject
            val name = c.str("name")
            val sigInputs = c.getValue("signature_input").jsonArray.map { it.jsonPrimitive.content }
            val sigs = c.getValue("signature").jsonArray.map { it.jsonPrimitive.content }
            val nowSec = c.getValue("now_sec").jsonPrimitive.long
            val expect = c.str("expect")

            val result = runCatching {
                SpaceHttpSignature.verifyHttpSignatureAgainstKey(
                    authorizationHeader = auth,
                    audienceHeader = audience,
                    signatureInputHeaders = sigInputs,
                    signatureHeaders = sigs,
                    expectedAudience = audience,
                    cnfDidKey = cnfDidKey,
                    nowSecs = nowSec,
                    maxAgeSecs = maxAge,
                    maxClockSkewSecs = maxSkew,
                    maxNonceBytes = maxNonce,
                )
            }
            if (expect == "accept") {
                assertTrue(result.isSuccess, "Expected accept on case '$name', got ${result.exceptionOrNull()}")
            } else {
                assertTrue(result.isFailure, "Expected reject on case '$name', but succeeded")
            }
        }
    }

    @Test
    fun `star repo empty and populated vectors match byte for byte`() {
        val root = loadJson("rust/petrel-spaces/tests/vectors/atproto_spaces_v1.json")
        val star = root.getValue("star_repo").jsonObject
        val lthash = root.getValue("lthash").jsonObject

        // Empty swan archive
        val emptyArchiveBytes = star.hex("empty_swan_archive_hex")
        val decodedEmpty = SpaceStar.readStarRepo(emptyArchiveBytes)
        assertEquals(SpaceRef.parse(star.str("empty_swan_space")), decodedEmpty.metadata.space)
        assertEquals(DID.parse(star.str("empty_swan_repo")), decodedEmpty.metadata.repo)
        assertEquals(TID.parse(star.str("empty_swan_rev")), decodedEmpty.metadata.rev)
        assertTrue(decodedEmpty.records.isEmpty())

        val reencodedEmpty = SpaceStar.writeStarRepo(
            space = decodedEmpty.metadata.space,
            repo = decodedEmpty.metadata.repo,
            rev = decodedEmpty.metadata.rev,
            records = emptyList(),
        )
        assertContentEquals(emptyArchiveBytes, reencodedEmpty)

        // Populated archive
        val popBytes = star.hex("populated_archive_hex")
        val decodedPop = SpaceStar.readStarRepoAuthenticated(
            bytes = popBytes,
            expectedSpace = SpaceRef.parse(star.str("populated_space")),
            expectedRepo = DID.parse(star.str("populated_repo")),
            expectedRev = TID.parse(star.str("populated_rev")),
            expectedData = star.hex("populated_data_hex"),
        )
        assertEquals(2, decodedPop.records.size)
        assertEquals(lthash.getValue("record_a").jsonObject.str("path"), decodedPop.records[0].path)
        assertEquals(lthash.getValue("record_b").jsonObject.str("path"), decodedPop.records[1].path)

        val reencodedPop = SpaceStar.writeStarRepo(
            space = decodedPop.metadata.space,
            repo = decodedPop.metadata.repo,
            rev = decodedPop.metadata.rev,
            records = listOf(
                decodedPop.records[1].path to DagCbor.decode(lthash.getValue("record_b").jsonObject.hex("dagcbor_hex")),
                decodedPop.records[0].path to DagCbor.decode(lthash.getValue("record_a").jsonObject.hex("dagcbor_hex")),
            ),
        )
        assertContentEquals(popBytes, reencodedPop)

        // Tampered data hash fails closed
        val tampered = popBytes.copyOf()
        tampered[tampered.size - 5] = (tampered[tampered.size - 5].toInt() xor 0x01).toByte()
        assertFailsWith<SpaceException> {
            SpaceStar.readStarRepo(tampered)
        }
    }
}

package blue.catbird.petrel.interop

import blue.catbird.petrel.core.cbor.AtprotoDataValue
import blue.catbird.petrel.core.cbor.CidV1
import blue.catbird.petrel.core.cbor.DagCbor
import blue.catbird.petrel.core.cbor.DagCborException
import blue.catbird.petrel.core.cbor.DagCborLimits
import blue.catbird.petrel.core.crypto.ATProtoCrypto
import blue.catbird.petrel.core.crypto.ATProtoCurve
import blue.catbird.petrel.core.crypto.Base58Btc
import blue.catbird.petrel.core.repo.CarRepo
import blue.catbird.petrel.core.types.*
import blue.catbird.petrel.network.CleartextNotPermittedException
import blue.catbird.petrel.network.DEFAULT_JSON
import blue.catbird.petrel.network.InvalidEndpointPathException
import blue.catbird.petrel.network.NetworkService
import blue.catbird.petrel.network.SsrfBlockedException
import blue.catbird.petrel.runtime.subscription.DEFAULT_SUBSCRIPTION_MAX_FRAME_SIZE
import blue.catbird.petrel.runtime.subscription.buildSubscriptionUrl
import blue.catbird.petrel.runtime.subscription.decodeCborPayloadToJson
import io.ktor.client.HttpClient
import io.ktor.client.engine.mock.MockEngine
import io.ktor.client.engine.mock.respond
import io.ktor.client.plugins.HttpRedirect
import io.ktor.client.plugins.contentnegotiation.ContentNegotiation
import io.ktor.http.HttpHeaders
import io.ktor.http.HttpStatusCode
import io.ktor.http.headersOf
import io.ktor.serialization.kotlinx.json.json
import kotlinx.coroutines.test.runTest
import kotlinx.serialization.Serializable
import kotlinx.serialization.SerializationException
import kotlinx.serialization.json.Json
import kotlinx.serialization.json.JsonElement
import kotlinx.serialization.json.JsonPrimitive
import kotlinx.serialization.json.jsonArray
import kotlinx.serialization.json.jsonObject
import kotlinx.serialization.json.jsonPrimitive
import java.io.File
import java.math.BigInteger
import java.util.Base64
import kotlin.test.Test
import kotlin.test.assertContentEquals
import kotlin.test.assertEquals
import kotlin.test.assertFailsWith
import kotlin.test.assertFalse
import kotlin.test.assertNotNull
import kotlin.test.assertNull
import kotlin.test.assertTrue

class OfficialInteropVectorsTest {

    private val repoRoot: File by lazy {
        // kotlin/ directory is one level below the Petrel workspace root
        val cwd = File(System.getProperty("user.dir"))
        val candidate = if (File(cwd, "Tests/PetrelTests/Vectors").exists()) cwd else cwd.parentFile
        if (candidate != null && File(candidate, "Tests/PetrelTests/Vectors").exists()) {
            candidate
        } else {
            File("/Users/joshlacalamito/Developer/Catbird+Petrel/.jj-ws/petrel-hillclimb-20261130")
        }
    }

    private val syntaxDir: File get() = File(repoRoot, "Tests/PetrelTests/Vectors/syntax")
    private val cryptoDir: File get() = File(repoRoot, "Tests/PetrelTests/Vectors/crypto")
    private val dataModelDir: File get() = File(repoRoot, "Tests/PetrelRepoTests/Vectors/data-model")
    private val mstDir: File get() = File(repoRoot, "Tests/PetrelRepoTests/Vectors/mst")
    private val realRepoDir: File get() = File(repoRoot, "Tests/PetrelRepoTests/Vectors/real-repo")

    private fun loadSyntaxLines(fileName: String): List<String> =
        File(syntaxDir, fileName).readLines(Charsets.UTF_8)
            .filter { it.isNotEmpty() && !it.startsWith("#") }

    private fun decodeBase64AnyPadding(b64: String): ByteArray {
        val padded = when (b64.length % 4) {
            2 -> "$b64=="
            3 -> "$b64="
            else -> b64
        }
        return Base64.getDecoder().decode(padded)
    }

    private fun hexToBytes(hex: String): ByteArray {
        val out = ByteArray(hex.length / 2)
        for (i in out.indices) {
            out[i] = hex.substring(i * 2, i * 2 + 2).toInt(16).toByte()
        }
        return out
    }

    @Serializable
    private data class ProbeResponse(val message: String)

    // =========================================================================
    // 1. 100% Syntax Conformance (536 / 536 across all 24 official vector files)
    // =========================================================================

    @Test
    fun `all 536 official syntax vectors pass with exact wire preservation and SerializationException wrapping`() {
        val vectorMatrix: List<Triple<String, Boolean, (String) -> String>> = listOf(
            Triple("did_syntax_valid.txt", true) { s -> DID.parse(s).toString() },
            Triple("did_syntax_invalid.txt", false) { s -> DID.parse(s).toString() },
            Triple("handle_syntax_valid.txt", true) { s -> Handle.parse(s).toString() },
            Triple("handle_syntax_invalid.txt", false) { s -> Handle.parse(s).toString() },
            Triple("nsid_syntax_valid.txt", true) { s -> NSID.parse(s).toString() },
            Triple("nsid_syntax_invalid.txt", false) { s -> NSID.parse(s).toString() },
            Triple("aturi_syntax_valid.txt", true) { s -> ATProtocolURI.parse(s).toString() },
            Triple("aturi_syntax_invalid.txt", false) { s -> ATProtocolURI.parse(s).toString() },
            Triple("tid_syntax_valid.txt", true) { s -> TID.parse(s).toString() },
            Triple("tid_syntax_invalid.txt", false) { s -> TID.parse(s).toString() },
            Triple("recordkey_syntax_valid.txt", true) { s -> RecordKey.parse(s).toString() },
            Triple("recordkey_syntax_invalid.txt", false) { s -> RecordKey.parse(s).toString() },
            Triple("datetime_syntax_valid.txt", true) { s -> ATProtocolDate.parse(s).toString() },
            Triple("datetime_syntax_invalid.txt", false) { s -> ATProtocolDate.parse(s).toString() },
            Triple("datetime_parse_invalid.txt", false) { s -> ATProtocolDate.parse(s).toString() },
            Triple("language_syntax_valid.txt", true) { s -> Language.parse(s).toString() },
            Triple("language_syntax_invalid.txt", false) { s -> Language.parse(s).toString() },
            Triple("language_parse_invalid.txt", false) { s -> Language.parse(s).toString() },
            Triple("cid_syntax_valid.txt", true) { s -> CID.parse(s).toString() },
            Triple("cid_syntax_invalid.txt", false) { s -> CID.parse(s).toString() },
            Triple("uri_syntax_valid.txt", true) { s -> URI.parse(s).toString() },
            Triple("uri_syntax_invalid.txt", false) { s -> URI.parse(s).toString() },
            Triple("atidentifier_syntax_valid.txt", true) { s -> ATIdentifier.parse(s).toString() },
            Triple("atidentifier_syntax_invalid.txt", false) { s -> ATIdentifier.parse(s).toString() },
        )

        var totalVectors = 0
        var totalPassed = 0

        for ((fileName, expectValid, parser) in vectorMatrix) {
            val lines = loadSyntaxLines(fileName)
            for (line in lines) {
                totalVectors++
                if (expectValid) {
                    val roundtrip = parser(line)
                    assertEquals(line, roundtrip, "Wire roundtrip mismatch in $fileName for '$line'")
                    totalPassed++
                } else {
                    assertFailsWith<IllegalArgumentException>("Expected $fileName vector '$line' to be rejected") {
                        parser(line)
                    }
                    totalPassed++
                }
            }
        }

        assertEquals(536, totalVectors, "Expected 536 total vectors across 24 files")
        assertEquals(536, totalPassed, "Expected 536/536 syntax conformance")
    }

    @Test
    fun `Handle TLD policy separates syntax validity from reserved TLD registration policy`() {
        assertTrue(Handle.isValid("alice.bsky.social"))
        assertTrue(Handle.isValidTLD("alice.bsky.social"))

        for (tld in listOf("alt", "arpa", "example", "internal", "invalid", "local", "localhost", "onion")) {
            val h = "alice.$tld"
            assertTrue(Handle.isValid(h), "$h is syntactically valid")
            assertFalse(Handle.isValidTLD(h), "$h uses reserved TLD .$tld")
            assertFalse(Handle.isValidTLD(h.uppercase()), "${h.uppercase()} case-insensitive reserved TLD")
        }
    }

    @Test
    fun `URI handles fragment-before-query and non-hierarchical schemes without crash or silent rewrite`() {
        val fragBeforeQuery = URI.parse("https://example.com/p#frag?x=1")
        assertEquals("https://example.com/p#frag?x=1", fragBeforeQuery.toString())
        assertEquals("https", fragBeforeQuery.scheme)
        assertEquals("example.com", fragBeforeQuery.authority)
        assertEquals("/p", fragBeforeQuery.path)
        assertNull(fragBeforeQuery.query)
        assertEquals("frag?x=1", fragBeforeQuery.fragment)

        val mailto = URI.parse("mailto:user@example.com")
        assertEquals("mailto:user@example.com", mailto.toString())
        assertEquals("mailto", mailto.scheme)

        val didUri = URI.parse("did:plc:ewvi7nxzyoun6zhxrhs64oiz")
        assertEquals("did:plc:ewvi7nxzyoun6zhxrhs64oiz", didUri.toString())

        assertFailsWith<IllegalArgumentException> { URI.parse("") }
        assertFailsWith<IllegalArgumentException> { URI.parse("not-a-uri") }
        assertFailsWith<SerializationException> {
            DEFAULT_JSON.decodeFromString(URISerializer, "\"not-a-uri\"")
        }
    }

    @Test
    fun `all custom identifier serializers wrap validation errors in SerializationException`() {
        assertFailsWith<SerializationException> { DEFAULT_JSON.decodeFromString(DIDSerializer, "\"bad\"") }
        assertFailsWith<SerializationException> { DEFAULT_JSON.decodeFromString(HandleSerializer, "\"john.0\"") }
        assertFailsWith<SerializationException> { DEFAULT_JSON.decodeFromString(NSIDSerializer, "\"bad\"") }
        assertFailsWith<SerializationException> { DEFAULT_JSON.decodeFromString(ATProtocolURISerializer, "\"http://bad\"") }
        assertFailsWith<SerializationException> { DEFAULT_JSON.decodeFromString(TIDSerializer, "\"zzzzzzzzzzzzz\"") }
        assertFailsWith<SerializationException> { DEFAULT_JSON.decodeFromString(RecordKeySerializer, "\"..\"") }
        assertFailsWith<SerializationException> { DEFAULT_JSON.decodeFromString(ATProtocolDateSerializer, "\"1985-04-12T23:20:50.123-00:00\"") }
        assertFailsWith<SerializationException> { DEFAULT_JSON.decodeFromString(LanguageSerializer, "\"JA\"") }
        assertFailsWith<SerializationException> { DEFAULT_JSON.decodeFromString(CIDSerializer, "\"QmbWqxBEKC3P8tqsKc98xmWNzrzDtRLMiMPL8wBuTGsMnR\"") }
        assertFailsWith<SerializationException> { DEFAULT_JSON.decodeFromString(BytesSerializer, "{\"${'$'}bytes\":\"A\"}") }
    }

    // =========================================================================
    // 2. Canonical DAG-CBOR, CidV1 & CborFrames Tag-42 Conformance
    // =========================================================================

    @Test
    fun `data-model-fixtures 3 of 3 match exact canonical DAG-CBOR bytes, CidV1, and CborFrames JsonObject`() {
        val fixtures = Json.parseToJsonElement(File(dataModelDir, "data-model-fixtures.json").readText()).jsonArray
        assertEquals(3, fixtures.size)

        for ((idx, item) in fixtures.withIndex()) {
            val obj = item.jsonObject
            val expectedJson = obj["json"]!!.jsonObject
            val expectedCbor = decodeBase64AnyPadding(obj["cbor_base64"]!!.jsonPrimitive.content)
            val expectedCidStr = obj["cid"]!!.jsonPrimitive.content

            // 1. JSON -> AtprotoDataValue -> canonical DAG-CBOR bytes + CidV1
            val dataVal = DagCbor.fromJsonDataModel(expectedJson)
            val encodedCbor = DagCbor.encode(dataVal)
            assertContentEquals(expectedCbor, encodedCbor, "DAG-CBOR bytes mismatch on fixture $idx")

            val cid = CidV1.forDagCbor(encodedCbor)
            assertEquals(expectedCidStr, cid.toBase32(), "CIDv1 mismatch on fixture $idx")
            assertTrue(CidV1.parseBlessed(expectedCidStr).matchesContent(encodedCbor))

            // 2. DAG-CBOR -> AtprotoDataValue -> JsonElement exact roundtrip
            val decodedVal = DagCbor.decode(expectedCbor)
            assertEquals(dataVal, decodedVal, "DAG-CBOR decode roundtrip mismatch on fixture $idx")
            assertEquals(expectedJson, decodedVal.toJsonElement(), "DAG-CBOR -> JsonElement mismatch on fixture $idx")

            // 3. CborFrames.decodeCborPayloadToJson (Tag 42 -> $link + unpadded $bytes)
            val cborFramesJson = decodeCborPayloadToJson(expectedCbor)
            assertEquals(expectedJson, cborFramesJson, "CborFrames Tag-42/\$bytes mismatch on fixture $idx")
        }
    }

    @Test
    fun `data-model-valid 5 of 5 pass and data-model-invalid 12 of 12 are strictly rejected`() {
        val validText = File(dataModelDir, "data-model-valid.json").readText()
        val validCases = Json.parseToJsonElement(validText).jsonArray
        assertEquals(5, validCases.size)

        for (item in validCases) {
            val obj = item.jsonObject
            val note = obj["note"]!!.jsonPrimitive.content
            val rawJson = Json.encodeToString(JsonElement.serializer(), obj["json"]!!)
            val parsed = DagCbor.fromJsonObjectDataModel(rawJson)
            val cbor = DagCbor.encode(parsed)
            assertEquals(parsed, DagCbor.decode(cbor), "Roundtrip failed for valid case '$note'")
        }

        val invalidCases = Json.parseToJsonElement(File(dataModelDir, "data-model-invalid.json").readText()).jsonArray
        assertEquals(12, invalidCases.size)

        for (item in invalidCases) {
            val obj = item.jsonObject
            val note = obj["note"]!!.jsonPrimitive.content
            val rawJson = Json.encodeToString(JsonElement.serializer(), obj["json"]!!)
            assertFailsWith<DagCborException>("Expected data-model-invalid '$note' to be rejected") {
                DagCbor.fromJsonObjectDataModel(rawJson)
            }
        }
    }

    @Test
    fun `DagCbor rejects non-canonical heads, unsorted keys, floats, invalid tags, and DoS limits`() {
        val malformedCases: List<Pair<String, ByteArray>> = listOf(
            "float64" to byteArrayOf(0xfb.toByte(), 0x3f, 0xf0.toByte(), 0, 0, 0, 0, 0, 0),
            "undefined" to byteArrayOf(0xf7.toByte()),
            "indefinite_array" to byteArrayOf(0x9f.toByte(), 0x01, 0xff.toByte()),
            "non_minimal_u8" to byteArrayOf(0x18, 0x01),
            "non_minimal_u16" to byteArrayOf(0x19, 0x00, 0xff.toByte()),
            "keys_out_of_byte_order" to byteArrayOf(0xa2.toByte(), 0x61, 'b'.code.toByte(), 1, 0x61, 'a'.code.toByte(), 2),
            "keys_out_of_length_order" to byteArrayOf(0xa2.toByte(), 0x62, 'a'.code.toByte(), 'a'.code.toByte(), 1, 0x61, 'b'.code.toByte(), 2),
            "duplicate_key" to byteArrayOf(0xa2.toByte(), 0x61, 'a'.code.toByte(), 1, 0x61, 'a'.code.toByte(), 2),
            "integer_key" to byteArrayOf(0xa1.toByte(), 1, 1),
            "tag_43" to byteArrayOf(0xd8.toByte(), 0x2b, 0x41, 0),
            "tag_42_missing_0x00" to byteArrayOf(0xd8.toByte(), 0x2a, 0x45, 1, 0x71, 0x12, 1, 7),
            "trailing_byte" to byteArrayOf(0x01, 0x00),
            "invalid_utf8" to byteArrayOf(0x62, 0xc3.toByte(), 0x28),
            "above_long_max" to byteArrayOf(0x1b, 0x80.toByte(), 0, 0, 0, 0, 0, 0, 0),
            "below_long_min" to byteArrayOf(0x3b, 0x80.toByte(), 0, 0, 0, 0, 0, 0, 0),
        )
        for ((name, bytes) in malformedCases) {
            assertFailsWith<DagCborException>("Expected DagCbor rejection for $name") {
                DagCbor.decode(bytes)
            }
        }

        // Depth 64 succeeds, 65 fails
        val deep64 = ByteArray(65) { if (it < 64) 0x81.toByte() else 0xf6.toByte() }
        assertNotNull(DagCbor.decode(deep64, DagCborLimits(maxDepth = 64)))
        val deep65 = ByteArray(66) { if (it < 65) 0x81.toByte() else 0xf6.toByte() }
        assertFailsWith<DagCborException> {
            DagCbor.decode(deep65, DagCborLimits(maxDepth = 64))
        }

        // 64-bit signed boundary roundtrip (Long.MIN_VALUE, 2^53+1, Long.MAX_VALUE)
        for (n in listOf(Long.MIN_VALUE, -1L, 0L, 9007199254740993L, Long.MAX_VALUE)) {
            val v = AtprotoDataValue.Integer(n)
            assertEquals(v, DagCbor.decode(DagCbor.encode(v)))
        }
    }

    // =========================================================================
    // 3. P-256 & K-256 Cryptography, Low-S Enforcement, and did:key Vectors
    // =========================================================================

    @Test
    fun `signature-fixtures 6 of 6 verify low-S and strictly reject high-S and DER on P-256 and K-256`() {
        val fixtures = Json.parseToJsonElement(File(cryptoDir, "signature-fixtures.json").readText()).jsonArray
        assertEquals(6, fixtures.size)

        for ((idx, item) in fixtures.withIndex()) {
            val obj = item.jsonObject
            val comment = obj["comment"]!!.jsonPrimitive.content
            val msg = decodeBase64AnyPadding(obj["messageBase64"]!!.jsonPrimitive.content)
            val alg = obj["algorithm"]!!.jsonPrimitive.content
            val didKey = obj["publicKeyDid"]!!.jsonPrimitive.content
            val multibase = obj["publicKeyMultibase"]!!.jsonPrimitive.content
            val sig = decodeBase64AnyPadding(obj["signatureBase64"]!!.jsonPrimitive.content)
            val expectedValid = obj["validSignature"]!!.jsonPrimitive.content.toBooleanStrict()

            val curve = if (alg == "ES256") ATProtoCurve.P256 else ATProtoCurve.K256

            // Verify via did:key
            val actualDidVerify = ATProtoCrypto.verify(didKey, msg, sig)
            assertEquals(expectedValid, actualDidVerify, "Fixture $idx ($comment) did:key verify mismatch")

            // Verify via legacy publicKeyMultibase -> did:key equivalence
            val legacyPub = ATProtoCrypto.decodeLegacyMultibase(multibase, curve)
            assertEquals(didKey, legacyPub.toDidKey(), "Fixture $idx legacy multibase -> did:key mismatch")
            assertEquals(expectedValid, legacyPub.verify(msg, sig), "Fixture $idx legacy pub verify mismatch")
        }
    }

    @Test
    fun `w3c did-key vectors 5 of 5 K-256 and 1 of 1 P-256 derive exact canonical did-key`() {
        val k256Vectors = Json.parseToJsonElement(File(cryptoDir, "w3c_didkey_K256.json").readText()).jsonArray
        assertEquals(5, k256Vectors.size)
        for (item in k256Vectors) {
            val obj = item.jsonObject
            val privBytes = hexToBytes(obj["privateKeyBytesHex"]!!.jsonPrimitive.content)
            val expectedDidKey = obj["publicDidKey"]!!.jsonPrimitive.content
            val kp = ATProtoCrypto.keyPairFromPrivateBytes(ATProtoCurve.K256, privBytes)
            assertEquals(expectedDidKey, kp.toDidKey())
            assertEquals(kp.publicKey, ATProtoCrypto.decodeDidKey(expectedDidKey))
        }

        val p256Vectors = Json.parseToJsonElement(File(cryptoDir, "w3c_didkey_P256.json").readText()).jsonArray
        assertEquals(1, p256Vectors.size)
        for (item in p256Vectors) {
            val obj = item.jsonObject
            val privBytes = Base58Btc.decode(obj["privateKeyBytesBase58"]!!.jsonPrimitive.content)
            val expectedDidKey = obj["publicDidKey"]!!.jsonPrimitive.content
            val kp = ATProtoCrypto.keyPairFromPrivateBytes(ATProtoCurve.P256, privBytes)
            assertEquals(expectedDidKey, kp.toDidKey())
            assertEquals(kp.publicKey, ATProtoCrypto.decodeDidKey(expectedDidKey))
        }
    }

    @Test
    fun `P-256 and K-256 signing always produces low-S and malleable high-S twin is rejected`() {
        val p256Order = BigInteger("FFFFFFFF00000000FFFFFFFFFFFFFFFFBCE6FAADA7179E84F3B9CAC2FC632551", 16)
        val k256Order = BigInteger("FFFFFFFFFFFFFFFFFFFFFFFFFFFFFFFEBAAEDCE6AF48A03BBFD25E8CD0364141", 16)

        for ((curve, order) in listOf(ATProtoCurve.P256 to p256Order, ATProtoCurve.K256 to k256Order)) {
            val kp = ATProtoCrypto.generateKeyPair(curve)
            for (i in 0 until 16) {
                val msg = "atproto-low-s-test-$curve-$i".toByteArray(Charsets.UTF_8)
                val sig = kp.sign(msg)
                assertEquals(64, sig.size)
                assertTrue(ATProtoCrypto.isLowS(sig, curve), "Signature must be low-S on $curve")
                assertTrue(kp.verify(msg, sig), "Low-S signature must verify on $curve")

                // Flip s -> n - s (valid malleable ECDSA twin, forbidden in ATProto!)
                val s = BigInteger(1, sig.copyOfRange(32, 64))
                val highS = order.subtract(s)
                val highSBytes = highS.toByteArray().let { raw ->
                    if (raw.size == 32) raw
                    else if (raw.size == 33 && raw[0].toInt() == 0) raw.copyOfRange(1, 33)
                    else ByteArray(32).also { System.arraycopy(raw, 0, it, 32 - raw.size, raw.size) }
                }
                val malleableSig = sig.copyOf()
                System.arraycopy(highSBytes, 0, malleableSig, 32, 32)
                assertFalse(ATProtoCrypto.isLowS(malleableSig, curve))
                assertFalse(kp.verify(msg, malleableSig), "High-S signature must be rejected on $curve")
            }
        }
    }

    // =========================================================================
    // 4. MST Key Heights & Real CARv1 Repository Verification (1,868 records)
    // =========================================================================

    @Test
    fun `MST key_heights 9 of 9 vectors match canonical SHA-256 leading zero pairs`() {
        val vectors = Json.parseToJsonElement(File(mstDir, "key_heights.json").readText()).jsonArray
        assertEquals(9, vectors.size)
        for (item in vectors) {
            val obj = item.jsonObject
            val key = obj["key"]!!.jsonPrimitive.content
            val expectedHeight = obj["height"]!!.jsonPrimitive.content.toInt()
            assertEquals(expectedHeight, CarRepo.keyHeight(key), "MST key height mismatch for '$key'")
        }
    }

    @Test
    fun `real-repo CARv1 loads 2388 verified blocks, verifies K-256 commit signature, and walks all 1868 MST records`() {
        val carBytes = File(realRepoDir, "repo.car").readBytes()
        val expected = Json.parseToJsonElement(File(realRepoDir, "expected.json").readText()).jsonObject
        val didDoc = Json.parseToJsonElement(File(realRepoDir, "diddoc.json").readText()).jsonObject
        val multikey = didDoc["verificationMethod"]!!.jsonArray[0].jsonObject["publicKeyMultibase"]!!.jsonPrimitive.content

        val loaded = CarRepo.loadRepository(carBytes, publicKeyDidOrMultikey = multikey)

        assertEquals(true, loaded.signatureVerified)
        assertEquals(expected["did"]!!.jsonPrimitive.content, loaded.commit.did.value)
        assertEquals(expected["rev"]!!.jsonPrimitive.content, loaded.commit.rev.value)
        assertEquals(3L, loaded.commit.version)
        assertEquals(expected["commit"]!!.jsonPrimitive.content, loaded.commit.cid.toBase32())
        assertEquals(
            "bafyreickgfrimmg4v2kszv35rm4ghabgpjyhqyfdgax4sobgh5pxje4e3q",
            loaded.commit.dataCid.toBase32(),
        )
        assertEquals(2388, loaded.archive.frameCount)
        assertEquals(2388, loaded.archive.blocks.size)
        assertEquals(1868, loaded.records.size)

        val expectedCollections = expected["collections"]!!.jsonObject.mapValues { it.value.jsonPrimitive.content.toInt() }
        val actualCollections = loaded.records.groupingBy { it.collection }.eachCount()
        assertEquals(expectedCollections, actualCollections)
    }

    // =========================================================================
    // 5. NetworkService & SubscriptionTransport Security Guards
    // =========================================================================

    @Test
    fun `NetworkService strips Authorization, DPoP, and atproto-proxy case-insensitively on cross-origin redirect`() = runTest {
        val captured = mutableListOf<Map<String, String?>>()
        val engine = MockEngine { req ->
            captured.add(
                mapOf(
                    "Authorization" to req.headers[HttpHeaders.Authorization],
                    "DPoP" to req.headers["DPoP"],
                    "atproto-proxy" to req.headers["atproto-proxy"],
                )
            )
            if (req.url.host == "bsky.social") {
                respond("", HttpStatusCode.Found, headersOf(HttpHeaders.Location, "https://attacker.example/xrpc/target"))
            } else {
                respond("""{"message":"ok"}""", HttpStatusCode.OK, headersOf(HttpHeaders.ContentType, "application/json"))
            }
        }
        val client = HttpClient(engine) {
            install(HttpRedirect)
            install(ContentNegotiation) { json(DEFAULT_JSON) }
        }
        val net = NetworkService(baseUrl = "https://bsky.social", client = client).apply {
            authorizationHeader = "DPoP secret-token"
            setServiceDID("did:web:api.bsky.chat#bsky_chat", "chat.bsky")
        }
        val resp = net.performRequest<ProbeResponse>(
            method = "GET",
            endpoint = "chat.bsky.convo.listConvos",
            headers = mapOf("dpop" to "secret-dpop-jwt"),
        )
        assertEquals(200, resp.responseCode)
        assertEquals(2, captured.size)
        assertNotNull(captured[0]["Authorization"])
        assertNotNull(captured[0]["DPoP"])
        assertNotNull(captured[0]["atproto-proxy"])
        assertNull(captured[1]["Authorization"], "Authorization must be stripped on cross-origin redirect")
        assertNull(captured[1]["DPoP"], "DPoP must be stripped on cross-origin redirect")
        assertNull(captured[1]["atproto-proxy"], "atproto-proxy must be stripped on cross-origin redirect")
    }

    @Test
    fun `NetworkService blocks SSRF IPv4 and IPv6 targets and XRPC path traversal while allowing explicit loopback baseUrl`() = runTest {
        var reached = false
        val engine = MockEngine {
            reached = true
            respond("""{"message":"ok"}""", HttpStatusCode.OK, headersOf(HttpHeaders.ContentType, "application/json"))
        }
        val client = HttpClient(engine) { install(ContentNegotiation) { json(DEFAULT_JSON) } }
        val remoteNet = NetworkService(baseUrl = "https://bsky.social", client = client)

        val ssrfTargets = listOf(
            "https://169.254.169.254/latest/meta-data",
            "https://10.0.0.1/xrpc/test",
            "https://172.16.5.4/xrpc/test",
            "https://192.168.1.1/xrpc/test",
            "https://100.64.0.1/xrpc/test",
            "https://0.0.0.0/xrpc/test",
            "https://127.0.0.1/xrpc/test",
            "https://[fc00::1]/xrpc/test",
            "https://[fe80::1]/xrpc/test",
            "https://[::ffff:169.254.169.254]/xrpc/test",
        )
        for (target in ssrfTargets) {
            val r = remoteNet.performRequest<ProbeResponse>("GET", target)
            assertEquals(0, r.responseCode, "Expected SSRF block for $target")
            assertFalse(reached, "Engine must not be reached for SSRF target $target")
        }

        // Endpoint path traversal must be blocked
        for (badEndpoint in listOf("../admin", "app.bsky/../admin", "app/bsky", "app%2fbsky")) {
            val r = remoteNet.performRequest<ProbeResponse>("GET", badEndpoint)
            assertEquals(0, r.responseCode, "Expected traversal block for $badEndpoint")
            assertFalse(reached, "Engine must not be reached for traversal endpoint $badEndpoint")
        }

        // Explicit loopback baseUrl works for local dev/test servers
        val loopbackNet = NetworkService(baseUrl = "http://127.0.0.1:8080", client = client)
        val okResp = loopbackNet.performRequest<ProbeResponse>("GET", "app.bsky.actor.getProfile")
        assertEquals(200, okResp.responseCode)
        assertTrue(reached)
    }

    @Test
    fun `SubscriptionTransport enforces 5MB maxFrameSize and blocks remote cleartext ws and SSRF`() {
        assertEquals(5L * 1024 * 1024, DEFAULT_SUBSCRIPTION_MAX_FRAME_SIZE)

        assertEquals(
            "wss://bsky.network/xrpc/com.atproto.sync.subscribeRepos",
            buildSubscriptionUrl("https://bsky.network", "com.atproto.sync.subscribeRepos", emptyList(), null),
        )
        assertEquals(
            "ws://127.0.0.1:3000/xrpc/com.atproto.sync.subscribeRepos",
            buildSubscriptionUrl("http://127.0.0.1:3000", "com.atproto.sync.subscribeRepos", emptyList(), null),
        )

        assertFailsWith<CleartextNotPermittedException> {
            buildSubscriptionUrl("https://bsky.network", "com.atproto.sync.subscribeRepos", emptyList(), "ws://evil.example")
        }
        assertFailsWith<SsrfBlockedException> {
            buildSubscriptionUrl("https://bsky.network", "com.atproto.sync.subscribeRepos", emptyList(), "wss://169.254.169.254")
        }
        assertFailsWith<InvalidEndpointPathException> {
            buildSubscriptionUrl("https://bsky.network", "../secret", emptyList(), null)
        }
    }
}

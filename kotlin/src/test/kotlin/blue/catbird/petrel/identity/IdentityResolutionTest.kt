package blue.catbird.petrel.identity

import blue.catbird.petrel.core.crypto.ATProtoCrypto
import blue.catbird.petrel.core.crypto.ATProtoCurve
import blue.catbird.petrel.core.crypto.Base58Btc
import blue.catbird.petrel.core.types.DID
import blue.catbird.petrel.core.types.Handle
import io.ktor.client.HttpClient
import io.ktor.client.engine.mock.MockEngine
import io.ktor.client.engine.mock.MockRequestHandleScope
import io.ktor.client.engine.mock.respond
import io.ktor.client.request.HttpRequestData
import io.ktor.client.request.HttpResponseData
import io.ktor.http.HttpHeaders
import io.ktor.http.HttpStatusCode
import io.ktor.http.headersOf
import java.util.concurrent.atomic.AtomicInteger
import java.util.concurrent.atomic.AtomicLong
import kotlin.test.Test
import kotlin.test.assertEquals
import kotlin.test.assertFailsWith
import kotlin.test.assertFalse
import kotlin.test.assertIs
import kotlin.test.assertNull
import kotlin.test.assertTrue
import kotlinx.coroutines.CancellationException
import kotlinx.coroutines.CompletableDeferred
import kotlinx.coroutines.async
import kotlinx.coroutines.test.runTest

class IdentityResolutionTest {

    private fun mockHttpClient(
        handler: suspend MockRequestHandleScope.(HttpRequestData) -> HttpResponseData,
    ): HttpClient = HttpClient(MockEngine(handler)) {
        followRedirects = false
        expectSuccess = false
    }

    @Test
    fun `large HTTP error bodies preserve definitive and transient resolution results`() = runTest {
        var status = HttpStatusCode.NotFound
        val requests = AtomicInteger()
        val client = mockHttpClient {
            requests.incrementAndGet()
            respond("x".repeat(9 * 1024), status, headersOf(HttpHeaders.ContentType, "text/plain"))
        }
        val did = "did:plc:ewvi7nxzyoun6zhxrhs64oiz"
        val resolver = IdentityResolver(
            didResolver = DidResolver(httpClient = client, maxDocumentBytes = 8192),
            handleResolver = HandleResolver(httpClient = client, dnsResolver = { emptyList() }),
        )
        repeat(2) {
            assertFailsWith<IdentityException.HandleNotFound> { resolver.resolveHandle("missing.example.com") }
            assertFailsWith<IdentityException.DidNotFound> { resolver.resolveDid(did) }
        }
        assertEquals(2, requests.get(), "Definitive responses should be served from the negative cache")

        status = HttpStatusCode.Gone
        assertFailsWith<IdentityException.DidTombstoned> { resolver.resolveDid(did, forceRefresh = true) }
        status = HttpStatusCode.ServiceUnavailable
        val failure = assertFailsWith<IdentityException.UnexpectedStatus> {
            resolver.resolveHandle("retry.example.com")
        }
        assertEquals(503, failure.statusCode)
        status = HttpStatusCode.NotFound
        assertFailsWith<IdentityException.HandleNotFound> { resolver.resolveHandle("retry.example.com") }
    }

    @Test
    fun `malformed PLC identifiers fail before issuing a directory request`() = runTest {
        val resolver = DidResolver(httpClient = mockHttpClient { error("Unexpected network request") })
        for (suffix in listOf("abc", "a".repeat(23), "b".repeat(25), "0".repeat(24), "A".repeat(24))) {
            assertFailsWith<IdentityException.InvalidDidSyntax> { resolver.resolve("did:plc:$suffix") }
        }
    }

    @Test
    fun `bidirectional resolution succeeds when alsoKnownAs contains handle`() = runTest {
        val didDocJson = """
            {
                "@context": ["https://www.w3.org/ns/did/v1"],
                "id": "did:plc:alicex23aaaaaaaaaaaaaaaa",
                "alsoKnownAs": ["at://alice.bsky.social"],
                "service": [
                    {
                        "id": "#atproto_pds",
                        "type": "AtprotoPersonalDataServer",
                        "serviceEndpoint": "https://pds.example.com"
                    }
                ]
            }
        """.trimIndent()

        val client = mockHttpClient { req ->
            // Verify zero ambient credentials on every identity request
            assertNull(req.headers[HttpHeaders.Authorization])
            assertNull(req.headers["DPoP"])
            assertNull(req.headers[HttpHeaders.Cookie])
            assertNull(req.headers["atproto-proxy"])

            when {
                req.url.toString().contains("plc.directory/did:plc:alicex23aaaaaaaaaaaaaaaa") ->
                    respond(didDocJson, HttpStatusCode.OK, headersOf(HttpHeaders.ContentType, "application/json"))
                req.url.toString().contains("/.well-known/atproto-did") ->
                    respond("did:plc:alicex23aaaaaaaaaaaaaaaa\n", HttpStatusCode.OK, headersOf(HttpHeaders.ContentType, "text/plain; charset=utf-8"))
                else -> respond("", HttpStatusCode.NotFound)
            }
        }

        val resolver = IdentityResolver(
            didResolver = DidResolver(httpClient = client),
            handleResolver = HandleResolver(dnsResolver = { emptyList() }, httpClient = client),
        )

        val did = resolver.resolveHandle("Alice.Bsky.Social")
        assertEquals(DID.parse("did:plc:alicex23aaaaaaaaaaaaaaaa"), did)

        val (handle, pdsUrl) = resolver.resolveDidToHandleAndPdsUrl("did:plc:alicex23aaaaaaaaaaaaaaaa")
        assertEquals(Handle("alice.bsky.social"), handle)
        assertEquals("https://pds.example.com", pdsUrl)
    }

    @Test
    fun `bidirectional resolution fails when alsoKnownAs does not match handle and never caches hostile DID`() = runTest {
        val didDocJson = """
            {
                "@context": ["https://www.w3.org/ns/did/v1"],
                "id": "did:plc:alicex23aaaaaaaaaaaaaaaa",
                "alsoKnownAs": ["at://bob.bsky.social"],
                "service": [
                    {
                        "id": "#atproto_pds",
                        "type": "AtprotoPersonalDataServer",
                        "serviceEndpoint": "https://pds.example.com"
                    }
                ]
            }
        """.trimIndent()

        val handleHits = AtomicInteger(0)
        val client = mockHttpClient { req ->
            if (req.url.toString().contains("plc.directory/did:plc:alicex23aaaaaaaaaaaaaaaa")) {
                respond(didDocJson, HttpStatusCode.OK, headersOf(HttpHeaders.ContentType, "application/json"))
            } else {
                respond("", HttpStatusCode.NotFound)
            }
        }

        val resolver = IdentityResolver(
            didResolver = DidResolver(httpClient = client),
            handleResolver = HandleResolver(
                dnsResolver = {
                    handleHits.incrementAndGet()
                    listOf("did=did:plc:alicex23aaaaaaaaaaaaaaaa")
                },
                httpClient = client,
            ),
        )

        assertFailsWith<IdentityException.HandleNotClaimedByDid> {
            resolver.resolveHandle("alice.bsky.social")
        }
        // Second call MUST ALSO reject (handle candidate was evicted on mismatch!)
        assertFailsWith<IdentityException.HandleNotClaimedByDid> {
            resolver.resolveHandle("alice.bsky.social")
        }
        assertEquals(2, handleHits.get(), "Unverified handle->DID mapping must not stay cached")
    }

    @Test
    fun `PDS selection requires matching service id AND type AtprotoPersonalDataServer and blocks malformed first match`() = runTest {
        val docs = mapOf(
            "did:plc:validxaaaaaaaaaaaaaaaaaa" to """
                {"id":"did:plc:validxaaaaaaaaaaaaaaaaaa","alsoKnownAs":["at://user1.bsky.social"],"service":[{"id":"#atproto_pds","type":"AtprotoPersonalDataServer","serviceEndpoint":"https://pds1.example.com"}]}
            """.trimIndent(),
            "did:plc:valid2aaaaaaaaaaaaaaaaaa" to """
                {"id":"did:plc:valid2aaaaaaaaaaaaaaaaaa","alsoKnownAs":["at://user2.bsky.social"],"service":[{"id":"did:plc:valid2aaaaaaaaaaaaaaaaaa#atproto_pds","type":"AtprotoPersonalDataServer","serviceEndpoint":"https://pds2.example.com/"}]}
            """.trimIndent(),
            "did:plc:wrongtypeaaaaaaaaaaaaaaa" to """
                {"id":"did:plc:wrongtypeaaaaaaaaaaaaaaa","alsoKnownAs":["at://user3.bsky.social"],"service":[{"id":"#atproto_pds","type":"CustomServiceType","serviceEndpoint":"https://pds3.example.com"}]}
            """.trimIndent(),
            "did:plc:wrongidaaaaaaaaaaaaaaaaa" to """
                {"id":"did:plc:wrongidaaaaaaaaaaaaaaaaa","alsoKnownAs":["at://user4.bsky.social"],"service":[{"id":"#custom_id","type":"AtprotoPersonalDataServer","serviceEndpoint":"https://pds4.example.com"}]}
            """.trimIndent(),
            "did:plc:multipleaaaaaaaaaaaaaaaa" to """
                {"id":"did:plc:multipleaaaaaaaaaaaaaaaa","alsoKnownAs":["at://user5.bsky.social"],"service":[{"id":"#atproto_pds","type":"AtprotoPersonalDataServer","serviceEndpoint":"https://pds5a.example.com"},{"id":"did:plc:multipleaaaaaaaaaaaaaaaa#atproto_pds","type":"AtprotoPersonalDataServer","serviceEndpoint":"https://pds5b.example.com"}]}
            """.trimIndent(),
            "did:plc:malformedfirstaaaaaaaaaa" to """
                {"id":"did:plc:malformedfirstaaaaaaaaaa","alsoKnownAs":[null,"at://did:plc:other","at://example.com"],"service":[{"id":"#atproto_pds","type":"AtprotoPersonalDataServer","serviceEndpoint":{}},{"id":"did:plc:malformedfirstaaaaaaaaaa#atproto_pds","type":"AtprotoPersonalDataServer","serviceEndpoint":"https://pds.example.com"}]}
            """.trimIndent(),
        )

        val client = mockHttpClient { req ->
            val did = req.url.encodedPath.removePrefix("/")
            val doc = docs[did]
            if (doc != null) {
                respond(doc, HttpStatusCode.OK, headersOf(HttpHeaders.ContentType, "application/json"))
            } else {
                respond("", HttpStatusCode.NotFound)
            }
        }
        val resolver = IdentityResolver(
            didResolver = DidResolver(httpClient = client),
            handleResolver = HandleResolver(dnsResolver = { emptyList() }, httpClient = client),
        )

        assertEquals("https://pds1.example.com", resolver.resolveDidToPdsUrl("did:plc:validxaaaaaaaaaaaaaaaaaa"))
        assertEquals("https://pds2.example.com", resolver.resolveDidToPdsUrl("did:plc:valid2aaaaaaaaaaaaaaaaaa"))
        assertFailsWith<IdentityException.MissingService> { resolver.resolveDidToPdsUrl("did:plc:wrongtypeaaaaaaaaaaaaaaa") }
        assertFailsWith<IdentityException.MissingService> { resolver.resolveDidToPdsUrl("did:plc:wrongidaaaaaaaaaaaaaaaaa") }
        assertEquals("https://pds5a.example.com", resolver.resolveDidToPdsUrl("did:plc:multipleaaaaaaaaaaaaaaaa"))
        assertFailsWith<IdentityException.InvalidServiceEndpoint> { resolver.resolveDidToPdsUrl("did:plc:malformedfirstaaaaaaaaaa") }
    }

    @Test
    fun `reverse DID to handle degrades to handle-invalid on mismatch or unresolvable without blocking PDS`() = runTest {
        val attackerDoc = """
            {"id":"did:plc:attackerx23aaaaaaaaaaaaa","alsoKnownAs":["at://attacker.bsky.social"],"service":[{"id":"#atproto_pds","type":"AtprotoPersonalDataServer","serviceEndpoint":"https://pds.example.com"}]}
        """.trimIndent()
        val unresolvableDoc = """
            {"id":"did:plc:unresolvablex23aaaaaaaaa","alsoKnownAs":["at://missing.bsky.social"],"service":[{"id":"#atproto_pds","type":"AtprotoPersonalDataServer","serviceEndpoint":"https://pds2.example.com"}]}
        """.trimIndent()
        val bareAliasDoc = """
            {"id":"did:plc:alicex23aaaaaaaaaaaaaaaa","alsoKnownAs":["example.com","https://example.com/user","at://invalid..handle","at://alice.example.com"],"service":[{"id":"#atproto_pds","type":"AtprotoPersonalDataServer","serviceEndpoint":"https://pds3.example.com"}]}
        """.trimIndent()

        var routesEnabled = true
        val networkCalls = AtomicInteger(0)

        val client = mockHttpClient { req ->
            check(routesEnabled) { "Unexpected network request after cache populated: ${req.url}" }
            networkCalls.incrementAndGet()
            val url = req.url.toString()
            when {
                url.endsWith("/did:plc:attackerx23aaaaaaaaaaaaa") ->
                    respond(attackerDoc, HttpStatusCode.OK, headersOf(HttpHeaders.ContentType, "application/json"))
                url.endsWith("/did:plc:unresolvablex23aaaaaaaaa") ->
                    respond(unresolvableDoc, HttpStatusCode.OK, headersOf(HttpHeaders.ContentType, "application/json"))
                url.endsWith("/did:plc:alicex23aaaaaaaaaaaaaaaa") ->
                    respond(bareAliasDoc, HttpStatusCode.OK, headersOf(HttpHeaders.ContentType, "application/json"))
                else -> respond("", HttpStatusCode.NotFound)
            }
        }

        val resolver = IdentityResolver(
            didResolver = DidResolver(httpClient = client),
            handleResolver = HandleResolver(
                dnsResolver = { fqdn ->
                    check(routesEnabled) { "Unexpected DNS lookup after cache populated: $fqdn" }
                    when (fqdn) {
                        "_atproto.attacker.bsky.social" -> listOf("did=did:plc:victim456aaaaaaaaaaaaaaa")
                        "_atproto.alice.example.com" -> listOf("did=did:plc:alicex23aaaaaaaaaaaaaaaa")
                        else -> emptyList()
                    }
                },
                httpClient = client,
            ),
        )

        // 1. Definitive mismatch -> handle.invalid, PDS preserved, and cached on second call
        val (h1, pds1) = resolver.resolveDidToHandleAndPdsUrl("did:plc:attackerx23aaaaaaaaaaaaa")
        assertEquals(IdentityResolver.INVALID_HANDLE, h1)
        assertEquals("https://pds.example.com", pds1)

        // 2. Unresolvable handle -> handle.invalid, PDS preserved
        val (h2, pds2) = resolver.resolveDidToHandleAndPdsUrl("did:plc:unresolvablex23aaaaaaaaa")
        assertEquals(IdentityResolver.INVALID_HANDLE, h2)
        assertEquals("https://pds2.example.com", pds2)

        // 3. Skips bare hostnames / https:// / malformed handles and verifies first valid at:// handle
        val (h3, pds3) = resolver.resolveDidToHandleAndPdsUrl("did:plc:alicex23aaaaaaaaaaaaaaaa")
        assertEquals(Handle("alice.example.com"), h3)
        assertEquals("https://pds3.example.com", pds3)

        // Wipe routes: definitive mismatch & verified results are served from cache!
        routesEnabled = false
        val (cachedH1, cachedPds1) = resolver.resolveDidToHandleAndPdsUrl("did:plc:attackerx23aaaaaaaaaaaaa")
        assertEquals(IdentityResolver.INVALID_HANDLE, cachedH1)
        assertEquals("https://pds.example.com", cachedPds1)
    }

    @Test
    fun `transient reverse failure is not cached as definitive and recovers on retry`() = runTest {
        val doc = """
            {"id":"did:plc:transientx23aaaaaaaaaaaa","alsoKnownAs":["at://transient.bsky.social"],"service":[{"id":"#atproto_pds","type":"AtprotoPersonalDataServer","serviceEndpoint":"https://pds.example.com"}]}
        """.trimIndent()

        var failHandle500 = true
        var routesAlive = true

        val client = mockHttpClient { req ->
            check(routesAlive) { "Should be served from cache" }
            val url = req.url.toString()
            when {
                url.endsWith("/did:plc:transientx23aaaaaaaaaaaa") ->
                    respond(doc, HttpStatusCode.OK, headersOf(HttpHeaders.ContentType, "application/json"))
                url.contains("com.atproto.identity.resolveHandle") -> {
                    if (failHandle500) {
                        respond("Internal Error", HttpStatusCode.InternalServerError)
                    } else {
                        respond("""{"did":"did:plc:transientx23aaaaaaaaaaaa"}""", HttpStatusCode.OK, headersOf(HttpHeaders.ContentType, "application/json"))
                    }
                }
                else -> respond("", HttpStatusCode.NotFound)
            }
        }

        val resolver = IdentityResolver(
            didResolver = DidResolver(httpClient = client),
            handleResolver = HandleResolver(
                dnsResolver = { emptyList() },
                httpClient = client,
                xrpcServiceUrl = "https://bsky.social",
                xrpcFallbackToDirect = false,
            ),
        )

        val (firstH, firstPds) = resolver.resolveDidToHandleAndPdsUrl("did:plc:transientx23aaaaaaaaaaaa")
        assertEquals(IdentityResolver.INVALID_HANDLE, firstH)
        assertEquals("https://pds.example.com", firstPds)

        // Recover XRPC endpoint
        failHandle500 = false
        val (secondH, secondPds) = resolver.resolveDidToHandleAndPdsUrl("did:plc:transientx23aaaaaaaaaaaa")
        assertEquals(Handle("transient.bsky.social"), secondH)
        assertEquals("https://pds.example.com", secondPds)

        // Third call served entirely from cache
        routesAlive = false
        val (thirdH, thirdPds) = resolver.resolveDidToHandleAndPdsUrl("did:plc:transientx23aaaaaaaaaaaa")
        assertEquals(Handle("transient.bsky.social"), thirdH)
        assertEquals("https://pds.example.com", thirdPds)
    }

    @Test
    fun `coroutine cancellation propagates and is never converted to handle-invalid`() = runTest {
        val gate = CompletableDeferred<Unit>()
        val doc = """
            {"id":"did:plc:cancelx23aaaaaaaaaaaaaaa","alsoKnownAs":["at://slow.bsky.social"],"service":[{"id":"#atproto_pds","type":"AtprotoPersonalDataServer","serviceEndpoint":"https://pds.example.com"}]}
        """.trimIndent()
        val client = mockHttpClient { req ->
            if (req.url.toString().endsWith("/did:plc:cancelx23aaaaaaaaaaaaaaa")) {
                respond(doc, HttpStatusCode.OK, headersOf(HttpHeaders.ContentType, "application/json"))
            } else {
                respond("", HttpStatusCode.NotFound)
            }
        }
        val resolver = IdentityResolver(
            didResolver = DidResolver(httpClient = client),
            handleResolver = HandleResolver(
                dnsResolver = {
                    gate.complete(Unit)
                    CompletableDeferred<List<String>>().await()
                },
                httpClient = client,
            ),
        )

        val deferred = async {
            resolver.resolveDidToHandleAndPdsUrl("did:plc:cancelx23aaaaaaaaaaaaaaa")
        }
        gate.await()
        deferred.cancel()
        assertFailsWith<CancellationException> {
            deferred.await()
        }
    }

    @Test
    fun `did-web rejects path colons, non-localhost ports, IP literals, and reserved TLDs before any request`() = runTest {
        val requests = AtomicInteger(0)
        val client = mockHttpClient {
            requests.incrementAndGet()
            respond("{}", HttpStatusCode.OK)
        }
        val resolver = IdentityResolver(
            didResolver = DidResolver(httpClient = client, allowDevelopmentHosts = false),
            handleResolver = HandleResolver(dnsResolver = { emptyList() }, httpClient = client),
        )

        // Path-based did:web specifically throws UnsupportedDidWebPath
        assertFailsWith<IdentityException.UnsupportedDidWebPath> {
            resolver.resolveDidToPdsUrl("did:web:example.com:users:alice")
        }

        val invalidDidWebs = listOf(
            "did:web:example.com%2F..%2Fx",
            "did:web:example.com:path%2Ftraversal",
            "did:web:example.com:..:x",
            "did:web:example.com:.",
            "did:web:example.com:port%3Aabc",
            "did:web:example.com:path?evil",
            "did:web:example.com:path#evil",
            "did:web:example.com:path evil",
            "did:web:example.com:path\uD83D\uDE00",
            "did:web:example.com:path%3Fevil",
            "did:web:example.com%3A8443",
            "did:web:A.example.com",
            "did:web:127.0.0.1",
            "did:web:some.local",
            "did:web:x.test",
            "did:web:localhost%3a2583",
            "did:web:example.com\n",
        )

        for (bad in invalidDidWebs) {
            assertFailsWith<IdentityException>("Expected rejection for $bad") {
                resolver.resolveDidToPdsUrl(bad)
            }
        }
        assertEquals(0, requests.get(), "Rejected did:web must never trigger an HTTP request")

        // Development mode accepts localhost%3a2583 and .test, rejecting invalid port 0 / 65536 / leading 0
        val devWeb = DidWebIdentifier.parse("did:web:localhost%3a2583", allowDevelopmentHosts = true)
        assertEquals("http://localhost:2583/.well-known/did.json", devWeb.documentUrl())
        assertTrue(DidWebIdentifier.isValid("did:web:x.test", allowDevelopmentHosts = true))
        for (badPort in listOf("did:web:localhost%3A0", "did:web:localhost%3A65536", "did:web:localhost%3A000001")) {
            assertFailsWith<IdentityException.InvalidDidWeb> {
                DidWebIdentifier.parse(badPort, allowDevelopmentHosts = true)
            }
        }
    }

    @Test
    fun `HandleResolver enforces 8KB response cap, SSRF guard, redirect refusal, DNS conflict policy, and DoH`() = runTest {
        // 1. >8KB response at /.well-known/atproto-did is rejected
        val oversizedBody = "did:plc:ewvi7nxzyoun6zhxrhs64oiz" + " ".repeat(9000)
        val oversizeClient = mockHttpClient {
            respond(oversizedBody, HttpStatusCode.OK, headersOf(HttpHeaders.ContentType, "text/plain"))
        }
        val oversizeResolver = HandleResolver(
            dnsResolver = { emptyList() },
            httpClient = oversizeClient,
            directOrder = DirectLookupOrder.HTTP_FIRST,
        )
        assertFailsWith<IdentityException.ResponseTooLarge> {
            oversizeResolver.resolve("alice.example.com")
        }

        // 2. 302 Redirect at /.well-known/atproto-did is refused
        val redirectClient = mockHttpClient {
            respond("", HttpStatusCode.Found, headersOf(HttpHeaders.Location, "https://evil.example/.well-known/atproto-did"))
        }
        val redirectResolver = HandleResolver(
            dnsResolver = { emptyList() },
            httpClient = redirectClient,
            directOrder = DirectLookupOrder.HTTP_FIRST,
        )
        assertFailsWith<IdentityException.RedirectBlocked> {
            redirectResolver.resolve("alice.example.com")
        }

        // 3. Reserved TLDs (.local, .localhost, .onion, .internal) rejected before DNS/HTTP
        val untouchedDnsCalls = AtomicInteger(0)
        val reservedResolver = HandleResolver(
            dnsResolver = {
                untouchedDnsCalls.incrementAndGet()
                emptyList()
            },
            httpClient = redirectClient,
        )
        for (reserved in listOf("alice.local", "alice.onion", "alice.internal", "alice.localhost")) {
            assertFailsWith<IdentityException.ReservedHandleTld> {
                reservedResolver.resolve(reserved)
            }
        }
        assertEquals(0, untouchedDnsCalls.get())

        // 4. DNS vs HTTPS conflict policy (PREFER_DNS vs REJECT) + multi-chunk TXT unquoting
        val conflictHttpClient = mockHttpClient {
            respond("did:plc:bbbbbbbbbbbbbbbbbbbbbbbb", HttpStatusCode.OK, headersOf(HttpHeaders.ContentType, "text/plain"))
        }
        val preferDns = HandleResolver(
            dnsResolver = { listOf("\"v=spf1 -all\"", "\"did=did:plc:aaaaaaaaaaaa\" \"aaaaaaaaaaaa\"", "did=not-a-did") },
            httpClient = conflictHttpClient,
            directOrder = DirectLookupOrder.HTTP_FIRST,
            conflictPolicy = HandleConflictPolicy.PREFER_DNS,
        )
        assertEquals(DID.parse("did:plc:aaaaaaaaaaaaaaaaaaaaaaaa"), preferDns.resolve("alice.example.com"))

        val rejectConflict = HandleResolver(
            dnsResolver = { listOf("did=did:plc:aaaaaaaaaaaaaaaaaaaaaaaa") },
            httpClient = conflictHttpClient,
            directOrder = DirectLookupOrder.HTTP_FIRST,
            conflictPolicy = HandleConflictPolicy.REJECT,
        )
        assertFailsWith<IdentityException.HandleAmbiguous> {
            rejectConflict.resolve("alice.example.com")
        }

        // 5. DoH RFC 8484 JSON TXT resolver
        val dohClient = mockHttpClient { req ->
            assertEquals("application/dns-json", req.headers[HttpHeaders.Accept])
            respond(
                """{"Status":0,"Answer":[{"name":"_atproto.alice.example.com","type":16,"TTL":300,"data":"\"did=did:plc:ewvi7nxzyoun6zhxrhs64oiz\""}]}""",
                HttpStatusCode.OK,
                headersOf(HttpHeaders.ContentType, "application/dns-json"),
            )
        }
        val doh = DohDnsTxtResolver(httpClient = dohClient)
        assertEquals(listOf("did=did:plc:ewvi7nxzyoun6zhxrhs64oiz"), doh.lookupTxt("_atproto.alice.example.com"))
    }

    @Test
    fun `DidDocument extracts P-256 and K-256 #atproto keys from Multikey and legacy multibase and enforces controller`() {
        val p256Kp = ATProtoCrypto.keyPairFromPrivateBytes(ATProtoCurve.P256, ByteArray(32) { (it + 1).toByte() })
        val k256Kp = ATProtoCrypto.keyPairFromPrivateBytes(ATProtoCurve.K256, ByteArray(32) { (it + 2).toByte() })

        // Multikey + controller filtering (skips foreign controller & invalid point)
        val docMultikey = DidDocument.parseJson(
            """
            {
                "id": "did:plc:ewvi7nxzyoun6zhxrhs64oiz",
                "verificationMethod": [
                    {"id": "#atproto", "type": "Multikey", "controller": "did:plc:foreigncontroller12345678", "publicKeyMultibase": "${p256Kp.toMultikey()}"},
                    {"id": "#atproto", "type": "Multikey", "controller": "did:plc:ewvi7nxzyoun6zhxrhs64oiz", "publicKeyMultibase": "z1111"},
                    {"id": "did:plc:ewvi7nxzyoun6zhxrhs64oiz#atproto", "type": "Multikey", "controller": "did:plc:ewvi7nxzyoun6zhxrhs64oiz", "publicKeyMultibase": "${p256Kp.toMultikey()}"}
                ]
            }
            """.trimIndent()
        )
        assertEquals(p256Kp.publicKey, docMultikey.atprotoSigningKey())
        assertEquals(p256Kp.toDidKey(), docMultikey.atprotoSigningDidKey())
        assertEquals(
            p256Kp.publicKey,
            docMultikey.serviceAuthSigningKey("did:plc:ewvi7nxzyoun6zhxrhs64oiz", "#atproto"),
        )
        // Foreign DID prefix in keyId must fail
        assertFailsWith<IdentityException.MissingVerificationMethod> {
            docMultikey.serviceAuthSigningKey("did:plc:ewvi7nxzyoun6zhxrhs64oiz", "did:plc:other#atproto")
        }

        // Legacy EcdsaSecp256k1VerificationKey2019 (raw 33-byte SEC1 base58btc without multicodec)
        val legacyK256Mb = "z" + Base58Btc.encode(k256Kp.publicKey.compressedBytes)
        val docLegacy = DidDocument.parseJson(
            """
            {
                "id": "did:plc:z72i7hdynmk6r22z27h6tvur",
                "verificationMethod": [
                    {
                        "id": "#atproto",
                        "type": "EcdsaSecp256k1VerificationKey2019",
                        "controller": "did:plc:z72i7hdynmk6r22z27h6tvur",
                        "publicKeyMultibase": "$legacyK256Mb"
                    }
                ]
            }
            """.trimIndent()
        )
        assertEquals(k256Kp.publicKey, docLegacy.atprotoSigningKey())
        assertEquals(k256Kp.toDidKey(), docLegacy.atprotoSigningDidKey())
    }

    @Test
    fun `DidResolver handles 410 tombstoned, 404 not found, DocumentIdMismatch, and BoundedTtlIdentityCache eviction`() = runTest {
        val now = AtomicLong(1_000L)
        val fetchCount = AtomicInteger(0)

        val client = mockHttpClient { req ->
            fetchCount.incrementAndGet()
            val path = req.url.encodedPath
            when {
                path.endsWith("/did:plc:gonex234aaaaaaaaaaaaaaaa") -> respond("", HttpStatusCode.Gone)
                path.endsWith("/did:plc:missingxaaaaaaaaaaaaaaaa") -> respond("", HttpStatusCode.NotFound)
                path.endsWith("/did:plc:mismatchaaaaaaaaaaaaaaaa") -> respond(
                    """{"id":"did:plc:impostoraaaaaaaaaaaaaaaa"}""",
                    HttpStatusCode.OK,
                    headersOf(HttpHeaders.ContentType, "application/json"),
                )
                else -> {
                    val did = path.removePrefix("/")
                    respond(
                        """{"id":"$did","alsoKnownAs":["at://u.bsky.social"]}""",
                        HttpStatusCode.OK,
                        headersOf(HttpHeaders.ContentType, "application/json"),
                    )
                }
            }
        }

        val cache = BoundedTtlIdentityCache(
            IdentityCachePolicy(
                maxEntries = 2,
                positiveTtlMillis = 5_000L,
                staleMaxAgeMillis = 10_000L,
                negativeTtlMillis = 2_000L,
            )
        )
        val resolver = IdentityResolver(
            didResolver = DidResolver(httpClient = client),
            handleResolver = HandleResolver(dnsResolver = { emptyList() }, httpClient = client),
            cache = cache,
            clockMillis = now::get,
        )

        assertFailsWith<IdentityException.DidTombstoned> { resolver.resolveDid("did:plc:gonex234aaaaaaaaaaaaaaaa") }
        assertFailsWith<IdentityException.DidNotFound> { resolver.resolveDid("did:plc:missingxaaaaaaaaaaaaaaaa") }
        assertFailsWith<IdentityException.DocumentIdMismatch> { resolver.resolveDid("did:plc:mismatchaaaaaaaaaaaaaaaa") }

        // Bounded LRU cache (maxEntries = 2): inserting 3 DIDs evicts the least-recently-used first DID
        fetchCount.set(0)
        resolver.resolveDid("did:plc:entryoneaaaaaaaaaaaaaaaa")
        resolver.resolveDid("did:plc:entrytwoaaaaaaaaaaaaaaaa")
        assertEquals(2, fetchCount.get())
        // Touch entryone so entrytwo becomes eldest
        resolver.resolveDid("did:plc:entryoneaaaaaaaaaaaaaaaa")
        assertEquals(2, fetchCount.get())
        // Insert entrythree -> evicts entrytwo
        resolver.resolveDid("did:plc:entrythreeaaaaaaaaaaaaaa")
        assertEquals(3, fetchCount.get())
        // entryone still cached
        resolver.resolveDid("did:plc:entryoneaaaaaaaaaaaaaaaa")
        assertEquals(3, fetchCount.get())
        // entrytwo was evicted -> refetches
        resolver.resolveDid("did:plc:entrytwoaaaaaaaaaaaaaaaa")
        assertEquals(4, fetchCount.get())

        // Advance clock past positiveTtlMillis -> refetches
        now.addAndGet(6_000L)
        resolver.resolveDid("did:plc:entrytwoaaaaaaaaaaaaaaaa")
        assertEquals(5, fetchCount.get())
    }
}

package blue.catbird.petrel.auth.space

import blue.catbird.petrel.auth.AccountStatus
import blue.catbird.petrel.auth.AccountStatusException
import blue.catbird.petrel.auth.service.ServiceAuthRequestException
import blue.catbird.petrel.auth.service.ServiceJwt
import blue.catbird.petrel.auth.service.getServiceAuthToken
import blue.catbird.petrel.auth.service.serviceProxy
import blue.catbird.petrel.auth.service.setServiceProxy
import blue.catbird.petrel.client.ATProtoClient
import blue.catbird.petrel.core.cbor.AtprotoDataValue
import blue.catbird.petrel.core.cbor.CidV1
import blue.catbird.petrel.core.cbor.DagCbor
import blue.catbird.petrel.core.crypto.ATProtoCrypto
import blue.catbird.petrel.core.crypto.ATProtoCurve
import blue.catbird.petrel.core.types.ATProtocolURI
import blue.catbird.petrel.core.types.CID
import blue.catbird.petrel.core.types.DID
import blue.catbird.petrel.core.types.SpaceRef
import blue.catbird.petrel.core.types.TID
import blue.catbird.petrel.network.NetworkService
import io.ktor.client.HttpClient
import io.ktor.client.engine.mock.MockEngine
import io.ktor.client.engine.mock.respond
import io.ktor.http.HttpHeaders
import io.ktor.http.HttpMethod
import io.ktor.http.HttpStatusCode
import io.ktor.http.headersOf
import java.util.concurrent.atomic.AtomicInteger
import kotlin.test.Test
import kotlin.test.assertEquals
import kotlin.test.assertFailsWith
import kotlin.test.assertFalse
import kotlin.test.assertNotEquals
import kotlin.test.assertTrue
import kotlinx.coroutines.CompletableDeferred
import kotlinx.coroutines.async
import kotlinx.coroutines.awaitAll
import kotlinx.coroutines.test.runTest
import kotlinx.serialization.json.Json
import kotlinx.serialization.json.JsonObject
import kotlinx.serialization.json.jsonObject
import kotlinx.serialization.json.jsonPrimitive

class SpaceCredentialManagerTest {
    private val spaceHostDid = DID.parse("did:web:spaces.catbird.blue")
    private val authorDid = DID.parse("did:plc:ewvi7nxzyoun6zhxrhs64oiz")
    private val spaceRef = SpaceRef.parse("at:space/did:web:spaces.catbird.blue/org.atgrp.meta/self")
    private val now = 1_800_000_000L

    @Test
    fun `single-flight coalescing refresh deadline and generation-safe invalidation`() = runTest {
        val hostKey = ATProtoCrypto.generateKeyPair(ATProtoCurve.P256)
        val exchangeCount = AtomicInteger(0)
        val gate = CompletableDeferred<Unit>()

        val exchanger = object : SpaceCredentialExchanger {
            override suspend fun exchange(
                space: SpaceRef,
                proofKey: ATProtoCrypto.KeyPair,
                nowSecs: Long,
            ): SpaceCredential {
                val n = exchangeCount.incrementAndGet()
                if (n == 1) gate.await()
                val jwt = SpaceTokens.mintCredentialToken(
                    signingKey = hostKey,
                    iss = spaceHostDid,
                    sub = space,
                    cnfKid = proofKey.toDidKey(),
                    iat = nowSecs,
                    exp = nowSecs + 600L,
                    jti = "cred-$n",
                )
                return SpaceCredential.fromIssuedJwt(jwt, proofKey, space, nowSecs = nowSecs)
            }
        }

        val manager = SpaceCredentialManager(exchanger = exchanger, clockEpochSeconds = { now })

        // Concurrent requests coalesce to one exchange
        val d1 = async { manager.credential(spaceRef, nowSecs = now) }
        val d2 = async { manager.credential(spaceRef, nowSecs = now) }
        gate.complete(Unit)
        val (c1, c2) = awaitAll(d1, d2)
        assertEquals(1, exchangeCount.get())
        assertEquals(c1.jti, c2.jti)
        assertFalse(c1.toString().contains(c1.jwt), "SpaceCredential.toString must redact jwt")

        // Refresh deadline triggers at midpoint (issued + 300)
        assertFalse(c1.needsRefresh(now + 299L))
        assertTrue(c1.needsRefresh(now + 300L))
        val c3 = manager.credential(spaceRef, nowSecs = now + 300L)
        assertEquals(2, exchangeCount.get())
        assertNotEquals(c1.jti, c3.jti)

        // Invalidation during in-flight exchange fails closed without caching stale credential
        val gate2 = CompletableDeferred<Unit>()
        val started = CompletableDeferred<Unit>()
        val slowExchanger = object : SpaceCredentialExchanger {
            override suspend fun exchange(
                space: SpaceRef,
                proofKey: ATProtoCrypto.KeyPair,
                nowSecs: Long,
            ): SpaceCredential {
                started.complete(Unit)
                gate2.await()
                val jwt = SpaceTokens.mintCredentialToken(
                    signingKey = hostKey,
                    iss = spaceHostDid,
                    sub = space,
                    cnfKid = proofKey.toDidKey(),
                    iat = nowSecs,
                    exp = nowSecs + 600L,
                )
                return SpaceCredential.fromIssuedJwt(jwt, proofKey, space, nowSecs = nowSecs)
            }
        }
        val manager2 = SpaceCredentialManager(exchanger = slowExchanger, clockEpochSeconds = { now })
        val pending = async { runCatching { manager2.credential(spaceRef, nowSecs = now) } }
        started.await()
        manager2.invalidate(spaceRef)
        gate2.complete(Unit)
        val ex = pending.await().exceptionOrNull()
        assertTrue(ex is SpaceException.InvalidationDuringExchange, "Expected InvalidationDuringExchange, got $ex")
    }

    @Test
    fun `credential revoked retry and authorizeSpaceSync error classification including RepoDeactivated and RepoTakendown`() = runTest {
        val hostKey = ATProtoCrypto.generateKeyPair(ATProtoCurve.P256)
        val authorKemKey1 = ATProtoCrypto.generateKeyPair(ATProtoCurve.P256)
        val authorKemKey2 = ATProtoCrypto.generateKeyPair(ATProtoCurve.P256)
        val authorKemVersion = AtomicInteger(1)
        val authorizeCalls = AtomicInteger(0)
        val signedReadCalls = AtomicInteger(0)

        val recordValue = AtprotoDataValue.Map(
            linkedMapOf(
                "\$type" to AtprotoDataValue.Text("org.atgrp.about"),
                "displayName" to AtprotoDataValue.Text("Test Group"),
            ),
        )
        val recordCbor = DagCbor.encode(recordValue)
        val recordCid = CidV1.forDagCbor(recordCbor)
        val rev = TID.parse("3l2aaaaaaaaac")
        val archiveBytes = SpaceStar.writeStarRepo(
            space = spaceRef,
            repo = authorDid,
            rev = rev,
            records = listOf("org.atgrp.about/self" to recordValue),
        )
        val archiveMeta = SpaceStar.readStarMetadata(archiveBytes)

        val mockHttp = HttpClient(MockEngine { req ->
            val urlStr = req.url.toString()
            when {
                urlStr == "https://spaces.catbird.blue/.well-known/did.json" -> {
                    val doc = """{
                        "id":"${spaceHostDid.value}",
                        "verificationMethod":[{"id":"${spaceHostDid.value}#atproto","type":"Multikey","controller":"${spaceHostDid.value}","publicKeyMultibase":"${hostKey.toMultikey()}"}],
                        "service":[{"id":"#atproto_pds","type":"AtprotoPersonalDataServer","serviceEndpoint":"https://spaces.catbird.blue"}]
                    }"""
                    respond(doc, HttpStatusCode.OK, headersOf(HttpHeaders.ContentType, "application/json"))
                }
                urlStr == "https://plc.directory/${authorDid.value}" -> {
                    val activeKem = if (authorKemVersion.get() == 1) authorKemKey1 else authorKemKey2
                    val doc = """{
                        "id":"${authorDid.value}",
                        "verificationMethod":[
                            {"id":"${authorDid.value}#atproto_kem","type":"Multikey","controller":"${authorDid.value}","publicKeyMultibase":"${activeKem.toMultikey()}"}
                        ],
                        "service":[{"id":"#atproto_pds","type":"AtprotoPersonalDataServer","serviceEndpoint":"https://writer-pds.catbird.blue"}]
                    }"""
                    respond(doc, HttpStatusCode.OK, headersOf(HttpHeaders.ContentType, "application/json"))
                }
                req.url.encodedPath == "/xrpc/com.atproto.space.authorizeSpaceSync" -> {
                    assertEquals("spaces.catbird.blue", req.url.host)
                    val n = authorizeCalls.incrementAndGet()
                    val bodyText = (req.body as io.ktor.http.content.TextContent).text
                    val bodyObj = Json.parseToJsonElement(bodyText).jsonObject
                    val credKey = bodyObj.getValue("credentialKey").jsonPrimitive.content
                    val jwt = SpaceTokens.mintCredentialToken(
                        signingKey = hostKey,
                        iss = spaceHostDid,
                        sub = spaceRef,
                        cnfKid = credKey,
                        iat = now,
                        exp = now + 600L,
                        jti = "host-cred-$n",
                    )
                    respond(
                        """{"credential":"$jwt","spaceRev":"${rev.value}"}""",
                        HttpStatusCode.OK,
                        headersOf(HttpHeaders.ContentType, "application/json"),
                    )
                }
                req.url.encodedPath == "/xrpc/com.atproto.space.getRepo" -> {
                    // Must target the writer's PDS, bind Atproto-Space-Audience=repoDid, use `repo=` param,
                    // and send Accept: application/vnd.dasl.star.
                    assertEquals("writer-pds.catbird.blue", req.url.host)
                    assertEquals(spaceRef.value, req.url.parameters["space"])
                    assertEquals(authorDid.value, req.url.parameters["repo"])
                    assertEquals(null, req.url.parameters["did"])
                    assertEquals("application/vnd.dasl.star", req.headers[HttpHeaders.Accept])
                    assertEquals(authorDid.value, req.headers[SpaceHttpSignature.AUDIENCE_HEADER])

                    val call = signedReadCalls.incrementAndGet()
                    if (call == 1) {
                        // First call returns 401 CredentialRevoked -> triggers automatic eviction + re-exchange!
                        return@MockEngine respond(
                            """{"error":"CredentialRevoked","message":"credential was revoked"}""",
                            HttpStatusCode.Unauthorized,
                            headersOf(HttpHeaders.ContentType, "application/json"),
                        )
                    }
                    // Simulate KEM key rotation: host signs with authorKemKey2 while client cached authorKemKey1
                    val acceptSig = req.headers["Accept-Signature"]!!
                    val parsedAccept = SpaceMacHeader.parseAcceptSignatureForProfile(acceptSig, SpaceMacProfile.Commit)
                    val secret = SpaceMac.decapsulate(authorKemKey2.privateKeyBytes, parsedAccept.keyId)
                    // Flip resolver to key 2 after client sees MacMismatch and forces refresh
                    authorKemVersion.set(2)
                    val macHeaders = parsedAccept.signCommit(secret, spaceRef, authorDid, rev, archiveMeta.data)
                    respond(
                        content = archiveBytes,
                        status = HttpStatusCode.OK,
                        headers = headersOf(
                            HttpHeaders.ContentType to listOf("application/vnd.dasl.star"),
                            SpaceMacProfile.Commit.responseHeaderName to listOf(macHeaders.coveredHeader),
                            "Signature-Input" to listOf(macHeaders.signatureInput),
                            "Signature" to listOf(macHeaders.signature),
                        ),
                    )
                }
                req.url.encodedPath == "/xrpc/com.atproto.space.getRecord" -> {
                    assertEquals("writer-pds.catbird.blue", req.url.host)
                    assertEquals(authorDid.value, req.headers[SpaceHttpSignature.AUDIENCE_HEADER])
                    assertEquals(authorDid.value, req.url.parameters["repo"])
                    val acceptSig = req.headers["Accept-Signature"]!!
                    val parsedAccept = SpaceMacHeader.parseAcceptSignatureForProfile(acceptSig, SpaceMacProfile.Record)
                    val secret = SpaceMac.decapsulate(authorKemKey2.privateKeyBytes, parsedAccept.keyId)
                    val recUri = ATProtocolURI.parse(
                        "${spaceRef.value}/${authorDid.value}/org.atgrp.about/self",
                        ATProtocolURI.Grammar.RESTRICTED_OR_SPACE,
                    )
                    val macHeaders = parsedAccept.signRecord(secret, recUri, CID.parse(recordCid.toBase32()))
                    val body = """{"uri":"${recUri.value}","cid":"${recordCid.toBase32()}","value":{"${'$'}type":"org.atgrp.about","displayName":"Test Group"}}"""
                    respond(
                        content = body,
                        status = HttpStatusCode.OK,
                        headers = headersOf(
                            HttpHeaders.ContentType to listOf("application/json"),
                            SpaceMacProfile.Record.responseHeaderName to listOf(macHeaders.coveredHeader),
                            "Signature-Input" to listOf(macHeaders.signatureInput),
                            "Signature" to listOf(macHeaders.signature),
                        ),
                    )
                }
                else -> respond("not found", HttpStatusCode.NotFound)
            }
        })

        val resolver = SpaceHostResolver(
            httpClient = mockHttp,
            forceRefreshCooldownMillis = 0L,
        )
        val exchanger = HttpSpaceCredentialExchanger(
            hostResolver = resolver,
            delegationMinter = object : SpaceDelegationMinter {
                override suspend fun getDelegationToken(space: SpaceRef): String = "delegation-jwt"
            },
            httpClient = mockHttp,
        )
        val manager = SpaceCredentialManager(
            exchanger = exchanger,
            hostResolver = resolver,
            httpClient = mockHttp,
            clockEpochSeconds = { now },
        )

        // fetchVerifiedRepo handles BOTH 401 CredentialRevoked re-exchange AND KEM rotation retry!
        val (starRepo, verifiedCommit) = manager.fetchVerifiedRepo(spaceRef, authorDid, nowSecs = now)
        assertEquals(2, authorizeCalls.get(), "Expected initial exchange + re-exchange after CredentialRevoked")
        assertEquals(3, signedReadCalls.get(), "Expected 401 revoked + MacMismatch on old KEM + verified retry on rotated KEM")
        assertEquals(1, starRepo.records.size)
        assertEquals(rev, verifiedCommit.rev)

        // fetchVerifiedRecord verifies record MAC + DAG-CBOR CID
        val verifiedRec = manager.fetchVerifiedRecord(spaceRef, authorDid, "org.atgrp.about", "self", nowSecs = now)
        assertEquals(recordCid.toBase32(), verifiedRec.cid.value)
        assertEquals("Test Group", (verifiedRec.value as JsonObject).getValue("displayName").jsonPrimitive.content)

        // Error classification checks
        assertTrue(
            SpaceErrorClassifier.classifyAuthorizeSpaceSyncError(spaceRef, 400, """{"error":"RepoDeactivated"}""".encodeToByteArray())
                is SpaceException.RepoDeactivated,
        )
        assertTrue(
            SpaceErrorClassifier.classifyAuthorizeSpaceSyncError(spaceRef, 400, """{"error":"RepoTakendown"}""".encodeToByteArray())
                is SpaceException.RepoTakendown,
        )
        assertTrue(
            SpaceErrorClassifier.classifyAuthorizeSpaceSyncError(spaceRef, 410, """{"error":"SpaceDeleted"}""".encodeToByteArray())
                is SpaceException.SpaceDeleted,
        )
        assertTrue(
            SpaceErrorClassifier.classifyAuthorizeSpaceSyncError(spaceRef, 404, """{"error":"SpaceNotFound"}""".encodeToByteArray())
                is SpaceException.SpaceNotFound,
        )
        assertTrue(
            SpaceErrorClassifier.classifyAuthorizeSpaceSyncError(spaceRef, 400, """{"error":"InvalidClientAttestation"}""".encodeToByteArray())
                is SpaceException.InvalidClientAttestation,
        )
    }

    @Test
    fun `getServiceAuthToken validates claims and maps account status errors`() = runTest {
        val userKey = ATProtoCrypto.generateKeyPair(ATProtoCurve.P256)
        val userDid = "did:plc:z72i7hdynmk6r22z27h6tvur"
        val hostAud = "did:web:groups.catbird.blue#atgrp"
        val lxm = "org.atgrp.internal.provisionGroup"

        val goodJwt = ServiceJwt.mint(
            issuer = userDid,
            audience = hostAud,
            lexiconMethod = lxm,
            keyPair = userKey,
            nowEpochSeconds = now,
            lifetimeSeconds = 60L,
        )
        val wrongAudJwt = ServiceJwt.mint(
            issuer = userDid,
            audience = "did:web:wrong.catbird.blue#atgrp",
            lexiconMethod = lxm,
            keyPair = userKey,
            nowEpochSeconds = now,
            lifetimeSeconds = 60L,
        )

        var mode = "ok"
        val http = HttpClient(MockEngine { req ->
            assertEquals("/xrpc/com.atproto.server.getServiceAuth", req.url.encodedPath)
            when (mode) {
                "ok" -> respond("""{"token":"$goodJwt"}""", HttpStatusCode.OK, headersOf(HttpHeaders.ContentType, "application/json"))
                "wrong_aud" -> respond("""{"token":"$wrongAudJwt"}""", HttpStatusCode.OK, headersOf(HttpHeaders.ContentType, "application/json"))
                "deactivated" -> respond(
                    """{"error":"RepoDeactivated","message":"group deactivated"}""",
                    HttpStatusCode.BadRequest,
                    headersOf(HttpHeaders.ContentType, "application/json"),
                )
                else -> respond("""{"error":"BadExpiration"}""", HttpStatusCode.BadRequest, headersOf(HttpHeaders.ContentType, "application/json"))
            }
        })

        val client = ATProtoClient(NetworkService(baseUrl = "https://pds.example.com", client = http))
        client.setServiceProxy(hostAud, "org.atgrp")
        assertEquals(hostAud, client.serviceProxy("org.atgrp.internal.getGroup"))

        val token = client.getServiceAuthToken(audience = hostAud, lexiconMethod = lxm, lifetimeSeconds = 60L, nowEpochSeconds = now)
        assertEquals(goodJwt, token.token)
        assertEquals(hostAud, token.audience)
        assertEquals(lxm, token.lexiconMethod)
        assertFalse(token.toString().contains(goodJwt), "ServiceAuthToken.toString must redact raw JWT")

        mode = "wrong_aud"
        assertFailsWith<ServiceAuthRequestException.ClaimMismatch> {
            client.getServiceAuthToken(audience = hostAud, lexiconMethod = lxm, nowEpochSeconds = now)
        }

        mode = "deactivated"
        val statusEx = assertFailsWith<AccountStatusException> {
            client.getServiceAuthToken(audience = hostAud, lexiconMethod = lxm, nowEpochSeconds = now)
        }
        assertEquals(AccountStatus.Reason.Deactivated, statusEx.status.reason)
        assertEquals("RepoDeactivated", statusEx.errorName)
    }

    @Test
    fun `rejects cross-space MAC replay, wrong keyid, record body uri mismatch, and retries 400 InvalidSpaceMac`() = runTest {
        val hostKey = ATProtoCrypto.generateKeyPair(ATProtoCurve.P256)
        val authorKemKey1 = ATProtoCrypto.generateKeyPair(ATProtoCurve.P256)
        val authorKemKey2 = ATProtoCrypto.generateKeyPair(ATProtoCurve.P256)
        val otherKey = ATProtoCrypto.generateKeyPair(ATProtoCurve.P256)
        val otherSpace = SpaceRef.parse("at:space/did:web:spaces.catbird.blue/org.atgrp.members/self")
        val otherRepoDid = DID.parse("did:plc:z72i7hdynmk6r22z27h6tvur")
        val rev = TID.parse("3l2aaaaaaaaad")

        val recordValue = AtprotoDataValue.Map(
            linkedMapOf(
                "\$type" to AtprotoDataValue.Text("org.atgrp.about"),
                "displayName" to AtprotoDataValue.Text("Replay Guard"),
            ),
        )
        val recordCbor = DagCbor.encode(recordValue)
        val recordCid = CidV1.forDagCbor(recordCbor)
        val archiveBytes = SpaceStar.writeStarRepo(
            space = spaceRef,
            repo = authorDid,
            rev = rev,
            records = listOf("org.atgrp.about/self" to recordValue),
        )
        val archiveMeta = SpaceStar.readStarMetadata(archiveBytes)

        var kemVersion = 1
        var repoMode = "cross_space"
        var recordMode = "wrong_body_uri"
        val repoCalls = AtomicInteger(0)

        val mockHttp = HttpClient(MockEngine { req ->
            val urlStr = req.url.toString()
            when {
                urlStr == "https://plc.directory/${authorDid.value}" -> {
                    val activeKem = if (kemVersion == 1) authorKemKey1 else authorKemKey2
                    val doc = """{
                        "id":"${authorDid.value}",
                        "verificationMethod":[{"id":"${authorDid.value}#atproto_kem","type":"Multikey","controller":"${authorDid.value}","publicKeyMultibase":"${activeKem.toMultikey()}"}],
                        "service":[{"id":"#atproto_pds","type":"AtprotoPersonalDataServer","serviceEndpoint":"https://writer-pds.catbird.blue"}]
                    }"""
                    respond(doc, HttpStatusCode.OK, headersOf(HttpHeaders.ContentType, "application/json"))
                }
                req.url.encodedPath == "/xrpc/com.atproto.space.getRepo" -> {
                    assertEquals(authorDid.value, req.headers[SpaceHttpSignature.AUDIENCE_HEADER])
                    assertEquals(authorDid.value, req.url.parameters["repo"])
                    val call = repoCalls.incrementAndGet()
                    val acceptSig = req.headers["Accept-Signature"]!!
                    val parsedAccept = SpaceMacHeader.parseAcceptSignatureForProfile(acceptSig, SpaceMacProfile.Commit)
                    val activeKem = if (kemVersion == 1) authorKemKey1 else authorKemKey2
                    val secret = SpaceMac.decapsulate(activeKem.privateKeyBytes, parsedAccept.keyId)

                    when (repoMode) {
                        "cross_space" -> {
                            // Valid HMAC over otherSpace while STAR body claims spaceRef!
                            val macHeaders = parsedAccept.signCommit(secret, otherSpace, authorDid, rev, archiveMeta.data)
                            respond(
                                content = archiveBytes,
                                status = HttpStatusCode.OK,
                                headers = headersOf(
                                    HttpHeaders.ContentType to listOf("application/vnd.dasl.star"),
                                    SpaceMacProfile.Commit.responseHeaderName to listOf(macHeaders.coveredHeader),
                                    "Signature-Input" to listOf(macHeaders.signatureInput),
                                    "Signature" to listOf(macHeaders.signature),
                                ),
                            )
                        }
                        "wrong_repo" -> {
                            val macHeaders = parsedAccept.signCommit(secret, spaceRef, otherRepoDid, rev, archiveMeta.data)
                            respond(
                                content = archiveBytes,
                                status = HttpStatusCode.OK,
                                headers = headersOf(
                                    HttpHeaders.ContentType to listOf("application/vnd.dasl.star"),
                                    SpaceMacProfile.Commit.responseHeaderName to listOf(macHeaders.coveredHeader),
                                    "Signature-Input" to listOf(macHeaders.signatureInput),
                                    "Signature" to listOf(macHeaders.signature),
                                ),
                            )
                        }
                        "wrong_keyid" -> {
                            val macHeaders = SpaceMacHeader.signCommitMac(
                                sharedSecret = secret,
                                space = spaceRef,
                                repo = authorDid,
                                rev = rev,
                                data = archiveMeta.data,
                                keyIdDidKey = otherKey.toDidKey(),
                            )
                            respond(
                                content = archiveBytes,
                                status = HttpStatusCode.OK,
                                headers = headersOf(
                                    HttpHeaders.ContentType to listOf("application/vnd.dasl.star"),
                                    SpaceMacProfile.Commit.responseHeaderName to listOf(macHeaders.coveredHeader),
                                    "Signature-Input" to listOf(macHeaders.signatureInput),
                                    "Signature" to listOf(macHeaders.signature),
                                ),
                            )
                        }
                        "invalid_space_mac_then_ok" -> {
                            if (call == 1) {
                                kemVersion = 2
                                respond(
                                    """{"error":"InvalidSpaceMac","message":"unknown KEM key"}""",
                                    HttpStatusCode.BadRequest,
                                    headersOf(HttpHeaders.ContentType, "application/json"),
                                )
                            } else {
                                assertEquals("override-pds.catbird.blue", req.url.host)
                                val macHeaders = parsedAccept.signCommit(secret, spaceRef, authorDid, rev, archiveMeta.data)
                                respond(
                                    content = archiveBytes,
                                    status = HttpStatusCode.OK,
                                    headers = headersOf(
                                        HttpHeaders.ContentType to listOf("application/vnd.dasl.star"),
                                        SpaceMacProfile.Commit.responseHeaderName to listOf(macHeaders.coveredHeader),
                                        "Signature-Input" to listOf(macHeaders.signatureInput),
                                        "Signature" to listOf(macHeaders.signature),
                                    ),
                                )
                            }
                        }
                        else -> respond("bad mode", HttpStatusCode.InternalServerError)
                    }
                }
                req.url.encodedPath == "/xrpc/com.atproto.space.getRecord" -> {
                    val acceptSig = req.headers["Accept-Signature"]!!
                    val parsedAccept = SpaceMacHeader.parseAcceptSignatureForProfile(acceptSig, SpaceMacProfile.Record)
                    val activeKem = if (kemVersion == 1) authorKemKey1 else authorKemKey2
                    val secret = SpaceMac.decapsulate(activeKem.privateKeyBytes, parsedAccept.keyId)
                    val expectedUri = ATProtocolURI.parse(
                        "${spaceRef.value}/${authorDid.value}/org.atgrp.about/self",
                        ATProtocolURI.Grammar.RESTRICTED_OR_SPACE,
                    )
                    val wrongUri = ATProtocolURI.parse(
                        "${otherSpace.value}/${authorDid.value}/org.atgrp.about/self",
                        ATProtocolURI.Grammar.RESTRICTED_OR_SPACE,
                    )
                    val macHeaders = when (recordMode) {
                        "wrong_keyid" -> SpaceMacHeader.signRecordMac(
                            sharedSecret = secret,
                            recordUri = expectedUri,
                            cid = CID.parse(recordCid.toBase32()),
                            keyIdDidKey = otherKey.toDidKey(),
                        )
                        "wrong_mac_uri" -> parsedAccept.signRecord(secret, wrongUri, CID.parse(recordCid.toBase32()))
                        else -> parsedAccept.signRecord(secret, expectedUri, CID.parse(recordCid.toBase32()))
                    }
                    val bodyUri = if (recordMode == "wrong_body_uri") wrongUri.value else expectedUri.value
                    val body = """{"uri":"$bodyUri","cid":"${recordCid.toBase32()}","value":{"${'$'}type":"org.atgrp.about","displayName":"Replay Guard"}}"""
                    respond(
                        content = body,
                        status = HttpStatusCode.OK,
                        headers = headersOf(
                            HttpHeaders.ContentType to listOf("application/json"),
                            SpaceMacProfile.Record.responseHeaderName to listOf(macHeaders.coveredHeader),
                            "Signature-Input" to listOf(macHeaders.signatureInput),
                            "Signature" to listOf(macHeaders.signature),
                        ),
                    )
                }
                else -> respond("not found", HttpStatusCode.NotFound)
            }
        })

        val resolver = SpaceHostResolver(httpClient = mockHttp, forceRefreshCooldownMillis = 0L)
        val exchanger = object : SpaceCredentialExchanger {
            override suspend fun exchange(space: SpaceRef, proofKey: ATProtoCrypto.KeyPair, nowSecs: Long): SpaceCredential {
                val jwt = SpaceTokens.mintCredentialToken(
                    signingKey = hostKey,
                    iss = spaceHostDid,
                    sub = space,
                    cnfKid = proofKey.toDidKey(),
                    iat = nowSecs,
                    exp = nowSecs + 600L,
                )
                return SpaceCredential.fromIssuedJwt(jwt, proofKey, space, nowSecs = nowSecs)
            }
        }
        val manager = SpaceCredentialManager(
            exchanger = exchanger,
            hostResolver = resolver,
            httpClient = mockHttp,
            clockEpochSeconds = { now },
        )

        // 1. Cross-space Commit MAC replay MUST fail immediately without KEM retry
        repoMode = "cross_space"
        repoCalls.set(0)
        assertFailsWith<SpaceException.MacMismatch> {
            manager.fetchVerifiedRepo(spaceRef, authorDid, nowSecs = now)
        }
        assertEquals(1, repoCalls.get(), "Cross-space MAC replay must fail immediately without retry")

        // 2. Wrong-repo Commit MAC replay MUST fail immediately
        repoMode = "wrong_repo"
        repoCalls.set(0)
        assertFailsWith<SpaceException.MacMismatch> {
            manager.fetchVerifiedRepo(spaceRef, authorDid, nowSecs = now)
        }
        assertEquals(1, repoCalls.get())

        // 3. Wrong keyId Commit MAC replay MUST fail immediately
        repoMode = "wrong_keyid"
        repoCalls.set(0)
        assertFailsWith<SpaceException.MacMismatch> {
            manager.fetchVerifiedRepo(spaceRef, authorDid, nowSecs = now)
        }
        assertEquals(1, repoCalls.get())

        // 4. Record MAC wrong keyId & wrong MAC uri -> MacMismatch; body uri mismatch -> InvalidUri
        recordMode = "wrong_keyid"
        assertFailsWith<SpaceException.MacMismatch> {
            manager.fetchVerifiedRecord(spaceRef, authorDid, "org.atgrp.about", "self", nowSecs = now)
        }
        recordMode = "wrong_mac_uri"
        assertFailsWith<SpaceException.MacMismatch> {
            manager.fetchVerifiedRecord(spaceRef, authorDid, "org.atgrp.about", "self", nowSecs = now)
        }
        recordMode = "wrong_body_uri"
        assertFailsWith<SpaceException.InvalidUri> {
            manager.fetchVerifiedRecord(spaceRef, authorDid, "org.atgrp.about", "self", nowSecs = now)
        }

        // 5. 400 InvalidSpaceMac triggers forced KEM refresh + succeeds on retry with repoPdsUrl override
        repoMode = "invalid_space_mac_then_ok"
        repoCalls.set(0)
        val (star, mac) = manager.fetchVerifiedRepo(
            space = spaceRef,
            repoDid = authorDid,
            repoPdsUrl = "https://override-pds.catbird.blue",
            nowSecs = now,
        )
        assertEquals(2, repoCalls.get(), "400 InvalidSpaceMac must refresh KEM key and retry once")
        assertEquals(1, star.records.size)
        assertEquals(spaceRef, mac.space)
        assertEquals(authorDid, mac.repo)

        // 6. Unsafe non-HTTPS repoPdsUrl override is rejected
        assertFailsWith<SpaceException.InvalidUri> {
            manager.fetchVerifiedRepo(spaceRef, authorDid, repoPdsUrl = "http://insecure.catbird.blue", nowSecs = now)
        }
    }

    @Test
    fun `credentialForAccount binds accountDid and rejects mismatched active account or delegation issuer`() = runTest {
        val hostKey = ATProtoCrypto.generateKeyPair(ATProtoCurve.P256)
        val accountAKey = ATProtoCrypto.generateKeyPair(ATProtoCurve.P256)
        val accountBKey = ATProtoCrypto.generateKeyPair(ATProtoCurve.P256)
        val accountA = DID.parse("did:plc:ewvi7nxzyoun6zhxrhs64oiz")
        val accountB = DID.parse("did:plc:z72i7hdynmk6r22z27h6tvur")

        var delegationIssuerToMint = accountA
        var delegationKeyToMint = accountAKey
        val delegationCalls = AtomicInteger(0)
        val authorizeCalls = AtomicInteger(0)

        val pdsHttp = HttpClient(MockEngine { req ->
            assertEquals("/xrpc/com.atproto.space.getDelegationToken", req.url.encodedPath)
            delegationCalls.incrementAndGet()
            val jwt = SpaceTokens.mintDelegationToken(
                signingKey = delegationKeyToMint,
                iss = delegationIssuerToMint,
                aud = spaceHostDid,
                sub = spaceRef,
                iat = now,
                exp = now + 60L,
            )
            respond(
                """{"token":"$jwt"}""",
                HttpStatusCode.OK,
                headersOf(HttpHeaders.ContentType, "application/json"),
            )
        })

        val hostHttp = HttpClient(MockEngine { req ->
            when {
                req.url.toString() == "https://spaces.catbird.blue/.well-known/did.json" -> {
                    val doc = """{
                        "id":"${spaceHostDid.value}",
                        "verificationMethod":[{"id":"${spaceHostDid.value}#atproto","type":"Multikey","controller":"${spaceHostDid.value}","publicKeyMultibase":"${hostKey.toMultikey()}"}],
                        "service":[{"id":"#atproto_pds","type":"AtprotoPersonalDataServer","serviceEndpoint":"https://spaces.catbird.blue"}]
                    }"""
                    respond(doc, HttpStatusCode.OK, headersOf(HttpHeaders.ContentType, "application/json"))
                }
                req.url.encodedPath == "/xrpc/com.atproto.space.authorizeSpaceSync" -> {
                    val n = authorizeCalls.incrementAndGet()
                    val bodyText = (req.body as io.ktor.http.content.TextContent).text
                    val bodyObj = Json.parseToJsonElement(bodyText).jsonObject
                    val credKey = bodyObj.getValue("credentialKey").jsonPrimitive.content
                    val jwt = SpaceTokens.mintCredentialToken(
                        signingKey = hostKey,
                        iss = spaceHostDid,
                        sub = spaceRef,
                        cnfKid = credKey,
                        iat = now,
                        exp = now + 600L,
                        jti = "acct-cred-$n",
                    )
                    respond(
                        """{"credential":"$jwt"}""",
                        HttpStatusCode.OK,
                        headersOf(HttpHeaders.ContentType, "application/json"),
                    )
                }
                else -> respond("not found", HttpStatusCode.NotFound)
            }
        })

        val netService = NetworkService(baseUrl = "https://pds.catbird.blue", client = pdsHttp)
        val atClient = ATProtoClient(netService)
        val minter = ATProtoClientDelegationMinter(client = atClient)
        val resolver = SpaceHostResolver(httpClient = hostHttp, forceRefreshCooldownMillis = 0L)
        val exchanger = HttpSpaceCredentialExchanger(
            hostResolver = resolver,
            delegationMinter = minter,
            httpClient = hostHttp,
        )
        val manager = SpaceCredentialManager(
            exchanger = exchanger,
            hostResolver = resolver,
            httpClient = hostHttp,
            clockEpochSeconds = { now },
        )

        // 1. Active client is accountB -> requesting credentialForAccount(accountA) MUST fail closed
        //    before calling getDelegationToken or authorizeSpaceSync, and must not populate cache.
        netService.authenticatedDID = accountB.value
        assertFailsWith<SpaceException.Unauthorized> {
            manager.credentialForAccount(accountA, spaceRef, nowSecs = now)
        }
        assertEquals(0, delegationCalls.get())
        assertEquals(0, authorizeCalls.get())

        // 2. Active client matches accountA, but PDS returns delegation token with iss=accountB ->
        //    MUST reject before authorizeSpaceSync and must not cache under accountA.
        netService.authenticatedDID = accountA.value
        delegationIssuerToMint = accountB
        delegationKeyToMint = accountBKey
        assertFailsWith<SpaceException.Unauthorized> {
            manager.credentialForAccount(accountA, spaceRef, nowSecs = now)
        }
        assertEquals(1, delegationCalls.get())
        assertEquals(0, authorizeCalls.get())

        // 3. Matching active client + matching delegation iss=accountA succeeds and caches under accountA.
        delegationIssuerToMint = accountA
        delegationKeyToMint = accountAKey
        val credA = manager.credentialForAccount(accountA, spaceRef, nowSecs = now)
        assertEquals("acct-cred-1", credA.jti)
        assertEquals(2, delegationCalls.get())
        assertEquals(1, authorizeCalls.get())

        // 4. Requesting accountB while client is still accountA fails closed (does NOT return credA).
        assertFailsWith<SpaceException.Unauthorized> {
            manager.credentialForAccount(accountB, spaceRef, nowSecs = now)
        }
        assertEquals(1, authorizeCalls.get())

        // 5. Public/anonymous HttpSpaceCredentialExchanger (no delegationMinter) rejects credentialForAccount.
        val anonExchanger = HttpSpaceCredentialExchanger(hostResolver = resolver, delegationMinter = null, httpClient = hostHttp)
        val anonManager = SpaceCredentialManager(exchanger = anonExchanger, clockEpochSeconds = { now })
        assertFailsWith<SpaceException.Unauthorized> {
            anonManager.credentialForAccount(accountA, spaceRef, nowSecs = now)
        }

        // 6. Custom 3-arg SpaceCredentialExchanger bound to accountB rejects credentialForAccount(accountA).
        val customExchanger = object : SpaceCredentialExchanger {
            override fun accountDid(): DID = accountB
            override suspend fun exchange(space: SpaceRef, proofKey: ATProtoCrypto.KeyPair, nowSecs: Long): SpaceCredential =
                error("should not be called for mismatched account")
        }
        val customManager = SpaceCredentialManager(exchanger = customExchanger, clockEpochSeconds = { now })
        assertFailsWith<SpaceException.Unauthorized> {
            customManager.credentialForAccount(accountA, spaceRef, nowSecs = now)
        }
    }
}

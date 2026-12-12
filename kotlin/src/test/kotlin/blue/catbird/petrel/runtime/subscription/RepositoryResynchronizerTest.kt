package blue.catbird.petrel.runtime.subscription

import blue.catbird.petrel.core.cbor.AtprotoDataValue as Value
import blue.catbird.petrel.core.cbor.CidV1
import blue.catbird.petrel.core.crypto.ATProtoCrypto
import blue.catbird.petrel.core.crypto.ATProtoCurve
import blue.catbird.petrel.core.repo.CarRepo
import blue.catbird.petrel.core.repo.CarWriter
import blue.catbird.petrel.core.repo.RepositoryCommit
import blue.catbird.petrel.core.repo.RepositoryWriter
import blue.catbird.petrel.core.types.ATProtocolDate
import blue.catbird.petrel.core.types.Bytes
import blue.catbird.petrel.core.types.DID
import blue.catbird.petrel.core.types.NSID
import blue.catbird.petrel.core.types.RecordKey
import blue.catbird.petrel.core.types.TID
import blue.catbird.petrel.generated.ComAtprotoSyncSubscribeReposCommit
import blue.catbird.petrel.generated.ComAtprotoSyncSubscribeReposMessageUnion
import blue.catbird.petrel.generated.ComAtprotoSyncSubscribeReposRepoOp
import blue.catbird.petrel.generated.ComAtprotoSyncSubscribeReposSync
import io.ktor.client.HttpClient
import io.ktor.client.engine.mock.MockEngine
import io.ktor.client.engine.mock.respond
import io.ktor.http.HttpHeaders
import io.ktor.http.HttpStatusCode
import io.ktor.http.headersOf
import kotlinx.coroutines.CompletableDeferred
import kotlinx.coroutines.async
import kotlinx.coroutines.flow.flowOf
import kotlinx.coroutines.flow.toList
import kotlinx.coroutines.runBlocking
import kotlinx.serialization.json.JsonElement
import kotlinx.serialization.json.JsonObject
import kotlinx.serialization.json.JsonPrimitive
import java.util.concurrent.CopyOnWriteArrayList
import java.util.concurrent.atomic.AtomicInteger
import kotlin.test.Test
import kotlin.test.assertEquals
import kotlin.test.assertFailsWith
import kotlin.test.assertIs
import kotlin.test.assertNull
import kotlin.test.assertTrue

class RepositoryResynchronizerTest {
    private val did = DID.parse("did:plc:ewvi7nxzyoun6zhxrhs64oiz")
    private val collection = NSID.parse("app.bsky.feed.post")

    private fun post(text: String) = Value.Map(
        mapOf("\$type" to Value.Text(collection.value), "text" to Value.Text(text)),
    )

    private fun link(cid: CidV1?): JsonElement? =
        cid?.let { JsonObject(mapOf("\$link" to JsonPrimitive(it.toString()))) }

    private fun commitEvent(commit: RepositoryCommit, seq: Long) = ComAtprotoSyncSubscribeReposCommit(
        seq = seq,
        rebase = false,
        tooBig = false,
        repo = did,
        commit = link(commit.commitCid)!!,
        rev = commit.revision.value,
        since = null,
        blocks = Bytes(commit.firehoseCar),
        ops = commit.ops.map {
            ComAtprotoSyncSubscribeReposRepoOp(
                action = it.action.wire,
                path = it.path,
                cid = link(it.cid),
                prev = link(it.prev),
            )
        },
        blobs = emptyList(),
        prevData = link(commit.prevData ?: RepositoryResynchronizer.CANONICAL_EMPTY_MST_CID),
        time = ATProtocolDate("2026-12-01T00:00:00.000Z"),
    )

    private fun syncEvent(commit: RepositoryCommit, seq: Long): ComAtprotoSyncSubscribeReposSync {
        val archive = CarRepo.readCar(commit.car, verifyBlockHashes = false)
        val commitBytes = archive.blocks.getValue(commit.commitCid)
        val singleBlockCar = CarWriter.write(commit.commitCid, mapOf(commit.commitCid to commitBytes))
        return ComAtprotoSyncSubscribeReposSync(
            seq = seq,
            did = did,
            blocks = Bytes(singleBlockCar),
            rev = commit.revision.value,
            time = ATProtocolDate("2026-12-01T00:00:00.000Z"),
        )
    }

    private fun buildChain(signer: ATProtoCrypto.KeyPair): List<RepositoryCommit> {
        val writer = RepositoryWriter(did)
        writer.put(collection, RecordKey.parse("3mzywjbhlki2a"), post("one"))
        val c1 = writer.commitWithDiff(TID.parse("3mzywjbhlki2v"), signer)
        writer.put(collection, RecordKey.parse("3mzywjbhlki2b"), post("two"))
        val c2 = writer.commitWithDiff(TID.parse("3mzywjbhlki2w"), signer)
        writer.put(collection, RecordKey.parse("3mzywjbhlki2c"), post("three"))
        val c3 = writer.commitWithDiff(TID.parse("3mzywjbhlki2x"), signer)
        writer.put(collection, RecordKey.parse("3mzywjbhlki2b"), post("two edited"))
        writer.delete(collection, RecordKey.parse("3mzywjbhlki2a"))
        val c4 = writer.commitWithDiff(TID.parse("3mzywjbhlki2y"), signer)
        writer.put(collection, RecordKey.parse("3mzywjbhlki2d"), post("four"))
        val c5 = writer.commitWithDiff(TID.parse("3mzywjbhlki2z"), signer)
        return listOf(c1, c2, c3, c4, c5)
    }

    private sealed interface FakeRoute {
        data class Ok(val body: ByteArray) : FakeRoute
        data class Redirect(val status: HttpStatusCode, val location: String) : FakeRoute
        data class Status(val status: HttpStatusCode) : FakeRoute
    }

    private fun fakeClient(
        routes: Map<String, FakeRoute>,
        recorded: MutableList<String>,
        gateStarted: CompletableDeferred<Unit>? = null,
        gateRelease: CompletableDeferred<Unit>? = null,
    ): HttpClient = HttpClient(MockEngine) {
        followRedirects = false
        expectSuccess = false
        engine {
            addHandler { request ->
                val url = request.url.toString()
                recorded.add(url)
                if (gateStarted != null && gateRelease != null) {
                    gateStarted.complete(Unit)
                    gateRelease.await()
                }
                when (val route = routes[url]) {
                    is FakeRoute.Ok -> respond(
                        content = route.body,
                        status = HttpStatusCode.OK,
                        headers = headersOf(HttpHeaders.ContentType, "application/vnd.ipld.car"),
                    )
                    is FakeRoute.Redirect -> respond(
                        content = ByteArray(0),
                        status = route.status,
                        headers = headersOf(HttpHeaders.Location, route.location),
                    )
                    is FakeRoute.Status -> respond(
                        content = ByteArray(0),
                        status = route.status,
                    )
                    null -> respond(
                        content = ByteArray(0),
                        status = HttpStatusCode.NotFound,
                    )
                }
            }
        }
    }

    @Test
    fun prevDataMismatchTriggersFetchPreferringUpstreamAndRebuildsMap() = runBlocking {
        val signer = ATProtoCrypto.generateKeyPair(ATProtoCurve.P256)
        val chain = buildChain(signer)
        val c1 = chain[0]
        val c3 = chain[2]

        val upstreamUrl = HttpRepositoryResyncFetcher.buildGetRepoUrl("https://relay.example", did)
        val recorded = CopyOnWriteArrayList<String>()
        val canonicalCalls = AtomicInteger(0)
        val client = fakeClient(mapOf(upstreamUrl to FakeRoute.Ok(c3.car)), recorded)
        val fetcher = HttpRepositoryResyncFetcher(
            httpClient = client,
            canonicalHostResolver = CanonicalHostResolver {
                canonicalCalls.incrementAndGet()
                "https://pds.example"
            },
        )
        val resync = RepositoryResynchronizer(
            upstream = "wss://relay.example/xrpc/com.atproto.sync.subscribeRepos",
            fetcher = fetcher,
            keyResolver = SigningKeyResolver { _, _ -> signer.toDidKey() },
        )

        val o1 = resync.handleCommit(commitEvent(c1, 1))
        assertIs<RepositoryResyncOutcome.Applied>(o1)
        assertEquals(1, o1.repository.records.size)
        assertTrue(recorded.isEmpty())

        // Skip c2 -> prevData mismatch triggers full repo fetch from direct upstream.
        val o3 = resync.handleCommit(commitEvent(c3, 3))
        val resynced = assertIs<RepositoryResyncOutcome.Resynchronized>(o3)
        assertEquals(0, resynced.replayedCommits)
        assertEquals(c3.revision.value, resynced.repository.rev)
        assertEquals(c3.dataCid, resynced.repository.dataCid)
        assertEquals(3, resynced.repository.records.size)
        assertTrue(resynced.repository.records.containsKey("${collection.value}/3mzywjbhlki2a"))
        assertTrue(resynced.repository.records.containsKey("${collection.value}/3mzywjbhlki2b"))
        assertTrue(resynced.repository.records.containsKey("${collection.value}/3mzywjbhlki2c"))
        assertEquals(listOf(upstreamUrl), recorded.toList())
        assertEquals(0, canonicalCalls.get())
    }

    @Test
    fun commitsDuringInFlightFetchAreBufferedAndReplayedInOrder() = runBlocking {
        val signer = ATProtoCrypto.generateKeyPair(ATProtoCurve.P256)
        val chain = buildChain(signer)
        val c1 = chain[0]
        val c3 = chain[2]
        val c4 = chain[3]
        val c5 = chain[4]

        val upstreamUrl = HttpRepositoryResyncFetcher.buildGetRepoUrl("https://relay.example", did)
        val recorded = CopyOnWriteArrayList<String>()
        val started = CompletableDeferred<Unit>()
        val release = CompletableDeferred<Unit>()
        val client = fakeClient(
            routes = mapOf(upstreamUrl to FakeRoute.Ok(c3.car)),
            recorded = recorded,
            gateStarted = started,
            gateRelease = release,
        )
        val resync = RepositoryResynchronizer(
            upstream = "https://relay.example",
            fetcher = HttpRepositoryResyncFetcher(httpClient = client),
            keyResolver = SigningKeyResolver { _, _ -> signer.toDidKey() },
        )

        resync.handleCommit(commitEvent(c1, 1))

        val fetchDeferred = async { resync.handleCommit(commitEvent(c3, 3)) }
        started.await()

        val b4 = resync.handleCommit(commitEvent(c4, 4))
        val b5 = resync.handleCommit(commitEvent(c5, 5))
        assertEquals(RepositoryResyncOutcome.Buffered, b4)
        assertEquals(RepositoryResyncOutcome.Buffered, b5)

        release.complete(Unit)
        val finalOutcome = assertIs<RepositoryResyncOutcome.Resynchronized>(fetchDeferred.await())
        assertEquals(2, finalOutcome.replayedCommits)
        assertEquals(c5.revision.value, finalOutcome.repository.rev)
        assertEquals(c5.dataCid, finalOutcome.repository.dataCid)
        assertEquals(3, finalOutcome.repository.records.size)
        assertNull(finalOutcome.repository.records["${collection.value}/3mzywjbhlki2a"])
        assertTrue(finalOutcome.repository.records.containsKey("${collection.value}/3mzywjbhlki2b"))
        assertTrue(finalOutcome.repository.records.containsKey("${collection.value}/3mzywjbhlki2c"))
        assertTrue(finalOutcome.repository.records.containsKey("${collection.value}/3mzywjbhlki2d"))
    }

    @Test
    fun followsValidRedirectAndRefusesPrivateOrLoopbackRedirectTargets() = runBlocking {
        val signer = ATProtoCrypto.generateKeyPair(ATProtoCurve.P256)
        val chain = buildChain(signer)
        val c1 = chain[0]
        val c3 = chain[2]

        val upstreamUrl = HttpRepositoryResyncFetcher.buildGetRepoUrl("https://relay.example", did)
        val cdnUrl = HttpRepositoryResyncFetcher.buildGetRepoUrl("https://cdn.example", did)

        // 1. Valid HTTPS redirect to another public host succeeds.
        val okRecorded = CopyOnWriteArrayList<String>()
        val okClient = fakeClient(
            routes = mapOf(
                upstreamUrl to FakeRoute.Redirect(HttpStatusCode.TemporaryRedirect, cdnUrl),
                cdnUrl to FakeRoute.Ok(c3.car),
            ),
            recorded = okRecorded,
        )
        val okResync = RepositoryResynchronizer(
            upstream = "https://relay.example",
            fetcher = HttpRepositoryResyncFetcher(httpClient = okClient),
            keyResolver = SigningKeyResolver { _, _ -> signer.toDidKey() },
        )
        okResync.handleCommit(commitEvent(c1, 1))
        val okOutcome = okResync.handleCommit(commitEvent(c3, 3))
        assertIs<RepositoryResyncOutcome.Resynchronized>(okOutcome)
        assertEquals(listOf(upstreamUrl, cdnUrl), okRecorded.toList())

        // 2. Redirects to private, link-local, loopback, or cleartext hosts are all refused
        //    and never sent to the HTTP client or fallen back to canonical host.
        val badTargets = listOf(
            "https://10.0.0.1/xrpc/com.atproto.sync.getRepo?did=did:plc:x",
            "https://192.168.1.10/xrpc/com.atproto.sync.getRepo?did=did:plc:x",
            "https://169.254.169.254/latest/meta-data/",
            "https://127.0.0.1/xrpc/com.atproto.sync.getRepo?did=did:plc:x",
            "http://127.0.0.1:8080/xrpc/com.atproto.sync.getRepo?did=did:plc:x",
            "https://[::1]/xrpc/com.atproto.sync.getRepo?did=did:plc:x",
            "https://[fe80::1]/xrpc/com.atproto.sync.getRepo?did=did:plc:x",
            "http://cdn.example/xrpc/com.atproto.sync.getRepo?did=did:plc:x",
        )
        for (badTarget in badTargets) {
            val badRecorded = CopyOnWriteArrayList<String>()
            val canonicalCalls = AtomicInteger(0)
            val badClient = fakeClient(
                routes = mapOf(upstreamUrl to FakeRoute.Redirect(HttpStatusCode.Found, badTarget)),
                recorded = badRecorded,
            )
            val badResync = RepositoryResynchronizer(
                upstream = "https://relay.example",
                fetcher = HttpRepositoryResyncFetcher(
                    httpClient = badClient,
                    allowLoopback = true,
                    canonicalHostResolver = CanonicalHostResolver {
                        canonicalCalls.incrementAndGet()
                        "https://pds.example"
                    },
                ),
                keyResolver = SigningKeyResolver { _, _ -> signer.toDidKey() },
            )
            badResync.handleCommit(commitEvent(c1, 1))
            assertFailsWith<RepositoryResyncException.SecurityViolation>("redirect to $badTarget must be refused") {
                badResync.handleCommit(commitEvent(c3, 3))
            }
            assertEquals(listOf(upstreamUrl), badRecorded.toList())
            assertEquals(0, canonicalCalls.get())
        }
    }

    @Test
    fun rollbackSyncIsIgnoredAndNewerSyncTriggersResync() = runBlocking {
        val signer = ATProtoCrypto.generateKeyPair(ATProtoCurve.P256)
        val chain = buildChain(signer)
        val c1 = chain[0]
        val c2 = chain[1]
        val c3 = chain[2]

        val upstreamUrl = HttpRepositoryResyncFetcher.buildGetRepoUrl("https://relay.example", did)
        val recorded = CopyOnWriteArrayList<String>()
        val client = fakeClient(mapOf(upstreamUrl to FakeRoute.Ok(c3.car)), recorded)
        val resync = RepositoryResynchronizer(
            upstream = "https://relay.example",
            fetcher = HttpRepositoryResyncFetcher(httpClient = client),
            keyResolver = SigningKeyResolver { _, _ -> signer.toDidKey() },
        )

        resync.handleCommit(commitEvent(c1, 1))
        resync.handleCommit(commitEvent(c2, 2))

        val older = resync.handleSync(syncEvent(c1, 3))
        val equal = resync.handleSync(syncEvent(c2, 4))
        assertEquals(RepositoryResyncOutcome.Ignored, older)
        assertEquals(RepositoryResyncOutcome.Ignored, equal)
        assertTrue(recorded.isEmpty())
        assertEquals(c2.revision.value, resync.repository(did)?.rev)

        val newer = assertIs<RepositoryResyncOutcome.Resynchronized>(resync.handleSync(syncEvent(c3, 5)))
        assertEquals(0, newer.replayedCommits)
        assertEquals(c3.revision.value, newer.repository.rev)
        assertEquals(3, newer.repository.records.size)
        assertEquals(listOf(upstreamUrl), recorded.toList())
    }

    @Test
    fun forgedCommitIsRejectedBeforeFetchingAndFlowOperatorIntegratesCleanly() = runBlocking {
        val signer = ATProtoCrypto.generateKeyPair(ATProtoCurve.P256)
        val wrongSigner = ATProtoCrypto.generateKeyPair(ATProtoCurve.P256)
        val chain = buildChain(signer)
        val forgedChain = buildChain(wrongSigner)

        val upstreamUrl = HttpRepositoryResyncFetcher.buildGetRepoUrl("https://relay.example", did)
        val recorded = CopyOnWriteArrayList<String>()
        val client = fakeClient(mapOf(upstreamUrl to FakeRoute.Ok(chain[2].car)), recorded)
        val resync = RepositoryResynchronizer(
            fetcher = HttpRepositoryResyncFetcher(httpClient = client),
            keyResolver = SigningKeyResolver { _, _ -> signer.toDidKey() },
        )

        // Forged commit with bad signature must be rejected before issuing getRepo.
        resync.handleCommit(commitEvent(chain[0], 1))
        assertFailsWith<RepositoryResyncException.VerificationFailed> {
            resync.handleCommit(commitEvent(forgedChain[2], 2))
        }
        assertTrue(recorded.isEmpty())

        // Opt-in Flow operator derives upstream from subscription URL and handles desync + rollback.
        val flowResync = RepositoryResynchronizer(
            fetcher = HttpRepositoryResyncFetcher(httpClient = client),
            keyResolver = SigningKeyResolver { _, _ -> signer.toDidKey() },
        )
        val events = flowOf<ComAtprotoSyncSubscribeReposMessageUnion>(
            ComAtprotoSyncSubscribeReposMessageUnion.Commit(commitEvent(chain[0], 1)),
            ComAtprotoSyncSubscribeReposMessageUnion.Commit(commitEvent(chain[2], 3)),
            ComAtprotoSyncSubscribeReposMessageUnion.Sync(syncEvent(chain[0], 4)),
        )
            .withRepositoryResynchronization(
                resynchronizer = flowResync,
                fallbackUpstream = "wss://relay.example/xrpc/com.atproto.sync.subscribeRepos",
            )
            .toList()

        assertEquals(3, events.size)
        assertIs<RepositoryResyncOutcome.Applied>(events[0].resync)
        val resynced = assertIs<RepositoryResyncOutcome.Resynchronized>(events[1].resync)
        assertEquals(3, resynced.repository.records.size)
        assertEquals(RepositoryResyncOutcome.Ignored, events[2].resync)
        assertEquals(listOf(upstreamUrl), recorded.toList())
    }

    @Test
    fun injectedClientWithAutoRedirectsEnabledStillBlocksPrivateRedirectsAndEnforcesStreamingCap() = runBlocking {
        val upstreamUrl = HttpRepositoryResyncFetcher.buildGetRepoUrl("https://relay.example", did)
        val privateTarget = "https://10.0.0.1/xrpc/com.atproto.sync.getRepo?did=did:plc:x"

        // Even when the caller passes an HttpClient with followRedirects = true, the fetcher
        // disables automatic redirects so every hop passes validateRedirect.
        val recorded = CopyOnWriteArrayList<String>()
        val autoRedirectClient = HttpClient(MockEngine) {
            followRedirects = true
            engine {
                addHandler { request ->
                    recorded.add(request.url.toString())
                    if (request.url.toString() == upstreamUrl) {
                        respond(
                            content = ByteArray(0),
                            status = HttpStatusCode.Found,
                            headers = headersOf(HttpHeaders.Location, privateTarget),
                        )
                    } else {
                        respond(content = ByteArray(16), status = HttpStatusCode.OK)
                    }
                }
            }
        }
        val redirectFetcher = HttpRepositoryResyncFetcher(httpClient = autoRedirectClient)
        assertFailsWith<RepositoryResyncException.SecurityViolation> {
            redirectFetcher.fetchRepository(did, "https://relay.example")
        }
        assertEquals(listOf(upstreamUrl), recorded.toList())

        // Streaming cap rejects responses exceeding maxCarBytes even without Content-Length.
        val oversizedClient = HttpClient(MockEngine) {
            followRedirects = false
            engine {
                addHandler {
                    respond(
                        content = ByteArray(1024) { 0x42 },
                        status = HttpStatusCode.OK,
                        headers = headersOf(HttpHeaders.ContentType, "application/vnd.ipld.car"),
                    )
                }
            }
        }
        val cappedFetcher = HttpRepositoryResyncFetcher(
            httpClient = oversizedClient,
            maxCarBytes = 256,
        )
        assertFailsWith<RepositoryResyncException.FetchFailed> {
            cappedFetcher.fetchRepository(did, "https://relay.example")
        }
    }
}

package blue.catbird.petrel.jetstream

import blue.catbird.petrel.client.ATProtoClient
import blue.catbird.petrel.core.repo.CommitDiffVerifier.CommitVerificationException
import blue.catbird.petrel.generated.ComAtprotoSyncSubscribeReposMessageUnion
import blue.catbird.petrel.identity.IdentityResolver
import blue.catbird.petrel.runtime.subscription.subscribeReposResilient
import blue.catbird.petrel.runtime.subscription.verify
import kotlinx.coroutines.flow.filterIsInstance
import kotlinx.coroutines.flow.take
import kotlinx.coroutines.flow.toList
import kotlinx.coroutines.runBlocking
import kotlinx.coroutines.withTimeout
import org.junit.jupiter.api.condition.EnabledIfEnvironmentVariable
import kotlin.test.Test
import kotlin.test.assertEquals
import kotlin.test.assertTrue

/**
 * Live smoke tests against public infrastructure. They share the Swift suites' opt-in variables
 * (set by `.github/workflows/live-network.yml`), for example:
 * `FIREHOSE_SMOKE_URL=wss://bsky.network/xrpc/com.atproto.sync.subscribeRepos`,
 * `JETSTREAM_SMOKE_URL=https://jetstream2.us-east.bsky.network/subscribe`.
 */
class StreamingLiveSmokeTest {
    @Test
    @EnabledIfEnvironmentVariable(named = "FIREHOSE_SMOKE_URL", matches = ".+")
    fun firehoseDeliversTypedCommitsAndResumesFromCursor(): Unit = runBlocking {
        val url = System.getenv("FIREHOSE_SMOKE_URL")
        val sync = ATProtoClient("https://bsky.network").com.atproto.sync
        val first = sync.subscribeReposResilient(hostOverride = url)
        val commits = withTimeout(60_000) {
            first.events.filterIsInstance<ComAtprotoSyncSubscribeReposMessageUnion.Commit>().take(50).toList()
        }
        assertEquals(50, commits.size)
        val seqs = commits.map { it.value.seq }
        assertEquals(seqs.sorted(), seqs)
        assertEquals(seqs.toSet().size, seqs.size)
        val cursor = first.cursor.value!!
        val resumed = sync.subscribeReposResilient(cursor = cursor, hostOverride = url)
        val next = withTimeout(60_000) { resumed.events.take(20).toList() }
        val nextSeqs = next.mapNotNull { (it as? ComAtprotoSyncSubscribeReposMessageUnion.Commit)?.value?.seq }
        assertTrue(nextSeqs.all { it > cursor }, "resume replayed $nextSeqs at or before $cursor")
        println("LIVE firehose: ${commits.size} commits seq ${seqs.first()}..${seqs.last()}; resumed from $cursor -> ${next.size} events (${nextSeqs.size} commits) first=${nextSeqs.firstOrNull()}")
    }

    /**
     * End to end across the SDK: firehose events from a relay, each account's signing key from its
     * DID document, then signature, ops and `prevData` inversion for every commit.
     */
    @Test
    @EnabledIfEnvironmentVariable(named = "FIREHOSE_SMOKE_URL", matches = ".+")
    fun firehoseCommitsVerifyAgainstResolvedSigningKeys(): Unit = runBlocking {
        val url = System.getenv("FIREHOSE_SMOKE_URL")
        val sync = ATProtoClient("https://bsky.network").com.atproto.sync
        val commits = withTimeout(60_000) {
            sync.subscribeReposResilient(hostOverride = url).events
                .filterIsInstance<ComAtprotoSyncSubscribeReposMessageUnion.Commit>().take(40).toList()
        }.map { it.value }
        val identity = IdentityResolver()
        var verified = 0
        var ops = 0
        val unresolved = mutableListOf<String>()
        val rejected = mutableListOf<String>()
        for (commit in commits) {
            val key = try {
                withTimeout(20_000) { identity.resolveDid(commit.repo).atprotoSigningKey().toDidKey() }
            } catch (error: Exception) {
                unresolved += "${commit.repo}: ${error::class.simpleName}"
                continue
            }
            try {
                ops += commit.verify(key).ops.size
                verified++
            } catch (error: CommitVerificationException) {
                rejected += "${commit.repo} seq ${commit.seq}: ${error.message}"
            }
        }
        println("LIVE firehose verification: ${commits.size} commits, $verified verified ($ops ops), ${unresolved.size} unresolved $unresolved, ${rejected.size} rejected $rejected")
        assertTrue(rejected.isEmpty(), "commits failed verification: $rejected")
        assertTrue(verified >= commits.size * 3 / 4, "only $verified of ${commits.size} commits could be verified")
    }

    @Test
    @EnabledIfEnvironmentVariable(named = "JETSTREAM_SMOKE_URL", matches = ".+")
    fun jetstreamDeliversFilteredPostsAndResumesFromCursor(): Unit = runBlocking {
        val endpoint = System.getenv("JETSTREAM_SMOKE_URL").replaceFirst(Regex("^https://"), "wss://")
        val client = JetstreamClient(JetstreamConfig(endpoint = endpoint, filter = JetstreamFilter(listOf("app.bsky.feed.post"))))
        val first = client.subscribe()
        val events = withTimeout(60_000) { first.events.take(50).toList() }
        val commits = events.filterIsInstance<JetstreamEvent.Commit>()
        assertTrue(commits.isNotEmpty())
        assertTrue(commits.all { it.collection == "app.bsky.feed.post" })
        val creates = commits.filter { it.operation == JetstreamOperation.CREATE }
        assertTrue(creates.all { it.record != null && it.cid != null })
        val times = events.map { it.timeUs }
        assertEquals(times.sorted(), times)
        val cursor = first.cursor.value!!
        val next = withTimeout(60_000) { client.subscribe(cursor).events.take(10).toList() }
        // A new subscription replays the cursor timestamp, because a saved time_us cannot say which
        // of the events sharing it were handled. Nothing older comes back.
        assertTrue(next.all { it.timeUs >= cursor })
        assertEquals(next.map { it.timeUs }.sorted(), next.map { it.timeUs })
        val replayed = next.filter { it.timeUs == cursor }
        assertTrue(events.last() in replayed, "the event at the cursor is delivered again by a new subscription")
        println("LIVE jetstream: ${events.size} events (${commits.size} post commits, ${creates.size} creates) time_us ${times.first()}..${times.last()}; resumed from $cursor -> ${next.size} events, ${replayed.size} at the cursor, first new=${next.firstOrNull { it.timeUs > cursor }?.timeUs}")
    }
}

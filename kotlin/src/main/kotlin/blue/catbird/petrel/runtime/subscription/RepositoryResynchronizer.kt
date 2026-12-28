@file:OptIn(blue.catbird.petrel.network.InternalPetrelApi::class)

package blue.catbird.petrel.runtime.subscription

import blue.catbird.petrel.core.cbor.CidV1
import blue.catbird.petrel.core.repo.CarRepo
import blue.catbird.petrel.core.repo.CommitDiffVerifier
import blue.catbird.petrel.core.repo.CommitDiffVerifier.CommitVerificationException
import blue.catbird.petrel.core.repo.CommitDiffVerifier.Reason
import blue.catbird.petrel.core.repo.RepoOp
import blue.catbird.petrel.core.types.DID
import blue.catbird.petrel.core.types.TID
import blue.catbird.petrel.generated.ComAtprotoSyncSubscribeReposCommit
import blue.catbird.petrel.generated.ComAtprotoSyncSubscribeReposMessageUnion
import blue.catbird.petrel.generated.ComAtprotoSyncSubscribeReposSync
import blue.catbird.petrel.network.NetworkOrigin
import blue.catbird.petrel.network.NetworkSecurityException
import blue.catbird.petrel.network.PublicNetworkHttpClient
import blue.catbird.petrel.network.SsrfHostPolicy
import io.ktor.client.HttpClient
import io.ktor.client.request.header
import io.ktor.client.request.prepareGet
import io.ktor.client.statement.bodyAsChannel
import io.ktor.http.HttpHeaders
import io.ktor.utils.io.ByteReadChannel
import io.ktor.utils.io.readAvailable
import kotlinx.coroutines.CancellationException
import kotlinx.coroutines.flow.Flow
import kotlinx.coroutines.flow.map
import kotlinx.coroutines.sync.Mutex
import kotlinx.coroutines.sync.withLock
import kotlinx.serialization.json.JsonElement
import kotlinx.serialization.json.JsonNull
import kotlinx.serialization.json.JsonObject
import kotlinx.serialization.json.JsonPrimitive
import java.io.ByteArrayOutputStream
import java.net.URI
import java.net.URLEncoder

/** Local tracked state for one synchronized repository (`path -> record CID`). */
data class TrackedRepository(
    val did: DID,
    val rev: String,
    val commitCid: CidV1,
    val dataCid: CidV1,
    val records: Map<String, CidV1>,
)

/** Result of processing one firehose event through [RepositoryResynchronizer]. */
sealed interface RepositoryResyncOutcome {
    /** A `#commit` matched local state and was verified and applied directly. */
    data class Applied(val repository: TrackedRepository) : RepositoryResyncOutcome

    /**
     * Desynchronization was detected, the full repository was fetched and verified, and
     * [replayedCommits] buffered `#commit`s were applied on top.
     */
    data class Resynchronized(val repository: TrackedRepository, val replayedCommits: Int) : RepositoryResyncOutcome

    /** A resynchronization fetch is already in flight for this DID; the event was buffered. */
    data object Buffered : RepositoryResyncOutcome

    /** The event was a rollback or stale revision (`rev <= tracked.rev`) and was ignored. */
    data object Ignored : RepositoryResyncOutcome
}

/** Errors produced during repository re-synchronization (`draft-holmgren-at-repository-04` §8.6). */
sealed class RepositoryResyncException(message: String, cause: Throwable? = null) : RuntimeException(message, cause) {
    /** Initial URL or a redirect target violated SSRF or transport security policy. */
    class SecurityViolation(message: String, cause: Throwable? = null) : RepositoryResyncException(message, cause)

    /** Fetching `com.atproto.sync.getRepo` failed. */
    class FetchFailed(message: String, cause: Throwable? = null) : RepositoryResyncException(message, cause)

    /** CAR, commit signature, MST, or revision verification failed. */
    class VerificationFailed(message: String, cause: Throwable? = null) : RepositoryResyncException(message, cause)

    /** Too many `#commit` events arrived for [did] while a fetch was in flight. */
    class BufferOverflow(val did: DID, val limit: Int) :
        RepositoryResyncException("Resynchronization commit buffer overflow for $did (limit $limit)")

    /** Re-synchronization could not converge to a consistent repository state. */
    class ResynchronizationRequired(message: String, cause: Throwable? = null) : RepositoryResyncException(message, cause)
}

/** Resolves an account's signing key (`did:key` or multikey) for commit/sync verification. */
fun interface SigningKeyResolver {
    suspend fun resolveSigningKey(did: DID, forceRefresh: Boolean): String
}

/** Resolves the canonical repository host (PDS) URL for a DID when the direct upstream fails. */
fun interface CanonicalHostResolver {
    suspend fun resolveCanonicalHost(did: DID): String?
}

/** Injectable fetcher for full-repository CAR exports (`com.atproto.sync.getRepo`). */
fun interface RepositoryResyncFetcher {
    suspend fun fetchRepository(did: DID, upstream: String?): ByteArray
}

/**
 * HTTP [RepositoryResyncFetcher] that prefers the direct upstream, follows up to [maxRedirects]
 * HTTP redirects while applying SSRF validation to every hop, and optionally falls back to
 * [canonicalHostResolver] on non-security fetch failures.
 *
 * When [httpClient] is omitted, uses [PublicNetworkHttpClient] (with DNS-level SSRF filtering,
 * no proxies, and automatic redirects disabled so every redirect target is validated here).
 */
class HttpRepositoryResyncFetcher(
    private val httpClient: HttpClient? = null,
    private val maxRedirects: Int = DEFAULT_MAX_REDIRECTS,
    private val maxCarBytes: Int = DEFAULT_MAX_CAR_BYTES,
    private val allowLoopback: Boolean = false,
    private val canonicalHostResolver: CanonicalHostResolver? = null,
) : RepositoryResyncFetcher {

    private val client: HttpClient by lazy {
        // Always disable automatic redirects on injected clients so every hop passes validateRedirect.
        httpClient?.config {
            followRedirects = false
            expectSuccess = false
        } ?: PublicNetworkHttpClient.create(allowDevelopmentLoopback = allowLoopback)
    }

    private sealed interface FetchStep {
        data class Redirect(val location: String) : FetchStep
        data class Body(val bytes: ByteArray) : FetchStep
    }

    override suspend fun fetchRepository(did: DID, upstream: String?): ByteArray {
        var lastError: Throwable? = null

        if (upstream != null) {
            try {
                return fetchFromOrigin(upstream, did)
            } catch (e: RepositoryResyncException.SecurityViolation) {
                // Never fall back past an SSRF or redirect security violation.
                throw e
            } catch (e: CancellationException) {
                throw e
            } catch (e: Throwable) {
                lastError = e
            }
        }

        val canonicalHost = canonicalHostResolver?.resolveCanonicalHost(did)
        if (canonicalHost != null) {
            val sameOrigin = upstream != null &&
                runCatching { httpOriginFromSubscriptionUrl(upstream) }.getOrNull() ==
                runCatching { httpOriginFromSubscriptionUrl(canonicalHost) }.getOrNull()
            if (!sameOrigin) {
                return fetchFromOrigin(canonicalHost, did)
            }
        }

        when (lastError) {
            is RepositoryResyncException -> throw lastError
            null -> throw RepositoryResyncException.FetchFailed("No upstream or canonical host available for $did")
            else -> throw RepositoryResyncException.FetchFailed(lastError.message ?: "getRepo fetch failed", lastError)
        }
    }

    private suspend fun fetchFromOrigin(baseUrl: String, did: DID): ByteArray {
        var currentUrl = buildGetRepoUrl(baseUrl, did)
        validateHttpUrl(currentUrl, allowLoopback = allowLoopback)

        val redirects = maxRedirects.coerceAtLeast(0)
        for (hop in 0..redirects) {
            val step = try {
                client.prepareGet(currentUrl) {
                    header(HttpHeaders.Accept, "application/vnd.ipld.car")
                }.execute { response ->
                    val actualUrl = response.call.request.url.toString()
                    if (actualUrl != currentUrl) {
                        validateRedirect(fromUrl = currentUrl, toUrl = actualUrl, allowLoopback = allowLoopback)
                    }

                    val status = response.status.value
                    val location = response.headers[HttpHeaders.Location]
                    if (isRedirectStatus(status) && location != null) {
                        return@execute FetchStep.Redirect(location)
                    }

                    if (status != 200) {
                        throw RepositoryResyncException.FetchFailed("getRepo returned HTTP $status")
                    }

                    val announcedLength = response.headers[HttpHeaders.ContentLength]?.toLongOrNull()
                    if (announcedLength != null && announcedLength > maxCarBytes.toLong()) {
                        throw RepositoryResyncException.FetchFailed("getRepo response exceeds maxCarBytes ($maxCarBytes)")
                    }

                    FetchStep.Body(readChannelBounded(response.bodyAsChannel(), maxCarBytes))
                }
            } catch (e: RepositoryResyncException) {
                throw e
            } catch (e: CancellationException) {
                throw e
            } catch (e: NetworkSecurityException) {
                throw RepositoryResyncException.SecurityViolation(e.message ?: "Blocked by network security policy", e)
            } catch (e: Throwable) {
                if (isSecurityMessage(e)) {
                    throw RepositoryResyncException.SecurityViolation(e.message ?: "Blocked by SSRF policy", e)
                }
                throw RepositoryResyncException.FetchFailed("getRepo request failed: ${e.message}", e)
            }

            when (step) {
                is FetchStep.Redirect -> {
                    if (hop >= redirects) {
                        throw RepositoryResyncException.SecurityViolation("Redirect limit exceeded ($redirects)")
                    }
                    val resolved = resolveRedirectUrl(currentUrl, step.location)
                    validateRedirect(fromUrl = currentUrl, toUrl = resolved, allowLoopback = allowLoopback)
                    currentUrl = resolved
                }
                is FetchStep.Body -> return step.bytes
            }
        }

        throw RepositoryResyncException.SecurityViolation("Redirect limit exceeded ($redirects)")
    }

    private suspend fun readChannelBounded(channel: ByteReadChannel, maxBytes: Int): ByteArray {
        val limit = maxBytes.coerceAtLeast(0)
        val out = ByteArrayOutputStream(minOf(limit, 8192))
        val buf = ByteArray(16 * 1024)
        var total = 0
        while (!channel.isClosedForRead) {
            val n = channel.readAvailable(buf, 0, buf.size)
            if (n < 0) break
            if (n > 0) {
                if (n > limit - total) {
                    throw RepositoryResyncException.FetchFailed("getRepo response exceeds maxCarBytes ($maxBytes)")
                }
                out.write(buf, 0, n)
                total += n
            }
        }
        return out.toByteArray()
    }

    companion object {
        const val DEFAULT_MAX_REDIRECTS = 5
        const val DEFAULT_MAX_CAR_BYTES = 128 * 1024 * 1024

        /** Converts a `wss://`/`ws://`/`https://`/`http://` subscription or service URL to its HTTP(S) base. */
        fun httpOriginFromSubscriptionUrl(rawUrl: String): String {
            val uri = try {
                URI(rawUrl)
            } catch (e: Exception) {
                throw RepositoryResyncException.SecurityViolation("Malformed URL: $rawUrl", e)
            }
            val scheme = when (uri.scheme?.lowercase()) {
                "wss" -> "https"
                "ws" -> "http"
                "https" -> "https"
                "http" -> "http"
                else -> throw RepositoryResyncException.SecurityViolation("Unsupported URL scheme '${uri.scheme}'")
            }
            val host = uri.host?.takeIf { it.isNotEmpty() }
                ?: throw RepositoryResyncException.SecurityViolation("URL has no host: $rawUrl")
            val rawPath = uri.rawPath ?: ""
            val xrpcIdx = rawPath.indexOf("/xrpc/")
            val basePath = (if (xrpcIdx >= 0) rawPath.substring(0, xrpcIdx) else rawPath).trimEnd('/')
            val portSuffix = if (uri.port != -1) ":${uri.port}" else ""
            val authorityHost = if (':' in host && !host.startsWith("[")) "[$host]" else host
            return "$scheme://$authorityHost$portSuffix$basePath"
        }

        /** Builds `<origin>/xrpc/com.atproto.sync.getRepo?did=<did>`. */
        fun buildGetRepoUrl(baseUrl: String, did: DID): String {
            val origin = httpOriginFromSubscriptionUrl(baseUrl)
            val encodedDid = URLEncoder.encode(did.value, Charsets.UTF_8.name())
            return "$origin/xrpc/com.atproto.sync.getRepo?did=$encodedDid"
        }

        internal fun validateHttpUrl(url: String, allowLoopback: Boolean) {
            val origin = NetworkOrigin.parse(url)
                ?: throw RepositoryResyncException.SecurityViolation("Malformed URL: $url")
            if (origin.scheme != "https" && origin.scheme != "http") {
                throw RepositoryResyncException.SecurityViolation("Unsupported URL scheme '${origin.scheme}' in $url")
            }
            val userInfo = runCatching { URI(url).rawUserInfo }.getOrNull()
            if (!userInfo.isNullOrEmpty()) {
                throw RepositoryResyncException.SecurityViolation("URL must not contain credentials")
            }
            val isLocal = SsrfHostPolicy.isLoopbackHost(origin.host)
            if (isLocal && !allowLoopback) {
                throw RepositoryResyncException.SecurityViolation("Loopback target is not permitted: $url")
            }
            if (origin.scheme == "http" && !isLocal) {
                throw RepositoryResyncException.SecurityViolation("Cleartext HTTP is only permitted for loopback targets: $url")
            }
            if (SsrfHostPolicy.isBlockedTargetHost(origin.host, allowLoopback = allowLoopback)) {
                throw RepositoryResyncException.SecurityViolation("Blocked private or reserved SSRF target: $url")
            }
        }

        internal fun validateRedirect(fromUrl: String, toUrl: String, allowLoopback: Boolean) {
            val fromOrigin = NetworkOrigin.parse(fromUrl)
                ?: throw RepositoryResyncException.SecurityViolation("Malformed origin URL: $fromUrl")
            val toOrigin = NetworkOrigin.parse(toUrl)
                ?: throw RepositoryResyncException.SecurityViolation("Malformed redirect URL: $toUrl")
            val fromIsLoopback = SsrfHostPolicy.isLoopbackHost(fromOrigin.host)
            val toIsLoopback = SsrfHostPolicy.isLoopbackHost(toOrigin.host)
            if (!fromIsLoopback && toIsLoopback) {
                throw RepositoryResyncException.SecurityViolation("Remote request cannot redirect to loopback host: $toUrl")
            }
            validateHttpUrl(toUrl, allowLoopback = allowLoopback && fromIsLoopback)
        }

        private fun resolveRedirectUrl(currentUrl: String, location: String): String = try {
            val resolved = URI(currentUrl).resolve(location)
            // Strip any fragment component without re-encoding percent-escaped query parameters.
            resolved.toASCIIString().substringBefore('#')
        } catch (e: Exception) {
            throw RepositoryResyncException.SecurityViolation("Invalid redirect location: $location", e)
        }

        private fun isRedirectStatus(status: Int): Boolean =
            status == 301 || status == 302 || status == 303 || status == 307 || status == 308

        private fun isSecurityMessage(error: Throwable): Boolean =
            error.message?.contains("outside the permitted network scope", ignoreCase = true) == true
    }
}

/**
 * Opt-in, per-DID firehose repository synchronizer implementing
 * `draft-holmgren-at-repository-04` §8.6.
 */
class RepositoryResynchronizer(
    val upstream: String? = null,
    private val fetcher: RepositoryResyncFetcher = HttpRepositoryResyncFetcher(),
    private val keyResolver: SigningKeyResolver,
    private val maxBufferedCommits: Int = DEFAULT_MAX_BUFFERED_COMMITS,
    private val maxResyncRounds: Int = DEFAULT_MAX_RESYNC_ROUNDS,
    private val maxCarBytes: Int = HttpRepositoryResyncFetcher.DEFAULT_MAX_CAR_BYTES,
) {
    private class InFlightResync(
        val bufferedCommits: ArrayDeque<ComAtprotoSyncSubscribeReposCommit> = ArrayDeque(),
        var minSyncRev: String? = null,
    )

    private val mutex = Mutex()
    private val tracked = HashMap<DID, TrackedRepository>()
    private val inFlight = HashMap<DID, InFlightResync>()

    /** Pre-seeds locally tracked repository state (for example restored from durable storage). */
    suspend fun seed(repository: TrackedRepository) {
        mutex.withLock {
            tracked[repository.did] = repository
        }
    }

    /** Returns the currently tracked state for [did], if any. */
    suspend fun repository(did: DID): TrackedRepository? = mutex.withLock { tracked[did] }

    /**
     * Processes a decoded firehose event union. Non-repository events (`Identity`, `Account`,
     * `Info`, `Unexpected`, `Error`) return `null`.
     */
    suspend fun handleEvent(
        event: ComAtprotoSyncSubscribeReposMessageUnion,
        fallbackUpstream: String? = null,
    ): RepositoryResyncOutcome? = when (event) {
        is ComAtprotoSyncSubscribeReposMessageUnion.Commit -> handleCommit(event.value, fallbackUpstream)
        is ComAtprotoSyncSubscribeReposMessageUnion.Sync -> handleSync(event.value, fallbackUpstream)
        else -> null
    }

    /** Processes a `#commit` event per draft §8.5 and §8.6. */
    suspend fun handleCommit(
        event: ComAtprotoSyncSubscribeReposCommit,
        fallbackUpstream: String? = null,
    ): RepositoryResyncOutcome {
        val effectiveUpstream = upstream ?: fallbackUpstream

        // If a resync fetch is already in flight for this DID, buffer immediately (§8.6).
        if (bufferIfInFlight(event)) {
            return RepositoryResyncOutcome.Buffered
        }

        // Verify cryptographic signature and diff inversion BEFORE triggering any network fetch
        // (§8.5 steps 1-4 before step 6).
        val verified = verifyCommitWithRefresh(event)
        val eventTid = parseTid(event.rev, "commit rev")
        val eventPrevData = extractPrevDataCid(event.prevData)

        var needsResync = false
        val directOutcome: RepositoryResyncOutcome? = mutex.withLock {
            // Re-check in case another coroutine started resync while we verified this commit.
            val existingInFlight = inFlight[event.repo]
            if (existingInFlight != null) {
                if (existingInFlight.bufferedCommits.size >= maxBufferedCommits) {
                    throw RepositoryResyncException.BufferOverflow(event.repo, maxBufferedCommits)
                }
                existingInFlight.bufferedCommits.addLast(event)
                return@withLock RepositoryResyncOutcome.Buffered
            }

            val current = tracked[event.repo]
            if (current != null) {
                val trackedTid = parseTid(current.rev, "tracked rev")
                // §8.5 step 5: non-increasing rev MUST be ignored.
                if (eventTid <= trackedTid) {
                    return@withLock RepositoryResyncOutcome.Ignored
                }
                // §8.5 step 6: prevData matches tracked MST root -> apply directly.
                if (eventPrevData == current.dataCid) {
                    val updatedRecords = applyOps(current.records, verified.ops)
                    val updated = TrackedRepository(
                        did = event.repo,
                        rev = verified.commit.rev.value,
                        commitCid = verified.commit.cid,
                        dataCid = verified.commit.dataCid,
                        records = updatedRecords,
                    )
                    tracked[event.repo] = updated
                    return@withLock RepositoryResyncOutcome.Applied(updated)
                }
            } else if (eventPrevData == null || eventPrevData == CANONICAL_EMPTY_MST_CID) {
                val created = TrackedRepository(
                    did = event.repo,
                    rev = verified.commit.rev.value,
                    commitCid = verified.commit.cid,
                    dataCid = verified.commit.dataCid,
                    records = applyOps(emptyMap(), verified.ops),
                )
                tracked[event.repo] = created
                return@withLock RepositoryResyncOutcome.Applied(created)
            }

            // Desynchronized -> begin §8.6 resync, queuing this commit so a slightly behind cached
            // upstream snapshot can still replay it cleanly.
            val state = InFlightResync()
            state.bufferedCommits.addLast(event)
            inFlight[event.repo] = state
            needsResync = true
            null
        }

        if (!needsResync) {
            return directOutcome!!
        }
        return runResync(event.repo, effectiveUpstream)
    }

    /** Processes a `#sync` event per draft §8.4.3 and §8.6. */
    suspend fun handleSync(
        event: ComAtprotoSyncSubscribeReposSync,
        fallbackUpstream: String? = null,
    ): RepositoryResyncOutcome {
        val effectiveUpstream = upstream ?: fallbackUpstream

        // §8.4.3: always verify the signed commit object first.
        val verified = verifySyncWithRefresh(event)
        val eventTid = parseTid(event.rev, "sync rev")

        var needsResync = false
        val immediate: RepositoryResyncOutcome? = mutex.withLock {
            val current = tracked[event.did]
            if (current != null) {
                val trackedTid = parseTid(current.rev, "tracked rev")
                // §8.4.3: `#sync` with rev <= tracked rev is a rollback and MUST be ignored.
                if (eventTid <= trackedTid) {
                    return@withLock RepositoryResyncOutcome.Ignored
                }
                if (verified.cid == current.commitCid && verified.dataCid == current.dataCid) {
                    return@withLock RepositoryResyncOutcome.Ignored
                }
            }

            val existing = inFlight[event.did]
            if (existing != null) {
                val prevTid = existing.minSyncRev?.let { runCatching { TID.parse(it) }.getOrNull() }
                if (prevTid == null || eventTid > prevTid) {
                    existing.minSyncRev = event.rev
                }
                return@withLock RepositoryResyncOutcome.Buffered
            }

            inFlight[event.did] = InFlightResync(minSyncRev = event.rev)
            needsResync = true
            null
        }

        if (!needsResync) {
            return immediate!!
        }
        return runResync(event.did, effectiveUpstream)
    }

    private suspend fun bufferIfInFlight(event: ComAtprotoSyncSubscribeReposCommit): Boolean = mutex.withLock {
        val existing = inFlight[event.repo] ?: return@withLock false
        if (existing.bufferedCommits.size >= maxBufferedCommits) {
            throw RepositoryResyncException.BufferOverflow(event.repo, maxBufferedCommits)
        }
        existing.bufferedCommits.addLast(event)
        true
    }

    private suspend fun runResync(did: DID, effectiveUpstream: String?): RepositoryResyncOutcome {
        var completed = false
        try {
            var totalReplayed = 0
            val rounds = maxResyncRounds.coerceAtLeast(1)

            for (round in 0 until rounds) {
                val trackedTid = mutex.withLock {
                    tracked[did]?.let { parseTid(it.rev, "tracked rev") }
                }

                val carBytes = fetcher.fetchRepository(did, effectiveUpstream)
                var candidate = verifyFullRepoCar(did, carBytes, trackedTid)

                var needsAnotherRound = false
                while (true) {
                    val batch: List<ComAtprotoSyncSubscribeReposCommit> = mutex.withLock {
                        val state = inFlight[did]
                            ?: throw RepositoryResyncException.ResynchronizationRequired("Missing in-flight resync for $did")
                        if (state.bufferedCommits.isEmpty()) {
                            val candidateTid = parseTid(candidate.rev, "candidate rev")
                            val minTid = state.minSyncRev?.let { runCatching { TID.parse(it) }.getOrNull() }
                            if (minTid != null && candidateTid < minTid) {
                                needsAnotherRound = true
                                emptyList()
                            } else {
                                tracked[did] = candidate
                                inFlight.remove(did)
                                completed = true
                                return RepositoryResyncOutcome.Resynchronized(candidate, totalReplayed)
                            }
                        } else {
                            val drained = ArrayList(state.bufferedCommits)
                            state.bufferedCommits.clear()
                            drained
                        }
                    }

                    if (needsAnotherRound) break

                    for (index in batch.indices) {
                        val buffered = batch[index]
                        val bufferedTid = parseTid(buffered.rev, "buffered rev")
                        val candidateTid = parseTid(candidate.rev, "candidate rev")
                        if (bufferedTid <= candidateTid) continue

                        val verified = verifyCommitWithRefresh(buffered)
                        val bufferedPrevData = extractPrevDataCid(buffered.prevData)
                        if (bufferedPrevData != candidate.dataCid) {
                            mutex.withLock {
                                val state = inFlight[did]
                                if (state != null) {
                                    for (i in batch.lastIndex downTo index) {
                                        state.bufferedCommits.addFirst(batch[i])
                                    }
                                }
                            }
                            needsAnotherRound = true
                            break
                        }

                        candidate = TrackedRepository(
                            did = candidate.did,
                            rev = verified.commit.rev.value,
                            commitCid = verified.commit.cid,
                            dataCid = verified.commit.dataCid,
                            records = applyOps(candidate.records, verified.ops),
                        )
                        totalReplayed += 1
                    }

                    if (needsAnotherRound) break
                }

                if (!needsAnotherRound || round + 1 >= rounds) break
            }

            throw RepositoryResyncException.ResynchronizationRequired(
                "Repository $did did not converge after $rounds resynchronization round(s)",
            )
        } finally {
            if (!completed) {
                mutex.withLock { inFlight.remove(did) }
            }
        }
    }

    private suspend fun verifyCommitWithRefresh(
        event: ComAtprotoSyncSubscribeReposCommit,
    ): CommitDiffVerifier.VerifiedCommit {
        var lastError: Throwable? = null
        for (forceRefresh in listOf(false, true)) {
            val key = try {
                keyResolver.resolveSigningKey(event.repo, forceRefresh)
            } catch (e: CancellationException) {
                throw e
            } catch (e: Throwable) {
                throw RepositoryResyncException.VerificationFailed("Key resolution failed for ${event.repo}: ${e.message}", e)
            }
            try {
                return event.verify(key)
            } catch (e: CommitVerificationException) {
                if (e.reason == Reason.BAD_SIGNATURE && !forceRefresh) {
                    lastError = e
                    continue
                }
                throw RepositoryResyncException.VerificationFailed(e.message ?: "Commit verification failed", e)
            }
        }
        throw RepositoryResyncException.VerificationFailed(lastError?.message ?: "Commit signature invalid", lastError)
    }

    private suspend fun verifySyncWithRefresh(event: ComAtprotoSyncSubscribeReposSync): CarRepo.RepoCommit {
        var lastError: Throwable? = null
        for (forceRefresh in listOf(false, true)) {
            val key = try {
                keyResolver.resolveSigningKey(event.did, forceRefresh)
            } catch (e: CancellationException) {
                throw e
            } catch (e: Throwable) {
                throw RepositoryResyncException.VerificationFailed("Key resolution failed for ${event.did}: ${e.message}", e)
            }
            try {
                return event.verify(key)
            } catch (e: CommitVerificationException) {
                if (e.reason == Reason.BAD_SIGNATURE && !forceRefresh) {
                    lastError = e
                    continue
                }
                throw RepositoryResyncException.VerificationFailed(e.message ?: "Sync verification failed", e)
            }
        }
        throw RepositoryResyncException.VerificationFailed(lastError?.message ?: "Sync signature invalid", lastError)
    }

    private suspend fun verifyFullRepoCar(
        expectedDid: DID,
        carBytes: ByteArray,
        trackedTid: TID?,
    ): TrackedRepository {
        if (carBytes.isEmpty() || carBytes.size > maxCarBytes) {
            throw RepositoryResyncException.VerificationFailed("CAR size out of bounds (${carBytes.size} bytes)")
        }
        val archive = try {
            CarRepo.readCar(carBytes, verifyBlockHashes = true)
        } catch (e: IllegalArgumentException) {
            throw RepositoryResyncException.VerificationFailed("Invalid CAR: ${e.message}", e)
        }
        val commitBytes = archive.blocks[archive.rootCid]
            ?: throw RepositoryResyncException.VerificationFailed("CAR missing root commit block ${archive.rootCid}")
        val commit = try {
            CarRepo.parseCommit(archive.rootCid, commitBytes, verifyCid = false)
        } catch (e: IllegalArgumentException) {
            throw RepositoryResyncException.VerificationFailed("Invalid commit block: ${e.message}", e)
        }
        if (commit.did != expectedDid) {
            throw RepositoryResyncException.VerificationFailed("CAR commit DID ${commit.did} differs from expected $expectedDid")
        }

        // Verify signature with one forced key refresh on mismatch (§8.5).
        var signatureValid = false
        for (forceRefresh in listOf(false, true)) {
            val key = try {
                keyResolver.resolveSigningKey(expectedDid, forceRefresh)
            } catch (e: CancellationException) {
                throw e
            } catch (e: Throwable) {
                throw RepositoryResyncException.VerificationFailed("Key resolution failed for $expectedDid: ${e.message}", e)
            }
            if (commit.verifySignature(key)) {
                signatureValid = true
                break
            }
        }
        if (!signatureValid) {
            throw RepositoryResyncException.VerificationFailed("Invalid commit signature in fetched CAR for $expectedDid")
        }

        if (trackedTid != null && commit.rev < trackedTid) {
            throw RepositoryResyncException.VerificationFailed(
                "Fetched repository rev ${commit.rev.value} is older than tracked rev ${trackedTid.value}",
            )
        }

        // Walk the canonical MST to rebuild path -> CID without strict record-body blob rejection (§3.3).
        val entries = try {
            CarRepo.walkMst(commit.dataCid, archive.blocks)
        } catch (e: IllegalArgumentException) {
            throw RepositoryResyncException.VerificationFailed("Invalid MST in fetched CAR: ${e.message}", e)
        }
        val records = LinkedHashMap<String, CidV1>(entries.size)
        for (entry in entries) {
            if (records.put(entry.key, entry.cid) != null) {
                throw RepositoryResyncException.VerificationFailed("Duplicate MST path ${entry.key}")
            }
        }

        return TrackedRepository(
            did = commit.did,
            rev = commit.rev.value,
            commitCid = commit.cid,
            dataCid = commit.dataCid,
            records = records,
        )
    }

    private fun parseTid(value: String, label: String): TID = try {
        TID.parse(value)
    } catch (e: IllegalArgumentException) {
        throw RepositoryResyncException.VerificationFailed("Invalid $label: $value", e)
    }

    private fun extractPrevDataCid(element: JsonElement?): CidV1? {
        if (element == null || element is JsonNull) return null
        val text = ((element as? JsonObject)?.get("\$link") as? JsonPrimitive)
            ?.takeIf { it.isString }
            ?.content
            ?: throw RepositoryResyncException.VerificationFailed("prevData is not a CID link")
        return try {
            CidV1.parse(text)
        } catch (e: IllegalArgumentException) {
            throw RepositoryResyncException.VerificationFailed("Invalid prevData CID: ${e.message}", e)
        }
    }

    private fun applyOps(current: Map<String, CidV1>, ops: List<RepoOp>): Map<String, CidV1> {
        val next = LinkedHashMap(current)
        for (op in ops) {
            when (op.action) {
                RepoOp.Action.CREATE, RepoOp.Action.UPDATE -> next[op.path] = op.cid!!
                RepoOp.Action.DELETE -> next.remove(op.path)
            }
        }
        return next
    }

    companion object {
        const val DEFAULT_MAX_BUFFERED_COMMITS = 1024
        const val DEFAULT_MAX_RESYNC_ROUNDS = 2
        val CANONICAL_EMPTY_MST_CID: CidV1 = CidV1.parse("bafyreie5737gdxlw5i64vzichcalba3z2v5n6icifvx5xytvske7mr3hpm")
    }
}

/**
 * Output of [withRepositoryResynchronization]: the decoded firehose message paired with its
 * synchronization outcome (`null` for non-repository events).
 */
data class ResynchronizedFirehoseEvent(
    val event: ComAtprotoSyncSubscribeReposMessageUnion,
    val resync: RepositoryResyncOutcome?,
)

/**
 * Opt-in flow operator that applies [resynchronizer] to `#commit` and `#sync` events from a
 * `com.atproto.sync.subscribeRepos` stream (such as [subscribeReposResilient]).
 *
 * Existing firehose consumers that do not apply this operator keep their exact behaviour.
 */
fun Flow<ComAtprotoSyncSubscribeReposMessageUnion>.withRepositoryResynchronization(
    resynchronizer: RepositoryResynchronizer,
    fallbackUpstream: String? = null,
): Flow<ResynchronizedFirehoseEvent> = map { event ->
    val outcome = resynchronizer.handleEvent(event, fallbackUpstream)
    ResynchronizedFirehoseEvent(event = event, resync = outcome)
}

# Petrel for Kotlin

Petrel provides generated Kotlin clients for AT Protocol XRPC endpoints and Bluesky Lexicons. The JVM build targets Java 17 and Kotlin language level 2.2. Applications can use the generated client for public reads, sign in directly with AT Protocol OAuth, or connect through a confidential gateway.

## Build from source

From this checkout, run `cd kotlin && ./gradlew test jar`. The SDK JAR is written to `kotlin/build/libs/`. For a Gradle application, include the SDK as a composite build so Gradle resolves its transitive dependencies.

```kotlin
// settings.gradle.kts in the consuming application
dependencyResolutionManagement {
    repositories {
        mavenCentral()
        google()
    }
}
includeBuild("../Petrel/kotlin")
```

```kotlin
// build.gradle.kts in the consuming module
dependencies {
    implementation("blue.catbird:petrel-kotlin")
}
```

The optional Ozone module provides typed moderation-service endpoints such as `client.tools.ozone.inbox.listNotifications(...)`. With the composite build above, add `implementation("blue.catbird:petrel-ozone-kotlin")` and import the namespace and endpoint from `blue.catbird.petrel.generated`. Both modules use the same client, session and transport. [Ozone schema manifest](../generator/manifests/petrel-ozone.json)

For integration testing with a local Maven repository, run `./gradlew publishToMavenLocal` from `kotlin/`. Add `mavenLocal()`, `mavenCentral()`, and `google()` to the consuming build’s dependency repositories and use `implementation("blue.catbird:petrel-kotlin:3.1.0")`. This version is the current Maven-artifact default in `kotlin/gradle.properties` (`petrelVersion=3.1.0`, published on its own cadence); composite builds (`includeBuild("../Petrel/kotlin")`) compile the current `main` tree (`3.3.0` + upstream Lexicon sync `#184`) directly. The publication includes Kotlin sources and the HTML API reference in the `javadoc` archive.

### secp256k1 native library

Petrel signs with K-256 (secp256k1) keys through bitcoin-core libsecp256k1, using ACINQ's `fr.acinq.secp256k1:secp256k1-kmp` 0.24.0 bindings (Apache 2.0). Repository commits, PLC operations, service-auth tokens and generated or imported K-256 keys depend on it. On desktop and server JVMs the published artifact pulls in the native library as a runtime dependency. The library ships for Linux x86_64 and aarch64 (glibc), macOS x86_64 and arm64, and Windows x86_64. Android apps exclude those desktop jars and add the Android library, which ships for arm64-v8a, armeabi-v7a, x86 and x86_64:

```kotlin
// build.gradle.kts in an Android application module
dependencies {
    implementation("blue.catbird:petrel-kotlin:3.1.0") {
        exclude(group = "fr.acinq.secp256k1", module = "secp256k1-kmp-jni-jvm-linux")
        exclude(group = "fr.acinq.secp256k1", module = "secp256k1-kmp-jni-jvm-darwin")
        exclude(group = "fr.acinq.secp256k1", module = "secp256k1-kmp-jni-jvm-mingw")
    }
    implementation("fr.acinq.secp256k1:secp256k1-kmp-jni-android:0.24.0")
}
```

On a platform without the native library, K-256 signing, key generation and private-key import throw `NativeSecp256k1UnavailableException`, which names the missing artifact. Petrel never falls back to software signing. K-256 verification, `did:key` decoding, every P-256 operation and application-managed signers work without the native library.

## Public XRPC query

```kotlin
import blue.catbird.petrel.client.ATProtoClient
import blue.catbird.petrel.core.types.ATIdentifier
import blue.catbird.petrel.generated.AppBskyActorGetProfileParameters
import blue.catbird.petrel.generated.getProfile

suspend fun displayName(handle: String): String? {
    val client = ATProtoClient("https://public.api.bsky.app")
    try {
        val response = client.app.bsky.actor.getProfile(
            AppBskyActorGetProfileParameters(actor = ATIdentifier.parse(handle))
        )
        check(response.responseCode == 200) { "Profile request failed (${response.responseCode})" }
        return response.data?.displayName
    } finally {
        client.close()
    }
}
```

Wrap a generated call in `withResponseMetadata { ... }` from `blue.catbird.petrel.network` to read its response headers alongside the result. The metadata includes the quota, remaining requests, reset timestamp and numeric `Retry-After` when the service supplies them. A 429 reaches the caller immediately. Bodyless GET and HEAD requests retry transient 5xx responses up to twice, with a fresh SDK-managed DPoP proof on each attempt. Cancelling the coroutine cancels the wait.

Use `xrpcPages(AppBskyFeedGetTimelineParameters(limit = 50), maxPages = 4, fetch = client.app.bsky.feed::getTimeline)` from `blue.catbird.petrel.network` to consume a cold Kotlin Flow of typed pages. Each collector starts from the supplied cursor. Collection stops at the requested limit, at an empty cursor, or when the service repeats a cursor.

When writing a repository record with a compare-and-swap condition, `ComAtprotoRepoPutRecordInput.swapRecord` accepts a prior CID. For an explicit JSON null use `swapRecordIsExplicitNull = true`. The default omits the field. Reading and copying an input preserves which form the caller sent.

For account-specific work in a multi-account app, `client.networkService.withDirectOAuthAccount(expectedDid) { ... }` binds the block to the active direct OAuth session. Each request signs for that session's personal data server. The scope fails if the selected account changes before the result reaches the caller.

## Direct OAuth

In a desktop application, bind an HTTP listener to the loopback address and open the authorization URL in the user's browser. Pass the exact callback URL received by the listener to the same configured client. Petrel pushes the authorization request, verifies the callback, and signs generated XRPC requests with the account's DPoP key.

```kotlin
import blue.catbird.petrel.auth.OAuthConfig
import blue.catbird.petrel.client.ATProtoClient
import blue.catbird.petrel.generated.getSession

suspend fun signIn(
    handle: String,
    callbackPort: Int,
    openBrowserAndAwaitCallback: suspend (String) -> String,
): String {
    val client = ATProtoClient()
    try {
        client.configureOAuth(OAuthConfig.loopback(port = callbackPort, path = "/callback"))
        val authorizeUrl = client.startOAuthFlow(handle)
        client.handleOAuthCallback(openBrowserAndAwaitCallback(authorizeUrl))
        val response = client.com.atproto.server.getSession()
        check(response.responseCode == 200) { "Session request failed (${response.responseCode})" }
        return requireNotNull(response.data).did.value
    } finally {
        client.close()
    }
}
```

For a hosted application, register client metadata and use `OAuthConfig.validated` with a matching redirect URI. Confidential clients can supply a private-key JWT signer or request signed assertions from a Client Assertion Backend. The default key and session stores live in memory. To restore sessions across launches, pass durable `DpopKeyStore` and `OAuthSessionStorage` implementations to `configureDirectOAuth`. Applications routing through a confidential OAuth gateway also support progressive scope upgrade and abandoned-upgrade recovery (`#167`), keeping the active session usable if a staged upgrade is cancelled or rejected before commit. [Client configuration](src/main/kotlin/blue/catbird/petrel/auth/OAuthConfig.kt) · [Client flow tests](src/test/kotlin/blue/catbird/petrel/auth/oauth/OAuthClientTest.kt)

## Protocol modules

| Capability | Implementation | Tests |
| --- | --- | --- |
| Identifiers | [DIDs, handles, AT URIs and record keys](src/main/kotlin/blue/catbird/petrel/core/types/ATProtoTypes.kt) | [Official vectors](src/test/kotlin/blue/catbird/petrel/interop/OfficialInteropVectorsTest.kt) |
| Bluesky helpers | [Rich text, moderation and agent](src/main/kotlin/blue/catbird/petrel/bsky) | [Helper suites](src/test/kotlin/blue/catbird/petrel/bsky) |
| Lexicon and XRPC | [Generator](../KOTLIN_GENERATOR.md) and [generated clients](src/main/kotlin/blue/catbird/petrel/generated) | [Wire compatibility](src/test/kotlin/blue/catbird/petrel/serialization/WireCompatibilityTest.kt) |
| Identity | [Handle and DID resolution](src/main/kotlin/blue/catbird/petrel/identity) | [Identity resolution suite](src/test/kotlin/blue/catbird/petrel/identity/IdentityResolutionTest.kt) |
| Streaming | [Reconnecting firehose and label subscriptions, CBOR frames](src/main/kotlin/blue/catbird/petrel/runtime/subscription) and [Jetstream client](src/main/kotlin/blue/catbird/petrel/jetstream) | [Frame suite](src/test/kotlin/blue/catbird/petrel/runtime/subscription/CborFramesTest.kt), [loopback socket tests](src/test/kotlin/blue/catbird/petrel/runtime/subscription/ResilientFirehoseTest.kt), [Jetstream tests](src/test/kotlin/blue/catbird/petrel/jetstream/JetstreamClientTest.kt) and [live smoke tests](src/test/kotlin/blue/catbird/petrel/jetstream/StreamingLiveSmokeTest.kt) |
| Service auth | [JWT signing and verification](src/main/kotlin/blue/catbird/petrel/auth/service) | [Service JWT vectors and policy tests](src/test/kotlin/blue/catbird/petrel/auth/service/ServiceAuthTest.kt) |
| Cryptography | [P-256 and secp256k1 keys and signatures](src/main/kotlin/blue/catbird/petrel/core/crypto) | [Official vectors](src/test/kotlin/blue/catbird/petrel/interop/OfficialInteropVectorsTest.kt) |
| Repositories | [CAR and Merkle search trees](src/main/kotlin/blue/catbird/petrel/core/repo) | [Official vectors](src/test/kotlin/blue/catbird/petrel/interop/OfficialInteropVectorsTest.kt) |
| PLC directory | [Operations, audit logs and directory client](src/main/kotlin/blue/catbird/petrel/plc) | [PLC vectors and directory client tests](src/test/kotlin/blue/catbird/petrel/plc/PlcVectorsAndAuditTest.kt) |
| OAuth server | [Embeddable authorization server](src/main/kotlin/blue/catbird/petrel/oauth/server) and [permission scopes](src/main/kotlin/blue/catbird/petrel/oauth/scopes) | [Server flows](src/test/kotlin/blue/catbird/petrel/oauth/server/OAuthAuthorizationServerTest.kt) and [upstream scope corpus](src/test/kotlin/blue/catbird/petrel/oauth/scopes/UpstreamOAuthScopesTest.kt) |

## Subscribe to event streams

`client.com.atproto.sync.subscribeReposResilient(cursor, hostOverride, options)` follows the repository firehose and `client.com.atproto.label.subscribeLabelsResilient(...)` follows a labeler. Both return a `ResilientSubscription`: collect `events` for typed messages, read `cursor` for the `seq` of the last event handed to your collector, and watch `connectionState` for connects, reconnects and failures.

```kotlin
val sync = ATProtoClient("https://bsky.network").com.atproto.sync
val firehose = sync.subscribeReposResilient(cursor = savedCursor)
firehose.events.collect { event ->
    if (event is ComAtprotoSyncSubscribeReposMessageUnion.Commit) handle(event.value)
    saveCursor(firehose.cursor.value)
}
```

The stream reconnects after a socket error, a clean close, `ConsumerTooSlow`, or no frame for `StreamOptions.idleTimeout` (60 s for the firehose; off for labelers, which can be quiet). Each reconnect waits a capped exponential delay with jitter (`ReconnectPolicy`: 1 s doubling to 30 s, plus or minus 20 %, unlimited attempts unless `maxConsecutiveFailures` is set) and resumes with `cursor=<last seq>`. Events whose `seq` is not greater than the cursor are dropped, so a resume never repeats or reorders events. `#info` frames such as `OutdatedCursor` are delivered as `Info` events. The flow fails with `StreamErrorFrameException` on `FutureCursor` or any other error frame, with `CborLimitExceeded` on a frame over `CborLimits.maxFrameBytes` (5 MiB / 5,242,880 bytes by default, with `#commit` `blocks` capped at 2 MiB and floating-point values rejected anywhere in event-stream frames per `draft-holmgren-at-repository-04`) or over the decode budget, and with `StreamRetriesExhaustedException` when the policy gives up. Cancelling the collector closes the socket. If the collector throws while handling an event, the cursor reverts to the previous event. The non-reconnecting `subscribeRepos` and `subscribeLabels` functions remain for callers that manage their own connections.

`JetstreamClient(JetstreamConfig(filter = JetstreamFilter(wantedCollections = listOf("app.bsky.feed.post"))))` follows a [Jetstream](https://github.com/bluesky-social/jetstream) `/subscribe` endpoint (default `wss://jetstream2.us-east.bsky.network/subscribe`). `subscribe(cursor)` returns a `JetstreamSubscription` with the same reconnect and backoff rules, where the cursor is the event's `time_us`. Unlike a firehose `seq`, `time_us` is a timestamp that several events can share, and Jetstream replays the cursor timestamp inclusively. So the subscription remembers which events it delivered at the cursor: a reconnect drops those and delivers the others at the same timestamp. A new subscription started from a saved cursor cannot know which events at that timestamp were handled, so it delivers all of them again; make the handler idempotent for that one timestamp. Events are `JetstreamEvent.Commit` (operation, collection, rkey, rev, record JSON and CID), `Identity`, `Account`, or `Unrecognized` for kinds this client does not know. `JetstreamFilter` takes up to 100 collections (NSIDs or `prefix.*`), up to 10,000 DIDs and an optional server-side `maxMessageSizeBytes`. With `requireHello = true` the client sends an `options_update` message on every connect; `updateOptions(filter)` changes the filter on the live socket and for later reconnects. Frames over `maxFrameBytes` (2 MiB by default) or that are not Jetstream JSON end the stream.

Both clients accept only `wss://` (or `ws://` to loopback) and reject private and loopback targets unless allowed. By default they use the SDK's own WebSocket client ([RFC 6455](https://www.rfc-editor.org/rfc/rfc6455), no extensions or subprotocols) on the platform's sockets. It resolves the host once through the same address check as the HTTP client, dials the vetted answers in order (IPv4 first) without a proxy, and never looks the name up again. TLS comes from the platform `SSLSocketFactory`: TLS 1.3 where the platform offers it, hostname verification and SNI for the URL's host, and on Android the app's network security config. A message whose announced length (summed across fragments) exceeds the limit (`CborLimits.maxFrameBytes` or `JetstreamConfig.maxFrameBytes`) ends the stream with `CborLimitExceeded` or `JetstreamFrameTooLargeException` before any of its body is read, so a host cannot make the client allocate more than the limit. A refused upgrade fails with `WebSocketHandshakeException` (carrying the HTTP status; redirects are not followed) and a framing violation with `WebSocketProtocolException`; the reconnect policy retries both. The client answers pings, echoes a close and pings the server every 30 s. `JetstreamClient` also takes your own `okHttpClient`: OkHttp then opens the connection with its DNS, proxy, TLS, certificate pinning, interceptors and timeouts, and the SDK's reader frames it, so the same refusal before any body is read applies and no extension is offered. Use this on Android. Passing your own Ktor `websocketClient` instead replaces all of this with that client's engine: its DNS, proxy, TLS and buffering apply, so the address check covers only the URL. Ktor's CIO engine refuses an oversized frame from its header; OkHttp and the Java engine reject an oversized message only after reading all of it into memory, and OkHttp offers `permessage-deflate`, so with it a message's size in memory is not bounded by the bytes the server sends.

To check a firehose commit, call `verify(signingKey)` on the `#commit` event with the account's key from its DID document, for example `IdentityResolver().resolveDid(event.repo).atprotoSigningKey().toDidKey()`. It checks that the event's commit link and `rev` name the signed commit in `blocks`, then runs the commit-diff verification described below. The subscription does not verify events on its own, and the caller keeps per-account state unless opt-in `draft-holmgren-at-repository-04` §8.6 re-synchronization (`Flow.withRepositoryResynchronization` backed by `RepositoryResynchronizer` and `HttpRepositoryResyncFetcher`) is attached to detect `prevData` discontinuities and newer `#sync` frames, fetch `com.atproto.sync.getRepo` across up to 5 SSRF-checked HTTP redirects, verify the snapshot CAR, and replay buffered commits in order. Per `draft-holmgren-at-repository-04`, firehose verification ignores `tooBig`. [Adapter](src/main/kotlin/blue/catbird/petrel/runtime/subscription/FirehoseCommitVerification.kt) · [Adapter tests](src/test/kotlin/blue/catbird/petrel/runtime/subscription/FirehoseCommitVerificationTest.kt)

Not included: zstd-compressed Jetstream (`compress=true`), because no pure JVM decoder with custom-dictionary support also runs on Android, and the Jetstream v2 segment API.

## Create or edit a signed repository

Create a `RepositoryWriter(did)` for a new account snapshot, or open a signed CAR archive with `RepositoryWriter.open(car, expectedDid, verificationKey)`. Use `put(collection, key, record)` to create or replace a record and `delete(collection, key)` to remove it. Call `commit(revision, signingKey)` with an increasing TID (whose first character must be in `234567ab` per `draft-holmgren-at-repository-04`) to export a complete signed CAR in pre-order (commit, root MST node, then each node's left subtree and, per entry, the record and right subtree). JSON record parsers reject blob references with `size: 0` or extra fields on write while CBOR repository readers remain tolerant of legacy published records. The writer keeps the records in memory and rebuilds the canonical Merkle search tree at each commit. [Writer and signer overloads](src/main/kotlin/blue/catbird/petrel/core/repo/RepositoryWriter.kt) · [Snapshot and edit tests](src/test/kotlin/blue/catbird/petrel/core/repo/RepositoryWriterTest.kt)

Applications with hardware or provider-managed signing keys can supply `commit(revision, publicKey, sign)`. The callback receives the unsigned commit bytes. Petrel verifies the returned signature before advancing the revision. Petrel performs no private-key arithmetic itself. K-256 signing, key generation and public-key derivation run in libsecp256k1, which uses constant-time code and RFC 6979 nonces and always returns low-S signatures. P-256 key generation, signing and public-key derivation from imported private bytes use the JVM cryptography provider. Verification uses only public inputs and runs in pure JVM code. The OAuth and service authentication APIs also accept application-managed signers. [Cryptographic implementation](src/main/kotlin/blue/catbird/petrel/core/crypto/ATProtoCrypto.kt)

Generated record types and the nested values they reference retain unrecognized JSON properties in `extraFields` when decoded with `DEFAULT_JSON`. A data class's `copy` carries those fields with the value, including when an application edits or reorders a list. Known properties and the canonical record type take precedence when encoding. A strict `Json` instance still rejects unrecognized properties.

### Commit diffs

`commitWithDiff(revision, signingKey)` (or the `publicKey, sign` overload) returns a `RepositoryCommit` holding everything `commit` returns plus the change since the writer's previous revision:

- `car`: the complete snapshot, byte-identical to `commit`.
- `ops`: one `RepoOp(action, path, cid, prev)` per changed path, in path order. `action` is `CREATE`, `UPDATE` or `DELETE`.
- `diffCar`: only the blocks that are new since the previous revision: the commit, the new tree nodes and the new record blocks. Applied on top of the previous snapshot, it yields the new one.
- `prevData`: the tree root of the previous revision. It is null on the first commit of a new repository.
- `proofBlocks`: the tree nodes a consumer needs to undo each operation. These are the reference implementation's covering proofs.
- `firehoseCar`: the `blocks` field of a sync 1.1 `#commit` event. It holds `diffCar`, `proofBlocks`, and the record block of every create and update. That last part matters when a write reuses content an earlier revision already stored: the block is not new, so `diffCar` omits it, but the event still has to carry it.

A commit with no record changes has no operations. `CommitDiffVerifier` accepts it only when its tree root equals `prevData`.

The writer has no "previous revision" until its first commit or `open`. [Diff types](src/main/kotlin/blue/catbird/petrel/core/repo/RepositoryDiff.kt)

### Verify a commit diff

`CommitDiffVerifier.verifyCar(blocksCar, ops, prevData, expectedDid, signingKey)` checks a commit in the shape of a sync 1.1 `#commit` event. `verify(blocks, commitCid, …)` does the same from a block map. Both take plain values, so a firehose consumer passes in the event's fields. The verifier checks:

1. The block hashes.
2. The v3 commit, its DID and its signature (`did:key` or multikey).
3. That every create or update holds its CID in the new tree, with the record block present.
4. That every delete is proven absent.
5. That undoing all the operations on the partial new tree gives exactly `prevData`.

Step 5 can only succeed when the blocks cover every touched path. It can only reach `prevData` when the operations describe the whole change. Failures throw `CommitVerificationException` with a `reason`: `INVALID_CAR`, `INVALID_COMMIT`, `DID_MISMATCH`, `BAD_SIGNATURE`, `INVALID_OPS`, `OP_MISMATCH`, `MISSING_BLOCK`, `INVALID_MST` or `PREV_DATA_MISMATCH`.

A null `prevData` means the previous tree was empty. A sync 1.0 event without `prevData` therefore fails unless it starts a new repository. The verifier does not check `rev` ordering, `since`, the event sequence, or whether the key is the account's current key. The caller resolves the key and keeps that state. [Verifier](src/main/kotlin/blue/catbird/petrel/core/repo/CommitDiffVerifier.kt) · [Diff and tamper tests](src/test/kotlin/blue/catbird/petrel/core/repo/CommitDiffTest.kt)

### Record proofs and partial trees

`RecordProofs.build(loadedRepository, path)` writes a proof CAR in the `com.atproto.sync.getRecord` shape. The CAR holds the signed commit, the tree nodes on the path (the reference `cidsForPath`) and the record block when the record exists. `RecordProofs.verify(car, expectedDid, path, signingKey)` returns `Present(cid, record)` or `Absent`. `verifyInclusion(…, expectedCid)` and `verifyExclusion` check one expected outcome. Before trusting a result, verification checks block hashes, the commit DID, the signature, each node on the path, and that the record block matches the tree's CID. Any failure throws `RecordProofs.ProofException`. [Proofs](src/main/kotlin/blue/catbird/petrel/core/repo/RecordProofs.kt) · [Tests on the real repository and server proofs](src/test/kotlin/blue/catbird/petrel/core/repo/RecordProofsTest.kt)

`Mst.load(root, blocks)` reads a tree from any block set, complete or not. It loads nodes on demand, and supports `lookup`, `get`, `add`, `update`, `delete`, `entries`, `pathProof`, `coveringProof`, `nodeBlocks` and `newNodeBlocks`. `lookup` returns `Absent` only when the blocks prove that the key is absent. A needed node that is missing throws `MstBlockMissingException`.

Every node is checked as it loads, both by `Mst` and by `CarRepo.walkMst`/`loadRepository`:

- the hash;
- the exact fields `l`/`e` and `p`/`k`/`v`/`t`;
- minimal prefix compression;
- strictly ascending keys, including within the parent's key range;
- every key on the node's layer;
- no subtree under layer 0;
- no empty node below the root, and no root whose only content is one subtree;
- key syntax (`collection/rkey`, at most 1,024 bytes);
- at most 128 layers.

Malformed structure throws `MstStructureException`. [Tree](src/main/kotlin/blue/catbird/petrel/core/repo/Mst.kt) · [Vector, randomized and malformed-tree tests](src/test/kotlin/blue/catbird/petrel/core/repo/MstVectorsTest.kt)

Not included:

- a persistent block store: the writer and `Mst` work in memory;
- incremental CAR streaming for archives larger than memory;
- automatic per-account `rev`/`prevData` chain tracking on raw `subscribeRepos` flows unless `Flow.withRepositoryResynchronization` (`draft-holmgren-at-repository-04` §8.6) is attached;
- blob handling;
- resolving the signing key from a DID document.

`RepositoryTsInteropExportTest` writes `kotlin/build/repo-ts-interop/kotlin-repos.json`, the input for the TypeScript reference check in `Tests/PetrelRepoTests/Vectors/repo-ts-interop`. Run it from a directory where `@atproto/repo`, `@atproto/crypto` and `@atproto/lex-data` are installed: `node <path>/verify-petrel-repos.mjs kotlin/build/repo-ts-interop/kotlin-repos.json out.json`. The Kotlin workflow runs this check against the pinned reference packages on every change.

## Embedding the OAuth server

Mount `OAuthAuthorizationServer.handle` on the application's HTTPS server. Supply an `OAuthAccountAuthenticator` backed by the application's accounts and apply rate limits to sign-in attempts per account and source address. Persist the keyed digest secret across restarts. Multiple server instances must share an `OAuthServerStore` with atomic consumption of one-time codes, nonces and refresh tokens. Register trusted permission-set definitions in the server’s `permissionSets` map, keyed by the permission-set NSID. The server rejects unknown and out-of-authority inclusions before consent. Changing a granted definition requires a fresh consent flow on refresh. Use stateful access-token verification when revocation must take effect immediately. A resource server that verifies only a JWT signature and expiry accepts the token until it expires.

`JdkOAuthLoopbackServer` binds to the loopback interface and provides demonstration credentials for local interoperability tests. For a standalone test listener, run `./gradlew runOAuthLoopbackServer --args='--port 18787'` from `kotlin/`. The Node.js harness uses fixture metadata and signing keys for client discovery.

## OAuth server interoperability

The JVM loopback adapter can exercise the Kotlin authorization server against Bluesky's Node.js OAuth client. Run these commands from the repository root to install the reference harness and execute the live test.

```sh
(cd Server/Scripts/ts-client-interop && npm ci --ignore-scripts)
(cd kotlin && PETREL_TS_INTEROP_DIR="$PWD/../Server/Scripts/ts-client-interop" \
    ./gradlew test --tests '*.OAuthAuthorizationServerTest.referenceTypeScriptAtprotoOAuthClientNodeLiveInterop')
```

### Kotlin client against Swift, Rust, and Kotlin servers

Start the Swift `petrel-oauth-server-example` and Rust `petrel-rust-test-server` development binaries on distinct loopback ports. The following test starts the Kotlin server itself, discovers each server's OAuth metadata, submits its sample sign-in and consent forms, resolves the account DID through a local PLC fixture, and calls the generated `getSession` endpoint before and after refresh. It revokes the grant and checks that refreshing it fails. Both external tests report a skip when their respective origin is absent.

```sh
cd kotlin
PETREL_SWIFT_OAUTH_ORIGIN=http://127.0.0.1:18787 \
PETREL_RUST_OAUTH_ORIGIN=http://127.0.0.1:18788 \
    ./gradlew test --rerun --tests '*.CrossSdkOAuthClientTest'
```

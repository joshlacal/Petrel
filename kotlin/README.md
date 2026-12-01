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

For integration testing with a local Maven repository, run `./gradlew publishToMavenLocal` from `kotlin/`. Add `mavenLocal()`, `mavenCentral()`, and `google()` to the consuming build’s dependency repositories and use `implementation("blue.catbird:petrel-kotlin:2.1.0")`. This version is the default for this source checkout. The publication includes Kotlin sources and the HTML API reference in the `javadoc` archive.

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

For a hosted application, register client metadata and use `OAuthConfig.validated` with a matching redirect URI. Confidential clients can supply a private-key JWT signer or request signed assertions from a Client Assertion Backend. The default key and session stores live in memory. To restore sessions across launches, pass durable `DpopKeyStore` and `OAuthSessionStorage` implementations to `configureDirectOAuth`. [Client configuration](src/main/kotlin/blue/catbird/petrel/auth/OAuthConfig.kt) · [Client flow tests](src/test/kotlin/blue/catbird/petrel/auth/oauth/OAuthClientTest.kt)

## Protocol modules

| Capability | Implementation | Tests |
| --- | --- | --- |
| Identifiers | [DIDs, handles, AT URIs and record keys](src/main/kotlin/blue/catbird/petrel/core/types/ATProtoTypes.kt) | [Official vectors](src/test/kotlin/blue/catbird/petrel/interop/OfficialInteropVectorsTest.kt) |
| Bluesky helpers | [Rich text, moderation and agent](src/main/kotlin/blue/catbird/petrel/bsky) | [Helper suites](src/test/kotlin/blue/catbird/petrel/bsky) |
| Lexicon and XRPC | [Generator](../KOTLIN_GENERATOR.md) and [generated clients](src/main/kotlin/blue/catbird/petrel/generated) | [Wire compatibility](src/test/kotlin/blue/catbird/petrel/serialization/WireCompatibilityTest.kt) |
| Identity | [Handle and DID resolution](src/main/kotlin/blue/catbird/petrel/identity) | [Identity resolution suite](src/test/kotlin/blue/catbird/petrel/identity/IdentityResolutionTest.kt) |
| Streaming | [WebSocket subscriptions and CBOR frames](src/main/kotlin/blue/catbird/petrel/runtime/subscription) | [Frame suite](src/test/kotlin/blue/catbird/petrel/runtime/subscription/CborFramesTest.kt) |
| Service auth | [JWT signing and verification](src/main/kotlin/blue/catbird/petrel/auth/service) | [Service JWT vectors and policy tests](src/test/kotlin/blue/catbird/petrel/auth/service/ServiceAuthTest.kt) |
| Cryptography | [P-256 and secp256k1 keys and signatures](src/main/kotlin/blue/catbird/petrel/core/crypto) | [Official vectors](src/test/kotlin/blue/catbird/petrel/interop/OfficialInteropVectorsTest.kt) |
| Repositories | [CAR and Merkle search trees](src/main/kotlin/blue/catbird/petrel/core/repo) | [Official vectors](src/test/kotlin/blue/catbird/petrel/interop/OfficialInteropVectorsTest.kt) |
| PLC directory | [Operations, audit logs and directory client](src/main/kotlin/blue/catbird/petrel/plc) | [PLC vectors and directory client tests](src/test/kotlin/blue/catbird/petrel/plc/PlcVectorsAndAuditTest.kt) |
| OAuth server | [Embeddable authorization server](src/main/kotlin/blue/catbird/petrel/oauth/server) and [permission scopes](src/main/kotlin/blue/catbird/petrel/oauth/scopes) | [Server flows](src/test/kotlin/blue/catbird/petrel/oauth/server/OAuthAuthorizationServerTest.kt) and [upstream scope corpus](src/test/kotlin/blue/catbird/petrel/oauth/scopes/UpstreamOAuthScopesTest.kt) |

## Create or edit a signed repository

Create a `RepositoryWriter(did)` for a new account snapshot, or open a signed CAR archive with `RepositoryWriter.open(car, expectedDid, verificationKey)`. Use `put(collection, key, record)` to create or replace a record and `delete(collection, key)` to remove it. Call `commit(revision, signingKey)` with an increasing TID to export a complete signed CAR. The writer keeps the records in memory and rebuilds the canonical Merkle search tree at each commit. [Writer and signer overloads](src/main/kotlin/blue/catbird/petrel/core/repo/RepositoryWriter.kt) · [Snapshot and edit tests](src/test/kotlin/blue/catbird/petrel/core/repo/RepositoryWriterTest.kt)

Applications with hardware or provider-managed signing keys can supply `commit(revision, publicKey, sign)`. The callback receives the unsigned commit bytes. Petrel verifies the returned signature before advancing the revision. The bundled software secp256k1 signing and imported private-key derivation use variable-time integer arithmetic. The OAuth and service authentication APIs also accept application-managed signers. [Cryptographic implementation](src/main/kotlin/blue/catbird/petrel/core/crypto/ATProtoCrypto.kt)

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

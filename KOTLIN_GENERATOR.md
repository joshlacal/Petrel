# Kotlin code generator

The Petrel generator includes a Kotlin code generation backend that emits strongly typed Kotlin 2.2 models, sealed interfaces, `$type`-tagged record classes with `extraFields` preservation, cursor-pagination conformances, explicit-null procedure inputs, and XRPC client endpoints from AT Protocol Lexicon definitions. Alongside the handwritten runtime packages in `kotlin/` (cryptography, `DAG-CBOR` / `CIDv1`, `draft-holmgren-at-repository-04` `MST` / `CAR v1` repositories and firehose resynchronization, identity & `did:plc` audit verification, Bluesky rich-text/moderation helpers, service-auth JWTs, ATProto OAuth scopes, direct OAuth 2.1 + confidential gateway client, and embeddable OAuth 2.1 server), it powers `blue.catbird:petrel-kotlin` and `blue.catbird:petrel-ozone-kotlin` (see [`kotlin/README.md`](kotlin/README.md)).

## Generator architecture

The code generator lives in `generator/` and provides language-specific generators sharing common base validation and cycle-detection logic (reading Lexicon JSON via standard-library `generator/json_io.py` with no `orjson` dependency):

```
generator/
├── main.py                         # CLI entrypoint (`run.py`) and manifest runner
├── json_io.py                      # Strict stdlib JSON reader/writer
├── base_code_generator.py          # Abstract base generator class
├── kotlin_code_generator.py        # Kotlin code generator
├── kotlin_type_converter.py        # Lexicon to Kotlin type mapping
├── kotlin_enum_generator.py        # Sealed interfaces and enums
├── kotlin_templates.py             # Template manager for Kotlin
├── manifests/
│   ├── petrel-core.json            # Core ATProto + Bluesky output (`kotlin/`)
│   └── petrel-ozone.json           # Ozone moderation overlay (`kotlin/ozone/`)
└── templates/kotlin/               # Jinja2 templates
    ├── mainTemplate.jinja
    ├── KotlinClientMain.jinja
    ├── properties.jinja
    ├── sealedInterface.jinja
    ├── enumClass.jinja
    ├── closedEnumClass.jinja
    ├── parameters.jinja
    ├── input.jinja
    ├── output.jinja
    ├── query.jinja
    ├── procedure.jinja
    ├── subscription.jinja
    ├── record.jinja
    ├── message.jinja
    ├── strictRefSerializer.jinja
    ├── lexiconDefinitions.jinja
    └── errorsEnum.jinja
```

## Type mappings

| Lexicon type | Kotlin type | Notes |
|---|---|---|
| `string` | `String` | Standard string |
| `integer` | `Int` / `Long` | 32-bit `Int` by default; 64-bit `Long` when `maximum > 2147483647`, `minimum < -2147483648`, or for 64-bit protocol counters, timestamps, cursors, revisions, and byte sizes |
| `number` | `Double` | Floating-point number |
| `boolean` | `Boolean` | Primitive boolean |
| `array` | `List<T>` | Immutable list |
| `union` | `sealed interface` | Discriminated union types (open unions add `Unexpected(JsonElement)`) |
| `string` (`datetime`) | `ATProtocolDate` | ISO 8601 timestamp |
| `string` (`tid`) | `TID` / `String` | Validated TID syntax requires first character in `234567ab` (`draft-holmgren-at-repository-04`) |
| `string` (`uri`) | `URI` | General URI representation |
| `string` (`at-uri`) | `ATProtocolURI` | AT Protocol record URI (`at://` and `at:space/`) |
| `string` (`did`) | `DID` | Decentralized identifier |
| `string` (`handle`) | `Handle` | AT Protocol handle |
| `string` (`cid`) | `CID` | Content identifier |
| `blob` | `Blob` | Binary large object metadata (always encodes `"$type": "blob"`; write parsers reject `size: 0` or extra fields per `draft-holmgren-at-repository-04`) |
| `bytes` | `ByteArray` | Raw byte data |
| `unknown` | `JsonElement` | Unresolved JSON payload |

### Parity behaviors in generated Kotlin models (3.2+)

- **Undeclared JSON preservation**: Generated record types and nested models retain unrecognized JSON keys in `extraFields: Map<String, JsonElement>` when decoded with `DEFAULT_JSON`, so `.copy(...)` round-trips unknown peer fields losslessly.
- **Tri-state nullable inputs**: Optional nullable procedure fields (such as `swapRecord` on `com.atproto.repo.putRecord`) emit a companion `*IsExplicitNull: Boolean` flag distinguishing an omitted field from explicit JSON `null`.
- **Cursor pagination**: Cursor-paginated queries implement `XrpcCursorParameters` and `XrpcCursorPage`, enabling cold `Flow` pagination via `xrpcPages(...)`.
- **Direct CBOR subscription decoding**: Generated `subscribe*` endpoints use `openSubscription<T>` backed by `CborModelDecoder` (with `5 MiB` frame / `2 MiB` `#commit` `blocks` limits and strict float rejection per `draft-holmgren-at-repository-04`).

## Run the generator

The generator is driven by `generator/manifests/petrel-core.json` and `generator/manifests/petrel-ozone.json`:

```bash
python3 run.py --manifest generator/manifests/petrel-core.json --language kotlin
python3 run.py --manifest generator/manifests/petrel-ozone.json --language kotlin
```

To regenerate both Swift and Kotlin files, run `petrel-gen-swift` for Swift and `run.py --language kotlin` for Kotlin (or `Scripts/regenerate-generated.sh` for all manifests):

```bash
swift run --package-path SwiftGenerator petrel-gen-swift --manifest generator/manifests/petrel-core.json
python3 run.py --manifest generator/manifests/petrel-core.json --language kotlin
```

### Formatting behavior

Unlike the Swift generation workflow—which requires running `swiftformat` after generation—Kotlin generator output has **no post-format step**.

The generator emits deterministic, byte-identical Kotlin source directly from its Jinja templates and post-processing routines. Byte-level stability is verified by unit tests in `generator/tests/test_kotlin_strict_ref_byte_stability.py`. Do not add or run `ktlint` or `spotless` passes on generated Kotlin output.

## Project structure

Generated Kotlin code is written to `kotlin/src/main/kotlin/blue/catbird/petrel/generated` (and `kotlin/ozone/src/main/kotlin/blue/catbird/petrel/generated` for `:petrel-ozone-kotlin`):

```
kotlin/
├── README.md                                # Kotlin SDK documentation & capability matrix
├── build.gradle.kts                         # Root Gradle build (:petrel-kotlin, Kotlin 2.2 language/API level, JVM 17)
├── ozone/build.gradle.kts                   # Optional :petrel-ozone-kotlin module (tools.ozone.*)
├── settings.gradle.kts                      # Gradle settings (standalone Kotlin plugin 2.5.0)
├── gradle.properties                        # Gradle properties (petrelVersion)
└── src/main/kotlin/blue/catbird/petrel/
    ├── auth/                                # Direct OAuth 2.1 client (PKCE+PAR+DPoP+CAB), progressive gateway upgrade (#167), serviceAuth JWTs
    ├── bsky/                                # Bluesky helpers (RichText facets, BskyAppUrl, ModerationEngine, BskyAgent)
    ├── client/                              # Base ATProtoClient & auth mode configuration
    ├── core/                                # Identifiers, DAG-CBOR, CIDv1, P-256/K-256 crypto, pre-order CAR/MST repo (draft-04)
    ├── identity/                            # Handle (DNS TXT + HTTPS) & DID (did:plc + did:web) bidirectional resolution
    ├── jetstream/                           # Resilient Jetstream JSON WebSocket consumer
    ├── network/                             # SSRF-hardened Ktor HTTP, XRPC pagination, rate-limit metadata, 5xx DPoP retries
    ├── oauth/                               # OAuth scope grammar & embeddable OAuth 2.1 authorization/resource server
    ├── plc/                                 # PLC operations, genesis derivation, audit-log verifier & directory client
    ├── runtime/                             # Event-stream CborModelDecoder, resilient subscriptions & §8.6 RepositoryResynchronizer
    └── generated/                           # Deterministic Lexicon generator output
        ├── client/
        │   └── ATProtoClientGenerated.kt    # Generated namespace client extensions
        └── lexicons/                        # Generated lexicon models (app/bsky, chat/bsky, com/atproto, network/bsky, site/standard)
```

## Generated code structure

### Model data class

Generated from object definitions (including `extraFields` preservation):

```kotlin
package blue.catbird.petrel.generated

import kotlinx.serialization.SerialName
import kotlinx.serialization.Serializable
import kotlinx.serialization.Transient
import kotlinx.serialization.json.JsonElement
import blue.catbird.petrel.core.types.DID
import blue.catbird.petrel.core.types.Handle
import blue.catbird.petrel.core.types.URI

@Serializable
data class AppBskyActorDefsProfileViewBasic(
    @SerialName("did")
    val did: DID,
    @SerialName("handle")
    val handle: Handle,
    @SerialName("displayName")
    val displayName: String? = null,
    @SerialName("avatar")
    val avatar: URI? = null,
    @Transient
    val extraFields: Map<String, JsonElement> = emptyMap(),
) {
    companion object {
        const val TYPE_IDENTIFIER = "app.bsky.actor.defs#profileViewBasic"
    }
}
```

### Union sealed interface

Generated from lexicon union definitions:

```kotlin
package blue.catbird.petrel.generated

import kotlinx.serialization.SerialName
import kotlinx.serialization.Serializable
import kotlinx.serialization.json.JsonElement

@Serializable
sealed interface AppBskyFeedDefsFeedViewPostUnion {
    @Serializable
    @SerialName("app.bsky.feed.defs#postView")
    data class PostView(val value: AppBskyFeedDefsPostView) : AppBskyFeedDefsFeedViewPostUnion

    @Serializable
    @SerialName("app.bsky.feed.defs#reasonRepost")
    data class ReasonRepost(val value: AppBskyFeedDefsReasonRepost) : AppBskyFeedDefsFeedViewPostUnion

    @Serializable
    @SerialName("unknown")
    data class Unexpected(val value: JsonElement) : AppBskyFeedDefsFeedViewPostUnion
}
```

### Client query extension

Generated from query definitions:

```kotlin
/**
 * Get detailed profile view of an actor.
 *
 * Endpoint: app.bsky.actor.getProfile
 */
suspend fun ATProtoClient.App.Bsky.Actor.getProfile(
    parameters: AppBskyActorGetProfile.Parameters
): ATProtoResponse<AppBskyActorGetProfile.Output> {
    val endpoint = "app.bsky.actor.getProfile"

    return networkService.performRequest(
        method = "GET",
        endpoint = endpoint,
        queryParams = parameters.toQueryParams(),
        headers = mapOf("Accept" to "application/json"),
        body = null
    )
}
```

## Build the Kotlin project

To compile both `:petrel-kotlin` and `:petrel-ozone-kotlin` and execute the test suites (requires JDK 17):

```bash
cd kotlin
./gradlew build --no-daemon
./gradlew test --no-daemon
```

# Changelog

All notable changes to this project will be documented in this file.
Format: [Keep a Changelog](https://keepachangelog.com/en/1.1.0/); versioning: [SemVer](https://semver.org/).

## [Unreleased]

## [4.0.0] - 2026-12-29

The [4.0.0 tag](https://github.com/joshlacal/Petrel/releases/tag/4.0.0) is available
through Swift Package Manager. Kotlin and Rust changes below describe the tagged
source. Maven Central and crates.io releases follow their own schedules.

### Added

- Moderation adds `Moderation.moderateAccount(_:options:)` and
  `Moderation.moderateQuotedPost(_:options:)`, label expiry/negation/deduplication, and
  configurable evaluation time via `ModerationOptions.now`.
- `SpaceHostResolver` pools `URLSession` instances per host and `SpaceCredentialManager`
  caches KEM keys.
- macOS enables Data Protection Keychain with transparent lazy migration, an in-memory
  legacy absence cache, gated async Keychain offloading, single-pass authentication
  preparation with version-bound session caching, and mode-aware startup recovery.
- `PetrelOAuthServer` / CAB server adds layered rate limits, scoped replay budgets, and
  hardened defaults.

### Changed

- Swift Lexicon code generation now runs exclusively through `petrel-gen-swift`
  (`SwiftGenerator/`) and the `PetrelLexgen` SwiftPM command plugin (`petrel-lexgen`),
  which no longer requires Python. The retired Python Swift backend has been removed;
  `run.py` and `petrel-gen generate` now emit Kotlin, Rust, and App Intents and fail
  closed with migration guidance if asked to generate Swift (including default
  `--language all` on manifests with a `swift` section).
- `petrel-gen-swift` now supports `lexicons.include_ids`, `lexicons.exclude_emit_ids`,
  and `swift.extra_imports` (used by `PetrelGroups` and `PetrelGroupsInternal`), and
  rejects unknown manifest keys instead of silently ignoring them.
- Release builds now block loopback hosts by default (`allowsLoopback` / `allowLoopback`
  opt-in parameters across client, gateway, Space host, Firehose, and Jetstream
  configuration) and enforce task-level TLS certificate checks.
- `Moderation.moderatePost(_:options:now:)` accepts `now: Date? = nil` (defaulting to
  `options.now`), and `KeychainStorage.accountScopeDID(for:)` is now `nonisolated`.
- Local Kotlin builds now default to `4.0.0`. Maven Central publication is separate.

### Removed

- **Removed all 17 deprecated compatibility shims and aliases (breaking for 4.0.0; previously deprecated in 3.x):**
  - `Petrel020Compatibility.swift` (5 generated 0.2.0 shims): `ATProtoClient.Chat.Bsky.Convo.getUnreadCounts()`,
    `AppBskyAgeassuranceDefs.ConfigRegion.init(countryCode:regionCode:minAccessAge:rules:)`,
    `AppBskyActorDefs.BskyAppStatePref.init(activeProgressGuide:queuedNudges:nuxs:)`,
    `ChatBskyConvoDefs.MessageInput.init(text:facets:embed:)`, and
    `ChatBskyConvoDefs.MessageView.init(id:rev:text:facets:embed:reactions:sender:sentAt:)`.
    Use the generated primary `getUnreadCounts(input:)` and primary memberwise initializers instead.
  - `ATProtoClient.setReportLabeler(did:)` and `ATProtoClient.clearReportLabeler()`.
    Use `client.bsky.createModerationReport(_:labeler:)` for per-request report routing instead.
  - `ATProtoClient.setAcceptLabelers(dids:)` and `ATProtoClient.setAcceptLabelers(_:)`.
    Use `ATProtoClient.configureLabelers(_:)` with typed `[AcceptedLabeler]` values and
    `ATProtoClient.clearLabelers()` to remove the header.
  - `PetrelLog` (`PetrelLog.addObserver(_:)`), unused `PetrelLogEvent`, and `LogManager.addObserver(_:)`.
    Use `PetrelAuthEvents.addObserver(_:)` for typed authentication events instead.
  - `Multihash.blake2b256Code` and `Multihash.blake2b256Length` (incorrect single-byte constant; unused).
  - `PetrelCID` typealias in `PetrelRepo` (use `CID` directly).
  - `Handle.invalidHandle` (use `Handle.invalid`).
  - `AsyncHTTPClientPLCTransport` typealias in `PetrelPLC` (use `URLSessionPLCTransport`).
  - `RelayFinalStateVerifier.verify(relay:swan:)` in `PetrelFirehose` (use `verify(relay:reference:)`).

### Fixed

- Session recovery and pending-session promotion no longer overwrite a sign-in or
  undo a sign-out that completes while the fallback copies are being read. Startup
  validation now restores the newest of the fallback copies through the same guarded
  path.
- Startup cleanup keeps a session's temporary and backup copies until the primary
  session reads back and decodes, so a failed restore or unreadable entry can be
  retried at the next startup.

## [3.5.0] - 2026-12-26

The [3.5.0 tag](https://github.com/joshlacal/Petrel/releases/tag/3.5.0) is available
through Swift Package Manager. Kotlin and Rust changes below describe the tagged
source. Maven Central and crates.io releases follow their own schedules.

### Added

- `PetrelGroups` (Swift), `petrel-groups` (Rust) and `:petrel-groups-kotlin` (Kotlin)
  provide typed `org.atgrp.*` Lexicons and a `GroupHostClient` for creating and signing
  in as Atmosphere Groups. Host-only endpoints are separate: `PetrelGroupsInternal` in
  Swift, `:petrel-groups-internal-kotlin` in Kotlin and the `internal` feature in Rust.
- OAuth sessions record the approving member of a group session in an optional
  `Session.member`. Existing stored sessions still load.
- Swift adds `SpacePermission` for `space` scopes, matching Rust and Kotlin. All three
  SDKs understand separate management scopes and `authority=self`.
- Kotlin adds a Spaces runtime.

### Changed

- Updated the standard Lexicons across all three SDKs, including new
  `app.bsky.unspecced` recommendation endpoints. Review generated initializer calls
  when moving off 3.4.x.
- Generated Swift coding uses less code, which makes apps that link Petrel smaller.
  Types used only over HTTP now get `toCBORValue()` from a shared default. Calls to it
  don't change.
- `swift-serialization-simd` 0.3.1 is now required.
- Local Kotlin builds now default to `3.5.0`. Maven Central publication is separate.
- The Swift generator no longer names application lexicons in its built-in hot JSON
  decoding seeds. Overlay manifests can add their own with `swift.hot_json_spec_seed_defs`.
  Petrel's generated output is unchanged.

## [3.4.0] - 2026-12-16

The [3.4.0 tag](https://github.com/joshlacal/Petrel/releases/tag/3.4.0) is available
through Swift Package Manager. Kotlin and Rust changes below describe the tagged
source. Maven Central and crates.io releases follow their own schedules.

### Added

- Swift, Kotlin and Rust support author-selected topics on posts and drafts.
  Use `app.bsky.feed.searchTopics` for suggestions and the `topics` filter on
  `app.bsky.feed.searchPostsV2` to find posts by topic.
- Swift gateway clients can configure `GatewayConfiguration.upgradeScopeReplacements`.
  An upgrade may drop a retired permission only when the app requests its configured
  replacement and receives that grant for the account.

### Changed

- Updated the standard Lexicons across all three SDKs, including the
  `hidePostViewCounts` preference and the `featured` category for
  `app.bsky.unspecced.getAtmosphereApps`. Review generated initializer calls when
  moving off 3.3.x.

### Removed

- The upstream Lexicons removed `app.bsky.unspecced.getAtmosphereTimeline`.
  Its generated client and types are gone in Swift, Kotlin and Rust.

### Fixed

- Swift gateway clients bypass the local response cache when checking a session
  after an account switch. A missing or empty stored session now invalidates
  cached grants. Storage errors remain retryable.

## [3.3.0] - 2026-12-13

### Added

- Swift clients can pin account selection with `AccountSelectionMode.pinned(did:)`
  to keep one account active independently of the shared account selection.
- Kotlin gateway clients support incremental permission requests and recovery
  from interrupted upgrades.
- **Opt-in firehose repository re-synchronization (`draft-holmgren-at-repository-04` §8.6)**
  across Swift (`PetrelFirehose`), Rust (`petrel-firehose`) and Kotlin
  (`blue.catbird.petrel.runtime.subscription`):
  - `RepositoryResynchronizer` (and opt-in stream hooks `FirehoseSubscription.events(resynchronizer:)`
    in Swift, `FirehoseSubscription::events_with_resync` in Rust, and
    `Flow.withRepositoryResynchronization` in Kotlin) detects `prevData` discontinuities and
    newer `#sync` events after cryptographic verification, leaving existing firehose consumers
    unchanged.
  - `HTTPRepositoryResyncFetcher` / `HttpRepositoryResyncFetcher` fetches
    `com.atproto.sync.getRepo`, preferring the direct upstream (with optional canonical-host
    fallback), following up to 5 HTTP redirects while applying SSRF validation to every target,
    verifying the CAR with tolerant §3.3 record reading, and rebuilding the `path -> CID` map.
  - Incoming `#commit` messages for a DID with an in-flight fetch are buffered and replayed in
    order once the snapshot is verified; `#sync` messages with `rev <= tracked.rev` are verified
    and ignored.

### Changed

- Swift coordinates concurrent gateway reads with exclusive updates and caches
  pending upgrades. A bounded DNS cache shares lookups for the same host.
- **Repository and firehose code follows `draft-holmgren-at-repository-04`** (Swift, Rust and
  Kotlin), where it conflicted with the draft:
  - A TID's first character must be one of `234567ab`, so the 64-bit top bit is always clear.
    TIDs starting `c` to `j` no longer parse.
  - Firehose limits are binary units: a frame is at most 5 MiB (5,242,880 bytes) and a
    `#commit`'s `blocks` at most 2 MiB. Single record blocks stay at 1 MiB.
  - A float anywhere in an event-stream frame makes the frame invalid in every decoding mode.
    Lenient mode used to accept floats in unknown fields.
  - Encoders no longer write the removed `rebase` field. Strict decoding no longer requires it,
    but rejects it if it is present and not `false`.
  - Strict decoding checks producers against the draft: extra fields, unlisted account statuses
    and unknown message types are allowed. `tooBig` must still be `false`, and `deleted`,
    `deactivated`, `takendown` or `suspended` accounts must not be active.
  - Kotlin firehose verification ignores `tooBig` instead of rejecting `tooBig: true`.
  - Writing a record (Rust `Record::new`, the Swift record codec and the Swift and Kotlin JSON
    record parsers) rejects a blob reference with `size: 0` or extra fields. Reading a
    repository from CBOR still accepts them, because published repositories contain zero-size
    blob references.
  - Rust `#sync` verification no longer requires the MST root block: the CAR holds only the
    commit.
  - Swift and Kotlin write full-repository CAR files in pre-order (commit, root node, then each
    node's left subtree and, per entry, the record and right subtree). Rust already did.

## [3.2.0] - 2026-12-11

Petrel 3.2.0 moves to `swift-serialization-simd` 0.3, the serializer's security hardening release.
It also adds borrowed record walks over repository archives in Swift and Rust, and Jetstream
frame metadata in all three SDKs. The Kotlin SDK reaches parity with the Swift SDK for Ozone,
pagination, conditional writes, OAuth account binding and undeclared fields. The standard
Lexicons are synced, so the generated API changes and this is a minor release. It also contains
the generator changes prepared for 3.1.1, which was never tagged.

### Added

- **Borrowed record walk (Swift):** `MSTTraverser.walkRecordBlocks(commitCID:_:)` walks a repository like
  `walkRepository(commitCID:onRecord:)` and hands each record's path, CID and block bytes to the
  closure as a `RawSpan` borrowed from the archive, so no `Data` is made per record. The tree
  checks are unchanged, and a record CID with no block throws `CARReaderError.blockNotFound`, as
  `CARReader.rawBlockData(for:)` does.
- **`RawSpan` record decoders (Swift):** `CARRepository.decodeRecordCBOR(_:)` and
  `decodeRecordCBOR(_:limits:)` take a `RawSpan`, and `ATProtoData.decodedFromDAGCBOR(_:)` takes a
  `RawSpan`. Each accepts, rejects and reports errors as its `Data` overload does; the `Data`
  overloads of `decodeRecordCBOR` now call the `RawSpan` ones.
- **Generic unknown values on the default backend (Swift):**
  `ATProtoDecoding.withGenericUnknownDecoding(_:)` (synchronous and `async`) decodes every unknown
  slot into a validated `ATProtoData` value on whichever backend is active. Before, that needed
  the Foundation fallback; the default backend keeps `.lazy` slots as raw bytes. Generated code
  is unchanged.
- **Jetstream metadata (Swift):** commit, identity, account and sync events in `PetrelJetstream`
  gain `witnessedAtUS: Int64?` (from a v2 frame's `witnessedAt` or an archive row's
  `witnessed_at`) and `legacyCursor: Int64?` (from a legacy frame's top-level `cursor`). Both
  are advisory: a missing or invalid value is `nil` and no frame is newly rejected. Resume still
  uses `time_us`.
- **Jetstream metadata (Rust):** `JetstreamFrameMetadata { cursor, witnessed_at_us }`
  (`#[non_exhaustive]`), returned beside each frame by
  `JetstreamWire::decode_frame_with_metadata`, `decode_legacy_frame_with_metadata` and
  `JetstreamSubscription::events_with_metadata`. Existing entry points do no extra work.
- **Borrowing record visitor (Rust):** `CARRepository::visit_records` and
  `visit_records_with_limits` in `petrel-repo` verify an archive as `parse_with_limits` does and
  call a closure once per MST entry in key order, with record bytes borrowed from the input.
  The walk is incremental: discard collected output if it returns `Err`.
- **Kotlin parity with the Swift SDK:**
  - A `petrel-ozone-kotlin` module with the generated `tools.ozone.*` API.
  - `XrpcResponseMetadata` and `NetworkService.withResponseMetadata { … }` expose rate-limit
    headers (`RateLimit-*`, `Retry-After`).
  - Bodyless `GET` and `HEAD` requests retry a transient 5xx up to twice, each time with a fresh
    DPoP proof.
  - Paginated queries gain `XrpcCursorParameters` and `XrpcCursorPage` conformances, and
    `xrpcPages(first, maxPages, fetch)` returns a cold `Flow`.
  - Optional nullable procedure inputs, such as `swapRecord` on `com.atproto.repo.putRecord`,
    now tell an omitted field from an explicit `null`.
  - Direct OAuth operations are bound to the selected account's DID.
  - Generated records and nested values keep undeclared JSON fields in
    `extraFields: Map<String, JsonElement>`, so a `.copy(...)` edit no longer drops them.
- **Kotlin subscription decoding:** `CborModelDecoder` reads a binary subscription frame straight
  into the generated model instead of going through a `JsonObject` tree. Anything outside its
  narrow scope falls back to the existing `parseBinaryFrame` path, which decides the result.
  New `decodeSubscribeReposFrame(data, limits)` and a generic `openSubscription<T>` overload; the
  generated `subscribe*` functions use the overload.
- **Kotlin `JetstreamEvent.cursor`:** the top-level `cursor` of a legacy frame, `null` when
  missing or malformed.
- **Swift port of the Lexicon generator:** a separate SwiftPM package in `SwiftGenerator/` loads
  the Lexicon set once and writes Swift output byte-identical to the Python generator, for the
  core tree and both overlays. Petrel does not depend on it, and `run.py` remains the generator
  used for releases.

### Changed

- **Petrel requires `swift-serialization-simd` 0.3** (`0.3.0..<0.4.0`). That release fixes
  CBOR encoding and decoding faults that hostile input could reach, and makes the JSON nesting
  limit an option on its decoder (default 512 levels, as before).
- **Repeated JSON keys are still resolved first-occurrence-wins.** From 0.3 the serializer's
  own default is to refuse a JSON object that names the same key twice. Petrel turns that
  off for its decoders, so its behaviour is unchanged: the first occurrence is kept, on the
  `SIMDSerialization` backend and on the Foundation backend alike. A program that builds its
  own `NewJSONDecoder()` gets the serializer's new default and refuses such a document.
- **Standard Lexicons synced** from `bluesky-social/atproto` and `bluesky-social/bsky` (commits in
  `generator/provenance/standard-lexicons.json`). The regenerated Swift, Kotlin and Rust API
  changes `tools.ozone.inbox` (`defs`, `claimPushNotifications`) and the
  `app.bsky.unspecced` Atmosphere activity recommendation endpoints.
- **MST walk:** `MSTTraverser` checks that a key is `collection/rkey` on its UTF-8 bytes instead of
  splitting the key string. The same keys are accepted and rejected, with the same error. On a
  4.9 MB, 13,236-record archive (M4 Max, release build) the walk without record decoding went from
  28.2 ms to 20.8 ms.
- **Rust DAG-CBOR encoding streams.** `to_dag_cbor` writes canonical DAG-CBOR straight from
  `ToValue::serialize_value` instead of building a `Value` tree first. Input the fast path cannot
  take (floats, a missing length hint, a repeated key) goes through the previous path, which
  produces every error with the same text. Typed decoding still goes through `Value`.
- **The code generator no longer depends on `orjson`.** It reads and writes Lexicon JSON with
  Python's standard `json` module through a new `generator/json_io.py`, which keeps the earlier
  behaviour: compact output that preserves non-ASCII text, and rejection of invalid UTF-8, a byte
  order mark, `NaN`/`Infinity` and numbers that overflow. Generated output is byte-identical.
  `orjson` is gone from `pyproject.toml`, `requirements.txt`, the hashed release lock and both
  build plugins, so the plugins no longer ask for it to be installed.
- **Kotlin version source:** the default Kotlin version is read from `petrelVersion` in
  `kotlin/gradle.properties`, and the Kotlin release workflow refuses a requested version that
  differs from it. The Kotlin artifact is published separately and stays at 3.1.0 until then.

### Fixed

- **An abandoned gateway scope upgrade no longer locks the account.** Cancelling or failing a
  scope upgrade in `ConfidentialGatewayStrategy` could leave a pending upgrade record that
  refused every later sign-in. A completed sign-in now abandons a pending upgrade, as sign-out
  already did. When the gateway refuses to commit a staged candidate, recovery checks whether
  the old session is still active; if it is, the candidate was never committed, so the upgrade is
  dropped and the old session kept. An inactive old session still fails closed. A new upgrade
  start supersedes an unfinished earlier one instead of waiting for it to expire.
- **Kotlin wire constants are always encoded.** `Blob`'s `"$type": "blob"` and
  `EcPublicJwk`'s `kty` and `crv` were left out on encode because they were default values.
- **The generator unit tests pass again.** One assertion still expected `public struct` on the
  first namespace node of an overlay package's client extension. Since 3.1.0 the generator
  leaves that modifier off, because a declaration in a `public extension` is already public.
  The stale assertion failed the Python unit test step of the release gates for the 3.1.0 tag.

## [3.1.0] - 2026-12-10

Petrel 3.1.0 adds direct canonical DAG-CBOR reading and writing for generated records, moves to
`swift-serialization-simd` 0.2 (module `SIMDSerialization`), and makes JSON and binary decoding
faster by giving dates and language tags a fixed memory layout.

### Added

- **`GatewaySignInFailure`:** `GatewaySignInFailure(error)` names why
  `ATProtoClient.handleOAuthCallback(url:)` failed in gateway mode: the saved sign-in was missing
  or expired, the address safety check refused the gateway's host before or after the first
  request, the host name did not resolve, the request failed in transit (with its `URLError`
  code), or the gateway answered with an error status (with the status). A value carries no
  account, URL, code or nonce. The errors thrown are unchanged, except that a non-200, non-401
  answer to the code exchange is now reported with its status instead of as an invalid session.

### Changed

- Generated Swift records can read and write canonical DAG-CBOR directly on macOS 26,
  iOS 26 and later, and on Linux. Subscription clients can decode supported binary messages
  directly. Older supported Apple systems continue to use the existing binary decoding path.
- The Swift serialization dependency now exports the `SIMDSerialization` module. Clients
  that name the fork's SwiftPM product, write `import NewCodable`, or qualify a type such as
  `NewCodable.JSONParserDecoder` should use `SIMDSerialization` in those places and rebuild.
  Petrel retains the `PetrelJSON.decodeNewCodable` and `encodeNewCodable` method names.
- Requires [`joshlacal/swift-serialization-simd`](https://github.com/joshlacal/swift-serialization-simd)
  `0.2.1` (`.upToNextMinor(from: "0.2.1")`). `0.2.0` does not compile on Linux.
- **Faster decoding of records that hold dates or language tags.** `ATProtocolDate` now stores
  its instant as a `Double` and `LanguageCodeContainer` keeps its explicit `Locale.Language`
  behind a reference, so generated records that hold them have a fixed layout. `ATProtocolDate.date`
  is now a computed property with the same type and value, and
  `PetrelSyntaxCore.DatetimeSyntax.ParsedStrict` gains `referenceInterval` and
  `init(referenceInterval:kind:)` beside the existing `date` and `init(date:kind:)`. On an M4 Max,
  decoding a 50-post timeline went from 201 to 158 µs as JSON and from 17.4 to 10.3 µs as
  DAG-CBOR.
- **Dual license (`MIT OR Apache-2.0`):** Petrel (Swift, Rust, Kotlin, and `petrel-gen`) is now
  consistently declared and packaged under `MIT OR Apache-2.0` (`LICENSE-MIT` and
  `LICENSE-APACHE`, with `LICENSE` retaining the MIT text; copyright `2023-2026 Josh LaCalamito`),
  including Cargo, `pyproject.toml`, and Maven POM / JAR `META-INF` metadata.
- **Security policy (`SECURITY.md`):** Replaced the inherited workspace security policy with a
  Petrel-specific AT Protocol SDK vulnerability reporting and coordinated disclosure policy.
- **Documentation and `petrel-gen` 3.0.0 / Swift 6.4 alignment:** Updated installation guides,
  DocC articles, `PetrelCodegenPlugin`, `petrel-gen` (`CLI_VERSION` and `DEFAULT_PETREL_VERSION`
  `3.0.0`), `STRUCTURE.md`, `LINUX_SUPPORT.md`, and `Package.swift` comments for the `3.0.0`
  release line and Swift `6.4` toolchain floor.

### Fixed

- **DAG-CBOR input with nested non-ASCII map keys no longer takes exponential time.** With the
  first 0.2.0 candidate of the serializer, a record of about 100 bytes holding 26 nested maps
  with a non-ASCII key took seconds to validate or decode. The released serializer checks such
  keys in one linear pass.
- **JSON encoding no longer allocates once per date.** Encoding an `ATProtocolDate` built its
  error path for every value; a 50-post timeline now encodes with 10 allocations, down from 742.
- **Gateway sign-in behind proxy and VPN apps (`GatewayConfiguration`):** In gateway mode Petrel
  no longer applies its private/reserved address policy to the configured gateway's `https`
  hostname. Proxy and VPN apps that answer DNS with placeholder addresses (`198.18.0.0/15`), or
  that route traffic through a loopback proxy, made every gateway request fail with
  `NetworkError.securityViolation` before it was sent, so the sign-in code exchange never
  reached the gateway. The gateway host is named by the app and authenticated by TLS; the
  policy still applies to every other host, to a gateway given as an IP literal, to cleartext
  URLs, and to redirects that leave the gateway host.
- **Gateway sign-in keeps each account's service DIDs:** `ConfidentialGatewayStrategy` now saves the
  `bskyAppViewDID` and `bskyChatDID` passed to `startOAuthFlow`, `startOAuthFlowWithState` and
  `startOAuthFlowForSignUp` to the signed-in account. When the caller passes `nil`, a returning
  account keeps the values already saved for it instead of being reset to Bluesky's defaults.
  `PendingGatewayLoginState` gains optional `bskyAppViewDID` and `bskyChatDID` fields; pending
  states saved by older versions decode with both `nil`.
- **Release API compatibility gate (`api-breakage-allowlist.txt`):** Added the intentional `3.0.0`
  `Parametrizable.asQueryItems()` protocol requirement and redundant `isEqual(to:)` removal
  entries to `api-breakage-allowlist.txt` for the `0.1.0` baseline check.

## [3.0.0] - 2026-12-09

Petrel 3.0.0 is a major release raising the Swift toolchain floor to 6.4, replacing
`ATProtocolValueContainer` with `ATProtocolUnknown` and `ATProtoData`, adding compile-time AT
Protocol Swift macros, and adopting the SIMD-accelerated `swift-serialization-simd` (`NewCodable`)
JSON backend with Wave 2M–5E concrete codegen and `@inlinable` SIMD syntax fast paths.

### Changed

- **Source-breaking: Swift 6.4 is now the minimum toolchain** (`swift-tools-version: 6.4`, Xcode 27).
  Deployment targets are unchanged (macOS 15, iOS 18, tvOS 18, Linux). Linux CI now runs Swift
  6.4.2 on Ubuntu 22.04.
- **Source-breaking: `ATProtocolValueContainer` is replaced by `ATProtocolUnknown` and
  `ATProtoData`.** A field that can hold any record is now an opaque `ATProtocolUnknown`;
  `decoded(_:)` returns the typed value and `ATProtoData` is the plain data-model value
  (null, boolean, integer, string, bytes, link, array, object, plus a fractional number that only
  lenient JSON decoding produces). Decoding `ATProtoData` rejects
  input nested deeper than `ATProtoData.maxDecodingDepth` (64).
- **Source-breaking: generated lexicon namespace types are structs, not caseless enums**
  (`AppBskyFeedDefs`, `ComAtprotoRepoGetRecord` and the like). They are still used only as
  namespaces for their nested types; code that names them needs no change. Both this and the
  `ATProtocolValueContainer` replacement are recorded in `api-breakage-allowlist.txt`.
- **JSON decoding and encoding use `swift-serialization` (`NewCodable`) on macOS 26, iOS 26 and
  tvOS 26 or later**, and on Linux; older OS versions keep the
  Foundation `JSONDecoder` / `JSONEncoder` path. Both paths are tested to produce the same values.
  `PetrelJSON.isUsingNewCodable` reports which one is active.
- **Duplicate object keys: the first occurrence wins**, on both JSON paths and in generated,
  OAuth, DID and Jetstream decoders. Jetstream rejects a message that repeats a
  security-relevant key.
- **Trailing commas** are accepted only when decoding a record whose `$type` is registered; the
  fallback, `ATProtoData` and lazy `ATProtocolUnknown` paths reject them.
- Generated Swift no longer contains `fatalError` or force-unwrap traps. The generator manifest
  gains `inlinable_new_codable` and `concrete_new_codable_decode`, and Wave 2M–5E codegen emits
  concrete `JSONParserDecoder` / `JSONWriter` fast paths with single-pass `+1 extraField`
  preservation (cutting `Petrel.o __TEXT,__text` by 872 KB and eliminating fallback rewind on extra
  fields).

### Dependencies

- Requires [`joshlacal/swift-serialization-simd`](https://github.com/joshlacal/swift-serialization-simd)
  `0.1.0` (`.upToNextMinor(from: "0.1.0")`), a SIMD/SWAR-optimized fork of
  `swiftlang/swift-serialization` (`NewCodable`) providing Waves 1–5 decoder/encoder acceleration,
  zero-allocation `$type` lookahead (`peekField` / `fastSkipValue`), SIMD16 Base64, and hardened
  parser safety.

### Added

- **Swift macros (`PetrelMacros`)**: compile-time validated literal macros (`#did`, `#atURI`,
  `#handle`, `#nsid`, `#tid`, `#recordKey`, `#atIdentifier`, `#cid`, `#uri`) and attached
  serialization/parameter macros (`@ATProtoRecord`, `@ATProtoObject`, `@ATProtoUnion`,
  `@Parametrizable`, `@PetrelWireCodable`, `@PetrelFastJSON`, `@Indirect`).
- **`PetrelSyntaxCore` SIMD fast paths**: `@inlinable` zero-allocation SIMD/SWAR validators and
  parsers across all 8 AT Protocol syntax types (3.94× faster validation, 2.24× faster runtime
  parsing, 0 heap allocations).
- **Canonical valid-CID benchmark suite (`Benchmarks/SwiftSerialization`)**: W1a–W5 production
  benchmarks covering eager/lazy 3-tier timelines, `+1 extraField`, all-8 syntax validation,
  canonical DAG-CBOR, authenticated `repo.car` verification, and Swift macro runtime parity.
- `ATProtocolDecodingFailure`, `ATProtocolUnknown.decodingFailure` and `ATProtoData.decodingFailure`.
  A record that nests containers deeper than `ATProtoData.maxDecodingDepth` (64) no longer fails
  the response that carries it. Lenient decoding stores a small placeholder in that one
  `ATProtocolUnknown` slot (an object with the single key `petrelDecodingFailure`, holding the
  reason and the record's original `$type`) and `decodingFailure` reports it; `decoded(_:)` returns `nil`, so
  apps render it as unsupported content. The placeholder is ordinary data and survives any
  encoder. `ATProtoDecoding.decodeStrict` and decoding `ATProtoData` directly still throw.

## [2.1.0] - 2026-12-02

Petrel 2.1.0 adds the native Petrel Rust SDK workspace (`rust/`, supporting native and `wasm32`
targets), brings the Kotlin SDK to full feature parity with Swift, moves Spaces URIs to the
November 24 `at:space/` alpha form, syncs the standard AT Protocol / Bluesky / Ozone lexicons
across Swift, Kotlin, and Rust, and delivers wire-compatibility, streaming, and multi-account
reliability fixes across all three SDKs.

### Added

- **Petrel Rust SDK** (`rust/`): multi-crate Rust workspace (`petrel-core`, `petrel-crypto`,
  `petrel-api`, `petrel-ozone`, `petrel-lexicon`, `petrel-oauth-scopes`, `petrel-win-acl`,
  `petrel`, `petrel-atproto`, `petrel-bsky`, `petrel-load`, `petrel-repo`, `petrel-server`,
  `petrel-plc`, `petrel-spaces`, `petrel-firehose`, `petrel-jetstream`) for native and browser (`wasm32`)
  targets, with Rust Lexicon code generation, canonical JSON and DAG-CBOR, identity and PLC
  resolution, OAuth 2.1 client and server (DPoP, CAB, service auth, Axum XRPC and WebSocket
  subscription routes), MST/CAR repositories, Spaces, firehose/Jetstream streaming, Lexicon
  runtime validation, Bluesky helpers, and Swift ↔ Rust interoperability tests. (#89, #92, #93,
  #94, #95, #96, #97, #98, #99, #101, #103, #106, #107, #110, #112, #113, #115, #116)
- **Petrel Kotlin SDK**: streaming reconnect, cursor persistence, and Jetstream support;
  constant-time secp256k1/P-256 signing; repository diff and MST proof verification; OAuth client
  and server coverage; account-targeted gateway logout, named requests, and direct-OAuth logout;
  and Maven Central publishing metadata. (#116, #119, #126)
- **Swift multi-account gateway logout**: account-targeted gateway logout and gateway session
  revocation on account removal without disturbing another active account's session. (#127, #130)
- **Standard lexicon sync**: synced `com.atproto`, `tools.ozone`, `app.bsky`, `chat.bsky`, and
  `network.bsky` lexicons from `bluesky-social/atproto` and `bluesky-social/bsky` across Swift,
  Kotlin, and Rust (including `petrel-ozone`), and extended the scheduled `sync-lexicons` workflow
  to regenerate all Rust projections alongside Swift and Kotlin. (#129, #131)

### Changed

- The Kotlin 2.1.0 SDK uses `Long` for Lexicon integers whose allowed values can exceed a
  signed 32-bit range, including counts, byte offsets and array items. A schema with both
  bounds inside that range still generates `Int`. Recompile Kotlin and Java callers of
  affected models. Pass an existing `Int` value with `.toLong()` and retain `Long` for
  received values. An array index needs a range check against its actual backing array
  before conversion to `Int`. (#116)
- Spaces URIs follow the November 24 alpha (`bluesky-social/atproto` `permissioned-data-alpha`
  at `1f510f8e`): a space is `at:space/{spaceDid}/{spaceType}/{skey}` and a record in it
  `at:space/{spaceDid}/{spaceType}/{skey}/{authorDid}/{collection}/{rkey}`. `SpaceRef` and
  `ATProtocolURI` parse, print and send only this form, in Swift and Kotlin; the alpha form
  `at://{spaceDid}/space/...` is rejected. Decoding an `ATProtocolURI` still reads the old form,
  for records written during the alpha, and keeps the string as written; `normalized()` returns
  the new form. Added `ATProtocolURI.spaceURIPrefix` and `ATProtocolURI.fromLegacySpaceURI(_:)`
  (Kotlin: `SpaceRef.SPACE_URI_PREFIX`, `SpaceRef.fromLegacySpaceUri`); the old form will be
  dropped before the beta. (#90)
- **Source-breaking.** Lexicon string enums are open in Swift and Kotlin: a value the lexicon does
  not list decodes to `.unknown` (Kotlin: `Unknown`) and re-encodes as written, instead of
  failing the decode. An exhaustive `switch` over a lexicon enum needs a `.unknown` arm or a
  `default`, and `init?(rawValue:)` no longer returns nil for an unlisted value. In Kotlin the
  affected types change from `enum class` to `sealed class`. (#109)
- **Source-breaking.** `ATProtocolValueContainer` gains a `.float` case, so a number with a
  fraction in an unknown record no longer fails the decode. An exhaustive `switch` over the
  container needs a `.float` arm. Recorded in `api-breakage-allowlist.txt`. (#109)
- A nested object's `$type` is kept through decode and re-encode. (#109)
- **Petrel Rust hot-path performance**: removed intermediate value-tree decoding and redundant
  copying on JSON/DAG-CBOR hot paths, boxed large generated structs, and stored `Value` objects in
  a flat map. (#121, #123)
- **Documentation**: consolidated DocC catalogs and top-level guides, added the README banner, and
  verified documentation examples against 2.0+ behavior. (#87, #100, #120)

### Fixed

- Resolving a handle on a domain that has no account now throws `IdentityError.handleNotFound`
  when the domain answers `/.well-known/atproto-did` with a large or Brotli-compressed
  "not found" page (`example.com`, for instance). It used to throw
  `IdentityError.handleLookupFailed`, which tells the caller to retry. (#102)
- A response with `Content-Encoding: br` or `deflate` whose body `URLSession` had already
  decoded is no longer rejected as an invalid stream when it is text that is not JSON.
  This affected a `/.well-known/atproto-did` answer served with Brotli. (#102)
- `HardenedIdentityHTTPTransport` returns a non-2xx response whose body is over
  `maximumResponseBytes` or cannot be decoded, with an empty body, instead of throwing. (#102)
- **Swift multi-account gateway handling**: resolved the current account over a leftover
  just-signed-in account (#114), reported a busy gateway session check as retryable instead of
  `invalidSession` (#118), and exempted single-use auth token XRPC queries
  (`com.atproto.space.getDelegationToken`, `com.atproto.server.getServiceAuth`) from
  `RequestDeduplicator` coalescing (#124).
- **Firehose replay seam handling (Swift & Rust)**: skipped exact byte-identical repeated frames
  at the backlog-to-live handover seam in both `petrel-firehose` and Swift `PetrelFirehose`
  `EventStreamPump` instead of ending the stream, and hardened Rust firehose reconnects across
  malformed frames. (#104, #122, #128, #130)
- **Rust OAuth, wire compatibility, and security**: accepted OAuth success responses without a
  DPoP nonce header in `petrel-atproto` (#117), made token refresh safe against cancellation and
  transient failures (#105), fixed wire compatibility with deployed peers (#108), preserved Space
  response MAC negotiation, STAR archive constraints, and RFC 9421 `created` parameter
  verification in `petrel-spaces` (#111, #125), and completed the Rust SDK security review
  remediation including RustCrypto 0.14 and Win32 ACL secret-store hardening (#115).

## [2.0.0] - 2026-11-24

Petrel 2.0.0 turns the single `Petrel` library of 1.1.0 into a family of products that together
cover the AT Protocol SDK feature set: identity, cryptography, service auth, repositories, PLC,
event streams, Lexicon, OAuth client and OAuth authorization server. This section is written
for code upgrading from 1.1.0. Products other than `Petrel` are new in 2.0.0, so changes made to
them during the release cycle are not listed as breaking.

Toolchain floor: swift-tools 6.1 (Xcode 16.3 / Swift 6.1). Platforms: iOS 18, macOS 15, tvOS 18,
Linux (CI: Swift 6.1.2 on Ubuntu 22.04). See [LINUX_SUPPORT.md](LINUX_SUPPORT.md).

### Upgrading from 1.1.0: what usually needs a code change

1. Generated calls now throw for non-2xx responses instead of returning `(status, nil)`.
   Catch `ATProtoError<E>` (endpoints with declared errors) or `ATProtoXRPCError`, both of
   which carry the server's `error` and `message`.
2. Lexicon fields with `format: "cid"` are `CIDString` instead of `CID`
   (`CIDString(cid)` / `.cid`); `cid-link` fields in `subscribeRepos` messages are `ATProtoLink`.
3. Optional-and-nullable fields are `ATProtoNullable<T>?`, so "absent" and "explicit null" are
   different values (for example `ComAtprotoRepoPutRecord.Input.swapRecord`).
4. `ComAtprotoSimplespace*` is gone and Spaces follow the November 12 alpha (see *Spaces* below).
5. Exhaustive `switch` statements over `ATProtocolError`, `AuthError`, `AuthEvent` and
   `NetworkError` need the new cases.
6. Rebuild against swift-tools 6.1.
7. Generated query parameters default to their Lexicon `default`, which is now sent
   (`getTimeline()` sends `limit=50`). Pass `nil` to omit one.
8. PetrelJetstream: exhaustive `switch` statements over `JetstreamSubscriptionEvent` and
   `JetstreamSubscriptionError` need `.ignoredFrame` and `.cursorStorageFailure`.
9. Petrel no longer sends `X-Catbird-Request-Id` or `X-Catbird-Client`. A server that read them
   needs the app to opt in with `setRequestIDHeader(name:)` / `setHeader(name:value:)`.
10. Gateway mode carries its configuration: `authMode: .gateway, gatewayURL: url` becomes
    `authMode: .gateway(try GatewayConfiguration(gatewayURL:callbackURL:permissionCallbackURL:))`.
    Petrel contains no default gateway or callback host.

`api-breakage-allowlist.txt` lists every reviewed API diagnostic, and
[docs/api-compatibility/0.1.0-spaces-migration.md](docs/api-compatibility/0.1.0-spaces-migration.md)
classifies the core-type move.

### Petrel

#### Added
- `IdentityResolver`: standalone handle and DID resolution (`did:plc`, `did:web`; handles by DNS
  TXT and HTTPS well-known) with bidirectional handle verification, typed DID documents and a
  cache. Requests to third-party hosts carry no account credentials. (#43)
- Bluesky helpers on `client.bsky` (`BskyAgent`): rich text with facet detection, record verbs
  (post, reply, quote, embeds, like, repost, follow, block, mutes, threadgates, postgates,
  `upsertProfile`, video upload), typed preferences with setters, `moderateProfile` /
  `moderatePost` with muted words and labeler configuration (`configureLabelers`), and
  `at://` ↔ bsky.app URL conversion. (#44)
- Service auth: `ATProtoClient.getServiceAuthToken`, `ServiceAuthKeyResolver` (static, closure
  and caching resolvers; `IdentityResolver` conforms), and `atproto-proxy` routing per namespace
  or endpoint. Verification lives in PetrelCrypto. (#49)
- OAuth client: in-process `private_key_jwt` client authentication, a client-metadata builder,
  loopback-client configuration, token revocation on sign-out, typed account-status errors.
  Scope types come from PetrelOAuthScopes. (#45, #46)
- Generic XRPC: `ATProtoClient.query` / `procedure`, `NetworkService.xrpcQuery` /
  `xrpcProcedure`, `XRPCCallOptions`, `NetworkService.withResponseMetadata`,
  `XRPCResponseDecodingError`; generated types gain `extraFields` so unknown fields round-trip;
  `ATProtoNullable<T>`, `CIDString`; token and `knownValues` constants; permission-set types. (#52)
- Identifier syntax: `LanguageTag`, `CIDSyntax`, validating initializers that throw the new
  `ATProtocolError` cases, all checked against the official atproto syntax vectors. (#40)
- `CredentialStorageConfiguration` and `ATProtoClient(…, credentialStorage:)`: per-client
  credential storage, including `.encryptedFiles(directory:masterKey:)`. The existing
  initializers keep the platform default. (#55)
- `NetworkService.withResponseLimits(_:operation:)` runs an operation with the given
  `NetworkResponseLimits` in place of each `NetworkService`'s own limits (10 MiB by default) for
  every request it sends. Each field is clamped to 0...128 MiB. The scope covers child tasks and
  any authentication refresh or retry the requests trigger; scoped requests are not deduplicated
  with other in-flight requests, and the hardened transport checks are unchanged. (#34)
- `NetworkResponseLimits` is documented: the 10 MiB default, raising it for one call (such as
  `com.atproto.sync.getRepo`) with `withResponseLimits`, the 128 MiB clamp, and the lack of a
  streaming download API. (#65)
- `XRPCPages` pages through any cursor-paginated query (every generated query with a plain
  `cursor` parameter and output field conforms to `XRPCCursorPaginatedParameters` /
  `XRPCCursorPaginatedOutput`). It stops at a nil, empty or repeated cursor, after `maxPages`, or
  on a body-less response:
  `XRPCPages(startingAt: AppBskyFeedGetTimeline.Parameters(limit: 50)) { try await client.app.bsky.feed.getTimeline(input: $0) }`.
  (#66)
- `NetworkService.serverSentEvents(_:additionalHeaders:endpoint:as:)` backs generated
  `text/event-stream` queries. They now compile and run on Linux, refuse redirects, decode UTF-8
  split across chunks correctly, and cap one event at 8 MiB. (#66)
- `NetworkService.setRequestIDHeader(name:)` sends a fresh per-request ID under a header name the
  app chooses (never to anonymous third-party hosts). Off by default. Request deduplication
  ignores that header, so identical concurrent requests still share one call. (#64, #79)
- Lexicons synced with bluesky-social/atproto, including 3-segment and 5+-segment NSIDs. (#52)

#### Changed
- Petrel no longer calls `LoggingSystem.bootstrap`, which swift-log allows once per process, so an
  app can bootstrap its own handler at any time. On Apple platforms Petrel's loggers still write to
  the unified log; elsewhere they use the app's handler. **Migrate:** an app that relied on
  Petrel's bootstrap (unified log for its own swift-log loggers on Apple platforms, standard output
  on Linux) now gets swift-log's default, standard error, until it bootstraps itself. (#65)
- Generated query `Parameters` initializers default to the Lexicon's `default` values (integers,
  booleans, plain strings, closed enums), and those values are sent, as the spec says a client
  should. Pass `nil` to omit one. (#66)
- The default lenient decoder keeps a malformed optional field raw in `extraFields` (the property
  reads as `nil`), so writing the record back is byte-identical in JSON and DAG-CBOR and keeps its
  CID. A value set on the property wins over an extra field of the same name. Strict decoding is
  unchanged. As a result `ATProtocolValueContainer` returns `.knownType` for such a record where
  it used to return `.unknownType`. (#66)
- `setReportLabeler(did:)` and `clearReportLabeler()` are deprecated; pass the labeler to
  `client.bsky.createModerationReport(_:labeler:)`. (#66)
- Petrel sends no app-specific headers: `X-Catbird-Request-Id` and `X-Catbird-Client` are gone.
  **Migrate:** an app that wants a correlation ID calls `setRequestIDHeader(name:)`, and adds
  any client header with `setHeader(name:value:)`. (#64)
- WebSocket subscriptions carry the client's non-credential `setHeader` headers and User-Agent,
  as HTTP requests do; a third-party stream host gets only the headers the call itself set. (#64)
- Error envelopes are kept: a 401 on a client without an account and an unexpected status code
  return the server's response on the final attempt (or throw `authenticationRequired` /
  `NetworkError.responseError(statusCode:)`) instead of a bare `requestFailed`. A procedure body
  with an empty or invalid `Content-Type` is refused before sending. (#64)
- `DIDDocument.serviceEndpoint(_:)` (and `pdsEndpoint`) follow the first matching service entry
  even when it is unreadable (non-string `serviceEndpoint`, no `type`): it throws
  `invalidServiceEndpoint` instead of falling through to a later entry. (#70)
- `ATProtocolURI` documents that `format: at-uri` accepts the Spaces URI form, as the reference
  implementation does, and how to check against the specification grammar alone
  (`ATProtocolURI.isValidATURI(_:grammar: .restricted)`). No behaviour change. (#71; decision
  D17)
- Non-2xx responses from generated endpoints throw `ATProtoError<E>` / `ATProtoXRPCError`
  (previously many returned the status with a `nil` body). (#52)
- Retries: never on 501, never resend a POST after a 5xx or timeout, and honour `Retry-After` up
  to 30 s. Query values containing `+` are percent-encoded. (#52)
- `uploadBlob` still strips image metadata by default (`stripMetadata: true`), but now only for
  `image/*` bodies, losslessly and without changing format, with a pure-Swift path for JPEG, PNG,
  WebP and GIF that also works on Linux. Non-image bodies are sent exactly as given; an image that
  cannot be stripped throws `NetworkError.metadataStrippingFailed` instead of being uploaded.
  (#52; decision D8)
- Identifier parsing follows the syntax specs exactly: stricter AT-URI, datetime, language and
  URI decoding; `URI` never rewrites its input; `Handle` encodes as written; `TIDGenerator` is
  monotonic at microsecond resolution. (#40)
- `.test` handles and `did:web:localhost` resolve only in DEBUG builds. (#43)
- OAuth: authorization-server metadata errors are typed (`OAuthMetadataError`) with no silent
  fallback; `Session.isExpiringSoon` means within 60 s (was 15 minutes); an error callback other
  than `access_denied` is reported as a server error; `removeAccount` revokes tokens; a sign-in in
  flight when the client restarts must be started again; `transition:chat.bsky` alone no longer
  implies chat access. (#45)
- Muted words on a quote post that also attaches media are judged against the quoting author,
  and also cover the quoted post's own media; both are stricter than the TypeScript reference
  (local display only). (#44; decisions D11, D13 addendum)
- `setAcceptLabelers` is deprecated in favour of `configureLabelers(_:)`. (#44)

#### Breaking (with migration)
- Non-2xx responses throw (see *Changed*). **Migrate:** wrap calls in `do`/`catch`; the
  response tuple's data is non-`nil` on success. (#52)
- `format: "cid"` fields are `CIDString` (120 declarations). **Migrate:** `CIDString(cid)` to
  build, `.cid` to read a parsed `CID`. (#52)
- `subscribeRepos` `Commit.commit`, `Commit.blobs`, `Commit.prevData`, `RepoOp.cid` and
  `RepoOp.prev` are `ATProtoLink`. **Migrate:** read the CID through the link. (#52)
- Optional-and-nullable fields are `ATProtoNullable<T>?` (for example
  `ComAtprotoRepoPutRecord.Input.swapRecord`). **Migrate:** `.value(x)` for a value, `.null` to
  send an explicit null, `nil` to omit. (#52)
- Removed the untyped union arrays `AppBskyEmbedGallery.Items` / `ItemsForUnionArray` and
  `AppBskyRichtextFacet.Features` / `FeaturesForUnionArray`, and the `.unexpected` cases of
  `ComAtprotoRepoApplyWrites.InputWritesUnion` / `OutputResultsUnion`. **Migrate:** use the
  typed union arrays the generator now emits. (#52)
- Removed the namespace accessors for permission-set lexicons, which had no endpoints
  (`client.app.bsky.authCreatePosts` … `authViewAll`, `client.chat.bsky.authFullChatClient`,
  `client.com.germnetwork.declaration`). **Migrate:** delete the references. (#52)
- New enum cases: `ATProtocolError.invalidDID`, `.invalidHandle`, `.invalidNSID`,
  `.invalidRecordKey`, `.invalidDatetime`, `.invalidLanguage`, `.invalidCID` (#40);
  `AuthError.invalidClientMetadata`, `.nativeClientNoneAuthRequired`,
  `.oauthFlowStateUnavailable`; `AuthEvent.gatewaySessionRejected`; `NetworkError.streamOverflow`,
  `.responseLimitExceeded`, `.metadataStrippingFailed`. **Migrate:** add the cases or a `default`.
- Core data-model types (`CID`, `CIDCodec`, `Multihash`, `ATProtoLink`, `DAGCBOR*`,
  `OrderedCBORMap`, `CARReader`, base32 helpers) moved to PetrelCore. `import Petrel` re-exports
  them, so ordinary calls, including `ATProtoLink(cid:)`, `ATProtoLink(cidString:)`,
  `link.cid` and `Data.hexDump()`, and qualified names such as `Petrel.CID` compile unchanged.
  Rebuild; the move is not ABI-compatible. (#34)
- `NetworkService.init(baseURL:authService:)` and the memberwise `OAuthState.init(stateToken:…)`
  gained defaulted parameters. Ordinary calls compile unchanged. **Migrate:** only exact
  initializer references (`NetworkService.init(baseURL:authService:)` as a function value) need
  the new full signature or a closure. (#34)
- Removed: the SwiftASN1 conformances on `Int` and `Bool` that Petrel supplied through a
  dependency. **Migrate:** depend on and import SwiftASN1 directly if you use its APIs.
  `RepoOp.cid` is optional (the lexicon allows null). New cases on moved
  enums: `DAGCBORError.depthLimitExceeded`, `.nodeLimitExceeded`, `.unconsumedTrailingBytes`,
  `.invalidLength`; `CARReaderError.blockCIDMismatch`, `.duplicateBlockConflict`. See
  `docs/api-compatibility/0.1.0-spaces-migration.md`. (#34)
- swift-tools-version 6.1 (was 6.0). (#41)
- Gateway mode (`AuthMode.gateway`, for apps that run their own confidential-client gateway) is
  configured by the caller. `AuthMode.gateway` has an associated `GatewayConfiguration`
  (`gatewayURL`, `callbackURL`, `permissionCallbackURL`), and `ATProtoClient.init` no longer takes
  `gatewayURL:`. The gateway and callback hosts that were built into Petrel are gone; callbacks
  are matched against the configured URLs with the same strictness as before (https, same host,
  port and path, no user info or fragment). **Migrate:** replace
  `authMode: .gateway, gatewayURL: url` with
  `authMode: .gateway(try GatewayConfiguration(gatewayURL: url, callbackURL: …, permissionCallbackURL: …))`.
  The initializer throws `GatewayConfiguration.ValidationError` for a callback that is not an
  absolute https URL without user info, query or fragment. (#80)
- `switchAuthMode(.gateway(…))` is refused with `AuthError.invalidOAuthConfiguration` unless the
  client was created in gateway mode with the same `gatewayURL`; such a switch used to mix hosts
  silently. `startGatewayScopeUpgrade(requesting:for:callbackURL:)` takes `URL? = nil`, meaning
  the configured permission callback. (#80)
- Removed: the `PetrelLoad` package product, an internal load harness (the target remains:
  `swift run PetrelLoad`), and the `atproto` git submodule, which SwiftPM cloned for every
  consumer and nothing read. (#79)

#### Fixed
- A request cancelled before its data task started could hang. (#57)
- `HardenedIdentityHTTPTransport` was released mid-request on Linux ("Session invalidated");
  legacy blob objects round-trip; a `#main` fragment in `$type` is accepted. (#52)
- Rich-text `facetsAsAttributedString` could trap on out-of-range facets. (#44)
- Handle resolution on Apple platforms no longer waits out a timeout when DNS is unavailable.
  (#43)

#### Security
- A `401` from a third-party host (handle host, `did:web` host, PDS-proxied service) no longer
  triggers token refresh, request resend or logout; third-party requests carry no account
  headers and use an ephemeral session. (#43)
- OAuth authorization-server metadata must be HTTPS with an issuer equal to the fetch origin;
  protected-resource metadata, `sub` and granted scopes are checked. (#45)
- Lexicon documents fetched from the network are treated as untrusted input. (#52)
- Explicit encrypted-file credential storage fails closed when the key does not decrypt the
  existing credentials. (#55)
- An encrypted-file credential directory is bound to one key, even while empty: the first
  configuration writes an owner-only `.petrel-key-check` file, and a different key (or a damaged
  check file) fails with the new `EncryptedFileCredentialStorageError.keyMismatch(directory:)`
  before anything is written. Directories from earlier versions gain the file the next time the
  right key opens them. (#65)
- A 401 on a client without an account no longer broadcasts `autoLogout`, and `ExpiredToken` is
  recognised only as the envelope's `error` name, not anywhere in the body. Logged request
  headers redact credentials (Authorization, DPoP, Cookie and any bearer or DPoP value). (#64)

#### Spaces (permissioned data, alpha protocol)

The Spaces lexicons track an unreleased atproto proposal and change between alphas.

##### Added
- `SpaceCredentialManager.get(url:space:audience:maximumArchiveBytes:)`: the optional `maximumArchiveBytes` (default `nil`, unchanged behaviour) replaces the hardened 10 MiB response limit for a single `getRepo` request and bounds that archive's STAR verification, so callers can fetch verified repositories larger than 10 MiB. Values above `SpaceSTAR.defaultMaximumArchiveBytes` (128 MiB) are clamped; other methods ignore it. Existing calls compile unchanged.
- `NetworkService.withResponseLimits(_:operation:)` runs an operation with the given `NetworkResponseLimits` in place of each `NetworkService`'s own limits (10 MiB by default) for every request it sends, so a generated call such as `com.atproto.space.getRepo` or `com.atproto.space.getBlob` can accept a larger response. Each field is clamped to 0...128 MiB (`SpaceSTAR.defaultMaximumArchiveBytes`). The scope covers child tasks and any authentication refresh or retry the requests trigger; scoped requests are not deduplicated with other in-flight requests, and the hardened transport checks are unchanged. Requests outside a scope keep their limits.
- `SpaceCredentialManager.get(url:space:audience:maximumArchiveBytes:maximumBlobBytes:)`: the optional `maximumBlobBytes` (default `nil`, unchanged behaviour) replaces the hardened 10 MiB response limit for a single `getBlob` request, clamped to 128 MiB, as `maximumArchiveBytes` does for `getRepo`. Other methods ignore it, and `maximumArchiveBytes` still does not apply to `getBlob`. Existing calls compile unchanged.

##### Changed
- **Breaking:** Spaces lexicons and the generated Swift and Kotlin bindings follow the November 12,
  2026 alpha (atproto `d4def6e9`, npm `0.0.0-spaces-alpha-20261112204144`), vendored
  byte-for-byte; this includes the November 5 STAR framing. Compared with 1.1.0, every
  `ComAtprotoSimplespace*` type and `ATProtoClient.Com.Atproto.Simplespace` are gone: spaces live
  in `com.atproto.space` (create, update, get and delete a space with one `policy` union; records,
  blobs, sync), `com.atproto.memberspace`, `com.atproto.managedspace` and
  `com.atproto.personalspace`. Code written against the October alphas on `main` needs these
  renames (#73):

  | Before | After |
  | --- | --- |
  | `getSpaceCredential`, `credentialKid` | `authorizeSpaceSync`, `credentialKey`, optional `notify`; output adds `spaceRev` |
  | `listRepos`, `.Repo` | `listWriters`, entries `ComAtprotoSpaceDefs.RepoWrite` or `.RepoRemoved` |
  | `notifyWrite`, `notifyCredentialRevoked` | `notifyRepoUpdate`, `notifyCredentialsRevoked` |
  | `registerNotify`, `unregisterNotify`, `notifySpaceDeleted` | removed; new `confirmRegistration`, `notifySpaceUpdate` |
  | `memberspace.putMember` / `removeMember`, `ListMembers.Member` | `putMembers` / `removeMembers` (arrays), `ComAtprotoMemberspaceDefs.Member` |
  | `managedspace.checkUserAccess` (`user`, `access` → `authorized`) | `checkAccess` (optional `repo`, `clientId` URI → `read`, `write`) |
  | `createSpace` / `getSpace` output `uri`; `listSpaces` `did`, entries `{ uri }` | `space`; `spaceDid`, entries `{ space, repoRev?, data?, spaceRev? }` |
  | `removeWriter` input `did`; `listRecords` `reverse`; `listBlobs` `since` | `repo`; removed; removed |
  | `listRepoOps` output `commit?` | `commit`, required on every page |
  | Errors `NotSpaceOwner`, `UserNotAuthorized`, `BadSpaceMac`, `MalformedCursor` | `NotAuthorized`, `AccountNotAuthorized`, `InvalidSpaceMac`, `InvalidCursor`; new `RepoTakendown`, `RepoDeactivated`, `RegistrationNotConfirmed`, `InvalidRepoFile`, `RepoMismatch`, `InvalidSpaceMeta` |
  | Space declaration `name`, `nameLang` | optional `title`, `titleLang` |

- **Breaking:** `SpaceCredentialManager` speaks the November 12 protocol only; the older MAC
  headers and secret derivation are gone, with no dual support. (#73)
  - Credentials come from `authorizeSpaceSync` with a fresh P-256 `did:key` as `credentialKey`,
    the delegation token and any client attestation; Petrel does not register for
    notifications. The credential must be an `atproto-space-credential+jwt` naming `#atproto`.
  - `get(url:space:audience:…)` sends `Authorization: Atproto-Space-Credential <credential>`,
    `Atproto-Space-Audience` and an HTTP Message Signature over both (label and tag
    `atproto-space-credential`), in place of Spaces DPoP. Ordinary OAuth DPoP is unchanged.
  - Response MACs are HTTP Message Signatures requested with `Accept-Signature`: exactly one,
    covering exactly `Atproto-Space-Commit` (checked against the body or archive metadata) or
    `Atproto-Space-Record` (checked against the URI and recomputed CID). The key is an HPKE
    export-only secret (RFC 9180, P-256, HKDF-SHA256, `info="atproto-mac"`), fresh for every
    request, page and retry. A `getRepo` MAC is checked before the archive is parsed, and the
    archive is returned only after full STAR verification.
  - STAR archives use `0x01` before each pair and one final `0x00`, with limits of 64 KiB
    metadata, 4 KiB keys and 1 MiB values, served as `application/vnd.dasl.star`.
  - Errors: `SpaceDeleted` is checked first; `SpaceNotFound` and `AccountNotAuthorized` are
    `authorizationRefused`; `RepoTakendown`, `RepoDeactivated` and `UpstreamFailure` are exchange
    failures and never mean the space is gone. A `401 CredentialRevoked` drops the cached
    credential.
  - API: `SpaceMAC.commit`, `SpaceMAC.record` and `SpaceMAC.verify(mac:expected:)` are removed
    (verification happens inside `SpaceCredentialManager`); `SpaceSTAR.verify` drops `sharedSecret:`
    and `mac:`. New: `SpaceCredential.spaceRev`, `SpaceSTAR.maximumMetadataBytes`,
    `SpaceSTAR.maximumKeyBytes`.

##### Fixed
- `SpaceCredentialManager` reuses a cached space credential until its `exp` less min(60 s, half its issued lifetime `exp - iat`), bounded by that lifetime from local receipt. The previous flat 60 s margin never reused a 60 s credential, so every read repeated the delegation and credential exchange.
- Credential-exchange errors keep their protocol names. `SpaceNotFound` at HTTP 400 (the reference host) or 404 (Swan) is now `SpaceCredentialError.authorizationRefused` with error `SpaceNotFound` (previously `exchangeFailed`, which dropped the name or kept it only inside the raw body); it never means deletion. `InvalidClientAttestation` remains `tokenRejected` with that error name, but its description names the client attestation instead of the delegation token, and it no longer triggers the `describeServer` evidence probe. No enum cases were added, so exhaustive switches still compile.
- `SpaceHostResolver.fetchDIDDocument(for:urlSession:limits:)` (when no `urlSession` is passed) and `SpaceHostResolver.fetchBoundedPublicJSON(from:limits:fixtureSession:)` invalidate the hardened session they create for each call once its request finishes. URLSession keeps a strong reference to its delegate until it is invalidated, so every call previously leaked that session and its delegate.
- A `SpaceHostResolver` or `SpaceCredentialManager` that creates its own session (no `urlSession` passed) invalidates it when it is released, so a short-lived resolver or manager no longer leaks its session and delegate. A session passed in remains the caller's to invalidate.

### PetrelCore (new product)
- CID, DAG-CBOR, DAG-JSON bridge and CAR reading, extracted from `Petrel` (which re-exports
  it). `Dictionary` conforms to `DAGCBOREncodable`. (#34, #38, #52)
- The DAG-CBOR encoder throws for `UInt` and `UInt64` values above `Int64.max`, because the data
  model's integer is a signed 64-bit value. Decoding is unchanged. (#75)

### PetrelCrypto (new product)
- P-256 and K-256 keypairs behind one `ATProtoSigner` / `ATProtoKeypair` / `ATProtoPublicKey`
  API, `did:key` and Multikey encoding, low-S signing and strict low-S verification (with an
  explicit opt-in for malleable signatures), external signers and a Secure Enclave signer on Apple
  platforms. (#41)
- `ServiceJWT` signing with any signer on both curves, and `ServiceAuthVerifier`, which checks
  signature, `aud`, `lxm`, lifetime and clock skew using a pluggable issuer-key resolver
  (`Petrel` supplies one that reads the issuer's DID document). Verified against
  reference-generated vectors. (#41, #49)
- PetrelCrypto service JWTs can bind an XRPC request body through the `requestBodyDigest` claim.
- K-256 uses `21-DOT-DEV/swift-secp256k1` (module `P256K`) in place of the GigaBitcoin package.
  (#41, #56; decision D10)
- `P256Keypair` and `K256Keypair` no longer expose the private scalar through `dump` or `Mirror`;
  their reflection shows only the public `did:key`. (#70)
- Strict JWT verification reports a high-S signature with the same
  `.unauthorized("JWT signature is not a canonical low-S compact signature")` on P-256 and K-256
  (P-256 used to throw `.malformed`). (#70)
- `CachingServiceAuthKeyResolver` follows an issuer's key rotation at the first forced refresh
  instead of refusing its tokens for up to 30 seconds; forced refreshes are still rate-limited.
  (#70)
- Service auth: lookups that share an in-flight key fetch all get the key the cache settled on, so
  a forced refresh that finishes first is never undone by a slower ordinary fetch. (#70)

### PetrelRepo (new product)
- Repository primitives: Merkle Search Tree, commits, CAR import and export, record proofs.
- `Repository`: open a repository from a CAR (verifying the commit signature and the whole
  tree), list and fetch records, build and verify inclusion and exclusion proofs, apply writes as
  a new signed commit with its diff CAR, and export. `Repository.create` starts an empty one and
  refuses, before signing, a first commit its own limits could not export. (#48)
- Commits are signed and verified on P-256 and K-256 through `ATProtoRepositoryCommitSigner`
  (any `ATProtoSigner`); high-S signatures are refused, and legacy version 2 commits and a
  non-null `prev` can be read. (#48)
- Every ceiling is configurable through `PublicRepositoryLimits`; `.networkScale` (what
  `Repository` uses) admits 20 million records. A commit that would cross one throws
  `RepositoryError.limitExceeded(_:limit:)` with a `RepositoryLimitKind` (`.records`, `.mstNodes`,
  `.carBlocks`, `.carBytes`, `.blockBytes`); a record that does not decode throws
  `.invalidRecord(path:)`. Imports stream into a `RepositoryBlockStore`, file-backed or in
  memory. (#48)
- `RepositoryCommitDiff` computes diffs with their covering proofs, verifies operation inversion,
  and verifies a firehose `#commit` or `#sync` event from its own fields (`verifyCommitEvent`,
  `verifySyncEvent`). Both refuse a revision more than `maximumClockSkew` (300 seconds by default)
  ahead of `now` with `revisionInFuture`, before any key lookup, and `verifyCommitEvent` refuses
  more operations than `limits.maximumWrites` (`tooManyOperations`) or more block bytes than
  `limits.maximumRelevantBlockBytes` (`blocksTooLarge`). (#48, #75)
- `IdentityResolver` and `CachingServiceAuthKeyResolver` conform to
  `RepositorySigningKeyResolver`, so event verification can use keys read from the account's DID
  document; `CachingServiceAuthKeyResolver(upstream: IdentityResolver())` is the recommended
  resolver for a live firehose. `Repository.signingKey(fromDIDDocument:did:)` applies the identity
  layer's `#atproto` verification-method rule and checks the document's `id`. (#75)
- Repositories Petrel writes (secp256k1 and P-256) are checked by the TypeScript reference
  implementation, `@atproto/repo` 0.11.5: full-repository verification, an independently built
  MST root, diff verification against the previous export, inclusion and absence proofs, and
  refusal under another key or DID. The test runs nightly in CI (`ts-repo-interop`) and locally
  with `PETREL_TS_INTEROP_DIR`; see `Tests/PetrelRepoTests/Vectors/repo-ts-interop/README.md`.
  (#75)
- Tested against the official MST, data-model and commit-proof vectors and a real exported
  repository (1,868 records, K-256); exercised up to 250,000 records. (#48)
- **Breaking:** `CID.parse` rejects non-canonical strings, and `CARReader` requires a version and
  at least one root. Structural CIDs must be in the blessed format; links inside record data are
  still accepted on read and kept byte for byte. `PetrelCID` is deprecated (use `CID`). (#48)

### PetrelPLC and PetrelPLCPDS (new products)
- Read every operation a PLC directory serves (document, data, operation log, audit log, last
  operation, export as an async sequence), verify audit chains including the 72-hour recovery
  window, create (including legacy genesis operations) and sign updates with any
  `ATProtoSigner` on either curve. Reads are lenient and writes strict; directory errors are typed
  (`.notFound`, `.rejected`, `.rateLimited`, `.unavailable`). (#47)
- `PetrelPLCPDS`: change a `did:plc` identity through the PDS that hosts the account. (#47)
- The one-call update helpers work for identities whose current operation repeats a rotation key
  or alias, including legacy accounts whose recovery key equals their signing key. (#70)
- `PLCClientConfiguration.production()` checks writes against
  `PLCOperationLimits.referenceDirectory` (plc.directory's 4,000-byte, 10-alias, 10-service
  limits) by default, so an operation plc.directory would reject is refused before it is sent.
  Pass `operationLimits: .specification` for the previous limits. (#70)
- The built-in transport is `URLSessionPLCTransport`. The earlier name,
  `AsyncHTTPClientPLCTransport`, is deprecated; it never used AsyncHTTPClient. (#79)

### PetrelFirehose and PetrelJetstream (new products)
- `EventStreamSubscription<Message>` for any Lexicon subscription, `LabelSubscription`, the
  repository firehose with commit verification, and a Jetstream client (`/subscribe`,
  `options_update`, zstd). Unknown message types are skipped, sequence gaps are reported as
  events, error frames end the stream with a typed `EventStreamError`, reconnection with the last
  cursor is opt-in, and consumption is pull-based so a slow consumer applies backpressure. (#42)
- The WebSocket transport is replaceable (`FirehoseWebSocketSessionFactory`). The built-in
  `URLSession` transport needs a WebSocket-capable libcurl on Linux; see LINUX_SUPPORT.md.
- Jetstream reports frames it cannot use (malformed, undecompressable, unknown type, undecodable
  payload, duplicate `seq`) as `JetstreamSubscriptionEvent.ignoredFrame(JetstreamIgnoredFrame)`
  instead of dropping them silently; on the v2 API the cursor moves past one that carries a new
  `seq`. A compressed frame that does not decompress no longer reconnects at the same cursor
  forever. **Breaking** for exhaustive switches: add `case .ignoredFrame: break` to keep the old
  behaviour. (#61)
- A failed cursor `loadCursor()` or `saveCursor(_:)` ends the Jetstream stream with
  `JetstreamSubscriptionError.cursorStorageFailure(operation:message:)`; a failed load used to
  start silently at the live tip. (#61)
- `RelayCommitEvent.verify(keyResolver:limits:policy:now:maximumClockSkew:)` and
  `RelaySyncEvent.verify(keyResolver:limits:now:maximumClockSkew:)` verify a firehose event in one
  call with `PetrelRepo` (signature under the account's current key, revision, operation inversion
  to `prevData`, record blocks). Verification is opt-in: the subscription delivers events as
  received. A commit event without `prevData` throws `missingPreviousData`; a malformed operation
  throws `malformedOperation(path:)`. `RelayRepoOp.repositoryOperation(keySyntax:)` and
  `RelayCommitEvent.repositoryOperations(keySyntax:)` convert operations for `PetrelRepo`. (#75)
- `RelayFinalStateVerifier.verify(relay:reference:)`; the earlier `verify(relay:swan:)` spelling
  is deprecated. (#79)

### PetrelLexicon and PetrelOzone (new products)
- `PetrelLexicon`: parse Lexicon documents (`LexiconDoc`), hold them in a `LexiconCatalog`,
  validate data against them (`LexValue`), and resolve schemas from the network
  (`DefaultLexiconResolver`). Checked against the official Lexicon interop vectors. `LexValue`
  decoded through `Codable` keeps Foundation's 38-significant-digit limit; use `LexValue(json:)`
  to reject such numbers. (#52; decision D12)
- `PetrelOzone`: the generated `tools.ozone` moderation-service API. (#52)

### PetrelOAuthScopes (new product)
- One OAuth scope and permission grammar (`ATProtoScope`, `ATProtoScopeSet`, permission sets
  and `include:` expansion) shared by the OAuth client and server. Accept/reject and canonical
  form follow the TypeScript reference; the cases where that differs from the spec text are
  documented and pinned by tests. `ScopePermission.grantingScope(for:)` returns a scope string
  only when it parses back and covers the target. (#46; decisions D9, D14)

### PetrelOAuthServer (new product)
- A framework-agnostic AT Protocol OAuth authorization server and resource-server verifier
  (`OAuthResourceServerVerifier`): PAR, PKCE S256, DPoP with nonces and replay protection,
  ES256/ES256K, `private_key_jwt` and loopback clients, refresh-token rotation with family
  revocation, revocation, metadata, and permission sets. Interoperates with
  `@atproto/oauth-client-node`. (#51)
- Client metadata is fetched only over a transport that pins the addresses it approved, which
  closes a DNS-rebinding hole; any other transport is refused unless the host sets
  `OAuthRemoteFetchPolicy.allowsUnpinnedTransport`. There is no default transport. (#51;
  decision D13)
- Signed (`.signedJWT`) access tokens are capped at 15 minutes, since a stateless resource server
  cannot see a revocation; a configuration with a longer lifetime now fails validation, and the
  verifier refuses longer signed tokens. Opaque tokens keep the 30-minute limit. (#63)
- Expired state is purged while the server handles requests, at most once per
  `expiredStatePurgeInterval` (5 minutes by default, `nil` to turn off); hosts can call
  `purgeExpiredState()` themselves. (#63)
- `retiringAccessTokenKeys` are published in `/oauth/jwks` after the current key and still
  accepted, for key rotation. (#63)
- Each authorization has its own flow cookie, so two tabs or two applications signing in at once
  no longer overwrite each other. (#63)

### PetrelOAuthServerLexicon (new product)
- `AuthenticatedOAuthLexiconResolver` resolves `include:` permission sets the way
  `@atproto/lex-resolver` does: DNS `_lexicon` TXT to a DID, the DID document to the PDS and key,
  then `com.atproto.sync.getRecord`, accepting the record only when the signed commit, the DID and
  the MST proof all check out. Every fetch goes through the address-pinning transport rules
  (D13). Without it, the authorization server refused every `include:` scope unless the host wrote
  its own resolver. (#62)
- Commit signatures are verified with PetrelRepo's `ATProtoRepositoryCommitVerifier`, on P-256 and
  secp256k1, low-S compact signatures only. (#74)

### PetrelOAuthServerNIO and PetrelOAuthServerHummingbird (new products, opt-in package traits)
- `PetrelOAuthServerNIO` (trait `OAuthServerNIO`; swift-nio and swift-nio-ssl) holds
  `PinnedNIOOAuthRemoteTransport`, the address-pinning transport `PetrelOAuthServer` requires for
  fetching client metadata, for a server built on any framework. (#76)
- `PetrelOAuthServerHummingbird` (trait `OAuthServerHummingbird`, which enables `OAuthServerNIO`)
  is the Hummingbird adapter: `OAuthServerHummingbird`, `OAuthResourceChallenge`,
  `OAuthClientAddressPolicy` and `OAuthServerRequestContext`. It re-exports
  `PetrelOAuthServerNIO`. (#72, #76)
- To use one, name the trait in the package dependency, for example
  `.package(url: "https://github.com/joshlacal/Petrel.git", from: "2.0.0", traits: ["OAuthServerHummingbird"])`,
  from a manifest with swift-tools-version 6.1 or later. With a trait off, the product's types are
  unavailable stubs whose message names the trait to enable. (#72, #76)
- Consumers that enable no trait: Swift 6.2 and later do not fetch hummingbird, swift-nio or
  swift-nio-ssl; Swift 6.1 fetches them and builds nothing from them. The root `Package.resolved`
  is the default-trait resolution and carries no pins for those packages. (#72, #76)

### Server/ (nested package)
- The runnable `petrel-oauth-server-example` and the package's tests. The Hummingbird adapter and
  the pinned transport it used to hold are now the root products above. (#51, #72)
- The connection's client address reaches the account authenticator (`OAuthServerRequestContext`);
  `clientAddress: .forwardedFor(trustedProxies:)` uses `X-Forwarded-For` only from a trusted
  proxy. `ExampleServer.router()` returns `Router<OAuthServerRequestContext>`. The example server
  uses `AuthenticatedOAuthLexiconResolver`. (#62, #63)
- `ExampleServer.init` takes an optional `clientFetcher:` for client metadata and JWKS fetches;
  the default is unchanged. (#69)
- CI builds and tests the package on macOS and Linux (`oauth-server.yml`), and nightly runs the
  reference TypeScript client (`@atproto/oauth-client-node`) against the example server: a
  loopback public client, a discovered https public client, and a discovered `private_key_jwt`
  client with a `jwks_uri`, fetched over TLS through the pinned transport. (#67, #69)
- `PetrelClientInteropTests` runs Petrel's own `ATProtoClient` (public OAuth and CAB) against the
  example server: discovery, PAR with the nonce retry, sign-in, code exchange, resource calls, a
  DPoP nonce rotation, refresh and revocation. Known client behaviour it records: against a
  loopback `http` server, credentials are not attached up front, so each resource call is first
  refused with 401 and then succeeds after a refresh. `https` servers are unaffected. (#68)

### Kotlin bindings
- Binary-output endpoints return raw bytes. (#37)
- Kotlin 2.4, Ktor 3.6, Gradle 9.9 with a checksum-verified wrapper; regenerated with the
  Spaces lexicons. (#33, #36, #38, #56)

### Generator
- Any NSID shape and every Lexicon definition type; invalid Lexicons are refused; CI requires
  regeneration to produce an empty diff; the `petrel-lexgen` package plugin generates Swift from
  your own Lexicons. (#52)
- An inline object whose generated name collides with a named definition gets an `Object` suffix
  instead of failing generation. (#66)
- `petrel-gen`, a command-line front end to the generator for Lexicon overlay packages driven by
  a `petrel-manifest.json`, and `PetrelCodegenPlugin`, a SwiftPM command plugin
  (`swift package plugin petrel-codegen`) that runs an installed `petrel-gen` without network
  access. [CODEGEN.md](CODEGEN.md) is the guide. (#77)
- Example packages under `Examples/`: a SwiftUI app that signs in with loopback OAuth, a custom
  Lexicon overlay with its generated code, and a Jetstream command-line tool. (#77)
- Documentation: thirteen DocC catalogs (every product except the two trait-gated OAuth server
  transports), and every Swift code block in the README, GETTING_STARTED.md and the catalogs is
  typechecked in CI by
  `Scripts/validate-documentation.sh`. (#77)
- Documentation: a "Reading Feeds and Threads" guide (timeline, author feeds, custom feeds,
  threads and paging), and `.github/workflows/docs-pages.yml`, which publishes the combined
  DocC site from `main` to https://joshlacal.github.io/Petrel/.
- CI: a scheduled `Live network smoke` workflow runs the firehose, labeler, Jetstream and identity
  live tests (never on pull requests). (#61)
- CI: `Scripts/tests/check-app-specific-names.sh` fails a pull request that names a specific
  application in library sources, the generator or its templates; reviewed exceptions are in
  `Scripts/app-specific-names-allowlist.txt`. (#79, #80)

### Dependencies
- Used only by the `OAuthServerNIO` and `OAuthServerHummingbird` traits: hummingbird 2.26.0 or
  later, swift-nio 2.105.0 or later, swift-nio-ssl 2.37.6 or later. (#72)
- swift-crypto `"3.15.1"..<"6.0.0"`, swift-log 1.15.1 or later, swift-async-dns-resolver
  `0.8.x`, swift-secp256k1 `0.25.x`, swift-docc-plugin from the `swiftlang` organisation,
  vendored BLAKE3 1.8.7. (#56)

## [1.0.0] – [1.1.0] - 2026-07-17 to 2026-08-18

Released as tags 1.0.0 through 1.1.0 (prepared as a release candidate before the 1.x tags
were cut; recorded together here).

### Added
- Exact typed AT Protocol errors for generated queries and procedures.
- A lossless DAG-CBOR/DAG-JSON bridge for Blob, Bytes, CID, null, and integer values within the signed 64-bit range.
- A generated-value-container decoder that preserves primitive roots, special link/byte objects, unknown fields, and re-encodable fallback values.
- Deterministic generated-source ownership, stale-file removal, and pinned release tooling.
- A two-overlay compiler fixture proving PetrelCatbird and PetrelBluemoji can extend one Petrel-owned `Blue` namespace.
- A fail-closed DocC validator that treats documentation diagnostics as errors and compile-checks every Swift example in the public guides under the sealed release toolchain.

### Changed
- Generated namespace reference classes are immutable `Sendable` structs. This was an intentional source compatibility break for code that named or relied on namespace class identity.
- Petrel now owns shared overlay namespace roots; overlays add only their child namespaces.
- Public installation documentation targets the iOS 18/macOS 15 platform floors.
- The SPM release gate is explicitly Swift-scoped; Kotlin publication and parity remain outside it.
- PetrelLoad rejects unsupported scenarios and invalid base URLs, propagates OAuth setup and verification failures, and exits nonzero when stress requests fail.

### Fixed
- Generated wire discriminators preserve exact lexicon fragments, including underscore-bearing Bluemoji format identifiers.
- Declared endpoint errors use exact protocol names instead of embedding descriptions in raw values.
- DAG-CBOR decoding rejects invalid ATProto link CIDs and malformed/out-of-range numeric values without losing valid unpadded byte values.
- Registered typed values preserve their top-level `$type` framing across JSON and DAG-CBOR container round trips.
- Generated endpoints receive declared terminal HTTP errors after the existing authentication and retry pipeline, allowing their typed error parsers to inspect the real response body.
- Regeneration removes only stale files carrying Petrel's exact generated-source ownership header.
- Authentication refresh callers now await the shared refresh task and receive its actual result or failure instead of an early success result.

## [0.1.0] - 2026-06-12

### Added
- MIT LICENSE.
- Manifest-driven code generation (`python3 run.py --manifest <file>`): configurable lexicon dirs, namespace exclusions, per-language outputs.
- **Overlay packages**: generate extra lexicon namespaces as a separate Swift/Kotlin package against the public core (`package.kind: "overlay"`), including namespace extensions and `ATProtocolValueContainer.registerDecoder` registration.
- Configurable keychain accessibility (`KeychainAccessibility`), default `afterFirstUnlockThisDeviceOnly`.
- `ATProtoClient.defaultBaseURL` constant.
- Typed decoder registry on `ATProtocolValueContainer` (`registerDecoder(forType:)`).

### Changed
- **OAuth reliability overhaul**: refresh tokens are only marked consumed on success or definitive `invalid_grant`; transient failures (timeout, offline, 5xx) are retried with the same token. Rotated sessions survive keychain write failures (retry + pending-key + in-memory fallback). Session writes are newest-wins; recovery never resurrects an older session. Pre-refresh session reads bypass the in-memory cache (cross-process safety with app extensions).
- All standard lexicons synced to bluesky-social/atproto (incl. chat.bsky group chats GA, `getUnreadCounts`, `tools.ozone.queue/report`).
- Generated namespace accessors are now lowerCamelCase (`client.app.bsky.authManageLabelerService`); old all-lowercase names remain as deprecated aliases for one release.
- Malformed *optional* fields in responses/records decode to `nil` with a warning instead of failing the whole response.
- Sensitive values in DEBUG logs are truncated again (full-token logging removed).
- atproto syntax validators (handle/DID/record-key/TID/datetime) now pass the official interop fixtures.
- `NetworkService`, `LogManager`, and generated namespace classes are `public` (overlay-package SPI; pre-1.0 surface).

### Removed
- `blue.catbird.*` and `place.stream.*` lexicons and generated types — moved to the private PetrelCatbird overlay package.
- Dead code: `OAuthCallbackBuffer` (stored authorization codes in plaintext UserDefaults), `SafeDecoder`, `CIDTestUtility`.
- All `print()`/`fputs()` calls in library code (routed through `LogManager`).

### Fixed
- "Session expired early": a transiently-failed refresh permanently poisoned the refresh token in-process until app restart.
- Loss of rotated refresh token when the keychain write failed after a successful refresh.
- Stale `session.backup`/`session.temp` could resurrect an already-rotated refresh token.
- Linux: secure-storage initialization failure no longer calls `fatalError` (throws `KeychainError.storageUnavailable`).

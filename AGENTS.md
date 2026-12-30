# Agent Guidelines for Petrel

Agent instructions for Petrel (`CLAUDE.md` imports this file).

Petrel provides Swift, Rust, and Kotlin SDKs for the AT Protocol and Bluesky, plus manifest-driven Lexicon code generators (`petrel-gen-swift` in `SwiftGenerator/` for Swift; `petrel-gen` in `generator/` for Kotlin, Rust, and App Intents). Each SDK pairs a hand-written runtime with deterministic bindings generated from the same vendored Lexicon corpus.

## Quick Reference

| Task | Command |
|---|---|
| Build Swift | `swift build` |
| Test Swift | `swift test` |
| Test single Swift suite | `swift test --filter <TestName>` |
| Test Rust workspace | `cd rust && cargo test --workspace --locked --all-features --exclude petrel-e2e` |
| Check Rust `wasm32` | `cd rust && cargo check --locked --target wasm32-unknown-unknown --no-default-features --features wasm -p petrel-core -p petrel-crypto -p petrel-oauth-scopes -p petrel-api -p petrel-ozone -p petrel-lexicon -p petrel -p petrel-bsky -p petrel-repo -p petrel-server -p petrel-plc -p petrel-spaces -p petrel-firehose -p petrel-jetstream` |
| Test Kotlin (`JDK 17`) | `cd kotlin && ./gradlew test --no-daemon` |
| Regenerate all SDKs | `Scripts/regenerate-generated.sh` |
| Regenerate Swift (core) | `swift run --package-path SwiftGenerator petrel-gen-swift --manifest generator/manifests/petrel-core.json` |
| Format generated Swift | `swiftformat Sources/Petrel/Generated Sources/PetrelLexicon/Generated Sources/PetrelOzone/Generated Sources/PetrelGroups/Generated Sources/PetrelGroupsInternal/Generated Tests/LexiconFixture/Generated` |
| Install local git hooks | `brew install lefthook mint && mint bootstrap && lefthook install` |
| Run hooks manually (`jj`) | `lefthook run pre-commit && lefthook run pre-push` |

## Repository Layout and Ownership

Never edit files under any `Generated/` directory (`Sources/Petrel/Generated/`, `Sources/PetrelLexicon/Generated/`, `Sources/PetrelOzone/Generated/`, `Tests/LexiconFixture/Generated/`, `kotlin/.../generated/`, `rust/petrel-api/src/generated/`, `rust/petrel-ozone/src/generated/`, `rust/petrel-lexicon/src/generated/`) by hand. The generator overwrites them on every run.

```
Petrel/
├── Sources/
│   ├── Petrel/               # Client SDK: ATProtoClient, Auth, Account, Identity, Network, Storage, Helpers, Generated/
│   ├── PetrelCore/           # Data model: CID, DAG-CBOR, CARReader, RawSpan record decoders, SIMDSerialization bridge
│   ├── PetrelCrypto/         # P-256 & secp256k1 low-S ECDSA, did:key/multikey, ServiceJWT, SpaceSetHash, SpaceMAC
│   ├── PetrelRepo/           # CAR v1, MST, v3 commits, proofs, commit diffs (draft-holmgren-at-repository-04)
│   ├── PetrelFirehose/       # subscribeRepos & generic event streams, verify(keyResolver:), §8.6 RepositoryResynchronizer
│   ├── PetrelJetstream/      # Jetstream v2/v1 JSON + zstd archive/live consumer
│   ├── PetrelPLC/            # did:plc operations, directory client, offline 72-hour audit-log verifier
│   ├── PetrelPLCPDS/         # PDS-coordinated PLC operation flow
│   ├── PetrelOAuthScopes/    # 7-family + space: OAuth permission grammar (at:space/ and at:global targets)
│   ├── PetrelOAuthServer*/   # Embeddable OAuth 2.1 AS/RS + Lexicon resolver + trait-gated NIO/Hummingbird adapters
│   ├── PetrelOzone/          # Generated tools.ozone.* overlay product
│   ├── PetrelLexicon/        # Runtime Lexicon v1 parser, bundled schema catalog, validator, and _lexicon resolver
│   ├── PetrelSyntaxCore/     # Zero-allocation identifier & datetime syntax primitives
│   ├── PetrelMacrosPlugin/   # Compile-time syntax and attached macros
│   └── PetrelLoad/           # Internal concurrency and load-testing executable
├── Tests/                    # Swift test suites, official atproto-interop-tests vectors, and ReleaseConsumers
├── generator/                # Python Lexicon code generator (`petrel-gen`: Kotlin, Rust, App Intents)
│   ├── lexicons/             # Vendored AT Protocol & Bluesky Lexicon JSON schemas + provenance manifests
│   ├── manifests/            # petrel-core.json, petrel-ozone.json, petrel-groups.json, petrel-groups-internal.json
│   └── templates/            # Jinja2 templates for Kotlin, Rust, and App Intents output
├── SwiftGenerator/           # Swift Lexicon code generator (`petrel-gen-swift`; authoritative Swift backend + model export)
├── Benchmarks/               # SwiftSerialization benchmark harness (SIMDSerialization vs Foundation)
├── kotlin/                   # Kotlin/JVM 17 SDK (`:petrel-kotlin` and `:petrel-ozone-kotlin`)
├── rust/                     # 19-crate Rust workspace (MSRV 1.88, edition 2024, resolver 3, native + wasm32)
└── Server/                   # Independent SwiftPM package (`petrel-cab-server` & `petrel-oauth-server-example`)
```

### Hand-Written vs Generated Boundary

- `**/Generated/`: Machine-generated from Lexicon JSON schemas. Modify `SwiftGenerator/` (for Swift), `generator/templates/` or `generator/` Python modules (for Kotlin/Rust), or `generator/lexicons/` (via `Scripts/sync-standard-lexicons.sh` / `Scripts/vendor-space-lexicons.sh`) and regenerate.
- Hand-written Swift targets (`Sources/Petrel*` outside `Generated/`): Core networking, OAuth/gateway/CAB coordination, `SIMDSerialization` codecs, `draft-holmgren-at-repository-04` repo/firehose engines, and secure credential stores.
- `Server/`: Independent Swift package implementing the Client Assertion Backend (`petrel-cab-server`) and runnable Hummingbird OAuth example (`petrel-oauth-server-example`). Root `Petrel` products never depend on `Server/`. Test with `cd Server && swift test`.

## Code Generation Pipeline

Swift Lexicon generation is owned by `petrel-gen-swift` (`SwiftGenerator/`), which also exports the canonical Lexicon model consumed by the Python Kotlin and Rust emitters (`generator/`, requiring only `jinja2` and `aiofiles` — `orjson` was retired in 3.2.0):

- **Swift entry point**: `swift run --package-path SwiftGenerator petrel-gen-swift --manifest <manifest>` (or `swift package --allow-writing-to-package-directory --allow-network-connections all:443 petrel-lexgen --manifest <manifest>` in overlay packages).
- **Kotlin / Rust entry point**: `python3 run.py --manifest <manifest> --language kotlin|rust` (or `petrel-gen generate --manifest <manifest> --language kotlin|rust`). Passing `--language swift`, `--language both`, or default `--language all` on a manifest with a `swift` section fails closed and directs callers to `petrel-gen-swift` / `petrel-lexgen`.
- **Manifests**:
  - `generator/manifests/petrel-core.json` → `Sources/Petrel/Generated/`, `Sources/PetrelLexicon/Generated/`, `kotlin/src/main/kotlin/blue/catbird/petrel/generated/`, `rust/petrel-api/src/generated/`, and `rust/petrel-lexicon/src/generated/`.
  - `generator/manifests/petrel-ozone.json` → `Sources/PetrelOzone/Generated/`, `kotlin/ozone/src/main/kotlin/blue/catbird/petrel/generated/`, and `rust/petrel-ozone/src/generated/`.
  - `generator/manifests/petrel-groups.json` → `Sources/PetrelGroups/Generated/`, `kotlin/groups/src/main/kotlin/blue/catbird/petrel/generated/`, and `rust/petrel-groups/src/generated/`.
  - `generator/manifests/petrel-groups-internal.json` → `Sources/PetrelGroupsInternal/Generated/` and `kotlin/groups-internal/src/main/kotlin/blue/catbird/petrel/generated/`.
  - `Tests/LexiconFixture/lexgen.json` → `Tests/LexiconFixture/Generated/` and `rust/petrel-lexicon-fixture/src/generated/`.

To regenerate all repository projections (matching `.github/workflows/sync-lexicons.yml` and `release.yml`), run:

```bash
Scripts/regenerate-generated.sh
```

Or invoke the generators directly for a single manifest:

```bash
swift run --package-path SwiftGenerator petrel-gen-swift --manifest generator/manifests/petrel-core.json
python3 run.py --manifest generator/manifests/petrel-core.json --language kotlin
python3 run.py --manifest generator/manifests/petrel-core.json --language rust
swiftformat Sources/Petrel/Generated Sources/PetrelLexicon/Generated
```

To verify zero drift for Kotlin or Rust without writing, pass `--check` via `PYTHONPATH=generator python3 -m cli generate --manifest <manifest> --language kotlin --check` (or `--language rust`).

### SwiftFormat Rules and Round-Trip Invariant

**Petrel core pins SwiftFormat to `0.61.1`.** CI invokes `nicklockwood/SwiftFormat@0.61.1` (`.github/workflows/lint.yml`, `.github/workflows/sync-lexicons.yml`) and `Scripts/bootstrap-release-tools.sh` locks the same tag. Using a different SwiftFormat binary on `Petrel` reformats generated Swift and breaks the zero-diff round-trip gate.

Formatting across languages and overlays:
- **Petrel (Core & Ozone)**: Picks up `Petrel/.swiftformat` (4-space indentation, `--tabwidth 4`, `--wraparguments before-first`).
- **Overlay packages** (e.g. `PetrelCatbird`): Run the overlay's own pinned formatter from the overlay root so its `.swiftformat` applies (`PetrelCatbird` CI pins SwiftFormat `0.64.0`).
- **Kotlin & Rust output**: Final deterministic bytes are emitted directly by the templates (`#[rustfmt::skip] pub mod generated;` in Rust). Never run `rustfmt`, `ktlint`, or `spotless` on generated Rust or Kotlin files.

## Release Versioning and Compatibility

Downstream Swift packages consume Petrel using `.upToNextMinor(from: "4.0.0")`. **The minor version component is the API compatibility boundary**:

| Change | Version Bump | Example |
|---|---|---|
| Bug fix or internal optimization with no changes to public declarations | **patch** | `3.4.0` → `3.4.1` |
| Lexicon regeneration (e.g. weekly upstream sync `#184`) or `api-breakage-allowlist.txt` addition | **minor** | `3.3.0` → `3.4.0` |
| Deliberate breaking redesign or removal of deprecated 3.x shims | **major** | `3.x` → `4.0.0` |

Lexicon regenerations always require a **minor** bump because added properties alter Swift memberwise initializers and tightened formats (`String` → `TID`, `ATIdentifier`, etc.) break source compatibility for callers outside `.upToNextMinor(from:)`.

When shipping across Petrel and overlays: (1) tag the new `Petrel` release on `main`, (2) update `.upToNextMinor(from:)` and `Package.resolved` in overlay packages (such as `PetrelCatbird`), verify codegen freshness, and tag the overlay, then (3) update `Package.resolved` in host applications.

## High-Level Architecture

### Serialization & `draft-holmgren-at-repository-04` Conformance

- **`SIMDSerialization` (`joshlacal/swift-serialization-simd` `0.3.1..<0.4.0`)**: Powers Petrel's JSON and direct canonical DAG-CBOR record codecs (`PetrelCore` and `Petrel`). Petrel configures `_petrelNewJSONDecoderOptions()` to keep first-occurrence semantics on duplicate JSON object keys while keeping `0.3` hostile-input hardening. `ATProtoDecoding.withGenericUnknownDecoding(_:)` hydrates unknown slots to validated `ATProtoData` on any active backend.
- **Borrowed `RawSpan` record walks**: `MSTTraverser.walkRecordBlocks(commitCID:_:)` and `CARRepository.decodeRecordCBOR(_:)` (Swift) and `CARRepository::visit_records` (Rust `petrel-repo`) borrow record bytes directly from CAR buffers without per-record heap copies; Rust `to_dag_cbor` streams canonical DAG-CBOR directly from `ToValue::serialize_value`.
- **`draft-holmgren-at-repository-04` (Swift, Rust, and Kotlin)**:
  - **TIDs**: First character must be in `234567ab` so the 64-bit top bit is always clear (`c`–`j` are rejected).
  - **Binary limits**: Event-stream frames cap at **5 MiB** (`5,242,880` bytes), `#commit` `blocks` CAR payloads at **2 MiB**, and single record blocks at **1 MiB**.
  - **Strict CBOR frame rules**: Any floating-point value anywhere in an event-stream frame invalidates the frame in all decoding modes; encoders omit removed `rebase`; full-repository CAR exports write in pre-order; write-time record codecs reject zero-size (`size: 0`) or extra-field blob references while CBOR repository readers remain tolerant of legacy published records.
  - **Opt-in §8.6 firehose resynchronization (`#170`)**: `RepositoryResynchronizer` and `HTTPRepositoryResyncFetcher` / `HttpRepositoryResyncFetcher` (`FirehoseSubscription.events(resynchronizer:)` in Swift, `FirehoseSubscription::events_with_resync` in Rust, `Flow.withRepositoryResynchronization` in Kotlin) detect `prevData` discontinuities and newer `#sync` frames after cryptographic verification, fetch `com.atproto.sync.getRepo` across up to 5 SSRF-checked redirects, verify the snapshot, and replay buffered commits in order.

### Authentication & Multi-Account Coordination

Unified under `AuthStrategy` and coordinated by `actor AuthManager`:
- `AuthMode`: `.none`, `.legacy` (App Passwords), `.publicOAuth` (PAR + PKCE + DPoP), `.gateway(GatewayConfiguration)` (`ConfidentialGatewayStrategy`, coordinated via a reader-writer gate with cached `pendingGatewayUpgrade` state `#175`, `GatewaySignInFailure` diagnostics, and Kotlin progressive scope-upgrade parity `#167`), and `.cab(backendURL: URL)` (`CABOAuthStrategy` DPoP-bound client assertions).
- **Pinned-account mode & named logout**: `ATProtoClient` supports opt-in pinned-account selection mode (`#172`) and target-DID `logout(did:)` so concurrent multi-account switches cannot redirect requests or token revocations to a different account.
- **Secure storage**: Apple Keychain on iOS/macOS/tvOS; `libsecret` (`CLibSecretShim`) or AES-256-GCM `FileEncryptedStore` (`0700`/`0600`) on Linux; `PTLSECv2` AES-256-GCM with `petrel-win-acl` owner-SID DACLs on Windows in Rust.

### Networking, DNS & Spaces

- `NetworkService` & `IdentityResolver`: Bounded DNS cache with in-flight lookup coalescing and single-pass approved IP forwarding (`#176`), `inet_pton`-backed fail-closed IPv6 validation on Linux, bidirectional DNS TXT / HTTPS `.well-known/atproto-did` handle verification, and automatic `atproto-proxy` routing (with `neverProxyEndpoints` exemptions for preferences).
- **Spaces & Scope Grammar**: Supports `at:space/{spaceDid}/{spaceType}/{skey}` (`SpaceRef`, `ATProtocolURI`, `SpaceCredentialManager`, `SpaceSTAR`) and `at:global` scope/authority targets across Swift and Rust (`petrel-oauth-scopes`, `petrel-spaces`).

### Rust Workspace (`rust/`)

- 19 crates (15 publishable + `petrel` compatibility alias + `petrel-e2e`, `petrel-lexicon-fixture`, `petrel-load`), MSRV `1.88`, edition `2024`, Cargo resolver `3`.
- Enforces workspace-level `unsafe_code = "forbid"` across all non-Windows crates (`petrel-win-acl` isolates Win32 DACL FFI behind `#![deny(unsafe_code)]` and `undocumented_unsafe_blocks = "deny"`).
- Pure-Rust `wasm32-unknown-unknown` portability (`--no-default-features --features wasm`) using `ruzstd`, `p256`/`k256` `0.14`, and pure `blake3`, keeping `tokio`, `mio`, `hickory-resolver`, and `aws-lc` completely out of the `wasm32` graph.

## XRPC Calling Conventions (Swift)

1. **Labeled `input:` argument**: Endpoints with parameters or bodies take `input:`; parameterless endpoints take no arguments.
2. **Typed identifiers**: Construct `ATIdentifier`, `Handle`, `DID`, `NSID`, `RecordKey`, `TID`, `URI`, `ATProtocolURI`, or `SpaceRef` rather than passing raw strings.
3. **Return values**: Endpoints with an output schema return `(responseCode: Int, data: Output?)` and throw `ATProtoError<E>` / `ATProtoXRPCError` / `NetworkError` on non-2xx responses; outputless procedures return `Int`.

## Coding Style & VCS

- **Indentation & Concurrency**: 4 spaces (`Petrel/.swiftformat`), Swift 6 strict concurrency (`.swiftLanguageMode(.v6)`), `Sendable` boundary types, and zero `print()`/`fputs()` in library sources (`LogManager` only; enforced by `lint.yml`).
- **No app-specific leakage**: `Scripts/tests/check-app-specific-names.sh` forbids private application names in public library sources and generator templates.

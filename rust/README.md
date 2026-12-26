# Petrel for Rust

Petrel for Rust is a native + `wasm32-unknown-unknown` [AT Protocol](https://atproto.com) and
[Bluesky](https://bsky.app) SDK workspace. It provides generated Lexicon API types and XRPC
endpoints, an SSRF-hardened client runtime, OAuth 2.1 sign-in (`PAR`, `PKCE`, `DPoP`,
`private_key_jwt`, and confidential Client Assertion Backends), Bluesky helpers (`BskyAgent`,
`RichText`, moderation, preferences, label verification), `draft-holmgren-at-repository-04` CAR v1 +
Merkle Search Tree repositories, firehose (including opt-in §8.6 repository resynchronization) and
Jetstream consumers, `did:plc` directory operations, runtime Lexicon validation, Permissioned Spaces
(`at:space/` and `at:global`), and an embeddable OAuth 2.1 authorization server + Axum XRPC router.

- **Rust version**: MSRV `1.88` (Cargo resolver 3, edition 2024; developer/CI toolchain `1.100.0`).
- **Safety**: Workspace-level `unsafe_code = "forbid"` across all non-Windows crates (`petrel-win-acl` isolates the narrow Win32 DACL FFI calls behind `#![deny(unsafe_code)]` and `undocumented_unsafe_blocks = "deny"`, and compiles to an empty zero-dependency crate on non-Windows targets).
- **Targets**: Native (`macOS`, `Linux`, `Windows`) and pure-Rust browser/worker `wasm32-unknown-unknown` (`ruzstd`, `p256`/`k256` `0.14`, pure `blake3` — zero `tokio`, `mio`, `hickory`, or `aws-lc` in the `wasm32` dependency graph).
- **License**: MIT OR Apache-2.0. Repository: [github.com/joshlacal/Petrel](https://github.com/joshlacal/Petrel).

CI verifies the [bluesky-social/atproto-interop-tests](https://github.com/bluesky-social/atproto-interop-tests)
conformance suites (syntax, data-model, crypto, MST, commit proofs, Lexicon, and OAuth scopes), `draft-holmgren-at-repository-04` repository and firehose rules, and live server interoperability with the Swift and Kotlin Petrel test servers. The Node OAuth client harness is in [Server/Scripts/ts-client-interop](../Server/Scripts/ts-client-interop/README.md).

## Install

For development against this checkout, place these entries in a sibling application's
`Cargo.toml` and adjust the paths to your Petrel checkout. The implementation package
is named `petrel-atproto`. The dependency alias preserves `use petrel::…` imports.
Version 0.1.0 is a release candidate. Existing Git and path users of `rust/petrel`
can continue to use the compatibility package.

```toml
[dependencies]
petrel = { package = "petrel-atproto", path = "../Petrel/rust/petrel-atproto" }
petrel-api = { path = "../Petrel/rust/petrel-api", features = ["app_bsky", "com_atproto"] }
petrel-core = { path = "../Petrel/rust/petrel-core" }
url = "2.5"

[target.'cfg(not(target_arch = "wasm32"))'.dependencies]
tokio = { version = "1", features = ["macros", "rt-multi-thread"] }
```

After version 0.1.0 is published to crates.io, applications can use the registry
dependency below and keep the same `petrel::` imports.

```toml
[dependencies]
petrel = { package = "petrel-atproto", version = "0.1" }
```

For a browser or Web Worker, set `default-features = false` and `features = ["wasm"]`
on the runtime dependency. Enable `wasm` alongside your selected namespaces in `petrel-api`.

## Quickstart

### Fetch a public profile

See [`petrel-atproto/examples/public_profile.rs`](petrel-atproto/examples/public_profile.rs) (`cargo run -p petrel-atproto --example public_profile -- bsky.app`):

```rust
use std::sync::Arc;

use petrel::net::{ReqwestTransport, SharedTransport};
use petrel::xrpc::{CallOptions, XrpcClient};
use petrel_api::generated::app::bsky::actor::get_profile::{GetProfile, Parameters};
use petrel_core::AtIdentifier;
use url::Url;

#[tokio::main]
async fn main() -> Result<(), Box<dyn std::error::Error>> {
    let actor: AtIdentifier = "bsky.app".parse()?;
    let transport: SharedTransport = Arc::new(ReqwestTransport::new()?);
    let xrpc = XrpcClient::new(Url::parse("https://public.api.bsky.app")?, transport)?;

    let profile = xrpc
        .send::<GetProfile>(Parameters { actor }, (), &CallOptions::default())
        .await?;
    println!(
        "{} (@{}) — {}",
        profile.display_name.as_deref().unwrap_or(profile.handle.as_str()),
        profile.handle,
        profile.did
    );
    Ok(())
}
```

### Confidential OAuth 2.1 with a Client Assertion Backend (CAB)

A Client Assertion Backend (CAB) is a confidential backend that holds the registered OAuth client's signing key. The
[native CAB example](petrel-atproto/examples/oauth_cab_flow.rs) starts sign-in, prints
the authorization URL, accepts the redirect URL on standard input, and fetches the
authenticated account status. Supply values for a client metadata document and CAB
you operate. Its in-memory session lasts for the lifetime of the example.

```sh
cargo run -p petrel-atproto --example oauth_cab_flow -- \
  "$HANDLE" "$CLIENT_METADATA_URL" "$REDIRECT_URI" "$CAB_URL"
```

## Publishable crates (15)

| Crate | Purpose |
| :-- | :-- |
| [`petrel-atproto`](petrel-atproto/Cargo.toml) | Client runtime: SSRF-hardened HTTP transport, typed XRPC pipeline & pagination, bidirectional identity resolution, DPoP, OAuth 2.1 (`Public`, `PrivateKeyJwt`, `Cab`), multi-account session coordination, encrypted secret storage, image metadata stripping, and service auth |
| [`petrel-core`](petrel-core/Cargo.toml) | Core AT Protocol data model: validated identifier newtypes (`Did`, `Handle`, `AtIdentifier`, `Nsid`, `AtUri`, `SpaceRef`, `Tid`, `RecordKey`, `Datetime`, `Language`, `CidString`, `Uri`), `Cid`, `Value`, streaming canonical DAG-CBOR (`to_dag_cbor`), streaming `ToValue`/`FromValue` serde bridge, subscription frames, and XRPC traits |
| [`petrel-api`](petrel-api/Cargo.toml) | Generated AT Protocol and Bluesky Lexicon models and XRPC endpoints (`app_bsky`, `chat_bsky`, `com_atproto`, `com_germnetwork`, `network_bsky`, `site_standard`) |
| [`petrel-bsky`](petrel-bsky/Cargo.toml) | Bluesky application helpers: `BskyAgent`, UTF-8 byte-accurate `RichText` facet detection & editing, moderation decision engine, `LabelSet` & `LabelSignatureVerifier`, `BskyAppURL`, and `BskyPreferences` |
| [`petrel-crypto`](petrel-crypto/Cargo.toml) | P-256 and secp256k1 low-S ECDSA signing & verification, `did:key` and legacy W3C multikey codecs, `StrictJson`, service-auth JWTs, BLAKE3 `SpaceSetHash`, and HPKE `SpaceMAC` |
| [`petrel-repo`](petrel-repo/Cargo.toml) | Repository engine (`draft-holmgren-at-repository-04`): pre-order CAR v1 reader/writer, borrowing `CARRepository::visit_records` visitor, in-memory & file block stores, Merkle Search Trees (MST), v3 commit signing/verification, inclusion/exclusion proofs, diff verification, and `Repository` facade |
| [`petrel-firehose`](petrel-firehose/Cargo.toml) | `com.atproto.sync.subscribeRepos` & label firehose WebSocket consumer, 5 MiB / 2 MiB `#commit` DAG-CBOR frame codec (zero floats), bounded backpressure channel, relay commit/MST proof verifier, and opt-in §8.6 `RepositoryResynchronizer` (`events_with_resync`) |
| [`petrel-jetstream`](petrel-jetstream/Cargo.toml) | Jetstream `v2` (`xrpc.v1.json`) and `v1` WebSocket consumer, `JetstreamFrameMetadata` (`cursor`, `witnessed_at_us`), segment/block archive reader, and pure-Rust `ruzstd` standalone + custom-dictionary decompression |
| [`petrel-plc`](petrel-plc/Cargo.toml) | `did:plc` genesis, rotation, and tombstone operations, genesis DID derivation, 72-hour recovery fork & audit-log verification, `plc.directory` client, and PDS identity coordination |
| [`petrel-lexicon`](petrel-lexicon/Cargo.toml) | Runtime Lexicon v1 schema parser, bundled schema catalog, data/record/XRPC validator (including grapheme & UTF-8 limits), and DNS TXT + repository NSID schema resolution |
| [`petrel-oauth-scopes`](petrel-oauth-scopes/Cargo.toml) | Standalone AT Protocol OAuth permission scope grammar (`atproto`, `transition:*`, `account:*`, `identity:*`, `blob:*`, `repo:*`, `rpc:*`, `include:*`, `space:*`, including `at:space/` and `at:global` targets) and admission policy |
| [`petrel-server`](petrel-server/Cargo.toml) | Embeddable OAuth 2.1 authorization server (`PAR`, `PKCE`, `DPoP`, `private_key_jwt`, `at+jwt` & shared-store revocation, `include:` permission pinning), `OAuthResourceServerVerifier`, `CabServerCore`, `ServiceAuthVerifier`, and typed Axum `XrpcRouter` |
| [`petrel-ozone`](petrel-ozone/Cargo.toml) | Generated `tools.ozone.*` moderation overlay Lexicon types and XRPC endpoints |
| [`petrel-spaces`](petrel-spaces/Cargo.toml) | AT Protocol Permissioned Spaces: `at:space/` URIs, delegation & credential JWTs, RFC 9421 HTTP message signatures, HPKE MACs, STAR archives, host service, and sync engine |
| [`petrel-win-acl`](petrel-win-acl/Cargo.toml) | Win32 owner-SID/DACL enforcement and handle-relative directory primitives backing `petrel`'s encrypted `FileSecretStore` on Windows |

The compatibility crate [`petrel`](petrel/Cargo.toml) forwards the public runtime API and features to `petrel-atproto` for existing Git and path dependencies.

Workspace-internal test and tooling crates (`publish = false`): [`petrel-e2e`](petrel-e2e/Cargo.toml) (end-to-end
Rust/Swift/TypeScript server interop suite), [`petrel-lexicon-fixture`](petrel-lexicon-fixture/Cargo.toml)
(generated `atproto-interop-tests` catalog overlay fixture), and [`petrel-load`](petrel-load/Cargo.toml)
(CLI load generator and auth-event recorder).

## SDK capabilities

The rows map directly to the 10 capability columns of [atproto.com/sdks](https://atproto.com/sdks).

| Capability | Crates | Modules | Conformance & Vector Tests | Notes & Limits |
| :-- | :-- | :-- | :-- | :-- |
| **Identifiers** | `petrel-core` | [`syntax`](petrel-core/src/syntax.rs), [`datetime`](petrel-core/src/datetime.rs), [`language`](petrel-core/src/language.rs), [`cid`](petrel-core/src/cid.rs), [`tid`](petrel-core/src/tid.rs) | [`syntax_vectors.rs`](petrel-core/tests/syntax_vectors.rs), [`space_uri.rs`](petrel-core/tests/space_uri.rs), [`tid_generator.rs`](petrel-core/tests/tid_generator.rs) | `AtUri` accepts `at:space/<did>/…` by default (pass `Grammar::Restricted` for `at://` only); scope targets also support `at:global`. `Tid` requires a leading char in `234567ab` (`draft-holmgren-at-repository-04`). |
| **Bluesky helpers** | `petrel-bsky` | [`agent`](petrel-bsky/src/agent.rs), [`richtext`](petrel-bsky/src/richtext.rs), [`moderation`](petrel-bsky/src/moderation/mod.rs), [`preferences`](petrel-bsky/src/preferences/mod.rs), [`label_set`](petrel-bsky/src/label_set.rs), [`app_url`](petrel-bsky/src/app_url.rs) | [`bsky_agent_and_urls.rs`](petrel-bsky/tests/bsky_agent_and_urls.rs), [`richtext.rs`](petrel-bsky/tests/richtext.rs), [`moderation.rs`](petrel-bsky/tests/moderation.rs), [`preferences.rs`](petrel-bsky/tests/preferences.rs) | Label signatures are verified when a `LabelSignatureVerifier` is supplied to `LabelSet`. |
| **Lexicon** | `petrel-api`, `petrel-ozone`, `petrel-lexicon`, `petrel-core` | [`schema`](petrel-lexicon/src/schema.rs), [`validation`](petrel-lexicon/src/validation.rs), [`resolver`](petrel-lexicon/src/resolver.rs), [`serde_bridge`](petrel-core/src/serde_bridge.rs), [`RUST_GENERATOR.md`](../RUST_GENERATOR.md) | [`lex_value_and_vectors.rs`](petrel-lexicon/tests/lex_value_and_vectors.rs), [`string_format_vectors.rs`](petrel-lexicon/tests/string_format_vectors.rs), [`catalog_record_vectors.rs`](petrel-lexicon-fixture/tests/catalog_record_vectors.rs), [`strict_input_nested.rs`](petrel-api/tests/strict_input_nested.rs) | Strict XRPC input decoding rejects floats, malformed optionals, and `null` on non-nullable optional fields (`LB-03`); lenient output decoding retains degraded optionals in `extra_data`. |
| **Identity** | `petrel` | [`identity`](petrel-atproto/src/identity/mod.rs), [`resolver`](petrel-atproto/src/identity/resolver.rs), [`document`](petrel-atproto/src/identity/document.rs), [`web`](petrel-atproto/src/identity/web.rs) | [`identity/tests.rs`](petrel-atproto/src/identity/tests.rs), [`resolver_and_identity.rs`](petrel-lexicon/tests/resolver_and_identity.rs) | Supports `did:plc` and host-level `did:web` with bidirectional DNS TXT / RFC 8484 DoH and HTTPS `.well-known/atproto-did` verification. |
| **Streaming** | `petrel-firehose`, `petrel-jetstream`, `petrel-core` | [`petrel-firehose`](petrel-firehose/src/lib.rs), [`resync`](petrel-firehose/src/resync.rs), [`petrel-jetstream`](petrel-jetstream/src/lib.rs), [`subscription`](petrel-core/src/subscription.rs) | [`commit_proof_vectors_tests.rs`](petrel-firehose/tests/commit_proof_vectors_tests.rs), [`frame_codec_tests.rs`](petrel-firehose/tests/frame_codec_tests.rs), [`zstd_and_wire_tests.rs`](petrel-jetstream/tests/zstd_and_wire_tests.rs) | Enforces `draft-holmgren-at-repository-04` 5 MiB frame / 2 MiB `#commit` `blocks` limits and rejects floats in all frames. Opt-in `RepositoryResynchronizer` (`events_with_resync`) recovers from `prevData` gaps and newer `#sync` frames via SSRF-checked `getRepo`. |
| **Service auth** | `petrel`, `petrel-crypto`, `petrel-server` | [`petrel::service_auth`](petrel-atproto/src/service_auth/mod.rs), [`petrel_crypto::service_jwt`](petrel-crypto/src/service_jwt.rs), [`petrel_server::service_auth`](petrel-server/src/service_auth.rs) | [`service_jwt_and_verifier.rs`](petrel-crypto/tests/service_jwt_and_verifier.rs), [`service_auth_and_xrpc_tests.rs`](petrel-server/tests/service_auth_and_xrpc_tests.rs) | `ServiceAuthState` defaults to fail-closed `ServiceAuthMethodPolicy::MatchRoute` (`lxm == nsid`). |
| **Crypto** | `petrel-crypto` | [`keys`](petrel-crypto/src/keys.rs), [`signature`](petrel-crypto/src/signature.rs), [`did_key`](petrel-crypto/src/did_key.rs), [`space_mac`](petrel-crypto/src/space_mac.rs), [`space_set_hash`](petrel-crypto/src/space_set_hash.rs) | [`vectors_crypto.rs`](petrel-crypto/tests/vectors_crypto.rs), [`crypto_key_vectors.rs`](petrel/tests/crypto_key_vectors.rs), [`spaces_crypto.rs`](petrel-crypto/tests/spaces_crypto.rs) | Enforces canonical low-S compact ECDSA on P-256 and secp256k1 (`verify_strict`); `ALLOW_MALLEABLE` is explicit opt-in only. |
| **Repo** | `petrel-repo`, `petrel-core` | [`car`](petrel-repo/src/car/mod.rs), [`mst`](petrel-repo/src/mst/mod.rs), [`commit`](petrel-repo/src/commit.rs), [`repository`](petrel-repo/src/repository.rs), [`dagcbor`](petrel-core/src/dagcbor.rs) | [`mst_vectors.rs`](petrel-repo/tests/mst_vectors.rs), [`commit_proof_fixtures.rs`](petrel-repo/tests/commit_proof_fixtures.rs), [`real_repo.rs`](petrel-repo/tests/real_repo.rs), [`data_model_vectors.rs`](petrel-repo/tests/data_model_vectors.rs) | Streaming `to_dag_cbor`, zero-copy borrowing `CARRepository::visit_records`, pre-order CAR export, Tag-42 CID links, no floats, 1 MiB record cap, write-time zero-size blob rejection (`Record::new`), and O(1)-memory preallocation caps. |
| **PLC** | `petrel-plc` | [`petrel-plc`](petrel-plc/src/lib.rs) | [`audit_and_corpus.rs`](petrel-plc/tests/audit_and_corpus.rs), [`account_identifiers_and_operations.rs`](petrel-plc/tests/account_identifiers_and_operations.rs), [`directory_client_and_pds.rs`](petrel-plc/tests/directory_client_and_pds.rs) | Covers genesis, rotation, tombstone, legacy `create`, and 72-hour recovery-key fork verification. |
| **OAuth server** | `petrel-server`, `petrel-oauth-scopes` | [`oauth::server`](petrel-server/src/oauth/server.rs), [`oauth::verifier`](petrel-server/src/oauth/verifier.rs), [`cab`](petrel-server/src/cab.rs), [`axum`](petrel-server/src/axum.rs) | [`oauth_flows_tests.rs`](petrel-server/tests/oauth_flows_tests.rs), [`dpop_tests.rs`](petrel-server/tests/dpop_tests.rs), [`rust_server_interop.rs`](petrel-e2e/tests/rust_server_interop.rs), [`ts-client-interop`](../Server/Scripts/ts-client-interop/README.md) | `prompt` parameter is not handled; embedders supply account sign-in (`OAuthAccountAuthenticating`) and connected-apps UI. |

## Features & target architecture

| Feature | Crates | Pulls in | Target |
| :-- | :-- | :-- | :-- |
| `native` (default) | `petrel`, `petrel-repo`, `petrel-firehose`, `petrel-jetstream`, `petrel-plc`, `petrel-lexicon`, `petrel-bsky`, `petrel-spaces`, `petrel-server` | `reqwest` (`rustls`), `tokio`, `hickory-resolver`, `tokio-tungstenite` | Native OS targets |
| `wasm` | All workspace crates | Browser `fetch` / `WebSocket` (`web-sys`), `gloo-timers`, `getrandom/js`, `WebCryptoDpopSigner`, DNS-over-HTTPS | `wasm32-unknown-unknown` |
| `file-store` | `petrel` | `aes-gcm` (`PTLSECv2` AAD-bound ciphertext), Unix `rustix` `0600` openat locks, Windows `petrel-win-acl` owner-SID DACLs | Unix & Windows |
| `axum` / `ws` | `petrel-server` | `axum` OAuth/CAB/XRPC routers, `DpopResourceAuth`, `ServiceAuth`, WebSocket subscriptions | Native server targets |

Native-only dependencies are isolated under `[target.'cfg(not(target_arch = "wasm32"))'.dependencies]`
tables so `wasm32-unknown-unknown` builds never pull `tokio`, `mio`, `hickory-resolver`, or `aws-lc-rs`.

In browser environments, `FetchTransport` omits ambient credentials, refuses opaque redirects, and
bounds decoded response streams; cross-origin authorization and resource servers must expose
`DPoP-Nonce` and `WWW-Authenticate` via `Access-Control-Expose-Headers`. Browser apps can bind
sessions to non-extractable WebCrypto P-256 keys via `WebCryptoDpopSigner` and `WebCryptoKeyStore`.

## Verification commands

Run from `rust/`:

```bash
# Workspace unit, integration, and conformance vector tests
cargo test --workspace --locked --all-features --exclude petrel-e2e

# Live Rust OAuth + CAB + DPoP + XRPC server interop suite
cargo test --locked -p petrel-e2e --test rust_server_interop

# Strict pedantic Clippy across all targets and features
cargo clippy --workspace --locked --all-targets --all-features -- -D warnings

# Strict zero-warning Rustdoc across all crates
RUSTDOCFLAGS="-D warnings" cargo doc --workspace --locked --no-deps --all-features

# wasm32-unknown-unknown compilation & forbidden native dependency check
cargo check --locked --target wasm32-unknown-unknown --no-default-features --features wasm \
  -p petrel-core -p petrel-crypto -p petrel-oauth-scopes -p petrel-api -p petrel-ozone \
  -p petrel-lexicon -p petrel -p petrel-bsky -p petrel-repo -p petrel-server \
  -p petrel-plc -p petrel-spaces -p petrel-firehose -p petrel-jetstream
cargo tree --locked -p petrel --target wasm32-unknown-unknown --no-default-features --features wasm -e normal
```

## License

MIT OR Apache-2.0 ([`../LICENSE-MIT`](../LICENSE-MIT), [`../LICENSE-APACHE`](../LICENSE-APACHE)), at your option.

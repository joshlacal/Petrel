# Petrel on the AT Protocol SDK page

This package proposes Swift, Rust and Kotlin entries for the community SDK directory. The website patch adds one entry to each existing Swift and Rust group and creates a Kotlin group with a language icon. The table below links each proposed rating to source or tests and identifies what a user can access at the public SDK links. The patch is a local draft for review. [SDK directory and rating definitions](https://atproto.com/sdks) · [Website source at the reviewed revision](https://github.com/bluesky-social/atproto-website/blob/7f374e7e9d11e3f011a6298d7a7e776a2a1f439e/src/components/Libraries.tsx)

## What the ratings cover

The website estimates whether each feature is complete or near-complete. Performance targets, publishing packages to registries, and production deployments are separate from its ten feature estimates. The OAuth server column measures an authorization server. An app signing in through an OAuth client alone would leave that column empty.

The source references below are relative to the Petrel repository. The Swift and Rust implementations are available on [public Petrel main at 0e6e0af4](https://github.com/joshlacal/Petrel/tree/0e6e0af40d13d0e5961434b94b120fba45bb3251). Integration revision `f7c1eb16` brings together the three SDKs. The Kotlin authorization server qualification also includes the permission-set and key-attestation changes at `2cd7e79d`. The table rates the code in that integration, with the source and tests linked relative to the checkout. Public Kotlin main at the revision above predates the new identity, PLC, service authentication, signing, local repository writer and authorization server. The three proposed URLs and the maintainer profile each returned HTTP 200 on November 30, 2026.

| Website feature | Swift | Rust | Kotlin |
| --- | --- | --- | --- |
| Identifiers | Full. DID and handle syntax, normalization, vectors. [Tests](../../Tests/PetrelTests/IdentifierSyntaxTests.swift) | Full. Typed identifier parsers run the syntax corpus. [Tests](../../rust/petrel-core/tests/syntax_vectors.rs) | Full. Normalized handles, DID and AT URI parsing, upstream syntax vectors. [Types](../../kotlin/src/main/kotlin/blue/catbird/petrel/core/types/ATProtoTypes.kt) |
| Bluesky helpers | Full. Rich text, moderation, preferences and typed app operations. [Helpers](../../Sources/Petrel/Helpers) | Full. Feed helpers, facets, moderation and preferences. [Tests](../../rust/petrel-bsky/tests) | Full. Typed agent and moderation helpers, link and mention facets with UTF-8 offsets. [Tests](../../kotlin/src/test/kotlin/blue/catbird/petrel/bsky) |
| Lexicon | Full. Schema compiler, runtime validation, typed XRPC and a custom Lexicon fixture. [Fixture tests](../../Tests/PetrelLexiconFixtureTests) | Full. Schema compiler, schema validator, typed XRPC and fixture crate. [Runtime tests](../../rust/petrel-lexicon/tests) | Full. The schema compiler generates custom types, namespaces and XRPC methods. A separately compiled JVM client called a loopback service through a generated query and correctly decoded both 12 and 9,007,199,254,740,993 with Petrel Kotlin 2.1.0 at `1fe9ca28`. [Generator](../../generator/kotlin_type_converter.py) |
| Identity | Full. Handle resolution, DID documents and bidirectional verification. [Tests](../../Tests/PetrelTests/DIDResolutionIdentityResolverTests.swift) | Full. DNS/HTTPS handle resolution, DID documents and cache. [Resolver](../../rust/petrel-atproto/src/identity) | Full. Handle resolution, did:plc and did:web, bidirectional verification and bounded cache. [Tests](../../kotlin/src/test/kotlin/blue/catbird/petrel/identity/IdentityResolutionTest.kt) |
| Streaming | Full. Firehose and Jetstream subscriptions, including loopback transports. [Firehose tests](../../Tests/PetrelFirehoseTests) · [Jetstream tests](../../Tests/PetrelJetstreamTests) | Full. Firehose and Jetstream clients, event decoding, loopback tests. [Firehose](../../rust/petrel-firehose/tests) · [Jetstream](../../rust/petrel-jetstream/tests) | Full. Firehose subscribeRepos opens a WebSocket and decodes binary event headers and typed payloads. [Transport](../../kotlin/src/main/kotlin/blue/catbird/petrel/runtime/subscription/SubscriptionTransport.kt) · [Frame tests](../../kotlin/src/test/kotlin/blue/catbird/petrel/runtime/subscription/CborFramesTest.kt) |
| Service auth | Full. Signs and verifies service JWTs, resolves keys and checks replay. [Tests](../../Tests/PetrelCryptoTests/ServiceAuthVerifierTests.swift) | Full. Issues and verifies service JWTs with explicit claim policy. [Tests](../../rust/petrel-server/tests/service_auth_and_xrpc_tests.rs) | Full. Mints and verifies ES256 and ES256K JWTs with issuer key, audience, lifetime and method checks. [Tests](../../kotlin/src/test/kotlin/blue/catbird/petrel/auth/service/ServiceAuthTest.kt) |
| Crypto | Full. Key generation, signatures, verification and did:key for P-256 and secp256k1. [Crypto tests](../../Tests/PetrelCryptoTests) | Full. Generates, signs and verifies both curves. [Key vectors](../../rust/petrel/tests/crypto_key_vectors.rs) | Full. Generates keys, signs, verifies and processes did:key for both curves. [Crypto](../../kotlin/src/main/kotlin/blue/catbird/petrel/core/crypto/ATProtoCrypto.kt) · [Vectors](../../kotlin/src/test/kotlin/blue/catbird/petrel/interop/OfficialInteropVectorsTest.kt) |
| Repo | Full. CAR archive I/O, Merkle search tree mutation and signed commits. [Repository tests](../../Tests/PetrelRepoTests) | Full. Builds and updates repositories, imports and exports archives, and verifies commits. [Lifecycle tests](../../rust/petrel-repo/tests/repo_lifecycle.rs) | Full. Imports CARs and verifies commits. A writer creates, updates and deletes records, rebuilds and signs the repository tree and exports CAR. Tests reopened signed edits and matched the tree root of an independently produced 1,868-record repository. [Writer tests](../../kotlin/src/test/kotlin/blue/catbird/petrel/core/repo/RepositoryWriterTest.kt) |
| PLC | Full. Directory reads, audit logs and signing/submitting updates. [Directory client](../../Sources/PetrelPLC) | Full. Directory operations, writes and audit-log checks. [Directory tests](../../rust/petrel-plc/tests/directory_client_and_pds.rs) | Full. Fetches directory state and audit logs, verifies history, signs and submits operations. [Directory client](../../kotlin/src/main/kotlin/blue/catbird/petrel/plc/PlcDirectoryClient.kt) · [Vectors](../../kotlin/src/test/kotlin/blue/catbird/petrel/plc/PlcVectorsAndAuditTest.kt) |
| OAuth server | Full. Implements discovery, PAR, PKCE, DPoP, consent, token exchange, refresh and revocation. [Conformance map](../../Sources/PetrelOAuthServer/PetrelOAuthServer.docc/ConformanceMap.md) | Full. Implements discovery, PAR, consent, code/token handling, DPoP and resource verification. [Server flow tests](../../rust/petrel-server/tests/oauth_flows_tests.rs) | Full. The reference Node client completed five client flows covering PAR, consent, code exchange, a DPoP-bound protected resource, refresh and revocation. [Server tests](../../kotlin/src/test/kotlin/blue/catbird/petrel/oauth/server/OAuthAuthorizationServerTest.kt) |

### Authorization interoperability

The reference client `@atproto/oauth-client-node` 0.5.16 exercised the actual token and resource endpoints on loopback. After authorization and a protected-resource call, each run forced token rotation, revoked the session and checked both a rejected refresh token (HTTP 400, `invalid_grant`) and a rejected access token (HTTP 401, `invalid_token`). The evidence used in this review comes from the strict harness at `635bc60d`. [Reference harness and scope](../../Server/Scripts/ts-client-interop/README.md)

- Swift passed three flows covering a loopback client and discovered public and confidential HTTPS clients. The local TLS fixture served their metadata and the confidential client's key set.
- Rust passed the loopback public and pre-registered confidential flows. These runs exercise the server's browser form and token binding. Live HTTPS client discovery remains outside this two-flow receipt.
- Kotlin passed two registered-client flows and three discovery-mode flows. On `2cd7e79d`, local fixture files supplied HTTPS client metadata and key sets for the five flows. The grant, protected-resource and revocation requests went over real loopback HTTP. A separate read-only public TLS check retrieved a confidential client metadata document and its key.
- Each issuer used local stores and fixture identity resolution.

## Website verification

Use a disposable clone of the upstream website at `7f374e7e9d11e3f011a6298d7a7e776a2a1f439e` and Node 22. The patch contains the two website files needed to render the entries. Its Kotlin icon is adapted from Devicon and carries the source license notice. [Upstream icon](https://github.com/devicons/devicon/blob/master/icons/kotlin/kotlin-original.svg)

```sh
git apply --check /absolute/path/to/Libraries.tsx.patch
git apply /absolute/path/to/Libraries.tsx.patch
npm ci --no-audit --no-fund
npm run build
npm run lint
```

The patched checkout completed the production build, TypeScript check and generation of 47 static pages. The SDK page uses server-side rendering. Chromium loaded its shared component for `/ja/sdks`, with the Swift, Rust and Kotlin repository links and ten green indicators per entry. The default English `/sdks` path on the local production server returned a redirect to itself. Other unprefixed routes exhibited the same redirect. The live English site served the upstream directory when reviewed.

Upstream declares its Next.js lint preset in `.eslintrc.json`. Its lockfile installs ESLint 10.4.1, which requires a flat config. The stock lint command exits 2 before checking any files. A check with the same Next.js preset and ESLint 9.39.5 runs the changed component with zero lint warnings or errors. To reproduce from the disposable website checkout, write the following temporary config and run the command shown. Keep the lint environment changes out of the website patch.

```sh
echo "module.exports = require('eslint-config-next/core-web-vitals')" > listing-lint.config.cjs
npm exec --yes --package=eslint@9.39.5 -- eslint --config listing-lint.config.cjs --max-warnings 0 src/components/Libraries.tsx
```

## Upstream contribution

Use **Add Petrel to the Swift, Rust and Kotlin community SDK listings** as the pull request title.

The entries link readers to the relevant language directories in the Petrel repository. Each SDK generates typed XRPC APIs from Lexicon schemas. The feature pills describe each language implementation individually. Before submission, confirm those public links resolve to a revision containing the implementations and qualification evidence used for the ratings. [Swift](https://github.com/joshlacal/Petrel) · [Rust](https://github.com/joshlacal/Petrel/tree/main/rust) · [Kotlin](https://github.com/joshlacal/Petrel/tree/main/kotlin)

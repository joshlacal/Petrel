# Security Policy

Petrel provides AT Protocol and Bluesky SDKs for Swift, Rust, and Kotlin, along with the `petrel-gen` Lexicon code generator.

## Supported Versions

Security fixes land on `main` and are backported to the current major release line (`3.x` for the Swift package and `petrel-gen` — currently `3.3.x` — and the current workspace versions of the Rust and Kotlin SDKs).

## Reporting a Vulnerability

**Do not open a public GitHub issue or pull request for security vulnerabilities.**

1. **GitHub Private Vulnerability Reporting (Preferred):** Report privately at <https://github.com/joshlacal/Petrel/security/advisories/new>.
2. **Email Fallback:** Email **`security@catbird.blue`**.

Please include:

- Affected SDK language and product or crate (`Swift` / `Petrel`, `PetrelCore`, `PetrelCrypto`, `PetrelRepo`, `PetrelFirehose`, `PetrelOAuthServer`, etc.; `Rust` / `petrel-*`; `Kotlin` / `petrel-kotlin`, `petrel-ozone-kotlin`; or `petrel-gen`).
- Release tag or commit SHA, target platform, and runtime/toolchain version.
- Minimal reproduction steps, test vector, or proof of concept, and the security impact.

## Scope

Reports are particularly welcome for:

- **Cryptography:** P-256 and secp256k1 signing and low-S signature verification, `did:key` and multikey codecs, DPoP proof signing and verification, service-auth JWTs, and Permissioned Spaces cryptography (HPKE MACs and RFC 9421 HTTP message signatures).
- **OAuth 2.1 Client, Gateway, and Authorization Server:** PAR, PKCE, DPoP token binding and nonce handling, `private_key_jwt` and Client Assertion Backend (CAB) authentication, confidential gateway progressive scope-upgrade coordination, pinned-account selection isolation, token refresh and revocation, redirect URI validation, and `PetrelOAuthScopes` / `include:` permission-set enforcement.
- **Network Safety and Identity Resolution:** SSRF and DNS-rebinding protections (including bounded DNS caching with in-flight coalescing and single-pass approved-IP forwarding, fail-closed `inet_pton` IPv6 parsing on Linux, and SSRF-checked redirect hops during §8.6 firehose `getRepo` resynchronization), pinned peer-address transports (`PinnedNIOOAuthRemoteTransport`), `did:plc` audit-log and 72-hour recovery-window verification, `did:web` resolution, and bidirectional handle verification.
- **Untrusted Input Parsing (`draft-holmgren-at-repository-04`):** CAR v1 archives, Merkle Search Tree (MST) structure and commit-proof verification, canonical DAG-CBOR, `SIMDSerialization` (`swift-serialization-simd` `0.3.x`) JSON and CBOR decoding (`ATProtocolUnknown` / `ATProtoData` depth and allocation bounds, `RawSpan` record decoders), firehose and Jetstream frames (5 MiB frame cap, 2 MiB `#commit` `blocks` cap, 1 MiB single-record cap, and strict float rejection across all event-stream frames), TID leading-bit validation (`234567ab`), and runtime Lexicon validation.
- **Credential Storage & Memory Safety:** Apple Keychain, Linux `libsecret`, encrypted AES-256-GCM file stores (Unix mode `0600`/`0700` and Windows `petrel-win-acl` owner-SID DACL enforcement), and `#![forbid(unsafe_code)]` isolation across the Rust workspace.

## Coordinated Disclosure Policy

- **Acknowledgement:** Within 48 hours.
- **Triage:** Within 5 business days, including severity assessment and remediation plan.
- **Coordinated Embargo:** Up to 90 days for cryptographic, OAuth 2.1 client/gateway/authorization server, SSRF/DNS-rebinding and identity resolution, untrusted CAR/MST/DAG-CBOR/JSON parsing, or credential-storage vulnerabilities so downstream applications and self-hosted server operators can upgrade before proof-of-concept details are published.

## Licensing

Dual-licensed under `MIT OR Apache-2.0` ([`LICENSE-MIT`](LICENSE-MIT) and [`LICENSE-APACHE`](LICENSE-APACHE)), at your option.

# Security Policy

Petrel provides AT Protocol and Bluesky SDKs for Swift, Rust, and Kotlin, along with the `petrel-gen` Lexicon code generator.

## Supported Versions

Security fixes land on `main` and are backported to the current major release line (`3.x` for the Swift package and `petrel-gen`, and the current workspace versions of the Rust and Kotlin SDKs).

## Reporting a Vulnerability

**Do not open a public GitHub issue or pull request for security vulnerabilities.**

1. **GitHub Private Vulnerability Reporting (Preferred):** Report privately at <https://github.com/joshlacal/Petrel/security/advisories/new>.
2. **Email Fallback:** Email **`security@catbird.blue`**.

Please include:

- Affected SDK language and product or crate (`Swift` / `Petrel`, `PetrelCrypto`, `PetrelRepo`, `PetrelOAuthServer`, etc.; `Rust` / `petrel-*`; `Kotlin` / `petrel-kotlin`; or `petrel-gen`).
- Release tag or commit SHA, target platform, and runtime/toolchain version.
- Minimal reproduction steps, test vector, or proof of concept, and the security impact.

## Scope

Reports are particularly welcome for:

- **Cryptography:** P-256 and secp256k1 signing and low-S signature verification, `did:key` and multikey codecs, DPoP proof signing and verification, service-auth JWTs, and Permissioned Spaces cryptography (HPKE MACs and RFC 9421 HTTP message signatures).
- **OAuth 2.1 Client and Authorization Server:** PAR, PKCE, DPoP token binding and nonce handling, `private_key_jwt` and Client Assertion Backend (CAB) authentication, token refresh and revocation, redirect URI validation, and `PetrelOAuthScopes` / `include:` permission-set enforcement.
- **Network Safety and Identity Resolution:** SSRF and DNS-rebinding protections, pinned peer-address transports, `did:plc` audit-log and recovery-window verification, `did:web` resolution, and bidirectional handle verification.
- **Untrusted Input Parsing:** CAR v1 archives, Merkle Search Tree (MST) structure and commit-proof verification, canonical DAG-CBOR, JSON decoding (`SIMDSerialization` / `ATProtocolUnknown` / `ATProtoData` depth and allocation bounds), firehose/Jetstream frames, and runtime Lexicon validation.
- **Credential Storage:** Apple Keychain, Linux `libsecret`, and encrypted AES-256-GCM file stores (including Unix mode `0600`/`0700` and Windows owner-SID DACL enforcement).

## Coordinated Disclosure Policy

- **Acknowledgement:** Within 48 hours.
- **Triage:** Within 5 business days, including severity assessment and remediation plan.
- **Coordinated Embargo:** Up to 90 days for cryptographic, OAuth 2.1 client or authorization server, SSRF/DNS-rebinding and identity resolution, untrusted CAR/MST/DAG-CBOR/JSON parsing, or credential-storage vulnerabilities so downstream applications and self-hosted server operators can upgrade before proof-of-concept details are published.

## Licensing

Dual-licensed under `MIT OR Apache-2.0` ([`LICENSE-MIT`](LICENSE-MIT) and [`LICENSE-APACHE`](LICENSE-APACHE)), at your option.

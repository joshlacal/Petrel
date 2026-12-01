//! `petrel-atproto` is the AT Protocol client runtime for Rust.
//!
//! This crate provides an SSRF-hardened HTTP transport seam, typed XRPC request
//! execution and pagination, bidirectional handle/DID identity resolution,
//! ES256/ES256K DPoP proofs, OAuth 2.1 sign-in (PAR, PKCE, DPoP, confidential
//! `private_key_jwt`, and Client Assertion Backends), multi-account session
//! coordination, encrypted secret storage, image metadata stripping, and
//! service-auth JWT minting/inspection.
//!
//! # Installation
//!
//! Version 0.1.0 is a release candidate. For a checkout, use `petrel` as the
//! dependency name, set `package = "petrel-atproto"`, and point `path` at
//! `rust/petrel-atproto`. After publication to crates.io, the following registry
//! dependency will preserve the same `petrel::` imports.
//!
//! ```toml
//! [dependencies]
//! petrel = { package = "petrel-atproto", version = "0.1" }
//! ```
//!
//! # Modules
//!
//! | Module | Purpose |
//! |---|---|
//! | [`client`] | High-level [`client::AtProtoClient`] coordinating XRPC, OAuth/password sessions, labelers, and blobs |
//! | [`xrpc`] | [`xrpc::XrpcClient`], [`xrpc::AuthProvider`], cursor pagination, and origin-scoped header routing |
//! | [`oauth`] | [`oauth::OAuthClient`], [`oauth::OAuthConfig`], [`oauth::ClientAuth`] (`Public`, `PrivateKeyJwt`, `Cab`) |
//! | [`auth`] | [`auth::AuthManager`], [`auth::AuthMode`], single-flight refresh, and continuity transactions |
//! | [`account`] | [`account::AccountManager`] and multi-account session lifecycle |
//! | [`identity`] | [`identity::IdentityResolver`] (`did:plc`, `did:web`, DNS TXT / DoH + `.well-known` handle verification) |
//! | [`crypto`] | [`crypto::DpopSigner`], software P-256 keys, and `wasm32` WebCrypto non-extractable keys |
//! | [`service_auth`] | [`service_auth::ServiceAuthToken`] (`com.atproto.server.getServiceAuth` claims & validation) |
//! | [`storage`] | [`storage::SecretStore`], [`storage::SessionStore`], and AES-256-GCM `PTLSECv2` file store |
//! | [`media`] | Lossless EXIF/GPS/chunk metadata stripping for JPEG, PNG, WebP, and GIF uploads |
//! | [`net`] | [`net::HttpTransport`], SSRF IP/DNS-rebinding policy, redirect credential stripping, and SSE |
//! | [`rt`] | Runtime-agnostic [`rt::MaybeSend`], [`rt::MaybeSync`], and [`rt::BoxFuture`] traits |
//!
//! # Features
//!
//! - `native` (default): `reqwest` over `rustls`, `tokio` timers, `hickory-resolver` DNS, brotli/gzip limits.
//! - `wasm`: browser `fetch`, `gloo-timers`, `getrandom/js`, DNS over HTTPS, and `WebCryptoDpopSigner`. No `tokio` in the `wasm32` graph.
//! - `file-store`: encrypted on-disk [`storage::SecretStore`] (`AES-256-GCM` with Unix `0600` / Windows owner-SID DACL enforcement).
//!
//! # Async without a fixed executor
//!
//! Traits called generically return `impl Future + MaybeSend`; object-safe
//! traits return [`rt::BoxFuture`]. Both require `Send` on native targets and
//! omit `Send` on `wasm32-unknown-unknown`, where browser JS handles are `!Send`.

pub mod account;
pub mod auth;
pub mod client;
pub mod crypto;
pub mod identity;
pub mod media;
pub mod net;
pub mod oauth;
pub mod rt;
pub mod service_auth;
pub mod storage;
pub mod xrpc;

pub use petrel_core as core;

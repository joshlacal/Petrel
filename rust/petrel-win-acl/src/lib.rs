//! Internal Win32 owner-SID/DACL enforcement and handle-relative directory
//! primitives for Petrel's Windows `FileSecretStore` (`OA-02`).
//!
//! This crate is the sole workspace member exempt from workspace-level
//! `unsafe_code = "forbid"`. Every `unsafe` block is gated behind a narrow
//! `#[allow(unsafe_code)]` with an explicit `// SAFETY:` invariant proof
//! enforced by `clippy::undocumented_unsafe_blocks = "deny"`.
//!
//! On non-Windows targets this crate intentionally compiles to an empty library
//! with zero dependencies.

#[cfg(windows)]
mod acl;
#[cfg(windows)]
mod buf;
#[cfg(windows)]
mod dir;
#[cfg(windows)]
mod nt;

#[cfg(windows)]
pub use acl::verify_handle_security;
#[cfg(windows)]
pub use dir::PrivateDirectory;

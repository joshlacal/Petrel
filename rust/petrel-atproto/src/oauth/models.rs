use std::fmt;

use petrel_core::{Did, Handle};
use petrel_oauth_scopes::ScopeSet;
use serde::{Deserialize, Serialize};
use sha2::{Digest, Sha256};
use zeroize::Zeroize;

use super::AuthorizationServerMetadata;

/// Identity and authorization binding attached to a durable session.
#[derive(Clone, Debug, Deserialize, Serialize)]
pub struct Account {
    pub did: Did,
    pub handle: Option<Handle>,
    /// Canonical PDS origin, with no trailing slash.
    pub pds: String,
    /// The issuer metadata validated when the account was last authorized.
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub authorization_server: Option<AuthorizationServerMetadata>,
    /// The issuer bound at authorization, retained independently of the metadata document.
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub expected_issuer: Option<String>,
}

/// Tokens issued to one account. Debug output does not contain credentials.
#[derive(Clone, Deserialize, Serialize)]
pub struct Session {
    pub did: Did,
    access_token: String,
    refresh_token: Option<String>,
    pub created_at: u64,
    pub expires_in: u64,
    scope: String,
    /// Optional approving member DID returned by Atmosphere Group hosts alongside `sub`.
    #[serde(default, skip_serializing_if = "Option::is_none")]
    member: Option<String>,
}

impl Session {
    pub(super) fn new(
        did: Did,
        access_token: String,
        refresh_token: Option<String>,
        created_at: u64,
        expires_in: u64,
        scope: &ScopeSet,
        member: Option<String>,
    ) -> Self {
        Self {
            did,
            access_token,
            refresh_token,
            created_at,
            expires_in,
            scope: scope.scope_string(),
            member,
        }
    }

    pub fn access_token(&self) -> &str {
        &self.access_token
    }

    pub fn refresh_token(&self) -> Option<&str> {
        self.refresh_token.as_deref()
    }

    pub fn scope(&self) -> &str {
        &self.scope
    }

    /// Returns the approving member DID for Atmosphere Group OAuth sessions, if present.
    pub fn member(&self) -> Option<&str> {
        self.member.as_deref()
    }

    pub fn expires_at(&self) -> u64 {
        self.created_at.saturating_add(self.expires_in)
    }

    pub fn needs_refresh(&self, now: u64) -> bool {
        let expiry = self.expires_at();
        let margin = self
            .refresh_token
            .as_ref()
            .map_or(0, |_| (self.expires_in / 5).min(60));
        now >= expiry.saturating_sub(margin)
    }
}

impl fmt::Debug for Session {
    fn fmt(&self, f: &mut fmt::Formatter<'_>) -> fmt::Result {
        f.debug_struct("Session")
            .field("did", &self.did)
            .field("member", &self.member)
            .field("created_at", &self.created_at)
            .field("expires_in", &self.expires_in)
            .finish_non_exhaustive()
    }
}

impl Drop for Session {
    fn drop(&mut self) {
        self.access_token.zeroize();
        self.refresh_token.zeroize();
    }
}

/// One committed record, including the DPoP key reference and thumbprint.
#[derive(Clone, Debug, Deserialize, Serialize)]
pub struct SessionRecord {
    pub account: Account,
    pub session: Session,
    pub dpop_key_id: String,
    pub dpop_jkt: String,
}

impl SessionRecord {
    pub(crate) fn generation(&self) -> [u8; 32] {
        let mut hash = Sha256::new();
        for value in [
            self.session.did.as_str(),
            self.dpop_key_id.as_str(),
            self.session.access_token(),
            self.session.refresh_token().unwrap_or_default(),
        ] {
            hash.update(u64::try_from(value.len()).unwrap_or(u64::MAX).to_be_bytes());
            hash.update(value.as_bytes());
        }
        hash.update(self.session.created_at.to_be_bytes());
        hash.update(self.session.expires_in.to_be_bytes());
        hash.finalize().into()
    }
}

/// State consumed exactly once by the callback handler.
#[derive(Deserialize, Serialize)]
pub(super) struct OAuthFlowState {
    pub state: String,
    pub code_verifier: String,
    pub nonce: String,
    pub expected_issuer: String,
    pub expected_pds: Option<String>,
    pub expected_did: Option<Did>,
    pub redirect_uri: String,
    pub dpop_key_id: String,
    pub dpop_jkt: String,
    pub metadata: AuthorizationServerMetadata,
}

impl Drop for OAuthFlowState {
    fn drop(&mut self) {
        self.state.zeroize();
        self.code_verifier.zeroize();
        self.nonce.zeroize();
    }
}

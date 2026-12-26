use petrel::{
    auth::AccountStatusError, crypto::PetrelCryptoError, net::TransportError, oauth::OAuthError,
    service_auth::ServiceAuthRequestError,
};
use petrel_core::Did;

use crate::policy::PolicyBuildError;

/// Errors returned by [`crate::GroupHostClient`] and Atmosphere Groups helpers.
#[derive(Debug, thiserror::Error)]
#[non_exhaustive]
pub enum GroupHostError {
    #[error("invalid group host configuration: {0}")]
    InvalidConfig(String),
    #[error("invalid group host request: {0}")]
    InvalidRequest(String),
    #[error(transparent)]
    OAuth(#[from] OAuthError),
    #[error(transparent)]
    ServiceAuth(#[from] ServiceAuthRequestError),
    #[error(transparent)]
    AccountStatus(#[from] AccountStatusError),
    #[error(transparent)]
    Policy(#[from] PolicyBuildError),
    #[error(transparent)]
    Crypto(#[from] PetrelCryptoError),
    #[error(transparent)]
    Transport(#[from] TransportError),
    #[error("group creation requires founder admission or an invite code")]
    NotAllowed(Option<String>),
    #[error("client is not authorized to provision groups on this host")]
    UntrustedApp(Option<String>),
    #[error("requested OAuth scope was rejected by the group host")]
    InvalidScope(Option<String>),
    #[error("group handle is already taken or reserved")]
    HandleTaken(Option<String>),
    #[error("group handle is invalid")]
    InvalidHandle(Option<String>),
    #[error("group host still requires a DPoP nonce after retry")]
    NonceRetryExhausted,
    #[error("group host returned HTTP {status} ({code})")]
    HostError {
        status: u16,
        code: String,
        message: Option<String>,
    },
    #[error("group host returned an invalid response: {0}")]
    InvalidResponse(String),
    #[error("group DID {did} resolves to PDS {actual_pds} instead of expected host {expected_pds}")]
    DidHostMismatch {
        did: Did,
        expected_pds: String,
        actual_pds: String,
    },
    #[error("could not verify DID document #atproto_pds for {did} before timeout")]
    DidVerificationTimeout { did: Did },
    #[error("granted scopes for group {did} do not cover required scopes")]
    InsufficientGroupScopes { did: Did },
}

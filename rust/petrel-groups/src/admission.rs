//! App-signed founder admissions (`org.atgrp.internal.redeemAdmission`).
//!
//! An app listed in `FOUNDER_ISSUERS` on a `group-host` vouches for a user by
//! signing a short-lived JWT shaped like ATProto service auth (`iss` = app DID,
//! `sub` = admitted user DID, `aud` = host DID or `<host-did>#atgrp`,
//! `lxm` = `org.atgrp.internal.redeemAdmission`, `exp` = 10 minutes by default)
//! with its `#atproto` verification key.

use std::time::Duration;

use petrel::crypto::{ATProtoCrypto, ATProtoSigner, JWTBase64URL};
use petrel_core::{Did, ServiceRef};
use serde::Serialize;
use url::Url;
use web_time::{SystemTime, UNIX_EPOCH};

use crate::GroupHostError;

/// Lexicon NSID bound into every founder admission JWT's `lxm` claim.
pub const REDEEM_ADMISSION_NSID: &str = "org.atgrp.internal.redeemAdmission";
/// Default founder admission token lifetime (10 minutes, per `group-host` design).
pub const DEFAULT_ADMISSION_LIFETIME: Duration = Duration::from_secs(600);
/// Maximum supported founder admission token lifetime (1 hour).
pub const MAX_ADMISSION_LIFETIME: Duration = Duration::from_secs(3_600);

/// Parameters for minting a founder admission JWT via [`create_founder_admission`].
#[derive(Debug, Clone, PartialEq, Eq)]
pub struct FounderAdmissionRequest {
    /// DID of the vouching app (must be listed in `FOUNDER_ISSUERS` on the host).
    pub issuer: Did,
    /// DID of the person being admitted as a founder (`sub` claim).
    pub subject: Did,
    /// Audience identifying the target `group-host` (`<host-did>` or `<host-did>#atgrp`).
    pub audience: ServiceRef,
    /// Token validity window (`1s..=3600s`; defaults to [`DEFAULT_ADMISSION_LIFETIME`]).
    pub lifetime: Duration,
    /// Optional explicit `iat` timestamp (seconds since Unix epoch). Uses current wall clock if `None`.
    pub issued_at: Option<u64>,
}

impl FounderAdmissionRequest {
    /// Creates a request with the standard 10-minute lifetime.
    #[must_use]
    pub fn new(issuer: Did, subject: Did, audience: ServiceRef) -> Self {
        Self {
            issuer,
            subject,
            audience,
            lifetime: DEFAULT_ADMISSION_LIFETIME,
            issued_at: None,
        }
    }

    /// Overrides the token lifetime (must be within `1s..=3600s`).
    #[must_use]
    pub const fn with_lifetime(mut self, lifetime: Duration) -> Self {
        self.lifetime = lifetime;
        self
    }

    /// Overrides the `iat` timestamp (primarily for deterministic testing).
    #[must_use]
    pub const fn with_issued_at(mut self, unix_seconds: u64) -> Self {
        self.issued_at = Some(unix_seconds);
        self
    }
}

/// Signs an Atmosphere Groups founder admission JWT with the vouching app's
/// `#atproto` key (`ES256` or `ES256K`).
///
/// The resulting compact JWT can be redeemed either programmatically via
/// [`crate::GroupHostClient::redeem_admission`] or in the group-host console at
/// [`console_admission_url`] (`/new?admit=<token>`).
pub async fn create_founder_admission(
    request: &FounderAdmissionRequest,
    signer: &dyn ATProtoSigner,
) -> Result<String, GroupHostError> {
    #[derive(Serialize)]
    struct Header<'a> {
        alg: &'a str,
        typ: &'static str,
    }

    #[derive(Serialize)]
    struct Claims<'a> {
        iss: &'a str,
        sub: &'a str,
        aud: &'a str,
        lxm: &'static str,
        iat: u64,
        exp: u64,
        jti: String,
    }

    if request.lifetime < Duration::from_secs(1) || request.lifetime > MAX_ADMISSION_LIFETIME {
        return Err(GroupHostError::InvalidRequest(
            "founder admission lifetime must be between 1 and 3600 seconds".to_owned(),
        ));
    }

    let now = match request.issued_at {
        Some(ts) => ts,
        None => SystemTime::now()
            .duration_since(UNIX_EPOCH)
            .map_err(|_| {
                GroupHostError::InvalidRequest("system clock before unix epoch".to_owned())
            })?
            .as_secs(),
    };
    let exp = now
        .checked_add(request.lifetime.as_secs())
        .ok_or_else(|| GroupHostError::InvalidRequest("admission exp overflow".to_owned()))?;
    let jti_bytes = ATProtoCrypto::random_array::<16>()?;
    let jti = JWTBase64URL::encode(&jti_bytes);
    let audience = request.audience.to_string();

    let header_json = serde_json::to_vec(&Header {
        alg: signer.jwt_algorithm(),
        typ: "JWT",
    })
    .map_err(|err| GroupHostError::InvalidRequest(err.to_string()))?;
    let claims_json = serde_json::to_vec(&Claims {
        iss: request.issuer.as_str(),
        sub: request.subject.as_str(),
        aud: &audience,
        lxm: REDEEM_ADMISSION_NSID,
        iat: now,
        exp,
        jti,
    })
    .map_err(|err| GroupHostError::InvalidRequest(err.to_string()))?;

    let signing_input = format!(
        "{}.{}",
        JWTBase64URL::encode(&header_json),
        JWTBase64URL::encode(&claims_json)
    );
    let signature = signer.sign(signing_input.as_bytes()).await?;
    Ok(format!(
        "{signing_input}.{}",
        JWTBase64URL::encode(&signature)
    ))
}

/// Constructs the group-host console URL (`/new?admit=<token>`) for redeeming
/// a founder admission interactively in a browser.
pub fn console_admission_url(host_origin: &Url, token: &str) -> Result<Url, GroupHostError> {
    let mut url = host_origin.clone();
    url.set_path("/new");
    url.set_query(None);
    url.set_fragment(None);
    url.query_pairs_mut().append_pair("admit", token);
    Ok(url)
}

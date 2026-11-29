//! Space authority host engine: delegation verification, credential issuance,
//! notification registration, writer-set sequencing, and revocation notices.

use std::collections::{BTreeMap, HashMap, HashSet};
use std::sync::{Arc, Mutex};

use bytes::Bytes as HttpBytes;
use http::{HeaderMap, Method, Request, header::CONTENT_TYPE};
use petrel::net::{
    RedirectPolicy, SendOptions, SharedTransport, policy::validate_url_with_development,
    send_with_redirects,
};
use petrel_api::generated::com::atproto::space::{
    authorize_space_sync::{Input as AuthorizeSpaceSyncInput, Output as AuthorizeSpaceSyncOutput},
    confirm_registration::{
        Input as ConfirmRegistrationInput, NSID as CONFIRM_REGISTRATION_NSID,
        Output as ConfirmRegistrationOutput,
    },
    defs::{RepoRemoved, RepoWrite},
    get_space::{Output as GetSpaceOutput, OutputPolicy},
    list_writers::{Output as ListWritersOutput, OutputRepos},
    notify_credentials_revoked::Input as NotifyCredentialsRevokedInput,
    notify_repo_update::Input as NotifyRepoUpdateInput,
    notify_space_update::{Input as NotifySpaceUpdateInput, InputUpdate, SpaceDeleted},
    remove_writer::Input as RemoveWriterInput,
};
use petrel_core::{Bytes, Did, SpaceRef, Tid};
use petrel_crypto::{
    ATProtoCrypto, ATProtoJWTVerificationKey, Hex, P256DIDKey, StrictJSON,
    rt::{BoxFuture, MaybeSend, MaybeSync},
};
use url::Url;
use zeroize::Zeroizing;

use crate::error::{Result, SpaceError, constant_time_eq, parse_space_ref};
use crate::http_signature::{
    MAX_HTTP_SIGNATURE_AGE_SECS, MAX_HTTP_SIGNATURE_SKEW_SECS, MAX_NONCE_BYTES,
    VerifiedSpaceHeaders, extract_presentation_headers, extract_space_credential_jwt,
    verify_http_signature_against_key,
};
use crate::signature_replay::{
    DEFAULT_REPLAY_CLOCK_SKEW_SECS, InMemorySignatureReplayCache, ReplayTenantScopes,
    SignatureReplayStore, check_presentation_replay_scoped,
};
use crate::tokens::{
    ClientAttestationClaims, ClientJwksResolver, MAX_CREDENTIAL_LIFETIME_SECS, SigningKeyPair,
    SigningKeyResolver, generate_jti, inspect_delegation_token_unverified, mint_credential_token,
    parse_and_validate_credential_offline, space_host_audience, verify_client_attestation_token,
    verify_delegation_token, verify_parsed_credential_with_key,
};

/// Default credential TTL minted by a `SpaceHost` (10 minutes, per Proposal 0016; configurable up to 3600s).
pub const DEFAULT_CREDENTIAL_TTL_SECS: i64 = 600;

/// Maximum credential JTIs allowed per `com.atproto.space.notifyCredentialsRevoked` payload.
pub const MAX_CREDENTIALS_PER_REVOCATION_NOTICE: usize = 100;

/// Maximum future clock skew permitted for incoming `notifyRepoUpdate` `repo_rev` TIDs (5 minutes).
pub const MAX_FUTURE_REPO_REV_SKEW_SECS: i64 = 300;

/// Grace period past a credential's `exp` during which [`InMemorySpaceHostBackend`] keeps its
/// issuance / revocation bookkeeping before pruning it (covers verifier clock skew).
pub const ISSUED_CREDENTIAL_PRUNE_SKEW_SECS: i64 = 60;

/// Maximum byte length of a `com.atproto.space.authorizeSpaceSync#notify` registration token.
pub const MAX_NOTIFY_TOKEN_BYTES: usize = 512;

const MAX_CONFIRM_REGISTRATION_RESPONSE_BYTES: u64 = 16 * 1024;

/// Validate a `notify.endpoint` URL for HTTPS and SSRF policy compliance.
///
/// Rejects non-HTTPS schemes (allowing `http` only for canonical loopback when
/// `allow_development` is `true`, and never `ws`/`wss`), userinfo, queries, fragments,
/// control characters, `*.localhost` / `localhost.` hostnames, and loopback/private/
/// link-local/metadata IP addresses unless `allow_development` is `true`.
pub fn validate_notify_endpoint(endpoint: &str, allow_development: bool) -> Result<Url> {
    if endpoint.is_empty() || endpoint.bytes().any(|b| b <= 0x20 || b == 0x7F) {
        return Err(SpaceError::InvalidUri(
            "notify endpoint must be a non-empty URL without whitespace or control characters"
                .into(),
        ));
    }
    let url = Url::parse(endpoint)
        .map_err(|e| SpaceError::InvalidUri(format!("invalid notify endpoint URL: {e}")))?;
    let scheme = url.scheme();
    if !(scheme == "https" || (allow_development && scheme == "http")) {
        return Err(SpaceError::InvalidUri(format!(
            "notify endpoint URL scheme `{scheme}` is not allowed"
        )));
    }
    if !url.username().is_empty() || url.password().is_some() {
        return Err(SpaceError::InvalidUri(
            "notify endpoint URL must not contain userinfo".into(),
        ));
    }
    if url.query().is_some() || url.fragment().is_some() {
        return Err(SpaceError::InvalidUri(
            "notify endpoint URL must not contain query or fragment".into(),
        ));
    }
    if let Some(host) = url.host_str() {
        let host_lower = host.to_ascii_lowercase();
        let trimmed = host_lower.trim_end_matches('.');
        let is_localhost_alias = trimmed == "localhost" || trimmed.ends_with(".localhost");
        if is_localhost_alias && (!allow_development || host_lower != "localhost") {
            return Err(SpaceError::InvalidUri(
                "notify endpoint URL must not target localhost or *.localhost".into(),
            ));
        }
    }
    validate_url_with_development(&url, allow_development)
        .map_err(|e| SpaceError::InvalidUri(format!("unsafe notify endpoint URL: {e}")))?;
    Ok(url)
}

/// Synchronously confirms a `com.atproto.space.authorizeSpaceSync` notification endpoint
/// via `com.atproto.space.confirmRegistration` before the host persists the registration.
pub trait RegistrationConfirmer: MaybeSend + MaybeSync {
    fn confirm<'a>(
        &'a self,
        endpoint: &'a Url,
        input: &'a ConfirmRegistrationInput,
    ) -> BoxFuture<'a, Result<ConfirmRegistrationOutput>>;
}

/// HTTP-backed [`RegistrationConfirmer`] posting `com.atproto.space.confirmRegistration`
/// to the validated notification endpoint with redirects disabled and a bounded response size.
#[derive(Clone)]
pub struct HttpRegistrationConfirmer {
    transport: SharedTransport,
    allow_development_endpoints: bool,
}

impl core::fmt::Debug for HttpRegistrationConfirmer {
    fn fmt(&self, f: &mut core::fmt::Formatter<'_>) -> core::fmt::Result {
        f.debug_struct("HttpRegistrationConfirmer")
            .field(
                "allow_development_endpoints",
                &self.allow_development_endpoints,
            )
            .finish_non_exhaustive()
    }
}

impl HttpRegistrationConfirmer {
    pub fn new(transport: SharedTransport) -> Self {
        Self {
            transport,
            allow_development_endpoints: false,
        }
    }

    #[must_use]
    pub fn with_allow_development_endpoints(mut self, allow: bool) -> Self {
        self.allow_development_endpoints = allow;
        self
    }
}

impl RegistrationConfirmer for HttpRegistrationConfirmer {
    fn confirm<'a>(
        &'a self,
        endpoint: &'a Url,
        input: &'a ConfirmRegistrationInput,
    ) -> BoxFuture<'a, Result<ConfirmRegistrationOutput>> {
        Box::pin(async move {
            let mut url =
                validate_notify_endpoint(endpoint.as_str(), self.allow_development_endpoints)?;
            let base_path = url.path().trim_end_matches('/').to_owned();
            url.set_path(&format!("{base_path}/xrpc/{CONFIRM_REGISTRATION_NSID}"));
            url.set_query(None);
            url.set_fragment(None);

            let body = serde_json::to_vec(input)
                .map_err(|e| SpaceError::MalformedPayload(e.to_string()))?;
            let req = Request::builder()
                .method(Method::POST)
                .uri(url.as_str())
                .header(CONTENT_TYPE, "application/json")
                .body(HttpBytes::from(body))
                .map_err(|e| SpaceError::Transport(e.to_string()))?;

            let mut send_options = SendOptions::new();
            send_options.max_response_bytes = Some(MAX_CONFIRM_REGISTRATION_RESPONSE_BYTES);
            send_options.anonymous = true;
            send_options.allow_loopback = self.allow_development_endpoints;

            let resp = send_with_redirects(
                self.transport.as_ref(),
                req,
                &send_options,
                RedirectPolicy::Never,
            )
            .await
            .map_err(|e| SpaceError::Transport(e.to_string()))?;

            if !resp.status().is_success() {
                return Err(registration_not_confirmed_error(&format!(
                    "confirmRegistration returned HTTP {}",
                    resp.status().as_u16()
                )));
            }
            StrictJSON::validate(resp.body()).map_err(|_| {
                registration_not_confirmed_error("confirmRegistration response was not strict JSON")
            })?;
            serde_json::from_slice(resp.body()).map_err(|_| {
                registration_not_confirmed_error("confirmRegistration response was malformed")
            })
        })
    }
}

/// Registered notification callback for a space syncer.
#[derive(Clone, Eq)]
pub struct NotifyRegistration {
    pub space: SpaceRef,
    pub endpoint: String,
    pub token: Zeroizing<String>,
    pub challenge: Zeroizing<String>,
    pub confirmed: bool,
    pub created_at: i64,
}

impl PartialEq for NotifyRegistration {
    fn eq(&self, other: &Self) -> bool {
        let secret_eq = constant_time_eq(self.token.as_bytes(), other.token.as_bytes())
            & constant_time_eq(self.challenge.as_bytes(), other.challenge.as_bytes());
        secret_eq
            && self.space == other.space
            && self.endpoint == other.endpoint
            && self.confirmed == other.confirmed
            && self.created_at == other.created_at
    }
}

impl core::fmt::Debug for NotifyRegistration {
    fn fmt(&self, f: &mut core::fmt::Formatter<'_>) -> core::fmt::Result {
        f.debug_struct("NotifyRegistration")
            .field("space", &self.space)
            .field("endpoint", &self.endpoint)
            .field("token", &"[REDACTED]")
            .field("challenge", &"[REDACTED]")
            .field("confirmed", &self.confirmed)
            .field("created_at", &self.created_at)
            .finish()
    }
}

/// Persisted writer entry stored by a space host.
#[derive(Debug, Clone, PartialEq)]
pub enum WriterState {
    Active {
        repo: Did,
        repo_rev: Tid,
        data: Vec<u8>,
        space_rev: Tid,
    },
    Removed {
        repo: Did,
        space_rev: Tid,
        removed_at: i64,
        last_repo_rev: Option<Tid>,
    },
}

impl WriterState {
    pub fn repo(&self) -> &Did {
        match self {
            Self::Active { repo, .. } | Self::Removed { repo, .. } => repo,
        }
    }

    pub fn space_rev(&self) -> &Tid {
        match self {
            Self::Active { space_rev, .. } | Self::Removed { space_rev, .. } => space_rev,
        }
    }

    pub fn repo_rev(&self) -> Option<&Tid> {
        match self {
            Self::Active { repo_rev, .. } => Some(repo_rev),
            Self::Removed { last_repo_rev, .. } => last_repo_rev.as_ref(),
        }
    }
}

/// Space metadata held by a space host backend.
#[derive(Debug, Clone)]
pub struct HostedSpace {
    pub space: SpaceRef,
    pub policy: OutputPolicy,
    pub allowed_readers: HashSet<Did>,
    pub allowed_writers: HashSet<Did>,
    pub deleted: bool,
}

/// Storage & authorization backend required by [`SpaceHost`].
pub trait SpaceHostBackend: MaybeSend + MaybeSync {
    fn get_space<'a>(&'a self, space: &'a SpaceRef) -> BoxFuture<'a, Result<Option<HostedSpace>>>;

    fn is_sync_authorized<'a>(
        &'a self,
        space: &'a SpaceRef,
        user: &'a Did,
    ) -> BoxFuture<'a, Result<bool>>;

    fn record_issued_credential<'a>(
        &'a self,
        space: &'a SpaceRef,
        user: &'a Did,
        jti: &'a str,
        expires_at: i64,
    ) -> BoxFuture<'a, Result<()>>;

    fn is_credential_revoked<'a>(
        &'a self,
        space: &'a SpaceRef,
        jti: &'a str,
    ) -> BoxFuture<'a, Result<bool>>;

    /// Look up the user DID that the credential `jti` in `space` was issued to (as recorded by
    /// [`Self::record_issued_credential`]).
    ///
    /// When this returns `Ok(Some(user))`, [`SpaceHost::verify_presentation`] re-checks
    /// [`Self::is_sync_authorized`] for that user on every presentation, so removing a reader from
    /// the space policy takes effect immediately instead of at credential expiry.
    ///
    /// The default implementation returns `Ok(None)` ("lookup unsupported"), which skips that
    /// live re-check. Backends that keep the default MUST pair every policy removal with
    /// [`Self::revoke_user_credentials`] (e.g. via
    /// [`SpaceHost::revoke_user_credentials_and_build_notices`]); otherwise a removed reader keeps
    /// access until its outstanding credentials expire (up to `MAX_CREDENTIAL_LIFETIME_SECS`).
    fn credential_holder<'a>(
        &'a self,
        space: &'a SpaceRef,
        jti: &'a str,
    ) -> BoxFuture<'a, Result<Option<Did>>> {
        let _ = (space, jti);
        Box::pin(async move { Ok(None) })
    }

    fn revoke_user_credentials<'a>(
        &'a self,
        space: &'a SpaceRef,
        user: &'a Did,
    ) -> BoxFuture<'a, Result<Vec<String>>>;

    /// Atomically verify `repo_rev` is strictly newer than any previously recorded `repo_rev`
    /// (whether currently active or previously removed) for `(space, repo)`, record/update the
    /// writer state, and return the previous space-wide `space_rev`.
    fn upsert_writer<'a>(
        &'a self,
        space: &'a SpaceRef,
        repo: &'a Did,
        repo_rev: &'a Tid,
        data: &'a [u8],
        space_rev: &'a Tid,
    ) -> BoxFuture<'a, Result<Option<Tid>>>;

    /// Mark an active writer as removed (preserving its monotonic `last_repo_rev`) and return
    /// `Ok(Some(prev_space_rev))` if it was active, or `Ok(None)` as a clean no-op if the writer
    /// is absent or already removed.
    fn remove_writer<'a>(
        &'a self,
        space: &'a SpaceRef,
        repo: &'a Did,
        space_rev: &'a Tid,
        now_secs: i64,
    ) -> BoxFuture<'a, Result<Option<Option<Tid>>>>;

    fn list_writers<'a>(
        &'a self,
        space: &'a SpaceRef,
        cursor: Option<&'a str>,
        limit: usize,
    ) -> BoxFuture<'a, Result<Vec<WriterState>>>;

    /// Return the space's current `spaceRev`, or `Ok(None)` before the space's first update.
    fn latest_space_rev<'a>(&'a self, space: &'a SpaceRef) -> BoxFuture<'a, Result<Option<Tid>>> {
        let _ = space;
        Box::pin(async move { Ok(None) })
    }

    fn save_registration(&self, reg: NotifyRegistration) -> BoxFuture<'_, Result<()>>;

    fn confirm_registration<'a>(
        &'a self,
        space: &'a SpaceRef,
        endpoint: &'a str,
        token: &'a str,
        challenge: &'a str,
    ) -> BoxFuture<'a, Result<bool>>;
}

impl InMemoryHostState {
    fn is_stale(&self, exp: i64) -> bool {
        exp.saturating_add(ISSUED_CREDENTIAL_PRUNE_SKEW_SECS) < self.clock_floor
    }

    fn advance_floor(&mut self, floor: i64) {
        if floor > self.clock_floor {
            self.clock_floor = floor;
        }
    }

    /// Drop issuance / revocation bookkeeping for credentials past `exp + skew`. Such
    /// credentials already fail the offline `exp` check, so forgetting them is safe.
    fn prune_stale_credentials(&mut self) {
        let floor = self.clock_floor;
        let stale = |exp: i64| exp.saturating_add(ISSUED_CREDENTIAL_PRUNE_SKEW_SECS) < floor;
        self.issued_creds.retain(|_, list| {
            list.retain(|(_, exp)| !stale(*exp));
            !list.is_empty()
        });
        self.cred_holders.retain(|_, (_, exp)| !stale(*exp));
        self.revoked_jtis.retain(|_, set| {
            set.retain(|_, exp| !stale(*exp));
            !set.is_empty()
        });
    }
}

#[derive(Default)]
struct InMemoryHostState {
    spaces: HashMap<SpaceRef, HostedSpace>,
    writers: HashMap<SpaceRef, BTreeMap<Did, WriterState>>,
    latest_space_rev: HashMap<SpaceRef, Tid>,
    issued_creds: HashMap<(SpaceRef, Did), Vec<(String, i64)>>,
    /// `(space, jti) -> (holder, exp)` index backing [`SpaceHostBackend::credential_holder`].
    cred_holders: HashMap<(SpaceRef, String), (Did, i64)>,
    /// `space -> jti -> exp` for revoked credentials (pruned once past expiry + skew).
    revoked_jtis: HashMap<SpaceRef, HashMap<String, i64>>,
    /// Lower bound on the current time, derived from issuance (`exp - MAX_CREDENTIAL_LIFETIME_SECS`)
    /// or explicit [`InMemorySpaceHostBackend::prune_expired`] calls; never decreases.
    clock_floor: i64,
    /// Keyed by `(space, endpoint, sha256(token))` matching Proposal 0016 & upstream TS's
    /// `(space, endpoint, token)` identity without storing an unzeroized plaintext token copy
    /// in the map key or comparing plaintext tokens with non-constant-time `String::eq`.
    registrations: HashMap<(SpaceRef, String, [u8; 32]), NotifyRegistration>,
    rev_counter: u64,
}

/// Thread-safe in-memory [`SpaceHostBackend`] suitable for tests and local reference hosts.
#[derive(Default)]
pub struct InMemorySpaceHostBackend {
    state: Mutex<InMemoryHostState>,
}

impl core::fmt::Debug for InMemorySpaceHostBackend {
    fn fmt(&self, f: &mut core::fmt::Formatter<'_>) -> core::fmt::Result {
        f.debug_struct("InMemorySpaceHostBackend")
            .finish_non_exhaustive()
    }
}

impl InMemorySpaceHostBackend {
    pub fn new() -> Self {
        Self::default()
    }

    /// Insert or replace a hosted space configuration (the policy-mutation API).
    ///
    /// This backend implements [`SpaceHostBackend::credential_holder`], so removing a user from
    /// `allowed_readers` / `allowed_writers` here is enforced on that user's very next
    /// presentation. Custom backends that keep the default `credential_holder` (returning `None`)
    /// must instead pair every removal with [`SpaceHost::revoke_user_credentials_and_build_notices`].
    pub fn put_space(&self, space: HostedSpace) -> Result<()> {
        let mut guard = self
            .state
            .lock()
            .map_err(|_| SpaceError::Storage("host backend mutex poisoned".into()))?;
        guard.spaces.insert(space.space.clone(), space);
        Ok(())
    }

    /// Mark a space deleted so subsequent `authorizeSpaceSync` calls return `SpaceDeleted`.
    pub fn mark_deleted(&self, space: &SpaceRef) -> Result<()> {
        let mut guard = self
            .state
            .lock()
            .map_err(|_| SpaceError::Storage("host backend mutex poisoned".into()))?;
        if let Some(entry) = guard.spaces.get_mut(space) {
            entry.deleted = true;
        }
        Ok(())
    }

    /// Prune issuance / revocation bookkeeping for credentials that expired more than
    /// [`ISSUED_CREDENTIAL_PRUNE_SKEW_SECS`] before `now_secs`.
    ///
    /// Pruning also happens automatically on every issuance and lookup, using a lower bound on
    /// the current time derived from issued credential expiries.
    pub fn prune_expired(&self, now_secs: i64) -> Result<()> {
        let mut guard = self
            .state
            .lock()
            .map_err(|_| SpaceError::Storage("host backend mutex poisoned".into()))?;
        guard.advance_floor(now_secs);
        guard.prune_stale_credentials();
        Ok(())
    }

    /// Number of tracked `(issued credential, revoked credential)` entries across all spaces.
    pub fn tracked_credential_counts(&self) -> Result<(usize, usize)> {
        let guard = self
            .state
            .lock()
            .map_err(|_| SpaceError::Storage("host backend mutex poisoned".into()))?;
        Ok((
            guard.cred_holders.len(),
            guard.revoked_jtis.values().map(HashMap::len).sum(),
        ))
    }

    /// Generate a monotonically increasing test/host TID using internal sequence state.
    pub fn next_space_rev(&self, base_micros: u64) -> Result<Tid> {
        let mut guard = self
            .state
            .lock()
            .map_err(|_| SpaceError::Storage("host backend mutex poisoned".into()))?;
        guard.rev_counter += 1;
        let ts = base_micros.saturating_add(guard.rev_counter);
        let clk = (guard.rev_counter & 0x3ff) as u16;
        Tid::from_parts(ts, clk).map_err(|e| SpaceError::InvalidTid(e.to_string()))
    }

    /// Snapshot all stored notification registrations for `space`.
    pub fn registrations(&self, space: &SpaceRef) -> Result<Vec<NotifyRegistration>> {
        let guard = self
            .state
            .lock()
            .map_err(|_| SpaceError::Storage("host backend mutex poisoned".into()))?;
        Ok(guard
            .registrations
            .values()
            .filter(|r| &r.space == space)
            .cloned()
            .collect())
    }
}

impl SpaceHostBackend for InMemorySpaceHostBackend {
    fn get_space<'a>(&'a self, space: &'a SpaceRef) -> BoxFuture<'a, Result<Option<HostedSpace>>> {
        Box::pin(async move {
            let guard = self
                .state
                .lock()
                .map_err(|_| SpaceError::Storage("host backend mutex poisoned".into()))?;
            Ok(guard.spaces.get(space).cloned())
        })
    }

    fn is_sync_authorized<'a>(
        &'a self,
        space: &'a SpaceRef,
        user: &'a Did,
    ) -> BoxFuture<'a, Result<bool>> {
        Box::pin(async move {
            let guard = self
                .state
                .lock()
                .map_err(|_| SpaceError::Storage("host backend mutex poisoned".into()))?;
            let Some(hosted) = guard.spaces.get(space) else {
                return Ok(false);
            };
            Ok(hosted.allowed_readers.contains(user) || hosted.allowed_writers.contains(user))
        })
    }

    fn record_issued_credential<'a>(
        &'a self,
        space: &'a SpaceRef,
        user: &'a Did,
        jti: &'a str,
        expires_at: i64,
    ) -> BoxFuture<'a, Result<()>> {
        Box::pin(async move {
            let mut guard = self
                .state
                .lock()
                .map_err(|_| SpaceError::Storage("host backend mutex poisoned".into()))?;
            // A credential is never minted with a lifetime above MAX_CREDENTIAL_LIFETIME_SECS, so
            // `expires_at - MAX` is a lower bound on the issuance (current) time.
            guard.advance_floor(expires_at.saturating_sub(MAX_CREDENTIAL_LIFETIME_SECS));
            guard.prune_stale_credentials();
            guard
                .issued_creds
                .entry((space.clone(), user.clone()))
                .or_default()
                .push((jti.to_owned(), expires_at));
            guard
                .cred_holders
                .insert((space.clone(), jti.to_owned()), (user.clone(), expires_at));
            Ok(())
        })
    }

    fn is_credential_revoked<'a>(
        &'a self,
        space: &'a SpaceRef,
        jti: &'a str,
    ) -> BoxFuture<'a, Result<bool>> {
        Box::pin(async move {
            let mut guard = self
                .state
                .lock()
                .map_err(|_| SpaceError::Storage("host backend mutex poisoned".into()))?;
            let Some(exp) = guard
                .revoked_jtis
                .get(space)
                .and_then(|m| m.get(jti))
                .copied()
            else {
                return Ok(false);
            };
            if guard.is_stale(exp) {
                guard.prune_stale_credentials();
                return Ok(false);
            }
            Ok(true)
        })
    }

    fn credential_holder<'a>(
        &'a self,
        space: &'a SpaceRef,
        jti: &'a str,
    ) -> BoxFuture<'a, Result<Option<Did>>> {
        Box::pin(async move {
            let mut guard = self
                .state
                .lock()
                .map_err(|_| SpaceError::Storage("host backend mutex poisoned".into()))?;
            let Some((user, exp)) = guard
                .cred_holders
                .get(&(space.clone(), jti.to_owned()))
                .cloned()
            else {
                return Ok(None);
            };
            if guard.is_stale(exp) {
                guard.prune_stale_credentials();
                return Ok(None);
            }
            Ok(Some(user))
        })
    }

    fn revoke_user_credentials<'a>(
        &'a self,
        space: &'a SpaceRef,
        user: &'a Did,
    ) -> BoxFuture<'a, Result<Vec<String>>> {
        Box::pin(async move {
            let mut guard = self
                .state
                .lock()
                .map_err(|_| SpaceError::Storage("host backend mutex poisoned".into()))?;
            let removed = guard
                .issued_creds
                .remove(&(space.clone(), user.clone()))
                .unwrap_or_default();
            for (jti, _) in &removed {
                guard.cred_holders.remove(&(space.clone(), jti.clone()));
            }
            let rev_set = guard.revoked_jtis.entry(space.clone()).or_default();
            for (jti, exp) in &removed {
                rev_set.insert(jti.clone(), *exp);
            }
            guard.prune_stale_credentials();
            Ok(removed.into_iter().map(|(jti, _)| jti).collect())
        })
    }

    fn upsert_writer<'a>(
        &'a self,
        space: &'a SpaceRef,
        repo: &'a Did,
        repo_rev: &'a Tid,
        data: &'a [u8],
        space_rev: &'a Tid,
    ) -> BoxFuture<'a, Result<Option<Tid>>> {
        Box::pin(async move {
            let mut guard = self
                .state
                .lock()
                .map_err(|_| SpaceError::Storage("host backend mutex poisoned".into()))?;
            let existing_rev = guard
                .writers
                .get(space)
                .and_then(|map| map.get(repo))
                .and_then(WriterState::repo_rev);
            if let Some(cur_rev) = existing_rev
                && repo_rev.as_str() <= cur_rev.as_str()
            {
                return Err(SpaceError::Xrpc {
                    status: 409,
                    error: "StaleRepoRev".to_owned(),
                    message: Some(format!(
                        "repo_rev '{repo_rev}' is not newer than current '{cur_rev}' for writer '{repo}'"
                    )),
                });
            }
            if let Some(latest_space_rev) = guard.latest_space_rev.get(space)
                && space_rev.as_str() <= latest_space_rev.as_str()
            {
                return Err(SpaceError::Xrpc {
                    status: 409,
                    error: "StaleSpaceRev".to_owned(),
                    message: Some(format!(
                        "space_rev '{space_rev}' is not newer than current '{latest_space_rev}' for space '{space}'"
                    )),
                });
            }
            let prev = guard
                .latest_space_rev
                .insert(space.clone(), space_rev.clone());
            let map = guard.writers.entry(space.clone()).or_default();
            map.insert(
                repo.clone(),
                WriterState::Active {
                    repo: repo.clone(),
                    repo_rev: repo_rev.clone(),
                    data: data.to_vec(),
                    space_rev: space_rev.clone(),
                },
            );
            Ok(prev)
        })
    }

    fn remove_writer<'a>(
        &'a self,
        space: &'a SpaceRef,
        repo: &'a Did,
        space_rev: &'a Tid,
        now_secs: i64,
    ) -> BoxFuture<'a, Result<Option<Option<Tid>>>> {
        Box::pin(async move {
            let mut guard = self
                .state
                .lock()
                .map_err(|_| SpaceError::Storage("host backend mutex poisoned".into()))?;
            let last_repo_rev = match guard.writers.get(space).and_then(|map| map.get(repo)) {
                Some(WriterState::Active { repo_rev, .. }) => repo_rev.clone(),
                Some(WriterState::Removed { .. }) | None => return Ok(None),
            };
            if let Some(latest_space_rev) = guard.latest_space_rev.get(space)
                && space_rev.as_str() <= latest_space_rev.as_str()
            {
                return Err(SpaceError::Xrpc {
                    status: 409,
                    error: "StaleSpaceRev".to_owned(),
                    message: Some(format!(
                        "space_rev '{space_rev}' is not newer than current '{latest_space_rev}' for space '{space}'"
                    )),
                });
            }
            let prev = guard
                .latest_space_rev
                .insert(space.clone(), space_rev.clone());
            let map = guard.writers.entry(space.clone()).or_default();
            map.insert(
                repo.clone(),
                WriterState::Removed {
                    repo: repo.clone(),
                    space_rev: space_rev.clone(),
                    removed_at: now_secs,
                    last_repo_rev: Some(last_repo_rev),
                },
            );
            Ok(Some(prev))
        })
    }

    fn list_writers<'a>(
        &'a self,
        space: &'a SpaceRef,
        cursor: Option<&'a str>,
        limit: usize,
    ) -> BoxFuture<'a, Result<Vec<WriterState>>> {
        Box::pin(async move {
            let guard = self
                .state
                .lock()
                .map_err(|_| SpaceError::Storage("host backend mutex poisoned".into()))?;
            let Some(map) = guard.writers.get(space) else {
                return Ok(Vec::new());
            };
            let mut entries: Vec<WriterState> = map.values().cloned().collect();
            entries.sort_by(|a, b| a.space_rev().as_str().cmp(b.space_rev().as_str()));
            if let Some(cur) = cursor {
                entries.retain(|w| w.space_rev().as_str() > cur);
            }
            entries.truncate(limit);
            Ok(entries)
        })
    }

    fn latest_space_rev<'a>(&'a self, space: &'a SpaceRef) -> BoxFuture<'a, Result<Option<Tid>>> {
        Box::pin(async move {
            let guard = self
                .state
                .lock()
                .map_err(|_| SpaceError::Storage("host backend mutex poisoned".into()))?;
            Ok(guard.latest_space_rev.get(space).cloned())
        })
    }

    fn save_registration(&self, reg: NotifyRegistration) -> BoxFuture<'_, Result<()>> {
        Box::pin(async move {
            let mut guard = self
                .state
                .lock()
                .map_err(|_| SpaceError::Storage("host backend mutex poisoned".into()))?;
            let token_digest = ATProtoCrypto::sha256(reg.token.as_bytes());
            guard
                .registrations
                .insert((reg.space.clone(), reg.endpoint.clone(), token_digest), reg);
            Ok(())
        })
    }

    fn confirm_registration<'a>(
        &'a self,
        space: &'a SpaceRef,
        endpoint: &'a str,
        token: &'a str,
        challenge: &'a str,
    ) -> BoxFuture<'a, Result<bool>> {
        Box::pin(async move {
            let mut guard = self
                .state
                .lock()
                .map_err(|_| SpaceError::Storage("host backend mutex poisoned".into()))?;
            let token_digest = ATProtoCrypto::sha256(token.as_bytes());
            if let Some(reg) =
                guard
                    .registrations
                    .get_mut(&(space.clone(), endpoint.to_owned(), token_digest))
                && constant_time_eq(reg.token.as_bytes(), token.as_bytes())
                && constant_time_eq(reg.challenge.as_bytes(), challenge.as_bytes())
            {
                reg.confirmed = true;
                return Ok(true);
            }
            Ok(false)
        })
    }
}

fn registration_not_confirmed_error(detail: &str) -> SpaceError {
    SpaceError::Xrpc {
        status: 400,
        error: "RegistrationNotConfirmed".to_owned(),
        message: Some(detail.to_owned()),
    }
}

fn credential_revoked_error() -> SpaceError {
    SpaceError::Xrpc {
        status: 401,
        error: "CredentialRevoked".to_owned(),
        message: Some("space credential has been revoked".to_owned()),
    }
}

/// Space authority server protocol handler implementing `authorizeSpaceSync`,
/// credential presentation verification, `listWriters`, `notifyRepoUpdate`, `removeWriter`,
/// `getSpace`, registration confirmation, and credential revocation.
///
/// # Policy removal
///
/// [`SpaceHost::verify_presentation`] re-checks the space policy for the credential holder on
/// every presentation only when the backend implements [`SpaceHostBackend::credential_holder`]
/// (as [`InMemorySpaceHostBackend`] does). For backends that keep the default (`None`), removing a
/// user from the policy MUST be paired with
/// [`SpaceHost::revoke_user_credentials_and_build_notices`]; otherwise the user keeps access
/// until their outstanding credentials expire.
pub struct SpaceHost<
    B: SpaceHostBackend,
    R: SigningKeyResolver,
    S: SignatureReplayStore = InMemorySignatureReplayCache,
> {
    host_did: Did,
    signing_key: SigningKeyPair,
    backend: Arc<B>,
    did_resolver: Arc<R>,
    delegation_replay_store: Arc<S>,
    attestation_replay_store: Arc<dyn SignatureReplayStore>,
    presentation_replay_store: Arc<dyn SignatureReplayStore>,
    registration_confirmer: Option<Arc<dyn RegistrationConfirmer>>,
    credential_ttl_secs: i64,
    require_presentation_nonce: bool,
    allow_development_endpoints: bool,
}

impl<B: SpaceHostBackend, R: SigningKeyResolver, S: SignatureReplayStore> core::fmt::Debug
    for SpaceHost<B, R, S>
{
    fn fmt(&self, f: &mut core::fmt::Formatter<'_>) -> core::fmt::Result {
        f.debug_struct("SpaceHost")
            .field("host_did", &self.host_did)
            .field("credential_ttl_secs", &self.credential_ttl_secs)
            .field(
                "require_presentation_nonce",
                &self.require_presentation_nonce,
            )
            .field(
                "allow_development_endpoints",
                &self.allow_development_endpoints,
            )
            .field(
                "has_registration_confirmer",
                &self.registration_confirmer.is_some(),
            )
            .finish_non_exhaustive()
    }
}

impl<B: SpaceHostBackend, R: SigningKeyResolver> SpaceHost<B, R, InMemorySignatureReplayCache> {
    pub fn with_in_memory_replay(
        host_did: Did,
        signing_key: SigningKeyPair,
        backend: Arc<B>,
        did_resolver: Arc<R>,
    ) -> Self {
        Self::new(
            host_did,
            signing_key,
            backend,
            did_resolver,
            Arc::new(InMemorySignatureReplayCache::default()),
        )
    }
}

impl<B: SpaceHostBackend, R: SigningKeyResolver, S: SignatureReplayStore> SpaceHost<B, R, S> {
    pub fn new(
        host_did: Did,
        signing_key: SigningKeyPair,
        backend: Arc<B>,
        did_resolver: Arc<R>,
        delegation_replay_store: Arc<S>,
    ) -> Self {
        Self {
            host_did,
            signing_key,
            backend,
            did_resolver,
            delegation_replay_store,
            attestation_replay_store: Arc::new(InMemorySignatureReplayCache::default()),
            presentation_replay_store: Arc::new(
                InMemorySignatureReplayCache::default().without_per_issuer_limit(),
            ),
            registration_confirmer: None,
            credential_ttl_secs: DEFAULT_CREDENTIAL_TTL_SECS,
            require_presentation_nonce: false,
            allow_development_endpoints: false,
        }
    }

    #[must_use]
    pub fn with_credential_ttl_secs(mut self, secs: i64) -> Self {
        self.credential_ttl_secs = secs.clamp(1, MAX_CREDENTIAL_LIFETIME_SECS);
        self
    }

    /// Configure the synchronous [`RegistrationConfirmer`] used to verify `notify.endpoint`
    /// via `com.atproto.space.confirmRegistration` BEFORE persisting any registration.
    #[must_use]
    pub fn with_registration_confirmer(
        mut self,
        confirmer: Arc<dyn RegistrationConfirmer>,
    ) -> Self {
        self.registration_confirmer = Some(confirmer);
        self
    }

    /// Configure an [`HttpRegistrationConfirmer`] backed by `transport` for synchronous
    /// `com.atproto.space.confirmRegistration` verification.
    #[must_use]
    pub fn with_http_registration_confirmer(mut self, transport: SharedTransport) -> Self {
        let confirmer = HttpRegistrationConfirmer::new(transport)
            .with_allow_development_endpoints(self.allow_development_endpoints);
        self.registration_confirmer = Some(Arc::new(confirmer));
        self
    }

    /// Allow (`true`) or forbid (`false`, default) loopback/HTTP development URLs for `notify.endpoint`.
    #[must_use]
    pub fn with_allow_development_endpoints(mut self, allow: bool) -> Self {
        self.allow_development_endpoints = allow;
        self
    }

    /// Require (`true`) or allow omitting (`false`, default per Proposal 0016 / TS / Go interop)
    /// RFC 9421 `nonce` on incoming credential presentations verified by [`SpaceHost::verify_presentation`].
    #[must_use]
    pub fn with_require_presentation_nonce(mut self, require: bool) -> Self {
        self.require_presentation_nonce = require;
        self
    }

    /// Override the replay store used exclusively for optional presentation nonces, keeping it
    /// isolated from delegation and client-attestation replay tracking.
    #[must_use]
    pub fn with_presentation_replay_store(mut self, store: Arc<dyn SignatureReplayStore>) -> Self {
        self.presentation_replay_store = store;
        self
    }

    /// Override the replay store used exclusively for single-use client attestation JTIs.
    #[must_use]
    pub fn with_attestation_replay_store(mut self, store: Arc<dyn SignatureReplayStore>) -> Self {
        self.attestation_replay_store = store;
        self
    }

    /// Access the client-attestation replay store (isolated from delegation and presentation caches).
    pub fn attestation_replay_store(&self) -> &dyn SignatureReplayStore {
        self.attestation_replay_store.as_ref()
    }

    pub fn host_did(&self) -> &Did {
        &self.host_did
    }

    fn ensure_hosted_by_self(&self, space: &SpaceRef) -> Result<()> {
        if space.space_did() != &self.host_did {
            return Err(SpaceError::InvalidSubject(format!(
                "space authority '{}' does not match host '{}'",
                space.space_did(),
                self.host_did
            )));
        }
        Ok(())
    }

    /// `authorizeSpaceSync` pre-verification gate (offline + local backend only): the delegation
    /// `iss` DID is still unauthenticated, so it is never resolved over the network before
    /// confirming that the space exists, is live, and lists that DID as a syncer. Not-found /
    /// deleted / not-authorized collapse into ONE error so unauthenticated callers get no oracle.
    async fn pre_verification_gate<'t>(
        &self,
        raw_delegation: Option<&'t str>,
        space: &SpaceRef,
    ) -> Result<&'t str> {
        let raw_delegation = raw_delegation
            .ok_or_else(|| SpaceError::Unauthorized("missing delegation token".into()))?;
        let (_, unverified) = inspect_delegation_token_unverified(raw_delegation)?;
        let unverified_space = unverified.space_ref().map_err(|e| match e {
            SpaceError::LegacySpaceUriRejected(_) => e,
            other => SpaceError::InvalidSubject(other.to_string()),
        })?;
        if &unverified_space != space {
            return Err(SpaceError::InvalidSubject(format!(
                "delegation sub '{unverified_space}' does not match requested space '{space}'"
            )));
        }
        let unverified_user = unverified.issuer_did()?;
        let pre_gate_ok = match self.backend.get_space(space).await? {
            Some(hosted) if !hosted.deleted => {
                self.backend
                    .is_sync_authorized(space, &unverified_user)
                    .await?
            }
            _ => false,
        };
        if !pre_gate_ok {
            return Err(SpaceError::AuthorizationRefused {
                space: space.as_str().to_owned(),
                detail: Some("delegation issuer is not authorized to sync space".to_owned()),
            });
        }
        Ok(raw_delegation)
    }

    /// Handle `com.atproto.space.authorizeSpaceSync`.
    ///
    /// Checks `SpaceDeleted` pre-auth uniformly (per Proposal 0016 / TS), validates
    /// `input.credential_key` (P-256 `did:key:`) and any `input.notify` endpoint URL (HTTPS + SSRF)
    /// and token length, verifies the bearer/embedded delegation JWT (`sub == input.space`,
    /// `aud == ${host_did}#atproto_pds`), checks space existence and policy authorization,
    /// synchronously confirms any notification registration endpoint BEFORE persisting it keyed by
    /// `(space, endpoint, token)`, mints an `atproto-space-credential+jwt`, and returns the space's
    /// current `spaceRev`.
    #[allow(clippy::too_many_lines)]
    pub async fn handle_authorize_space_sync(
        &self,
        input: &AuthorizeSpaceSyncInput,
        delegation_jwt: Option<&str>,
        now_secs: i64,
    ) -> Result<(AuthorizeSpaceSyncOutput, Option<NotifyRegistration>)> {
        let space = parse_space_ref(input.space.as_str())?;
        self.ensure_hosted_by_self(&space)?;

        // Uniform pre-auth SpaceDeleted check (Proposal 0016 / TS authorizeSpaceSync.ts):
        // returns SpaceDeleted (410) before delegation verification or any network DID fetch,
        // so syncers can stop retrying deleted spaces without leaking past membership.
        if let Some(hosted) = self.backend.get_space(&space).await?
            && hosted.deleted
        {
            return Err(SpaceError::SpaceDeleted(space.as_str().to_owned()));
        }

        let _ = P256DIDKey::parse(&input.credential_key)
            .map_err(|e| SpaceError::InvalidKemKey(e.to_string()))?;

        let validated_notify = if let Some(notify) = &input.notify {
            let endpoint_url = validate_notify_endpoint(
                notify.endpoint.as_str(),
                self.allow_development_endpoints,
            )?;
            if notify.token.is_empty() || notify.token.len() > MAX_NOTIFY_TOKEN_BYTES {
                return Err(SpaceError::MalformedPayload(format!(
                    "notify token must be 1..={MAX_NOTIFY_TOKEN_BYTES} bytes"
                )));
            }
            Some((notify, endpoint_url))
        } else {
            None
        };

        let raw_delegation = self
            .pre_verification_gate(delegation_jwt.or(input.delegation_token.as_deref()), &space)
            .await?;
        let claims = verify_delegation_token(
            raw_delegation,
            &space_host_audience(&self.host_did),
            now_secs,
            self.did_resolver.as_ref(),
        )
        .await?;
        let claimed_space = claims.space_ref()?;
        if claimed_space != space {
            return Err(SpaceError::InvalidSubject(format!(
                "delegation sub '{claimed_space}' does not match requested space '{space}'"
            )));
        }
        if claims
            .cnf
            .as_ref()
            .is_some_and(|cnf| cnf.kid != input.credential_key)
        {
            return Err(SpaceError::TokenRejected {
                space: space.as_str().to_owned(),
                detail: Some("delegation cnf.kid does not match credentialKey".to_owned()),
            });
        }

        let hosted = self
            .backend
            .get_space(&space)
            .await?
            .ok_or_else(|| SpaceError::SpaceNotFound(space.as_str().to_owned()))?;
        if hosted.deleted {
            return Err(SpaceError::SpaceDeleted(space.as_str().to_owned()));
        }

        let user = claims.issuer_did()?;
        if !self.backend.is_sync_authorized(&space, &user).await? {
            return Err(SpaceError::AuthorizationRefused {
                space: space.as_str().to_owned(),
                detail: Some(format!("{user} is not authorized to sync space")),
            });
        }

        // Single-use delegation jti replay claim scoped to the delegating issuer DID and space.
        let delegation_replay_key = format!("Space:delegation@{}\0{}", user.as_str(), claims.jti);
        let delegation_exp = claims.exp.saturating_add(DEFAULT_REPLAY_CLOCK_SKEW_SECS);
        let delegation_scopes = ReplayTenantScopes {
            signer: None,
            issuer: Some(user.as_str()),
            space: Some(space.as_str()),
        };
        if !self
            .delegation_replay_store
            .check_and_record_scoped(
                &delegation_replay_key,
                delegation_scopes,
                delegation_exp,
                now_secs,
            )
            .await?
        {
            return Err(SpaceError::TokenRejected {
                space: space.as_str().to_owned(),
                detail: Some("replayed delegation jti".to_owned()),
            });
        }

        let mut reg_out = None;
        if let Some((notify, endpoint_url)) = validated_notify {
            let confirmer = self.registration_confirmer.as_deref().ok_or_else(|| {
                SpaceError::Configuration(
                    "notification registration confirmer is not configured".into(),
                )
            })?;
            let chal_bytes: [u8; 16] =
                ATProtoCrypto::random_array().map_err(|e| SpaceError::KemError(e.to_string()))?;
            let challenge = Zeroizing::new(Hex::encode(&chal_bytes));
            let confirm_in = ConfirmRegistrationInput::new(
                space.clone(),
                notify.token.clone(),
                (*challenge).clone(),
            );
            let confirm_out = confirmer
                .confirm(&endpoint_url, &confirm_in)
                .await
                .map_err(|err| match err {
                    SpaceError::Xrpc { ref error, .. } if error == "RegistrationNotConfirmed" => {
                        err
                    }
                    _ => registration_not_confirmed_error(
                        "notification endpoint failed registration confirmation",
                    ),
                })?;
            if !constant_time_eq(confirm_out.challenge.as_bytes(), challenge.as_bytes()) {
                return Err(registration_not_confirmed_error(
                    "registration confirmation challenge mismatch",
                ));
            }
            let reg = NotifyRegistration {
                space: space.clone(),
                endpoint: endpoint_url.as_str().to_owned(),
                token: Zeroizing::new(notify.token.clone()),
                challenge,
                confirmed: true,
                created_at: now_secs,
            };
            self.backend.save_registration(reg.clone()).await?;
            reg_out = Some(reg);
        }

        let jti = generate_jti()?;
        let exp = now_secs.saturating_add(self.credential_ttl_secs);
        let token = mint_credential_token(
            &self.signing_key,
            &self.host_did,
            &space,
            &input.credential_key,
            now_secs,
            exp,
            Some(&jti),
            Some("#atproto"),
        )?;
        self.backend
            .record_issued_credential(&space, &user, &jti, exp)
            .await?;

        let mut out = AuthorizeSpaceSyncOutput::new(token);
        out.space_rev = self.backend.latest_space_rev(&space).await?;
        Ok((out, reg_out))
    }

    /// Verify a Proposal 0016 client attestation JWT (`atproto-client-attestation+jwt`)
    /// addressed to `${self.host_did}#atproto_pds` via `jwks_resolver`, enforcing single-use
    /// JTI replay protection in the host's isolated attestation replay store.
    pub async fn verify_client_attestation<J: ClientJwksResolver + ?Sized>(
        &self,
        attestation_jwt: &str,
        now_secs: i64,
        jwks_resolver: &J,
    ) -> Result<ClientAttestationClaims> {
        let expected_aud = space_host_audience(&self.host_did);
        let claims = verify_client_attestation_token(
            attestation_jwt,
            &expected_aud,
            now_secs,
            jwks_resolver,
        )
        .await?;

        let replay_key = format!("Space:attestation@{}\0{}", claims.iss, claims.jti);
        let expires_at = claims.exp.saturating_add(DEFAULT_REPLAY_CLOCK_SKEW_SECS);
        // Quota tenant = client_id ORIGIN (scheme+host+port), not the full URL: one host can mint
        // unlimited distinct client_id paths, which must all share a single issuer quota.
        let issuer_origin = claims.client_id_url()?.origin().ascii_serialization();
        let scopes = ReplayTenantScopes {
            signer: None,
            issuer: Some(issuer_origin.as_str()),
            space: None,
        };
        if !self
            .attestation_replay_store
            .check_and_record_scoped(&replay_key, scopes, expires_at, now_secs)
            .await?
        {
            return Err(SpaceError::TokenRejected {
                space: self.host_did.as_str().to_owned(),
                detail: Some("replayed client attestation jti".to_owned()),
            });
        }
        Ok(claims)
    }

    /// Build a `com.atproto.space.confirmRegistration#Input` payload for a registration.
    pub fn build_confirm_registration(&self, reg: &NotifyRegistration) -> ConfirmRegistrationInput {
        ConfirmRegistrationInput::new(
            reg.space.clone(),
            (*reg.token).clone(),
            (*reg.challenge).clone(),
        )
    }

    /// Verify a `com.atproto.space.confirmRegistration#Output` echo in constant time and mark confirmed.
    pub async fn verify_confirm_registration_response(
        &self,
        reg: &NotifyRegistration,
        output: &ConfirmRegistrationOutput,
    ) -> Result<()> {
        if !constant_time_eq(output.challenge.as_bytes(), reg.challenge.as_bytes()) {
            return Err(SpaceError::Unauthorized(
                "registration confirmation challenge mismatch".into(),
            ));
        }
        let ok = self
            .backend
            .confirm_registration(&reg.space, &reg.endpoint, &reg.token, &reg.challenge)
            .await?;
        if !ok {
            return Err(SpaceError::Unauthorized(
                "pending registration not found for confirmation".into(),
            ));
        }
        Ok(())
    }

    /// Verify an incoming RFC 9421 space credential presentation for `expected_space`,
    /// enforcing host authority matching, offline PoP verification against `cnf.kid`,
    /// direct local host-key signature verification (zero network DID resolution for
    /// self-issued credentials), revocation status, and optional nonce replay protection.
    pub async fn verify_presentation(
        &self,
        headers: &HeaderMap,
        expected_space: &SpaceRef,
        now_secs: i64,
    ) -> Result<VerifiedSpaceHeaders> {
        self.ensure_hosted_by_self(expected_space)?;
        let (auth_raw, audience_raw, sig_input_raw, sig_raw) =
            extract_presentation_headers(headers)?;
        let credential_jwt = extract_space_credential_jwt(auth_raw)?;
        let parsed = parse_and_validate_credential_offline(credential_jwt, now_secs)?;

        if parsed.iss != self.host_did {
            return Err(SpaceError::Unauthorized(format!(
                "credential issuer '{}' does not match host '{}'",
                parsed.iss, self.host_did
            )));
        }
        let space = parsed.claims.space_ref()?;
        self.ensure_hosted_by_self(&space)?;
        if &space != expected_space {
            return Err(SpaceError::InvalidSubject(format!(
                "credential sub '{space}' does not match '{expected_space}'"
            )));
        }

        // Validate Atproto-Space-Audience, RFC 9421 structure/timestamps, and offline cnf.kid PoP
        // signature before verifying the host JWT signature or touching backend/replay state.
        let sig = verify_http_signature_against_key(
            auth_raw,
            audience_raw,
            &sig_input_raw,
            &sig_raw,
            self.host_did.as_str(),
            &parsed.claims.cnf.kid,
            now_secs,
            MAX_HTTP_SIGNATURE_AGE_SECS,
            MAX_HTTP_SIGNATURE_SKEW_SECS,
            MAX_NONCE_BYTES,
        )?;

        // Self-issued credential: verify directly with the local host signing key (no DID fetch).
        let local_key = ATProtoJWTVerificationKey::from_public_key(&self.signing_key.public_key());
        verify_parsed_credential_with_key(&parsed, &local_key)?;

        if self
            .backend
            .is_credential_revoked(&space, &parsed.claims.jti)
            .await?
        {
            return Err(credential_revoked_error());
        }
        // Live policy re-check: a holder removed from the space policy is refused immediately
        // (same shape as a revoked credential) when the backend can map jti -> holder.
        if let Some(holder) = self
            .backend
            .credential_holder(&space, &parsed.claims.jti)
            .await?
            && !self.backend.is_sync_authorized(&space, &holder).await?
        {
            return Err(credential_revoked_error());
        }

        if self.require_presentation_nonce && sig.nonce.is_none() {
            return Err(SpaceError::MissingHeader("Signature-Input nonce".into()));
        }

        check_presentation_replay_scoped(
            self.presentation_replay_store.as_ref(),
            &parsed.claims.iss,
            &parsed.claims.cnf.kid,
            space.as_str(),
            sig.nonce.as_deref(),
            sig.created,
            sig.expires,
            parsed.claims.exp,
            MAX_HTTP_SIGNATURE_AGE_SECS,
            DEFAULT_REPLAY_CLOCK_SKEW_SECS,
            DEFAULT_REPLAY_CLOCK_SKEW_SECS,
            now_secs,
        )
        .await?;

        Ok(VerifiedSpaceHeaders {
            credential_jwt: sig.credential_jwt,
            claims: parsed.claims,
            audience: sig.audience,
            nonce: sig.nonce,
            created: sig.created,
            expires: sig.expires,
            sig_params_line: sig.sig_params_line,
        })
    }

    /// Handle `com.atproto.space.listWriters`.
    pub async fn handle_list_writers(
        &self,
        space: &SpaceRef,
        cursor: Option<&str>,
        limit: usize,
    ) -> Result<ListWritersOutput> {
        self.ensure_hosted_by_self(space)?;
        let hosted = self
            .backend
            .get_space(space)
            .await?
            .ok_or_else(|| SpaceError::SpaceNotFound(space.as_str().to_owned()))?;
        if hosted.deleted {
            return Err(SpaceError::SpaceNotFound(space.as_str().to_owned()));
        }
        let rows = self
            .backend
            .list_writers(space, cursor, limit.clamp(1, 500))
            .await?;
        let next_cursor = rows.last().map(|w| w.space_rev().as_str().to_owned());
        let repos = rows
            .into_iter()
            .map(|row| match row {
                WriterState::Active {
                    repo,
                    repo_rev,
                    data,
                    space_rev,
                } => OutputRepos::RepoWrite(Box::new(RepoWrite::new(
                    repo,
                    repo_rev,
                    Bytes(data),
                    space_rev,
                ))),
                WriterState::Removed {
                    repo, space_rev, ..
                } => OutputRepos::RepoRemoved(Box::new(RepoRemoved::new(repo, space_rev))),
            })
            .collect();
        Ok(ListWritersOutput {
            repos,
            cursor: next_cursor,
        })
    }

    /// Handle `com.atproto.space.notifyRepoUpdate`, enforcing authenticated writer identity (`caller == input.repo`),
    /// 32-byte commitment length, future-revision skew bound (`repo_rev <= now + 5m`, returning `400 FutureRev`),
    /// non-deleted space authorization, and monotonic `repo_rev` (preserved across removal),
    /// returning an outbound `NotifySpaceUpdate` update variant (`RepoWrite` with `prev_space_rev`).
    pub async fn handle_notify_repo_update(
        &self,
        caller: &Did,
        input: &NotifyRepoUpdateInput,
        space_rev: Tid,
        now_secs: i64,
    ) -> Result<InputUpdate> {
        let space = parse_space_ref(input.space.as_str())?;
        self.ensure_hosted_by_self(&space)?;
        if caller != &input.repo {
            return Err(SpaceError::Forbidden(format!(
                "notifyRepoUpdate caller '{caller}' must match repo DID '{}'",
                input.repo
            )));
        }
        if input.data.0.len() != 32 {
            return Err(SpaceError::MalformedPayload(format!(
                "notifyRepoUpdate data must be 32 bytes, got {}",
                input.data.0.len()
            )));
        }
        let max_allowed_secs = now_secs.saturating_add(MAX_FUTURE_REPO_REV_SKEW_SECS);
        let max_allowed_micros = if max_allowed_secs <= 0 {
            0_u64
        } else {
            u64::try_from(max_allowed_secs)
                .unwrap_or(u64::MAX)
                .saturating_mul(1_000_000)
        };
        if input.repo_rev.has_high_bit() || input.repo_rev.timestamp_micros() > max_allowed_micros {
            return Err(SpaceError::Xrpc {
                status: 400,
                error: "FutureRev".to_owned(),
                message: Some("Repo revision is in the future".to_owned()),
            });
        }
        // Membership first: callers who are not an allowed writer get one uniform Forbidden for
        // missing / deleted / existing spaces (no existence oracle). Only allowed writers learn
        // that the space was deleted.
        let Some(hosted) = self
            .backend
            .get_space(&space)
            .await?
            .filter(|hosted| hosted.allowed_writers.contains(&input.repo))
        else {
            return Err(SpaceError::Forbidden(format!(
                "{} is not an authorized writer for {space}",
                input.repo
            )));
        };
        if hosted.deleted {
            return Err(SpaceError::SpaceDeleted(space.as_str().to_owned()));
        }
        let prev = self
            .backend
            .upsert_writer(
                &space,
                &input.repo,
                &input.repo_rev,
                &input.data.0,
                &space_rev,
            )
            .await?;
        let mut write = RepoWrite::new(
            input.repo.clone(),
            input.repo_rev.clone(),
            input.data.clone(),
            space_rev,
        );
        write.prev_space_rev = prev;
        Ok(InputUpdate::RepoWrite(Box::new(write)))
    }

    /// Handle `com.atproto.space.removeWriter`, restricted strictly to the space authority
    /// (`caller == space.space_did()`, matching Proposal 0016 & upstream `removeWriter.ts`) on an
    /// active non-deleted space. Returns `Ok(Some(RepoRemoved))` when an active writer was removed
    /// (preserving its monotonic `last_repo_rev`), or `Ok(None)` as a clean no-op when the target
    /// repo is absent or already removed.
    pub async fn handle_remove_writer(
        &self,
        caller: &Did,
        input: &RemoveWriterInput,
        space_rev: Tid,
        now_secs: i64,
    ) -> Result<Option<InputUpdate>> {
        let space = parse_space_ref(input.space.as_str())?;
        self.ensure_hosted_by_self(&space)?;
        if caller != space.space_did() {
            return Err(SpaceError::Forbidden(format!(
                "removeWriter caller '{caller}' must be space authority '{}'",
                space.space_did()
            )));
        }
        let hosted = self
            .backend
            .get_space(&space)
            .await?
            .ok_or_else(|| SpaceError::SpaceNotFound(space.as_str().to_owned()))?;
        if hosted.deleted {
            return Err(SpaceError::SpaceDeleted(space.as_str().to_owned()));
        }
        let Some(prev) = self
            .backend
            .remove_writer(&space, &input.repo, &space_rev, now_secs)
            .await?
        else {
            return Ok(None);
        };
        let mut removed = RepoRemoved::new(input.repo.clone(), space_rev);
        removed.prev_space_rev = prev;
        Ok(Some(InputUpdate::RepoRemoved(Box::new(removed))))
    }

    /// Handle `com.atproto.space.getSpace`.
    pub async fn handle_get_space(&self, space: &SpaceRef) -> Result<GetSpaceOutput> {
        self.ensure_hosted_by_self(space)?;
        let hosted = self
            .backend
            .get_space(space)
            .await?
            .ok_or_else(|| SpaceError::SpaceNotFound(space.as_str().to_owned()))?;
        if hosted.deleted {
            return Err(SpaceError::SpaceNotFound(space.as_str().to_owned()));
        }
        Ok(GetSpaceOutput::new(hosted.space, hosted.policy))
    }

    /// Revoke all credentials issued to `user` in `space` and construct batched
    /// `com.atproto.space.notifyCredentialsRevoked` payloads of at most `100` JTIs each
    /// (matching `credentials.maxLength = 100` in the lexicon, returning an empty `Vec` if no
    /// credentials were active).
    pub async fn revoke_user_credentials_and_build_notices(
        &self,
        space: &SpaceRef,
        user: &Did,
    ) -> Result<Vec<NotifyCredentialsRevokedInput>> {
        self.ensure_hosted_by_self(space)?;
        let jtis: Vec<String> = self
            .backend
            .revoke_user_credentials(space, user)
            .await?
            .into_iter()
            .filter(|j| !j.is_empty())
            .collect();
        Ok(jtis
            .chunks(MAX_CREDENTIALS_PER_REVOCATION_NOTICE)
            .map(|chunk| NotifyCredentialsRevokedInput::new(space.clone(), chunk.to_vec()))
            .collect())
    }

    /// Construct a `com.atproto.space.notifySpaceUpdate` payload for a deleted space.
    pub fn build_notify_space_deleted(
        &self,
        space: &SpaceRef,
        registration_token: &str,
    ) -> NotifySpaceUpdateInput {
        NotifySpaceUpdateInput::new(
            space.clone(),
            registration_token.to_owned(),
            InputUpdate::SpaceDeleted(Box::new(SpaceDeleted::new())),
        )
    }
}

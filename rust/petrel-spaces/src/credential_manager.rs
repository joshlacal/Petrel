//! `SpaceCredentialManager`, single-flight credential exchange, generation-safe invalidation,
//! and authenticated HTTP space transport helpers.

use std::collections::HashMap;
use std::sync::atomic::{AtomicU64, Ordering};
use std::sync::{Arc, Mutex};

use async_lock::Mutex as AsyncMutex;
use bytes::Bytes;
use http::{HeaderMap, HeaderValue, Method, Request, Response, StatusCode, header::CONTENT_TYPE};
use petrel::net::{RedirectPolicy, SendOptions, SharedTransport, send_with_redirects};
use petrel_api::generated::com::atproto::space::{
    authorize_space_sync::{
        Input as AuthorizeSpaceSyncInput, NSID as AUTHORIZE_SPACE_SYNC_NSID, Notify,
        Output as AuthorizeSpaceSyncOutput,
    },
    get_delegation_token::{NSID as GET_DELEGATION_TOKEN_NSID, Output as GetDelegationTokenOutput},
};
use petrel_core::{Did, SpaceRef, Uri};
use petrel_crypto::rt::{BoxFuture, MaybeSend, MaybeSync};
use serde::Deserialize;
use url::Url;
use zeroize::Zeroizing;

use crate::error::{Result, SpaceError, constant_time_eq};
use crate::http_signature::{SpaceRequestHeaders, derive_audience, sign_credential_request};
use crate::resolver::SpaceHostResolver;
use crate::star::DEFAULT_MAX_ARCHIVE_BYTES;
use crate::tokens::{
    CLOCK_SKEW_SECS, CredentialClaims, MAX_CREDENTIAL_LIFETIME_SECS, SigningKeyPair,
    SigningKeyResolver, generate_jti, inspect_credential_token_unverified, verify_credential_token,
};

/// Default maximum space blob byte limit (50 MiB, matching `SpaceCredentialManager.swift`).
pub const DEFAULT_MAX_BLOB_BYTES: usize = 50 * 1024 * 1024;
/// Default safety margin before `expires_at` when computing `refresh_deadline` (seconds).
pub const CREDENTIAL_REFRESH_MARGIN_SECS: i64 = 30;
/// Space credential revocation wire error name.
pub const CREDENTIAL_REVOKED_ERROR_NAME: &str = "CredentialRevoked";

/// Active proof-of-possession space credential and its bound P-256 `cnf` signing keypair.
#[derive(Clone)]
pub struct SpaceCredential {
    pub jwt: Zeroizing<String>,
    pub space: SpaceRef,
    pub issuer: Did,
    pub jti: String,
    pub proof_key: SigningKeyPair,
    pub cnf_kid: String,
    pub issued_at: i64,
    pub expires_at: i64,
    pub pds_did: Option<Did>,
}

impl core::fmt::Debug for SpaceCredential {
    fn fmt(&self, f: &mut core::fmt::Formatter<'_>) -> core::fmt::Result {
        f.debug_struct("SpaceCredential")
            .field("jwt", &"[REDACTED]")
            .field("space", &self.space)
            .field("issuer", &self.issuer)
            .field("jti", &self.jti)
            .field("cnf_kid", &self.cnf_kid)
            .field("issued_at", &self.issued_at)
            .field("expires_at", &self.expires_at)
            .field("pds_did", &self.pds_did)
            .finish_non_exhaustive()
    }
}

impl SpaceCredential {
    fn build_from_claims(
        jwt: String,
        claims: CredentialClaims,
        proof_key: SigningKeyPair,
        expected_space: &SpaceRef,
        pds_did: Option<Did>,
        now_secs: Option<i64>,
    ) -> Result<Self> {
        if claims.exp <= claims.iat {
            return Err(SpaceError::MalformedPayload(
                "credential exp must be greater than iat".into(),
            ));
        }
        let lifetime = claims.exp.saturating_sub(claims.iat);
        if lifetime > MAX_CREDENTIAL_LIFETIME_SECS {
            return Err(SpaceError::TokenLifetimeTooLong {
                lifetime,
                max: MAX_CREDENTIAL_LIFETIME_SECS,
            });
        }
        if let Some(now) = now_secs {
            if claims.iat > now.saturating_add(CLOCK_SKEW_SECS) {
                return Err(SpaceError::TokenNotYetValid {
                    now,
                    iat: claims.iat,
                });
            }
            if claims.exp <= now.saturating_sub(CLOCK_SKEW_SECS) {
                return Err(SpaceError::TokenExpired {
                    now,
                    exp: claims.exp,
                });
            }
        }
        let claimed_space = claims.space_ref()?;
        if &claimed_space != expected_space {
            return Err(SpaceError::InvalidSubject(format!(
                "credential sub '{claimed_space}' does not match '{expected_space}'"
            )));
        }
        let issuer = claims.issuer_did()?;
        if &issuer != expected_space.space_did() {
            return Err(SpaceError::Unauthorized(format!(
                "credential issuer '{issuer}' does not match space authority '{}'",
                expected_space.space_did()
            )));
        }
        let expected_kid = proof_key.did_key()?;
        if claims.cnf.kid != expected_kid {
            return Err(SpaceError::KeyMismatch);
        }
        Ok(Self {
            jwt: Zeroizing::new(jwt),
            space: claimed_space,
            issuer,
            jti: claims.jti,
            proof_key,
            cnf_kid: expected_kid,
            issued_at: claims.iat,
            expires_at: claims.exp,
            pds_did,
        })
    }

    /// Construct a [`SpaceCredential`] from a newly issued credential JWT and the proof key used to mint it,
    /// validating structure, lifetime (`<= MAX_CREDENTIAL_LIFETIME_SECS`), subject, issuer, and `cnf.kid`.
    pub fn from_issued_jwt(
        jwt: String,
        proof_key: SigningKeyPair,
        expected_space: &SpaceRef,
        pds_did: Option<Did>,
    ) -> Result<Self> {
        let (_, claims) = inspect_credential_token_unverified(&jwt)?;
        Self::build_from_claims(jwt, claims, proof_key, expected_space, pds_did, None)
    }

    /// Construct a [`SpaceCredential`] from an issued credential JWT, additionally validating
    /// `iat`/`exp` against `now` (preventing far-future `exp` cache pinning).
    pub fn from_issued_jwt_at(
        jwt: String,
        proof_key: SigningKeyPair,
        expected_space: &SpaceRef,
        pds_did: Option<Did>,
        now: i64,
    ) -> Result<Self> {
        let (_, claims) = inspect_credential_token_unverified(&jwt)?;
        Self::build_from_claims(jwt, claims, proof_key, expected_space, pds_did, Some(now))
    }

    /// Cryptographically verify an issued credential JWT against the space host's `#atproto`
    /// signing key via `resolver` (checking signature, `now`-relative time bounds, TTL
    /// `<= MAX_CREDENTIAL_LIFETIME_SECS`, issuer, subject, and `cnf.kid`).
    pub async fn from_verified_jwt<R: SigningKeyResolver + ?Sized>(
        jwt: String,
        proof_key: SigningKeyPair,
        expected_space: &SpaceRef,
        pds_did: Option<Did>,
        now: i64,
        resolver: &R,
    ) -> Result<Self> {
        let claims = verify_credential_token(&jwt, now, resolver).await?;
        Self::build_from_claims(jwt, claims, proof_key, expected_space, pds_did, Some(now))
    }

    /// Recommended refresh deadline: `min(expires_at - 30, issued_at + (expires_at - issued_at) / 2)`.
    pub fn refresh_deadline(&self) -> i64 {
        let half_life = self.expires_at.saturating_sub(self.issued_at) / 2;
        let midpoint = self.issued_at.saturating_add(half_life);
        let early = self
            .expires_at
            .saturating_sub(CREDENTIAL_REFRESH_MARGIN_SECS);
        early.min(midpoint)
    }

    /// Returns `true` if `now >= expires_at`.
    pub fn is_expired(&self, now: i64) -> bool {
        now >= self.expires_at
    }

    /// Returns `true` if `now >= refresh_deadline()`.
    pub fn needs_refresh(&self, now: i64) -> bool {
        now >= self.refresh_deadline()
    }
}

/// Persistence interface for caching space credentials scoped by `(account_did, space)`.
pub trait CredentialCache: MaybeSend + MaybeSync {
    fn get<'a>(
        &'a self,
        account: &'a Did,
        space: &'a SpaceRef,
    ) -> BoxFuture<'a, Result<Option<SpaceCredential>>>;
    fn put<'a>(
        &'a self,
        account: &'a Did,
        credential: SpaceCredential,
    ) -> BoxFuture<'a, Result<()>>;
    fn invalidate<'a>(&'a self, account: &'a Did, space: &'a SpaceRef)
    -> BoxFuture<'a, Result<()>>;
    fn invalidate_account<'a>(&'a self, account: &'a Did) -> BoxFuture<'a, Result<()>>;
    fn clear(&self) -> BoxFuture<'_, Result<()>>;
}

/// In-memory [`CredentialCache`] keyed by `(Did, SpaceRef)` for strict multi-account isolation.
#[derive(Debug, Default)]
pub struct InMemoryCredentialCache {
    inner: Mutex<HashMap<(Did, SpaceRef), SpaceCredential>>,
}

impl InMemoryCredentialCache {
    pub fn new() -> Self {
        Self::default()
    }
}

impl CredentialCache for InMemoryCredentialCache {
    fn get<'a>(
        &'a self,
        account: &'a Did,
        space: &'a SpaceRef,
    ) -> BoxFuture<'a, Result<Option<SpaceCredential>>> {
        Box::pin(async move {
            let guard = self
                .inner
                .lock()
                .map_err(|_| SpaceError::Storage("credential cache mutex poisoned".into()))?;
            Ok(guard.get(&(account.clone(), space.clone())).cloned())
        })
    }

    fn put<'a>(
        &'a self,
        account: &'a Did,
        credential: SpaceCredential,
    ) -> BoxFuture<'a, Result<()>> {
        Box::pin(async move {
            let mut guard = self
                .inner
                .lock()
                .map_err(|_| SpaceError::Storage("credential cache mutex poisoned".into()))?;
            guard.insert((account.clone(), credential.space.clone()), credential);
            Ok(())
        })
    }

    fn invalidate<'a>(
        &'a self,
        account: &'a Did,
        space: &'a SpaceRef,
    ) -> BoxFuture<'a, Result<()>> {
        Box::pin(async move {
            let mut guard = self
                .inner
                .lock()
                .map_err(|_| SpaceError::Storage("credential cache mutex poisoned".into()))?;
            guard.remove(&(account.clone(), space.clone()));
            Ok(())
        })
    }

    fn invalidate_account<'a>(&'a self, account: &'a Did) -> BoxFuture<'a, Result<()>> {
        Box::pin(async move {
            let mut guard = self
                .inner
                .lock()
                .map_err(|_| SpaceError::Storage("credential cache mutex poisoned".into()))?;
            guard.retain(|(did, _), _| did != account);
            Ok(())
        })
    }

    fn clear(&self) -> BoxFuture<'_, Result<()>> {
        Box::pin(async move {
            let mut guard = self
                .inner
                .lock()
                .map_err(|_| SpaceError::Storage("credential cache mutex poisoned".into()))?;
            guard.clear();
            Ok(())
        })
    }
}

/// Obtains a short-lived PDS delegation token (`com.atproto.space.getDelegationToken`)
/// bound to `space` and addressed to the space's authority DID.
pub trait DelegationMinter: MaybeSend + MaybeSync {
    fn get_delegation_token<'a>(&'a self, space: &'a SpaceRef) -> BoxFuture<'a, Result<String>>;

    /// Optional account DID that this minter currently authenticates as, used for `(Did, SpaceRef)` cache scoping.
    fn account_did(&self) -> Option<Did> {
        None
    }

    /// Monotonic epoch bumped whenever backing authentication credentials change (e.g. `update_access_jwt`).
    fn credential_epoch(&self) -> u64 {
        0
    }
}

/// Exchanges `(space, cnf_did_key, delegation_token)` with the space host for a credential JWT
/// (`com.atproto.space.authorizeSpaceSync`).
pub trait CredentialExchanger: MaybeSend + MaybeSync {
    fn exchange<'a>(
        &'a self,
        space: &'a SpaceRef,
        proof_key: &'a SigningKeyPair,
        now: i64,
    ) -> BoxFuture<'a, Result<SpaceCredential>>;

    /// Optional account DID that this exchanger currently authenticates as, used for `(Did, SpaceRef)` cache scoping.
    fn account_did(&self) -> Option<Did> {
        None
    }

    /// Monotonic epoch bumped whenever backing authentication credentials change (e.g. `update_access_jwt`).
    fn credential_epoch(&self) -> u64 {
        0
    }
}

#[derive(Debug, Deserialize)]
struct XrpcErrorPayload {
    error: Option<String>,
    message: Option<String>,
}

/// Classify a failed `authorizeSpaceSync` response into a structured [`SpaceError`].
pub fn classify_authorize_space_sync_error(
    space: &SpaceRef,
    status: u16,
    body: &[u8],
) -> SpaceError {
    let parsed: Option<XrpcErrorPayload> = serde_json::from_slice(body).ok();
    let error_name = parsed.as_ref().and_then(|p| p.error.clone());
    let detail = parsed.as_ref().and_then(|p| p.message.clone());
    let space_str = space.as_str().to_owned();

    match (status, error_name.as_deref()) {
        (410, _) | (_, Some("SpaceDeleted")) => SpaceError::SpaceDeleted(space_str),
        (404, _) | (_, Some("SpaceNotFound")) => SpaceError::SpaceNotFound(space_str),
        (401, _) | (_, Some("InvalidToken" | "ExpiredToken")) => SpaceError::TokenRejected {
            space: space_str,
            detail: detail.or(error_name),
        },
        (403, _) | (_, Some("NotAuthorized" | "AuthorizationRefused")) => {
            SpaceError::AuthorizationRefused {
                space: space_str,
                detail: detail.or(error_name),
            }
        }
        (429, _) => SpaceError::TooManyRequests { retry_after: None },
        _ => SpaceError::HttpStatus {
            status,
            error: error_name,
            message: detail,
        },
    }
}

/// HTTP-backed [`CredentialExchanger`] executing `com.atproto.space.authorizeSpaceSync`
/// against the host resolved for `space.space_did()` via [`SpaceHostResolver`].
#[derive(Clone)]
pub struct HttpCredentialExchanger<M: DelegationMinter> {
    transport: SharedTransport,
    host_resolver: Arc<SpaceHostResolver>,
    delegation_minter: Arc<M>,
    notify_endpoint: Option<(Uri, Zeroizing<String>)>,
}

impl<M: DelegationMinter> core::fmt::Debug for HttpCredentialExchanger<M> {
    fn fmt(&self, f: &mut core::fmt::Formatter<'_>) -> core::fmt::Result {
        f.debug_struct("HttpCredentialExchanger")
            .field("host_resolver", &self.host_resolver)
            .field(
                "notify_endpoint",
                &self.notify_endpoint.as_ref().map(|(u, _)| u),
            )
            .finish_non_exhaustive()
    }
}

impl<M: DelegationMinter> HttpCredentialExchanger<M> {
    /// Create an HTTP credential exchanger.
    pub fn new(
        transport: SharedTransport,
        host_resolver: Arc<SpaceHostResolver>,
        delegation_minter: Arc<M>,
    ) -> Self {
        Self {
            transport,
            host_resolver,
            delegation_minter,
            notify_endpoint: None,
        }
    }

    /// Optional `notify` callback URL and token included in `authorizeSpaceSync`.
    pub fn with_notify_endpoint(mut self, endpoint: &Url, token: Option<String>) -> Result<Self> {
        let uri =
            Uri::parse(endpoint.as_str()).map_err(|e| SpaceError::InvalidUri(e.to_string()))?;
        let tok = match token {
            Some(t) => Zeroizing::new(t),
            None => Zeroizing::new(generate_jti()?),
        };
        self.notify_endpoint = Some((uri, tok));
        Ok(self)
    }

    /// Probe `com.atproto.server.describeServer` on `service_url` to distinguish a Space-capable
    /// host from a misconfigured or generic endpoint when diagnosing `authorizeSpaceSync` failures.
    pub async fn probe_describe_server(&self, service_url: &Url) -> Result<bool> {
        let mut url = service_url.clone();
        url.set_path("/xrpc/com.atproto.server.describeServer");
        url.set_query(None);
        let req = Request::builder()
            .method(Method::GET)
            .uri(url.as_str())
            .body(Bytes::new())
            .map_err(|e| SpaceError::Transport(e.to_string()))?;
        let resp = send_with_redirects(
            self.transport.as_ref(),
            req,
            &SendOptions::new(),
            RedirectPolicy::Never,
        )
        .await
        .map_err(|e| SpaceError::Transport(e.to_string()))?;
        Ok(resp.status().is_success())
    }
}

impl<M: DelegationMinter> CredentialExchanger for HttpCredentialExchanger<M> {
    fn account_did(&self) -> Option<Did> {
        self.delegation_minter.account_did()
    }

    fn credential_epoch(&self) -> u64 {
        self.delegation_minter.credential_epoch()
    }

    fn exchange<'a>(
        &'a self,
        space: &'a SpaceRef,
        proof_key: &'a SigningKeyPair,
        now: i64,
    ) -> BoxFuture<'a, Result<SpaceCredential>> {
        Box::pin(async move {
            let space_did = space.space_did().clone();
            let endpoints = self
                .host_resolver
                .resolve_authority_endpoints(&space_did, false)
                .await?;
            let delegation = self.delegation_minter.get_delegation_token(space).await?;
            let cred_key = proof_key.did_key()?;

            let mut url = endpoints.service_url.clone();
            url.set_path(&format!("/xrpc/{AUTHORIZE_SPACE_SYNC_NSID}"));
            url.set_query(None);

            let mut input = AuthorizeSpaceSyncInput::new(space.clone(), cred_key);
            input.delegation_token = Some(delegation);
            input.notify = self
                .notify_endpoint
                .as_ref()
                .map(|(u, tok)| Notify::new(u.clone(), (**tok).clone()));

            let body = serde_json::to_vec(&input)
                .map_err(|e| SpaceError::MalformedPayload(e.to_string()))?;

            let req = Request::builder()
                .method(Method::POST)
                .uri(url.as_str())
                .header(CONTENT_TYPE, "application/json")
                .body(Bytes::from(body))
                .map_err(|e| SpaceError::Transport(e.to_string()))?;

            let resp = send_with_redirects(
                self.transport.as_ref(),
                req,
                &SendOptions::new(),
                RedirectPolicy::Never,
            )
            .await
            .map_err(|e| SpaceError::Transport(e.to_string()))?;

            let status = resp.status().as_u16();
            if !(200..300).contains(&status) {
                return Err(classify_authorize_space_sync_error(
                    space,
                    status,
                    resp.body(),
                ));
            }
            let output: AuthorizeSpaceSyncOutput = serde_json::from_slice(resp.body())
                .map_err(|e| SpaceError::MalformedPayload(e.to_string()))?;

            SpaceCredential::from_verified_jwt(
                output.credential,
                proof_key.clone(),
                space,
                None,
                now,
                self.host_resolver.as_ref(),
            )
            .await
        })
    }
}

trait InvalidationCallback: Fn() + MaybeSend + MaybeSync {}
impl<F: Fn() + MaybeSend + MaybeSync> InvalidationCallback for F {}

/// Fetches a delegation token from the user's PDS via `com.atproto.space.getDelegationToken`.
pub struct PdsDelegationMinter {
    transport: SharedTransport,
    pds_url: Url,
    account_did: Mutex<Option<Did>>,
    access_jwt: Mutex<Zeroizing<String>>,
    epoch: AtomicU64,
    on_access_jwt_update: Mutex<Option<Arc<dyn InvalidationCallback>>>,
}

impl core::fmt::Debug for PdsDelegationMinter {
    fn fmt(&self, f: &mut core::fmt::Formatter<'_>) -> core::fmt::Result {
        f.debug_struct("PdsDelegationMinter")
            .field("pds_url", &self.pds_url)
            .field(
                "account_did",
                &self.account_did.lock().ok().and_then(|g| g.clone()),
            )
            .finish_non_exhaustive()
    }
}

impl PdsDelegationMinter {
    pub fn new(transport: SharedTransport, pds_url: Url, access_jwt: String) -> Self {
        Self {
            transport,
            pds_url,
            account_did: Mutex::new(None),
            access_jwt: Mutex::new(Zeroizing::new(access_jwt)),
            epoch: AtomicU64::new(0),
            on_access_jwt_update: Mutex::new(None),
        }
    }

    /// Create a PDS delegation minter bound to an explicit account DID for `(Did, SpaceRef)` cache scoping.
    pub fn new_for_account(
        transport: SharedTransport,
        pds_url: Url,
        account_did: Did,
        access_jwt: String,
    ) -> Self {
        Self {
            transport,
            pds_url,
            account_did: Mutex::new(Some(account_did)),
            access_jwt: Mutex::new(Zeroizing::new(access_jwt)),
            epoch: AtomicU64::new(0),
            on_access_jwt_update: Mutex::new(None),
        }
    }

    #[must_use]
    pub fn with_account_did(self, account_did: Did) -> Self {
        if let Ok(mut guard) = self.account_did.lock() {
            *guard = Some(account_did);
        }
        self
    }

    /// Attach an optional callback invoked whenever [`Self::update_access_jwt`] or
    /// [`Self::update_session`] updates the backing PDS bearer token (for example, to eagerly
    /// clear an external [`CredentialCache`]).
    pub fn set_invalidation_hook<F>(&self, hook: F)
    where
        F: Fn() + MaybeSend + MaybeSync + 'static,
    {
        if let Ok(mut guard) = self.on_access_jwt_update.lock() {
            *guard = Some(Arc::new(hook));
        }
    }

    /// Replace the backing PDS bearer JWT (zeroizing the previous value), bump the credential
    /// epoch so any attached [`SpaceCredentialManager`] invalidates cached credentials, and invoke
    /// any registered invalidation hook.
    pub fn update_access_jwt(&self, jwt: String) {
        if let Ok(mut guard) = self.access_jwt.lock() {
            *guard = Zeroizing::new(jwt);
        }
        self.epoch.fetch_add(1, Ordering::SeqCst);
        let hook = self
            .on_access_jwt_update
            .lock()
            .ok()
            .and_then(|g| g.clone());
        if let Some(cb) = hook {
            cb();
        }
    }

    /// Replace both the active account DID and PDS bearer JWT, bumping the credential epoch and
    /// triggering invalidation.
    pub fn update_session(&self, account_did: Option<Did>, jwt: String) {
        if let Ok(mut guard) = self.account_did.lock() {
            *guard = account_did;
        }
        self.update_access_jwt(jwt);
    }
}

impl DelegationMinter for PdsDelegationMinter {
    fn account_did(&self) -> Option<Did> {
        self.account_did.lock().ok().and_then(|g| g.clone())
    }

    fn credential_epoch(&self) -> u64 {
        self.epoch.load(Ordering::SeqCst)
    }

    fn get_delegation_token<'a>(&'a self, space: &'a SpaceRef) -> BoxFuture<'a, Result<String>> {
        Box::pin(async move {
            let mut url = self.pds_url.clone();
            url.set_path(&format!("/xrpc/{GET_DELEGATION_TOKEN_NSID}"));
            url.query_pairs_mut().append_pair("space", space.as_str());

            let access = self
                .access_jwt
                .lock()
                .map_err(|_| SpaceError::Storage("access jwt mutex poisoned".into()))?
                .clone();
            let bearer = Zeroizing::new(format!("Bearer {}", access.as_str()));
            let mut auth_header = HeaderValue::from_str(&bearer)
                .map_err(|e| SpaceError::MalformedHeader(format!("invalid bearer token: {e}")))?;
            auth_header.set_sensitive(true);

            let req = Request::builder()
                .method(Method::GET)
                .uri(url.as_str())
                .header(http::header::AUTHORIZATION, auth_header)
                .body(Bytes::new())
                .map_err(|e| SpaceError::Transport(e.to_string()))?;

            let resp = send_with_redirects(
                self.transport.as_ref(),
                req,
                &SendOptions::new(),
                RedirectPolicy::Never,
            )
            .await
            .map_err(|e| SpaceError::Transport(e.to_string()))?;

            let status = resp.status().as_u16();
            if !(200..300).contains(&status) {
                return Err(classify_authorize_space_sync_error(
                    space,
                    status,
                    resp.body(),
                ));
            }
            let out: GetDelegationTokenOutput = serde_json::from_slice(resp.body())
                .map_err(|e| SpaceError::MalformedPayload(e.to_string()))?;
            Ok(out.token)
        })
    }
}

type ManagerCacheKey = (Option<Did>, SpaceRef);

#[derive(Default)]
struct ManagerState {
    cache: HashMap<ManagerCacheKey, SpaceCredential>,
    generations: HashMap<ManagerCacheKey, u64>,
    global_generation: u64,
    locks: HashMap<ManagerCacheKey, Arc<AsyncMutex<()>>>,
    in_flight: HashMap<ManagerCacheKey, usize>,
    last_exchanger_epoch: u64,
}

impl ManagerState {
    fn sync_epoch(&mut self, current_epoch: u64) {
        if current_epoch != self.last_exchanger_epoch {
            self.last_exchanger_epoch = current_epoch;
            self.cache.clear();
            self.global_generation = self.global_generation.saturating_add(1);
            self.prune_all_idle();
        }
    }

    fn prune_if_idle(&mut self, key: &ManagerCacheKey) {
        if self.in_flight.get(key).copied().unwrap_or(0) == 0 {
            if self
                .locks
                .get(key)
                .is_some_and(|lock| Arc::strong_count(lock) == 1)
            {
                self.locks.remove(key);
            }
            self.generations.remove(key);
        }
    }

    fn prune_all_idle(&mut self) {
        let in_flight = &self.in_flight;
        self.locks.retain(|k, lock| {
            in_flight.get(k).copied().unwrap_or(0) > 0 || Arc::strong_count(lock) > 1
        });
        self.generations
            .retain(|k, _| in_flight.get(k).copied().unwrap_or(0) > 0);
    }
}

struct IdleKeyPruneGuard<'a> {
    state: &'a Mutex<ManagerState>,
    key: ManagerCacheKey,
}

impl Drop for IdleKeyPruneGuard<'_> {
    fn drop(&mut self) {
        if let Ok(mut guard) = self.state.lock() {
            guard.prune_if_idle(&self.key);
        }
    }
}

struct InFlightGuard<'a> {
    state: &'a Mutex<ManagerState>,
    key: ManagerCacheKey,
}

impl Drop for InFlightGuard<'_> {
    fn drop(&mut self) {
        if let Ok(mut guard) = self.state.lock()
            && let Some(count) = guard.in_flight.get_mut(&self.key)
        {
            if *count <= 1 {
                guard.in_flight.remove(&self.key);
            } else {
                *count -= 1;
            }
        }
    }
}

fn is_credential_revoked_response(status: StatusCode, body: &[u8]) -> bool {
    if status != StatusCode::UNAUTHORIZED {
        return false;
    }
    let parsed: Option<XrpcErrorPayload> = serde_json::from_slice(body).ok();
    parsed.as_ref().and_then(|p| p.error.as_deref()) == Some(CREDENTIAL_REVOKED_ERROR_NAME)
}

fn credentials_match(a: &SpaceCredential, b: &SpaceCredential) -> bool {
    constant_time_eq(a.jwt.as_bytes(), b.jwt.as_bytes()) && a.jti == b.jti && a.cnf_kid == b.cnf_kid
}

/// Manages proof-of-possession space credentials with `(Did, SpaceRef)` account scoping,
/// single-flight coalescing, generation-tracked invalidation, idle lock/generation pruning,
/// and configured archive/blob byte limits.
pub struct SpaceCredentialManager<E: CredentialExchanger> {
    exchanger: Arc<E>,
    account_did: Option<Did>,
    state: Mutex<ManagerState>,
    max_archive_bytes: usize,
    max_blob_bytes: usize,
}

impl<E: CredentialExchanger + core::fmt::Debug> core::fmt::Debug for SpaceCredentialManager<E> {
    fn fmt(&self, f: &mut core::fmt::Formatter<'_>) -> core::fmt::Result {
        f.debug_struct("SpaceCredentialManager")
            .field("exchanger", &self.exchanger)
            .field("account_did", &self.account_did)
            .field("max_archive_bytes", &self.max_archive_bytes)
            .field("max_blob_bytes", &self.max_blob_bytes)
            .finish_non_exhaustive()
    }
}

impl<E: CredentialExchanger> SpaceCredentialManager<E> {
    /// Create a manager with default archive (5 MiB) and blob (50 MiB) limits.
    pub fn new(exchanger: Arc<E>) -> Self {
        let initial_epoch = exchanger.credential_epoch();
        Self {
            exchanger,
            account_did: None,
            state: Mutex::new(ManagerState {
                last_exchanger_epoch: initial_epoch,
                ..ManagerState::default()
            }),
            max_archive_bytes: DEFAULT_MAX_ARCHIVE_BYTES,
            max_blob_bytes: DEFAULT_MAX_BLOB_BYTES,
        }
    }

    /// Create a manager explicitly scoped to `account_did` for `(Did, SpaceRef)` cache isolation.
    pub fn for_account(account_did: Did, exchanger: Arc<E>) -> Self {
        let mut mgr = Self::new(exchanger);
        mgr.account_did = Some(account_did);
        mgr
    }

    #[must_use]
    pub fn with_account_did(mut self, account_did: Did) -> Self {
        self.account_did = Some(account_did);
        self
    }

    #[must_use]
    pub fn with_max_archive_bytes(mut self, max: usize) -> Self {
        self.max_archive_bytes = max;
        self
    }

    #[must_use]
    pub fn with_max_blob_bytes(mut self, max: usize) -> Self {
        self.max_blob_bytes = max;
        self
    }

    pub fn max_archive_bytes(&self) -> usize {
        self.max_archive_bytes
    }

    pub fn max_blob_bytes(&self) -> usize {
        self.max_blob_bytes
    }

    /// Current `(locks.len(), generations.len())` counts for observability and leak testing.
    pub fn lock_and_generation_counts(&self) -> (usize, usize) {
        self.state
            .lock()
            .map_or((0, 0), |g| (g.locks.len(), g.generations.len()))
    }

    fn effective_account(&self, explicit: Option<&Did>) -> Option<Did> {
        explicit
            .cloned()
            .or_else(|| self.account_did.clone())
            .or_else(|| self.exchanger.account_did())
    }

    /// Retrieve a valid credential for `space`, coalescing concurrent refreshes into one exchange.
    pub async fn credential(
        &self,
        space: &SpaceRef,
        force_refresh: bool,
        now: i64,
    ) -> Result<SpaceCredential> {
        self.credential_scoped(None, space, force_refresh, now)
            .await
    }

    /// Retrieve a valid credential scoped explicitly to `(account_did, space)`.
    pub async fn credential_for_account(
        &self,
        account_did: &Did,
        space: &SpaceRef,
        force_refresh: bool,
        now: i64,
    ) -> Result<SpaceCredential> {
        self.credential_scoped(Some(account_did), space, force_refresh, now)
            .await
    }

    async fn credential_scoped(
        &self,
        explicit_account: Option<&Did>,
        space: &SpaceRef,
        force_refresh: bool,
        now: i64,
    ) -> Result<SpaceCredential> {
        let key: ManagerCacheKey = (self.effective_account(explicit_account), space.clone());

        // Dropped LAST (after `_in_flight_guard`, `_flight`, and `space_lock`) so idle locks and
        // generations are pruned cleanly even on error or future cancellation.
        let _prune_guard = IdleKeyPruneGuard {
            state: &self.state,
            key: key.clone(),
        };

        let space_lock = {
            let mut guard = self
                .state
                .lock()
                .map_err(|_| SpaceError::Storage("credential manager mutex poisoned".into()))?;
            guard.sync_epoch(self.exchanger.credential_epoch());
            if !force_refresh
                && let Some(cached) = guard.cache.get(&key)
                && !cached.needs_refresh(now)
            {
                return Ok(cached.clone());
            }
            guard
                .locks
                .entry(key.clone())
                .or_insert_with(|| Arc::new(AsyncMutex::new(())))
                .clone()
        };

        let _flight = space_lock.lock().await;

        let (start_gen, start_global, start_epoch, _in_flight_guard) = {
            let mut guard = self
                .state
                .lock()
                .map_err(|_| SpaceError::Storage("credential manager mutex poisoned".into()))?;
            let cur_epoch = self.exchanger.credential_epoch();
            guard.sync_epoch(cur_epoch);
            if !force_refresh
                && let Some(cached) = guard.cache.get(&key)
                && !cached.needs_refresh(now)
            {
                return Ok(cached.clone());
            }
            *guard.in_flight.entry(key.clone()).or_insert(0) += 1;
            (
                guard.generations.get(&key).copied().unwrap_or(0),
                guard.global_generation,
                cur_epoch,
                InFlightGuard {
                    state: &self.state,
                    key: key.clone(),
                },
            )
        };

        let proof_key = SigningKeyPair::generate_p256()?;
        let cred = self.exchanger.exchange(space, &proof_key, now).await?;

        // Enforce TTL & clock bounds before caching (prevents exp = i64::MAX cache pinning).
        let lifetime = cred.expires_at.saturating_sub(cred.issued_at);
        if cred.expires_at <= cred.issued_at {
            return Err(SpaceError::MalformedPayload(
                "credential exp must be greater than iat".into(),
            ));
        }
        if lifetime > MAX_CREDENTIAL_LIFETIME_SECS {
            return Err(SpaceError::TokenLifetimeTooLong {
                lifetime,
                max: MAX_CREDENTIAL_LIFETIME_SECS,
            });
        }
        if cred.issued_at > now.saturating_add(CLOCK_SKEW_SECS) {
            return Err(SpaceError::TokenNotYetValid {
                now,
                iat: cred.issued_at,
            });
        }
        if cred.expires_at <= now.saturating_sub(CLOCK_SKEW_SECS) {
            return Err(SpaceError::TokenExpired {
                now,
                exp: cred.expires_at,
            });
        }

        let mut guard = self
            .state
            .lock()
            .map_err(|_| SpaceError::Storage("credential manager mutex poisoned".into()))?;
        let end_epoch = self.exchanger.credential_epoch();
        guard.sync_epoch(end_epoch);
        let cur_gen = guard.generations.get(&key).copied().unwrap_or(0);
        if cur_gen != start_gen
            || guard.global_generation != start_global
            || end_epoch != start_epoch
        {
            return Err(SpaceError::InvalidationDuringExchange);
        }
        guard.cache.insert(key, cred.clone());
        Ok(cred)
    }

    /// Immediately evict `space`'s credential (for the active account) and invalidate any
    /// in-flight exchange for it.
    pub fn invalidate(&self, space: &SpaceRef) {
        let key: ManagerCacheKey = (self.effective_account(None), space.clone());
        self.invalidate_key(&key);
    }

    /// Immediately evict the `(account_did, space)` entry and invalidate any in-flight exchange.
    pub fn invalidate_for_account(&self, account_did: &Did, space: &SpaceRef) {
        let key: ManagerCacheKey = (Some(account_did.clone()), space.clone());
        self.invalidate_key(&key);
    }

    /// Immediately evict all cached credentials belonging to `account_did`.
    pub fn invalidate_account(&self, account_did: &Did) {
        if let Ok(mut guard) = self.state.lock() {
            guard
                .cache
                .retain(|(acct, _), _| acct.as_ref() != Some(account_did));
            let active_keys: Vec<ManagerCacheKey> = guard
                .in_flight
                .keys()
                .filter(|(acct, _)| acct.as_ref() == Some(account_did))
                .cloned()
                .collect();
            for key in active_keys {
                let gen_ref = guard.generations.entry(key).or_insert(0);
                *gen_ref = gen_ref.saturating_add(1);
            }
            guard.prune_all_idle();
        }
    }

    fn invalidate_key(&self, key: &ManagerCacheKey) {
        if let Ok(mut guard) = self.state.lock() {
            guard.cache.remove(key);
            if guard.in_flight.get(key).copied().unwrap_or(0) > 0 {
                let gen_ref = guard.generations.entry(key.clone()).or_insert(0);
                *gen_ref = gen_ref.saturating_add(1);
            } else {
                guard.prune_if_idle(key);
            }
        }
    }

    /// Evict `cred`'s cached entry only if `cred` is still the currently cached credential.
    ///
    /// Unlike [`Self::invalidate`], stale or already-replaced credentials never evict a newer
    /// cached credential and never abort an already in-flight refresh with
    /// [`SpaceError::InvalidationDuringExchange`]. Returns `true` if `cred` was removed.
    pub fn invalidate_if_credential_matches(&self, cred: &SpaceCredential) -> bool {
        if let Ok(mut guard) = self.state.lock() {
            let matched_key = guard
                .cache
                .iter()
                .find(|((_, sp), cached)| sp == &cred.space && credentials_match(cached, cred))
                .map(|(k, _)| k.clone());
            if let Some(key) = matched_key {
                guard.cache.remove(&key);
                guard.prune_if_idle(&key);
                return true;
            }
        }
        false
    }

    /// Immediately evict all cached credentials and invalidate all in-flight exchanges.
    pub fn invalidate_all(&self) {
        if let Ok(mut guard) = self.state.lock() {
            guard.cache.clear();
            guard.global_generation = guard.global_generation.saturating_add(1);
            guard.prune_all_idle();
        }
    }

    /// Evict `space`'s cached credential when a response reports `401 CredentialRevoked`.
    /// Returns `true` if eviction occurred.
    pub fn evict_if_revoked(&self, space: &SpaceRef, status: StatusCode, body: &[u8]) -> bool {
        if is_credential_revoked_response(status, body) {
            self.invalidate(space);
            return true;
        }
        false
    }

    /// Handle a `401 CredentialRevoked` response for a specific `cred`.
    ///
    /// Evicts the cached credential only when `cred` still matches the cached entry, preserving
    /// any replacement credential or in-flight refresh started by another concurrent request.
    /// Returns `true` whenever the response represents `401 CredentialRevoked` so the caller
    /// knows it may retry with the current/refreshed credential.
    pub fn evict_credential_if_revoked(
        &self,
        cred: &SpaceCredential,
        status: StatusCode,
        body: &[u8],
    ) -> bool {
        if !is_credential_revoked_response(status, body) {
            return false;
        }
        let _ = self.invalidate_if_credential_matches(cred);
        true
    }

    /// Build RFC 9421 signed request headers for a target `request_url`.
    pub async fn sign_request(
        &self,
        space: &SpaceRef,
        request_url: &Url,
        explicit_server_did: Option<&Did>,
        force_refresh: bool,
        now: i64,
        nonce: Option<&str>,
    ) -> Result<(SpaceCredential, SpaceRequestHeaders)> {
        let cred = self.credential(space, force_refresh, now).await?;
        let aud = derive_audience(request_url, explicit_server_did.or(cred.pds_did.as_ref()))?;
        let headers =
            sign_credential_request(&cred.jwt, &cred.proof_key, aud.as_str(), now, nonce)?;
        Ok((cred, headers))
    }

    /// Execute an HTTP request signed with RFC 9421 space credential headers, automatically
    /// evicting and retrying once if the server returns `401 CredentialRevoked`.
    #[allow(clippy::too_many_arguments)]
    pub async fn send_signed_request(
        &self,
        transport: &SharedTransport,
        space: &SpaceRef,
        method: Method,
        url: &Url,
        explicit_server_did: Option<&Did>,
        extra_headers: &HeaderMap,
        body: Bytes,
        now: i64,
        nonce: Option<&str>,
    ) -> Result<Response<Bytes>> {
        for attempt in 0..2 {
            let fresh_nonce = match nonce {
                Some(_) => None,
                None => Some(generate_jti()?),
            };
            let (cred, sig_headers) = self
                .sign_request(
                    space,
                    url,
                    explicit_server_did,
                    false,
                    now,
                    nonce.or(fresh_nonce.as_deref()),
                )
                .await?;
            let mut merged = extra_headers.clone();
            sig_headers.apply_to_header_map(&mut merged)?;

            let mut builder = Request::builder().method(method.clone()).uri(url.as_str());
            if let Some(h) = builder.headers_mut() {
                *h = merged;
            }
            let req = builder
                .body(body.clone())
                .map_err(|e| SpaceError::Transport(e.to_string()))?;

            let resp = send_with_redirects(
                transport.as_ref(),
                req,
                &SendOptions::new(),
                RedirectPolicy::Never,
            )
            .await
            .map_err(|e| SpaceError::Transport(e.to_string()))?;

            if attempt == 0 && self.evict_credential_if_revoked(&cred, resp.status(), resp.body()) {
                continue;
            }
            return Ok(resp);
        }
        unreachable!("loop returns on attempt 0 or 1")
    }
}

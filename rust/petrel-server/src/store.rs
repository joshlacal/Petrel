use std::cmp::Reverse;
use std::collections::{BinaryHeap, HashMap, VecDeque};
use std::fmt;
use std::sync::Arc;

use async_lock::Mutex;
use petrel::rt::{BoxFuture, MaybeSend, MaybeSync};
use zeroize::Zeroize as _;

use crate::dpop::OAuthDpopReplayChecker;
use crate::error::OAuthServerError;
use crate::lexicon::{OAuthPendingScopeUpgrade, OAuthPinnedPermissionSet, OAuthScopeDescription};
use crate::support::{ConstantTime, OAuthPkce};

/// Whether a grant is bound directly to a DID or to an explicit device-scoped sub-account.
#[derive(Debug, Clone, PartialEq, Eq)]
pub enum OAuthGrantBinding {
    /// Standard AT Protocol user session identified by `did`.
    Subject { did: String },
    /// Account-bound grant identified by `(device_id, account_id, did)`.
    DeviceAccount {
        device_id: String,
        account_id: String,
        did: String,
    },
}

impl OAuthGrantBinding {
    /// Subject DID for either binding variant.
    pub fn did(&self) -> &str {
        match self {
            Self::Subject { did } | Self::DeviceAccount { did, .. } => did,
        }
    }
}

/// RFC 9207 / OAuth 2.1 authorization response delivery mode.
#[derive(Debug, Clone, Copy, PartialEq, Eq, Default)]
pub enum OAuthResponseMode {
    #[default]
    Query,
    Fragment,
}

impl OAuthResponseMode {
    /// Wire parameter spelling (`"query"` or `"fragment"`).
    pub const fn as_str(self) -> &'static str {
        match self {
            Self::Query => "query",
            Self::Fragment => "fragment",
        }
    }

    /// Parses a `response_mode` parameter.
    pub fn parse(value: &str) -> Result<Self, OAuthServerError> {
        match value {
            "query" => Ok(Self::Query),
            "fragment" => Ok(Self::Fragment),
            _ => Err(OAuthServerError::Malformed(
                "unsupported response_mode".into(),
            )),
        }
    }
}

/// Stored record for a Pushed Authorization Request (PAR, RFC 9126).
#[derive(Debug, Clone, PartialEq, Eq)]
pub struct OAuthPushedAuthorizationRequest {
    pub request_uri_digest: Vec<u8>,
    pub client_id: String,
    pub redirect_uri: String,
    pub scope: String,
    /// Concrete expanded scopes captured at PAR admission time (`None` when identical to `scope` with no `include:`).
    pub expanded_scope: Option<String>,
    /// Pinned `include:` permission-set metadata (including Lexicon CIDs) captured at PAR time.
    pub permission_sets: Vec<OAuthPinnedPermissionSet>,
    pub code_challenge: String,
    pub state: Option<String>,
    pub response_mode: OAuthResponseMode,
    pub dpop_jkt: Option<String>,
    pub login_hint: Option<String>,
    pub created_at_secs: i64,
    pub expires_at_secs: i64,
}

/// Pending CSRF-protected interactive browser consent state after `/oauth/authorize` GET.
#[derive(Debug, Clone, PartialEq, Eq)]
pub struct OAuthBrowserFlowRecord {
    pub flow_id_digest: Vec<u8>,
    pub csrf_token_digest: Vec<u8>,
    pub client_id: String,
    pub redirect_uri: String,
    pub scope: String,
    /// Concrete expanded scopes snapshotted at consent display time.
    pub expanded_scope: Option<String>,
    /// Human-readable scope descriptions snapshotted at consent display time (reused on retry).
    pub scope_descriptions: Vec<OAuthScopeDescription>,
    /// Pinned `include:` permission-set metadata (including Lexicon CIDs) shown at consent time.
    pub permission_sets: Vec<OAuthPinnedPermissionSet>,
    pub code_challenge: String,
    pub state: Option<String>,
    pub response_mode: OAuthResponseMode,
    pub dpop_jkt: Option<String>,
    pub login_hint: Option<String>,
    /// Creation time; drives capacity sweeps and oldest-first eviction in bounded stores.
    pub created_at_secs: i64,
    pub expires_at_secs: i64,
}

/// Single-use authorization code issued after user authentication/consent.
#[derive(Debug, Clone, PartialEq, Eq)]
pub struct OAuthAuthorizationCode {
    pub code_digest: Vec<u8>,
    pub client_id: String,
    pub redirect_uri: String,
    pub scope: String,
    /// Concrete expanded scopes frozen at consent approval time.
    pub expanded_scope: Option<String>,
    /// Pinned `include:` permission-set metadata (including Lexicon CIDs) frozen at consent time.
    pub permission_sets: Vec<OAuthPinnedPermissionSet>,
    pub code_challenge: String,
    pub dpop_jkt: Option<String>,
    pub binding: OAuthGrantBinding,
    pub session_id: String,
    pub created_at_secs: i64,
    pub expires_at_secs: i64,
}

/// Keyed digests for newly issued or rotated token pairs.
#[derive(Debug, Clone, PartialEq, Eq)]
pub struct OAuthIssuedTokenDigests {
    pub access_token_digest: Vec<u8>,
    pub refresh_token_digest: Vec<u8>,
    pub refresh_token_generation: u64,
}

/// Persisted OAuth 2.1 grant session with refresh-token rotation tracking.
#[derive(Debug, Clone, PartialEq, Eq)]
pub struct OAuthSession {
    pub session_id: String,
    pub client_id: String,
    pub scope: String,
    /// Consent/refresh-time concrete expanded scopes enforced by resource servers without live re-resolution.
    pub expanded_scope: Option<String>,
    /// Pinned `include:` permission-set Lexicon metadata (including CIDs) for audit & connected-apps UI.
    pub permission_sets: Vec<OAuthPinnedPermissionSet>,
    /// Pending incremental permissions detected on refresh under `IncludeRefreshGrowthPolicy::RequireReconsent`.
    pub pending_scope_upgrade: Option<OAuthPendingScopeUpgrade>,
    /// Unix timestamp of the most recent refresh-time permission change (for connected-apps UI).
    pub permissions_updated_at_secs: Option<i64>,
    pub dpop_jkt: Option<String>,
    pub binding: OAuthGrantBinding,
    pub access_token_digest: Vec<u8>,
    pub refresh_token_digest: Option<Vec<u8>>,
    pub previous_refresh_token_digest: Option<Vec<u8>>,
    pub refresh_token_generation: u64,
    pub access_token_expires_at_secs: i64,
    pub created_at_secs: i64,
    pub expires_at_secs: i64,
    /// Optional absolute session expiration from `created_at_secs` (never extended by refresh rotation).
    pub hard_expires_at_secs: Option<i64>,
    pub revoked_at_secs: Option<i64>,
}

impl OAuthSession {
    /// True if the session has not been revoked and has not reached `expires_at_secs` or `hard_expires_at_secs`.
    pub fn is_active_at(&self, now_secs: i64) -> bool {
        self.revoked_at_secs.is_none()
            && now_secs < self.expires_at_secs
            && self.hard_expires_at_secs.is_none_or(|hard| now_secs < hard)
    }

    /// True if the current access token digest matches and is still valid at `now_secs`.
    pub fn is_access_token_active_at(&self, now_secs: i64) -> bool {
        self.is_active_at(now_secs) && now_secs < self.access_token_expires_at_secs
    }
}

/// Result of an atomic refresh-token rotation check and update.
#[derive(Clone, PartialEq, Eq)]
pub enum OAuthRefreshRotationResult {
    /// Refresh succeeded and updated session (plus optional atomically minted JWT access token) is returned.
    Rotated {
        session: Box<OAuthSession>,
        issued_access_token: Option<String>,
    },
    /// A previously rotated refresh token was replayed; the entire session has been revoked.
    ReplayDetected,
    /// No session matched the presented refresh token digest.
    NotFound,
    /// Session belongs to a different `client_id`.
    ClientMismatch,
    /// Session was already revoked.
    Revoked,
    /// Session expired.
    Expired,
}

impl fmt::Debug for OAuthRefreshRotationResult {
    fn fmt(&self, f: &mut fmt::Formatter<'_>) -> fmt::Result {
        match self {
            Self::Rotated {
                session,
                issued_access_token,
            } => f
                .debug_struct("Rotated")
                .field("session", session)
                .field(
                    "issued_access_token",
                    &issued_access_token.as_ref().map(|_| "<redacted>"),
                )
                .finish(),
            Self::ReplayDetected => f.write_str("ReplayDetected"),
            Self::NotFound => f.write_str("NotFound"),
            Self::ClientMismatch => f.write_str("ClientMismatch"),
            Self::Revoked => f.write_str("Revoked"),
            Self::Expired => f.write_str("Expired"),
        }
    }
}

impl Drop for OAuthRefreshRotationResult {
    fn drop(&mut self) {
        if let Self::Rotated {
            issued_access_token: Some(token),
            ..
        } = self
        {
            token.zeroize();
        }
    }
}

/// Replay protection namespace preventing cross-domain collisions.
#[derive(Debug, Clone, Copy, PartialEq, Eq, PartialOrd, Ord, Hash)]
pub enum OAuthReplayNamespace {
    DpopProof,
    ClientAssertion,
    ServiceAuth,
}

/// Cached client metadata entry supporting RFC 9111 / stale-while-revalidate semantics.
#[derive(Debug, Clone, PartialEq, Eq)]
pub struct OAuthCachedClientMetadata {
    pub client_id: String,
    pub raw_json: Vec<u8>,
    pub fetched_at_secs: i64,
    pub expires_at_secs: i64,
    pub stale_until_secs: i64,
    pub etag: Option<String>,
}

/// Device-scoped account record stored for `create_or_get_device_account` flows.
#[derive(Debug, Clone, PartialEq, Eq)]
pub struct OAuthDeviceAccount {
    pub device_id: String,
    pub account_id: String,
    pub did: String,
    pub created_at_secs: i64,
}

/// Cached resolved lexicon permission-set document.
#[derive(Debug, Clone, PartialEq, Eq)]
pub struct OAuthCachedLexicon {
    pub nsid: String,
    pub source_did: Option<String>,
    pub raw_json: Vec<u8>,
    pub cid: Option<String>,
    pub fetched_at_secs: i64,
    pub expires_at_secs: i64,
    pub stale_until_secs: i64,
}

/// Storage for Pushed Authorization Requests (`urn:ietf:params:oauth:request_uri:...`).
pub trait OAuthRequestStore: MaybeSend + MaybeSync {
    fn store_pushed_request(
        &self,
        record: OAuthPushedAuthorizationRequest,
    ) -> BoxFuture<'_, Result<(), OAuthServerError>>;

    fn consume_pushed_request(
        &self,
        request_uri_digest: &[u8],
        now_secs: i64,
    ) -> BoxFuture<'_, Result<Option<OAuthPushedAuthorizationRequest>, OAuthServerError>>;
}

/// Storage for interactive CSRF-protected authorization browser sessions.
pub trait OAuthBrowserSessionStore: MaybeSend + MaybeSync {
    fn store_browser_flow(
        &self,
        record: OAuthBrowserFlowRecord,
    ) -> BoxFuture<'_, Result<(), OAuthServerError>>;

    fn consume_browser_flow(
        &self,
        flow_id_digest: &[u8],
        now_secs: i64,
    ) -> BoxFuture<'_, Result<Option<OAuthBrowserFlowRecord>, OAuthServerError>>;
}

/// Outcome of consuming a single-use authorization code.
#[derive(Debug, Clone, PartialEq, Eq)]
pub enum OAuthCodeConsumeResult {
    /// First redemption of an active authorization code.
    Consumed(Box<OAuthAuthorizationCode>),
    /// Code was already consumed previously with matching bindings; the store revoked its bound session.
    Replayed,
    /// Presented `client_id`, `redirect_uri`, `dpop_jkt`, or PKCE verifier did not match the code.
    BindingMismatch,
    /// Code was unknown or already expired before redemption.
    NotFound,
}

/// Bindings validated atomically before consuming or marking an authorization code spent.
#[derive(Clone, Copy)]
pub struct ConsumeAuthorizationCodeParams<'a> {
    pub code_digest: &'a [u8],
    pub client_id: &'a str,
    pub redirect_uri: &'a str,
    pub dpop_jkt: &'a str,
    pub code_verifier: &'a str,
    pub now_secs: i64,
}

impl fmt::Debug for ConsumeAuthorizationCodeParams<'_> {
    fn fmt(&self, f: &mut fmt::Formatter<'_>) -> fmt::Result {
        f.debug_struct("ConsumeAuthorizationCodeParams")
            .field("code_digest", &"<redacted>")
            .field("client_id", &self.client_id)
            .field("redirect_uri", &self.redirect_uri)
            .field("dpop_jkt", &self.dpop_jkt)
            .field("code_verifier", &"<redacted>")
            .field("now_secs", &self.now_secs)
            .finish()
    }
}

/// Single-use authorization code store.
pub trait OAuthCodeStore: MaybeSend + MaybeSync {
    fn store_authorization_code(
        &self,
        record: OAuthAuthorizationCode,
    ) -> BoxFuture<'_, Result<(), OAuthServerError>>;

    fn consume_authorization_code<'a>(
        &'a self,
        params: ConsumeAuthorizationCodeParams<'a>,
    ) -> BoxFuture<'a, Result<OAuthCodeConsumeResult, OAuthServerError>>;
}

/// Access token and digest minted atomically inside refresh rotation.
#[derive(Clone, PartialEq, Eq)]
pub struct OAuthMintedAccessToken {
    pub token: String,
    pub digest: Vec<u8>,
}

impl fmt::Debug for OAuthMintedAccessToken {
    fn fmt(&self, f: &mut fmt::Formatter<'_>) -> fmt::Result {
        f.debug_struct("OAuthMintedAccessToken")
            .field("token", &"<redacted>")
            .field("digest_len", &self.digest.len())
            .finish()
    }
}

impl Drop for OAuthMintedAccessToken {
    fn drop(&mut self) {
        self.token.zeroize();
        self.digest.zeroize();
    }
}

/// Callback minting a session-bound access token inside [`OAuthTokenStore::rotate_refresh_token`].
pub trait OAuthAccessTokenMinting: MaybeSend + MaybeSync {
    fn mint_access_token_for_rotation(
        &self,
        session: &OAuthSession,
    ) -> Result<OAuthMintedAccessToken, OAuthServerError>;
}

/// Updated expanded-scope & permission-set metadata applied atomically during refresh rotation.
#[derive(Debug, Clone, PartialEq, Eq)]
pub struct OAuthRefreshedScopeUpdate {
    pub expanded_scope: Option<String>,
    pub permission_sets: Vec<OAuthPinnedPermissionSet>,
    pub pending_scope_upgrade: Option<OAuthPendingScopeUpgrade>,
    pub permissions_updated_at_secs: Option<i64>,
}

/// Parameters for rotating a refresh token atomically.
#[derive(Clone)]
pub struct RotateRefreshTokenParams<'a> {
    pub presented_refresh_digest: &'a [u8],
    pub client_id: &'a str,
    pub dpop_jkt: &'a str,
    pub next_access_digest: Vec<u8>,
    pub next_refresh_digest: Vec<u8>,
    pub next_access_expires_at_secs: i64,
    pub next_session_expires_at_secs: i64,
    pub now_secs: i64,
    /// Optional atomic access-token minter (used for `at+jwt` tokens binding session claims).
    pub access_token_minter: Option<&'a dyn OAuthAccessTokenMinting>,
    /// Optional refresh-time re-expanded `include:` permission-set update applied before minting.
    pub refreshed_scope_update: Option<OAuthRefreshedScopeUpdate>,
}

impl std::fmt::Debug for RotateRefreshTokenParams<'_> {
    fn fmt(&self, f: &mut std::fmt::Formatter<'_>) -> std::fmt::Result {
        f.debug_struct("RotateRefreshTokenParams")
            .field("client_id", &self.client_id)
            .field("now_secs", &self.now_secs)
            .field("has_minter", &self.access_token_minter.is_some())
            .finish_non_exhaustive()
    }
}

/// Storage for active OAuth sessions, refresh rotation, and token revocation.
pub trait OAuthTokenStore: MaybeSend + MaybeSync {
    fn store_session(&self, session: OAuthSession) -> BoxFuture<'_, Result<(), OAuthServerError>>;

    fn lookup_by_access_token_digest(
        &self,
        digest: &[u8],
    ) -> BoxFuture<'_, Result<Option<OAuthSession>, OAuthServerError>>;

    fn lookup_session(
        &self,
        session_id: &str,
    ) -> BoxFuture<'_, Result<Option<OAuthSession>, OAuthServerError>>;

    /// Looks up the owning session for an active access token, active refresh token, or retired
    /// refresh token digest without mutating state.
    fn lookup_by_token_digest(
        &self,
        token_digest: &[u8],
    ) -> BoxFuture<'_, Result<Option<OAuthSession>, OAuthServerError>>;

    fn rotate_refresh_token<'a>(
        &'a self,
        params: RotateRefreshTokenParams<'a>,
    ) -> BoxFuture<'a, Result<OAuthRefreshRotationResult, OAuthServerError>>;

    fn revoke_session(
        &self,
        session_id: &str,
        revoked_at_secs: i64,
    ) -> BoxFuture<'_, Result<bool, OAuthServerError>>;

    fn revoke_by_token_digest(
        &self,
        token_digest: &[u8],
        revoked_at_secs: i64,
    ) -> BoxFuture<'_, Result<bool, OAuthServerError>>;
}

/// Replay prevention store keyed by namespace + digest.
pub trait OAuthReplayStore: MaybeSend + MaybeSync {
    fn record_if_fresh(
        &self,
        namespace: OAuthReplayNamespace,
        digest: Vec<u8>,
        expires_at_secs: i64,
        now_secs: i64,
    ) -> BoxFuture<'_, Result<bool, OAuthServerError>>;
}

/// Adapter exposing any [`OAuthReplayStore`] as an [`OAuthDpopReplayChecker`].
pub struct ReplayStoreDpopChecker {
    store: Arc<dyn OAuthReplayStore>,
    clock: Arc<dyn crate::support::OAuthClock>,
}

impl std::fmt::Debug for ReplayStoreDpopChecker {
    fn fmt(&self, f: &mut std::fmt::Formatter<'_>) -> std::fmt::Result {
        f.debug_struct("ReplayStoreDpopChecker")
            .finish_non_exhaustive()
    }
}

impl ReplayStoreDpopChecker {
    /// Creates a DPoP replay checker backed by `store` and `clock`.
    pub fn new(
        store: Arc<dyn OAuthReplayStore>,
        clock: Arc<dyn crate::support::OAuthClock>,
    ) -> Self {
        Self { store, clock }
    }
}

impl OAuthDpopReplayChecker for ReplayStoreDpopChecker {
    fn record_if_fresh(
        &self,
        digest: Vec<u8>,
        expires_at_secs: i64,
    ) -> BoxFuture<'_, Result<bool, OAuthServerError>> {
        let now_secs = self.clock.now_secs();
        self.store.record_if_fresh(
            OAuthReplayNamespace::DpopProof,
            digest,
            expires_at_secs,
            now_secs,
        )
    }
}

/// Cache for remote OAuth client metadata documents.
pub trait OAuthClientMetadataCache: MaybeSend + MaybeSync {
    fn get_cached_metadata(
        &self,
        client_id: &str,
    ) -> BoxFuture<'_, Result<Option<OAuthCachedClientMetadata>, OAuthServerError>>;

    fn put_cached_metadata(
        &self,
        entry: OAuthCachedClientMetadata,
    ) -> BoxFuture<'_, Result<(), OAuthServerError>>;
}

/// Store for per-device sub-accounts used when multi-account / device isolation is active.
pub trait OAuthDeviceAccountStore: MaybeSend + MaybeSync {
    fn create_or_get_device_account(
        &self,
        device_id: String,
        account_id: String,
        did: String,
        now_secs: i64,
    ) -> BoxFuture<'_, Result<OAuthDeviceAccount, OAuthServerError>>;

    fn lookup_device_account(
        &self,
        device_id: &str,
        account_id: &str,
    ) -> BoxFuture<'_, Result<Option<OAuthDeviceAccount>, OAuthServerError>>;
}

/// Cache for resolved lexicon permission-set documents.
pub trait OAuthLexiconCache: MaybeSend + MaybeSync {
    fn get_cached_lexicon(
        &self,
        nsid: &str,
    ) -> BoxFuture<'_, Result<Option<OAuthCachedLexicon>, OAuthServerError>>;

    fn put_cached_lexicon(
        &self,
        entry: OAuthCachedLexicon,
    ) -> BoxFuture<'_, Result<(), OAuthServerError>>;
}

/// Opportunistic garbage collection for expired entries.
pub trait OAuthStorePurging: MaybeSend + MaybeSync {
    fn purge_expired(&self, now_secs: i64) -> BoxFuture<'_, Result<usize, OAuthServerError>>;
}

/// Bundled trait objects required by [`crate::oauth::OAuthAuthorizationServer`].
#[derive(Clone)]
pub struct OAuthServerStores {
    pub requests: Arc<dyn OAuthRequestStore>,
    pub browser_flows: Arc<dyn OAuthBrowserSessionStore>,
    pub codes: Arc<dyn OAuthCodeStore>,
    pub tokens: Arc<dyn OAuthTokenStore>,
    pub replay: Arc<dyn OAuthReplayStore>,
    pub purging: Option<Arc<dyn OAuthStorePurging>>,
}

impl std::fmt::Debug for OAuthServerStores {
    fn fmt(&self, f: &mut std::fmt::Formatter<'_>) -> std::fmt::Result {
        f.debug_struct("OAuthServerStores").finish_non_exhaustive()
    }
}

impl OAuthServerStores {
    /// Builds an `OAuthServerStores` from a single store implementing all server store traits (such as [`InMemoryOAuthStore`]).
    pub fn from_unified<S>(store: Arc<S>) -> Self
    where
        S: OAuthRequestStore
            + OAuthBrowserSessionStore
            + OAuthCodeStore
            + OAuthTokenStore
            + OAuthReplayStore
            + OAuthStorePurging
            + 'static,
    {
        Self {
            requests: store.clone(),
            browser_flows: store.clone(),
            codes: store.clone(),
            tokens: store.clone(),
            replay: store.clone(),
            purging: Some(store),
        }
    }
}

/// Hard capacity limits for every table in [`InMemoryOAuthStore`].
///
/// Every table evicts expired entries first. After that:
///
/// - Security-state tables (`replay`, `codes`, `spent_codes`) fail closed with
///   [`OAuthServerError::Unavailable`] when full of unexpired entries; nothing unexpired is ever
///   evicted from them.
/// - Pre-authentication flow state (`requests` = PAR, `browser_flows`) holds no security state an
///   attacker could benefit from dropping, so at capacity the **oldest** entry is evicted (that
///   user simply restarts their login) instead of rejecting every new login.
/// - `sessions` are capped per account (`max_sessions_per_account`, oldest of that account
///   evicted first) so one account looping logins cannot exhaust the global cap; the global
///   `max_sessions` cap still fails closed.
/// - `device_accounts` are capped per device (`max_accounts_per_device`, oldest evicted); the
///   global `max_device_accounts` cap still fails closed, so a caller able to mint unlimited
///   distinct device ids can still exhaust it. Deployments exposing device-account creation to
///   untrusted callers should use a persistent store.
/// - Reconstructible caches (`client_metadata`, `lexicons`) evict the oldest entry by
///   `fetched_at_secs`.
///
/// Capacity sweeps are skipped while no stored entry can have expired yet (per-table next-expiry
/// watermark), so a flood at capacity does not re-scan the table under the store lock each call.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
#[non_exhaustive]
pub struct InMemoryOAuthStoreLimits {
    /// Maximum unexpired replay digests across all namespaces (default 100,000; fails closed).
    pub max_replay_entries: usize,
    /// Maximum active Pushed Authorization Requests (default 10,000; evicts expired then oldest).
    pub max_requests: usize,
    /// Maximum active interactive browser consent flows (default 10,000; evicts expired then oldest).
    pub max_browser_flows: usize,
    /// Maximum unconsumed authorization codes (default 10,000; fails closed).
    pub max_codes: usize,
    /// Maximum spent authorization codes retained for replay detection (default 50,000; fails closed).
    pub max_spent_codes: usize,
    /// Maximum stored OAuth sessions across all accounts (default 1,000,000; fails closed).
    pub max_sessions: usize,
    /// Maximum stored sessions per account (subject DID) (default 64; evicts that account's oldest).
    pub max_sessions_per_account: usize,
    /// Maximum device-scoped account bindings (default 50,000; fails closed).
    pub max_device_accounts: usize,
    /// Maximum account bindings per device id (default 64; evicts that device's oldest).
    pub max_accounts_per_device: usize,
    /// Maximum cached client metadata documents (default 4,096; evicts expired then oldest).
    pub max_client_metadata: usize,
    /// Maximum cached resolved lexicon documents (default 1,024; evicts expired then oldest).
    pub max_lexicons: usize,
}

impl Default for InMemoryOAuthStoreLimits {
    fn default() -> Self {
        Self {
            max_replay_entries: 100_000,
            max_requests: 10_000,
            max_browser_flows: 10_000,
            max_codes: 10_000,
            max_spent_codes: 50_000,
            max_sessions: 1_000_000,
            max_sessions_per_account: 64,
            max_device_accounts: 50_000,
            max_accounts_per_device: 64,
            max_client_metadata: 4_096,
            max_lexicons: 1_024,
        }
    }
}

/// Amortized number of expired replay entries swept per `record_if_fresh` call when below capacity.
const AMORTIZED_REPLAY_SWEEP_BATCH: usize = 64;
/// Maximum retired refresh digests retained per session to bound single-session rotation history.
const MAX_RETIRED_REFRESH_PER_SESSION: usize = 1_024;
/// Maximum failed binding checks from the bound `client_id` before an unspent code is invalidated.
const MAX_CODE_BINDING_FAILURES_MATCHING_CLIENT: u8 = 3;
/// Maximum total failed binding checks across any caller before an unspent code is invalidated.
const MAX_CODE_BINDING_FAILURES_TOTAL: u8 = 5;

#[derive(Default)]
struct InMemoryState {
    requests: HashMap<Vec<u8>, OAuthPushedAuthorizationRequest>,
    browser_flows: HashMap<Vec<u8>, OAuthBrowserFlowRecord>,
    codes: HashMap<Vec<u8>, OAuthAuthorizationCode>,
    /// Per-code failed binding check counters `(matching_client_failures, total_failures)`.
    code_binding_failures: HashMap<Vec<u8>, (u8, u8)>,
    spent_codes: HashMap<Vec<u8>, OAuthAuthorizationCode>,
    spent_codes_by_session: HashMap<String, Vec<Vec<u8>>>,
    pending_session_revocations: HashMap<String, (i64, i64)>,
    sessions: HashMap<String, OAuthSession>,
    access_index: HashMap<Vec<u8>, String>,
    refresh_index: HashMap<Vec<u8>, String>,
    prev_refresh_index: HashMap<Vec<u8>, String>,
    spent_refresh_by_session: HashMap<String, Vec<Vec<u8>>>,
    replay: HashMap<(OAuthReplayNamespace, Vec<u8>), i64>,
    replay_expirations: BinaryHeap<Reverse<(i64, OAuthReplayNamespace, Vec<u8>)>>,
    client_metadata: HashMap<String, OAuthCachedClientMetadata>,
    device_accounts: HashMap<(String, String), OAuthDeviceAccount>,
    lexicons: HashMap<String, OAuthCachedLexicon>,
    /// Insertion-ordered `(created_at, digest)` queues (lazily pruned) for oldest-first eviction.
    requests_order: VecDeque<(i64, Vec<u8>)>,
    browser_flows_order: VecDeque<(i64, Vec<u8>)>,
    /// Session ids per subject DID, for the per-account session cap.
    sessions_by_did: HashMap<String, Vec<String>>,
    /// Account ids per device id in insertion order, for the per-device account cap.
    device_accounts_by_device: HashMap<String, VecDeque<String>>,
    /// Lower bounds on the earliest expiry in each table; capacity sweeps are skipped while
    /// `now` is below them. `0` (the default) is a conservative "unknown".
    requests_next_expiry: i64,
    browser_flows_next_expiry: i64,
    codes_next_expiry: i64,
    sessions_next_expiry: i64,
    spent_codes_next_expiry: i64,
    client_metadata_next_expiry: i64,
    lexicons_next_expiry: i64,
}

/// Effective end of a session's lifetime (`expires_at_secs` capped by `hard_expires_at_secs`).
fn session_expiry(s: &OAuthSession) -> i64 {
    s.hard_expires_at_secs
        .map_or(s.expires_at_secs, |hard| hard.min(s.expires_at_secs))
}

/// Removes entries with `expiry(v) <= now` unless `now` is below the table's next-expiry
/// watermark, then recomputes the watermark. Returns the number of removed entries.
fn sweep_with_watermark<K, V>(
    map: &mut HashMap<K, V>,
    watermark: &mut i64,
    now: i64,
    expiry: impl Fn(&V) -> i64,
) -> usize
where
    K: Eq + std::hash::Hash,
{
    if now < *watermark {
        return 0;
    }
    let before = map.len();
    map.retain(|_, v| now < expiry(v));
    *watermark = map.values().map(&expiry).min().unwrap_or(i64::MAX);
    before - map.len()
}

/// Evicts the oldest live entry according to the lazily pruned insertion queue `order`.
fn evict_oldest<V>(
    map: &mut HashMap<Vec<u8>, V>,
    order: &mut VecDeque<(i64, Vec<u8>)>,
    stamp: impl Fn(&V) -> i64,
) {
    while let Some((created, key)) = order.pop_front() {
        if map.get(&key).is_some_and(|v| stamp(v) == created) {
            map.remove(&key);
            return;
        }
    }
    if let Some(key) = map
        .iter()
        .min_by_key(|(_, v)| stamp(v))
        .map(|(k, _)| k.clone())
    {
        map.remove(&key);
    }
}

/// Drops stale queue entries once the queue outgrows the live map, bounding queue memory.
fn compact_order<V>(
    map: &HashMap<Vec<u8>, V>,
    order: &mut VecDeque<(i64, Vec<u8>)>,
    stamp: impl Fn(&V) -> i64,
) {
    if order.len() > map.len().saturating_mul(2).max(64) {
        order.retain(|(created, key)| map.get(key).is_some_and(|v| stamp(v) == *created));
    }
}

impl InMemoryState {
    /// Removes a session and every token index entry pointing at it. Spent authorization codes
    /// (replay state) are intentionally left in place.
    fn remove_session_and_indexes(&mut self, id: &str) -> Option<OAuthSession> {
        let s = self.sessions.remove(id)?;
        self.access_index.remove(&s.access_token_digest);
        if let Some(ref rt) = s.refresh_token_digest {
            self.refresh_index.remove(rt);
        }
        if let Some(ref prev) = s.previous_refresh_token_digest {
            self.prev_refresh_index.remove(prev);
        }
        if let Some(spent) = self.spent_refresh_by_session.remove(id) {
            for digest in spent {
                self.prev_refresh_index.remove(&digest);
            }
        }
        let did = s.binding.did();
        if let Some(ids) = self.sessions_by_did.get_mut(did) {
            ids.retain(|other| other != id);
            if ids.is_empty() {
                self.sessions_by_did.remove(did);
            }
        }
        Some(s)
    }

    /// Evicts one session of `did` (inactive ones first, then the oldest by `created_at_secs`).
    fn evict_oldest_session_of(&mut self, did: &str, now_secs: i64) {
        let Some(ids) = self.sessions_by_did.get(did) else {
            return;
        };
        let victim = ids
            .iter()
            .filter_map(|id| self.sessions.get(id))
            .min_by_key(|s| (s.is_active_at(now_secs), s.created_at_secs))
            .map(|s| s.session_id.clone());
        if let Some(victim) = victim {
            self.remove_session_and_indexes(&victim);
            // The victim's spent codes may now be orphaned; force the next orphan sweep.
            self.spent_codes_next_expiry = i64::MIN;
        }
    }

    fn maybe_purge_expired_sessions(&mut self, now_secs: i64) -> usize {
        if now_secs < self.sessions_next_expiry {
            return 0;
        }
        self.purge_expired_sessions(now_secs)
    }

    fn maybe_purge_orphaned_spent_codes(&mut self, now_secs: i64) -> usize {
        if now_secs < self.spent_codes_next_expiry {
            return 0;
        }
        self.purge_orphaned_spent_codes(now_secs)
    }

    /// Pops expired replay digests (`exp <= now_secs`), optionally bounded to `max_pops` pops
    /// for amortized inline sweeps. Returns the number of entries removed from `self.replay`.
    fn sweep_expired_replay(&mut self, now_secs: i64, max_pops: Option<usize>) -> usize {
        let mut popped = 0_usize;
        let mut removed = 0_usize;
        while let Some(Reverse((exp, _, _))) = self.replay_expirations.peek() {
            if now_secs < *exp {
                break;
            }
            if let Some(limit) = max_pops
                && popped >= limit
            {
                break;
            }
            let Some(Reverse((exp, namespace, digest))) = self.replay_expirations.pop() else {
                break;
            };
            popped += 1;
            let key = (namespace, digest);
            if self
                .replay
                .get(&key)
                .is_some_and(|&current_exp| current_exp == exp && now_secs >= current_exp)
            {
                self.replay.remove(&key);
                removed += 1;
            }
        }
        removed
    }

    fn purge_expired_sessions(&mut self, now_secs: i64) -> usize {
        let expired_ids: Vec<String> = self
            .sessions
            .iter()
            .filter(|(_, s)| now_secs >= session_expiry(s))
            .map(|(id, _)| id.clone())
            .collect();
        for id in &expired_ids {
            self.remove_session_and_indexes(id);
            if let Some(code_digests) = self.spent_codes_by_session.remove(id) {
                for code_digest in code_digests {
                    self.spent_codes.remove(&code_digest);
                }
            }
        }
        self.sessions_next_expiry = self
            .sessions
            .values()
            .map(session_expiry)
            .min()
            .unwrap_or(i64::MAX);
        expired_ids.len()
    }

    fn purge_orphaned_spent_codes(&mut self, now_secs: i64) -> usize {
        let orphaned: Vec<(Vec<u8>, String)> = self
            .spent_codes
            .iter()
            .filter(|(_, rec)| {
                now_secs >= rec.expires_at_secs && !self.sessions.contains_key(&rec.session_id)
            })
            .map(|(digest, rec)| (digest.clone(), rec.session_id.clone()))
            .collect();
        for (digest, session_id) in &orphaned {
            self.spent_codes.remove(digest);
            if let Some(digests) = self.spent_codes_by_session.get_mut(session_id) {
                digests.retain(|d| d != digest);
                if digests.is_empty() {
                    self.spent_codes_by_session.remove(session_id);
                }
            }
        }
        // Remaining spent codes that already expired belong to live sessions and are removed
        // with them, so only not-yet-expired codes bound the next orphan sweep.
        self.spent_codes_next_expiry = self
            .spent_codes
            .values()
            .map(|rec| rec.expires_at_secs)
            .filter(|&exp| exp > now_secs)
            .min()
            .unwrap_or(i64::MAX);
        orphaned.len()
    }
}

/// Async-safe in-memory implementation of all `petrel-server` store and cache traits (suitable for tests, dev, and wasm32).
pub struct InMemoryOAuthStore {
    limits: InMemoryOAuthStoreLimits,
    state: Mutex<InMemoryState>,
}

impl Default for InMemoryOAuthStore {
    fn default() -> Self {
        Self::new()
    }
}

impl std::fmt::Debug for InMemoryOAuthStore {
    fn fmt(&self, f: &mut std::fmt::Formatter<'_>) -> std::fmt::Result {
        f.debug_struct("InMemoryOAuthStore")
            .field("limits", &self.limits)
            .finish_non_exhaustive()
    }
}

impl InMemoryOAuthStore {
    /// Creates an empty in-memory store with [`InMemoryOAuthStoreLimits::default`].
    pub fn new() -> Self {
        Self::with_limits(InMemoryOAuthStoreLimits::default())
    }

    /// Creates an empty in-memory store with explicit hard capacity bounds per table.
    pub fn with_limits(mut limits: InMemoryOAuthStoreLimits) -> Self {
        limits.max_replay_entries = limits.max_replay_entries.max(1);
        limits.max_requests = limits.max_requests.max(1);
        limits.max_browser_flows = limits.max_browser_flows.max(1);
        limits.max_codes = limits.max_codes.max(1);
        limits.max_spent_codes = limits.max_spent_codes.max(1);
        limits.max_sessions = limits.max_sessions.max(1);
        limits.max_sessions_per_account = limits.max_sessions_per_account.max(1);
        limits.max_device_accounts = limits.max_device_accounts.max(1);
        limits.max_accounts_per_device = limits.max_accounts_per_device.max(1);
        limits.max_client_metadata = limits.max_client_metadata.max(1);
        limits.max_lexicons = limits.max_lexicons.max(1);
        Self {
            limits,
            state: Mutex::new(InMemoryState::default()),
        }
    }

    /// Returns the configured per-table capacity limits.
    pub const fn limits(&self) -> InMemoryOAuthStoreLimits {
        self.limits
    }

    /// Returns the number of replay digests currently retained in memory.
    pub async fn replay_len(&self) -> usize {
        self.state.lock().await.replay.len()
    }

    /// Returns a snapshot of all currently stored sessions (for tests and inspection).
    pub async fn snapshot_sessions(&self) -> Vec<OAuthSession> {
        self.state.lock().await.sessions.values().cloned().collect()
    }
}

impl OAuthRequestStore for InMemoryOAuthStore {
    fn store_pushed_request(
        &self,
        record: OAuthPushedAuthorizationRequest,
    ) -> BoxFuture<'_, Result<(), OAuthServerError>> {
        Box::pin(async move {
            let mut st = self.state.lock().await;
            let st = &mut *st;
            if !st.requests.contains_key(&record.request_uri_digest)
                && st.requests.len() >= self.limits.max_requests
            {
                sweep_with_watermark(
                    &mut st.requests,
                    &mut st.requests_next_expiry,
                    record.created_at_secs,
                    |v| v.expires_at_secs,
                );
                // PARs carry no security state: evict the oldest rather than block every login.
                while st.requests.len() >= self.limits.max_requests {
                    evict_oldest(&mut st.requests, &mut st.requests_order, |v| {
                        v.created_at_secs
                    });
                }
            }
            st.requests_next_expiry = st.requests_next_expiry.min(record.expires_at_secs);
            st.requests_order
                .push_back((record.created_at_secs, record.request_uri_digest.clone()));
            st.requests
                .insert(record.request_uri_digest.clone(), record);
            compact_order(&st.requests, &mut st.requests_order, |v| v.created_at_secs);
            Ok(())
        })
    }

    fn consume_pushed_request(
        &self,
        request_uri_digest: &[u8],
        now_secs: i64,
    ) -> BoxFuture<'_, Result<Option<OAuthPushedAuthorizationRequest>, OAuthServerError>> {
        let digest = request_uri_digest.to_vec();
        Box::pin(async move {
            let mut st = self.state.lock().await;
            let Some(rec) = st.requests.remove(&digest) else {
                return Ok(None);
            };
            if now_secs >= rec.expires_at_secs {
                return Ok(None);
            }
            Ok(Some(rec))
        })
    }
}

impl OAuthBrowserSessionStore for InMemoryOAuthStore {
    fn store_browser_flow(
        &self,
        record: OAuthBrowserFlowRecord,
    ) -> BoxFuture<'_, Result<(), OAuthServerError>> {
        Box::pin(async move {
            let mut st = self.state.lock().await;
            let st = &mut *st;
            if !st.browser_flows.contains_key(&record.flow_id_digest)
                && st.browser_flows.len() >= self.limits.max_browser_flows
            {
                sweep_with_watermark(
                    &mut st.browser_flows,
                    &mut st.browser_flows_next_expiry,
                    record.created_at_secs,
                    |v| v.expires_at_secs,
                );
                // Browser flows carry no security state: evict the oldest rather than block
                // every login.
                while st.browser_flows.len() >= self.limits.max_browser_flows {
                    evict_oldest(&mut st.browser_flows, &mut st.browser_flows_order, |v| {
                        v.created_at_secs
                    });
                }
            }
            st.browser_flows_next_expiry = st.browser_flows_next_expiry.min(record.expires_at_secs);
            st.browser_flows_order
                .push_back((record.created_at_secs, record.flow_id_digest.clone()));
            st.browser_flows
                .insert(record.flow_id_digest.clone(), record);
            compact_order(&st.browser_flows, &mut st.browser_flows_order, |v| {
                v.created_at_secs
            });
            Ok(())
        })
    }

    fn consume_browser_flow(
        &self,
        flow_id_digest: &[u8],
        now_secs: i64,
    ) -> BoxFuture<'_, Result<Option<OAuthBrowserFlowRecord>, OAuthServerError>> {
        let digest = flow_id_digest.to_vec();
        Box::pin(async move {
            let mut st = self.state.lock().await;
            let Some(rec) = st.browser_flows.remove(&digest) else {
                return Ok(None);
            };
            if now_secs >= rec.expires_at_secs {
                return Ok(None);
            }
            Ok(Some(rec))
        })
    }
}

impl OAuthCodeStore for InMemoryOAuthStore {
    fn store_authorization_code(
        &self,
        record: OAuthAuthorizationCode,
    ) -> BoxFuture<'_, Result<(), OAuthServerError>> {
        Box::pin(async move {
            let mut st = self.state.lock().await;
            let st = &mut *st;
            if !st.codes.contains_key(&record.code_digest)
                && st.codes.len() >= self.limits.max_codes
            {
                sweep_with_watermark(
                    &mut st.codes,
                    &mut st.codes_next_expiry,
                    record.created_at_secs,
                    |v| v.expires_at_secs,
                );
                st.code_binding_failures
                    .retain(|k, _| st.codes.contains_key(k));
                if st.codes.len() >= self.limits.max_codes {
                    return Err(OAuthServerError::Unavailable(
                        "authorization code store capacity exceeded".into(),
                    ));
                }
            }
            st.codes_next_expiry = st.codes_next_expiry.min(record.expires_at_secs);
            st.code_binding_failures.remove(&record.code_digest);
            st.codes.insert(record.code_digest.clone(), record);
            Ok(())
        })
    }

    fn consume_authorization_code<'a>(
        &'a self,
        params: ConsumeAuthorizationCodeParams<'a>,
    ) -> BoxFuture<'a, Result<OAuthCodeConsumeResult, OAuthServerError>> {
        Box::pin(async move {
            let mut st = self.state.lock().await;
            if let Some(spent_rec) = st.spent_codes.get(params.code_digest).cloned() {
                if !authorization_code_bindings_match(&spent_rec, &params) {
                    return Ok(OAuthCodeConsumeResult::BindingMismatch);
                }
                if let Some(session) = st.sessions.get_mut(&spent_rec.session_id) {
                    session.revoked_at_secs.get_or_insert(params.now_secs);
                } else {
                    let cleanup_at = params
                        .now_secs
                        .saturating_add(3600)
                        .max(spent_rec.expires_at_secs);
                    st.pending_session_revocations
                        .entry(spent_rec.session_id.clone())
                        .or_insert((params.now_secs, cleanup_at));
                }
                return Ok(OAuthCodeConsumeResult::Replayed);
            }
            let Some(rec) = st.codes.get(params.code_digest).cloned() else {
                return Ok(OAuthCodeConsumeResult::NotFound);
            };
            if params.now_secs >= rec.expires_at_secs {
                st.codes.remove(params.code_digest);
                st.code_binding_failures.remove(params.code_digest);
                return Ok(OAuthCodeConsumeResult::NotFound);
            }
            if !authorization_code_bindings_match(&rec, &params) {
                let entry = st
                    .code_binding_failures
                    .entry(params.code_digest.to_vec())
                    .or_insert((0, 0));
                if ConstantTime::equal(&rec.client_id, params.client_id) {
                    entry.0 = entry.0.saturating_add(1);
                }
                entry.1 = entry.1.saturating_add(1);
                if entry.0 >= MAX_CODE_BINDING_FAILURES_MATCHING_CLIENT
                    || entry.1 >= MAX_CODE_BINDING_FAILURES_TOTAL
                {
                    st.codes.remove(params.code_digest);
                    st.code_binding_failures.remove(params.code_digest);
                }
                return Ok(OAuthCodeConsumeResult::BindingMismatch);
            }
            if !st.spent_codes.contains_key(params.code_digest)
                && st.spent_codes.len() >= self.limits.max_spent_codes
            {
                st.maybe_purge_expired_sessions(params.now_secs);
                st.maybe_purge_orphaned_spent_codes(params.now_secs);
                if st.spent_codes.len() >= self.limits.max_spent_codes {
                    return Err(OAuthServerError::Unavailable(
                        "spent authorization code store capacity exceeded".into(),
                    ));
                }
            }
            st.codes.remove(params.code_digest);
            st.code_binding_failures.remove(params.code_digest);
            let digest = params.code_digest.to_vec();
            st.spent_codes_next_expiry = st.spent_codes_next_expiry.min(rec.expires_at_secs);
            st.spent_codes.insert(digest.clone(), rec.clone());
            st.spent_codes_by_session
                .entry(rec.session_id.clone())
                .or_default()
                .push(digest);
            Ok(OAuthCodeConsumeResult::Consumed(Box::new(rec)))
        })
    }
}

fn authorization_code_bindings_match(
    record: &OAuthAuthorizationCode,
    params: &ConsumeAuthorizationCodeParams<'_>,
) -> bool {
    ConstantTime::equal(&record.client_id, params.client_id)
        && ConstantTime::equal(&record.redirect_uri, params.redirect_uri)
        && record
            .dpop_jkt
            .as_deref()
            .is_none_or(|bound| ConstantTime::equal(bound, params.dpop_jkt))
        && OAuthPkce::verify_s256(params.code_verifier, &record.code_challenge)
}

impl OAuthTokenStore for InMemoryOAuthStore {
    fn store_session(
        &self,
        mut session: OAuthSession,
    ) -> BoxFuture<'_, Result<(), OAuthServerError>> {
        Box::pin(async move {
            let mut st = self.state.lock().await;
            let st = &mut *st;
            let did = session.binding.did().to_owned();
            let is_new = !st.sessions.contains_key(&session.session_id);
            if is_new {
                // Per-account cap first, so one account looping logins recycles its own
                // oldest sessions instead of exhausting the global cap.
                let account_sessions = st.sessions_by_did.get(&did).map_or(0, Vec::len);
                if account_sessions >= self.limits.max_sessions_per_account {
                    st.evict_oldest_session_of(&did, session.created_at_secs);
                }
                if st.sessions.len() >= self.limits.max_sessions {
                    st.maybe_purge_expired_sessions(session.created_at_secs);
                    if st.sessions.len() >= self.limits.max_sessions {
                        return Err(OAuthServerError::Unavailable(
                            "session store capacity exceeded".into(),
                        ));
                    }
                }
            }
            if let Some(previous) = st.sessions.get(&session.session_id).cloned() {
                st.access_index.remove(&previous.access_token_digest);
                if let Some(ref old_rt) = previous.refresh_token_digest {
                    st.refresh_index.remove(old_rt);
                }
                let previous_did = previous.binding.did();
                if previous_did != did
                    && let Some(ids) = st.sessions_by_did.get_mut(previous_did)
                {
                    ids.retain(|id| id != &session.session_id);
                    if ids.is_empty() {
                        st.sessions_by_did.remove(previous_did);
                    }
                }
            }
            let ids = st.sessions_by_did.entry(did).or_default();
            if !ids.contains(&session.session_id) {
                ids.push(session.session_id.clone());
            }
            st.sessions_next_expiry = st.sessions_next_expiry.min(session_expiry(&session));
            let pending_revocation = st.pending_session_revocations.remove(&session.session_id);
            if let Some((revoked_at, _)) = pending_revocation {
                session.revoked_at_secs.get_or_insert(revoked_at);
            }
            st.access_index.insert(
                session.access_token_digest.clone(),
                session.session_id.clone(),
            );
            if let Some(ref rt) = session.refresh_token_digest {
                st.refresh_index
                    .insert(rt.clone(), session.session_id.clone());
            }
            if let Some(ref prev) = session.previous_refresh_token_digest {
                st.prev_refresh_index
                    .insert(prev.clone(), session.session_id.clone());
                st.spent_refresh_by_session
                    .entry(session.session_id.clone())
                    .or_default()
                    .push(prev.clone());
            }
            st.sessions.insert(session.session_id.clone(), session);
            if pending_revocation.is_some() {
                return Err(OAuthServerError::Unauthorized(
                    "authorization code was already used; the session has been revoked".into(),
                ));
            }
            Ok(())
        })
    }

    fn lookup_by_access_token_digest(
        &self,
        digest: &[u8],
    ) -> BoxFuture<'_, Result<Option<OAuthSession>, OAuthServerError>> {
        let digest = digest.to_vec();
        Box::pin(async move {
            let st = self.state.lock().await;
            let Some(id) = st.access_index.get(&digest) else {
                return Ok(None);
            };
            Ok(st.sessions.get(id).cloned())
        })
    }

    fn lookup_session(
        &self,
        session_id: &str,
    ) -> BoxFuture<'_, Result<Option<OAuthSession>, OAuthServerError>> {
        let id = session_id.to_owned();
        Box::pin(async move {
            let st = self.state.lock().await;
            Ok(st.sessions.get(&id).cloned())
        })
    }

    fn lookup_by_token_digest(
        &self,
        token_digest: &[u8],
    ) -> BoxFuture<'_, Result<Option<OAuthSession>, OAuthServerError>> {
        let digest = token_digest.to_vec();
        Box::pin(async move {
            let st = self.state.lock().await;
            let target_id = st
                .access_index
                .get(&digest)
                .or_else(|| st.refresh_index.get(&digest))
                .or_else(|| st.prev_refresh_index.get(&digest));
            Ok(target_id.and_then(|id| st.sessions.get(id).cloned()))
        })
    }

    #[allow(clippy::too_many_lines)]
    fn rotate_refresh_token<'a>(
        &'a self,
        params: RotateRefreshTokenParams<'a>,
    ) -> BoxFuture<'a, Result<OAuthRefreshRotationResult, OAuthServerError>> {
        Box::pin(async move {
            let mut st = self.state.lock().await;
            if let Some(replayed_session_id) = st
                .prev_refresh_index
                .get(params.presented_refresh_digest)
                .cloned()
            {
                let Some(session) = st.sessions.get_mut(&replayed_session_id) else {
                    return Ok(OAuthRefreshRotationResult::NotFound);
                };
                if !ConstantTime::equal(&session.client_id, params.client_id) {
                    return Ok(OAuthRefreshRotationResult::ClientMismatch);
                }
                if let Some(ref bound_jkt) = session.dpop_jkt
                    && !ConstantTime::equal(bound_jkt, params.dpop_jkt)
                {
                    return Ok(OAuthRefreshRotationResult::ClientMismatch);
                }
                session.revoked_at_secs.get_or_insert(params.now_secs);
                return Ok(OAuthRefreshRotationResult::ReplayDetected);
            }

            let Some(session_id) = st
                .refresh_index
                .get(params.presented_refresh_digest)
                .cloned()
            else {
                return Ok(OAuthRefreshRotationResult::NotFound);
            };

            let Some(session) = st.sessions.get(&session_id).cloned() else {
                return Ok(OAuthRefreshRotationResult::NotFound);
            };

            if !ConstantTime::equal(&session.client_id, params.client_id) {
                return Ok(OAuthRefreshRotationResult::ClientMismatch);
            }
            if let Some(ref bound_jkt) = session.dpop_jkt
                && !ConstantTime::equal(bound_jkt, params.dpop_jkt)
            {
                return Ok(OAuthRefreshRotationResult::ClientMismatch);
            }
            if session.revoked_at_secs.is_some() {
                return Ok(OAuthRefreshRotationResult::Revoked);
            }
            if params.now_secs >= session.expires_at_secs
                || session
                    .hard_expires_at_secs
                    .is_some_and(|hard| params.now_secs >= hard)
            {
                return Ok(OAuthRefreshRotationResult::Expired);
            }

            let mut updated = session.clone();
            let previous_digest = updated.refresh_token_digest.clone();
            updated
                .previous_refresh_token_digest
                .clone_from(&previous_digest);
            updated.refresh_token_digest = Some(params.next_refresh_digest.clone());
            updated.refresh_token_generation = updated.refresh_token_generation.saturating_add(1);
            updated.expires_at_secs = session
                .hard_expires_at_secs
                .map_or(params.next_session_expires_at_secs, |hard| {
                    params.next_session_expires_at_secs.min(hard)
                });
            updated.access_token_expires_at_secs = params
                .next_access_expires_at_secs
                .min(updated.expires_at_secs);
            if let Some(scope_update) = params.refreshed_scope_update {
                updated.expanded_scope = scope_update.expanded_scope;
                updated.permission_sets = scope_update.permission_sets;
                updated.pending_scope_upgrade = scope_update.pending_scope_upgrade;
                if let Some(changed_at) = scope_update.permissions_updated_at_secs {
                    updated.permissions_updated_at_secs = Some(changed_at);
                }
            }

            let issued_access_token = if let Some(minter) = params.access_token_minter {
                let mut minted = minter.mint_access_token_for_rotation(&updated)?;
                updated.access_token_digest = std::mem::take(&mut minted.digest);
                Some(std::mem::take(&mut minted.token))
            } else {
                updated.access_token_digest = params.next_access_digest;
                None
            };

            st.access_index.remove(&session.access_token_digest);
            if let Some(ref old_rt) = session.refresh_token_digest {
                st.refresh_index.remove(old_rt);
            }

            if let Some(prev) = previous_digest {
                st.prev_refresh_index
                    .insert(prev.clone(), session_id.clone());
                let retired = st
                    .spent_refresh_by_session
                    .entry(session_id.clone())
                    .or_default();
                retired.push(prev);
                if retired.len() > MAX_RETIRED_REFRESH_PER_SESSION {
                    let evicted = retired.remove(0);
                    st.prev_refresh_index.remove(&evicted);
                }
            }
            st.access_index
                .insert(updated.access_token_digest.clone(), session_id.clone());
            st.refresh_index
                .insert(params.next_refresh_digest, session_id.clone());
            st.sessions_next_expiry = st.sessions_next_expiry.min(session_expiry(&updated));
            st.sessions.insert(session_id, updated.clone());

            Ok(OAuthRefreshRotationResult::Rotated {
                session: Box::new(updated),
                issued_access_token,
            })
        })
    }

    fn revoke_session(
        &self,
        session_id: &str,
        revoked_at_secs: i64,
    ) -> BoxFuture<'_, Result<bool, OAuthServerError>> {
        let id = session_id.to_owned();
        Box::pin(async move {
            let mut st = self.state.lock().await;
            if let Some(session) = st.sessions.get_mut(&id) {
                session.revoked_at_secs.get_or_insert(revoked_at_secs);
                return Ok(true);
            }
            Ok(false)
        })
    }

    fn revoke_by_token_digest(
        &self,
        token_digest: &[u8],
        revoked_at_secs: i64,
    ) -> BoxFuture<'_, Result<bool, OAuthServerError>> {
        let digest = token_digest.to_vec();
        Box::pin(async move {
            let mut st = self.state.lock().await;
            let target_id = st
                .access_index
                .get(&digest)
                .or_else(|| st.refresh_index.get(&digest))
                .or_else(|| st.prev_refresh_index.get(&digest))
                .cloned();
            if let Some(id) = target_id
                && let Some(session) = st.sessions.get_mut(&id)
            {
                session.revoked_at_secs.get_or_insert(revoked_at_secs);
                return Ok(true);
            }
            Ok(false)
        })
    }
}

impl OAuthReplayStore for InMemoryOAuthStore {
    fn record_if_fresh(
        &self,
        namespace: OAuthReplayNamespace,
        digest: Vec<u8>,
        expires_at_secs: i64,
        now_secs: i64,
    ) -> BoxFuture<'_, Result<bool, OAuthServerError>> {
        Box::pin(async move {
            let mut st = self.state.lock().await;
            // Amortized expiry sweep so standalone callers (OAuthResourceServerVerifier /
            // OAuthReplayStoreServiceAuthAdapter) that never call `purge_expired` do not leak
            // expired replay entries indefinitely.
            st.sweep_expired_replay(now_secs, Some(AMORTIZED_REPLAY_SWEEP_BATCH));
            if st.replay_expirations.len() > self.limits.max_replay_entries.saturating_mul(2) {
                st.sweep_expired_replay(now_secs, None);
            }

            let key = (namespace, digest.clone());
            if let Some(&existing_exp) = st.replay.get(&key)
                && now_secs < existing_exp
            {
                return Ok(false);
            }
            if expires_at_secs <= now_secs {
                return Ok(true);
            }
            if !st.replay.contains_key(&key) && st.replay.len() >= self.limits.max_replay_entries {
                st.sweep_expired_replay(now_secs, None);
                if st.replay.len() >= self.limits.max_replay_entries {
                    return Err(OAuthServerError::Unavailable(
                        "replay store capacity exceeded".into(),
                    ));
                }
            }
            st.replay.insert(key, expires_at_secs);
            st.replay_expirations
                .push(Reverse((expires_at_secs, namespace, digest)));
            Ok(true)
        })
    }
}

impl OAuthClientMetadataCache for InMemoryOAuthStore {
    fn get_cached_metadata(
        &self,
        client_id: &str,
    ) -> BoxFuture<'_, Result<Option<OAuthCachedClientMetadata>, OAuthServerError>> {
        let id = client_id.to_owned();
        Box::pin(async move { Ok(self.state.lock().await.client_metadata.get(&id).cloned()) })
    }

    fn put_cached_metadata(
        &self,
        entry: OAuthCachedClientMetadata,
    ) -> BoxFuture<'_, Result<(), OAuthServerError>> {
        Box::pin(async move {
            let mut st = self.state.lock().await;
            if !st.client_metadata.contains_key(&entry.client_id)
                && st.client_metadata.len() >= self.limits.max_client_metadata
            {
                let st = &mut *st;
                sweep_with_watermark(
                    &mut st.client_metadata,
                    &mut st.client_metadata_next_expiry,
                    entry.fetched_at_secs,
                    |v| v.stale_until_secs.max(v.expires_at_secs),
                );
                if st.client_metadata.len() >= self.limits.max_client_metadata
                    && let Some(oldest_key) = st
                        .client_metadata
                        .iter()
                        .min_by_key(|(_, v)| v.fetched_at_secs)
                        .map(|(k, _)| k.clone())
                {
                    st.client_metadata.remove(&oldest_key);
                }
            }
            st.client_metadata_next_expiry = st
                .client_metadata_next_expiry
                .min(entry.stale_until_secs.max(entry.expires_at_secs));
            st.client_metadata.insert(entry.client_id.clone(), entry);
            Ok(())
        })
    }
}

impl OAuthDeviceAccountStore for InMemoryOAuthStore {
    fn create_or_get_device_account(
        &self,
        device_id: String,
        account_id: String,
        did: String,
        now_secs: i64,
    ) -> BoxFuture<'_, Result<OAuthDeviceAccount, OAuthServerError>> {
        Box::pin(async move {
            let mut st = self.state.lock().await;
            let st = &mut *st;
            let key = (device_id.clone(), account_id.clone());
            if let Some(existing) = st.device_accounts.get(&key) {
                if !ConstantTime::equal(&existing.did, &did) {
                    return Err(OAuthServerError::Unauthorized(
                        "device account is already bound to a different DID".into(),
                    ));
                }
                return Ok(existing.clone());
            }
            let per_device = st
                .device_accounts_by_device
                .get(&device_id)
                .map_or(0, VecDeque::len);
            if per_device >= self.limits.max_accounts_per_device
                && let Some(accounts) = st.device_accounts_by_device.get_mut(&device_id)
                && let Some(oldest) = accounts.pop_front()
            {
                st.device_accounts.remove(&(device_id.clone(), oldest));
            }
            // Global cap stays fail-closed (see `InMemoryOAuthStoreLimits` docs).
            if st.device_accounts.len() >= self.limits.max_device_accounts {
                return Err(OAuthServerError::Unavailable(
                    "device account store capacity exceeded".into(),
                ));
            }
            let created = OAuthDeviceAccount {
                device_id,
                account_id,
                did,
                created_at_secs: now_secs,
            };
            st.device_accounts_by_device
                .entry(created.device_id.clone())
                .or_default()
                .push_back(created.account_id.clone());
            st.device_accounts.insert(key, created.clone());
            Ok(created)
        })
    }

    fn lookup_device_account(
        &self,
        device_id: &str,
        account_id: &str,
    ) -> BoxFuture<'_, Result<Option<OAuthDeviceAccount>, OAuthServerError>> {
        let key = (device_id.to_owned(), account_id.to_owned());
        Box::pin(async move { Ok(self.state.lock().await.device_accounts.get(&key).cloned()) })
    }
}

impl OAuthLexiconCache for InMemoryOAuthStore {
    fn get_cached_lexicon(
        &self,
        nsid: &str,
    ) -> BoxFuture<'_, Result<Option<OAuthCachedLexicon>, OAuthServerError>> {
        let key = nsid.to_owned();
        Box::pin(async move { Ok(self.state.lock().await.lexicons.get(&key).cloned()) })
    }

    fn put_cached_lexicon(
        &self,
        entry: OAuthCachedLexicon,
    ) -> BoxFuture<'_, Result<(), OAuthServerError>> {
        Box::pin(async move {
            let mut st = self.state.lock().await;
            if !st.lexicons.contains_key(&entry.nsid)
                && st.lexicons.len() >= self.limits.max_lexicons
            {
                let st = &mut *st;
                sweep_with_watermark(
                    &mut st.lexicons,
                    &mut st.lexicons_next_expiry,
                    entry.fetched_at_secs,
                    |v| v.stale_until_secs.max(v.expires_at_secs),
                );
                if st.lexicons.len() >= self.limits.max_lexicons
                    && let Some(oldest_key) = st
                        .lexicons
                        .iter()
                        .min_by_key(|(_, v)| v.fetched_at_secs)
                        .map(|(k, _)| k.clone())
                {
                    st.lexicons.remove(&oldest_key);
                }
            }
            st.lexicons_next_expiry = st
                .lexicons_next_expiry
                .min(entry.stale_until_secs.max(entry.expires_at_secs));
            st.lexicons.insert(entry.nsid.clone(), entry);
            Ok(())
        })
    }
}

impl OAuthStorePurging for InMemoryOAuthStore {
    fn purge_expired(&self, now_secs: i64) -> BoxFuture<'_, Result<usize, OAuthServerError>> {
        Box::pin(async move {
            let mut st = self.state.lock().await;
            let before = st.requests.len()
                + st.browser_flows.len()
                + st.codes.len()
                + st.replay.len()
                + st.client_metadata.len()
                + st.lexicons.len();

            let st = &mut *st;
            // Force full sweeps (watermark reset) and recompute every watermark.
            st.requests_next_expiry = i64::MIN;
            st.browser_flows_next_expiry = i64::MIN;
            st.codes_next_expiry = i64::MIN;
            st.client_metadata_next_expiry = i64::MIN;
            st.lexicons_next_expiry = i64::MIN;
            st.spent_codes_next_expiry = i64::MIN;
            sweep_with_watermark(
                &mut st.requests,
                &mut st.requests_next_expiry,
                now_secs,
                |v| v.expires_at_secs,
            );
            sweep_with_watermark(
                &mut st.browser_flows,
                &mut st.browser_flows_next_expiry,
                now_secs,
                |v| v.expires_at_secs,
            );
            sweep_with_watermark(&mut st.codes, &mut st.codes_next_expiry, now_secs, |v| {
                v.expires_at_secs
            });
            st.code_binding_failures
                .retain(|k, _| st.codes.contains_key(k));
            compact_order(&st.requests, &mut st.requests_order, |v| v.created_at_secs);
            compact_order(&st.browser_flows, &mut st.browser_flows_order, |v| {
                v.created_at_secs
            });
            st.sweep_expired_replay(now_secs, None);
            st.pending_session_revocations
                .retain(|_, (_, exp)| now_secs < *exp);
            sweep_with_watermark(
                &mut st.client_metadata,
                &mut st.client_metadata_next_expiry,
                now_secs,
                |v| v.stale_until_secs.max(v.expires_at_secs),
            );
            sweep_with_watermark(
                &mut st.lexicons,
                &mut st.lexicons_next_expiry,
                now_secs,
                |v| v.stale_until_secs.max(v.expires_at_secs),
            );

            let expired_sessions = st.purge_expired_sessions(now_secs);
            let orphaned_spent = st.purge_orphaned_spent_codes(now_secs);

            let after = st.requests.len()
                + st.browser_flows.len()
                + st.codes.len()
                + st.replay.len()
                + st.client_metadata.len()
                + st.lexicons.len();
            Ok(before.saturating_sub(after) + expired_sessions + orphaned_spent)
        })
    }
}

#[cfg(all(test, not(target_arch = "wasm32")))]
mod tests {
    use super::*;

    fn small_limits(cap: usize) -> InMemoryOAuthStoreLimits {
        InMemoryOAuthStoreLimits {
            max_replay_entries: cap,
            max_requests: cap,
            max_browser_flows: cap,
            max_codes: cap,
            max_spent_codes: cap,
            max_sessions: cap,
            max_sessions_per_account: 64,
            max_device_accounts: cap,
            max_accounts_per_device: 64,
            max_client_metadata: cap,
            max_lexicons: cap,
        }
    }

    fn par(id: u8, created: i64, expires: i64) -> OAuthPushedAuthorizationRequest {
        OAuthPushedAuthorizationRequest {
            request_uri_digest: vec![id],
            client_id: "https://app.example/client.json".into(),
            redirect_uri: "https://app.example/cb".into(),
            scope: "atproto".into(),
            expanded_scope: None,
            permission_sets: Vec::new(),
            code_challenge: OAuthPkce::s256_challenge(
                "verifier-0123456789012345678901234567890123456789",
            ),
            state: None,
            response_mode: OAuthResponseMode::Query,
            dpop_jkt: None,
            login_hint: None,
            created_at_secs: created,
            expires_at_secs: expires,
        }
    }

    fn flow_at(id: u8, created: i64, expires: i64) -> OAuthBrowserFlowRecord {
        OAuthBrowserFlowRecord {
            flow_id_digest: vec![id],
            csrf_token_digest: vec![id],
            client_id: "https://app.example/client.json".into(),
            redirect_uri: "https://app.example/cb".into(),
            scope: "atproto".into(),
            expanded_scope: None,
            scope_descriptions: Vec::new(),
            permission_sets: Vec::new(),
            code_challenge: OAuthPkce::s256_challenge(
                "verifier-0123456789012345678901234567890123456789",
            ),
            state: None,
            response_mode: OAuthResponseMode::Query,
            dpop_jkt: None,
            login_hint: None,
            created_at_secs: created,
            expires_at_secs: expires,
        }
    }

    fn auth_code(id: u8, session_id: &str, created: i64, expires: i64) -> OAuthAuthorizationCode {
        OAuthAuthorizationCode {
            code_digest: vec![id],
            client_id: "https://app.example/client.json".into(),
            redirect_uri: "https://app.example/cb".into(),
            scope: "atproto".into(),
            expanded_scope: None,
            permission_sets: Vec::new(),
            code_challenge: OAuthPkce::s256_challenge(
                "verifier-0123456789012345678901234567890123456789",
            ),
            dpop_jkt: Some("jkt-1".into()),
            binding: OAuthGrantBinding::Subject {
                did: "did:plc:alice234567234567abcdefg".into(),
            },
            session_id: session_id.to_owned(),
            created_at_secs: created,
            expires_at_secs: expires,
        }
    }

    fn session(id: &str, created: i64, expires: i64) -> OAuthSession {
        OAuthSession {
            session_id: id.to_owned(),
            client_id: "https://app.example/client.json".into(),
            scope: "atproto".into(),
            expanded_scope: None,
            permission_sets: Vec::new(),
            pending_scope_upgrade: None,
            permissions_updated_at_secs: None,
            dpop_jkt: Some("jkt-1".into()),
            binding: OAuthGrantBinding::Subject {
                did: "did:plc:alice234567234567abcdefg".into(),
            },
            access_token_digest: id.as_bytes().to_vec(),
            refresh_token_digest: None,
            previous_refresh_token_digest: None,
            refresh_token_generation: 0,
            access_token_expires_at_secs: expires,
            created_at_secs: created,
            expires_at_secs: expires,
            hard_expires_at_secs: None,
            revoked_at_secs: None,
        }
    }

    fn lexicon(nsid: &str, fetched: i64, expires: i64) -> OAuthCachedLexicon {
        OAuthCachedLexicon {
            nsid: nsid.to_owned(),
            source_did: None,
            raw_json: b"{}".to_vec(),
            cid: None,
            fetched_at_secs: fetched,
            expires_at_secs: expires,
            stale_until_secs: expires,
        }
    }

    #[tokio::test]
    #[allow(clippy::too_many_lines)]
    async fn in_memory_store_enforces_hard_capacity_bounds_across_all_tables() {
        let store = InMemoryOAuthStore::with_limits(small_limits(2));
        let verifier = "verifier-0123456789012345678901234567890123456789";

        // 1. Replay table: fails closed when full of unexpired entries, evicts expired first.
        assert!(
            store
                .record_if_fresh(OAuthReplayNamespace::DpopProof, vec![1], 110, 100)
                .await
                .unwrap()
        );
        assert!(
            store
                .record_if_fresh(OAuthReplayNamespace::DpopProof, vec![2], 120, 100)
                .await
                .unwrap()
        );
        assert!(matches!(
            store
                .record_if_fresh(OAuthReplayNamespace::DpopProof, vec![3], 130, 100)
                .await,
            Err(OAuthServerError::Unavailable(_))
        ));
        // At t=110 entry [1] expires and is evicted so [3] succeeds.
        assert!(
            store
                .record_if_fresh(OAuthReplayNamespace::DpopProof, vec![3], 130, 110)
                .await
                .unwrap()
        );
        assert_eq!(store.replay_len().await, 2);

        // 2. PAR requests: evicts expired first, then the oldest (never fails closed).
        store.store_pushed_request(par(1, 100, 110)).await.unwrap();
        store.store_pushed_request(par(2, 101, 120)).await.unwrap();
        store.store_pushed_request(par(3, 105, 130)).await.unwrap();
        assert!(
            store
                .consume_pushed_request(&[1], 105)
                .await
                .unwrap()
                .is_none()
        );
        store.store_pushed_request(par(4, 115, 150)).await.unwrap();
        assert!(
            store
                .consume_pushed_request(&[2], 115)
                .await
                .unwrap()
                .is_none()
        );
        assert!(
            store
                .consume_pushed_request(&[3], 116)
                .await
                .unwrap()
                .is_some()
        );
        assert!(
            store
                .consume_pushed_request(&[4], 116)
                .await
                .unwrap()
                .is_some()
        );

        // 3. Browser flows: evicts expired (by the new flow's own created_at), then oldest.
        store
            .store_browser_flow(flow_at(1, 100, 120))
            .await
            .unwrap();
        store
            .store_browser_flow(flow_at(2, 101, 130))
            .await
            .unwrap();
        store
            .store_browser_flow(flow_at(3, 102, 140))
            .await
            .unwrap();
        assert!(
            store
                .consume_browser_flow(&[1], 102)
                .await
                .unwrap()
                .is_none()
        );
        assert!(
            store
                .consume_browser_flow(&[2], 102)
                .await
                .unwrap()
                .is_some()
        );
        assert!(
            store
                .consume_browser_flow(&[3], 102)
                .await
                .unwrap()
                .is_some()
        );

        // 4. Authorization codes: fails closed when full, evicts expired first.
        store
            .store_authorization_code(auth_code(1, "s1", 100, 110))
            .await
            .unwrap();
        store
            .store_authorization_code(auth_code(2, "s2", 100, 120))
            .await
            .unwrap();
        assert!(matches!(
            store
                .store_authorization_code(auth_code(3, "s3", 105, 130))
                .await,
            Err(OAuthServerError::Unavailable(_))
        ));
        store
            .store_authorization_code(auth_code(3, "s3", 115, 140))
            .await
            .unwrap();

        // 5. Spent codes: fails closed when full of unexpired spent codes; evicts orphaned expired.
        let consume = |digest: &'static [u8], now: i64| ConsumeAuthorizationCodeParams {
            code_digest: digest,
            client_id: "https://app.example/client.json",
            redirect_uri: "https://app.example/cb",
            dpop_jkt: "jkt-1",
            code_verifier: verifier,
            now_secs: now,
        };
        assert!(matches!(
            store
                .consume_authorization_code(consume(&[2], 116))
                .await
                .unwrap(),
            OAuthCodeConsumeResult::Consumed(_)
        ));
        assert!(matches!(
            store
                .consume_authorization_code(consume(&[3], 116))
                .await
                .unwrap(),
            OAuthCodeConsumeResult::Consumed(_)
        ));
        store
            .store_authorization_code(auth_code(4, "s4", 116, 150))
            .await
            .unwrap();
        assert!(matches!(
            store.consume_authorization_code(consume(&[4], 117)).await,
            Err(OAuthServerError::Unavailable(_))
        ));
        // Once spent code [2] (orphan, expires at 120) expires, consuming [4] succeeds.
        assert!(matches!(
            store
                .consume_authorization_code(consume(&[4], 125))
                .await
                .unwrap(),
            OAuthCodeConsumeResult::Consumed(_)
        ));

        // 6. Sessions: fails closed when full, evicts expired first.
        store
            .store_session(session("sess-1", 100, 110))
            .await
            .unwrap();
        store
            .store_session(session("sess-2", 100, 120))
            .await
            .unwrap();
        assert!(matches!(
            store.store_session(session("sess-3", 105, 130)).await,
            Err(OAuthServerError::Unavailable(_))
        ));
        store
            .store_session(session("sess-3", 115, 150))
            .await
            .unwrap();
        assert_eq!(store.snapshot_sessions().await.len(), 2);

        // 7. Device accounts: fails closed when full; existing entry still returns Ok.
        store
            .create_or_get_device_account("d1".into(), "a1".into(), "did:plc:1".into(), 100)
            .await
            .unwrap();
        store
            .create_or_get_device_account("d2".into(), "a2".into(), "did:plc:2".into(), 100)
            .await
            .unwrap();
        assert!(matches!(
            store
                .create_or_get_device_account("d3".into(), "a3".into(), "did:plc:3".into(), 100)
                .await,
            Err(OAuthServerError::Unavailable(_))
        ));
        assert_eq!(
            store
                .create_or_get_device_account("d1".into(), "a1".into(), "did:plc:1".into(), 100)
                .await
                .unwrap()
                .did,
            "did:plc:1"
        );

        // 8. Lexicons cache: evicts expired first, then oldest fetched_at_secs.
        store
            .put_cached_lexicon(lexicon("com.example.one", 100, 200))
            .await
            .unwrap();
        store
            .put_cached_lexicon(lexicon("com.example.two", 110, 200))
            .await
            .unwrap();
        store
            .put_cached_lexicon(lexicon("com.example.three", 120, 200))
            .await
            .unwrap();
        assert!(
            store
                .get_cached_lexicon("com.example.one")
                .await
                .unwrap()
                .is_none()
        );
        assert!(
            store
                .get_cached_lexicon("com.example.two")
                .await
                .unwrap()
                .is_some()
        );
        assert!(
            store
                .get_cached_lexicon("com.example.three")
                .await
                .unwrap()
                .is_some()
        );
    }

    #[tokio::test]
    async fn purge_expired_cleans_lexicons_and_orphaned_spent_codes_without_dropping_live_sessions()
    {
        let store = InMemoryOAuthStore::new();
        let verifier = "verifier-0123456789012345678901234567890123456789";

        // Lexicon cache: one expired, one live.
        store
            .put_cached_lexicon(lexicon("com.example.expired", 100, 150))
            .await
            .unwrap();
        store
            .put_cached_lexicon(lexicon("com.example.live", 100, 500))
            .await
            .unwrap();

        // Spent code #1 has no corresponding session (orphaned) and expires at 150.
        // Spent code #2 belongs to a live session expiring at 500.
        store
            .store_authorization_code(auth_code(1, "orphan-sess", 100, 150))
            .await
            .unwrap();
        store
            .store_authorization_code(auth_code(2, "live-sess", 100, 150))
            .await
            .unwrap();
        store
            .store_session(session("live-sess", 100, 500))
            .await
            .unwrap();

        for digest in [&[1_u8][..], &[2_u8][..]] {
            let res = store
                .consume_authorization_code(ConsumeAuthorizationCodeParams {
                    code_digest: digest,
                    client_id: "https://app.example/client.json",
                    redirect_uri: "https://app.example/cb",
                    dpop_jkt: "jkt-1",
                    code_verifier: verifier,
                    now_secs: 110,
                })
                .await
                .unwrap();
            assert!(matches!(res, OAuthCodeConsumeResult::Consumed(_)));
        }

        // Purge at t=200: removes expired lexicon + orphaned spent code #1, keeps live lexicon
        // and spent code #2 (whose session is still active).
        let purged = store.purge_expired(200).await.unwrap();
        assert_eq!(purged, 2);
        assert!(
            store
                .get_cached_lexicon("com.example.expired")
                .await
                .unwrap()
                .is_none()
        );
        assert!(
            store
                .get_cached_lexicon("com.example.live")
                .await
                .unwrap()
                .is_some()
        );

        // Orphaned spent code #1 is gone -> NotFound.
        let orphan_replay = store
            .consume_authorization_code(ConsumeAuthorizationCodeParams {
                code_digest: &[1],
                client_id: "https://app.example/client.json",
                redirect_uri: "https://app.example/cb",
                dpop_jkt: "jkt-1",
                code_verifier: verifier,
                now_secs: 200,
            })
            .await
            .unwrap();
        assert_eq!(orphan_replay, OAuthCodeConsumeResult::NotFound);

        // Live-session spent code #2 is still retained -> Replayed & revokes live-sess.
        let live_replay = store
            .consume_authorization_code(ConsumeAuthorizationCodeParams {
                code_digest: &[2],
                client_id: "https://app.example/client.json",
                redirect_uri: "https://app.example/cb",
                dpop_jkt: "jkt-1",
                code_verifier: verifier,
                now_secs: 200,
            })
            .await
            .unwrap();
        assert_eq!(live_replay, OAuthCodeConsumeResult::Replayed);
        assert!(
            store
                .lookup_session("live-sess")
                .await
                .unwrap()
                .unwrap()
                .revoked_at_secs
                .is_some()
        );
    }

    #[tokio::test]
    async fn standalone_record_if_fresh_sweeps_expired_entries_without_purge_expired() {
        let store = InMemoryOAuthStore::new();
        for i in 0_u32..100 {
            assert!(
                store
                    .record_if_fresh(
                        OAuthReplayNamespace::ServiceAuth,
                        i.to_be_bytes().to_vec(),
                        1_010,
                        1_000,
                    )
                    .await
                    .unwrap()
            );
        }
        assert_eq!(store.replay_len().await, 100);

        // Advance past expiry and issue two fresh calls (never calling purge_expired):
        // amortized 64-entry batches reclaim all 100 expired digests cleanly.
        assert!(
            store
                .record_if_fresh(
                    OAuthReplayNamespace::ServiceAuth,
                    b"fresh-1".to_vec(),
                    1_100,
                    1_020
                )
                .await
                .unwrap()
        );
        assert!(
            store
                .record_if_fresh(
                    OAuthReplayNamespace::ServiceAuth,
                    b"fresh-2".to_vec(),
                    1_100,
                    1_020
                )
                .await
                .unwrap()
        );
        assert_eq!(store.replay_len().await, 2);
    }

    /// Item E: a pre-auth flood of PARs / browser flows must not block new logins.
    #[tokio::test]
    async fn par_and_browser_flow_floods_evict_oldest_instead_of_failing_closed() {
        let store = InMemoryOAuthStore::with_limits(small_limits(3));
        for id in 0..10_u8 {
            let created = 1_000 + i64::from(id);
            store
                .store_pushed_request(par(id, created, created + 90))
                .await
                .unwrap();
            store
                .store_browser_flow(flow_at(id, created, created + 600))
                .await
                .unwrap();
        }
        for id in 0..7_u8 {
            assert!(
                store
                    .consume_pushed_request(&[id], 1_010)
                    .await
                    .unwrap()
                    .is_none()
            );
            assert!(
                store
                    .consume_browser_flow(&[id], 1_010)
                    .await
                    .unwrap()
                    .is_none()
            );
        }
        for id in 7..10_u8 {
            assert!(
                store
                    .consume_pushed_request(&[id], 1_010)
                    .await
                    .unwrap()
                    .is_some()
            );
            assert!(
                store
                    .consume_browser_flow(&[id], 1_010)
                    .await
                    .unwrap()
                    .is_some()
            );
        }
    }

    /// Item H: the browser-flow capacity sweep uses the new flow's own clock, so it works on a
    /// fresh store (no prior observed time) and expired flows are reclaimed before any eviction.
    #[tokio::test]
    async fn browser_flow_sweep_uses_record_created_at_on_fresh_store() {
        let store = InMemoryOAuthStore::with_limits(small_limits(2));
        store
            .store_browser_flow(flow_at(1, 100, 110))
            .await
            .unwrap();
        store
            .store_browser_flow(flow_at(2, 100, 500))
            .await
            .unwrap();
        // Created after flow 1 expired: flow 1 is swept, flow 2 (unexpired, oldest) survives.
        store
            .store_browser_flow(flow_at(3, 200, 600))
            .await
            .unwrap();
        assert!(
            store
                .consume_browser_flow(&[2], 201)
                .await
                .unwrap()
                .is_some()
        );
        assert!(
            store
                .consume_browser_flow(&[3], 201)
                .await
                .unwrap()
                .is_some()
        );
    }

    /// Item E guard: replay, code and spent-code tables stay fail-closed.
    #[tokio::test]
    async fn security_state_tables_still_fail_closed_at_capacity() {
        let store = InMemoryOAuthStore::with_limits(small_limits(1));
        assert!(
            store
                .record_if_fresh(OAuthReplayNamespace::DpopProof, vec![1], 200, 100)
                .await
                .unwrap()
        );
        assert!(
            store
                .record_if_fresh(OAuthReplayNamespace::DpopProof, vec![2], 200, 100)
                .await
                .is_err()
        );
        assert!(
            !store
                .record_if_fresh(OAuthReplayNamespace::DpopProof, vec![1], 200, 150)
                .await
                .unwrap()
        );
        store
            .store_authorization_code(auth_code(1, "s1", 100, 200))
            .await
            .unwrap();
        assert!(
            store
                .store_authorization_code(auth_code(2, "s2", 100, 200))
                .await
                .is_err()
        );
    }

    fn account_session(id: &str, did: &str, created: i64) -> OAuthSession {
        let mut s = session(id, created, created + 1_000_000);
        s.binding = OAuthGrantBinding::Subject {
            did: did.to_owned(),
        };
        s.refresh_token_digest = Some(format!("rt-{id}").into_bytes());
        s
    }

    /// Item F: one account looping logins recycles its own sessions instead of locking out the
    /// global session table; other accounts are unaffected.
    #[tokio::test]
    async fn per_account_session_cap_evicts_that_accounts_oldest_session() {
        let mut limits = small_limits(10);
        limits.max_sessions_per_account = 3;
        let store = InMemoryOAuthStore::with_limits(limits);
        store
            .store_session(account_session("bob-1", "did:plc:bob", 100))
            .await
            .unwrap();
        for i in 0..50 {
            store
                .store_session(account_session(
                    &format!("mal-{i}"),
                    "did:plc:mallory",
                    101 + i,
                ))
                .await
                .unwrap();
        }
        let sessions = store.snapshot_sessions().await;
        assert_eq!(sessions.len(), 4);
        let mut mallory: Vec<_> = sessions
            .iter()
            .filter(|s| s.binding.did() == "did:plc:mallory")
            .map(|s| s.session_id.clone())
            .collect();
        mallory.sort();
        assert_eq!(mallory, ["mal-47", "mal-48", "mal-49"]);
        // Evicted sessions' token indexes are gone too.
        assert!(
            store
                .lookup_by_access_token_digest(b"mal-0")
                .await
                .unwrap()
                .is_none()
        );
        assert!(
            store
                .lookup_by_token_digest(b"rt-mal-0")
                .await
                .unwrap()
                .is_none()
        );
        assert!(
            store
                .lookup_by_token_digest(b"rt-mal-49")
                .await
                .unwrap()
                .is_some()
        );
        // Another account still logs in; bob's session survived.
        store
            .store_session(account_session("carol-1", "did:plc:carol", 200))
            .await
            .unwrap();
        assert!(store.lookup_session("bob-1").await.unwrap().is_some());
        assert_eq!(InMemoryOAuthStoreLimits::default().max_sessions, 1_000_000);
        assert_eq!(
            InMemoryOAuthStoreLimits::default().max_sessions_per_account,
            64
        );
    }

    /// Item F: per-device account cap evicts that device's oldest binding.
    #[tokio::test]
    async fn per_device_account_cap_evicts_that_devices_oldest_account() {
        let mut limits = small_limits(100);
        limits.max_accounts_per_device = 2;
        let store = InMemoryOAuthStore::with_limits(limits);
        for i in 0..5 {
            store
                .create_or_get_device_account(
                    "dev-1".into(),
                    format!("acct-{i}"),
                    "did:plc:x".into(),
                    100 + i,
                )
                .await
                .unwrap();
        }
        store
            .create_or_get_device_account("dev-2".into(), "acct-0".into(), "did:plc:y".into(), 200)
            .await
            .unwrap();
        for i in 0..3 {
            assert!(
                store
                    .lookup_device_account("dev-1", &format!("acct-{i}"))
                    .await
                    .unwrap()
                    .is_none()
            );
        }
        for i in 3..5 {
            assert!(
                store
                    .lookup_device_account("dev-1", &format!("acct-{i}"))
                    .await
                    .unwrap()
                    .is_some()
            );
        }
        assert!(
            store
                .lookup_device_account("dev-2", "acct-0")
                .await
                .unwrap()
                .is_some()
        );
    }

    /// Item G: at capacity with nothing expired yet, the sweep is skipped via the watermark, and
    /// once the earliest expiry passes the sweep runs again.
    #[tokio::test]
    async fn capacity_sweeps_are_gated_by_next_expiry_watermark() {
        let store = InMemoryOAuthStore::with_limits(small_limits(2));
        store
            .store_authorization_code(auth_code(1, "s1", 100, 150))
            .await
            .unwrap();
        store
            .store_authorization_code(auth_code(2, "s2", 100, 200))
            .await
            .unwrap();
        assert!(
            store
                .store_authorization_code(auth_code(3, "s3", 120, 300))
                .await
                .is_err()
        );
        assert_eq!(store.state.lock().await.codes_next_expiry, 150);
        store
            .store_authorization_code(auth_code(3, "s3", 150, 300))
            .await
            .unwrap();
        assert_eq!(store.state.lock().await.codes_next_expiry, 200);
    }
}

use std::cmp::Reverse;
use std::collections::{BinaryHeap, HashMap};
use std::sync::Arc;
use std::time::Duration;

use async_lock::Mutex;
use petrel::rt::{BoxFuture, MaybeSend, MaybeSync};
use serde::{Deserialize, Serialize};
use serde_json::Value as JsonValue;
use url::Url;
use web_time::Instant;
use zeroize::Zeroize as _;

use crate::clients::validate_discoverable_client_id;
use crate::dpop::{
    DpopValidationContext, OAuthDpopError, OAuthDpopNonceService, OAuthDpopProofValidator,
    OAuthDpopReplayChecker,
};
use crate::error::OAuthServerError;
use crate::http::{OAuthHttpHeaders, OAuthHttpRequest, OAuthHttpResponse};
use crate::jose::{OAuthCompactJwt, OAuthJsonWebKey, OAuthJsonWebKeySet, OAuthSigningKey};
use crate::support::{
    ConstantTime, DigestPurpose, OAuthClock, OAuthKeyedDigest, OAuthRandomSource, StrictJson,
    SystemOAuthClock, SystemOAuthRandomSource, raw_url_has_userinfo,
};

/// Maximum JSON or form request body size accepted by CAB enrollment and assertion endpoints (16 KiB).
pub const MAX_CAB_BODY_BYTES: usize = 16 * 1024;

/// OAuth-style error returned by the Client Assertion Backend (CAB).
#[derive(Debug, Clone, PartialEq, Eq, thiserror::Error)]
#[error("{error}: {description}")]
pub struct CabRequestError {
    pub status: u16,
    pub error: String,
    pub description: String,
}

impl CabRequestError {
    /// `400 invalid_dpop_proof`.
    pub fn invalid_dpop_proof(description: impl Into<String>) -> Self {
        Self {
            status: 400,
            error: "invalid_dpop_proof".into(),
            description: description.into(),
        }
    }

    /// `400 invalid_request`.
    pub fn invalid_request(description: impl Into<String>) -> Self {
        Self {
            status: 400,
            error: "invalid_request".into(),
            description: description.into(),
        }
    }

    /// `400 use_dpop_nonce`.
    pub fn use_dpop_nonce() -> Self {
        Self {
            status: 400,
            error: "use_dpop_nonce".into(),
            description: "A DPoP nonce is required; retry with the DPoP-Nonce header value".into(),
        }
    }

    /// `403 access_denied`.
    pub fn access_denied(description: impl Into<String>) -> Self {
        Self {
            status: 403,
            error: "access_denied".into(),
            description: description.into(),
        }
    }

    /// `429 rate_limited`.
    pub fn rate_limited() -> Self {
        Self {
            status: 429,
            error: "rate_limited".into(),
            description: "Too many requests".into(),
        }
    }

    /// `503 temporarily_unavailable`.
    pub fn temporarily_unavailable(description: impl Into<String>) -> Self {
        Self {
            status: 503,
            error: "temporarily_unavailable".into(),
            description: description.into(),
        }
    }
}

/// Configuration for [`CabServerCore`].
#[derive(Debug, Clone)]
pub struct CabServerConfig {
    /// Public base URL of this CAB server (`https://client.example.com` or `http://127.0.0.1:PORT` in tests).
    pub public_base_url: String,
    /// `client_id` stamped into `iss` and `sub` of minted `private_key_jwt` assertions.
    pub client_id: String,
    /// Optional explicit OAuth client metadata document served at `/.well-known/oauth-client-metadata.json`.
    pub client_metadata: Option<JsonValue>,
    /// Allowed target authorization server issuer URLs (`aud`). Empty fails closed.
    pub allowed_audiences: Vec<String>,
    /// Allowed `Origin` header values (empty fails closed for any request with an `Origin` header).
    pub allowed_origins: Vec<String>,
    /// DPoP JWK thumbprints (`jkt`) explicitly denied from requesting assertions.
    pub denied_jkts: Vec<String>,
    /// Require a valid `DPoP-Nonce` on `/v1/devices/register`, `/oauth/client-assertion`, and `/v1/assertions` (default `true`).
    pub require_dpop_nonce: bool,
    /// Require prior `/v1/devices/register` enrollment before minting assertions (default `false`; open enrollment by DPoP key unless set).
    pub require_registered_device: bool,
    /// Assertion lifetime in seconds (default 60s, clamped to `1..=60` per ATProto OAuth).
    pub assertion_lifetime_secs: i64,
    /// DPoP nonce rotation interval in seconds.
    pub nonce_rotation_interval_secs: i64,
    /// Maximum requests per sliding window in [`CabRateLimiter`].
    pub rate_limit_max_requests: usize,
    /// Sliding window length in seconds in [`CabRateLimiter`].
    pub rate_limit_window_secs: i64,
    /// Maximum distinct rate-limit bucket keys tracked per limiter (default 10,000). When a
    /// limiter's map is full of live buckets, already-tracked keys stay enforced and new keys are
    /// admitted without a bucket (fail open), so key spraying cannot lock out new clients.
    pub rate_limit_max_keys: usize,
    /// Test-only escape hatch permitting exact loopback `http://127.0.0.1`/`http://localhost`/`http://[::1]`
    /// URLs in `public_base_url`, `client_id`, and `allowed_audiences`.
    #[cfg(any(test, feature = "test-support"))]
    pub allow_loopback_http_for_testing: bool,
}

impl CabServerConfig {
    /// Creates default CAB configuration for `public_base_url` and `client_id`.
    pub fn new(public_base_url: impl Into<String>, client_id: impl Into<String>) -> Self {
        Self {
            public_base_url: public_base_url.into().trim_end_matches('/').to_owned(),
            client_id: client_id.into(),
            client_metadata: None,
            allowed_audiences: Vec::new(),
            allowed_origins: Vec::new(),
            denied_jkts: Vec::new(),
            require_dpop_nonce: true,
            require_registered_device: false,
            assertion_lifetime_secs: 60,
            nonce_rotation_interval_secs: 180,
            rate_limit_max_requests: 60,
            rate_limit_window_secs: 60,
            rate_limit_max_keys: 10_000,
            #[cfg(any(test, feature = "test-support"))]
            allow_loopback_http_for_testing: false,
        }
    }

    #[inline]
    const fn allows_loopback_http(&self) -> bool {
        #[cfg(any(test, feature = "test-support"))]
        {
            self.allow_loopback_http_for_testing
        }
        #[cfg(not(any(test, feature = "test-support")))]
        {
            false
        }
    }
}

/// Collection of active + retiring EC signing keys used by [`CabAssertionMinter`].
///
/// Fields are private and mutated exclusively through validated methods so `active_kid` always
/// references a key present in the store.
#[derive(Debug, Clone)]
pub struct CabKeyStore {
    keys: Vec<OAuthSigningKey>,
    active_kid: String,
}

impl CabKeyStore {
    /// Creates a keystore ensuring `active_kid` is non-empty and exists among `keys`.
    pub fn new(
        keys: Vec<OAuthSigningKey>,
        active_kid: impl Into<String>,
    ) -> Result<Self, OAuthServerError> {
        let active_kid = active_kid.into();
        if active_kid.is_empty() {
            return Err(OAuthServerError::Malformed(
                "CAB active_kid must not be empty".into(),
            ));
        }
        if !keys
            .iter()
            .any(|k| k.key_id.as_deref() == Some(active_kid.as_str()))
        {
            return Err(OAuthServerError::Malformed(
                "CAB active_kid is missing from CabKeyStore".into(),
            ));
        }
        Ok(Self { keys, active_kid })
    }

    /// Returns all active and retiring signing keys in this store.
    pub fn keys(&self) -> &[OAuthSigningKey] {
        &self.keys
    }

    /// Returns the currently active key identifier.
    pub fn active_kid(&self) -> &str {
        &self.active_kid
    }

    /// Returns the active signing key without panicking.
    pub fn active_key(&self) -> Result<&OAuthSigningKey, OAuthServerError> {
        self.keys
            .iter()
            .find(|k| k.key_id.as_deref() == Some(self.active_kid.as_str()))
            .ok_or_else(|| {
                OAuthServerError::Malformed("CAB active_kid is missing from CabKeyStore".into())
            })
    }

    /// Switches `active_kid` to another key already present in this store.
    pub fn set_active_kid(&mut self, kid: impl Into<String>) -> Result<(), OAuthServerError> {
        let kid = kid.into();
        if kid.is_empty()
            || !self
                .keys
                .iter()
                .any(|k| k.key_id.as_deref() == Some(kid.as_str()))
        {
            return Err(OAuthServerError::Malformed(
                "CAB active_kid is missing from CabKeyStore".into(),
            ));
        }
        self.active_kid = kid;
        Ok(())
    }

    /// Adds a signing key with a unique non-empty `key_id` to this store.
    pub fn add_key(&mut self, key: OAuthSigningKey) -> Result<(), OAuthServerError> {
        let Some(ref kid) = key.key_id else {
            return Err(OAuthServerError::Malformed(
                "CAB signing key must carry a key_id".into(),
            ));
        };
        if kid.is_empty() {
            return Err(OAuthServerError::Malformed(
                "CAB signing key key_id must not be empty".into(),
            ));
        }
        if self
            .keys
            .iter()
            .any(|existing| existing.key_id.as_deref() == Some(kid.as_str()))
        {
            return Err(OAuthServerError::Malformed(
                "CAB key_id already exists in CabKeyStore".into(),
            ));
        }
        self.keys.push(key);
        Ok(())
    }

    /// Adds `new_key` and promotes it to the active signing key atomically.
    pub fn rotate_active_key(&mut self, new_key: OAuthSigningKey) -> Result<(), OAuthServerError> {
        let kid = new_key.key_id.clone().ok_or_else(|| {
            OAuthServerError::Malformed("CAB signing key must carry a key_id".into())
        })?;
        self.add_key(new_key)?;
        self.active_kid = kid;
        Ok(())
    }

    /// Removes a retiring key by `kid`, refusing to remove the currently active key.
    pub fn remove_retiring_key(&mut self, kid: &str) -> Result<bool, OAuthServerError> {
        if kid == self.active_kid {
            return Err(OAuthServerError::Malformed(
                "cannot remove the active signing key from CabKeyStore".into(),
            ));
        }
        let before = self.keys.len();
        self.keys.retain(|k| k.key_id.as_deref() != Some(kid));
        Ok(self.keys.len() < before)
    }

    /// Public JWKS published at `/.well-known/jwks.json`.
    pub fn public_jwks(&self) -> Result<OAuthJsonWebKeySet, OAuthServerError> {
        let keys = self
            .keys
            .iter()
            .map(|k| k.public_jwk(true))
            .collect::<Result<Vec<_>, _>>()?;
        Ok(OAuthJsonWebKeySet::new(keys))
    }
}

/// Request context handed to [`CabEnrollmentAuthorizer`] on `POST /v1/devices/register`.
#[derive(Clone)]
pub struct CabEnrollmentRequest<'a> {
    pub device_id: &'a str,
    pub dpop_jkt: &'a str,
    pub headers: &'a OAuthHttpHeaders,
    pub remote_address: Option<&'a str>,
}

impl std::fmt::Debug for CabEnrollmentRequest<'_> {
    fn fmt(&self, f: &mut std::fmt::Formatter<'_>) -> std::fmt::Result {
        f.debug_struct("CabEnrollmentRequest")
            .field("device_id", &self.device_id)
            .field("dpop_jkt", &self.dpop_jkt)
            .field("headers", &self.headers)
            .field("remote_address", &self.remote_address)
            .finish()
    }
}

/// Pluggable enrollment authorization hook invoked on `POST /v1/devices/register` after DPoP
/// proof verification and `denied_jkts` enforcement.
///
/// [`CabServerCore`] defaults to [`DenyAllEnrollmentAuthorizer`] (fail-closed) unless configured
/// explicitly via [`CabServerCore::with_enrollment_authorizer`].
pub trait CabEnrollmentAuthorizer: MaybeSend + MaybeSync {
    fn authorize_enrollment<'a>(
        &'a self,
        request: CabEnrollmentRequest<'a>,
    ) -> BoxFuture<'a, Result<(), CabRequestError>>;
}

/// Default fail-closed enrollment authorizer rejecting all `/v1/devices/register` calls.
#[derive(Debug, Default, Clone, Copy)]
pub struct DenyAllEnrollmentAuthorizer;

impl CabEnrollmentAuthorizer for DenyAllEnrollmentAuthorizer {
    fn authorize_enrollment<'a>(
        &'a self,
        _request: CabEnrollmentRequest<'a>,
    ) -> BoxFuture<'a, Result<(), CabRequestError>> {
        Box::pin(async {
            Err(CabRequestError::access_denied(
                "device enrollment requires a configured enrollment authorizer",
            ))
        })
    }
}

/// Explicit opt-in enrollment authorizer allowing any DPoP-authenticated device to register.
#[derive(Debug, Default, Clone, Copy)]
pub struct AllowAllEnrollmentAuthorizer;

impl CabEnrollmentAuthorizer for AllowAllEnrollmentAuthorizer {
    fn authorize_enrollment<'a>(
        &'a self,
        _request: CabEnrollmentRequest<'a>,
    ) -> BoxFuture<'a, Result<(), CabRequestError>> {
        Box::pin(async { Ok(()) })
    }
}

/// Device registration entry mapping a device ID to its DPoP JWK thumbprint (`jkt`).
#[derive(Debug, Clone, PartialEq, Eq)]
pub struct CabRegisteredDevice {
    pub device_id: String,
    pub dpop_jkt: String,
    pub public_jwk: Option<OAuthJsonWebKey>,
    pub registered_at_secs: i64,
}

/// Persistence abstraction for enrolled mobile/desktop client devices allowed to request assertions.
pub trait CabDeviceStore: MaybeSend + MaybeSync {
    fn register_device(
        &self,
        device: CabRegisteredDevice,
    ) -> BoxFuture<'_, Result<(), CabRequestError>>;

    fn lookup_device(
        &self,
        device_id: &str,
    ) -> BoxFuture<'_, Result<Option<CabRegisteredDevice>, CabRequestError>>;
}

#[derive(Debug, Clone)]
enum DeviceExpiry {
    Monotonic(Instant),
    WallClockSecs(i64),
}

#[derive(Debug, Clone)]
struct StoredDeviceEntry {
    device: CabRegisteredDevice,
    expires: DeviceExpiry,
}

/// Bounded, TTL-expiring in-memory device store for CAB servers.
///
/// Defaults to [`Self::DEFAULT_CAPACITY`] (100,000 devices) and [`Self::DEFAULT_TTL_SECS`]
/// (90 days), using a monotonic clock (`web_time::Instant`) unless an explicit [`OAuthClock`] is
/// configured via [`Self::with_clock`].
pub struct InMemoryCabDeviceStore {
    capacity: usize,
    ttl_secs: i64,
    clock: Option<Arc<dyn OAuthClock>>,
    devices: Mutex<HashMap<String, StoredDeviceEntry>>,
}

impl std::fmt::Debug for InMemoryCabDeviceStore {
    fn fmt(&self, f: &mut std::fmt::Formatter<'_>) -> std::fmt::Result {
        f.debug_struct("InMemoryCabDeviceStore")
            .field("capacity", &self.capacity)
            .field("ttl_secs", &self.ttl_secs)
            .finish_non_exhaustive()
    }
}

impl Default for InMemoryCabDeviceStore {
    fn default() -> Self {
        Self::new()
    }
}

impl InMemoryCabDeviceStore {
    /// Default hard cap of live registered devices.
    pub const DEFAULT_CAPACITY: usize = 100_000;
    /// Default registration TTL (90 days).
    pub const DEFAULT_TTL_SECS: i64 = 90 * 24 * 60 * 60;

    /// Creates an empty device store with default capacity (100,000) and TTL (90 days).
    pub fn new() -> Self {
        Self::with_capacity_and_ttl(Self::DEFAULT_CAPACITY, Self::DEFAULT_TTL_SECS)
    }

    /// Creates an empty device store bounded to `capacity` devices with the default 90-day TTL.
    pub fn with_capacity(capacity: usize) -> Self {
        Self::with_capacity_and_ttl(capacity, Self::DEFAULT_TTL_SECS)
    }

    /// Creates an empty device store bounded to `capacity` devices and `ttl_secs` TTL (min 1s).
    pub fn with_capacity_and_ttl(capacity: usize, ttl_secs: i64) -> Self {
        Self {
            capacity: capacity.max(1),
            ttl_secs: ttl_secs.max(1),
            clock: None,
            devices: Mutex::new(HashMap::new()),
        }
    }

    /// Injects a deterministic [`OAuthClock`] for TTL enforcement (primarily for tests).
    #[must_use]
    pub fn with_clock(mut self, clock: Arc<dyn OAuthClock>) -> Self {
        self.clock = Some(clock);
        self
    }

    /// Returns the number of currently stored (possibly unexpired) device records.
    pub async fn len(&self) -> usize {
        self.devices.lock().await.len()
    }

    /// Returns `true` if no devices are currently stored.
    pub async fn is_empty(&self) -> bool {
        self.len().await == 0
    }

    fn is_expired(&self, entry: &StoredDeviceEntry) -> bool {
        match (&self.clock, &entry.expires) {
            (Some(clock), DeviceExpiry::WallClockSecs(exp)) => clock.now_secs() >= *exp,
            (None, DeviceExpiry::Monotonic(exp)) => Instant::now() >= *exp,
            (Some(clock), DeviceExpiry::Monotonic(exp)) => {
                let _ = clock;
                Instant::now() >= *exp
            }
            (None, DeviceExpiry::WallClockSecs(_)) => false,
        }
    }

    fn next_expiry(&self) -> DeviceExpiry {
        if let Some(clock) = &self.clock {
            DeviceExpiry::WallClockSecs(clock.now_secs().saturating_add(self.ttl_secs))
        } else {
            let dur = Duration::from_secs(u64::try_from(self.ttl_secs).unwrap_or(1));
            DeviceExpiry::Monotonic(Instant::now() + dur)
        }
    }
}

impl CabDeviceStore for InMemoryCabDeviceStore {
    fn register_device(
        &self,
        device: CabRegisteredDevice,
    ) -> BoxFuture<'_, Result<(), CabRequestError>> {
        Box::pin(async move {
            let mut devices = self.devices.lock().await;
            if let Some(existing) = devices.get(&device.device_id) {
                if !self.is_expired(existing) {
                    if ConstantTime::equal(&existing.device.dpop_jkt, &device.dpop_jkt) {
                        return Ok(());
                    }
                    return Err(CabRequestError {
                        status: 409,
                        error: "device_already_registered".into(),
                        description: "device_id is already registered to a different key".into(),
                    });
                }
                devices.remove(&device.device_id);
            }
            if devices.len() >= self.capacity {
                devices.retain(|_, entry| !self.is_expired(entry));
                if devices.len() >= self.capacity {
                    return Err(CabRequestError::temporarily_unavailable(
                        "CAB device store capacity exceeded",
                    ));
                }
            }
            let expires = self.next_expiry();
            devices.insert(
                device.device_id.clone(),
                StoredDeviceEntry { device, expires },
            );
            Ok(())
        })
    }

    fn lookup_device(
        &self,
        device_id: &str,
    ) -> BoxFuture<'_, Result<Option<CabRegisteredDevice>, CabRequestError>> {
        let id = device_id.to_owned();
        Box::pin(async move {
            let mut devices = self.devices.lock().await;
            let Some(entry) = devices.get(&id) else {
                return Ok(None);
            };
            if self.is_expired(entry) {
                devices.remove(&id);
                return Ok(None);
            }
            Ok(Some(entry.device.clone()))
        })
    }
}

/// Replay prevention interface for CAB DPoP proof `jti` values.
pub trait CabReplayStore: MaybeSend + MaybeSync {
    fn record_if_fresh(
        &self,
        key: Vec<u8>,
        expires_at_secs: i64,
        now_secs: i64,
    ) -> BoxFuture<'_, Result<bool, CabRequestError>>;
}

#[derive(Debug, Default)]
struct CabReplayState {
    entries: HashMap<Vec<u8>, i64>,
    expirations: BinaryHeap<Reverse<(i64, Vec<u8>)>>,
}

impl CabReplayState {
    fn evict_expired(&mut self, now_secs: i64) {
        while let Some(Reverse((exp, _))) = self.expirations.peek() {
            if *exp > now_secs {
                break;
            }
            let Some(Reverse((exp, expired_key))) = self.expirations.pop() else {
                break;
            };
            if self
                .entries
                .get(&expired_key)
                .is_some_and(|&current_exp| current_exp == exp && current_exp <= now_secs)
            {
                self.entries.remove(&expired_key);
            }
        }
    }
}

/// Bounded in-memory CAB replay store with min-heap expiration.
#[derive(Debug)]
pub struct InMemoryCabReplayStore {
    capacity: usize,
    state: Mutex<CabReplayState>,
}

impl Default for InMemoryCabReplayStore {
    fn default() -> Self {
        Self::new()
    }
}

impl InMemoryCabReplayStore {
    /// Default hard capacity of unexpired replay digests.
    pub const DEFAULT_CAPACITY: usize = 100_000;

    /// Creates an empty replay store bounded to [`Self::DEFAULT_CAPACITY`] unexpired digests.
    pub fn new() -> Self {
        Self::with_capacity(Self::DEFAULT_CAPACITY)
    }

    /// Creates an empty replay store bounded to at most `capacity` unexpired digests.
    pub fn with_capacity(capacity: usize) -> Self {
        Self {
            capacity: capacity.max(1),
            state: Mutex::new(CabReplayState::default()),
        }
    }

    /// Returns the number of currently stored replay digests.
    pub async fn len(&self) -> usize {
        self.state.lock().await.entries.len()
    }

    /// Returns `true` if no replay digests are currently stored.
    pub async fn is_empty(&self) -> bool {
        self.len().await == 0
    }
}

impl CabReplayStore for InMemoryCabReplayStore {
    fn record_if_fresh(
        &self,
        key: Vec<u8>,
        expires_at_secs: i64,
        now_secs: i64,
    ) -> BoxFuture<'_, Result<bool, CabRequestError>> {
        Box::pin(async move {
            let mut state = self.state.lock().await;
            state.evict_expired(now_secs);
            if let Some(&existing) = state.entries.get(&key)
                && existing > now_secs
            {
                return Ok(false);
            }
            if expires_at_secs <= now_secs {
                return Ok(true);
            }
            if !state.entries.contains_key(&key) && state.entries.len() >= self.capacity {
                return Err(CabRequestError::temporarily_unavailable(
                    "DPoP replay store capacity exceeded",
                ));
            }
            state.entries.insert(key.clone(), expires_at_secs);
            state.expirations.push(Reverse((expires_at_secs, key)));
            Ok(true)
        })
    }
}

struct CabDpopReplayBridge {
    store: Arc<dyn CabReplayStore>,
    clock: Arc<dyn OAuthClock>,
}

impl OAuthDpopReplayChecker for CabDpopReplayBridge {
    fn record_if_fresh(
        &self,
        digest: Vec<u8>,
        expires_at_secs: i64,
    ) -> BoxFuture<'_, Result<bool, OAuthServerError>> {
        let now = self.clock.now_secs();
        Box::pin(async move {
            self.store
                .record_if_fresh(digest, expires_at_secs, now)
                .await
                .map_err(|err| OAuthServerError::Unavailable(err.description))
        })
    }
}

#[derive(Debug)]
struct CabRateLimiterState {
    buckets: HashMap<String, Vec<i64>>,
    /// Earliest `cutoff` at which at least one currently stored bucket can become empty.
    next_sweep_cutoff: i64,
}

impl CabRateLimiterState {
    fn new() -> Self {
        Self {
            buckets: HashMap::new(),
            next_sweep_cutoff: i64::MIN,
        }
    }

    fn sweep_if_needed(&mut self, cutoff: i64, max_keys: usize) {
        if self.buckets.len() < max_keys || cutoff < self.next_sweep_cutoff {
            return;
        }
        self.buckets.retain(|_, hits| {
            hits.retain(|&ts| ts > cutoff);
            !hits.is_empty()
        });
        if self.buckets.len() >= max_keys {
            self.next_sweep_cutoff = self
                .buckets
                .values()
                .filter_map(|hits| hits.iter().copied().max())
                .min()
                .unwrap_or(i64::MIN);
        } else {
            self.next_sweep_cutoff = i64::MIN;
        }
    }
}

/// Shared `/nonce` budget per rate-limit window when the client IP is unknown (no
/// `remote_address`). Deliberately generous: it only exists to cap nonce-minting CPU, and a
/// single shared bucket must not let one caller starve everyone else.
pub const UNKNOWN_IP_NONCE_SHARED_MAX_PER_WINDOW: usize = 6_000;
/// Window length for [`UNKNOWN_IP_NONCE_SHARED_MAX_PER_WINDOW`].
pub const UNKNOWN_IP_NONCE_SHARED_WINDOW_SECS: i64 = 60;

/// Rate-limit bucket key for a client address. IPv6 clients are aggregated to their `/64`
/// (one subscriber allocation); IPv4-mapped IPv6 addresses are keyed as IPv4. Accepts bare
/// addresses and `ip:port` / `[v6]:port` socket addresses; anything else is keyed verbatim.
pub(crate) fn ip_bucket_key(remote_address: &str) -> String {
    use std::net::{IpAddr, SocketAddr};
    let trimmed = remote_address.trim();
    let ip = trimmed
        .parse::<IpAddr>()
        .ok()
        .or_else(|| trimmed.parse::<SocketAddr>().ok().map(|sa| sa.ip()))
        .or_else(|| {
            trimmed
                .strip_prefix('[')
                .and_then(|r| r.strip_suffix(']'))
                .and_then(|r| r.parse::<IpAddr>().ok())
        });
    match ip {
        Some(IpAddr::V4(v4)) => format!("ip:{v4}"),
        Some(IpAddr::V6(v6)) => {
            if let Some(v4) = v6.to_ipv4_mapped() {
                return format!("ip:{v4}");
            }
            let seg = v6.segments();
            format!(
                "ip6:{:x}:{:x}:{:x}:{:x}::/64",
                seg[0], seg[1], seg[2], seg[3]
            )
        }
        None => format!("ip:{trimmed}"),
    }
}

/// Simple sliding-window per-key rate limiter for CAB endpoints with bounded bucket capacity.
///
/// [`Self::check`] fails closed for new keys once `max_keys` live buckets exist; the CAB server
/// itself only uses that mode for single shared buckets and uses fail-open recording for keyed
/// (IP / `jkt`) limits.
#[derive(Debug)]
pub struct CabRateLimiter {
    max_requests: usize,
    window_secs: i64,
    max_keys: usize,
    state: Mutex<CabRateLimiterState>,
}

impl CabRateLimiter {
    /// Creates a rate limiter allowing `max_requests` within `window_secs` across up to 10,000 keys.
    pub fn new(max_requests: usize, window_secs: i64) -> Self {
        Self::with_max_keys(max_requests, window_secs, 10_000)
    }

    /// Creates a rate limiter bounded to at most `max_keys` concurrent active buckets.
    pub fn with_max_keys(max_requests: usize, window_secs: i64, max_keys: usize) -> Self {
        Self {
            max_requests: max_requests.max(1),
            window_secs: window_secs.max(1),
            max_keys: max_keys.max(1),
            state: Mutex::new(CabRateLimiterState::new()),
        }
    }

    /// Records one hit for `key` at `now_secs`, returning `Ok(())` or `Err(rate_limited)`.
    pub async fn check(&self, key: &str, now_secs: i64) -> Result<(), CabRequestError> {
        let mut guard = self.state.lock().await;
        let cutoff = now_secs.saturating_sub(self.window_secs);
        if !guard.buckets.contains_key(key) && guard.buckets.len() >= self.max_keys {
            guard.sweep_if_needed(cutoff, self.max_keys);
            if guard.buckets.len() >= self.max_keys {
                return Err(CabRequestError::rate_limited());
            }
        }
        let hits = guard.buckets.entry(key.to_owned()).or_default();
        hits.retain(|&ts| ts > cutoff);
        if hits.len() >= self.max_requests {
            return Err(CabRequestError::rate_limited());
        }
        hits.push(now_secs);
        if now_secs < guard.next_sweep_cutoff {
            guard.next_sweep_cutoff = now_secs;
        }
        Ok(())
    }

    /// Checks whether an already-tracked `key` has exhausted its own window, without failing when
    /// unrelated keys have saturated `max_keys`.
    pub(crate) async fn check_existing_only(
        &self,
        key: &str,
        now_secs: i64,
    ) -> Result<(), CabRequestError> {
        let mut guard = self.state.lock().await;
        let cutoff = now_secs.saturating_sub(self.window_secs);
        let remove = if let Some(hits) = guard.buckets.get_mut(key) {
            hits.retain(|&ts| ts > cutoff);
            if hits.len() >= self.max_requests {
                return Err(CabRequestError::rate_limited());
            }
            hits.is_empty()
        } else {
            return Ok(());
        };
        if remove {
            guard.buckets.remove(key);
            guard.next_sweep_cutoff = i64::MIN;
        }
        Ok(())
    }

    /// Records a hit for `key` if it is already tracked or bucket capacity permits, enforcing
    /// `max_requests` on `key` without letting unrelated keys lock out an authenticated caller.
    pub(crate) async fn record_if_room(
        &self,
        key: &str,
        now_secs: i64,
    ) -> Result<(), CabRequestError> {
        let mut guard = self.state.lock().await;
        let cutoff = now_secs.saturating_sub(self.window_secs);
        if let Some(hits) = guard.buckets.get_mut(key) {
            hits.retain(|&ts| ts > cutoff);
            if hits.len() >= self.max_requests {
                return Err(CabRequestError::rate_limited());
            }
            hits.push(now_secs);
            if now_secs < guard.next_sweep_cutoff {
                guard.next_sweep_cutoff = now_secs;
            }
            return Ok(());
        }
        if guard.buckets.len() >= self.max_keys {
            guard.sweep_if_needed(cutoff, self.max_keys);
            if guard.buckets.len() >= self.max_keys {
                return Ok(());
            }
        }
        guard.buckets.insert(key.to_owned(), vec![now_secs]);
        if now_secs < guard.next_sweep_cutoff {
            guard.next_sweep_cutoff = now_secs;
        }
        Ok(())
    }
}

/// Mints RFC 7523 `private_key_jwt` assertions signed by [`CabKeyStore::active_key`].
#[derive(Debug, Clone)]
pub struct CabAssertionMinter {
    client_id: String,
    key_store: CabKeyStore,
    lifetime_secs: i64,
}

#[derive(Serialize)]
struct MintedClientAssertionClaims<'a> {
    iss: &'a str,
    sub: &'a str,
    aud: &'a str,
    iat: i64,
    exp: i64,
    jti: String,
    #[serde(skip_serializing_if = "Option::is_none")]
    cnf: Option<MintedAssertionCnf<'a>>,
}

#[derive(Serialize)]
struct MintedAssertionCnf<'a> {
    jkt: &'a str,
}

impl CabAssertionMinter {
    /// Creates an assertion minter for `client_id`.
    pub fn new(client_id: impl Into<String>, key_store: CabKeyStore, lifetime_secs: i64) -> Self {
        Self {
            client_id: client_id.into(),
            key_store,
            lifetime_secs,
        }
    }

    /// Mints a signed `private_key_jwt` compact JWT for `audience` optionally bound to `device_jkt` (`cnf.jkt`).
    pub fn mint(
        &self,
        audience: &str,
        device_jkt: Option<&str>,
        now_secs: i64,
        random: &dyn OAuthRandomSource,
    ) -> Result<String, CabRequestError> {
        let jti = random
            .uuid_v4()
            .map_err(|err| CabRequestError::temporarily_unavailable(err.to_string()))?
            .to_string();
        let claims = MintedClientAssertionClaims {
            iss: &self.client_id,
            sub: &self.client_id,
            aud: audience,
            iat: now_secs,
            exp: now_secs.saturating_add(self.lifetime_secs),
            jti,
            cnf: device_jkt.map(|jkt| MintedAssertionCnf { jkt }),
        };
        let active_key = self
            .key_store
            .active_key()
            .map_err(|err| CabRequestError::temporarily_unavailable(err.to_string()))?;
        OAuthCompactJwt::sign(&claims, active_key, Some("JWT"), false)
            .map_err(|err| CabRequestError::temporarily_unavailable(err.to_string()))
    }
}

#[derive(Deserialize)]
struct RegisterDeviceRequest {
    device_id: String,
    #[serde(default)]
    jwk: Option<OAuthJsonWebKey>,
    #[serde(default)]
    dpop_jkt: Option<String>,
}

#[derive(Deserialize)]
struct MintAssertionJsonRequest {
    #[serde(default)]
    device_id: Option<String>,
    aud: String,
}

#[derive(Serialize)]
struct MintAssertionResponse {
    client_id: String,
    client_assertion: String,
    client_assertion_type: &'static str,
    expires_in: i64,
}

impl Drop for MintAssertionResponse {
    fn drop(&mut self) {
        self.client_assertion.zeroize();
    }
}

/// Core protocol handler for Petrel Confidential Client Assertion Backend (CAB).
pub struct CabServerCore {
    config: CabServerConfig,
    key_store: CabKeyStore,
    minter: CabAssertionMinter,
    nonce_service: OAuthDpopNonceService,
    dpop_validator: OAuthDpopProofValidator,
    replay_checker: Arc<dyn OAuthDpopReplayChecker>,
    device_store: Arc<dyn CabDeviceStore>,
    enrollment_authorizer: Arc<dyn CabEnrollmentAuthorizer>,
    ip_rate_limiter: CabRateLimiter,
    public_unauth_rate_limiter: CabRateLimiter,
    unauth_dpop_rate_limiter: CabRateLimiter,
    jkt_rate_limiter: CabRateLimiter,
    clock: Arc<dyn OAuthClock>,
    random: Arc<dyn OAuthRandomSource>,
}

struct ArcClock(Arc<dyn OAuthClock>);
impl OAuthClock for ArcClock {
    fn now_secs(&self) -> i64 {
        self.0.now_secs()
    }
    fn now_unix_f64(&self) -> f64 {
        self.0.now_unix_f64()
    }
}

impl std::fmt::Debug for CabServerCore {
    fn fmt(&self, f: &mut std::fmt::Formatter<'_>) -> std::fmt::Result {
        f.debug_struct("CabServerCore")
            .field("client_id", &self.config.client_id)
            .field("public_base_url", &self.config.public_base_url)
            .finish_non_exhaustive()
    }
}

impl CabServerCore {
    /// Creates a new CAB server core backed by `key_store`, `device_store`, `replay_store`, and `secret`.
    pub fn new(
        config: CabServerConfig,
        key_store: CabKeyStore,
        secret: &[u8],
        device_store: Arc<dyn CabDeviceStore>,
        replay_store: Arc<dyn CabReplayStore>,
    ) -> Result<Self, OAuthServerError> {
        let clock: Arc<dyn OAuthClock> = Arc::new(SystemOAuthClock);
        let random: Arc<dyn OAuthRandomSource> = Arc::new(SystemOAuthRandomSource);
        Self::with_clock_and_random(
            config,
            key_store,
            secret,
            device_store,
            replay_store,
            clock,
            random,
        )
    }

    /// Creates a CAB server core with injectable clock and CSPRNG (for tests).
    pub fn with_clock_and_random(
        mut config: CabServerConfig,
        key_store: CabKeyStore,
        secret: &[u8],
        device_store: Arc<dyn CabDeviceStore>,
        replay_store: Arc<dyn CabReplayStore>,
        clock: Arc<dyn OAuthClock>,
        random: Arc<dyn OAuthRandomSource>,
    ) -> Result<Self, OAuthServerError> {
        let allow_loopback_http = config.allows_loopback_http();
        config.public_base_url =
            validate_cab_base_url(&config.public_base_url, allow_loopback_http)?;
        validate_cab_client_id(&config.client_id, allow_loopback_http)?;
        if !(1..=60).contains(&config.assertion_lifetime_secs) {
            return Err(OAuthServerError::Malformed(
                "CAB assertion_lifetime_secs must be between 1 and 60 seconds".into(),
            ));
        }
        if config.nonce_rotation_interval_secs < 1
            || config.rate_limit_max_requests == 0
            || config.rate_limit_window_secs < 1
            || config.rate_limit_max_keys == 0
        {
            return Err(OAuthServerError::Malformed(
                "CAB timing and rate-limit configuration values must be positive".into(),
            ));
        }
        let keyed_digest = OAuthKeyedDigest::new(secret)?;
        let nonce_service =
            OAuthDpopNonceService::new(secret, config.nonce_rotation_interval_secs, 2)?;
        let dpop_validator = OAuthDpopProofValidator::new(nonce_service.clone(), keyed_digest)
            .with_clock(ArcClock(clock.clone()));
        #[cfg_attr(target_arch = "wasm32", allow(clippy::arc_with_non_send_sync))]
        let replay_checker: Arc<dyn OAuthDpopReplayChecker> = Arc::new(CabDpopReplayBridge {
            store: replay_store,
            clock: clock.clone(),
        });
        let minter = CabAssertionMinter::new(
            config.client_id.clone(),
            key_store.clone(),
            config.assertion_lifetime_secs,
        );
        let ip_rate_limiter = CabRateLimiter::with_max_keys(
            config.rate_limit_max_requests,
            config.rate_limit_window_secs,
            config.rate_limit_max_keys,
        );
        let public_unauth_rate_limiter = CabRateLimiter::with_max_keys(
            UNKNOWN_IP_NONCE_SHARED_MAX_PER_WINDOW,
            UNKNOWN_IP_NONCE_SHARED_WINDOW_SECS,
            1,
        );
        let unauth_dpop_rate_limiter = CabRateLimiter::with_max_keys(
            config.rate_limit_max_requests,
            config.rate_limit_window_secs,
            1,
        );
        let jkt_rate_limiter = CabRateLimiter::with_max_keys(
            config.rate_limit_max_requests,
            config.rate_limit_window_secs,
            config.rate_limit_max_keys,
        );
        let _ = DigestPurpose::ClientAssertion;
        #[cfg_attr(target_arch = "wasm32", allow(clippy::arc_with_non_send_sync))]
        let enrollment_authorizer: Arc<dyn CabEnrollmentAuthorizer> =
            Arc::new(DenyAllEnrollmentAuthorizer);
        Ok(Self {
            config,
            key_store,
            minter,
            nonce_service,
            dpop_validator,
            replay_checker,
            device_store,
            enrollment_authorizer,
            ip_rate_limiter,
            public_unauth_rate_limiter,
            unauth_dpop_rate_limiter,
            jkt_rate_limiter,
            clock,
            random,
        })
    }

    /// Configures the enrollment authorizer invoked on `POST /v1/devices/register`.
    #[must_use]
    pub fn with_enrollment_authorizer(
        mut self,
        authorizer: Arc<dyn CabEnrollmentAuthorizer>,
    ) -> Self {
        self.enrollment_authorizer = authorizer;
        self
    }

    /// Returns the active public JWKS.
    pub fn public_jwks(&self) -> Result<OAuthJsonWebKeySet, OAuthServerError> {
        self.key_store.public_jwks()
    }

    /// Dispatches a framework-agnostic HTTP request to CAB endpoints.
    pub async fn handle(&self, req: OAuthHttpRequest) -> OAuthHttpResponse {
        if let Err(err) = req.headers.validate() {
            return self.error_response(&CabRequestError::invalid_request(err.to_string()), None);
        }
        let origin_match = match self.check_origin(&req.headers) {
            Ok(matched) => matched,
            Err(err) => return self.error_response(&err, None),
        };
        let now = self.clock.now_secs();
        let is_dpop_route = matches!(
            (req.method.as_str(), req.path.as_str()),
            (
                "POST",
                "/v1/devices/register" | "/oauth/client-assertion" | "/v1/assertions"
            )
        );
        // Per-IP limit for public routes. Fails open for new IPs when the IP map is full, so an
        // IP spray cannot lock out every new client; tracked IPs stay enforced.
        if !is_dpop_route
            && let Some(ip) = req.remote_address.as_deref()
            && let Err(err) = self
                .ip_rate_limiter
                .record_if_room(&ip_bucket_key(ip), now)
                .await
        {
            return self.error_response(&err, None);
        }

        let mut resp = match (req.method.as_str(), req.path.as_str()) {
            (
                "OPTIONS",
                "/health"
                | "/.well-known/oauth-client-metadata.json"
                | "/oauth-client-metadata.json"
                | "/.well-known/jwks.json"
                | "/nonce"
                | "/v1/nonce"
                | "/v1/devices/register"
                | "/oauth/client-assertion"
                | "/v1/assertions",
            ) => Self::cors_preflight(),
            ("GET", "/health") => self.handle_health(),
            ("GET", "/.well-known/oauth-client-metadata.json" | "/oauth-client-metadata.json") => {
                self.handle_client_metadata()
            }
            ("GET", "/.well-known/jwks.json") => self.handle_jwks(),
            ("POST", "/nonce" | "/v1/nonce") => self.handle_nonce(&req, now).await,
            ("POST", "/v1/devices/register") => self.handle_register_device(&req, now).await,
            ("POST", "/oauth/client-assertion" | "/v1/assertions") => {
                self.handle_mint_assertion(&req, now).await
            }
            (
                _,
                "/health"
                | "/.well-known/oauth-client-metadata.json"
                | "/oauth-client-metadata.json"
                | "/.well-known/jwks.json"
                | "/nonce"
                | "/v1/nonce"
                | "/v1/devices/register"
                | "/oauth/client-assertion"
                | "/v1/assertions",
            ) => self.error_response(
                &CabRequestError {
                    status: 405,
                    error: "invalid_request".into(),
                    description: "method not allowed".into(),
                },
                None,
            ),
            _ => self.error_response(&CabRequestError::invalid_request("unknown CAB route"), None),
        };
        match origin_match {
            OriginCorsMatch::None => {}
            OriginCorsMatch::Exact(origin) => {
                resp.headers.set("Access-Control-Allow-Origin", origin);
                resp.headers.set("Vary", "Origin");
                resp.headers
                    .set("Access-Control-Expose-Headers", "DPoP-Nonce");
            }
            OriginCorsMatch::Wildcard => {
                // Never reflect an arbitrary Origin when configured with wildcard `"*"`.
                resp.headers.set("Access-Control-Allow-Origin", "*");
                resp.headers
                    .set("Access-Control-Expose-Headers", "DPoP-Nonce");
            }
        }
        resp
    }

    /// `/nonce` without a known client IP shares one generous bucket
    /// ([`UNKNOWN_IP_NONCE_SHARED_MAX_PER_WINDOW`]). Static read-only endpoints (metadata, JWKS,
    /// health) are never limited by a shared bucket, so they cannot be globally locked out.
    async fn check_unknown_ip_nonce_limit(
        &self,
        req: &OAuthHttpRequest,
        now: i64,
    ) -> Result<(), CabRequestError> {
        if req.remote_address.is_none() {
            self.public_unauth_rate_limiter
                .check("unauth:nonce", now)
                .await?;
        }
        Ok(())
    }

    /// Rejects an already-throttled IP before parsing/DPoP crypto while never letting unrelated
    /// IP-spraying keys lock out an authenticated DPoP caller from a fresh IP.
    async fn check_existing_ip_limit(
        &self,
        req: &OAuthHttpRequest,
        now: i64,
    ) -> Result<(), CabRequestError> {
        if let Some(ip) = req.remote_address.as_deref() {
            self.ip_rate_limiter
                .check_existing_only(&ip_bucket_key(ip), now)
                .await?;
        }
        Ok(())
    }

    /// Charges an unauthenticated / failed-DPoP request to its isolated limiter (`ip:{ip}` when
    /// known, or `unauth:dpop` when `remote_address` is absent), returning `429` once exhausted.
    async fn unauth_dpop_error_response(
        &self,
        req: &OAuthHttpRequest,
        now: i64,
        original_err: &CabRequestError,
    ) -> OAuthHttpResponse {
        let limit_res = match req.remote_address.as_deref() {
            Some(ip) => self.ip_rate_limiter.check(&ip_bucket_key(ip), now).await,
            None => {
                self.unauth_dpop_rate_limiter
                    .check("unauth:dpop", now)
                    .await
            }
        };
        match limit_res {
            Ok(()) => self.error_response(original_err, None),
            Err(rate_err) => self.error_response(&rate_err, None),
        }
    }

    /// Charges a signature-verified DPoP request to its IP bucket and then its per-`jkt` bucket
    /// (independent of `remote_address`). Both fail open for keys that cannot get a bucket when
    /// the map is full: `jkt`s are attacker-mintable (e.g. on `/v1/devices/register`), so a
    /// fail-closed `jkt` map would be a global lockout. Flood control is the IP limiter's job.
    async fn check_authenticated_dpop_rate_limits(
        &self,
        req: &OAuthHttpRequest,
        jkt: &str,
        now: i64,
    ) -> Result<(), CabRequestError> {
        if let Some(ip) = req.remote_address.as_deref() {
            self.ip_rate_limiter
                .record_if_room(&ip_bucket_key(ip), now)
                .await?;
        }
        self.jkt_rate_limiter
            .record_if_room(&format!("jkt:{jkt}"), now)
            .await
    }

    fn handle_health(&self) -> OAuthHttpResponse {
        self.json_response(200, &serde_json::json!({"status": "ok"}), false)
    }

    fn handle_client_metadata(&self) -> OAuthHttpResponse {
        match &self.config.client_metadata {
            Some(doc) => self.json_response(200, doc, false),
            None => self.error_response(
                &CabRequestError {
                    status: 404,
                    error: "not_found".into(),
                    description: "client_metadata not configured".into(),
                },
                None,
            ),
        }
    }

    fn handle_jwks(&self) -> OAuthHttpResponse {
        match self.key_store.public_jwks() {
            Ok(jwks) => self.json_response(200, &jwks, false),
            Err(_) => self.error_response(
                &CabRequestError::temporarily_unavailable("key set unavailable"),
                None,
            ),
        }
    }

    async fn handle_nonce(&self, req: &OAuthHttpRequest, now: i64) -> OAuthHttpResponse {
        if let Err(err) = self.check_unknown_ip_nonce_limit(req, now).await {
            return self.error_response(&err, None);
        }
        let nonce = self.nonce_service.current_nonce(now);
        let mut headers = OAuthHttpHeaders::default();
        headers.set("DPoP-Nonce", nonce.clone());
        headers.set("Cache-Control", "no-store");
        headers.set("Content-Type", "application/json");
        let body = serde_json::to_vec(&serde_json::json!({"nonce": nonce}))
            .unwrap_or_else(|_| b"{}".to_vec());
        OAuthHttpResponse::new(200, headers, body)
    }

    fn cors_preflight() -> OAuthHttpResponse {
        let mut headers = OAuthHttpHeaders::default();
        headers.set("Access-Control-Allow-Methods", "GET, POST, OPTIONS");
        headers.set(
            "Access-Control-Allow-Headers",
            "Authorization, Content-Type, DPoP",
        );
        headers.set("Access-Control-Max-Age", "86400");
        headers.set("Vary", "Origin");
        OAuthHttpResponse::new(204, headers, Vec::new())
    }

    /// Validates the `DPoP` header for a CAB endpoint, charging unauthenticated failures to the
    /// isolated unauth limiter and authenticated proofs unconditionally to IP + per-`jkt` limiters.
    ///
    /// Order: verify signature/claims → rate limit (IP, then `jkt`) → record the replay digest.
    /// Rate-limited requests therefore never consume the fail-closed replay store.
    async fn validate_and_rate_limit_dpop(
        &self,
        req: &OAuthHttpRequest,
        expected_jkt: Option<&str>,
        now: i64,
    ) -> Result<crate::dpop::OAuthValidatedDpopProof, OAuthHttpResponse> {
        let target_url = format!("{}{}", self.config.public_base_url, req.path);
        let ctx = DpopValidationContext {
            method: "POST",
            url: &target_url,
            expected_access_token: None,
            expected_jkt,
            require_nonce: self.config.require_dpop_nonce,
        };
        let (validated, pending_replay) = match self
            .dpop_validator
            .verify_headers_without_replay(&req.headers, &ctx)
        {
            Ok(v) => v,
            Err(OAuthDpopError::UseDpopNonce { next_nonce }) => {
                if let Some(ip) = req.remote_address.as_deref()
                    && let Err(err) = self
                        .ip_rate_limiter
                        .record_if_room(&ip_bucket_key(ip), now)
                        .await
                {
                    return Err(self.error_response(&err, None));
                }
                return Err(
                    self.error_response(&CabRequestError::use_dpop_nonce(), Some(next_nonce))
                );
            }
            Err(OAuthDpopError::InvalidDpopProof(msg)) => {
                return Err(self
                    .unauth_dpop_error_response(req, now, &CabRequestError::invalid_dpop_proof(msg))
                    .await);
            }
        };
        if let Err(err) = self
            .check_authenticated_dpop_rate_limits(req, &validated.jkt, now)
            .await
        {
            return Err(self.error_response(&err, None));
        }
        if let Err(err) = pending_replay.record(self.replay_checker.as_ref()).await {
            let msg = match err {
                OAuthDpopError::InvalidDpopProof(msg) => msg,
                other @ OAuthDpopError::UseDpopNonce { .. } => other.to_string(),
            };
            return Err(self.error_response(&CabRequestError::invalid_dpop_proof(msg), None));
        }
        Ok(validated)
    }

    #[allow(clippy::too_many_lines)]
    async fn handle_register_device(&self, req: &OAuthHttpRequest, now: i64) -> OAuthHttpResponse {
        if let Err(err) = self.check_existing_ip_limit(req, now).await {
            return self.error_response(&err, None);
        }
        if req.body.len() > MAX_CAB_BODY_BYTES {
            return self
                .unauth_dpop_error_response(
                    req,
                    now,
                    &CabRequestError {
                        status: 413,
                        error: "invalid_request".into(),
                        description: format!("request body exceeds {MAX_CAB_BODY_BYTES} bytes"),
                    },
                )
                .await;
        }
        if !is_cab_json_content_type(&req.headers) {
            return self
                .unauth_dpop_error_response(
                    req,
                    now,
                    &CabRequestError {
                        status: 415,
                        error: "invalid_request".into(),
                        description: "Content-Type must be application/json".into(),
                    },
                )
                .await;
        }
        if StrictJson::validate(&req.body).is_err() {
            return self
                .unauth_dpop_error_response(
                    req,
                    now,
                    &CabRequestError::invalid_request("invalid JSON body"),
                )
                .await;
        }
        let body: RegisterDeviceRequest = match serde_json::from_slice(&req.body) {
            Ok(b) => b,
            Err(_) => {
                return self
                    .unauth_dpop_error_response(
                        req,
                        now,
                        &CabRequestError::invalid_request("invalid JSON body"),
                    )
                    .await;
            }
        };
        if body.device_id.is_empty() || body.device_id.len() > 256 {
            return self
                .unauth_dpop_error_response(
                    req,
                    now,
                    &CabRequestError::invalid_request("device_id is invalid"),
                )
                .await;
        }

        let validated = match self.validate_and_rate_limit_dpop(req, None, now).await {
            Ok(v) => v,
            Err(resp) => return resp,
        };

        if let Some(ref body_jwk) = body.jwk
            && !ConstantTime::equal(&body_jwk.thumbprint(), &validated.jkt)
        {
            return self.error_response(
                &CabRequestError::invalid_dpop_proof("body jwk does not match DPoP proof key"),
                None,
            );
        }
        if let Some(ref body_jkt) = body.dpop_jkt
            && !ConstantTime::equal(body_jkt, &validated.jkt)
        {
            return self.error_response(
                &CabRequestError::invalid_dpop_proof("body dpop_jkt does not match DPoP proof key"),
                None,
            );
        }

        if self.is_jkt_denied(&validated.jkt) {
            return self.error_response(
                &CabRequestError::access_denied("device key is denied"),
                None,
            );
        }

        let enrollment_req = CabEnrollmentRequest {
            device_id: &body.device_id,
            dpop_jkt: &validated.jkt,
            headers: &req.headers,
            remote_address: req.remote_address.as_deref(),
        };
        if let Err(err) = self
            .enrollment_authorizer
            .authorize_enrollment(enrollment_req)
            .await
        {
            return self.error_response(&err, None);
        }

        let rec = CabRegisteredDevice {
            device_id: body.device_id,
            dpop_jkt: validated.jkt,
            public_jwk: body.jwk,
            registered_at_secs: now,
        };
        if let Err(err) = self.device_store.register_device(rec).await {
            return self.error_response(&err, None);
        }
        self.json_response(201, &serde_json::json!({"registered": true}), true)
    }

    async fn handle_mint_assertion(&self, req: &OAuthHttpRequest, now: i64) -> OAuthHttpResponse {
        if let Err(err) = self.check_existing_ip_limit(req, now).await {
            return self.error_response(&err, None);
        }
        let (aud, device_id) = match Self::parse_assertion_request(&req.headers, &req.body) {
            Ok(parsed) => parsed,
            Err(err) => return self.unauth_dpop_error_response(req, now, &err).await,
        };

        if let Err(err) = self.check_audience(&aud) {
            return self.unauth_dpop_error_response(req, now, &err).await;
        }

        // Verify the DPoP proof BEFORE touching `device_store` so unauthenticated callers cannot
        // enumerate registered device_ids or force store lookups without proof of possession.
        let validated = match self.validate_and_rate_limit_dpop(req, None, now).await {
            Ok(v) => v,
            Err(resp) => return resp,
        };

        if self.is_jkt_denied(&validated.jkt) {
            return self.error_response(
                &CabRequestError::access_denied("device is not authorized"),
                None,
            );
        }

        if self.config.require_registered_device || device_id.is_some() {
            let Some(ref id) = device_id else {
                return self.error_response(
                    &CabRequestError::access_denied("device is not authorized"),
                    None,
                );
            };
            match self.device_store.lookup_device(id).await {
                Ok(Some(d)) if ConstantTime::equal(&d.dpop_jkt, &validated.jkt) => {}
                Ok(Some(_) | None) => {
                    // Uniform `403 access_denied` regardless of whether `device_id` is unknown
                    // or bound to a different key (prevents device-ID enumeration).
                    return self.error_response(
                        &CabRequestError::access_denied("device is not authorized"),
                        None,
                    );
                }
                Err(err) => return self.error_response(&err, None),
            }
        }

        match self
            .minter
            .mint(&aud, Some(&validated.jkt), now, self.random.as_ref())
        {
            Ok(assertion) => {
                let resp = MintAssertionResponse {
                    client_id: self.config.client_id.clone(),
                    client_assertion: assertion,
                    client_assertion_type: "urn:ietf:params:oauth:client-assertion-type:jwt-bearer",
                    expires_in: self.config.assertion_lifetime_secs,
                };
                self.json_response(200, &resp, true)
            }
            Err(err) => self.error_response(&err, None),
        }
    }

    fn parse_assertion_request(
        headers: &OAuthHttpHeaders,
        body: &[u8],
    ) -> Result<(String, Option<String>), CabRequestError> {
        if body.len() > MAX_CAB_BODY_BYTES {
            return Err(CabRequestError {
                status: 413,
                error: "invalid_request".into(),
                description: format!("request body exceeds {MAX_CAB_BODY_BYTES} bytes"),
            });
        }
        if crate::http::OAuthForm::is_form_content_type(headers) {
            let form = crate::http::OAuthForm::parse(body, MAX_CAB_BODY_BYTES)
                .map_err(|_| CabRequestError::invalid_request("malformed form body"))?;
            let Some(aud) = form.get("aud").filter(|s| !s.is_empty()).cloned() else {
                return Err(CabRequestError::invalid_request("aud is required"));
            };
            return Ok((
                aud,
                form.get("device_id").filter(|s| !s.is_empty()).cloned(),
            ));
        }
        if !is_cab_json_content_type(headers) {
            return Err(CabRequestError {
                status: 415,
                error: "invalid_request".into(),
                description:
                    "Content-Type must be application/json or application/x-www-form-urlencoded"
                        .into(),
            });
        }
        StrictJson::validate(body)
            .map_err(|_| CabRequestError::invalid_request("invalid JSON body"))?;
        let parsed: MintAssertionJsonRequest = serde_json::from_slice(body)
            .map_err(|_| CabRequestError::invalid_request("invalid request body"))?;
        if parsed.aud.is_empty() {
            return Err(CabRequestError::invalid_request("aud is required"));
        }
        Ok((parsed.aud, parsed.device_id))
    }

    fn is_jkt_denied(&self, jkt: &str) -> bool {
        self.config
            .denied_jkts
            .iter()
            .any(|denied| ConstantTime::equal(denied, jkt))
    }

    fn check_audience(&self, aud: &str) -> Result<(), CabRequestError> {
        if raw_url_has_userinfo(aud) {
            return Err(CabRequestError::invalid_request(
                "aud must not contain userinfo",
            ));
        }
        let Ok(url) = Url::parse(aud) else {
            return Err(CabRequestError::invalid_request("aud must be a valid URL"));
        };
        let Some(host) = url.host_str() else {
            return Err(CabRequestError::invalid_request("aud missing host"));
        };
        let is_loopback = matches!(host, "127.0.0.1" | "localhost" | "[::1]" | "::1");
        let scheme_ok = url.scheme() == "https"
            || (self.config.allows_loopback_http() && url.scheme() == "http" && is_loopback);
        if !scheme_ok {
            return Err(CabRequestError::invalid_request("aud must be an https URL"));
        }
        if !self
            .config
            .allowed_audiences
            .iter()
            .any(|a| ConstantTime::equal(a, aud))
        {
            return Err(CabRequestError::invalid_request(
                "aud is not in allowed_audiences",
            ));
        }
        Ok(())
    }

    fn check_origin(&self, headers: &OAuthHttpHeaders) -> Result<OriginCorsMatch, CabRequestError> {
        let origins = headers.values("Origin");
        if origins.is_empty() {
            return Ok(OriginCorsMatch::None);
        }
        if origins.len() > 1 {
            return Err(CabRequestError::invalid_request(
                "multiple Origin headers are not allowed",
            ));
        }
        let origin = origins[0];
        if origin.is_empty() || origin.bytes().any(|b| b <= 0x20 || b >= 0x7F) {
            return Err(CabRequestError::invalid_request("Origin header is invalid"));
        }
        if self
            .config
            .allowed_origins
            .iter()
            .any(|allowed| allowed != "*" && ConstantTime::equal(allowed, origin))
        {
            return Ok(OriginCorsMatch::Exact(origin.to_owned()));
        }
        if self
            .config
            .allowed_origins
            .iter()
            .any(|allowed| allowed == "*")
        {
            return Ok(OriginCorsMatch::Wildcard);
        }
        Err(CabRequestError::access_denied("origin is not allowed"))
    }

    fn json_response<T: Serialize>(
        &self,
        status: u16,
        body: &T,
        include_nonce: bool,
    ) -> OAuthHttpResponse {
        let mut headers = OAuthHttpHeaders::default();
        headers.set("Content-Type", "application/json");
        headers.set("Cache-Control", "no-store");
        if include_nonce {
            headers.set(
                "DPoP-Nonce",
                self.nonce_service.current_nonce(self.clock.now_secs()),
            );
        }
        let bytes = serde_json::to_vec(body).unwrap_or_else(|_| b"{}".to_vec());
        OAuthHttpResponse::new(status, headers, bytes)
    }

    fn error_response(&self, err: &CabRequestError, nonce: Option<String>) -> OAuthHttpResponse {
        let mut headers = OAuthHttpHeaders::default();
        headers.set("Content-Type", "application/json");
        headers.set("Cache-Control", "no-store");
        headers.set(
            "DPoP-Nonce",
            nonce.unwrap_or_else(|| self.nonce_service.current_nonce(self.clock.now_secs())),
        );
        let bytes = serde_json::to_vec(&serde_json::json!({
            "error": err.error,
            "error_description": err.description,
        }))
        .unwrap_or_else(|_| b"{}".to_vec());
        OAuthHttpResponse::new(err.status, headers, bytes)
    }
}

enum OriginCorsMatch {
    None,
    Exact(String),
    Wildcard,
}

fn is_cab_json_content_type(headers: &OAuthHttpHeaders) -> bool {
    let Some(value) = headers.single("Content-Type") else {
        return false;
    };
    let media_type = value
        .split(';')
        .next()
        .unwrap_or("")
        .trim()
        .to_ascii_lowercase();
    media_type == "application/json"
}

fn validate_cab_base_url(raw: &str, allow_loopback_http: bool) -> Result<String, OAuthServerError> {
    if raw_url_has_userinfo(raw) {
        return Err(OAuthServerError::InvalidIdentifier(
            "CAB public_base_url must not contain userinfo".into(),
        ));
    }
    let url = Url::parse(raw).map_err(|_| {
        OAuthServerError::InvalidIdentifier("CAB public_base_url must be a valid URL".into())
    })?;
    let host = url.host_str().ok_or_else(|| {
        OAuthServerError::InvalidIdentifier("CAB public_base_url missing host".into())
    })?;
    if !url.username().is_empty() || url.password().is_some() {
        return Err(OAuthServerError::InvalidIdentifier(
            "CAB public_base_url must not contain userinfo".into(),
        ));
    }
    if url.query().is_some() || url.fragment().is_some() || raw.contains('?') || raw.contains('#') {
        return Err(OAuthServerError::InvalidIdentifier(
            "CAB public_base_url must not contain query or fragment".into(),
        ));
    }
    let is_loopback = matches!(host, "127.0.0.1" | "localhost" | "[::1]" | "::1");
    let scheme_ok =
        url.scheme() == "https" || (allow_loopback_http && url.scheme() == "http" && is_loopback);
    if !scheme_ok {
        return Err(OAuthServerError::InvalidIdentifier(
            "CAB public_base_url must use https".into(),
        ));
    }
    Ok(url.as_str().trim_end_matches('/').to_owned())
}

fn validate_cab_client_id(raw: &str, allow_loopback_http: bool) -> Result<(), OAuthServerError> {
    if raw_url_has_userinfo(raw) {
        return Err(OAuthServerError::InvalidIdentifier(
            "CAB client_id must not contain userinfo".into(),
        ));
    }
    if !allow_loopback_http {
        let _ = validate_discoverable_client_id(raw)?;
        return Ok(());
    }
    let url = Url::parse(raw).map_err(|_| {
        OAuthServerError::InvalidIdentifier("CAB client_id must be a valid URL".into())
    })?;
    let host = url
        .host_str()
        .ok_or_else(|| OAuthServerError::InvalidIdentifier("CAB client_id missing host".into()))?;
    let is_loopback = matches!(host, "127.0.0.1" | "localhost" | "[::1]" | "::1");
    if url.scheme() == "http" && is_loopback {
        if !url.username().is_empty()
            || url.password().is_some()
            || url.query().is_some()
            || url.fragment().is_some()
            || url.path().is_empty()
            || url.path() == "/"
        {
            return Err(OAuthServerError::InvalidIdentifier(
                "CAB client_id must have a non-root path without userinfo, query, or fragment"
                    .into(),
            ));
        }
        return Ok(());
    }
    let _ = validate_discoverable_client_id(raw)?;
    Ok(())
}

//! Replay protection for space delegation/attestation tokens and optional presentation nonces.

use std::collections::HashMap;
use std::sync::Mutex;

use petrel_crypto::rt::{BoxFuture, MaybeSend, MaybeSync};

use crate::error::{Result, SpaceError};

/// Default clock skew leeway for replay expiration pruning (seconds).
pub const DEFAULT_REPLAY_CLOCK_SKEW_SECS: i64 = 60;
/// Default global maximum live entries retained by [`InMemorySignatureReplayCache`].
pub const DEFAULT_REPLAY_MAX_ENTRIES: usize = 100_000;
/// Default per-signer (`cnf.kid`) live entry quota in [`InMemorySignatureReplayCache`].
pub const DEFAULT_MAX_ENTRIES_PER_SIGNER: usize = 512;
/// Default per-issuer (user DID, authority DID, or OAuth `client_id`) live entry quota.
pub const DEFAULT_MAX_ENTRIES_PER_ISSUER: usize = 4_096;
/// Default per-space (`at:space/...`) live entry quota.
pub const DEFAULT_MAX_ENTRIES_PER_SPACE: usize = 4_096;

/// Tenant quota scopes associated with a replay-tracked token or presentation.
#[derive(Debug, Clone, Copy, Default, PartialEq, Eq)]
pub struct ReplayTenantScopes<'a> {
    /// Proof-of-possession signing key (e.g. `cnf.kid`).
    pub signer: Option<&'a str>,
    /// Token issuer DID or OAuth `client_id`.
    pub issuer: Option<&'a str>,
    /// Target space reference (`at:space/...`).
    pub space: Option<&'a str>,
}

/// Storage interface for recording seen replay keys until their expiry.
pub trait SignatureReplayStore: MaybeSend + MaybeSync {
    /// Atomically check whether `key` has already been seen (and is still active at `now`)
    /// and record it until `expires_at` if fresh.
    ///
    /// Returns `Ok(true)` if fresh and recorded, `Ok(false)` on replay,
    /// or `Err(...)` if the backing store fails or cannot safely record the entry.
    fn check_and_record(&self, key: &str, expires_at: i64, now: i64)
    -> BoxFuture<'_, Result<bool>>;

    /// Atomically check and record `key` while enforcing per-tenant quotas for `scopes`.
    ///
    /// Implementations should return [`SpaceError::TooManyRequests`] (`HTTP 429`) when a
    /// per-tenant quota is exhausted, isolating tenants from one another, and likewise when a
    /// global capacity bound is exhausted (fail closed: never evict unexpired entries).
    fn check_and_record_scoped<'a>(
        &'a self,
        key: &'a str,
        scopes: ReplayTenantScopes<'a>,
        expires_at: i64,
        now: i64,
    ) -> BoxFuture<'a, Result<bool>> {
        let _ = scopes;
        self.check_and_record(key, expires_at, now)
    }
}

#[derive(Debug, Clone)]
struct ReplayEntry {
    expires_at: i64,
    signer: Option<String>,
    issuer: Option<String>,
    space: Option<String>,
}

#[derive(Debug, Default)]
struct ReplayState {
    entries: HashMap<String, ReplayEntry>,
    signer_counts: HashMap<String, usize>,
    issuer_counts: HashMap<String, usize>,
    space_counts: HashMap<String, usize>,
}

impl ReplayState {
    fn dec_count(map: &mut HashMap<String, usize>, key: Option<&str>) {
        if let Some(k) = key
            && let Some(count) = map.get_mut(k)
        {
            if *count <= 1 {
                map.remove(k);
            } else {
                *count -= 1;
            }
        }
    }

    fn inc_count(map: &mut HashMap<String, usize>, key: Option<&str>) {
        if let Some(k) = key {
            *map.entry(k.to_owned()).or_insert(0) += 1;
        }
    }

    fn remove_entry(&mut self, key: &str) {
        if let Some(old) = self.entries.remove(key) {
            Self::dec_count(&mut self.signer_counts, old.signer.as_deref());
            Self::dec_count(&mut self.issuer_counts, old.issuer.as_deref());
            Self::dec_count(&mut self.space_counts, old.space.as_deref());
        }
    }

    fn prune_expired(&mut self, now: i64) {
        let signer_counts = &mut self.signer_counts;
        let issuer_counts = &mut self.issuer_counts;
        let space_counts = &mut self.space_counts;
        self.entries.retain(|_, entry| {
            if entry.expires_at >= now {
                true
            } else {
                Self::dec_count(signer_counts, entry.signer.as_deref());
                Self::dec_count(issuer_counts, entry.issuer.as_deref());
                Self::dec_count(space_counts, entry.space.as_deref());
                false
            }
        });
    }

    fn earliest_expiry_global(&self, now: i64) -> Option<u64> {
        let earliest = self
            .entries
            .values()
            .filter(|entry| entry.expires_at >= now)
            .map(|entry| entry.expires_at)
            .min()?;
        let wait_secs = earliest.saturating_sub(now).saturating_add(1).max(1);
        u64::try_from(wait_secs).ok()
    }

    fn earliest_expiry_for_tenant(&self, dim: QuotaDim, tenant: &str, now: i64) -> Option<u64> {
        let earliest = self
            .entries
            .values()
            .filter(|entry| {
                entry.expires_at >= now
                    && match dim {
                        QuotaDim::Signer => entry.signer.as_deref() == Some(tenant),
                        QuotaDim::Issuer => entry.issuer.as_deref() == Some(tenant),
                        QuotaDim::Space => entry.space.as_deref() == Some(tenant),
                    }
            })
            .map(|entry| entry.expires_at)
            .min()?;
        let wait_secs = earliest.saturating_sub(now).saturating_add(1).max(1);
        u64::try_from(wait_secs).ok()
    }
}

#[derive(Debug, Clone, Copy, PartialEq, Eq)]
enum QuotaDim {
    Signer,
    Issuer,
    Space,
}

/// Thread-safe in-memory replay cache with per-signer, per-issuer, and per-space quotas.
#[derive(Debug)]
pub struct InMemorySignatureReplayCache {
    max_entries: usize,
    max_entries_per_signer: Option<usize>,
    max_entries_per_issuer: Option<usize>,
    max_entries_per_space: Option<usize>,
    state: Mutex<ReplayState>,
}

impl Default for InMemorySignatureReplayCache {
    fn default() -> Self {
        Self::new(DEFAULT_REPLAY_MAX_ENTRIES)
    }
}

impl InMemorySignatureReplayCache {
    /// Create a replay cache capped at `max_entries` live entries.
    ///
    /// Per-signer, per-issuer, and per-space quotas are automatically enabled whenever their
    /// default limits are strictly below `max_entries`, and can be tuned via
    /// [`Self::with_per_signer_limit`], [`Self::with_per_issuer_limit`], and
    /// [`Self::with_per_space_limit`].
    pub fn new(max_entries: usize) -> Self {
        let max_entries = max_entries.max(1);
        Self {
            max_entries,
            max_entries_per_signer: (DEFAULT_MAX_ENTRIES_PER_SIGNER < max_entries)
                .then_some(DEFAULT_MAX_ENTRIES_PER_SIGNER),
            max_entries_per_issuer: (DEFAULT_MAX_ENTRIES_PER_ISSUER < max_entries)
                .then_some(DEFAULT_MAX_ENTRIES_PER_ISSUER),
            max_entries_per_space: (DEFAULT_MAX_ENTRIES_PER_SPACE < max_entries)
                .then_some(DEFAULT_MAX_ENTRIES_PER_SPACE),
            state: Mutex::new(ReplayState::default()),
        }
    }

    /// Set the per-signer (`cnf.kid`) live entry quota (returns `429 TooManyRequests` on exhaustion).
    #[must_use]
    pub fn with_per_signer_limit(mut self, limit: usize) -> Self {
        self.max_entries_per_signer = Some(limit.max(1));
        self
    }

    /// Set the per-issuer live entry quota (returns `429 TooManyRequests` on exhaustion).
    #[must_use]
    pub fn with_per_issuer_limit(mut self, limit: usize) -> Self {
        self.max_entries_per_issuer = Some(limit.max(1));
        self
    }

    /// Disable the per-issuer sub-quota (useful on a single-authority host whose self-issued
    /// credentials all share one `iss`, while keeping per-signer and per-space quotas active).
    #[must_use]
    pub fn without_per_issuer_limit(mut self) -> Self {
        self.max_entries_per_issuer = None;
        self
    }

    /// Set the per-space live entry quota (returns `429 TooManyRequests` on exhaustion).
    #[must_use]
    pub fn with_per_space_limit(mut self, limit: usize) -> Self {
        self.max_entries_per_space = Some(limit.max(1));
        self
    }

    /// Number of currently tracked entries (including unpruned entries).
    pub fn len(&self) -> usize {
        self.state.lock().map_or(0, |guard| guard.entries.len())
    }

    /// Whether the cache currently holds zero entries.
    pub fn is_empty(&self) -> bool {
        self.len() == 0
    }

    fn exceeded_tenant<'a>(
        &self,
        state: &ReplayState,
        scopes: ReplayTenantScopes<'a>,
    ) -> Option<(QuotaDim, &'a str)> {
        if let (Some(limit), Some(signer)) = (self.max_entries_per_signer, scopes.signer)
            && state.signer_counts.get(signer).copied().unwrap_or(0) >= limit
        {
            return Some((QuotaDim::Signer, signer));
        }
        if let (Some(limit), Some(issuer)) = (self.max_entries_per_issuer, scopes.issuer)
            && state.issuer_counts.get(issuer).copied().unwrap_or(0) >= limit
        {
            return Some((QuotaDim::Issuer, issuer));
        }
        if let (Some(limit), Some(space)) = (self.max_entries_per_space, scopes.space)
            && state.space_counts.get(space).copied().unwrap_or(0) >= limit
        {
            return Some((QuotaDim::Space, space));
        }
        None
    }

    fn record_inner(
        &self,
        key: String,
        scopes: ReplayTenantScopes<'_>,
        expires_at: i64,
        now: i64,
    ) -> Result<bool> {
        let mut guard = self
            .state
            .lock()
            .map_err(|_| SpaceError::Storage("replay cache mutex poisoned".to_owned()))?;

        if let Some(existing) = guard.entries.get(&key) {
            if existing.expires_at >= now {
                return Ok(false);
            }
            guard.remove_entry(&key);
        }

        let mut pruned = false;
        if self.exceeded_tenant(&guard, scopes).is_some() {
            guard.prune_expired(now);
            pruned = true;
            if let Some((dim, tenant)) = self.exceeded_tenant(&guard, scopes) {
                let retry_after = guard.earliest_expiry_for_tenant(dim, tenant, now);
                return Err(SpaceError::TooManyRequests { retry_after });
            }
        }

        if guard.entries.len() >= self.max_entries {
            if !pruned {
                guard.prune_expired(now);
            }
            if guard.entries.len() >= self.max_entries {
                // Fail closed WITHOUT evicting unexpired entries (eviction would reopen a
                // replay window), but report a retryable `429` rather than a `500 Storage`.
                let retry_after = guard.earliest_expiry_global(now);
                return Err(SpaceError::TooManyRequests { retry_after });
            }
        }

        ReplayState::inc_count(&mut guard.signer_counts, scopes.signer);
        ReplayState::inc_count(&mut guard.issuer_counts, scopes.issuer);
        ReplayState::inc_count(&mut guard.space_counts, scopes.space);
        guard.entries.insert(
            key,
            ReplayEntry {
                expires_at,
                signer: scopes.signer.map(str::to_owned),
                issuer: scopes.issuer.map(str::to_owned),
                space: scopes.space.map(str::to_owned),
            },
        );
        Ok(true)
    }
}

impl SignatureReplayStore for InMemorySignatureReplayCache {
    fn check_and_record(
        &self,
        key: &str,
        expires_at: i64,
        now: i64,
    ) -> BoxFuture<'_, Result<bool>> {
        let key = key.to_owned();
        Box::pin(
            async move { self.record_inner(key, ReplayTenantScopes::default(), expires_at, now) },
        )
    }

    fn check_and_record_scoped<'a>(
        &'a self,
        key: &'a str,
        scopes: ReplayTenantScopes<'a>,
        expires_at: i64,
        now: i64,
    ) -> BoxFuture<'a, Result<bool>> {
        let key = key.to_owned();
        Box::pin(async move { self.record_inner(key, scopes, expires_at, now) })
    }
}

/// Compute the deterministic replay cache key for a credential presentation.
pub fn replay_key(iss: &str, nonce: &str) -> String {
    format!("{iss}\0{nonce}")
}

/// Compute the signer-scoped replay cache key for a credential presentation (`(iss, cnf.kid, nonce)`),
/// preventing cross-client nonce collisions under a shared space authority `iss`.
pub fn replay_key_for_signer(iss: &str, signer_kid: &str, nonce: &str) -> String {
    format!("{iss}\0{signer_kid}\0{nonce}")
}

/// Compute the timestamp until which a presentation's nonce remains valid and must be remembered:
/// `min(created + max_signature_age_secs, expires + max_clock_skew_secs, credential_exp + credential_expiry_skew_secs)`.
pub fn replay_window_end(
    created: Option<i64>,
    expires: Option<i64>,
    credential_exp: i64,
    max_signature_age_secs: i64,
    max_clock_skew_secs: i64,
    credential_expiry_skew_secs: i64,
) -> i64 {
    let mut bound = credential_exp.saturating_add(credential_expiry_skew_secs);
    if let Some(c) = created {
        bound = bound.min(c.saturating_add(max_signature_age_secs));
    }
    if let Some(e) = expires {
        bound = bound.min(e.saturating_add(max_clock_skew_secs));
    }
    bound
}

/// Check and record a verified credential presentation in `store` keyed by `(iss, nonce)`.
///
/// Presentations without a `nonce` are untracked (returns `Ok(())`).
#[allow(clippy::too_many_arguments)]
pub async fn check_presentation_replay<S: SignatureReplayStore + ?Sized>(
    store: &S,
    iss: &str,
    nonce: Option<&str>,
    created: Option<i64>,
    expires: Option<i64>,
    credential_exp: i64,
    max_signature_age_secs: i64,
    max_clock_skew_secs: i64,
    credential_expiry_skew_secs: i64,
    now: i64,
) -> Result<()> {
    let Some(nonce) = nonce else {
        return Ok(());
    };
    let key = replay_key(iss, nonce);
    let scopes = ReplayTenantScopes {
        signer: None,
        issuer: Some(iss),
        space: None,
    };
    check_presentation_replay_key(
        store,
        &key,
        scopes,
        created,
        expires,
        credential_exp,
        max_signature_age_secs,
        max_clock_skew_secs,
        credential_expiry_skew_secs,
        now,
    )
    .await
}

/// Check and record a verified credential presentation in `store` scoped by `(iss, signer_kid, nonce)`.
///
/// Presentations without a `nonce` are untracked (returns `Ok(())`).
#[allow(clippy::too_many_arguments)]
pub async fn check_presentation_replay_for_signer<S: SignatureReplayStore + ?Sized>(
    store: &S,
    iss: &str,
    signer_kid: &str,
    nonce: Option<&str>,
    created: Option<i64>,
    expires: Option<i64>,
    credential_exp: i64,
    max_signature_age_secs: i64,
    max_clock_skew_secs: i64,
    credential_expiry_skew_secs: i64,
    now: i64,
) -> Result<()> {
    let Some(nonce) = nonce else {
        return Ok(());
    };
    let key = replay_key_for_signer(iss, signer_kid, nonce);
    let scopes = ReplayTenantScopes {
        signer: Some(signer_kid),
        issuer: Some(iss),
        space: None,
    };
    check_presentation_replay_key(
        store,
        &key,
        scopes,
        created,
        expires,
        credential_exp,
        max_signature_age_secs,
        max_clock_skew_secs,
        credential_expiry_skew_secs,
        now,
    )
    .await
}

/// Check and record an optional presentation `nonce` in `store`, enforcing per-signer, per-issuer,
/// and per-space tenant quotas and retaining each nonce for the full acceptance window of its signature.
///
/// Presentations without a `nonce` are untracked (returns `Ok(())`), preserving Spec 0016 / TS / Go
/// signature reuse semantics.
#[allow(clippy::too_many_arguments)]
pub async fn check_presentation_replay_scoped<S: SignatureReplayStore + ?Sized>(
    store: &S,
    iss: &str,
    signer_kid: &str,
    space: &str,
    nonce: Option<&str>,
    created: Option<i64>,
    expires: Option<i64>,
    credential_exp: i64,
    max_signature_age_secs: i64,
    max_clock_skew_secs: i64,
    credential_expiry_skew_secs: i64,
    now: i64,
) -> Result<()> {
    let Some(nonce) = nonce else {
        return Ok(());
    };
    let key = replay_key_for_signer(iss, signer_kid, nonce);
    // Retain the nonce for the whole window in which this exact signature would
    // still be accepted. A signature without `created`/`expires` stays valid until
    // the credential expires (plus skew), so a shorter retention would let a
    // captured request be replayed once the entry lapsed. Per-signer and
    // per-space quotas bound how many entries one tenant can hold.
    let expires_at = replay_window_end(
        created,
        expires,
        credential_exp,
        max_signature_age_secs,
        max_clock_skew_secs,
        credential_expiry_skew_secs,
    );
    let scopes = ReplayTenantScopes {
        signer: Some(signer_kid),
        issuer: Some(iss),
        space: Some(space),
    };
    let fresh = store
        .check_and_record_scoped(&key, scopes, expires_at, now)
        .await?;
    if !fresh {
        return Err(SpaceError::SignatureReplay);
    }
    Ok(())
}

#[allow(clippy::too_many_arguments)]
async fn check_presentation_replay_key<S: SignatureReplayStore + ?Sized>(
    store: &S,
    key: &str,
    scopes: ReplayTenantScopes<'_>,
    created: Option<i64>,
    expires: Option<i64>,
    credential_exp: i64,
    max_signature_age_secs: i64,
    max_clock_skew_secs: i64,
    credential_expiry_skew_secs: i64,
    now: i64,
) -> Result<()> {
    let expires_at = replay_window_end(
        created,
        expires,
        credential_exp,
        max_signature_age_secs,
        max_clock_skew_secs,
        credential_expiry_skew_secs,
    );
    let fresh = store
        .check_and_record_scoped(key, scopes, expires_at, now)
        .await?;
    if !fresh {
        return Err(SpaceError::SignatureReplay);
    }
    Ok(())
}

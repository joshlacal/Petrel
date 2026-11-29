//! Replay protection stores for service-auth JWT `jti` nonces.

use std::cmp::Reverse;
use std::collections::{BinaryHeap, HashMap};
use std::fmt;
use std::sync::{Arc, Mutex};

use web_time::SystemTime;

use crate::rt::{BoxFuture, MaybeSend, MaybeSync};
use crate::service_auth::key_resolver::ClockFn;

/// Errors returned by a [`ServiceAuthReplayStore`].
#[derive(Debug, Clone, PartialEq, Eq, thiserror::Error)]
pub enum ReplayStoreError {
    /// The in-memory store reached a configured capacity of unexpired entries, either
    /// globally, for the token's issuer, or for a `did:web` issuer's parent domain zone,
    /// after evicting expired entries.
    #[error("replay store is full ({capacity} unexpired tokens)")]
    CapacityExceeded {
        /// Configured capacity limit that was reached.
        capacity: usize,
    },
    /// The underlying storage backend failed.
    #[error("{0}")]
    Backend(String),
}

/// Remembers which service-auth tokens have been used, so each `jti` is accepted once.
pub trait ServiceAuthReplayStore: MaybeSend + MaybeSync {
    /// Atomically records `(issuer, nonce)` until `expires_at`.
    ///
    /// Returns `Ok(true)` if this is the first use, or `Ok(false)` if already recorded.
    fn claim<'a>(
        &'a self,
        nonce: &'a str,
        issuer: &'a str,
        expires_at: SystemTime,
    ) -> BoxFuture<'a, Result<bool, ReplayStoreError>>;
}

/// Nonces remembered for one issuer, each with the time it may be forgotten.
type IssuerNonces = HashMap<String, SystemTime>;

/// Extracts the parent domain zone (last two DNS labels, or sole label) for `did:web` issuers
/// to limit subdomain Sybil flooding against the shared in-memory replay store.
fn did_web_parent_zone(issuer: &str) -> Option<String> {
    let rest = issuer.strip_prefix("did:web:")?;
    let authority = rest.split('#').next().unwrap_or(rest);
    let host_part = authority.split(':').next().unwrap_or(authority);
    let host = host_part
        .split("%3A")
        .next()
        .and_then(|s| s.split("%3a").next())
        .unwrap_or(host_part)
        .trim_end_matches('.');
    if host.is_empty() {
        return None;
    }
    let lower = host.to_ascii_lowercase();
    let mut labels = lower.rsplit('.');
    let tld = labels.next()?;
    let zone = match labels.next() {
        Some(second) => format!("{second}.{tld}"),
        None => tld.to_owned(),
    };
    Some(zone)
}

#[derive(Default)]
struct ReplayState {
    by_issuer: HashMap<Arc<str>, IssuerNonces>,
    by_parent_zone: HashMap<String, usize>,
    expirations: BinaryHeap<Reverse<(SystemTime, Arc<str>, String)>>,
    total: usize,
}

impl ReplayState {
    /// Evicts every expired nonce in `O(k log N)` amortized time (`O(1)` when none are expired).
    fn evict_expired(&mut self, now: SystemTime) {
        while let Some(Reverse((exp, _, _))) = self.expirations.peek() {
            if *exp > now {
                break;
            }
            let Some(Reverse((exp, issuer, nonce))) = self.expirations.pop() else {
                break;
            };
            let mut removed = false;
            if let Some(nonces) = self.by_issuer.get_mut(&issuer) {
                if nonces
                    .get(&nonce)
                    .is_some_and(|&current_exp| current_exp == exp && current_exp <= now)
                {
                    nonces.remove(&nonce);
                    removed = true;
                }
                if nonces.is_empty() {
                    self.by_issuer.remove(&issuer);
                }
            }
            if removed {
                self.total = self.total.saturating_sub(1);
                if let Some(zone) = did_web_parent_zone(&issuer) {
                    self.decrement_zone(&zone);
                }
            }
        }
    }

    fn decrement_zone(&mut self, zone: &str) {
        if let Some(count) = self.by_parent_zone.get_mut(zone) {
            *count = count.saturating_sub(1);
            if *count == 0 {
                self.by_parent_zone.remove(zone);
            }
        }
    }

    fn issuer_len(&self, issuer: &str) -> usize {
        self.by_issuer.get(issuer).map_or(0, HashMap::len)
    }

    fn zone_len(&self, zone: &str) -> usize {
        self.by_parent_zone.get(zone).copied().unwrap_or(0)
    }
}

/// Process-local [`ServiceAuthReplayStore`] with capacity-bounded, min-heap expiry pruning.
///
/// Three limits bound memory and isolate noisy tenants:
/// - a global capacity of unexpired nonces (default [`Self::DEFAULT_CAPACITY`]),
/// - a per-issuer limit (default [`Self::DEFAULT_PER_ISSUER_CAPACITY`]), and
/// - a per-parent-domain zone limit for `did:web` issuers (default
///   [`Self::DEFAULT_PER_PARENT_ZONE_CAPACITY`]) so subdomain Sybils under a single domain cannot
///   exhaust global store capacity.
///
/// Expired entries are evicted via a min-heap in `O(1)` when nothing is expired and `O(k log N)`
/// amortized as entries expire, before any limit is reported as exceeded.
///
/// **Per-instance only.** The store lives in one process: replicas behind a load balancer do
/// not see each other's nonces, so a token could be replayed once per replica. Multi-instance
/// deployments must implement [`ServiceAuthReplayStore`] over a shared backend (for example
/// Postgres or Redis) with an atomic insert-if-absent.
pub struct InMemoryServiceAuthReplayStore {
    capacity: usize,
    per_issuer_capacity: Option<usize>,
    per_parent_zone_capacity: Option<usize>,
    custom_per_parent_zone_capacity: bool,
    clock: ClockFn,
    state: Mutex<ReplayState>,
}

impl fmt::Debug for InMemoryServiceAuthReplayStore {
    fn fmt(&self, f: &mut fmt::Formatter<'_>) -> fmt::Result {
        f.debug_struct("InMemoryServiceAuthReplayStore")
            .field("capacity", &self.capacity)
            .field("per_issuer_capacity", &self.per_issuer_capacity)
            .field("per_parent_zone_capacity", &self.per_parent_zone_capacity)
            .field("count", &self.len())
            .finish_non_exhaustive()
    }
}

impl Default for InMemoryServiceAuthReplayStore {
    fn default() -> Self {
        Self::new()
    }
}

impl InMemoryServiceAuthReplayStore {
    /// Default global capacity of unexpired nonces.
    pub const DEFAULT_CAPACITY: usize = 100_000;
    /// Default limit on unexpired nonces remembered for a single issuer.
    pub const DEFAULT_PER_ISSUER_CAPACITY: usize = 1_000;
    /// Default limit on unexpired nonces shared across `did:web` issuers under one parent domain zone.
    pub const DEFAULT_PER_PARENT_ZONE_CAPACITY: usize = 5_000;

    /// Creates an in-memory replay store with default global (100,000), per-issuer (1,000),
    /// and `did:web` parent-zone (5,000) limits.
    pub fn new() -> Self {
        Self::with_config(Self::DEFAULT_CAPACITY, Arc::new(SystemTime::now))
    }

    /// Creates an in-memory replay store with explicit capacity and clock, keeping the
    /// default per-issuer and `did:web` parent-zone limits.
    pub fn with_config(capacity: usize, clock: ClockFn) -> Self {
        Self {
            capacity: capacity.max(1),
            per_issuer_capacity: Some(Self::DEFAULT_PER_ISSUER_CAPACITY),
            per_parent_zone_capacity: Some(Self::DEFAULT_PER_PARENT_ZONE_CAPACITY),
            custom_per_parent_zone_capacity: false,
            clock,
            state: Mutex::new(ReplayState::default()),
        }
    }

    /// Sets the per-issuer limit on unexpired nonces so one issuer cannot exhaust global
    /// store capacity for other issuers in multi-tenant deployments.
    #[must_use]
    pub fn with_per_issuer_capacity(mut self, limit: usize) -> Self {
        let limit = limit.max(1);
        self.per_issuer_capacity = Some(limit);
        if !self.custom_per_parent_zone_capacity
            && let Some(zone_limit) = self.per_parent_zone_capacity
            && zone_limit < limit
        {
            self.per_parent_zone_capacity = Some(limit);
        }
        self
    }

    /// Removes the per-issuer limit (and default parent-zone limit unless explicitly configured),
    /// leaving only the global capacity.
    #[must_use]
    pub fn without_per_issuer_capacity(mut self) -> Self {
        self.per_issuer_capacity = None;
        if !self.custom_per_parent_zone_capacity {
            self.per_parent_zone_capacity = None;
        }
        self
    }

    /// Sets the per-parent-domain zone limit for `did:web` issuers so subdomain Sybils under a
    /// single domain cannot exhaust global store capacity.
    #[must_use]
    pub fn with_per_parent_zone_capacity(mut self, limit: usize) -> Self {
        self.per_parent_zone_capacity = Some(limit.max(1));
        self.custom_per_parent_zone_capacity = true;
        self
    }

    /// Removes the `did:web` per-parent-domain zone limit.
    #[must_use]
    pub fn without_per_parent_zone_capacity(mut self) -> Self {
        self.per_parent_zone_capacity = None;
        self.custom_per_parent_zone_capacity = true;
        self
    }

    /// Number of nonces currently remembered.
    pub fn len(&self) -> usize {
        self.state.lock().map_or(0, |guard| guard.total)
    }

    /// Returns `true` if no nonces are currently stored.
    pub fn is_empty(&self) -> bool {
        self.len() == 0
    }
}

impl ServiceAuthReplayStore for InMemoryServiceAuthReplayStore {
    fn claim<'a>(
        &'a self,
        nonce: &'a str,
        issuer: &'a str,
        expires_at: SystemTime,
    ) -> BoxFuture<'a, Result<bool, ReplayStoreError>> {
        Box::pin(async move {
            let now = (self.clock)();
            let mut guard = self
                .state
                .lock()
                .map_err(|_| ReplayStoreError::Backend("replay store lock poisoned".into()))?;
            let state = &mut *guard;
            state.evict_expired(now);

            if let Some(&recorded_until) = state
                .by_issuer
                .get(issuer)
                .and_then(|nonces| nonces.get(nonce))
                && recorded_until > now
            {
                return Ok(false);
            }
            if expires_at <= now {
                return Ok(true);
            }
            if let Some(limit) = self.per_issuer_capacity
                && state.issuer_len(issuer) >= limit
            {
                return Err(ReplayStoreError::CapacityExceeded { capacity: limit });
            }
            let parent_zone = did_web_parent_zone(issuer);
            if let Some(limit) = self.per_parent_zone_capacity
                && let Some(ref zone) = parent_zone
                && state.zone_len(zone) >= limit
            {
                return Err(ReplayStoreError::CapacityExceeded { capacity: limit });
            }
            if state.total >= self.capacity {
                return Err(ReplayStoreError::CapacityExceeded {
                    capacity: self.capacity,
                });
            }

            let issuer_key: Arc<str> =
                if let Some((existing_key, _)) = state.by_issuer.get_key_value(issuer) {
                    Arc::clone(existing_key)
                } else {
                    Arc::from(issuer)
                };
            let nonce_owned = nonce.to_owned();
            let inserted_new = state
                .by_issuer
                .entry(Arc::clone(&issuer_key))
                .or_default()
                .insert(nonce_owned.clone(), expires_at)
                .is_none();
            if inserted_new {
                state.total += 1;
                if let Some(zone) = parent_zone {
                    *state.by_parent_zone.entry(zone).or_insert(0) += 1;
                }
            }
            state
                .expirations
                .push(Reverse((expires_at, issuer_key, nonce_owned)));
            Ok(true)
        })
    }
}

#[cfg(all(test, not(target_arch = "wasm32")))]
mod tests {
    use std::time::Duration;

    use web_time::UNIX_EPOCH;

    use super::*;

    fn ts(secs: u64) -> SystemTime {
        UNIX_EPOCH + Duration::from_secs(secs)
    }

    fn pinned_store(capacity: usize, clock: Arc<Mutex<u64>>) -> InMemoryServiceAuthReplayStore {
        InMemoryServiceAuthReplayStore::with_config(
            capacity,
            Arc::new(move || ts(*clock.lock().unwrap())),
        )
    }

    #[tokio::test]
    async fn default_per_issuer_cap_isolates_a_flooding_issuer() {
        let clock = Arc::new(Mutex::new(1_700_000_000));
        let store = pinned_store(100_000, clock);
        let limit = InMemoryServiceAuthReplayStore::DEFAULT_PER_ISSUER_CAPACITY;
        for i in 0..limit {
            assert!(
                store
                    .claim(&format!("n{i}"), "did:plc:noisy", ts(1_700_000_060))
                    .await
                    .unwrap()
            );
        }
        assert_eq!(
            store
                .claim("one-more", "did:plc:noisy", ts(1_700_000_060))
                .await,
            Err(ReplayStoreError::CapacityExceeded { capacity: limit })
        );
        assert!(
            store
                .claim("n0", "did:plc:quiet", ts(1_700_000_060))
                .await
                .unwrap()
        );
        assert_eq!(store.len(), limit + 1);
    }

    #[tokio::test]
    async fn issuer_cap_evicts_own_expired_entries_before_rejecting() {
        let clock = Arc::new(Mutex::new(1_700_000_000));
        let store = pinned_store(10, Arc::clone(&clock)).with_per_issuer_capacity(2);
        assert!(
            store
                .claim("a", "did:plc:x", ts(1_700_000_005))
                .await
                .unwrap()
        );
        assert!(
            store
                .claim("b", "did:plc:x", ts(1_700_000_005))
                .await
                .unwrap()
        );
        assert!(
            store
                .claim("c", "did:plc:x", ts(1_700_000_005))
                .await
                .is_err()
        );
        // Expired well before any fixed 30 s interval: min-heap eviction immediately frees slots.
        *clock.lock().unwrap() = 1_700_000_006;
        assert!(
            store
                .claim("c", "did:plc:x", ts(1_700_000_050))
                .await
                .unwrap()
        );
        assert_eq!(store.len(), 1);
    }

    #[tokio::test]
    async fn without_per_issuer_capacity_only_global_limit_applies() {
        let clock = Arc::new(Mutex::new(1_700_000_000));
        let store = pinned_store(3, clock)
            .with_per_issuer_capacity(1)
            .without_per_issuer_capacity();
        for nonce in ["a", "b", "c"] {
            assert!(
                store
                    .claim(nonce, "did:plc:x", ts(1_700_000_050))
                    .await
                    .unwrap()
            );
        }
        assert_eq!(
            store.claim("d", "did:plc:y", ts(1_700_000_050)).await,
            Err(ReplayStoreError::CapacityExceeded { capacity: 3 })
        );
    }

    #[tokio::test]
    async fn did_web_parent_zone_cap_isolates_subdomain_sybils_and_evicts_on_expiry() {
        let clock = Arc::new(Mutex::new(1_700_000_000));
        let store = pinned_store(100, Arc::clone(&clock))
            .with_per_issuer_capacity(2)
            .with_per_parent_zone_capacity(4);

        // Two subdomains under evil.example saturate the parent-zone cap (4), while each stays
        // within the per-issuer cap (2).
        for sub in ["s1", "s2"] {
            let iss = format!("did:web:{sub}.evil.example");
            for i in 0..2 {
                assert!(
                    store
                        .claim(&format!("n{i}"), &iss, ts(1_700_000_010))
                        .await
                        .unwrap()
                );
            }
        }
        // A third subdomain under the same parent zone is rejected.
        assert_eq!(
            store
                .claim("n0", "did:web:s3.evil.example", ts(1_700_000_010))
                .await,
            Err(ReplayStoreError::CapacityExceeded { capacity: 4 })
        );
        // Unrelated did:web domain and did:plc issuers remain unaffected.
        assert!(
            store
                .claim("n0", "did:web:api.good.example", ts(1_700_000_050))
                .await
                .unwrap()
        );
        assert!(
            store
                .claim("n0", "did:plc:unrelated234567234567abc", ts(1_700_000_050))
                .await
                .unwrap()
        );

        // Once evil.example's nonces expire, the zone count is reclaimed immediately.
        *clock.lock().unwrap() = 1_700_000_011;
        assert!(
            store
                .claim("fresh", "did:web:s3.evil.example", ts(1_700_000_050))
                .await
                .unwrap()
        );
        assert_eq!(store.len(), 3);
    }

    #[tokio::test]
    async fn without_per_parent_zone_capacity_allows_shared_did_web_zone() {
        let clock = Arc::new(Mutex::new(1_700_000_000));
        let store = pinned_store(10, clock)
            .with_per_issuer_capacity(2)
            .with_per_parent_zone_capacity(2)
            .without_per_parent_zone_capacity();
        assert!(
            store
                .claim("a", "did:web:s1.example.com", ts(1_700_000_050))
                .await
                .unwrap()
        );
        assert!(
            store
                .claim("b", "did:web:s2.example.com", ts(1_700_000_050))
                .await
                .unwrap()
        );
        assert!(
            store
                .claim("c", "did:web:s3.example.com", ts(1_700_000_050))
                .await
                .unwrap()
        );
        assert_eq!(store.len(), 3);
    }
}

//! Opt-in, injectable repository re-synchronization (`draft-holmgren-at-repository-04` §8.6).
//!
//! When a firehose consumer detects desynchronization — either a `#commit` whose `prevData`
//! differs from the locally tracked MST root, or a `#sync` announcing a newer revision — it
//! fetches the full repository via `com.atproto.sync.getRepo` (preferring the direct upstream,
//! following redirects with per-hop SSRF validation), verifies the CAR and rebuilds the
//! `path -> CID` map, and buffers/replays any `#commit`s that arrived for that DID while the
//! fetch was in flight.

use std::collections::{BTreeMap, VecDeque};
use std::fmt;
use std::sync::Arc;
use std::time::Duration;

use async_lock::Mutex;
use bytes::Bytes;
use http::{Method, Request, StatusCode, header::ACCEPT};
use petrel::net::{
    RedirectPolicy, SendOptions, SharedTransport, TransportError, send_with_redirects,
};
use petrel::rt::{BoxFuture, MaybeSend, MaybeSync, SystemTime};
use petrel_core::{Cid, Tid};
use url::Url;

use crate::car::{DiffCarBlockReader, ParsedCarArchive};
use crate::repo_seam::{
    CANONICAL_EMPTY_MST_CID, RepositoryCommitOperation, RepositoryLimits, RepositoryReadPolicy,
    RepositorySigningKeyResolver, validate_full_mst, verify_commit_with_resolver,
};
use crate::types::{RelayCommitEvent, RelayEvent, RelaySyncEvent};

/// Default per-DID limit on `#commit` messages buffered while a resync fetch is in flight.
pub const DEFAULT_MAX_BUFFERED_COMMITS: usize = 1024;
/// Default maximum resync fetch rounds when buffered commits still show a discontinuity.
pub const DEFAULT_MAX_RESYNC_ROUNDS: usize = 2;

/// Local tracked state for one synchronized repository (`path -> record CID`).
#[derive(Debug, Clone, PartialEq, Eq)]
pub struct TrackedRepository {
    pub did: String,
    pub rev: String,
    pub commit_cid: Cid,
    pub data_cid: Cid,
    pub records: BTreeMap<String, Cid>,
}

/// Result of processing one firehose event through [`RepositoryResynchronizer`].
#[derive(Debug, Clone, PartialEq, Eq)]
pub enum ResyncOutcome {
    /// A `#commit` matched local state and was verified and applied directly.
    Applied(TrackedRepository),
    /// Desynchronization was detected, the full repository was fetched and verified, and
    /// `replayed_commits` buffered `#commit`s were applied on top.
    Resynchronized {
        repository: TrackedRepository,
        replayed_commits: usize,
    },
    /// A resynchronization fetch is already in flight for this DID; the event was buffered.
    Buffered,
    /// The event was a rollback or stale revision (`rev <= tracked.rev`) and was ignored.
    Ignored,
}

/// Errors produced during repository re-synchronization.
#[derive(Debug, Clone, PartialEq, Eq, thiserror::Error)]
pub enum ResyncError {
    /// Initial URL or a redirect target violated SSRF / transport security policy.
    #[error("resynchronization security policy violation: {0}")]
    SecurityViolation(String),
    /// Fetching `com.atproto.sync.getRepo` failed.
    #[error("resynchronization fetch failed: {0}")]
    FetchFailed(String),
    /// CAR, commit signature, MST, or revision verification failed.
    #[error("resynchronization verification failed: {0}")]
    VerificationFailed(String),
    /// Too many `#commit` events arrived for `did` while a fetch was in flight.
    #[error("resynchronization commit buffer overflow for {did} (limit {limit})")]
    BufferOverflow { did: String, limit: usize },
    /// Re-synchronization could not converge to a consistent repository state.
    #[error("resynchronization required: {0}")]
    ResynchronizationRequired(String),
}

/// Resolves the canonical repository host (PDS) URL for a DID when the direct upstream fails.
pub trait CanonicalHostResolver: MaybeSend + MaybeSync + fmt::Debug {
    fn resolve_canonical_host<'a>(
        &'a self,
        did: &'a str,
    ) -> BoxFuture<'a, Result<Option<Url>, ResyncError>>;
}

/// Injectable fetcher for full-repository CAR exports (`com.atproto.sync.getRepo`).
pub trait RepositoryResyncFetcher: MaybeSend + MaybeSync + fmt::Debug {
    /// Fetches the full CAR archive for `did`, preferring `upstream` when provided.
    fn fetch_repo<'a>(
        &'a self,
        did: &'a str,
        upstream: Option<&'a Url>,
    ) -> BoxFuture<'a, Result<Vec<u8>, ResyncError>>;
}

/// HTTP [`RepositoryResyncFetcher`] backed by Petrel's [`SharedTransport`] and
/// [`send_with_redirects`].
///
/// Prefers the direct upstream (`com.atproto.sync.getRepo?did=...`), follows up to 5 HTTP
/// redirects while enforcing Petrel's SSRF policy on the initial URL and every redirect target,
/// and optionally falls back to a [`CanonicalHostResolver`] on non-security fetch failures.
#[derive(Clone)]
pub struct HttpRepositoryResyncFetcher {
    transport: SharedTransport,
    options: SendOptions,
    canonical_host_resolver: Option<Arc<dyn CanonicalHostResolver>>,
}

impl fmt::Debug for HttpRepositoryResyncFetcher {
    fn fmt(&self, f: &mut fmt::Formatter<'_>) -> fmt::Result {
        f.debug_struct("HttpRepositoryResyncFetcher")
            .field("options", &self.options)
            .field(
                "has_canonical_host_resolver",
                &self.canonical_host_resolver.is_some(),
            )
            .finish_non_exhaustive()
    }
}

impl HttpRepositoryResyncFetcher {
    /// Creates a fetcher using `transport` and `max_car_bytes` response size limit.
    pub fn new(transport: SharedTransport) -> Self {
        let mut options = SendOptions::new();
        options.anonymous = true;
        options.max_response_bytes =
            Some(u64::try_from(RepositoryLimits::STANDARD.maximum_car_bytes).unwrap_or(u64::MAX));
        Self {
            transport,
            options,
            canonical_host_resolver: None,
        }
    }

    /// Creates a fetcher backed by Petrel's native [`petrel::net::ReqwestTransport`]
    /// (with DNS-level SSRF filtering via `FilteringDns` and no proxies/cookies).
    #[cfg(all(not(target_arch = "wasm32"), feature = "native"))]
    pub fn native() -> Result<Self, ResyncError> {
        let transport = petrel::net::ReqwestTransport::new()
            .map_err(|e| ResyncError::FetchFailed(e.to_string()))?;
        Ok(Self::new(Arc::new(transport)))
    }

    /// Configures per-request [`SendOptions`] (timeouts, `max_response_bytes`, `allow_loopback`).
    #[must_use]
    pub fn with_send_options(mut self, options: SendOptions) -> Self {
        self.options = options;
        self
    }

    /// Configures an optional fallback canonical host (PDS) resolver when the direct upstream
    /// cannot serve `getRepo`.
    #[must_use]
    pub fn with_canonical_host_resolver(
        mut self,
        resolver: Arc<dyn CanonicalHostResolver>,
    ) -> Self {
        self.canonical_host_resolver = Some(resolver);
        self
    }

    /// Builds `<service_http_origin>/xrpc/com.atproto.sync.getRepo?did=<did>` from a service or
    /// subscription URL (`wss://` -> `https://`, `ws://` -> `http://`, stripping `/xrpc/...`).
    pub fn get_repo_url(base: &Url, did: &str) -> Result<Url, ResyncError> {
        let mut url = http_origin_from_subscription_url(base)?;
        let base_path = url.path().trim_matches('/');
        let path = if base_path.is_empty() {
            "/xrpc/com.atproto.sync.getRepo".to_owned()
        } else {
            format!("/{base_path}/xrpc/com.atproto.sync.getRepo")
        };
        url.set_path(&path);
        url.set_query(None);
        url.set_fragment(None);
        url.query_pairs_mut().append_pair("did", did);
        Ok(url)
    }

    async fn fetch_from_origin(&self, base: &Url, did: &str) -> Result<Vec<u8>, ResyncError> {
        let url = Self::get_repo_url(base, did)?;
        let request = Request::builder()
            .method(Method::GET)
            .uri(url.as_str())
            .header(ACCEPT, "application/vnd.ipld.car")
            .body(Bytes::new())
            .map_err(|e| ResyncError::FetchFailed(e.to_string()))?;

        let response = send_with_redirects(
            self.transport.as_ref(),
            request,
            &self.options,
            RedirectPolicy::Follow,
        )
        .await
        .map_err(|err| match err {
            TransportError::PolicyViolation(msg) => ResyncError::SecurityViolation(msg),
            other => ResyncError::FetchFailed(other.to_string()),
        })?;

        if response.status() != StatusCode::OK {
            return Err(ResyncError::FetchFailed(format!(
                "getRepo returned HTTP {}",
                response.status().as_u16()
            )));
        }

        Ok(response.into_body().to_vec())
    }
}

impl RepositoryResyncFetcher for HttpRepositoryResyncFetcher {
    fn fetch_repo<'a>(
        &'a self,
        did: &'a str,
        upstream: Option<&'a Url>,
    ) -> BoxFuture<'a, Result<Vec<u8>, ResyncError>> {
        Box::pin(async move {
            let mut last_error: Option<ResyncError> = None;

            if let Some(upstream_url) = upstream {
                match self.fetch_from_origin(upstream_url, did).await {
                    Ok(car) => return Ok(car),
                    // Never fall back past an SSRF / redirect policy violation.
                    Err(err @ ResyncError::SecurityViolation(_)) => return Err(err),
                    Err(err) => last_error = Some(err),
                }
            }

            if let Some(resolver) = &self.canonical_host_resolver
                && let Some(canonical_host) = resolver.resolve_canonical_host(did).await?
            {
                let same_as_upstream = upstream.is_some_and(|u| {
                    http_origin_from_subscription_url(u).ok()
                        == http_origin_from_subscription_url(&canonical_host).ok()
                });
                if !same_as_upstream {
                    return self.fetch_from_origin(&canonical_host, did).await;
                }
            }

            Err(last_error.unwrap_or_else(|| {
                ResyncError::FetchFailed(format!("no upstream or canonical host for {did}"))
            }))
        })
    }
}

/// Converts a WebSocket or HTTP subscription URL (`wss://host[/base]/xrpc/...`) to its HTTP(S)
/// service base URL (`https://host[/base]`).
pub fn http_origin_from_subscription_url(url: &Url) -> Result<Url, ResyncError> {
    let mut out = url.clone();
    match out.scheme().to_ascii_lowercase().as_str() {
        "wss" => {
            out.set_scheme("https")
                .map_err(|()| ResyncError::SecurityViolation("invalid URL scheme".to_owned()))?;
        }
        "ws" => {
            out.set_scheme("http")
                .map_err(|()| ResyncError::SecurityViolation("invalid URL scheme".to_owned()))?;
        }
        "https" | "http" => {}
        scheme => {
            return Err(ResyncError::SecurityViolation(format!(
                "unsupported scheme '{scheme}'"
            )));
        }
    }
    let trimmed = match out.path().find("/xrpc/") {
        Some(idx) => &out.path()[..idx],
        None => out.path().trim_end_matches('/'),
    };
    let clean_path = trimmed.to_owned();
    out.set_path(&clean_path);
    out.set_query(None);
    out.set_fragment(None);
    Ok(out)
}

#[derive(Debug, Default)]
struct InFlightResync {
    buffered_commits: VecDeque<RelayCommitEvent>,
    min_sync_rev: Option<String>,
}

#[derive(Debug, Default)]
struct ResyncState {
    tracked: BTreeMap<String, TrackedRepository>,
    in_flight: BTreeMap<String, InFlightResync>,
}

/// Guard that removes `did` from `in_flight` if the resync future is dropped before completing.
struct InFlightDropGuard {
    state: Arc<Mutex<ResyncState>>,
    did: String,
    armed: bool,
}

impl InFlightDropGuard {
    fn new(state: Arc<Mutex<ResyncState>>, did: String) -> Self {
        Self {
            state,
            did,
            armed: true,
        }
    }

    fn disarm(&mut self) {
        self.armed = false;
    }
}

impl Drop for InFlightDropGuard {
    fn drop(&mut self) {
        if self.armed
            && let Some(mut guard) = self.state.try_lock()
        {
            guard.in_flight.remove(&self.did);
        }
    }
}

/// Opt-in, per-DID firehose repository synchronizer implementing
/// `draft-holmgren-at-repository-04` §8.6.
pub struct RepositoryResynchronizer {
    upstream: Option<Url>,
    fetcher: Arc<dyn RepositoryResyncFetcher>,
    key_resolver: Arc<dyn RepositorySigningKeyResolver>,
    limits: RepositoryLimits,
    read_policy: RepositoryReadPolicy,
    maximum_clock_skew: Duration,
    max_buffered_commits: usize,
    max_resync_rounds: usize,
    state: Arc<Mutex<ResyncState>>,
}

impl fmt::Debug for RepositoryResynchronizer {
    fn fmt(&self, f: &mut fmt::Formatter<'_>) -> fmt::Result {
        f.debug_struct("RepositoryResynchronizer")
            .field("upstream", &self.upstream)
            .field("fetcher", &self.fetcher)
            .field("limits", &self.limits)
            .field("read_policy", &self.read_policy)
            .field("maximum_clock_skew", &self.maximum_clock_skew)
            .field("max_buffered_commits", &self.max_buffered_commits)
            .field("max_resync_rounds", &self.max_resync_rounds)
            .finish_non_exhaustive()
    }
}

impl RepositoryResynchronizer {
    /// Creates a resynchronizer using `fetcher` and `key_resolver`.
    ///
    /// Defaults to [`RepositoryReadPolicy::DataModel`] so full-repository reads remain tolerant of
    /// historical record quirks (such as zero-size blob references, draft §3.3).
    #[cfg_attr(target_arch = "wasm32", allow(clippy::arc_with_non_send_sync))]
    pub fn new(
        fetcher: Arc<dyn RepositoryResyncFetcher>,
        key_resolver: Arc<dyn RepositorySigningKeyResolver>,
    ) -> Self {
        Self {
            upstream: None,
            fetcher,
            key_resolver,
            limits: RepositoryLimits::STANDARD,
            read_policy: RepositoryReadPolicy::DataModel,
            maximum_clock_skew: Duration::from_secs(300),
            max_buffered_commits: DEFAULT_MAX_BUFFERED_COMMITS,
            max_resync_rounds: DEFAULT_MAX_RESYNC_ROUNDS,
            state: Arc::new(Mutex::new(ResyncState::default())),
        }
    }

    /// Sets the preferred direct upstream URL (either `https://`/`http://` or the firehose
    /// `wss://`/`ws://` subscription URL).
    #[must_use]
    pub fn with_upstream(mut self, upstream: Url) -> Self {
        self.upstream = Some(upstream);
        self
    }

    /// Sets repository verification limits.
    #[must_use]
    pub const fn with_limits(mut self, limits: RepositoryLimits) -> Self {
        self.limits = limits;
        self
    }

    /// Sets the record read policy used when verifying diffs and full-repository CARs.
    #[must_use]
    pub const fn with_read_policy(mut self, policy: RepositoryReadPolicy) -> Self {
        self.read_policy = policy;
        self
    }

    /// Sets the maximum tolerated future clock skew on commit/sync revisions.
    #[must_use]
    pub const fn with_maximum_clock_skew(mut self, skew: Duration) -> Self {
        self.maximum_clock_skew = skew;
        self
    }

    /// Sets the per-DID cap on `#commit` messages buffered during an in-flight resync fetch.
    #[must_use]
    pub fn with_max_buffered_commits(mut self, limit: usize) -> Self {
        self.max_buffered_commits = limit.max(1);
        self
    }

    /// Sets the maximum number of consecutive fetch rounds attempted if buffered commits still
    /// exhibit a `prevData` discontinuity.
    #[must_use]
    pub fn with_max_resync_rounds(mut self, rounds: usize) -> Self {
        self.max_resync_rounds = rounds.max(1);
        self
    }

    /// Returns the configured preferred upstream URL, if any.
    pub fn upstream(&self) -> Option<&Url> {
        self.upstream.as_ref()
    }

    /// Pre-seeds locally tracked repository state (for example restored from durable storage).
    pub async fn seed(&self, repository: TrackedRepository) {
        self.state
            .lock()
            .await
            .tracked
            .insert(repository.did.clone(), repository);
    }

    /// Returns the currently tracked state for `did`, if any.
    pub async fn repository(&self, did: &str) -> Option<TrackedRepository> {
        self.state.lock().await.tracked.get(did).cloned()
    }

    /// Processes a [`RelayEvent`]. Non-repository events (`#identity`, `#account`, `#info`,
    /// `#error`) return `Ok(None)`.
    pub async fn handle_event(
        &self,
        event: &RelayEvent,
    ) -> Result<Option<ResyncOutcome>, ResyncError> {
        self.handle_event_with_upstream(event, self.upstream.as_ref())
            .await
    }

    /// Processes a [`RelayEvent`], overriding the preferred upstream URL for this call when
    /// `self.upstream` is unset.
    pub(crate) async fn handle_event_with_upstream(
        &self,
        event: &RelayEvent,
        fallback_upstream: Option<&Url>,
    ) -> Result<Option<ResyncOutcome>, ResyncError> {
        let upstream = self.upstream.as_ref().or(fallback_upstream);
        match event {
            RelayEvent::Commit(commit) => {
                self.handle_commit_inner(commit, upstream).await.map(Some)
            }
            RelayEvent::Sync(sync) => self.handle_sync_inner(sync, upstream).await.map(Some),
            RelayEvent::Identity(_)
            | RelayEvent::Account(_)
            | RelayEvent::Info(_)
            | RelayEvent::Error(_) => Ok(None),
        }
    }

    /// Processes a `#commit` event per draft §8.5 and §8.6.
    pub async fn handle_commit(
        &self,
        event: &RelayCommitEvent,
    ) -> Result<ResyncOutcome, ResyncError> {
        self.handle_commit_inner(event, self.upstream.as_ref())
            .await
    }

    /// Processes a `#sync` event per draft §8.4.3 and §8.6.
    pub async fn handle_sync(&self, event: &RelaySyncEvent) -> Result<ResyncOutcome, ResyncError> {
        self.handle_sync_inner(event, self.upstream.as_ref()).await
    }

    async fn handle_commit_inner(
        &self,
        event: &RelayCommitEvent,
        upstream: Option<&Url>,
    ) -> Result<ResyncOutcome, ResyncError> {
        // If a resync fetch is already in flight for this DID, buffer immediately (§8.6).
        {
            let mut guard = self.state.lock().await;
            if let Some(in_flight) = guard.in_flight.get_mut(&event.repo) {
                if in_flight.buffered_commits.len() >= self.max_buffered_commits {
                    return Err(ResyncError::BufferOverflow {
                        did: event.repo.clone(),
                        limit: self.max_buffered_commits,
                    });
                }
                in_flight.buffered_commits.push_back(event.clone());
                return Ok(ResyncOutcome::Buffered);
            }
        }

        // Verify cryptographic signature and diff inversion BEFORE triggering any network fetch
        // (§8.5 steps 1-4 before step 6).
        let verified = event
            .verify(
                self.key_resolver.as_ref(),
                &self.limits,
                self.read_policy,
                SystemTime::now(),
                self.maximum_clock_skew,
            )
            .await
            .map_err(|e| ResyncError::VerificationFailed(e.to_string()))?;

        let event_tid = Tid::parse(&event.rev)
            .map_err(|_| ResyncError::VerificationFailed(format!("invalid rev '{}'", event.rev)))?;

        {
            let mut guard = self.state.lock().await;
            // Re-check in_flight in case another concurrent call started a resync while we were
            // verifying this commit.
            if let Some(in_flight) = guard.in_flight.get_mut(&event.repo) {
                if in_flight.buffered_commits.len() >= self.max_buffered_commits {
                    return Err(ResyncError::BufferOverflow {
                        did: event.repo.clone(),
                        limit: self.max_buffered_commits,
                    });
                }
                in_flight.buffered_commits.push_back(event.clone());
                return Ok(ResyncOutcome::Buffered);
            }

            if let Some(tracked) = guard.tracked.get_mut(&event.repo) {
                let tracked_tid = Tid::parse(&tracked.rev).map_err(|_| {
                    ResyncError::VerificationFailed(format!(
                        "invalid tracked rev '{}'",
                        tracked.rev
                    ))
                })?;
                // §8.5 step 5: non-increasing rev MUST be ignored.
                if event_tid <= tracked_tid {
                    return Ok(ResyncOutcome::Ignored);
                }
                // §8.5 step 6: prevData matches tracked MST root -> apply directly.
                if event.prev_data_cid.as_ref() == Some(&tracked.data_cid) {
                    apply_operations(&mut tracked.records, &verified.operations);
                    tracked.rev = verified.commit.descriptor.revision;
                    tracked.commit_cid = verified.commit.commit_cid;
                    tracked.data_cid = verified.commit.descriptor.data_cid;
                    return Ok(ResyncOutcome::Applied(tracked.clone()));
                }
            } else {
                let empty_cid = Cid::parse(CANONICAL_EMPTY_MST_CID).map_err(|e| {
                    ResyncError::VerificationFailed(format!("empty MST CID parse failed: {e}"))
                })?;
                if event.prev_data_cid.as_ref() == Some(&empty_cid) {
                    let mut records = BTreeMap::new();
                    apply_operations(&mut records, &verified.operations);
                    let repo = TrackedRepository {
                        did: event.repo.clone(),
                        rev: verified.commit.descriptor.revision,
                        commit_cid: verified.commit.commit_cid,
                        data_cid: verified.commit.descriptor.data_cid,
                        records,
                    };
                    guard.tracked.insert(event.repo.clone(), repo.clone());
                    return Ok(ResyncOutcome::Applied(repo));
                }
            }

            // Desynchronized -> begin §8.6 resync, queuing this commit so a slightly behind
            // cached upstream snapshot can still replay it cleanly.
            let mut in_flight = InFlightResync::default();
            in_flight.buffered_commits.push_back(event.clone());
            guard.in_flight.insert(event.repo.clone(), in_flight);
        }

        self.run_resync(&event.repo, upstream).await
    }

    async fn handle_sync_inner(
        &self,
        event: &RelaySyncEvent,
        upstream: Option<&Url>,
    ) -> Result<ResyncOutcome, ResyncError> {
        // §8.4.3: always verify the signed commit object first.
        let verified = event
            .verify(
                self.key_resolver.as_ref(),
                &self.limits,
                SystemTime::now(),
                self.maximum_clock_skew,
            )
            .await
            .map_err(|e| ResyncError::VerificationFailed(e.to_string()))?;

        let event_tid = Tid::parse(&event.rev)
            .map_err(|_| ResyncError::VerificationFailed(format!("invalid rev '{}'", event.rev)))?;

        {
            let mut guard = self.state.lock().await;
            if let Some(tracked) = guard.tracked.get(&event.did) {
                let tracked_tid = Tid::parse(&tracked.rev).map_err(|_| {
                    ResyncError::VerificationFailed(format!(
                        "invalid tracked rev '{}'",
                        tracked.rev
                    ))
                })?;
                // §8.4.3: `#sync` with rev <= tracked rev is a rollback and MUST be ignored.
                if event_tid <= tracked_tid {
                    return Ok(ResyncOutcome::Ignored);
                }
                // Already matches local state exactly.
                if verified.commit_cid == tracked.commit_cid
                    && verified.descriptor.data_cid == tracked.data_cid
                {
                    return Ok(ResyncOutcome::Ignored);
                }
            }

            if let Some(in_flight) = guard.in_flight.get_mut(&event.did) {
                let should_update = in_flight
                    .min_sync_rev
                    .as_deref()
                    .and_then(|r| Tid::parse(r).ok())
                    .is_none_or(|prev| event_tid > prev);
                if should_update {
                    in_flight.min_sync_rev = Some(event.rev.clone());
                }
                return Ok(ResyncOutcome::Buffered);
            }

            guard.in_flight.insert(
                event.did.clone(),
                InFlightResync {
                    buffered_commits: VecDeque::new(),
                    min_sync_rev: Some(event.rev.clone()),
                },
            );
        }

        self.run_resync(&event.did, upstream).await
    }

    async fn run_resync(
        &self,
        did: &str,
        upstream: Option<&Url>,
    ) -> Result<ResyncOutcome, ResyncError> {
        let mut drop_guard = InFlightDropGuard::new(Arc::clone(&self.state), did.to_owned());
        let result = self.run_resync_rounds(did, upstream).await;
        if result.is_err() {
            self.state.lock().await.in_flight.remove(did);
        }
        drop_guard.disarm();
        result
    }

    async fn run_resync_rounds(
        &self,
        did: &str,
        upstream: Option<&Url>,
    ) -> Result<ResyncOutcome, ResyncError> {
        let mut total_replayed = 0usize;

        for round in 0..self.max_resync_rounds {
            let tracked_tid = {
                let guard = self.state.lock().await;
                guard
                    .tracked
                    .get(did)
                    .map(|r| Tid::parse(&r.rev))
                    .transpose()
                    .map_err(|_| {
                        ResyncError::VerificationFailed("invalid tracked rev".to_owned())
                    })?
            };

            let car_bytes = self.fetcher.fetch_repo(did, upstream).await?;
            let candidate = self
                .verify_full_repo_car(did, &car_bytes, tracked_tid)
                .await?;

            if let Some(final_repo) = self
                .drain_buffered_commits(did, candidate, &mut total_replayed)
                .await?
            {
                return Ok(ResyncOutcome::Resynchronized {
                    repository: final_repo,
                    replayed_commits: total_replayed,
                });
            }

            if round + 1 >= self.max_resync_rounds {
                break;
            }
        }

        Err(ResyncError::ResynchronizationRequired(format!(
            "repository {did} did not converge after {} resynchronization round(s)",
            self.max_resync_rounds
        )))
    }

    async fn drain_buffered_commits(
        &self,
        did: &str,
        mut candidate: TrackedRepository,
        total_replayed: &mut usize,
    ) -> Result<Option<TrackedRepository>, ResyncError> {
        loop {
            let batch: Vec<RelayCommitEvent> = {
                let mut guard = self.state.lock().await;
                let Some(in_flight) = guard.in_flight.get_mut(did) else {
                    return Err(ResyncError::ResynchronizationRequired(format!(
                        "missing in-flight resync entry for {did}"
                    )));
                };

                if in_flight.buffered_commits.is_empty() {
                    let candidate_tid = Tid::parse(&candidate.rev).map_err(|_| {
                        ResyncError::VerificationFailed(format!(
                            "invalid fetched rev '{}'",
                            candidate.rev
                        ))
                    })?;
                    let min_sync_unsatisfied = in_flight
                        .min_sync_rev
                        .as_deref()
                        .and_then(|r| Tid::parse(r).ok())
                        .is_some_and(|min_tid| candidate_tid < min_tid);
                    if min_sync_unsatisfied {
                        return Ok(None);
                    }
                    guard.tracked.insert(did.to_owned(), candidate.clone());
                    guard.in_flight.remove(did);
                    return Ok(Some(candidate));
                }
                in_flight.buffered_commits.drain(..).collect()
            };

            if !self
                .replay_buffered_batch(did, &batch, &mut candidate, total_replayed)
                .await?
            {
                return Ok(None);
            }
        }
    }

    async fn replay_buffered_batch(
        &self,
        did: &str,
        batch: &[RelayCommitEvent],
        candidate: &mut TrackedRepository,
        total_replayed: &mut usize,
    ) -> Result<bool, ResyncError> {
        for (idx, buffered) in batch.iter().enumerate() {
            let buffered_tid = Tid::parse(&buffered.rev).map_err(|_| {
                ResyncError::VerificationFailed(format!("invalid buffered rev '{}'", buffered.rev))
            })?;
            let candidate_tid = Tid::parse(&candidate.rev).map_err(|_| {
                ResyncError::VerificationFailed(format!(
                    "invalid candidate rev '{}'",
                    candidate.rev
                ))
            })?;
            if buffered_tid <= candidate_tid {
                continue;
            }

            let verified = buffered
                .verify(
                    self.key_resolver.as_ref(),
                    &self.limits,
                    self.read_policy,
                    SystemTime::now(),
                    self.maximum_clock_skew,
                )
                .await
                .map_err(|e| ResyncError::VerificationFailed(e.to_string()))?;

            if buffered.prev_data_cid.as_ref() != Some(&candidate.data_cid) {
                let mut guard = self.state.lock().await;
                if let Some(in_flight) = guard.in_flight.get_mut(did) {
                    for pending in batch[idx..].iter().rev() {
                        in_flight.buffered_commits.push_front(pending.clone());
                    }
                }
                return Ok(false);
            }

            apply_operations(&mut candidate.records, &verified.operations);
            candidate.rev = verified.commit.descriptor.revision;
            candidate.commit_cid = verified.commit.commit_cid;
            candidate.data_cid = verified.commit.descriptor.data_cid;
            *total_replayed += 1;
        }
        Ok(true)
    }

    async fn verify_full_repo_car(
        &self,
        expected_did: &str,
        car: &[u8],
        tracked_tid: Option<Tid>,
    ) -> Result<TrackedRepository, ResyncError> {
        if car.is_empty() || car.len() > self.limits.maximum_car_bytes {
            return Err(ResyncError::VerificationFailed(
                "CAR size out of bounds".to_owned(),
            ));
        }
        let parsed = ParsedCarArchive::parse(car, self.limits.maximum_car_bytes, true)
            .map_err(|e| ResyncError::VerificationFailed(e.to_string()))?;
        let root_cid = parsed.root_cid().clone();
        let commit_bytes = parsed.block_bytes(&root_cid).ok_or_else(|| {
            ResyncError::VerificationFailed("missing root commit block in CAR".to_owned())
        })?;
        let commit = verify_commit_with_resolver(
            commit_bytes,
            &root_cid,
            self.key_resolver.as_ref(),
            Some(expected_did),
        )
        .await
        .map_err(|e| ResyncError::VerificationFailed(e.to_string()))?;

        let commit_tid = Tid::parse(&commit.descriptor.revision).map_err(|_| {
            ResyncError::VerificationFailed(format!(
                "invalid commit rev '{}'",
                commit.descriptor.revision
            ))
        })?;
        if let Some(prev) = tracked_tid
            && commit_tid < prev
        {
            return Err(ResyncError::VerificationFailed(format!(
                "fetched repository rev {} is older than tracked rev {}",
                commit.descriptor.revision,
                prev.as_str()
            )));
        }

        let mst = validate_full_mst(
            &commit.descriptor.data_cid,
            &parsed,
            &self.limits,
            self.read_policy,
            self.limits.maximum_car_bytes,
        )
        .await
        .map_err(|e| ResyncError::VerificationFailed(e.to_string()))?;

        Ok(TrackedRepository {
            did: commit.descriptor.did,
            rev: commit.descriptor.revision,
            commit_cid: root_cid,
            data_cid: commit.descriptor.data_cid,
            records: mst.records,
        })
    }
}

fn apply_operations(records: &mut BTreeMap<String, Cid>, operations: &[RepositoryCommitOperation]) {
    for op in operations {
        match op {
            RepositoryCommitOperation::Create { path, cid }
            | RepositoryCommitOperation::Update { path, cid, .. } => {
                records.insert(path.clone(), cid.clone());
            }
            RepositoryCommitOperation::Delete { path, .. } => {
                records.remove(path);
            }
        }
    }
}

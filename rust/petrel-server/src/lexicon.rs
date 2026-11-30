use std::collections::{BTreeSet, HashMap};
use std::sync::Arc;

use async_lock::Mutex;
use petrel::rt::{BoxFuture, MaybeSend, MaybeSync};
use petrel_oauth_scopes::{
    AccountPermission, AtProtoScope, BlobPermission, IdentityPermission, IncludeScope,
    LexiconPermissionSet, OAuthScopeAdmissionError, OAuthScopeAdmissionPolicy, OAuthScopeBudget,
    OAuthUnknownScopePolicy, RepoPermission, RpcPermission, ScopeSet, SpaceManageOp,
    SpaceOperation, SpacePermission, SpaceTarget,
};
use serde::{Deserialize, Serialize};

use crate::store::{OAuthCachedLexicon, OAuthLexiconCache};
use crate::support::{OAuthClock, StrictJson, SystemOAuthClock};

/// Policy governing how newly added permissions in a resolved `include:` permission set
/// are handled on token refresh.
///
/// Permission removals (shrinks) are always applied immediately on refresh regardless of
/// this policy.
#[derive(Debug, Clone, Copy, PartialEq, Eq, Default)]
pub enum IncludeRefreshGrowthPolicy {
    /// Apply newly added permissions immediately on refresh (default; matches ATProto
    /// `specs/permission/en.mdx` and the reference TypeScript OAuth provider).
    #[default]
    Apply,
    /// Keep the existing consent-time permissions active, apply shrinks immediately, and
    /// record newly added scopes as a pending upgrade on the session so the next
    /// interactive authorization can display only the incremental scopes.
    RequireReconsent,
    /// Never grant newly added permissions on refresh (apply shrinks immediately, keep
    /// remaining consent-time permissions pinned).
    Pinned,
}

/// Audit record of one `include:` permission-set Lexicon pinned at consent or refresh time.
#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
pub struct OAuthPinnedPermissionSet {
    /// Canonical `include:<nsid>[?aud=...]` scope token.
    pub scope: String,
    /// Lexicon permission-set NSID.
    pub nsid: String,
    /// Resolved Lexicon record CID, when provided by the resolver.
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub cid: Option<String>,
    /// Authority DID that published the Lexicon, when provided by the resolver.
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub source_did: Option<String>,
    /// Concrete scopes expanded from this permission set.
    pub expanded_scopes: Vec<String>,
}

/// Pending incremental permissions detected on token refresh under
/// [`IncludeRefreshGrowthPolicy::RequireReconsent`].
#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
pub struct OAuthPendingScopeUpgrade {
    /// Newly added concrete scopes requiring user re-consent.
    pub added_scopes: Vec<String>,
    /// Candidate full concrete expanded scope string if the user approves the upgrade.
    pub candidate_expanded_scope: String,
    /// Candidate pinned permission-set records (including updated Lexicon CIDs).
    pub candidate_permission_sets: Vec<OAuthPinnedPermissionSet>,
    /// Unix timestamp when the growth was detected.
    pub detected_at_secs: i64,
}

/// Structured event emitted whenever a session's expanded `include:` permissions change on refresh.
#[derive(Debug, Clone, PartialEq, Eq)]
pub struct OAuthPermissionChangeEvent {
    pub session_id: String,
    pub client_id: String,
    pub did: String,
    pub policy: IncludeRefreshGrowthPolicy,
    /// Newly added concrete scopes that were applied immediately (`Apply`).
    pub applied_added_scopes: Vec<String>,
    /// Newly added concrete scopes held for user re-consent (`RequireReconsent`) or declined (`Pinned`).
    pub pending_added_scopes: Vec<String>,
    /// Concrete scopes removed because the upstream permission set shrank.
    pub removed_scopes: Vec<String>,
    /// Previous pinned permission sets before this refresh.
    pub previous_permission_sets: Vec<OAuthPinnedPermissionSet>,
    /// Current pinned permission sets effective after this refresh.
    pub current_permission_sets: Vec<OAuthPinnedPermissionSet>,
    /// Unix timestamp when the refresh evaluated the change.
    pub changed_at_secs: i64,
}

/// Optional observer notified whenever a session's `include:` permissions change on refresh,
/// allowing connected-apps UIs to surface a "permissions updated" badge or audit feed.
pub trait OAuthPermissionChangeObserver: MaybeSend + MaybeSync {
    fn on_permission_change(&self, event: OAuthPermissionChangeEvent);
}

/// Lifecycle stage at which OAuth scope resolution is evaluated.
#[derive(Debug, Clone, Copy, PartialEq, Eq, Hash)]
pub enum OAuthScopeResolutionStage {
    Admission,
    Authorization,
    TokenResponse,
}

/// Errors produced when admitting, expanding, or budgeting requested OAuth scopes.
#[derive(Debug, Clone, PartialEq, Eq, thiserror::Error)]
pub enum OAuthScopeResolutionError {
    #[error("scope admission failed: {0}")]
    Admission(#[from] OAuthScopeAdmissionError),
    #[error("failed to resolve lexicon permission set {nsid}: {reason}")]
    ResolutionFailed { nsid: String, reason: String },
    #[error("expanded scope invalid: {0}")]
    InvalidExpandedScope(String),
}

impl OAuthScopeResolutionError {
    /// RFC 6749 error code (`"invalid_scope"` or `"invalid_request"` or `"temporarily_unavailable"`).
    pub fn oauth_error_code(&self) -> &'static str {
        match self {
            Self::Admission(err) => err.oauth_error_code(),
            Self::ResolutionFailed { .. } | Self::InvalidExpandedScope(_) => "invalid_scope",
        }
    }
}

/// Human-readable description for a scope or permission-set presented during authorization consent.
#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
pub struct OAuthScopeDescription {
    /// Scope string (`include:...`, `repo:...`, etc.).
    pub scope: String,
    /// Optional localized title.
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub title: Option<String>,
    /// Optional localized detail description.
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub detail: Option<String>,
    /// Source permission-set NSID if expanded from `include:`.
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub source_nsid: Option<String>,
}

/// Result of admitting and expanding an authorization scope request.
#[derive(Debug, Clone, PartialEq, Eq)]
pub struct OAuthExpandedScopeSet {
    /// Admitted tokens as granted to the client (preserves `include:` wire tokens).
    pub admitted: ScopeSet,
    /// Fully expanded concrete scopes after resolving `include:` permission sets (contains no `include:` tokens).
    pub expanded: ScopeSet,
    /// Localized UI descriptions for consent screens.
    pub descriptions: Vec<OAuthScopeDescription>,
    /// Pinned `include:` permission-set Lexicon metadata (including CIDs) for audit & UI.
    pub permission_sets: Vec<OAuthPinnedPermissionSet>,
}

impl OAuthExpandedScopeSet {
    /// Canonical space-joined scope string for persistence and token responses.
    pub fn wire_scope(&self) -> String {
        self.admitted.scope_string()
    }

    /// Expanded space-joined scope string used when enforcing resource permissions.
    pub fn expanded_wire_scope(&self) -> String {
        self.expanded.scope_string()
    }
}

/// A resolved AT Protocol Lexicon document, optionally carrying a `permission-set` main def.
#[derive(Debug, Clone, PartialEq)]
pub struct OAuthLexiconDocument {
    pub nsid: String,
    pub cid: Option<String>,
    pub source_did: Option<String>,
    pub raw_json: Vec<u8>,
    pub permission_set: Option<LexiconPermissionSet>,
}

#[derive(Deserialize)]
struct LexiconEnvelope {
    id: String,
    defs: LexiconDefsEnvelope,
}

#[derive(Deserialize)]
struct LexiconDefsEnvelope {
    main: Option<LexiconMainProbe>,
}

#[derive(Deserialize)]
struct LexiconMainProbe {
    #[serde(rename = "type")]
    kind: String,
}

impl OAuthLexiconDocument {
    /// Strictly decodes a Lexicon JSON schema document and extracts `defs.main` when `type == "permission-set"`.
    pub fn from_json(
        nsid: &str,
        cid: Option<String>,
        source_did: Option<String>,
        raw_json: Vec<u8>,
    ) -> Result<Self, OAuthLexiconResolverFailure> {
        StrictJson::validate(&raw_json)
            .map_err(|err| OAuthLexiconResolverFailure::Malformed(err.to_string()))?;
        let env: LexiconEnvelope = serde_json::from_slice(&raw_json)
            .map_err(|err| OAuthLexiconResolverFailure::Malformed(err.to_string()))?;
        if env.id != nsid {
            return Err(OAuthLexiconResolverFailure::VerificationFailed(format!(
                "lexicon id {} does not match requested NSID {nsid}",
                env.id
            )));
        }
        let permission_set = match env.defs.main {
            Some(main) if main.kind == "permission-set" => {
                #[derive(Deserialize)]
                struct FullEnv {
                    defs: FullDefs,
                }
                #[derive(Deserialize)]
                struct FullDefs {
                    main: LexiconPermissionSet,
                }
                let full: FullEnv = serde_json::from_slice(&raw_json)
                    .map_err(|err| OAuthLexiconResolverFailure::Malformed(err.to_string()))?;
                Some(full.defs.main)
            }
            _ => None,
        };
        Ok(Self {
            nsid: nsid.to_owned(),
            cid,
            source_did,
            raw_json,
            permission_set,
        })
    }
}

/// Resolution outcome for a single NSID lookup.
#[derive(Debug, Clone, PartialEq)]
pub enum OAuthLexiconResolution {
    Resolved(Box<OAuthLexiconDocument>),
    NotFound,
    NotPermissionSet,
}

/// Errors from lexicon schema lookup / proof verification.
#[derive(Debug, Clone, PartialEq, Eq, thiserror::Error)]
pub enum OAuthLexiconResolverFailure {
    #[error("invalid lexicon NSID: {0}")]
    InvalidNsid(String),
    #[error("lexicon resolver unavailable: {0}")]
    Unavailable(String),
    #[error("malformed lexicon document: {0}")]
    Malformed(String),
    #[error("lexicon provenance verification failed: {0}")]
    VerificationFailed(String),
}

/// Resource bounds guarding `include:` scope expansion.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub struct OAuthLexiconResolutionBudget {
    pub max_includes: usize,
    pub raw_budget: OAuthScopeBudget,
    pub expanded_budget: OAuthScopeBudget,
}

impl Default for OAuthLexiconResolutionBudget {
    fn default() -> Self {
        Self {
            max_includes: 16,
            raw_budget: OAuthScopeBudget::RAW_INPUT,
            expanded_budget: OAuthScopeBudget::EXPANDED_GRANT,
        }
    }
}

/// Async resolver for Lexicon `permission-set` documents (concrete repo-proof impl lives outside `petrel-server` until stacked with `petrel-lexicon`).
pub trait OAuthLexiconResolving: MaybeSend + MaybeSync {
    fn resolve(
        &self,
        nsid: &str,
    ) -> BoxFuture<'_, Result<OAuthLexiconResolution, OAuthLexiconResolverFailure>>;
}

/// Trait decoupling OAuth authorization/token issuance from concrete `petrel-lexicon` resolution.
pub trait OAuthLexiconScopeResolution: MaybeSend + MaybeSync {
    fn resolve_scopes<'a>(
        &'a self,
        requested: &'a ScopeSet,
        declared: &'a ScopeSet,
        unknown: OAuthUnknownScopePolicy,
        stage: OAuthScopeResolutionStage,
        languages: &'a [&'a str],
    ) -> BoxFuture<'a, Result<OAuthExpandedScopeSet, OAuthScopeResolutionError>>;
}

/// Deterministic in-memory lexicon resolver for tests and static permission-set registries.
#[derive(Debug, Default)]
pub struct StaticOAuthLexiconResolver {
    docs: Mutex<HashMap<String, OAuthLexiconResolution>>,
}

impl StaticOAuthLexiconResolver {
    /// Creates an empty static resolver.
    pub fn new() -> Self {
        Self::default()
    }

    /// Registers a resolved lexicon document.
    pub async fn register(&self, doc: OAuthLexiconDocument) {
        self.docs.lock().await.insert(
            doc.nsid.clone(),
            OAuthLexiconResolution::Resolved(Box::new(doc)),
        );
    }

    /// Registers a non-permission-set outcome for `nsid`.
    pub async fn register_outcome(&self, nsid: impl Into<String>, outcome: OAuthLexiconResolution) {
        self.docs.lock().await.insert(nsid.into(), outcome);
    }
}

impl OAuthLexiconResolving for StaticOAuthLexiconResolver {
    fn resolve(
        &self,
        nsid: &str,
    ) -> BoxFuture<'_, Result<OAuthLexiconResolution, OAuthLexiconResolverFailure>> {
        let key = nsid.to_owned();
        Box::pin(async move {
            Ok(self
                .docs
                .lock()
                .await
                .get(&key)
                .cloned()
                .unwrap_or(OAuthLexiconResolution::NotFound))
        })
    }
}

/// Caching wrapper around any [`OAuthLexiconResolving`] backend with TTL + stale-while-revalidate,
/// outage backoff, and short negative caching.
pub struct CachingOAuthLexiconResolver {
    inner: Arc<dyn OAuthLexiconResolving>,
    cache: Arc<dyn OAuthLexiconCache>,
    clock: Arc<dyn OAuthClock>,
    ttl_secs: i64,
    stale_ttl_secs: i64,
    negative_ttl_secs: i64,
    failure_backoff_secs: i64,
    max_backoff_entries: usize,
    negative_until: Mutex<HashMap<String, i64>>,
    outage_retry_after: Mutex<HashMap<String, i64>>,
}

impl std::fmt::Debug for CachingOAuthLexiconResolver {
    fn fmt(&self, f: &mut std::fmt::Formatter<'_>) -> std::fmt::Result {
        f.debug_struct("CachingOAuthLexiconResolver")
            .field("ttl_secs", &self.ttl_secs)
            .finish_non_exhaustive()
    }
}

impl CachingOAuthLexiconResolver {
    /// Default capacity ceiling for the in-memory negative-cache and outage-backoff maps.
    pub const DEFAULT_MAX_BACKOFF_ENTRIES: usize = 4096;

    /// Wraps `inner` with `cache` using default 15-minute fresh / 24-hour stale / 5-minute negative
    /// & outage backoff windows.
    pub fn new(inner: Arc<dyn OAuthLexiconResolving>, cache: Arc<dyn OAuthLexiconCache>) -> Self {
        Self {
            inner,
            cache,
            clock: Arc::new(SystemOAuthClock),
            ttl_secs: 900,
            stale_ttl_secs: 86_400,
            negative_ttl_secs: 300,
            failure_backoff_secs: 300,
            max_backoff_entries: Self::DEFAULT_MAX_BACKOFF_ENTRIES,
            negative_until: Mutex::new(HashMap::new()),
            outage_retry_after: Mutex::new(HashMap::new()),
        }
    }

    /// Overrides the clock source.
    #[must_use]
    pub fn with_clock(mut self, clock: Arc<dyn OAuthClock>) -> Self {
        self.clock = clock;
        self
    }

    /// Overrides fresh and stale TTLs in seconds.
    #[must_use]
    pub fn with_ttls(mut self, ttl_secs: i64, stale_ttl_secs: i64) -> Self {
        self.ttl_secs = ttl_secs;
        self.stale_ttl_secs = stale_ttl_secs;
        self
    }

    /// Overrides negative-cache and outage retry backoff windows in seconds.
    #[must_use]
    pub fn with_backoffs(mut self, negative_ttl_secs: i64, failure_backoff_secs: i64) -> Self {
        self.negative_ttl_secs = negative_ttl_secs;
        self.failure_backoff_secs = failure_backoff_secs;
        self
    }

    /// Overrides the maximum entries retained in negative-cache and outage-backoff tracking maps.
    #[must_use]
    pub fn with_max_backoff_entries(mut self, max_entries: usize) -> Self {
        self.max_backoff_entries = max_entries.max(1);
        self
    }

    /// Returns current `(negative_cache_entries, outage_backoff_entries)` counts after pruning expired entries.
    pub async fn backoff_tracking_counts(&self) -> (usize, usize) {
        let now = self.clock.now_secs();
        let mut neg = self.negative_until.lock().await;
        neg.retain(|_, until| now < *until);
        let mut outage = self.outage_retry_after.lock().await;
        outage.retain(|_, until| now < *until);
        (neg.len(), outage.len())
    }

    fn insert_bounded_deadline(
        map: &mut HashMap<String, i64>,
        key: String,
        until: i64,
        now: i64,
        max_entries: usize,
    ) {
        map.retain(|_, existing| now < *existing);
        let cap = max_entries.max(1);
        if map.len() >= cap
            && !map.contains_key(&key)
            && let Some(oldest) = map
                .iter()
                .min_by_key(|(_, existing)| *existing)
                .map(|(k, _)| k.clone())
        {
            map.remove(&oldest);
        }
        map.insert(key, until);
    }

    fn decode_cached(
        nsid: &str,
        entry: &OAuthCachedLexicon,
    ) -> Result<OAuthLexiconResolution, OAuthLexiconResolverFailure> {
        let doc = OAuthLexiconDocument::from_json(
            nsid,
            entry.cid.clone(),
            entry.source_did.clone(),
            entry.raw_json.clone(),
        )?;
        Ok(if doc.permission_set.is_some() {
            OAuthLexiconResolution::Resolved(Box::new(doc))
        } else {
            OAuthLexiconResolution::NotPermissionSet
        })
    }
}

impl OAuthLexiconResolving for CachingOAuthLexiconResolver {
    fn resolve(
        &self,
        nsid: &str,
    ) -> BoxFuture<'_, Result<OAuthLexiconResolution, OAuthLexiconResolverFailure>> {
        let key = nsid.to_owned();
        Box::pin(async move {
            let now = self.clock.now_secs();
            let cached = self
                .cache
                .get_cached_lexicon(&key)
                .await
                .map_err(|err| OAuthLexiconResolverFailure::Unavailable(err.to_string()))?;
            if let Some(ref entry) = cached {
                if now < entry.expires_at_secs {
                    return Self::decode_cached(&key, entry);
                }
                if now < entry.stale_until_secs {
                    let mut outage = self.outage_retry_after.lock().await;
                    outage.retain(|_, until| now < *until);
                    if outage.get(&key).is_some_and(|until| now < *until) {
                        return Self::decode_cached(&key, entry);
                    }
                }
            }

            {
                let mut neg = self.negative_until.lock().await;
                neg.retain(|_, until| now < *until);
                if neg.get(&key).is_some_and(|until| now < *until) {
                    return Ok(OAuthLexiconResolution::NotFound);
                }
            }

            match self.inner.resolve(&key).await {
                Ok(OAuthLexiconResolution::Resolved(doc)) => {
                    self.negative_until.lock().await.remove(&key);
                    self.outage_retry_after.lock().await.remove(&key);
                    let entry = OAuthCachedLexicon {
                        nsid: key.clone(),
                        source_did: doc.source_did.clone(),
                        raw_json: doc.raw_json.clone(),
                        cid: doc.cid.clone(),
                        fetched_at_secs: now,
                        expires_at_secs: now + self.ttl_secs,
                        stale_until_secs: now + self.stale_ttl_secs,
                    };
                    let _ = self.cache.put_cached_lexicon(entry).await;
                    Ok(OAuthLexiconResolution::Resolved(doc))
                }
                Ok(other) => {
                    let mut neg = self.negative_until.lock().await;
                    Self::insert_bounded_deadline(
                        &mut neg,
                        key,
                        now + self.negative_ttl_secs,
                        now,
                        self.max_backoff_entries,
                    );
                    Ok(other)
                }
                Err(err) => {
                    if let Some(ref entry) = cached
                        && now < entry.stale_until_secs
                    {
                        let mut outage = self.outage_retry_after.lock().await;
                        Self::insert_bounded_deadline(
                            &mut outage,
                            key.clone(),
                            now + self.failure_backoff_secs,
                            now,
                            self.max_backoff_entries,
                        );
                        return Self::decode_cached(&key, entry);
                    }
                    // SV-07: Never negative-cache transient errors or turn Err into Ok(NotFound).
                    Err(err)
                }
            }
        })
    }
}

/// Default [`OAuthLexiconScopeResolution`] backed by an [`OAuthLexiconResolving`] schema resolver.
pub struct PetrelOAuthScopeResolver {
    lexicons: Arc<dyn OAuthLexiconResolving>,
    budget: OAuthLexiconResolutionBudget,
}

impl std::fmt::Debug for PetrelOAuthScopeResolver {
    fn fmt(&self, f: &mut std::fmt::Formatter<'_>) -> std::fmt::Result {
        f.debug_struct("PetrelOAuthScopeResolver")
            .field("budget", &self.budget)
            .finish_non_exhaustive()
    }
}

impl PetrelOAuthScopeResolver {
    /// Creates a scope resolver backed by `lexicons`.
    pub fn new(lexicons: Arc<dyn OAuthLexiconResolving>) -> Self {
        Self {
            lexicons,
            budget: OAuthLexiconResolutionBudget::default(),
        }
    }

    /// Overrides resolution budgets.
    #[must_use]
    pub fn with_budget(mut self, budget: OAuthLexiconResolutionBudget) -> Self {
        self.budget = budget;
        self
    }

    fn expand_include(
        include: &IncludeScope,
        set: &LexiconPermissionSet,
    ) -> Result<Vec<String>, OAuthScopeResolutionError> {
        include
            .expand_to_scope_strings(set)
            .map_err(|err| OAuthScopeResolutionError::InvalidExpandedScope(err.to_string()))
    }
}

impl OAuthLexiconScopeResolution for PetrelOAuthScopeResolver {
    fn resolve_scopes<'a>(
        &'a self,
        requested: &'a ScopeSet,
        declared: &'a ScopeSet,
        unknown: OAuthUnknownScopePolicy,
        _stage: OAuthScopeResolutionStage,
        languages: &'a [&'a str],
    ) -> BoxFuture<'a, Result<OAuthExpandedScopeSet, OAuthScopeResolutionError>> {
        Box::pin(async move {
            let admitted = OAuthScopeAdmissionPolicy::admit(requested, declared, unknown)?;
            let mut expanded_raw: BTreeSet<String> = BTreeSet::new();
            let mut descriptions = Vec::new();
            let mut permission_sets = Vec::new();
            let mut include_count = 0usize;

            for scope in admitted.scopes() {
                if let AtProtoScope::Include(include) = scope {
                    include_count += 1;
                    if include_count > self.budget.max_includes {
                        return Err(OAuthScopeResolutionError::Admission(
                            OAuthScopeAdmissionError::ExpandedGrantTooManyScopes {
                                count: include_count,
                                limit: self.budget.max_includes,
                            },
                        ));
                    }
                    let Some(nsid) = include.parameters().single("nsid") else {
                        return Err(OAuthScopeResolutionError::InvalidExpandedScope(
                            "include scope missing nsid".into(),
                        ));
                    };
                    match self.lexicons.resolve(nsid).await {
                        Ok(OAuthLexiconResolution::Resolved(doc)) => {
                            let Some(set) = doc.permission_set.as_ref() else {
                                return Err(OAuthScopeResolutionError::ResolutionFailed {
                                    nsid: nsid.to_owned(),
                                    reason: "lexicon is not a permission-set".into(),
                                });
                            };
                            let wire_str = include
                                .wire_scope_string()
                                .unwrap_or_else(|_| format!("include:{nsid}"));
                            descriptions.push(OAuthScopeDescription {
                                scope: wire_str.clone(),
                                title: set.localized_title(languages).map(str::to_owned),
                                detail: set.localized_detail(languages).map(str::to_owned),
                                source_nsid: Some(nsid.to_owned()),
                            });
                            let mut set_expanded = Self::expand_include(include, set)?;
                            set_expanded.sort();
                            set_expanded.dedup();
                            for expanded in &set_expanded {
                                expanded_raw.insert(expanded.clone());
                            }
                            permission_sets.push(OAuthPinnedPermissionSet {
                                scope: wire_str,
                                nsid: nsid.to_owned(),
                                cid: doc.cid.clone(),
                                source_did: doc.source_did.clone(),
                                expanded_scopes: set_expanded,
                            });
                        }
                        Ok(OAuthLexiconResolution::NotFound) => {
                            return Err(OAuthScopeResolutionError::ResolutionFailed {
                                nsid: nsid.to_owned(),
                                reason: "permission set not found".into(),
                            });
                        }
                        Ok(OAuthLexiconResolution::NotPermissionSet) => {
                            return Err(OAuthScopeResolutionError::ResolutionFailed {
                                nsid: nsid.to_owned(),
                                reason: "lexicon is not a permission-set".into(),
                            });
                        }
                        Err(err) => {
                            return Err(OAuthScopeResolutionError::ResolutionFailed {
                                nsid: nsid.to_owned(),
                                reason: err.to_string(),
                            });
                        }
                    }
                } else if let Ok(wire) = scope.wire_scope_string() {
                    expanded_raw.insert(wire.clone());
                    descriptions.push(OAuthScopeDescription {
                        scope: wire,
                        title: None,
                        detail: None,
                        source_nsid: None,
                    });
                }
            }
            for rejected in admitted.rejected().keys() {
                expanded_raw.insert(rejected.clone());
            }

            let expanded = ScopeSet::from_raw_scopes(expanded_raw);
            OAuthScopeAdmissionPolicy::enforce_expanded_grant_budget(
                &expanded,
                self.budget.expanded_budget,
            )?;

            Ok(OAuthExpandedScopeSet {
                admitted,
                expanded,
                descriptions,
                permission_sets,
            })
        })
    }
}

/// Result of reconciling a session's consent-time expanded scopes against freshly resolved
/// `include:` permission sets on token refresh.
#[derive(Debug, Clone, PartialEq, Eq)]
pub(crate) struct IncludeRefreshReconciliation {
    pub effective_expanded: ScopeSet,
    pub applied_added_scopes: Vec<String>,
    pub pending_added_scopes: Vec<String>,
    pub removed_scopes: Vec<String>,
    pub pending_upgrade: Option<OAuthPendingScopeUpgrade>,
}

#[allow(clippy::too_many_lines)]
fn decompose_atomic_scopes(set: &ScopeSet) -> BTreeSet<String> {
    let mut atoms = BTreeSet::new();
    for scope in set.scopes() {
        match scope {
            AtProtoScope::Include(_) => {}
            AtProtoScope::Repo(p) => {
                let params = p.parameters();
                for collection in params.multiple("collection") {
                    for action in params.multiple("action") {
                        if let Ok(wire) = RepoPermission::scope_needed(collection, action) {
                            atoms.insert(wire);
                        }
                    }
                }
            }
            AtProtoScope::Rpc(p) => {
                let params = p.parameters();
                let aud = params.single("aud").unwrap_or("*");
                for lxm in params.multiple("lxm") {
                    if let Ok(wire) = RpcPermission::scope_needed(lxm, aud) {
                        atoms.insert(wire);
                    }
                }
            }
            AtProtoScope::Blob(p) => {
                for accept in p.parameters().multiple("accept") {
                    if let Ok(wire) = BlobPermission::scope_needed(accept) {
                        atoms.insert(wire);
                    }
                }
            }
            AtProtoScope::Account(p) => {
                let params = p.parameters();
                let attr = params.single("attr").unwrap_or("");
                for action in params.multiple("action") {
                    if let Ok(wire) = AccountPermission::scope_needed(attr, action) {
                        atoms.insert(wire);
                    }
                }
            }
            AtProtoScope::Space(p) => {
                let target = SpaceTarget::new(p.space_type(), p.authority(), p.skey());
                let mut emitted = false;
                let has_read_or_read_self = p
                    .actions()
                    .iter()
                    .any(|act| act == "read" || act == "read_self");
                let collections = p.collections();
                let first_write_action = p
                    .actions()
                    .iter()
                    .find(|act| matches!(act.as_str(), "create" | "update" | "delete"));
                for verb in p.manage() {
                    if let Some(op) = SpaceManageOp::parse(verb) {
                        let wire_res = if has_read_or_read_self {
                            SpacePermission::scope_needed(target, SpaceOperation::Manage(op))
                        } else if let Some(write_action) = first_write_action {
                            let col = collections.first().map(String::as_str);
                            SpacePermission::new(
                                target.space_type,
                                Some(target.authority),
                                Some(target.skey),
                                col.as_slice(),
                                &[write_action.as_str()],
                                &[verb.as_str()],
                            )
                            .and_then(|perm| perm.wire_scope_string())
                        } else {
                            scope.wire_scope_string()
                        };
                        if let Ok(wire) = wire_res {
                            atoms.insert(wire);
                            emitted = true;
                        }
                    }
                }
                for action in p.actions() {
                    match action.as_str() {
                        "read" => {
                            if let Ok(wire) =
                                SpacePermission::scope_needed(target, SpaceOperation::Read)
                            {
                                atoms.insert(wire);
                                emitted = true;
                            }
                        }
                        "read_self" => {
                            if let Ok(wire) =
                                SpacePermission::scope_needed(target, SpaceOperation::ReadSelf)
                            {
                                atoms.insert(wire);
                                emitted = true;
                            }
                        }
                        "create" | "update" | "delete" if !collections.is_empty() => {
                            for collection in collections {
                                let op = match action.as_str() {
                                    "create" => SpaceOperation::Create { collection },
                                    "update" => SpaceOperation::Update { collection },
                                    _ => SpaceOperation::Delete { collection },
                                };
                                if let Ok(wire) = SpacePermission::scope_needed(target, op) {
                                    atoms.insert(wire);
                                    emitted = true;
                                }
                            }
                        }
                        _ => {
                            if let Ok(wire) = scope.wire_scope_string() {
                                atoms.insert(wire);
                                emitted = true;
                            }
                        }
                    }
                }
                if !emitted && let Ok(wire) = scope.wire_scope_string() {
                    atoms.insert(wire);
                }
            }
            _ => {
                if let Ok(wire) = scope.wire_scope_string() {
                    atoms.insert(wire);
                }
            }
        }
    }
    for rejected in set.rejected().keys() {
        atoms.insert(rejected.clone());
    }
    atoms
}

fn scope_set_covers_token(set: &ScopeSet, token: &str) -> bool {
    match AtProtoScope::parse(token) {
        Ok(parsed) => set.covers_scope(&parsed),
        Err(_) => set.raw_scopes().contains(token),
    }
}

fn intersect_wildcard<'a>(a: &'a str, b: &'a str) -> Option<&'a str> {
    if a == "*" {
        Some(b)
    } else if b == "*" || a == b {
        Some(a)
    } else {
        None
    }
}

fn blob_accept_covers(grant: &str, need: &str) -> bool {
    if grant == "*/*" || grant.eq_ignore_ascii_case(need) {
        return true;
    }
    if let Some(grant_kind) = grant.strip_suffix("/*")
        && let Some((need_kind, _)) = need.split_once('/')
    {
        return grant_kind.eq_ignore_ascii_case(need_kind);
    }
    false
}

fn intersect_blob_accept<'a>(a: &'a str, b: &'a str) -> Option<&'a str> {
    if blob_accept_covers(a, b) {
        Some(b)
    } else if blob_accept_covers(b, a) {
        Some(a)
    } else {
        None
    }
}

fn space_write_operation<'a>(action: &str, collection: &'a str) -> Option<SpaceOperation<'a>> {
    match action {
        "create" => Some(SpaceOperation::Create { collection }),
        "update" => Some(SpaceOperation::Update { collection }),
        "delete" => Some(SpaceOperation::Delete { collection }),
        _ => None,
    }
}

fn find_shared_space_write_carrier<'a>(
    target: SpaceTarget<'_>,
    a: &'a SpacePermission,
    b: &'a SpacePermission,
    old_set: &ScopeSet,
    new_set: &ScopeSet,
) -> Option<(&'static str, Option<&'a str>)> {
    for action in ["create", "update", "delete"] {
        for col in a.collections().iter().chain(b.collections()) {
            if let Some(op) = space_write_operation(action, col)
                && old_set.allows_space(target, op)
                && new_set.allows_space(target, op)
            {
                return Some((action, Some(col.as_str())));
            }
        }
    }
    None
}

#[allow(clippy::too_many_lines)]
fn intersect_space_permissions(
    a: &SpacePermission,
    b: &SpacePermission,
    old_set: &ScopeSet,
    new_set: &ScopeSet,
    out: &mut BTreeSet<String>,
) {
    let (Some(space_type), Some(authority), Some(skey)) = (
        intersect_wildcard(a.space_type(), b.space_type()),
        intersect_wildcard(a.authority(), b.authority()),
        intersect_wildcard(a.skey(), b.skey()),
    ) else {
        return;
    };
    let target = SpaceTarget::new(space_type, authority, skey);
    if !target.is_valid() {
        return;
    }

    let a_read = a.actions().iter().any(|act| act == "read");
    let b_read = b.actions().iter().any(|act| act == "read");
    let a_read_self = a_read || a.actions().iter().any(|act| act == "read_self");
    let b_read_self = b_read || b.actions().iter().any(|act| act == "read_self");
    if a_read && b_read {
        if let Ok(wire) = SpacePermission::scope_needed(target, SpaceOperation::Read) {
            out.insert(wire);
        }
    } else if a_read_self
        && b_read_self
        && let Ok(wire) = SpacePermission::scope_needed(target, SpaceOperation::ReadSelf)
    {
        out.insert(wire);
    }

    let mut shared_write_carrier: Option<(&str, Option<&str>)> = None;
    for action in ["create", "update", "delete"] {
        let a_has = a.actions().iter().any(|act| act == action);
        let b_has = b.actions().iter().any(|act| act == action);
        if !(a_has && b_has) {
            continue;
        }
        let a_cols = a.collections();
        let b_cols = b.collections();
        if !a_cols.is_empty() && !b_cols.is_empty() {
            for ca in a_cols {
                for cb in b_cols {
                    if let Some(col) = intersect_wildcard(ca, cb)
                        && let Some(op) = space_write_operation(action, col)
                        && let Ok(wire) = SpacePermission::scope_needed(target, op)
                    {
                        if shared_write_carrier.is_none() {
                            shared_write_carrier = Some((action, Some(col)));
                        }
                        out.insert(wire);
                    }
                }
            }
        } else {
            let bare_covered_by_both =
                (!a.has_collections() && !b.has_collections() && a.space_type() == b.space_type())
                    || (!a.has_collections()
                        && target.space_type == a.space_type()
                        && b_cols.iter().any(|c| c == "*"))
                    || (!b.has_collections()
                        && target.space_type == b.space_type()
                        && a_cols.iter().any(|c| c == "*"));
            if bare_covered_by_both
                && let Ok(perm) = SpacePermission::new(
                    target.space_type,
                    Some(target.authority),
                    Some(target.skey),
                    &[],
                    &[action],
                    &[],
                )
                && let Ok(wire) = perm.wire_scope_string()
            {
                if shared_write_carrier.is_none() {
                    shared_write_carrier = Some((action, None));
                }
                out.insert(wire);
            }
        }
    }

    let sets_allow_read_self = old_set.allows_space(target, SpaceOperation::ReadSelf)
        && new_set.allows_space(target, SpaceOperation::ReadSelf);
    for verb in a.manage() {
        if !b.manage().iter().any(|other| other == verb) {
            continue;
        }
        let Some(op) = SpaceManageOp::parse(verb) else {
            continue;
        };
        if sets_allow_read_self {
            if let Ok(wire) = SpacePermission::scope_needed(target, SpaceOperation::Manage(op)) {
                out.insert(wire);
            }
        } else if let Some((write_action, write_col)) = shared_write_carrier
            .or_else(|| find_shared_space_write_carrier(target, a, b, old_set, new_set))
            && let Ok(perm) = SpacePermission::new(
                target.space_type,
                Some(target.authority),
                Some(target.skey),
                write_col.as_slice(),
                &[write_action],
                &[verb.as_str()],
            )
            && let Ok(wire) = perm.wire_scope_string()
        {
            out.insert(wire);
        }
    }
}

#[allow(clippy::too_many_lines)]
fn intersect_scope_pair(
    a: &AtProtoScope,
    b: &AtProtoScope,
    old_set: &ScopeSet,
    new_set: &ScopeSet,
    out: &mut BTreeSet<String>,
) {
    match (a, b) {
        (AtProtoScope::Space(sa), AtProtoScope::Space(sb)) => {
            intersect_space_permissions(sa, sb, old_set, new_set, out);
        }
        (AtProtoScope::Rpc(ra), AtProtoScope::Rpc(rb)) => {
            let aud_a = ra.parameters().single("aud").unwrap_or("*");
            let aud_b = rb.parameters().single("aud").unwrap_or("*");
            let Some(aud) = intersect_wildcard(aud_a, aud_b) else {
                return;
            };
            for la in ra.parameters().multiple("lxm") {
                for lb in rb.parameters().multiple("lxm") {
                    if let Some(lxm) = intersect_wildcard(la, lb)
                        && !(lxm == "*" && aud == "*")
                        && let Ok(wire) = RpcPermission::scope_needed(lxm, aud)
                    {
                        out.insert(wire);
                    }
                }
            }
        }
        (AtProtoScope::Repo(ra), AtProtoScope::Repo(rb)) => {
            for act in ra.parameters().multiple("action") {
                if !rb.parameters().multiple("action").iter().any(|x| x == act) {
                    continue;
                }
                for ca in ra.parameters().multiple("collection") {
                    for cb in rb.parameters().multiple("collection") {
                        if let Some(col) = intersect_wildcard(ca, cb)
                            && let Ok(wire) = RepoPermission::scope_needed(col, act)
                        {
                            out.insert(wire);
                        }
                    }
                }
            }
        }
        (AtProtoScope::Blob(ba), AtProtoScope::Blob(bb)) => {
            for aa in ba.parameters().multiple("accept") {
                for ab in bb.parameters().multiple("accept") {
                    if let Some(accept) = intersect_blob_accept(aa, ab)
                        && let Ok(wire) = BlobPermission::scope_needed(accept)
                    {
                        out.insert(wire);
                    }
                }
            }
        }
        (AtProtoScope::Account(aa), AtProtoScope::Account(ab)) => {
            let attr_a = aa.parameters().single("attr").unwrap_or("");
            let attr_b = ab.parameters().single("attr").unwrap_or("");
            if attr_a.is_empty() || attr_a != attr_b {
                return;
            }
            let a_manage = aa
                .parameters()
                .multiple("action")
                .iter()
                .any(|x| x == "manage");
            let b_manage = ab
                .parameters()
                .multiple("action")
                .iter()
                .any(|x| x == "manage");
            let a_read = a_manage
                || aa
                    .parameters()
                    .multiple("action")
                    .iter()
                    .any(|x| x == "read");
            let b_read = b_manage
                || ab
                    .parameters()
                    .multiple("action")
                    .iter()
                    .any(|x| x == "read");
            if a_manage && b_manage {
                if let Ok(wire) = AccountPermission::scope_needed(attr_a, "manage") {
                    out.insert(wire);
                }
            } else if a_read
                && b_read
                && let Ok(wire) = AccountPermission::scope_needed(attr_a, "read")
            {
                out.insert(wire);
            }
        }
        (AtProtoScope::TransitionEmail, AtProtoScope::Account(acc))
        | (AtProtoScope::Account(acc), AtProtoScope::TransitionEmail) => {
            if acc.parameters().single("attr") == Some("email")
                && acc
                    .parameters()
                    .multiple("action")
                    .iter()
                    .any(|x| x == "read" || x == "manage")
                && let Ok(wire) = AccountPermission::scope_needed("email", "read")
            {
                out.insert(wire);
            }
        }
        (AtProtoScope::Identity(ia), AtProtoScope::Identity(ib)) => {
            let attr_a = ia.parameters().single("attr").unwrap_or("");
            let attr_b = ib.parameters().single("attr").unwrap_or("");
            if !attr_a.is_empty()
                && !attr_b.is_empty()
                && let Some(attr) = intersect_wildcard(attr_a, attr_b)
                && let Ok(wire) = IdentityPermission::scope_needed(attr)
            {
                out.insert(wire);
            }
        }
        _ => {}
    }
}

pub(crate) fn intersect_scope_sets(old_set: &ScopeSet, new_set: &ScopeSet) -> BTreeSet<String> {
    let old_atoms = decompose_atomic_scopes(old_set);
    let new_atoms = decompose_atomic_scopes(new_set);
    let mut intersection = BTreeSet::new();
    for atom in &old_atoms {
        if scope_set_covers_token(new_set, atom) {
            intersection.insert(atom.clone());
        }
    }
    for atom in &new_atoms {
        if scope_set_covers_token(old_set, atom) {
            intersection.insert(atom.clone());
        }
    }
    let mut dimensional = BTreeSet::new();
    for old_scope in old_set.scopes() {
        for new_scope in new_set.scopes() {
            intersect_scope_pair(old_scope, new_scope, old_set, new_set, &mut dimensional);
        }
    }
    for candidate in dimensional {
        if scope_set_covers_token(old_set, &candidate)
            && scope_set_covers_token(new_set, &candidate)
        {
            intersection.insert(candidate);
        }
    }
    intersection
}

pub(crate) fn reconcile_refreshed_include_scopes(
    old_expanded: &ScopeSet,
    new_expanded: &ScopeSet,
    new_permission_sets: &[OAuthPinnedPermissionSet],
    policy: IncludeRefreshGrowthPolicy,
    now_secs: i64,
) -> IncludeRefreshReconciliation {
    let old_atoms = decompose_atomic_scopes(old_expanded);
    let new_atoms = decompose_atomic_scopes(new_expanded);

    let removed_scopes: Vec<String> = old_atoms
        .iter()
        .filter(|atom| !scope_set_covers_token(new_expanded, atom))
        .cloned()
        .collect();
    let added_scopes: Vec<String> = new_atoms
        .iter()
        .filter(|atom| !scope_set_covers_token(old_expanded, atom))
        .cloned()
        .collect();

    // Intersection of old and new concrete grants: applies all shrinks (including wildcard
    // narrowing) while refusing all growth (including wildcard widening).
    let intersection = intersect_scope_sets(old_expanded, new_expanded);

    match policy {
        IncludeRefreshGrowthPolicy::Apply => IncludeRefreshReconciliation {
            effective_expanded: new_expanded.clone(),
            applied_added_scopes: added_scopes,
            pending_added_scopes: Vec::new(),
            removed_scopes,
            pending_upgrade: None,
        },
        IncludeRefreshGrowthPolicy::RequireReconsent => {
            let pending_upgrade = if added_scopes.is_empty() {
                None
            } else {
                Some(OAuthPendingScopeUpgrade {
                    added_scopes: added_scopes.clone(),
                    candidate_expanded_scope: new_expanded.scope_string(),
                    candidate_permission_sets: new_permission_sets.to_vec(),
                    detected_at_secs: now_secs,
                })
            };
            IncludeRefreshReconciliation {
                effective_expanded: ScopeSet::from_raw_scopes(intersection),
                applied_added_scopes: Vec::new(),
                pending_added_scopes: added_scopes,
                removed_scopes,
                pending_upgrade,
            }
        }
        IncludeRefreshGrowthPolicy::Pinned => IncludeRefreshReconciliation {
            effective_expanded: ScopeSet::from_raw_scopes(intersection),
            applied_added_scopes: Vec::new(),
            pending_added_scopes: added_scopes,
            removed_scopes,
            pending_upgrade: None,
        },
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[cfg_attr(target_arch = "wasm32", wasm_bindgen_test::wasm_bindgen_test)]
    #[test]
    fn intersect_scope_sets_preserves_partially_overlapping_space_wildcards() {
        let authority = "did:plc:z72i7hdynmk6r22z27h6tvur";
        let other_authority = "did:plc:ewvi7nxzyoun6zhxrhs64oiz";
        let old = ScopeSet::from_scope_string(
            "atproto space:app.example.room?authority=*&skey=room1&action=read",
        );
        let new = ScopeSet::from_scope_string(&format!(
            "atproto space:app.example.room?authority={authority}&skey=*&action=read"
        ));

        let inter = ScopeSet::from_raw_scopes(intersect_scope_sets(&old, &new));
        assert!(inter.includes_atproto());
        assert!(inter.allows_space(
            SpaceTarget::new("app.example.room", authority, "room1"),
            SpaceOperation::Read
        ));
        assert!(!inter.allows_space(
            SpaceTarget::new("app.example.room", other_authority, "room1"),
            SpaceOperation::Read
        ));
        assert!(!inter.allows_space(
            SpaceTarget::new("app.example.room", authority, "room2"),
            SpaceOperation::Read
        ));
        assert!(old.covers(&inter));
        assert!(new.covers(&inter));
    }

    #[cfg_attr(target_arch = "wasm32", wasm_bindgen_test::wasm_bindgen_test)]
    #[test]
    fn intersect_scope_sets_handles_space_write_read_self_and_manage_without_escalation() {
        let authority = "did:plc:z72i7hdynmk6r22z27h6tvur";

        // Cross-dimensional wildcard narrowing across spaceType, authority, skey, collection,
        // and read -> read_self narrowing.
        let old = ScopeSet::from_scope_string(
            "space:*?authority=*&skey=room1&collection=*&action=read&action=create",
        );
        let new = ScopeSet::from_scope_string(&format!(
            "space:app.example.room?authority={authority}&skey=*&collection=app.example.msg&action=read_self&action=create"
        ));
        let inter = ScopeSet::from_raw_scopes(intersect_scope_sets(&old, &new));
        let target = SpaceTarget::new("app.example.room", authority, "room1");
        assert!(inter.allows_space(target, SpaceOperation::ReadSelf));
        assert!(!inter.allows_space(target, SpaceOperation::Read));
        assert!(inter.allows_space(
            target,
            SpaceOperation::Create {
                collection: "app.example.msg"
            }
        ));
        assert!(!inter.allows_space(
            target,
            SpaceOperation::Create {
                collection: "app.example.other"
            }
        ));
        assert!(old.covers(&inter));
        assert!(new.covers(&inter));

        // Manage without read/read_self must keep manage using a shared write carrier and NEVER
        // escalate to read_self.
        let old_manage = ScopeSet::from_scope_string(
            "space:app.example.room?authority=*&skey=room1&collection=app.example.msg&action=create&manage=update",
        );
        let new_manage = ScopeSet::from_scope_string(&format!(
            "space:app.example.room?authority={authority}&skey=*&collection=*&action=create&manage=update"
        ));
        let inter_manage =
            ScopeSet::from_raw_scopes(intersect_scope_sets(&old_manage, &new_manage));
        assert!(inter_manage.allows_space(target, SpaceOperation::Manage(SpaceManageOp::Update)));
        assert!(inter_manage.allows_space(
            target,
            SpaceOperation::Create {
                collection: "app.example.msg"
            }
        ));
        assert!(!inter_manage.allows_space(target, SpaceOperation::ReadSelf));
        assert!(old_manage.covers(&inter_manage));
        assert!(new_manage.covers(&inter_manage));

        // Disjoint authority (`self` vs concrete DID) yields no space access.
        let self_space = ScopeSet::from_scope_string(
            "space:app.example.room?authority=self&skey=room1&action=read",
        );
        let inter_disjoint = ScopeSet::from_raw_scopes(intersect_scope_sets(&self_space, &new));
        assert!(inter_disjoint.raw_scopes().is_empty());
    }

    #[cfg_attr(target_arch = "wasm32", wasm_bindgen_test::wasm_bindgen_test)]
    #[test]
    fn intersect_scope_sets_preserves_cross_dimensional_rpc_and_other_families() {
        let aud = "did:web:api.bsky.app#bsky_appview";
        let old_rpc = ScopeSet::from_scope_string(&format!("rpc:*?aud={aud}"));
        let new_rpc = ScopeSet::from_scope_string("rpc:app.bsky.feed.getTimeline?aud=*");
        let inter_rpc = ScopeSet::from_raw_scopes(intersect_scope_sets(&old_rpc, &new_rpc));
        assert!(inter_rpc.allows_rpc("app.bsky.feed.getTimeline", aud));
        assert!(!inter_rpc.allows_rpc("app.bsky.feed.getAuthorFeed", aud));
        assert!(!inter_rpc.allows_rpc("app.bsky.feed.getTimeline", "did:web:other.example#svc"));
        assert!(old_rpc.covers(&inter_rpc));
        assert!(new_rpc.covers(&inter_rpc));

        // Repo, Blob, Account, TransitionEmail, and Identity intersections.
        let old = ScopeSet::from_scope_string(
            "repo:*?action=create blob:image/* transition:email identity:*",
        );
        let new = ScopeSet::from_scope_string(
            "repo:app.example.post?action=create&action=update blob:image/png account:email?action=manage identity:handle",
        );
        let inter = ScopeSet::from_raw_scopes(intersect_scope_sets(&old, &new));
        assert!(inter.allows_repo("app.example.post", "create"));
        assert!(!inter.allows_repo("app.example.post", "update"));
        assert!(!inter.allows_repo("app.example.other", "create"));
        assert!(inter.allows_blob("image/png"));
        assert!(!inter.allows_blob("image/jpeg"));
        assert!(inter.allows_account("email", "read"));
        assert!(!inter.allows_account("email", "manage"));
        assert!(inter.allows_identity("handle"));
        assert!(!inter.allows_identity("*"));
        assert!(old.covers(&inter));
        assert!(new.covers(&inter));
    }
}

use std::{
    collections::{BTreeMap, BTreeSet},
    fmt,
    hash::{Hash, Hasher},
};

use crate::{
    AccountPermission, AtProtoScope, BlobPermission, IdentityPermission, RepoPermission,
    RpcPermission, ScopeParseError, ScopeSet, SpaceManageOp, SpaceOperation, SpacePermission,
    SpaceTarget,
    families::{accept_covers, is_repo_action},
    is_did, is_mime, is_nsid, split_scopes,
};

/// The permission that would satisfy a denied scope check.
#[derive(Clone, Debug, Eq, PartialEq)]
pub struct ScopeDenied {
    pub needed: String,
}

impl fmt::Display for ScopeDenied {
    fn fmt(&self, f: &mut fmt::Formatter<'_>) -> fmt::Result {
        f.write_str("the grant does not allow the request")
    }
}

impl std::error::Error for ScopeDenied {}

impl PartialEq for ScopeSet {
    fn eq(&self, other: &Self) -> bool {
        self.raw == other.raw
    }
}

impl Eq for ScopeSet {}

impl Hash for ScopeSet {
    fn hash<H: Hasher>(&self, state: &mut H) {
        self.raw.hash(state);
    }
}

impl ScopeSet {
    /// Split and retain the tokens of a received grant, including malformed
    /// or unrecognized tokens. Only successfully parsed permissions grant
    /// access. Use [`Self::parse`] to reject invalid wire tokens.
    pub fn from_scope_string(wire: &str) -> Self {
        Self::from_raw_scopes(split_scopes(wire).map(str::to_owned).collect())
    }

    /// Construct a grant from a set of scope strings, unchanged.
    pub fn from_raw_scopes(raw: BTreeSet<String>) -> Self {
        let mut grants = Vec::new();
        let mut rejected = BTreeMap::new();
        for token in &raw {
            match AtProtoScope::parse(token) {
                Ok(scope) => grants.push(scope),
                Err(error) => {
                    rejected.insert(token.clone(), error);
                }
            }
        }
        Self {
            raw,
            grants,
            rejected,
        }
    }

    /// Build a grant from validated scopes, retaining their parsed parameters.
    pub fn from_scopes(
        scopes: impl IntoIterator<Item = AtProtoScope>,
    ) -> Result<Self, ScopeParseError> {
        let mut typed = BTreeMap::new();
        let mut rejected = BTreeMap::new();
        for scope in scopes {
            let wire = scope.wire_scope_string()?;
            if matches!(scope, AtProtoScope::Unrecognized(_)) {
                rejected.insert(wire, ScopeParseError::UnknownPrefix);
            } else {
                typed.entry(wire).or_insert(scope);
            }
        }
        Ok(Self {
            raw: typed.keys().chain(rejected.keys()).cloned().collect(),
            grants: typed.into_values().collect(),
            rejected,
        })
    }

    /// Parse a scope value containing only recognized, valid scopes.
    pub fn parse_strict(wire: &str) -> Result<Self, ScopeParseError> {
        let scopes = Self::from_scope_string(wire);
        if let Some(error) = split_scopes(wire).find_map(|token| scopes.rejected.get(token)) {
            return Err(error.clone());
        }
        Ok(scopes)
    }

    /// Successfully parsed permissions in raw token order.
    pub fn scopes(&self) -> &[AtProtoScope] {
        &self.grants
    }

    /// Rejected tokens, including unfamiliar families, and why they were rejected.
    pub fn rejected(&self) -> &BTreeMap<String, ScopeParseError> {
        &self.rejected
    }

    /// A sorted, deduplicated representation preserving parsed grant meaning.
    /// Unrecognized and malformed tokens are carried byte for byte.
    pub fn normalized_scope_string(&self) -> String {
        self.grants
            .iter()
            .filter_map(|scope| scope.wire_scope_string().ok())
            .chain(self.rejected.keys().cloned())
            .collect::<BTreeSet<_>>()
            .into_iter()
            .collect::<Vec<_>>()
            .join(" ")
    }

    pub fn allows_repo(&self, collection: &str, action: &str) -> bool {
        if !is_repo_action(action) {
            return false;
        }
        self.raw.contains("transition:generic") || self.scopes().iter().any(|scope| {
            matches!(scope, AtProtoScope::Repo(permission) if permission.matches(collection, action))
        })
    }

    pub fn allows_rpc(&self, lxm: &str, aud: &str) -> bool {
        if !is_nsid(lxm) {
            return false;
        }
        self.transition_allows_rpc(lxm) || self.scopes().iter().any(|scope| {
            matches!(scope, AtProtoScope::Rpc(permission) if permission.matches(lxm, aud))
        })
    }

    fn transition_allows_rpc(&self, lxm: &str) -> bool {
        if lxm
            .as_bytes()
            .get(..10)
            .is_some_and(|prefix| prefix.eq_ignore_ascii_case(b"chat.bsky."))
        {
            self.raw.contains("transition:chat.bsky")
        } else {
            self.raw.contains("transition:generic")
        }
    }

    pub fn allows_blob(&self, mime: &str) -> bool {
        if !is_mime(mime) {
            return false;
        }
        self.raw.contains("transition:generic")
            || self.scopes().iter().any(
                |scope| matches!(scope, AtProtoScope::Blob(permission) if permission.matches(mime)),
            )
    }

    pub fn allows_account(&self, attr: &str, action: &str) -> bool {
        (attr == "email" && action == "read" && self.raw.contains("transition:email"))
            || self.scopes().iter().any(|scope| {
                matches!(scope, AtProtoScope::Account(permission) if permission.matches(attr, action))
            })
    }

    pub fn allows_identity(&self, attr: &str) -> bool {
        self.scopes().iter().any(
            |scope| matches!(scope, AtProtoScope::Identity(permission) if permission.matches(attr)),
        )
    }

    /// All parsed `space:` permissions in this grant, in raw token order.
    pub fn space_permissions(&self) -> impl Iterator<Item = &SpacePermission> {
        self.scopes().iter().filter_map(|scope| match scope {
            AtProtoScope::Space(permission) => Some(permission),
            _ => None,
        })
    }

    pub fn allows_space(&self, target: SpaceTarget<'_>, operation: SpaceOperation<'_>) -> bool {
        // `transition:generic` predates ATProto Spaces and must never grant space access.
        self.scopes().iter().any(|scope| {
            matches!(scope, AtProtoScope::Space(permission) if permission.matches(target, operation))
        })
    }

    pub fn require_repo(&self, collection: &str, action: &str) -> Result<(), ScopeDenied> {
        require(self.allows_repo(collection, action), "repo", || {
            RepoPermission::scope_needed(collection, action)
        })
    }

    pub fn require_rpc(&self, lxm: &str, aud: &str) -> Result<(), ScopeDenied> {
        require(self.allows_rpc(lxm, aud), "rpc", || {
            RpcPermission::scope_needed(lxm, aud)
        })
    }

    pub fn require_blob(&self, mime: &str) -> Result<(), ScopeDenied> {
        require(self.allows_blob(mime), "blob", || {
            BlobPermission::scope_needed(mime)
        })
    }

    pub fn require_account(&self, attr: &str, action: &str) -> Result<(), ScopeDenied> {
        require(self.allows_account(attr, action), "account", || {
            AccountPermission::scope_needed(attr, action)
        })
    }

    pub fn require_identity(&self, attr: &str) -> Result<(), ScopeDenied> {
        require(self.allows_identity(attr), "identity", || {
            IdentityPermission::scope_needed(attr)
        })
    }

    pub fn require_space(
        &self,
        target: SpaceTarget<'_>,
        operation: SpaceOperation<'_>,
    ) -> Result<(), ScopeDenied> {
        require(self.allows_space(target, operation), "space", || {
            SpacePermission::scope_needed(target, operation)
        })
    }

    /// Whether the grant allows every operation described by a needed scope.
    /// An opaque scope is covered only by an identical token.
    pub fn covers_scope(&self, scope: &AtProtoScope) -> bool {
        match scope {
            AtProtoScope::Atproto => self.includes_atproto(),
            AtProtoScope::TransitionGeneric => self.raw.contains("transition:generic"),
            AtProtoScope::TransitionEmail => self.raw.contains("transition:email"),
            AtProtoScope::TransitionChatBsky => self.raw.contains("transition:chat.bsky"),
            AtProtoScope::Unrecognized(token) => self.raw.contains(token),
            AtProtoScope::Include(_) => self.scopes().iter().any(|grant| grant.same_grant(scope)),
            AtProtoScope::Repo(permission) => {
                let parameters = permission.parameters();
                parameters.multiple("action").iter().all(|action| {
                    parameters
                        .multiple("collection")
                        .iter()
                        .all(|collection| self.allows_repo(collection, action))
                })
            }
            AtProtoScope::Rpc(permission) => {
                let parameters = permission.parameters();
                let aud = parameters.single("aud").unwrap_or("");
                parameters
                    .multiple("lxm")
                    .iter()
                    .all(|lxm| self.covers_rpc(lxm, aud))
            }
            AtProtoScope::Blob(permission) => permission
                .parameters()
                .multiple("accept")
                .iter()
                .all(|need| {
                    self.raw.contains("transition:generic")
                        || self.scopes().iter().any(|scope| match scope {
                            AtProtoScope::Blob(grant) => grant
                                .parameters()
                                .multiple("accept")
                                .iter()
                                .any(|value| accept_covers(value, need)),
                            _ => false,
                        })
                }),
            AtProtoScope::Account(permission) => {
                let parameters = permission.parameters();
                let attr = parameters.single("attr").unwrap_or("");
                parameters
                    .multiple("action")
                    .iter()
                    .all(|action| self.allows_account(attr, action))
            }
            AtProtoScope::Identity(permission) => {
                self.allows_identity(permission.parameters().single("attr").unwrap_or(""))
            }
            AtProtoScope::Space(permission) => self.covers_space(permission),
        }
    }

    fn covers_space(&self, needed: &SpacePermission) -> bool {
        let target = SpaceTarget::new(needed.space_type(), needed.authority(), needed.skey());
        let manage_covered = needed.manage().iter().all(|verb| {
            SpaceManageOp::parse(verb)
                .is_some_and(|op| self.allows_space(target, SpaceOperation::Manage(op)))
        });
        if !manage_covered {
            return false;
        }
        let collections = needed.collections();
        needed.actions().iter().all(|action| match action.as_str() {
            "read" => self.allows_space(target, SpaceOperation::Read),
            "read_self" => self.allows_space(target, SpaceOperation::ReadSelf),
            "create" | "update" | "delete" => {
                if collections.is_empty() {
                    if needed.has_manage() {
                        // A management-only scope without `collection=` never grants or
                        // requires record writes; its default `action` list exists only
                        // because the grammar has no empty action list.
                        true
                    } else {
                        // Fail closed on empty write `collection`: a management-only grant
                        // (without `collection`) never satisfies record writes, and a
                        // single-collection grant never covers an unmaterialized bare scope.
                        self.space_permissions().any(|grant| {
                            grant.matches_target(target)
                                && grant.parameters().contains("action", action)
                                && (grant.parameters().contains("collection", "*")
                                    || (!grant.has_collections()
                                        && !grant.has_manage()
                                        && grant.space_type() == needed.space_type()))
                        })
                    }
                } else {
                    collections.iter().all(|collection| {
                        let op = match action.as_str() {
                            "create" => SpaceOperation::Create { collection },
                            "update" => SpaceOperation::Update { collection },
                            "delete" => SpaceOperation::Delete { collection },
                            _ => unreachable!(),
                        };
                        self.allows_space(target, op)
                    })
                }
            }
            _ => false,
        })
    }

    /// Resolves `authority=self` to `subject_did` on every parsed `space:`
    /// permission in this set, leaving all other scopes and unrecognized tokens
    /// intact.
    pub fn with_resolved_authority(&self, subject_did: &str) -> Result<Self, ScopeParseError> {
        if !is_did(subject_did) {
            return Err(ScopeParseError::InvalidParameter { key: "authority" });
        }
        let mut raw = BTreeSet::new();
        let mut grants = Vec::with_capacity(self.grants.len());
        for scope in &self.grants {
            let resolved = match scope {
                AtProtoScope::Space(permission) => {
                    AtProtoScope::Space(permission.with_resolved_authority(subject_did)?)
                }
                other => other.clone(),
            };
            raw.insert(resolved.wire_scope_string()?);
            grants.push(resolved);
        }
        for token in self.rejected.keys() {
            raw.insert(token.clone());
        }
        Ok(Self {
            raw,
            grants,
            rejected: self.rejected.clone(),
        })
    }

    /// Expands any combined `space:` scopes carrying both `collection=` and
    /// `manage=` into separate record and management scopes matching
    /// `group-host`'s `separate_management` normalization.
    pub fn with_separate_space_management(&self) -> Result<Self, ScopeParseError> {
        let mut raw = BTreeSet::new();
        let mut grants = Vec::with_capacity(self.grants.len());
        for scope in &self.grants {
            match scope {
                AtProtoScope::Space(permission) => {
                    for split in permission.separate_management() {
                        let wire = split.wire_scope_string()?;
                        if raw.insert(wire) {
                            grants.push(AtProtoScope::Space(split));
                        }
                    }
                }
                other => {
                    let wire = other.wire_scope_string()?;
                    if raw.insert(wire) {
                        grants.push(other.clone());
                    }
                }
            }
        }
        for token in self.rejected.keys() {
            raw.insert(token.clone());
        }
        Ok(Self {
            raw,
            grants,
            rejected: self.rejected.clone(),
        })
    }

    /// Whether this grant covers `needed` for `subject_did`, resolving
    /// `authority=self` to `subject_did` on both sides and supporting
    /// `group-host` split-scope grants (where `collection=` and `manage=` are
    /// issued as separate scopes).
    ///
    /// Fails closed when `subject_did` is not a valid DID or when a required
    /// write `space:` scope omits `collection` without a matching wildcard
    /// (`collection=*`) grant.
    pub fn covers_for_subject(&self, needed: &Self, subject_did: &str) -> bool {
        let Ok(resolved_self) = self.with_resolved_authority(subject_did) else {
            return false;
        };
        let Ok(resolved_needed) = needed.with_resolved_authority(subject_did) else {
            return false;
        };
        resolved_needed.scopes().iter().all(|scope| match scope {
            AtProtoScope::Space(permission) => resolved_self.covers_space_strict(permission),
            other => resolved_self.covers_scope(other),
        }) && resolved_needed
            .rejected()
            .keys()
            .all(|token| resolved_self.raw.contains(token))
    }

    /// Whether this grant covers a single required [`SpacePermission`] for
    /// `subject_did` (resolving `authority=self` and supporting split scopes).
    pub fn covers_space_for_subject(&self, needed: &SpacePermission, subject_did: &str) -> bool {
        let Ok(resolved_self) = self.with_resolved_authority(subject_did) else {
            return false;
        };
        let Ok(resolved_needed) = needed.with_resolved_authority(subject_did) else {
            return false;
        };
        resolved_self.covers_space_strict(&resolved_needed)
    }

    /// Strict space coverage used after `authority=self` resolution.
    ///
    /// Unlike bare-scope equality, empty write `collection` on `needed` fails
    /// closed unless a matching grant explicitly carries `collection=*` (or the
    /// exact same bare non-management scope was granted).
    fn covers_space_strict(&self, needed: &SpacePermission) -> bool {
        if needed.is_self_authority() {
            return false;
        }
        let target = SpaceTarget::new(needed.space_type(), needed.authority(), needed.skey());
        let manage_covered = needed.manage().iter().all(|verb| {
            SpaceManageOp::parse(verb)
                .is_some_and(|op| self.allows_space(target, SpaceOperation::Manage(op)))
        });
        if !manage_covered {
            return false;
        }
        let collections = needed.collections();
        needed.actions().iter().all(|action| match action.as_str() {
            "read" => self.allows_space(target, SpaceOperation::Read),
            "read_self" => self.allows_space(target, SpaceOperation::ReadSelf),
            "create" | "update" | "delete" => {
                if collections.is_empty() {
                    if needed.has_manage() {
                        true
                    } else {
                        // Fail closed on empty write `collection`: require an explicit
                        // wildcard `collection=*` grant (management-only scopes excluded).
                        self.space_permissions().any(|grant| {
                            !grant.is_self_authority()
                                && !grant.has_manage()
                                && grant.matches_target(target)
                                && grant.parameters().contains("action", action)
                                && grant.parameters().contains("collection", "*")
                        })
                    }
                } else {
                    collections.iter().all(|collection| {
                        let op = match action.as_str() {
                            "create" => SpaceOperation::Create { collection },
                            "update" => SpaceOperation::Update { collection },
                            "delete" => SpaceOperation::Delete { collection },
                            _ => unreachable!(),
                        };
                        self.allows_space(target, op)
                    })
                }
            }
            _ => false,
        })
    }

    fn covers_rpc(&self, lxm: &str, aud: &str) -> bool {
        // A single transition can cover a concrete method on every service,
        // but the method wildcard spans chat and non-chat methods.
        let transition = if lxm == "*" {
            self.raw.contains("transition:generic") && self.raw.contains("transition:chat.bsky")
        } else {
            self.transition_allows_rpc(lxm)
        };
        transition || self.scopes().iter().any(|scope| {
            matches!(scope, AtProtoScope::Rpc(permission) if permission.matches(lxm, aud))
        })
    }

    /// Whether every required permission and opaque scope token is covered.
    pub fn covers(&self, needed: &Self) -> bool {
        needed.scopes().iter().all(|scope| self.covers_scope(scope))
            && needed
                .rejected()
                .keys()
                .all(|token| self.raw.contains(token))
    }
}

fn require(
    allowed: bool,
    prefix: &str,
    needed: impl FnOnce() -> Result<String, ScopeParseError>,
) -> Result<(), ScopeDenied> {
    if allowed {
        return Ok(());
    }
    Err(ScopeDenied {
        needed: needed().unwrap_or_else(|_| format!("{prefix}:<unrenderable target>")),
    })
}

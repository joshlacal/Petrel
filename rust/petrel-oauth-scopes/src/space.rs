use std::collections::BTreeMap;

use crate::{
    ScopeParameterValues, ScopeParseError,
    families::{Parameter, Schema},
    is_did, is_nsid, is_record_key,
};

/// All valid `action` verbs on a `space:` OAuth scope, in canonical order.
pub const SPACE_ACTIONS: &[&str] = &["read_self", "read", "create", "update", "delete"];

/// Default `action` verbs when `action` is omitted on a `space:` OAuth scope.
///
/// `read_self` is omitted because `read` already implies it.
pub const SPACE_DEFAULT_ACTIONS: &[&str] = &["read", "create", "update", "delete"];

/// All valid `manage` verbs on a `space:` OAuth scope, in canonical order.
pub const SPACE_MANAGE_OPS: &[&str] = &["create", "update", "delete"];

/// Whether `value` is a valid `space:` record action.
pub fn is_space_action(value: &str) -> bool {
    SPACE_ACTIONS.contains(&value)
}

/// Whether `value` is a valid `space:` management verb.
pub fn is_space_manage_op(value: &str) -> bool {
    SPACE_MANAGE_OPS.contains(&value)
}

/// Whether `value` is a valid `spaceType` parameter (`"*"` or NSID).
pub fn is_space_type_param(value: &str) -> bool {
    value == "*" || is_nsid(value)
}

/// Whether `value` is a valid `authority` parameter (`"*"`, `"self"`, or DID).
pub fn is_space_authority_param(value: &str) -> bool {
    value == "*" || value == "self" || is_did(value)
}

/// Whether `value` is a valid `skey` parameter (`"*"` or record key).
pub fn is_space_key_param(value: &str) -> bool {
    value == "*" || is_record_key(value)
}

/// Whether `value` is a valid `collection` parameter (`"*"` or NSID).
pub fn is_space_collection_param(value: &str) -> bool {
    value == "*" || is_nsid(value)
}

pub(crate) const SPACE: Schema = Schema {
    prefix: "space",
    positional: "spaceType",
    parameters: &[
        Parameter::required("spaceType", false, is_space_type_param),
        Parameter::optional("authority", false, &["self"], is_space_authority_param),
        Parameter::optional("skey", false, &["*"], is_space_key_param),
        Parameter::optional("collection", true, &[], is_space_collection_param),
        Parameter::optional("action", true, SPACE_DEFAULT_ACTIONS, is_space_action),
        Parameter::optional("manage", true, &[], is_space_manage_op),
    ],
};

/// Record-level action within a space.
#[derive(Clone, Copy, Debug, Eq, Hash, PartialEq)]
pub enum SpaceAction {
    ReadSelf,
    Read,
    Create,
    Update,
    Delete,
}

impl SpaceAction {
    pub const fn as_str(self) -> &'static str {
        match self {
            Self::ReadSelf => "read_self",
            Self::Read => "read",
            Self::Create => "create",
            Self::Update => "update",
            Self::Delete => "delete",
        }
    }

    pub fn parse(value: &str) -> Option<Self> {
        match value {
            "read_self" => Some(Self::ReadSelf),
            "read" => Some(Self::Read),
            "create" => Some(Self::Create),
            "update" => Some(Self::Update),
            "delete" => Some(Self::Delete),
            _ => None,
        }
    }
}

/// Space-level administrative verb (`manage=`).
#[derive(Clone, Copy, Debug, Eq, Hash, PartialEq)]
pub enum SpaceManageOp {
    Create,
    Update,
    Delete,
}

impl SpaceManageOp {
    pub const fn as_str(self) -> &'static str {
        match self {
            Self::Create => "create",
            Self::Update => "update",
            Self::Delete => "delete",
        }
    }

    pub fn parse(value: &str) -> Option<Self> {
        match value {
            "create" => Some(Self::Create),
            "update" => Some(Self::Update),
            "delete" => Some(Self::Delete),
            _ => None,
        }
    }
}

/// The target space of a permission check.
///
/// Wildcards (`"*"`) may be used for checks spanning multiple spaces (for
/// example, listing spaces).
#[derive(Clone, Copy, Debug, Eq, Hash, PartialEq)]
pub struct SpaceTarget<'a> {
    pub space_type: &'a str,
    pub authority: &'a str,
    pub skey: &'a str,
}

impl<'a> SpaceTarget<'a> {
    pub const fn new(space_type: &'a str, authority: &'a str, skey: &'a str) -> Self {
        Self {
            space_type,
            authority,
            skey,
        }
    }

    /// Parse a canonical 3-segment `at:space/{spaceDid}/{spaceType}/{skey}`
    /// space reference. Record URIs (6 segments) and malformed refs return `None`.
    pub fn parse_space_ref(uri: &'a str) -> Option<Self> {
        let rest = uri.strip_prefix("at:space/")?;
        if rest.contains(['?', '#']) {
            return None;
        }
        let mut parts = rest.split('/');
        let authority = parts.next()?;
        let space_type = parts.next()?;
        let skey = parts.next()?;
        if parts.next().is_some() {
            return None;
        }
        if !is_did(authority) || !is_nsid(space_type) || !is_record_key(skey) {
            return None;
        }
        Some(Self {
            space_type,
            authority,
            skey,
        })
    }

    pub fn is_valid(&self) -> bool {
        is_space_type_param(self.space_type)
            && is_space_authority_param(self.authority)
            && is_space_key_param(self.skey)
    }
}

/// The record or management operation requested on a space.
#[derive(Clone, Copy, Debug, Eq, Hash, PartialEq)]
pub enum SpaceOperation<'a> {
    Read,
    ReadSelf,
    Create { collection: &'a str },
    Update { collection: &'a str },
    Delete { collection: &'a str },
    Manage(SpaceManageOp),
}

/// Grants record and/or administrative access to ATProto Spaces.
#[derive(Clone, Debug, Eq, Hash, PartialEq)]
pub struct SpacePermission(ScopeParameterValues);

impl SpacePermission {
    pub fn parse(value: &str) -> Result<Self, ScopeParseError> {
        SPACE.parse(value).map(Self)
    }

    /// Build a validated space permission from decoded parameter values.
    ///
    /// `None` / empty slices apply the schema defaults (`authority = "self"`,
    /// `skey = "*"`, no `collection`, `action = ["read", "create", "update", "delete"]`,
    /// no `manage`).
    pub fn new(
        space_type: &str,
        authority: Option<&str>,
        skey: Option<&str>,
        collections: &[&str],
        actions: &[&str],
        manage: &[&str],
    ) -> Result<Self, ScopeParseError> {
        SPACE
            .build(&[
                ("spaceType", &[space_type]),
                ("authority", authority.as_slice()),
                ("skey", skey.as_slice()),
                ("collection", collections),
                ("action", actions),
                ("manage", manage),
            ])
            .map(Self)
    }

    pub fn parameters(&self) -> &ScopeParameterValues {
        &self.0
    }

    pub fn space_type(&self) -> &str {
        self.0.single("spaceType").unwrap_or("")
    }

    pub fn authority(&self) -> &str {
        self.0.single("authority").unwrap_or("self")
    }

    pub fn skey(&self) -> &str {
        self.0.single("skey").unwrap_or("*")
    }

    pub fn collections(&self) -> &[String] {
        self.0.multiple("collection")
    }

    pub fn actions(&self) -> &[String] {
        self.0.multiple("action")
    }

    pub fn manage(&self) -> &[String] {
        self.0.multiple("manage")
    }

    pub fn has_collections(&self) -> bool {
        !self.collections().is_empty()
    }

    pub fn has_manage(&self) -> bool {
        !self.manage().is_empty()
    }

    pub fn is_self_authority(&self) -> bool {
        self.authority() == "self"
    }

    /// Splits a combined `space:` scope carrying both `collection=` and `manage=`
    /// into two scopes matching `group-host`'s `separate_management` semantics:
    /// one for record operations (`collection` + `action`, no `manage`) and one
    /// for management operations (`manage` + narrowest read action, no `collection`).
    ///
    /// Returns `None` when the scope does not combine `collection` and `manage`.
    pub fn split_management(&self) -> Option<[Self; 2]> {
        if !self.has_collections() || !self.has_manage() {
            return None;
        }
        let mut records = self.0.clone();
        records.remove("manage");

        let mut manages = self.0.clone();
        manages.remove("collection");
        // Keep `read` when granted; otherwise use `read_self` (the narrowest
        // valid space action) so omitting `action` does not re-enable write actions.
        let manage_action = if self.0.contains("action", "read") {
            "read"
        } else {
            "read_self"
        };
        manages.set("action", vec![manage_action.to_owned()], true);

        Some([Self(records), Self(manages)])
    }

    /// Returns the record and management components separately when this scope
    /// combines `collection=` and `manage=`, or a single-element vector containing
    /// a clone of `self` otherwise.
    pub fn separate_management(&self) -> Vec<Self> {
        match self.split_management() {
            Some([records, manages]) => vec![records, manages],
            None => vec![self.clone()],
        }
    }

    /// Materializes a space type's declared collections into a bare
    /// `space:<type>` grant. Leaves grants that already name collections
    /// unchanged, and is a no-op for an empty list.
    pub fn with_default_collections(&self, collections: &[&str]) -> Result<Self, ScopeParseError> {
        if !collections.iter().all(|c| is_space_collection_param(c)) {
            return Err(ScopeParseError::InvalidParameter { key: "collection" });
        }
        if self.has_collections() || collections.is_empty() {
            return Ok(self.clone());
        }
        let mut values = self.0.clone();
        values.set(
            "collection",
            collections.iter().map(|c| (*c).to_owned()).collect(),
            false,
        );
        Ok(Self(values))
    }

    /// Resolves `authority=self` to the granting user's DID. Leaves any
    /// non-`self` authority unchanged.
    pub fn with_resolved_authority(&self, user_did: &str) -> Result<Self, ScopeParseError> {
        if !is_did(user_did) {
            return Err(ScopeParseError::InvalidParameter { key: "authority" });
        }
        if !self.is_self_authority() {
            return Ok(self.clone());
        }
        let mut values = self.0.clone();
        values.set("authority", vec![user_did.to_owned()], true);
        Ok(Self(values))
    }

    pub fn canonical_scope_string(&self) -> Result<String, ScopeParseError> {
        SPACE.format(&self.0, false)
    }

    pub fn wire_scope_string(&self) -> Result<String, ScopeParseError> {
        SPACE.format(&self.0, true)
    }

    pub(crate) fn format_scope(&self, wire: bool) -> Result<String, ScopeParseError> {
        SPACE.format(&self.0, wire)
    }

    pub(crate) fn same_grant(&self, other: &Self) -> bool {
        SPACE.meaning(&self.0) == SPACE.meaning(&other.0)
    }

    pub(crate) fn matches_target(&self, target: SpaceTarget<'_>) -> bool {
        if !target.is_valid() {
            return false;
        }
        (self.space_type() == "*" || self.space_type() == target.space_type)
            && (self.authority() == "*" || self.authority() == target.authority)
            && (self.skey() == "*" || self.skey() == target.skey)
    }

    /// Whether this grant satisfies the requested operation on `target`.
    ///
    /// An unresolved `authority=self` grant does not match concrete DID targets.
    /// `read` implies `read_self`; `read`, `read_self`, and `manage` ignore
    /// `collection`; write actions require an explicit matching `collection`
    /// (or `collection=*`).
    pub fn matches(&self, target: SpaceTarget<'_>, operation: SpaceOperation<'_>) -> bool {
        if !self.matches_target(target) {
            return false;
        }
        match operation {
            SpaceOperation::Manage(op) => self.0.contains("manage", op.as_str()),
            SpaceOperation::Read => self.0.contains("action", "read"),
            SpaceOperation::ReadSelf => {
                self.0.contains("action", "read") || self.0.contains("action", "read_self")
            }
            SpaceOperation::Create { collection } => self.matches_write("create", collection),
            SpaceOperation::Update { collection } => self.matches_write("update", collection),
            SpaceOperation::Delete { collection } => self.matches_write("delete", collection),
        }
    }

    fn matches_write(&self, action: &str, collection: &str) -> bool {
        is_space_collection_param(collection)
            && self.0.contains("action", action)
            && self.collection_allows(collection)
    }

    fn collection_allows(&self, collection: &str) -> bool {
        self.0.contains("collection", "*") || self.0.contains("collection", collection)
    }

    /// Format the narrowest `space:` scope that would satisfy `(target, operation)`.
    pub fn scope_needed(
        target: SpaceTarget<'_>,
        operation: SpaceOperation<'_>,
    ) -> Result<String, ScopeParseError> {
        if !is_space_type_param(target.space_type) {
            return Err(ScopeParseError::InvalidParameter { key: "spaceType" });
        }
        if !is_space_authority_param(target.authority) {
            return Err(ScopeParseError::InvalidParameter { key: "authority" });
        }
        if !is_space_key_param(target.skey) {
            return Err(ScopeParseError::InvalidParameter { key: "skey" });
        }
        let mut values = ScopeParameterValues::default();
        values.set("spaceType", vec![target.space_type.to_owned()], true);
        values.set("authority", vec![target.authority.to_owned()], true);
        values.set("skey", vec![target.skey.to_owned()], true);
        match operation {
            SpaceOperation::Read => {
                values.set("action", vec!["read".to_owned()], true);
            }
            SpaceOperation::ReadSelf => {
                values.set("action", vec!["read_self".to_owned()], true);
            }
            SpaceOperation::Create { collection }
            | SpaceOperation::Update { collection }
            | SpaceOperation::Delete { collection } => {
                if !is_space_collection_param(collection) {
                    return Err(ScopeParseError::InvalidParameter { key: "collection" });
                }
                let action = match operation {
                    SpaceOperation::Create { .. } => "create",
                    SpaceOperation::Update { .. } => "update",
                    SpaceOperation::Delete { .. } => "delete",
                    _ => unreachable!(),
                };
                values.set("collection", vec![collection.to_owned()], true);
                values.set("action", vec![action.to_owned()], true);
            }
            SpaceOperation::Manage(op) => {
                // Use the narrowest action (`read_self`) because omitting `action`
                // defaults to full read + write record permissions.
                values.set("action", vec!["read_self".to_owned()], true);
                values.set("manage", vec![op.as_str().to_owned()], true);
            }
        }
        SPACE.format(&values, true)
    }

    /// Return a scope that grants `(target, operation)` after round-trip verification.
    pub fn granting_scope(
        target: SpaceTarget<'_>,
        operation: SpaceOperation<'_>,
    ) -> Result<String, ScopeParseError> {
        let scope = Self::scope_needed(target, operation)?;
        let permission = Self::parse(&scope)?;
        if !permission.matches(target, operation) {
            return Err(ScopeParseError::ForbiddenCombination { prefix: "space" });
        }
        Ok(scope)
    }

    pub(crate) fn from_lexicon(fields: BTreeMap<&str, Vec<&str>>) -> Result<Self, ScopeParseError> {
        SPACE.read(None, fields).map(Self)
    }
}

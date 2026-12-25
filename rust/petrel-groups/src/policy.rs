//! Fluent, validated builder for `org.atgrp.policy` space policies.

use std::collections::BTreeSet;

use petrel_core::{FromValue, RecordKey, ToValue, Value};
use petrel_oauth_scopes::{ScopeParseError, SpacePermission};

use crate::generated::org::atgrp::policy::{Grant, NSID, Policy};

/// Maximum number of role grant entries allowed by `org.atgrp.policy`.
pub const MAX_POLICY_GRANTS: usize = 100;
/// Maximum number of acting-as-group permission strings per role grant.
pub const MAX_GRANT_PERMISSIONS: usize = 100;
/// Maximum UTF-8 byte length of one permission string in `org.atgrp.policy#grant`.
pub const MAX_PERMISSION_BYTES: usize = 2000;

/// Type alias for the generated `org.atgrp.policy` record/object model.
pub type OrgAtgrpPolicy = Policy;

/// Validation error while building an [`OrgAtgrpPolicy`].
#[derive(Debug, Clone, PartialEq, Eq, thiserror::Error)]
#[non_exhaustive]
pub enum PolicyBuildError {
    #[error("invalid role record key: {0}")]
    InvalidRoleKey(String),
    #[error("duplicate grant for role `{0}`")]
    DuplicateRole(String),
    #[error("policy exceeds maximum of {MAX_POLICY_GRANTS} role grants")]
    TooManyGrants,
    #[error("role `{role}` exceeds maximum of {MAX_GRANT_PERMISSIONS} permissions")]
    TooManyPermissions { role: String },
    #[error("role `{role}` contains an empty or oversized permission string")]
    InvalidPermissionLength { role: String },
    #[error("role `{role}` contains an invalid space permission: {source}")]
    InvalidSpacePermission {
        role: String,
        #[source]
        source: ScopeParseError,
    },
    #[error("failed to encode or decode org.atgrp.policy: {0}")]
    Codec(String),
}

/// One role's grants within an [`OrgAtgrpPolicyBuilder`].
#[derive(Debug, Clone, PartialEq, Eq)]
pub struct OrgAtgrpRoleGrant {
    role: String,
    read: bool,
    write: bool,
    permissions: Vec<String>,
}

impl OrgAtgrpRoleGrant {
    /// Creates a new grant entry for `role` with `read = false`, `write = false`,
    /// and no acting-as-group space permissions.
    #[must_use]
    pub fn new(role: impl Into<String>) -> Self {
        Self {
            role: role.into(),
            read: false,
            write: false,
            permissions: Vec::new(),
        }
    }

    /// Sets whether holders of this role may read the space.
    #[must_use]
    pub const fn read(mut self, allow: bool) -> Self {
        self.read = allow;
        self
    }

    /// Sets whether holders of this role may write records in their own repo in the space.
    #[must_use]
    pub const fn write(mut self, allow: bool) -> Self {
        self.write = allow;
        self
    }

    /// Appends one acting-as-group permission string (such as a `space:` scope).
    #[must_use]
    pub fn permission(mut self, permission: impl Into<String>) -> Self {
        self.permissions.push(permission.into());
        self
    }

    /// Appends a validated [`SpacePermission`], splitting combined
    /// `collection=` + `manage=` grants via [`SpacePermission::separate_management`]
    /// to match `group-host` policy normalization.
    pub fn space_permission(
        mut self,
        permission: &SpacePermission,
    ) -> Result<Self, PolicyBuildError> {
        for split in permission.separate_management() {
            let wire = split.wire_scope_string().map_err(|source| {
                PolicyBuildError::InvalidSpacePermission {
                    role: self.role.clone(),
                    source,
                }
            })?;
            self.permissions.push(wire);
        }
        Ok(self)
    }

    /// Appends multiple acting-as-group permission strings.
    #[must_use]
    pub fn permissions(mut self, permissions: impl IntoIterator<Item = impl Into<String>>) -> Self {
        self.permissions
            .extend(permissions.into_iter().map(Into::into));
        self
    }

    /// Role record key string.
    #[must_use]
    pub fn role(&self) -> &str {
        &self.role
    }
}

#[derive(Debug, Clone, Copy, Default)]
struct PermissionNormalization {
    separate_management: bool,
    validate_space_permissions: bool,
}

/// Fluent builder for `org.atgrp.policy` space policies.
#[derive(Debug, Clone, Default)]
pub struct OrgAtgrpPolicyBuilder {
    public_read: bool,
    unlisted: bool,
    grants: Vec<OrgAtgrpRoleGrant>,
    normalization: PermissionNormalization,
}

impl OrgAtgrpPolicyBuilder {
    /// Starts a private, listed policy (`publicRead = false`, `unlisted = false`).
    #[must_use]
    pub fn new() -> Self {
        Self {
            public_read: false,
            unlisted: false,
            grants: Vec::new(),
            normalization: PermissionNormalization {
                separate_management: true,
                validate_space_permissions: false,
            },
        }
    }

    /// Sets `publicRead` (whether anyone may read the space).
    #[must_use]
    pub const fn public_read(mut self, public_read: bool) -> Self {
        self.public_read = public_read;
        self
    }

    /// Sets `unlisted` (whether the host omits the space from the group's index).
    #[must_use]
    pub const fn unlisted(mut self, unlisted: bool) -> Self {
        self.unlisted = unlisted;
        self
    }

    /// Controls whether combined `space:` permissions (`collection=` + `manage=`)
    /// are automatically normalized via [`SpacePermission::separate_management`].
    /// Enabled by default.
    #[must_use]
    pub const fn normalize_split_management(mut self, enabled: bool) -> Self {
        self.normalization.separate_management = enabled;
        self
    }

    /// Requires every permission string in every grant to parse as a valid
    /// `space:` OAuth permission.
    #[must_use]
    pub const fn strict_space_permissions(mut self, enabled: bool) -> Self {
        self.normalization.validate_space_permissions = enabled;
        self
    }

    /// Adds a role grant entry.
    #[must_use]
    pub fn grant(mut self, grant: OrgAtgrpRoleGrant) -> Self {
        self.grants.push(grant);
        self
    }

    /// Adds a role grant with explicit `read`, `write`, and acting-as-group `permissions`.
    #[must_use]
    pub fn with_role_grant(
        mut self,
        role: impl Into<String>,
        read: bool,
        write: bool,
        permissions: impl IntoIterator<Item = impl Into<String>>,
    ) -> Self {
        self.grants.push(
            OrgAtgrpRoleGrant::new(role)
                .read(read)
                .write(write)
                .permissions(permissions),
        );
        self
    }

    /// Convenience: grants `member` role read + write access (no acting-as-group perms).
    #[must_use]
    pub fn member_read_write(self) -> Self {
        self.grant(OrgAtgrpRoleGrant::new("member").read(true).write(true))
    }

    /// Convenience: grants `member` role read-only access.
    #[must_use]
    pub fn member_read_only(self) -> Self {
        self.grant(OrgAtgrpRoleGrant::new("member").read(true).write(false))
    }

    /// Convenience: grants `admin` role read + write access and optional acting-as-group perms.
    #[must_use]
    pub fn admin_access(self, permissions: impl IntoIterator<Item = impl Into<String>>) -> Self {
        self.grant(
            OrgAtgrpRoleGrant::new("admin")
                .read(true)
                .write(true)
                .permissions(permissions),
        )
    }

    /// Validates and constructs an [`OrgAtgrpPolicy`].
    pub fn build(self) -> Result<OrgAtgrpPolicy, PolicyBuildError> {
        if self.grants.len() > MAX_POLICY_GRANTS {
            return Err(PolicyBuildError::TooManyGrants);
        }

        let mut seen_roles = BTreeSet::new();
        let mut grants = Vec::with_capacity(self.grants.len());

        for entry in self.grants {
            let rkey: RecordKey = entry
                .role
                .parse()
                .map_err(|_| PolicyBuildError::InvalidRoleKey(entry.role.clone()))?;
            if !seen_roles.insert(rkey.as_str().to_owned()) {
                return Err(PolicyBuildError::DuplicateRole(entry.role));
            }

            let mut normalized_perms = Vec::with_capacity(entry.permissions.len());
            for raw_perm in entry.permissions {
                if raw_perm.is_empty() || raw_perm.len() > MAX_PERMISSION_BYTES {
                    return Err(PolicyBuildError::InvalidPermissionLength { role: entry.role });
                }
                match SpacePermission::parse(&raw_perm) {
                    Ok(parsed) if self.normalization.separate_management => {
                        for part in parsed.separate_management() {
                            let wire = part.wire_scope_string().map_err(|source| {
                                PolicyBuildError::InvalidSpacePermission {
                                    role: entry.role.clone(),
                                    source,
                                }
                            })?;
                            if wire.len() > MAX_PERMISSION_BYTES {
                                return Err(PolicyBuildError::InvalidPermissionLength {
                                    role: entry.role,
                                });
                            }
                            if !normalized_perms.contains(&wire) {
                                normalized_perms.push(wire);
                            }
                        }
                    }
                    Err(source) if self.normalization.validate_space_permissions => {
                        return Err(PolicyBuildError::InvalidSpacePermission {
                            role: entry.role,
                            source,
                        });
                    }
                    Ok(_) | Err(_) => {
                        if !normalized_perms.contains(&raw_perm) {
                            normalized_perms.push(raw_perm);
                        }
                    }
                }
            }

            if normalized_perms.len() > MAX_GRANT_PERMISSIONS {
                return Err(PolicyBuildError::TooManyPermissions { role: entry.role });
            }

            let mut grant = Grant::new(rkey);
            grant.read = Some(entry.read);
            grant.write = Some(entry.write);
            if !normalized_perms.is_empty() {
                grant.permissions = Some(normalized_perms);
            }
            grants.push(grant);
        }

        let mut policy = Policy::new(grants);
        policy.public_read = Some(self.public_read);
        policy.unlisted = Some(self.unlisted);
        Ok(policy)
    }

    /// Validates, builds, and encodes this policy into a tagged [`petrel_core::Value`]
    /// (`"$type": "org.atgrp.policy"`) ready for `com.atproto.space.createSpace` /
    /// `updateSpace`.
    pub fn build_tagged_value(self) -> Result<Value, PolicyBuildError> {
        let policy = self.build()?;
        encode_tagged_policy(&policy)
    }
}

/// Encodes `policy` as a [`petrel_core::Value`] carrying `"$type": "org.atgrp.policy"`.
pub fn encode_tagged_policy(policy: &OrgAtgrpPolicy) -> Result<Value, PolicyBuildError> {
    let raw = policy
        .to_value()
        .map_err(|err| PolicyBuildError::Codec(err.to_string()))?;
    petrel_core::unknown::tagged(raw, NSID).map_err(|err| PolicyBuildError::Codec(err.to_string()))
}

/// Decodes an [`OrgAtgrpPolicy`] from a [`petrel_core::Value`], rejecting values
/// whose `$type` tag is present and does not equal `"org.atgrp.policy"`.
pub fn decode_policy(value: Value) -> Result<OrgAtgrpPolicy, PolicyBuildError> {
    if let Value::Object(ref map) = value
        && let Some(Value::String(tag)) = map.get("$type")
        && tag != NSID
    {
        return Err(PolicyBuildError::Codec(format!(
            "expected $type `{NSID}`, got `{tag}`"
        )));
    }
    OrgAtgrpPolicy::from_value(value).map_err(|err| PolicyBuildError::Codec(err.to_string()))
}

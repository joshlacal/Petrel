//! High-level client for `bluesky-social/group-host` v0.16.0 (`org.atgrp.*`).

use std::{fmt, sync::Arc, time::Duration};

use bytes::Bytes;
use http::{HeaderMap, HeaderValue, Method, Request, Response, header};
use petrel::{
    auth::AccountStatusError,
    crypto::DpopSigner,
    net::{
        RedirectPolicy, SendOptions, policy::validate_url_with_development, send_with_redirects,
    },
    oauth::{
        AdoptedOAuthSession, OAuthClient, OAuthIdentityResolver, OAuthStartOptions, OAuthTarget,
        PendingOAuthFlow, Session, dpop_nonce_header, dpop_proof, is_dpop_nonce_challenge,
    },
    xrpc::{CallOptions, Sleeper, XrpcBody, XrpcClient, XrpcErrorBody},
};
use petrel_core::{
    AtIdentifier, AtUri, Cid, Datetime, Did, Handle, Nsid, ServiceRef, SpaceRef, Value,
};
use petrel_oauth_scopes::ScopeSet;
use serde::{Deserialize, Serialize, de::DeserializeOwned};
use url::Url;
use web_time::{SystemTime, UNIX_EPOCH};

use crate::{
    GroupHostError,
    admission::REDEEM_ADMISSION_NSID,
    generated::org::atgrp::{
        cancel_join_request,
        defs::JoinRequest,
        internal::defs::{
            AccountRef, CollectionRef, GroupViewBasic, GroupViewDetailed, JoinPolicy, MemberView,
            RoleBinding, RoleView, SpaceView,
        },
        leave_group, request_join,
    },
};

/// Service fragment advertised in `group-host`'s DID document (`/.well-known/did.json`).
pub const GROUP_SERVICE_FRAGMENT: &str = "atgrp";
/// NSID for `org.atgrp.internal.provisionGroup`.
pub const PROVISION_GROUP_NSID: &str = "org.atgrp.internal.provisionGroup";
/// NSID for `org.atgrp.internal.getGroup`.
pub const GET_GROUP_NSID: &str = "org.atgrp.internal.getGroup";
/// NSID for `org.atgrp.internal.getActorGroups`.
pub const GET_ACTOR_GROUPS_NSID: &str = "org.atgrp.internal.getActorGroups";
/// NSID for `org.atgrp.internal.listMembers`.
pub const LIST_MEMBERS_NSID: &str = "org.atgrp.internal.listMembers";
/// NSID for `org.atgrp.internal.listSpaceRecords`.
pub const LIST_SPACE_RECORDS_NSID: &str = "org.atgrp.internal.listSpaceRecords";
/// NSID for `org.atgrp.internal.getGroupAuth`.
pub const GET_GROUP_AUTH_NSID: &str = "org.atgrp.internal.getGroupAuth";

/// Default DID-document `#atproto_pds` propagation retry schedule (~5.5 seconds total).
pub const DEFAULT_DID_VERIFICATION_DELAYS: [Duration; 5] = [
    Duration::from_millis(0),
    Duration::from_millis(500),
    Duration::from_millis(1_000),
    Duration::from_millis(1_500),
    Duration::from_millis(2_500),
];

const MAX_RESPONSE_BYTES: u64 = 1024 * 1024;
const REQUEST_TIMEOUT: Duration = Duration::from_secs(30);

/// Configuration targeting one `group-host` deployment.
#[derive(Debug, Clone)]
pub struct GroupHostConfig {
    /// Canonical origin of the `group-host` (e.g., `https://groups.tidder.online`).
    pub host_origin: Url,
    /// Service DID of the `group-host` (e.g., `did:web:groups.tidder.online`).
    pub host_did: Did,
    /// Permits loopback HTTP host endpoints for local development/testing.
    pub allow_loopback: bool,
    /// Retry delays for verifying the newly provisioned group's DID document
    /// `#atproto_pds` endpoint before adopting its OAuth session.
    pub did_verification_delays: Vec<Duration>,
}

impl GroupHostConfig {
    /// Creates a validated configuration targeting `host_origin` and `host_did`.
    pub fn new(host_origin: Url, host_did: Did) -> Result<Self, GroupHostError> {
        let config = Self {
            host_origin,
            host_did,
            allow_loopback: false,
            did_verification_delays: DEFAULT_DID_VERIFICATION_DELAYS.to_vec(),
        };
        config.validate()?;
        Ok(config)
    }

    /// Creates a validated development configuration targeting a loopback HTTP
    /// `host_origin` (e.g., `http://127.0.0.1:8080`) for local testing.
    pub fn new_loopback(host_origin: Url, host_did: Did) -> Result<Self, GroupHostError> {
        let config = Self {
            host_origin,
            host_did,
            allow_loopback: true,
            did_verification_delays: DEFAULT_DID_VERIFICATION_DELAYS.to_vec(),
        };
        config.validate()?;
        Ok(config)
    }

    /// Permits explicit loopback HTTP host origins for local testing.
    #[must_use]
    pub const fn with_loopback_development(mut self, allow: bool) -> Self {
        self.allow_loopback = allow;
        self
    }

    /// Overrides the DID-document verification retry backoff schedule.
    #[must_use]
    pub fn with_did_verification_delays(mut self, delays: Vec<Duration>) -> Self {
        self.did_verification_delays = delays;
        self
    }

    fn validate(&self) -> Result<String, GroupHostError> {
        validate_url_with_development(&self.host_origin, self.allow_loopback)
            .map_err(|err| GroupHostError::InvalidConfig(err.to_string()))?;
        if !matches!(self.host_origin.scheme(), "https" | "http")
            || self.host_origin.query().is_some()
            || self.host_origin.fragment().is_some()
            || !self.host_origin.username().is_empty()
            || self.host_origin.password().is_some()
        {
            return Err(GroupHostError::InvalidConfig(
                "host_origin must be a canonical http(s) origin".to_owned(),
            ));
        }
        if self.did_verification_delays.is_empty() {
            return Err(GroupHostError::InvalidConfig(
                "did_verification_delays must contain at least one attempt".to_owned(),
            ));
        }
        Ok(canonical_origin(&self.host_origin))
    }
}

/// How an `org.atgrp.*` or `org.atgrp.internal.*` call authenticates the caller.
#[derive(Clone)]
pub enum GroupCallAuth {
    /// Routes the call through the caller's PDS with `atproto-proxy: <host-did>#atgrp`.
    ProxyViaPds(Box<XrpcClient>),
    /// Mints a short-lived `com.atproto.server.getServiceAuth` token for
    /// `aud = <host-did>#atgrp` and `lxm = <nsid>` from `member_did`'s OAuth
    /// session and sends the call directly to `host_origin`.
    DirectServiceAuth { member_did: Did },
    /// Sends an unauthenticated request directly to `host_origin` (useful for
    /// anonymous `getGroup` queries).
    Unauthenticated,
}

impl GroupCallAuth {
    /// Convenience constructor wrapping an [`XrpcClient`] in [`Self::ProxyViaPds`].
    #[must_use]
    pub fn proxy_via_pds(client: XrpcClient) -> Self {
        Self::ProxyViaPds(Box::new(client))
    }
}

impl fmt::Debug for GroupCallAuth {
    fn fmt(&self, f: &mut fmt::Formatter<'_>) -> fmt::Result {
        match self {
            Self::ProxyViaPds(_) => f.write_str("ProxyViaPds(..)"),
            Self::DirectServiceAuth { member_did } => f
                .debug_struct("DirectServiceAuth")
                .field("member_did", member_did)
                .finish(),
            Self::Unauthenticated => f.write_str("Unauthenticated"),
        }
    }
}

/// Input parameters for [`GroupHostClient::provision_group`].
#[derive(Debug, Clone)]
pub struct ProvisionGroupRequest {
    /// Full handle under the host's `HANDLE_DOMAIN` (e.g., `rust.groups.tidder.online`).
    pub handle: Handle,
    /// Human-readable group name (<= 64 graphemes / 640 bytes).
    pub display_name: String,
    /// Optional group description (<= 300 graphemes / 3000 bytes).
    pub description: Option<String>,
    /// Optional join policy (`open`, `approval`, or `invite`; host defaults to `approval`).
    pub join_policy: Option<JoinPolicy>,
    /// Whether `org.atgrp.meta` is publicly readable (`false` suppresses public `org.atgrp.declaration`).
    pub meta_public_read: Option<bool>,
    /// Additional co-admin steward DIDs alongside the founder.
    pub stewards: Vec<Did>,
    /// OAuth scope string requested for the group session (must include `atproto` and
    /// match tokens declared in the app's `client-metadata.json`).
    pub scope: String,
    /// Whether to select the newly adopted group DID as the store's current account.
    /// Defaults to `false` so provisioning preserves the founder's active session selection.
    pub select_as_current: bool,
}

impl ProvisionGroupRequest {
    /// Creates a minimal group-provisioning request with defaults for optional fields.
    #[must_use]
    pub fn new(handle: Handle, display_name: impl Into<String>, scope: impl Into<String>) -> Self {
        Self {
            handle,
            display_name: display_name.into(),
            description: None,
            join_policy: None,
            meta_public_read: None,
            stewards: Vec::new(),
            scope: scope.into(),
            select_as_current: false,
        }
    }
}

/// Result of a verified [`GroupHostClient::provision_group`] operation.
#[derive(Debug, Clone)]
pub struct ProvisionedGroup {
    pub did: Did,
    pub handle: Handle,
    pub meta: SpaceRef,
    pub members: SpaceRef,
    pub session: Session,
    pub granted_scopes: ScopeSet,
}

impl ProvisionedGroup {
    /// Returns whether the group's granted OAuth scope covers `required`,
    /// resolving `authority=self` to the group DID and supporting split scopes.
    #[must_use]
    pub fn covers_scopes(&self, required: &ScopeSet) -> bool {
        self.granted_scopes
            .covers_for_subject(required, self.did.as_str())
    }
}

/// A completed OAuth group session carrying the group DID (`session.did`) and
/// optional approving member DID (`session.member()`).
#[derive(Debug, Clone)]
pub struct GroupSession {
    pub session: Session,
    pub granted_scopes: ScopeSet,
}

impl GroupSession {
    /// Returns the group DID (`sub`).
    #[must_use]
    pub fn group_did(&self) -> &Did {
        &self.session.did
    }

    /// Returns the approving member DID (`member` claim), when provided by the host.
    #[must_use]
    pub fn approving_member_did(&self) -> Option<&str> {
        self.session.member()
    }

    /// Checks whether the granted scope covers `required` for this group DID
    /// (resolving `authority=self` and handling split management scopes).
    #[must_use]
    pub fn covers_scopes(&self, required: &ScopeSet) -> bool {
        self.granted_scopes
            .covers_for_subject(required, self.session.did.as_str())
    }
}

/// Response returned by `org.atgrp.internal.getGroup`.
#[derive(Debug, Clone, PartialEq, Deserialize, Serialize)]
#[serde(rename_all = "camelCase")]
pub struct GetGroupResponse {
    pub group: GroupViewDetailed,
    #[serde(default)]
    pub roles: Option<Vec<RoleView>>,
    #[serde(default)]
    pub bindings: Option<Vec<RoleBinding>>,
    #[serde(default)]
    pub spaces: Option<Vec<SpaceView>>,
    #[serde(default)]
    pub join_requests: Option<Vec<JoinRequest>>,
}

/// Response returned by `org.atgrp.internal.getActorGroups`.
#[derive(Debug, Clone, PartialEq, Deserialize, Serialize)]
#[serde(rename_all = "camelCase")]
pub struct GetActorGroupsResponse {
    #[serde(default)]
    pub cursor: Option<String>,
    pub groups: Vec<GroupViewBasic>,
}

/// Response returned by `org.atgrp.internal.listMembers`.
#[derive(Debug, Clone, PartialEq, Deserialize, Serialize)]
#[serde(rename_all = "camelCase")]
pub struct ListMembersResponse {
    #[serde(default)]
    pub cursor: Option<String>,
    pub members: Vec<MemberView>,
}

/// Query parameters for `org.atgrp.internal.listSpaceRecords`.
#[derive(Debug, Clone, PartialEq, Eq)]
pub struct ListSpaceRecordsParams {
    pub group: Did,
    pub space: SpaceRef,
    pub collection: Option<Nsid>,
    pub limit: Option<i64>,
    pub cursor: Option<String>,
    pub field: Option<String>,
    pub equals: Option<String>,
    pub uri: Option<AtUri>,
}

impl ListSpaceRecordsParams {
    #[must_use]
    pub const fn new(group: Did, space: SpaceRef) -> Self {
        Self {
            group,
            space,
            collection: None,
            limit: None,
            cursor: None,
            field: None,
            equals: None,
            uri: None,
        }
    }
}

/// One indexed space record entry returned by `org.atgrp.internal.listSpaceRecords`.
#[derive(Debug, Clone, PartialEq, Deserialize, Serialize)]
#[serde(rename_all = "camelCase")]
pub struct SpaceRecordEntry {
    pub uri: String,
    pub cid: Cid,
    pub repo: Did,
    pub value: Value,
    pub created_at: Datetime,
}

/// Response returned by `org.atgrp.internal.listSpaceRecords`.
#[derive(Debug, Clone, PartialEq, Deserialize, Serialize)]
#[serde(rename_all = "camelCase")]
pub struct ListSpaceRecordsResponse {
    pub records: Vec<SpaceRecordEntry>,
    #[serde(default)]
    pub cursor: Option<String>,
}

/// Response returned by `org.atgrp.internal.redeemAdmission`.
#[derive(Debug, Clone, PartialEq, Eq, Deserialize, Serialize)]
#[serde(rename_all = "camelCase")]
pub struct RedeemAdmissionResponse {
    pub issuer: Did,
}

/// Response returned by `org.atgrp.internal.getGroupAuth`.
#[derive(Clone, PartialEq, Deserialize, Serialize)]
#[serde(rename_all = "camelCase")]
pub struct GetGroupAuthResponse {
    pub did: Did,
    pub access_jwt: String,
    pub pds: String,
    pub collections: Vec<CollectionRef>,
    pub expires_at: Datetime,
    #[serde(default)]
    pub scope: Option<String>,
    #[serde(default)]
    pub repo_collections: Option<Vec<CollectionRef>>,
}

impl fmt::Debug for GetGroupAuthResponse {
    fn fmt(&self, f: &mut fmt::Formatter<'_>) -> fmt::Result {
        f.debug_struct("GetGroupAuthResponse")
            .field("did", &self.did)
            .field("pds", &self.pds)
            .field("expires_at", &self.expires_at)
            .field("scope", &self.scope)
            .finish_non_exhaustive()
    }
}

/// Client for provisioning, signing in as, inspecting, and participating in
/// Atmosphere Groups on a `group-host` instance.
pub struct GroupHostClient {
    config: GroupHostConfig,
    host_origin_str: String,
    host_service_ref: ServiceRef,
    oauth_client: Arc<OAuthClient>,
    identity_resolver: Arc<dyn OAuthIdentityResolver>,
    sleeper: Option<Arc<dyn Sleeper>>,
}

impl fmt::Debug for GroupHostClient {
    fn fmt(&self, f: &mut fmt::Formatter<'_>) -> fmt::Result {
        f.debug_struct("GroupHostClient")
            .field("host_origin", &self.host_origin_str)
            .field("host_did", &self.config.host_did)
            .field("allow_loopback", &self.config.allow_loopback)
            .finish_non_exhaustive()
    }
}

impl GroupHostClient {
    /// Creates a new [`GroupHostClient`] bound to `config`, `oauth_client`, and `identity_resolver`.
    pub fn new(
        config: GroupHostConfig,
        oauth_client: Arc<OAuthClient>,
        identity_resolver: Arc<dyn OAuthIdentityResolver>,
    ) -> Result<Self, GroupHostError> {
        let host_origin_str = config.validate()?;
        let host_service_ref = ServiceRef::parse(&format!(
            "{}#{GROUP_SERVICE_FRAGMENT}",
            config.host_did.as_str()
        ))
        .map_err(|err| GroupHostError::InvalidConfig(err.to_string()))?;

        Ok(Self {
            config,
            host_origin_str,
            host_service_ref,
            oauth_client,
            identity_resolver,
            sleeper: None,
        })
    }

    /// Overrides the async timer used between DID-document verification retries.
    #[must_use]
    pub fn with_sleeper(mut self, sleeper: Arc<dyn Sleeper>) -> Self {
        self.sleeper = Some(sleeper);
        self
    }

    /// Returns the canonical origin of the configured `group-host` (without trailing slash).
    #[must_use]
    pub fn host_origin(&self) -> &str {
        &self.host_origin_str
    }

    /// Returns the service DID of the configured `group-host`.
    #[must_use]
    pub const fn host_did(&self) -> &Did {
        &self.config.host_did
    }

    /// Returns `<host-did>#atgrp`, the service reference used for `atproto-proxy`
    /// headers and `getServiceAuth` `aud` claims.
    #[must_use]
    pub const fn host_service_ref(&self) -> &ServiceRef {
        &self.host_service_ref
    }

    /// Returns the `atproto-proxy` header value (`<host-did>#atgrp`).
    #[must_use]
    pub fn proxy_header(&self) -> String {
        self.host_service_ref.to_string()
    }

    /// Returns the `rpc:` OAuth scope required on a founder's personal session to
    /// call [`Self::provision_group`] against this host.
    #[must_use]
    pub fn provision_group_scope(&self) -> String {
        format!(
            "rpc:{PROVISION_GROUP_NSID}?aud={}%23{GROUP_SERVICE_FRAGMENT}",
            self.config.host_did.as_str()
        )
    }

    /// Returns a copy of `base` configured with `atproto-proxy: <host-did>#atgrp`.
    #[must_use]
    pub fn proxy_call_options(&self, mut base: CallOptions) -> CallOptions {
        base.proxy = Some(self.proxy_header());
        if self.config.allow_loopback {
            base.transport.allow_loopback = true;
        }
        base
    }

    /// Builds the console URL for a group (`<host-origin>/g/<handle>`).
    ///
    /// Note: `group-host`'s console resolves the route parameter as a handle, not a DID.
    pub fn console_group_url(&self, group_handle: &Handle) -> Result<Url, GroupHostError> {
        let mut url = self.config.host_origin.clone();
        url.set_path(&format!("/g/{}", group_handle.as_str()));
        url.set_query(None);
        url.set_fragment(None);
        Ok(url)
    }

    /// Provisions a new Atmosphere Group for `founder_did`, verifies the new
    /// group's DID document `#atproto_pds` endpoint with backoff (~5.5s default),
    /// and adopts the returned DPoP-bound OAuth session into [`OAuthClient`].
    ///
    /// Dual authentication per `group-host` v0.16.0:
    /// 1. Founder `Authorization: Bearer <service_auth>` (`aud = <host-did>#atgrp`,
    ///    `lxm = org.atgrp.internal.provisionGroup`).
    /// 2. Fresh ephemeral DPoP proof (NO `ath`, single `use_dpop_nonce` retry with
    ///    fresh `jti`) + optional confidential `clientAssertion` (fresh per attempt).
    ///
    /// On DID-doc `#atproto_pds` mismatch or verification timeout, the returned
    /// tokens are revoked and the ephemeral DPoP key is discarded.
    pub async fn provision_group(
        &self,
        founder_did: &Did,
        request: ProvisionGroupRequest,
    ) -> Result<ProvisionedGroup, GroupHostError> {
        let requested_scope = ScopeSet::parse(&request.scope)
            .map_err(|_| GroupHostError::InvalidRequest("malformed scope string".to_owned()))?;
        if !requested_scope.includes_atproto() {
            return Err(GroupHostError::InvalidRequest(
                "provisionGroup scope must include `atproto`".to_owned(),
            ));
        }
        if request.display_name.trim().is_empty() {
            return Err(GroupHostError::InvalidRequest(
                "display_name must not be empty".to_owned(),
            ));
        }

        let server = self
            .oauth_client
            .discover_pds_server(&self.config.host_origin)
            .await?;
        let ephemeral_key = self.oauth_client.create_ephemeral_dpop_key().await?;

        let response = match self
            .send_provision_group(founder_did, &request, server.issuer(), &ephemeral_key)
            .await
        {
            Ok(resp) => resp,
            Err(err) => {
                let _ = self
                    .oauth_client
                    .discard_ephemeral_dpop_key(ephemeral_key)
                    .await;
                return Err(err);
            }
        };

        if !response.status().is_success() {
            let _ = self
                .oauth_client
                .discard_ephemeral_dpop_key(ephemeral_key)
                .await;
            return Err(map_host_error(&response));
        }

        let output: WireProvisionOutput = match serde_json::from_slice(response.body()) {
            Ok(out) => out,
            Err(err) => {
                let _ = self
                    .oauth_client
                    .discard_ephemeral_dpop_key(ephemeral_key)
                    .await;
                return Err(GroupHostError::InvalidResponse(err.to_string()));
            }
        };
        let session_bytes = Bytes::copy_from_slice(output.session.get().as_bytes());
        if output.did == *founder_did {
            self.oauth_client
                .revoke_ephemeral_token_response(&server, &ephemeral_key, &session_bytes)
                .await;
            let _ = self
                .oauth_client
                .discard_ephemeral_dpop_key(ephemeral_key)
                .await;
            return Err(GroupHostError::InvalidResponse(
                "provisioned group DID must not equal founder DID".to_owned(),
            ));
        }

        if let Err(err) = self.verify_group_did_host(&output.did).await {
            self.oauth_client
                .revoke_ephemeral_token_response(&server, &ephemeral_key, &session_bytes)
                .await;
            let _ = self
                .oauth_client
                .discard_ephemeral_dpop_key(ephemeral_key)
                .await;
            return Err(err);
        }

        let session = self
            .oauth_client
            .adopt_oauth_session(
                ephemeral_key,
                AdoptedOAuthSession {
                    token_response_json: session_bytes,
                    expected_did: output.did.clone(),
                    expected_pds: self.config.host_origin.clone(),
                    handle: Some(request.handle.clone()),
                    select_as_current: request.select_as_current,
                },
            )
            .await?;

        let granted_scopes = ScopeSet::from_scope_string(session.scope());
        Ok(ProvisionedGroup {
            did: output.did,
            handle: request.handle,
            meta: output.meta,
            members: output.members,
            session,
            granted_scopes,
        })
    }

    async fn send_provision_group(
        &self,
        founder_did: &Did,
        request: &ProvisionGroupRequest,
        issuer: &str,
        ephemeral_key: &petrel::oauth::ProvisionedDpopKey,
    ) -> Result<http::Response<Bytes>, GroupHostError> {
        let target_url = self.xrpc_url(PROVISION_GROUP_NSID);
        let provision_nsid: Nsid = PROVISION_GROUP_NSID
            .parse()
            .map_err(|_| GroupHostError::InvalidConfig("invalid provisionGroup NSID".to_owned()))?;
        let stewards = (!request.stewards.is_empty()).then(|| {
            request
                .stewards
                .iter()
                .cloned()
                .map(AccountRef::new)
                .collect::<Vec<_>>()
        });

        let mut nonce: Option<String> = None;
        for attempt in 0..2 {
            let service_token = self
                .oauth_client
                .session_auth(founder_did.clone())
                .get_service_auth(
                    &self.host_service_ref,
                    Some(&provision_nsid),
                    Some(Duration::from_secs(60)),
                )
                .await?;
            let creds = self
                .oauth_client
                .mint_endpoint_credentials(
                    ephemeral_key,
                    &Method::POST,
                    &target_url,
                    issuer,
                    nonce.as_deref(),
                )
                .await?;
            let wire = WireProvisionInput {
                handle: &request.handle,
                display_name: &request.display_name,
                description: request.description.as_deref(),
                join_policy: request.join_policy.as_ref(),
                meta_public_read: request.meta_public_read,
                stewards: stewards.clone(),
                scope: &request.scope,
                client_id: &creds.client_id,
                client_assertion_type: creds.client_assertion_type,
                client_assertion: creds.client_assertion.as_deref().map(String::as_str),
            };
            let body = Bytes::from(
                serde_json::to_vec(&wire)
                    .map_err(|err| GroupHostError::InvalidRequest(err.to_string()))?,
            );
            let mut dpop_header = HeaderValue::from_str(&creds.dpop_proof).map_err(|_| {
                GroupHostError::InvalidRequest("invalid DPoP header value".to_owned())
            })?;
            dpop_header.set_sensitive(true);
            let auth_header = service_token.authorization_header_value()?;
            let http_req = Request::post(target_url.as_str())
                .header(header::CONTENT_TYPE, "application/json")
                .header(header::ACCEPT, "application/json")
                .header(header::AUTHORIZATION, auth_header)
                .header("dpop", dpop_header)
                .body(body)
                .map_err(|err| GroupHostError::InvalidRequest(err.to_string()))?;

            let response = send_with_redirects(
                self.oauth_client.transport().as_ref(),
                http_req,
                &self.send_options(false),
                RedirectPolicy::Never,
            )
            .await?;

            let fresh_nonce = dpop_nonce_header(response.headers())
                .ok()
                .flatten()
                .map(str::to_owned);
            if attempt == 0
                && is_dpop_nonce_challenge(&response)
                && let Some(next_nonce) = fresh_nonce
            {
                nonce = Some(next_nonce);
                continue;
            }
            return Ok(response);
        }
        Err(GroupHostError::NonceRetryExhausted)
    }

    /// Starts an interactive OAuth sign-in flow against this group host.
    ///
    /// Pass `group_hint = Some(&id)` to preselect a specific group handle or DID,
    /// or `None` to let the host console present all groups where the member holds a role.
    pub async fn sign_in_as_group(
        &self,
        group_hint: Option<&AtIdentifier>,
        options: OAuthStartOptions<'_>,
    ) -> Result<PendingOAuthFlow, GroupHostError> {
        let target = match group_hint {
            Some(identifier) => OAuthTarget::Identifier(identifier.clone()),
            None => OAuthTarget::Server(self.config.host_origin.clone()),
        };
        Ok(self
            .oauth_client
            .start_authorization_with_options(target, options)
            .await?)
    }

    /// Completes an interactive OAuth callback for a group session, preserving
    /// the host's `member` claim on [`Session`].
    pub async fn complete_group_sign_in(
        &self,
        callback: &Url,
    ) -> Result<GroupSession, GroupHostError> {
        let session = self.oauth_client.complete_authorization(callback).await?;
        let granted_scopes = ScopeSet::from_scope_string(session.scope());
        Ok(GroupSession {
            session,
            granted_scopes,
        })
    }

    /// Completes an interactive OAuth callback and verifies split-scope coverage
    /// against `required_scopes` (resolving `authority=self` to the group DID).
    ///
    /// If the host narrowed the grant below `required_scopes`, the partial
    /// session is logged out / revoked and [`GroupHostError::InsufficientGroupScopes`]
    /// is returned.
    pub async fn complete_group_sign_in_requiring_scopes(
        &self,
        callback: &Url,
        required_scopes: &ScopeSet,
    ) -> Result<GroupSession, GroupHostError> {
        let group_session = self.complete_group_sign_in(callback).await?;
        if !group_session.covers_scopes(required_scopes) {
            let did = group_session.session.did.clone();
            let _ = self.oauth_client.logout(&did).await;
            return Err(GroupHostError::InsufficientGroupScopes { did });
        }
        Ok(group_session)
    }

    /// Calls `org.atgrp.internal.getGroup`.
    pub async fn get_group(
        &self,
        auth: &GroupCallAuth,
        group: &Did,
    ) -> Result<GetGroupResponse, GroupHostError> {
        self.call_query(auth, GET_GROUP_NSID, &[("group", group.as_str())])
            .await
    }

    /// Calls `org.atgrp.internal.getActorGroups`.
    pub async fn get_actor_groups(
        &self,
        auth: &GroupCallAuth,
        actor: &AtIdentifier,
        limit: Option<i64>,
        cursor: Option<&str>,
    ) -> Result<GetActorGroupsResponse, GroupHostError> {
        let mut params = vec![("actor", actor.as_str().to_owned())];
        if let Some(limit) = limit {
            params.push(("limit", limit.to_string()));
        }
        if let Some(cursor) = cursor {
            params.push(("cursor", cursor.to_owned()));
        }
        let pairs: Vec<(&str, &str)> = params.iter().map(|(k, v)| (*k, v.as_str())).collect();
        self.call_query(auth, GET_ACTOR_GROUPS_NSID, &pairs).await
    }

    /// Calls `org.atgrp.internal.listMembers`.
    pub async fn list_members(
        &self,
        auth: &GroupCallAuth,
        group: &Did,
        q: Option<&str>,
        limit: Option<i64>,
        cursor: Option<&str>,
    ) -> Result<ListMembersResponse, GroupHostError> {
        let mut params = vec![("group", group.as_str().to_owned())];
        if let Some(q) = q {
            params.push(("q", q.to_owned()));
        }
        if let Some(limit) = limit {
            params.push(("limit", limit.to_string()));
        }
        if let Some(cursor) = cursor {
            params.push(("cursor", cursor.to_owned()));
        }
        let pairs: Vec<(&str, &str)> = params.iter().map(|(k, v)| (*k, v.as_str())).collect();
        self.call_query(auth, LIST_MEMBERS_NSID, &pairs).await
    }

    /// Calls `org.atgrp.internal.listSpaceRecords`.
    pub async fn list_space_records(
        &self,
        auth: &GroupCallAuth,
        params: &ListSpaceRecordsParams,
    ) -> Result<ListSpaceRecordsResponse, GroupHostError> {
        let mut query = vec![
            ("group", params.group.as_str().to_owned()),
            ("space", params.space.to_string()),
        ];
        if let Some(ref collection) = params.collection {
            query.push(("collection", collection.as_str().to_owned()));
        }
        if let Some(limit) = params.limit {
            query.push(("limit", limit.to_string()));
        }
        if let Some(ref cursor) = params.cursor {
            query.push(("cursor", cursor.clone()));
        }
        if let Some(ref field) = params.field {
            query.push(("field", field.clone()));
        }
        if let Some(ref equals) = params.equals {
            query.push(("equals", equals.clone()));
        }
        if let Some(ref uri) = params.uri {
            query.push(("uri", uri.as_str().to_owned()));
        }
        let pairs: Vec<(&str, &str)> = query.iter().map(|(k, v)| (*k, v.as_str())).collect();
        self.call_query(auth, LIST_SPACE_RECORDS_NSID, &pairs).await
    }

    /// Calls `org.atgrp.internal.redeemAdmission` to redeem an app-signed founder admission.
    pub async fn redeem_admission(
        &self,
        auth: &GroupCallAuth,
        admission_token: &str,
    ) -> Result<RedeemAdmissionResponse, GroupHostError> {
        #[derive(Serialize)]
        struct Input<'a> {
            token: &'a str,
        }
        self.call_procedure(
            auth,
            REDEEM_ADMISSION_NSID,
            &Input {
                token: admission_token,
            },
        )
        .await
    }

    /// Calls `org.atgrp.internal.getGroupAuth` directly against the group host with
    /// founder/member `getServiceAuth` AND a fresh DPoP proof bound to `dpop_key`
    /// (retrying once on `use_dpop_nonce`).
    pub async fn get_group_auth(
        &self,
        member_did: &Did,
        group: &Did,
        space: &SpaceRef,
        dpop_key: &dyn DpopSigner,
    ) -> Result<GetGroupAuthResponse, GroupHostError> {
        #[derive(Serialize)]
        struct Input<'a> {
            group: &'a Did,
            space: &'a SpaceRef,
        }

        let target_url = self.xrpc_url(GET_GROUP_AUTH_NSID);
        let nsid: Nsid = GET_GROUP_AUTH_NSID
            .parse()
            .map_err(|_| GroupHostError::InvalidConfig("invalid getGroupAuth NSID".to_owned()))?;
        let body = Bytes::from(
            serde_json::to_vec(&Input { group, space })
                .map_err(|err| GroupHostError::InvalidRequest(err.to_string()))?,
        );

        let mut nonce: Option<String> = None;
        for attempt in 0..2 {
            let service_token = self
                .oauth_client
                .session_auth(member_did.clone())
                .get_service_auth(
                    &self.host_service_ref,
                    Some(&nsid),
                    Some(Duration::from_secs(60)),
                )
                .await?;
            let now = unix_now()?;
            let proof = dpop_proof(
                dpop_key,
                &Method::POST,
                &target_url,
                now,
                None,
                nonce.as_deref(),
            )
            .await
            .map_err(|err| GroupHostError::InvalidRequest(err.to_string()))?;
            let mut dpop_header = HeaderValue::from_str(&proof)
                .map_err(|_| GroupHostError::InvalidRequest("invalid DPoP header".to_owned()))?;
            dpop_header.set_sensitive(true);
            let auth_header = service_token.authorization_header_value()?;

            let req = Request::post(target_url.as_str())
                .header(header::CONTENT_TYPE, "application/json")
                .header(header::ACCEPT, "application/json")
                .header(header::AUTHORIZATION, auth_header)
                .header("dpop", dpop_header)
                .body(body.clone())
                .map_err(|err| GroupHostError::InvalidRequest(err.to_string()))?;

            let response = send_with_redirects(
                self.oauth_client.transport().as_ref(),
                req,
                &self.send_options(false),
                RedirectPolicy::Never,
            )
            .await?;

            let fresh_nonce = dpop_nonce_header(response.headers())
                .ok()
                .flatten()
                .map(str::to_owned);
            if attempt == 0
                && is_dpop_nonce_challenge(&response)
                && let Some(next_nonce) = fresh_nonce
            {
                nonce = Some(next_nonce);
                continue;
            }
            if !response.status().is_success() {
                return Err(map_host_error(&response));
            }
            return serde_json::from_slice(response.body())
                .map_err(|err| GroupHostError::InvalidResponse(err.to_string()));
        }

        Err(GroupHostError::NonceRetryExhausted)
    }

    /// Calls public spec `org.atgrp.requestJoin`.
    pub async fn request_join(
        &self,
        auth: &GroupCallAuth,
        group: &Did,
        invite: Option<AtUri>,
        message: Option<String>,
    ) -> Result<request_join::Output, GroupHostError> {
        let mut input = request_join::Input::new(group.clone());
        input.invite = invite;
        input.message = message;
        self.call_procedure(auth, request_join::NSID, &input).await
    }

    /// Calls public spec `org.atgrp.cancelJoinRequest`.
    pub async fn cancel_join_request(
        &self,
        auth: &GroupCallAuth,
        group: &Did,
    ) -> Result<(), GroupHostError> {
        let input = cancel_join_request::Input::new(group.clone());
        self.call_procedure_empty(auth, cancel_join_request::NSID, &input)
            .await
    }

    /// Calls public spec `org.atgrp.leaveGroup`.
    pub async fn leave_group(
        &self,
        auth: &GroupCallAuth,
        group: &Did,
    ) -> Result<(), GroupHostError> {
        let input = leave_group::Input::new(group.clone());
        self.call_procedure_empty(auth, leave_group::NSID, &input)
            .await
    }

    async fn verify_group_did_host(&self, group_did: &Did) -> Result<(), GroupHostError> {
        let identifier = AtIdentifier::Did(group_did.clone());
        for delay in &self.config.did_verification_delays {
            if !delay.is_zero() {
                self.sleep(*delay).await;
            }
            if let Ok(identity) = self
                .identity_resolver
                .resolve_identity(&identifier, true)
                .await
            {
                let actual_origin = canonical_origin(&identity.pds);
                if identity.did == *group_did && actual_origin == self.host_origin_str {
                    return Ok(());
                }
                return Err(GroupHostError::DidHostMismatch {
                    did: group_did.clone(),
                    expected_pds: self.host_origin_str.clone(),
                    actual_pds: actual_origin,
                });
            }
        }
        Err(GroupHostError::DidVerificationTimeout {
            did: group_did.clone(),
        })
    }

    async fn sleep(&self, duration: Duration) {
        if let Some(ref sleeper) = self.sleeper {
            sleeper.sleep(duration).await;
            return;
        }
        #[cfg(any(
            all(not(target_arch = "wasm32"), feature = "native"),
            all(target_arch = "wasm32", feature = "wasm")
        ))]
        petrel::rt::sleep(duration).await;
        #[cfg(not(any(
            all(not(target_arch = "wasm32"), feature = "native"),
            all(target_arch = "wasm32", feature = "wasm")
        )))]
        let _ = duration;
    }

    async fn call_query<O: DeserializeOwned>(
        &self,
        auth: &GroupCallAuth,
        nsid: &str,
        params: &[(&str, &str)],
    ) -> Result<O, GroupHostError> {
        let body = match auth {
            GroupCallAuth::ProxyViaPds(xrpc) => {
                let options = self.proxy_call_options(CallOptions::default());
                let response = xrpc
                    .exchange(Method::GET, nsid, params.iter().copied(), None, &options)
                    .await
                    .map_err(map_xrpc_client_error)?;
                if !response.status().is_success() {
                    return Err(map_host_error(&response));
                }
                response.into_body()
            }
            GroupCallAuth::DirectServiceAuth { member_did } => {
                let response = self
                    .send_direct(Method::GET, nsid, params, None, Some(member_did))
                    .await?;
                if !response.status().is_success() {
                    return Err(map_host_error(&response));
                }
                response.into_body()
            }
            GroupCallAuth::Unauthenticated => {
                let response = self
                    .send_direct(Method::GET, nsid, params, None, None)
                    .await?;
                if !response.status().is_success() {
                    return Err(map_host_error(&response));
                }
                response.into_body()
            }
        };
        serde_json::from_slice(&body)
            .map_err(|err| GroupHostError::InvalidResponse(err.to_string()))
    }

    async fn call_procedure<I: Serialize, O: DeserializeOwned>(
        &self,
        auth: &GroupCallAuth,
        nsid: &str,
        input: &I,
    ) -> Result<O, GroupHostError> {
        let payload = Bytes::from(
            serde_json::to_vec(input)
                .map_err(|err| GroupHostError::InvalidRequest(err.to_string()))?,
        );
        let body = self.send_procedure_raw(auth, nsid, payload).await?;
        serde_json::from_slice(&body)
            .map_err(|err| GroupHostError::InvalidResponse(err.to_string()))
    }

    async fn call_procedure_empty<I: Serialize>(
        &self,
        auth: &GroupCallAuth,
        nsid: &str,
        input: &I,
    ) -> Result<(), GroupHostError> {
        let payload = Bytes::from(
            serde_json::to_vec(input)
                .map_err(|err| GroupHostError::InvalidRequest(err.to_string()))?,
        );
        let _ = self.send_procedure_raw(auth, nsid, payload).await?;
        Ok(())
    }

    async fn send_procedure_raw(
        &self,
        auth: &GroupCallAuth,
        nsid: &str,
        payload: Bytes,
    ) -> Result<Bytes, GroupHostError> {
        match auth {
            GroupCallAuth::ProxyViaPds(xrpc) => {
                let options = self.proxy_call_options(CallOptions::default());
                let response = xrpc
                    .exchange(
                        Method::POST,
                        nsid,
                        std::iter::empty::<(&str, &str)>(),
                        Some(XrpcBody::json(payload)),
                        &options,
                    )
                    .await
                    .map_err(map_xrpc_client_error)?;
                if !response.status().is_success() {
                    return Err(map_host_error(&response));
                }
                Ok(response.into_body())
            }
            GroupCallAuth::DirectServiceAuth { member_did } => {
                let response = self
                    .send_direct(Method::POST, nsid, &[], Some(payload), Some(member_did))
                    .await?;
                if !response.status().is_success() {
                    return Err(map_host_error(&response));
                }
                Ok(response.into_body())
            }
            GroupCallAuth::Unauthenticated => Err(GroupHostError::InvalidRequest(format!(
                "{nsid} requires authentication"
            ))),
        }
    }

    async fn send_direct(
        &self,
        method: Method,
        nsid: &str,
        params: &[(&str, &str)],
        body: Option<Bytes>,
        member_did: Option<&Did>,
    ) -> Result<Response<Bytes>, GroupHostError> {
        let mut url = self.xrpc_url(nsid);
        if !params.is_empty() {
            let mut pairs = url.query_pairs_mut();
            for (k, v) in params {
                pairs.append_pair(k, v);
            }
        }

        let mut headers = HeaderMap::new();
        headers.insert(header::ACCEPT, HeaderValue::from_static("application/json"));
        if body.is_some() {
            headers.insert(
                header::CONTENT_TYPE,
                HeaderValue::from_static("application/json"),
            );
        }
        let anonymous = member_did.is_none();
        if let Some(did) = member_did {
            let parsed_nsid: Nsid = nsid
                .parse()
                .map_err(|_| GroupHostError::InvalidRequest(format!("invalid NSID: {nsid}")))?;
            let service_token = self
                .oauth_client
                .session_auth(did.clone())
                .get_service_auth(
                    &self.host_service_ref,
                    Some(&parsed_nsid),
                    Some(Duration::from_secs(60)),
                )
                .await?;
            headers.insert(
                header::AUTHORIZATION,
                service_token.authorization_header_value()?,
            );
        }

        let mut builder = Request::builder().method(method).uri(url.as_str());
        if let Some(map) = builder.headers_mut() {
            *map = headers;
        }
        let req = builder
            .body(body.unwrap_or_default())
            .map_err(|err| GroupHostError::InvalidRequest(err.to_string()))?;

        Ok(send_with_redirects(
            self.oauth_client.transport().as_ref(),
            req,
            &self.send_options(anonymous),
            RedirectPolicy::Never,
        )
        .await?)
    }

    fn xrpc_url(&self, nsid: &str) -> Url {
        let mut url = self.config.host_origin.clone();
        url.set_path(&format!("/xrpc/{nsid}"));
        url.set_query(None);
        url.set_fragment(None);
        url
    }

    fn send_options(&self, anonymous: bool) -> SendOptions {
        let mut options = SendOptions::new();
        options.timeout = Some(REQUEST_TIMEOUT);
        options.max_response_bytes = Some(MAX_RESPONSE_BYTES);
        options.allow_loopback = self.config.allow_loopback;
        options.anonymous = anonymous;
        options
    }
}

#[derive(Serialize)]
#[serde(rename_all = "camelCase")]
struct WireProvisionInput<'a> {
    handle: &'a Handle,
    display_name: &'a str,
    #[serde(skip_serializing_if = "Option::is_none")]
    description: Option<&'a str>,
    #[serde(skip_serializing_if = "Option::is_none")]
    join_policy: Option<&'a JoinPolicy>,
    #[serde(skip_serializing_if = "Option::is_none")]
    meta_public_read: Option<bool>,
    #[serde(skip_serializing_if = "Option::is_none")]
    stewards: Option<Vec<AccountRef>>,
    scope: &'a str,
    client_id: &'a str,
    #[serde(skip_serializing_if = "Option::is_none")]
    client_assertion_type: Option<&'static str>,
    #[serde(skip_serializing_if = "Option::is_none")]
    client_assertion: Option<&'a str>,
}

#[derive(Deserialize)]
struct WireProvisionOutput {
    did: Did,
    meta: SpaceRef,
    members: SpaceRef,
    session: Box<serde_json::value::RawValue>,
}

fn canonical_origin(url: &Url) -> String {
    url.origin().ascii_serialization()
}

fn unix_now() -> Result<u64, GroupHostError> {
    SystemTime::now()
        .duration_since(UNIX_EPOCH)
        .map(|d| d.as_secs())
        .map_err(|_| GroupHostError::InvalidRequest("system clock before unix epoch".to_owned()))
}

fn map_xrpc_client_error(err: petrel::xrpc::Error) -> GroupHostError {
    match err {
        petrel::xrpc::Error::Auth(petrel::xrpc::AuthError::AccountStatus(status)) => {
            GroupHostError::AccountStatus(status)
        }
        petrel::xrpc::Error::Transport(transport) => GroupHostError::Transport(transport),
        petrel::xrpc::Error::MaxRetries => GroupHostError::NonceRetryExhausted,
        other => GroupHostError::InvalidResponse(other.to_string()),
    }
}

fn map_host_error(response: &Response<Bytes>) -> GroupHostError {
    if let Some(status_err) = AccountStatusError::from_xrpc_body(response.body()) {
        return GroupHostError::AccountStatus(status_err);
    }
    if is_dpop_nonce_challenge(response) {
        return GroupHostError::NonceRetryExhausted;
    }
    let status = response.status();
    if let Some(parsed) = XrpcErrorBody::parse(response.body()) {
        return match parsed.error.as_str() {
            "NotAllowed" => GroupHostError::NotAllowed(parsed.message),
            "UntrustedApp" => GroupHostError::UntrustedApp(parsed.message),
            "InvalidScope" => GroupHostError::InvalidScope(parsed.message),
            "HandleTaken" => GroupHostError::HandleTaken(parsed.message),
            "InvalidHandle" => GroupHostError::InvalidHandle(parsed.message),
            _ => GroupHostError::HostError {
                status: status.as_u16(),
                code: parsed.error,
                message: parsed.message,
            },
        };
    }
    GroupHostError::HostError {
        status: status.as_u16(),
        code: status
            .canonical_reason()
            .unwrap_or("UnknownError")
            .to_owned(),
        message: None,
    }
}

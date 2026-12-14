//! Optional ATProto OAuth Authorization Server Device-Delegation Extension
//! (`atproto_device_delegation_endpoint` +
//! `urn:atproto:params:oauth:grant-type:device-delegation`).
//!
//! Strictly decoupled from any application-level E2EE layer: only OAuth
//! metadata and the new device's public DPoP key thumbprint (`jkt`) ever
//! traverse the Authorization Server.

use std::fmt;

use bytes::Bytes;
use http::{Response, StatusCode, header::RETRY_AFTER};
use petrel_core::{AtIdentifier, Did};
use petrel_oauth_scopes::ScopeSet;
use serde::{Deserialize, Serialize};
use zeroize::{Zeroize, Zeroizing};

use crate::crypto::{
    CryptoError, DpopSigner, SoftwareDpopSigner, base64url, decode_base64url, random_bytes,
};

use super::{
    OAuthClient, OAuthError, Session, SessionRecord,
    client::{TokenResponse, require_success},
    dpop::{is_refreshable_token_rejection, oauth_error_code, use_dpop_nonce},
    metadata::{
        DEVICE_DELEGATION_GRANT_TYPE, ValidatedAuthorizationServer, endpoint_url, origin,
        require_canonical_origin,
    },
    models::Account,
    protocol::{AsEndpoint, unix_now},
    refresh::RefreshState,
};

/// Maximum UTF-8 byte length for the optional `device_label` display hint.
pub const MAX_DEVICE_LABEL_BYTES: usize = 128;

/// Returns `true` if `jkt` is an unpadded 43-character base64url string
/// decoding to a 32-byte RFC 7638 SHA-256 JWK thumbprint.
#[must_use]
pub fn is_valid_dpop_jkt(jkt: &str) -> bool {
    jkt.len() == 43
        && jkt
            .bytes()
            .all(|byte| byte.is_ascii_alphanumeric() || matches!(byte, b'-' | b'_'))
        && decode_base64url(jkt, 64).is_ok_and(|bytes| bytes.len() == 32)
}

/// Returns `true` if `label` is a valid non-authoritative `device_label` hint
/// (<= 128 UTF-8 bytes, no ASCII control characters).
#[must_use]
pub fn is_valid_device_label(label: &str) -> bool {
    label.len() <= MAX_DEVICE_LABEL_BYTES && label.bytes().all(|byte| byte >= 0x20 && byte != 0x7F)
}

/// Standalone pre-login ES256 (P-256) DPoP keypair and its 43-character RFC 7638
/// `jkt` thumbprint.
///
/// Use [`Self::generate`] when creating a QR offer before constructing an
/// [`OAuthClient`], or prefer [`OAuthClient::prepare_device_delegation_key`] when
/// using a custom / non-extractable [`super::DpopKeyStore`] (such as browser WebCrypto).
#[derive(Clone)]
pub struct EphemeralDpopKey {
    secret: Zeroizing<[u8; 32]>,
    jkt: String,
}

impl fmt::Debug for EphemeralDpopKey {
    fn fmt(&self, f: &mut fmt::Formatter<'_>) -> fmt::Result {
        f.debug_struct("EphemeralDpopKey")
            .field("jkt", &self.jkt)
            .finish_non_exhaustive()
    }
}

impl PartialEq for EphemeralDpopKey {
    fn eq(&self, other: &Self) -> bool {
        self.jkt == other.jkt && *self.secret == *other.secret
    }
}

impl Eq for EphemeralDpopKey {}

impl EphemeralDpopKey {
    /// Generates a fresh P-256 DPoP keypair and computes its RFC 7638 `jkt`.
    pub fn generate() -> Result<Self, CryptoError> {
        let signer = SoftwareDpopSigner::generate()?;
        let jkt = signer.public_jwk().thumbprint()?;
        Ok(Self {
            secret: signer.to_bytes(),
            jkt,
        })
    }

    /// Reconstructs an [`EphemeralDpopKey`] from a raw 32-byte P-256 private scalar.
    pub fn from_bytes(bytes: &[u8; 32]) -> Result<Self, CryptoError> {
        let signer = SoftwareDpopSigner::from_bytes(bytes)?;
        let jkt = signer.public_jwk().thumbprint()?;
        Ok(Self {
            secret: signer.to_bytes(),
            jkt,
        })
    }

    /// 43-character unpadded base64url SHA-256 JWK thumbprint (RFC 7638).
    #[must_use]
    pub fn jkt(&self) -> &str {
        &self.jkt
    }

    /// Returns a copy of the 32-byte P-256 private scalar wrapped in [`Zeroizing`].
    #[must_use]
    pub fn to_bytes(&self) -> Zeroizing<[u8; 32]> {
        Zeroizing::new(*self.secret)
    }

    /// Constructs a [`SoftwareDpopSigner`] for signing DPoP proofs.
    pub fn signer(&self) -> Result<SoftwareDpopSigner, CryptoError> {
        SoftwareDpopSigner::from_bytes(&self.secret)
    }
}

/// Handle to an ephemeral DPoP keypair already created in [`OAuthClient`]'s
/// [`super::DpopKeyStore`]. Works identically on native software stores and
/// non-extractable browser `WebCryptoKeyStore` backends.
#[derive(Clone, Debug, Eq, PartialEq)]
pub struct PreparedDeviceDelegationKey {
    pub key_id: String,
    pub jkt: String,
}

/// Parameters for `POST <atproto_device_delegation_endpoint>`.
#[derive(Clone, Copy, Debug)]
pub struct DeviceDelegationRequest<'a> {
    /// 43-character base64url RFC 7638 SHA-256 thumbprint of the new device's DPoP key.
    pub jkt: &'a str,
    /// Space-delimited OAuth scopes (subset of delegator's granted scopes; defaults to
    /// the delegating session's granted scopes if `None`).
    pub scope: Option<&'a str>,
    /// Optional explicit `client_id` (must match the delegating session on same-client ASes).
    pub client_id: Option<&'a str>,
    /// Optional non-authoritative UTF-8 display label (<= 128 UTF-8 bytes) for audit logs.
    pub device_label: Option<&'a str>,
}

/// Response from `POST <atproto_device_delegation_endpoint>`.
#[derive(Clone, Debug, Eq, PartialEq, Deserialize, Serialize)]
pub struct DeviceDelegationResponse {
    pub code: String,
    pub expires_in: u64,
    pub scope: String,
    pub jkt: String,
    pub issuer: String,
    pub token_endpoint: String,
}

impl Drop for DeviceDelegationResponse {
    fn drop(&mut self) {
        self.code.zeroize();
    }
}

/// Optional binding checks when redeeming a delegated code on a New Device.
#[derive(Clone, Copy, Debug, Default)]
pub struct RedeemDeviceDelegationOptions<'a> {
    /// Expected `/oauth/token` URL from the handoff bundle; verified against validated AS metadata.
    pub token_endpoint: Option<&'a str>,
    /// Expected `client_id`; verified against this client's configured `client_id`.
    pub client_id: Option<&'a str>,
    /// Expected account DID; if set, token response `sub` must match.
    pub expected_did: Option<&'a Did>,
}

#[derive(Serialize)]
struct WireDeviceDelegationBody<'a> {
    jkt: &'a str,
    scope: &'a str,
    #[serde(skip_serializing_if = "Option::is_none")]
    client_id: Option<&'a str>,
    #[serde(skip_serializing_if = "Option::is_none")]
    device_label: Option<&'a str>,
}

impl OAuthClient {
    /// Generates a fresh ephemeral DPoP keypair in the configured [`super::DpopKeyStore`]
    /// and returns its opaque `key_id` + 43-character RFC 7638 `jkt` thumbprint.
    pub async fn prepare_device_delegation_key(
        &self,
    ) -> Result<PreparedDeviceDelegationKey, OAuthError> {
        let key_id = base64url(&random_bytes::<32>()?);
        let signer = self.keys.create(&key_id).await?;
        let jkt = match signer.public_jwk().thumbprint() {
            Ok(jkt) => jkt,
            Err(err) => {
                let _ = self.keys.delete(&key_id).await;
                return Err(err.into());
            }
        };
        Ok(PreparedDeviceDelegationKey { key_id, jkt })
    }

    /// Discards an unused prepared device-delegation key (e.g. if the user cancels QR login).
    pub async fn discard_device_delegation_key(
        &self,
        key: &PreparedDeviceDelegationKey,
    ) -> Result<(), OAuthError> {
        self.protocol.nonces.clear_key(&key.jkt);
        self.keys.delete(&key.key_id).await?;
        Ok(())
    }

    /// Returns `true` if the Authorization Server governing `did` advertises
    /// optional ATProto OAuth device-delegation support.
    pub async fn supports_device_delegation(&self, did: &Did) -> Result<bool, OAuthError> {
        let record = self
            .session_record(did)
            .await?
            .ok_or_else(|| self.missing_session(did))?;
        let server = self.resolve_server_for_delegation(&record.account).await?;
        Ok(server.supports_device_delegation())
    }

    /// Requests a single-use, 60-second delegated authorization code bound to
    /// `request.jkt` from the signed-in account's Authorization Server.
    ///
    /// Returns [`OAuthError::DeviceDelegationUnsupported`] without sending a POST
    /// if the Authorization Server does not advertise device-delegation support.
    pub async fn request_device_delegation(
        &self,
        did: &Did,
        request: DeviceDelegationRequest<'_>,
    ) -> Result<DeviceDelegationResponse, OAuthError> {
        if !is_valid_dpop_jkt(request.jkt) {
            return Err(OAuthError::InvalidRequest);
        }
        if let Some(label) = request.device_label
            && !is_valid_device_label(label)
        {
            return Err(OAuthError::InvalidRequest);
        }
        if let Some(client_id) = request.client_id
            && (client_id.len() > 4_096 || endpoint_url(client_id).is_none())
        {
            return Err(OAuthError::ClientId);
        }

        let mut record = self
            .session_record(did)
            .await?
            .ok_or_else(|| self.missing_session(did))?;

        let requested_scope_owned: String;
        let requested_scope = if let Some(scope) = request.scope {
            scope.trim()
        } else {
            requested_scope_owned = record.session.scope().to_owned();
            requested_scope_owned.trim()
        };
        let parsed_scope = ScopeSet::parse(requested_scope).map_err(|_| OAuthError::Scope)?;
        if !parsed_scope.includes_atproto() {
            return Err(OAuthError::Scope);
        }

        let server = self.resolve_server_for_delegation(&record.account).await?;
        let endpoint = server
            .device_delegation_endpoint()
            .ok_or(OAuthError::DeviceDelegationUnsupported)?
            .clone();

        let body_bytes = Bytes::from(
            serde_json::to_vec(&WireDeviceDelegationBody {
                jkt: request.jkt,
                scope: requested_scope,
                client_id: request.client_id,
                device_label: request.device_label,
            })
            .map_err(|_| OAuthError::InvalidRequest)?,
        );

        let mut retried_refresh = false;
        loop {
            let key = self
                .bound_key(&record.dpop_key_id, &record.dpop_jkt)
                .await?;
            let response = self
                .protocol
                .send_device_delegation_request(
                    &endpoint,
                    record.session.access_token(),
                    body_bytes.clone(),
                    &*key,
                )
                .await?;

            if response.status() == StatusCode::UNAUTHORIZED
                && !retried_refresh
                && record.session.refresh_token().is_some()
                && is_refreshable_token_rejection(&response, oauth_error_code(response.body()))
            {
                retried_refresh = true;
                self.refresh(did, true).await?;
                record = self
                    .session_record(did)
                    .await?
                    .ok_or_else(|| self.missing_session(did))?;
                continue;
            }

            if response.status() == StatusCode::CREATED || response.status() == StatusCode::OK {
                let decoded: DeviceDelegationResponse = serde_json::from_slice(response.body())
                    .map_err(|_| OAuthError::InvalidResponse)?;
                let valid_code = !decoded.code.is_empty()
                    && decoded.code.bytes().all(|b| (0x21..=0x7E).contains(&b));
                let returned_scope_ok =
                    ScopeSet::parse(&decoded.scope).is_ok_and(|set| set.includes_atproto());
                let returned_token_endpoint_ok = endpoint_url(&decoded.token_endpoint)
                    .is_some_and(|parsed| same_endpoint(&parsed, server.token_endpoint()));
                if !valid_code
                    || decoded.expires_in == 0
                    || decoded.jkt != request.jkt
                    || decoded.issuer != server.issuer()
                    || !returned_token_endpoint_ok
                    || !returned_scope_ok
                {
                    return Err(OAuthError::InvalidResponse);
                }
                return Ok(decoded);
            }

            return Err(map_delegation_error(&response));
        }
    }

    /// Redeems a single-use device-delegation code directly at the Authorization
    /// Server's `/oauth/token` endpoint using a key prepared via
    /// [`Self::prepare_device_delegation_key`], verifies the live DID -> PDS -> AS
    /// binding, and persists the resulting independent OAuth session.
    pub async fn redeem_device_delegation(
        &self,
        code: &str,
        issuer: &str,
        key: &PreparedDeviceDelegationKey,
        options: RedeemDeviceDelegationOptions<'_>,
    ) -> Result<Session, OAuthError> {
        let result = self
            .redeem_device_delegation_inner(code, issuer, &key.key_id, &key.jkt, options)
            .await;
        if result.is_err() {
            self.protocol.nonces.clear_key(&key.jkt);
            let _ = self.keys.delete(&key.key_id).await;
        }
        result
    }

    /// Convenience wrapper for redeeming a single-use device-delegation code
    /// using a standalone [`EphemeralDpopKey`] generated pre-login.
    ///
    /// Persists the key material into [`SessionStore`] under a fresh `key_id` so
    /// the default software [`super::DpopKeyStore`] can sign future refreshes and
    /// resource requests for the newly bound session.
    pub async fn redeem_device_delegation_with_ephemeral_key(
        &self,
        code: &str,
        issuer: &str,
        key: &EphemeralDpopKey,
        options: RedeemDeviceDelegationOptions<'_>,
    ) -> Result<Session, OAuthError> {
        let key_id = base64url(&random_bytes::<32>()?);
        let raw = key.to_bytes();
        self.storage.save_dpop_key(&key_id, &raw).await?;
        let prepared = PreparedDeviceDelegationKey {
            key_id,
            jkt: key.jkt().to_owned(),
        };
        self.redeem_device_delegation(code, issuer, &prepared, options)
            .await
    }

    async fn redeem_device_delegation_inner(
        &self,
        code: &str,
        issuer: &str,
        key_id: &str,
        jkt: &str,
        options: RedeemDeviceDelegationOptions<'_>,
    ) -> Result<Session, OAuthError> {
        if code.is_empty()
            || code.len() > 4_096
            || !code.bytes().all(|byte| (0x21..=0x7E).contains(&byte))
        {
            return Err(OAuthError::InvalidRequest);
        }
        if !is_valid_dpop_jkt(jkt) {
            return Err(OAuthError::KeyBinding);
        }
        if let Some(client_id) = options.client_id
            && client_id != self.config.client_id
        {
            return Err(OAuthError::ClientId);
        }

        let canonical_issuer = require_canonical_origin(issuer)?;
        let issuer_str = canonical_issuer.origin().ascii_serialization();
        let server = self.protocol.discover_issuer(&issuer_str).await?;
        if !server.supports_device_delegation() {
            return Err(OAuthError::DeviceDelegationUnsupported);
        }
        if let Some(expected_token_endpoint) = options.token_endpoint {
            let parsed = endpoint_url(expected_token_endpoint).ok_or(OAuthError::InvalidRequest)?;
            if !same_endpoint(&parsed, server.token_endpoint()) {
                return Err(OAuthError::InvalidRequest);
            }
        }

        let signer = self.bound_key(key_id, jkt).await?;
        let response = self
            .protocol
            .send_as(
                &server,
                AsEndpoint::Token,
                &[("grant_type", DEVICE_DELEGATION_GRANT_TYPE), ("code", code)],
                &*signer,
            )
            .await?;
        require_success(&response)?;

        let result = self
            .verify_and_save_delegated(&server, key_id, jkt, options.expected_did, &response)
            .await;
        if result.is_err() {
            self.revoke_returned(&server, &*signer, response.body())
                .await;
        }
        result
    }

    async fn verify_and_save_delegated(
        &self,
        server: &ValidatedAuthorizationServer,
        key_id: &str,
        jkt: &str,
        expected_did: Option<&Did>,
        response: &Response<Bytes>,
    ) -> Result<Session, OAuthError> {
        let tokens = TokenResponse::decode(response.body())?;
        let did = tokens.did()?;
        if expected_did.is_some_and(|expected| expected != &did) {
            return Err(OAuthError::IdentityChanged);
        }
        let identity = self
            .resolver
            .resolve_identity(&AtIdentifier::Did(did.clone()), true)
            .await
            .map_err(|_| OAuthError::Identity)?;
        let pds = origin(&identity.pds, false).ok_or(OAuthError::Identity)?;
        if identity.did != did {
            return Err(OAuthError::IdentityChanged);
        }
        let verified = self.protocol.discover_pds(&identity.pds).await?;
        if verified.issuer() != server.issuer() {
            return Err(OAuthError::IdentityChanged);
        }
        server.validates_resource(&pds)?;

        let session = tokens.session(did.clone(), unix_now()?, None, jkt)?;
        let record = SessionRecord {
            account: Account {
                did: did.clone(),
                handle: identity.handle,
                pds,
                authorization_server: Some(server.metadata().clone()),
                expected_issuer: Some(server.issuer().to_owned()),
            },
            session: session.clone(),
            dpop_key_id: key_id.to_owned(),
            dpop_jkt: jkt.to_owned(),
        };
        let lock = self.account_lock(&did);
        let mut refresh = lock.lock().await;
        let old = self.storage.get_session(&did).await?;
        self.storage.save_session(&record).await?;
        *refresh = RefreshState::default();
        if let Some(old) = old
            && old.dpop_key_id != record.dpop_key_id
        {
            if old.dpop_jkt != record.dpop_jkt {
                self.protocol.nonces.clear_key(&old.dpop_jkt);
                self.resource_nonces.clear_key(&old.dpop_jkt);
            }
            let _ = self.keys.delete(&old.dpop_key_id).await;
        }
        if self.storage.save_current_did(&did).await.is_err() {
            tracing::warn!("could not persist the current OAuth account selection");
        }
        Ok(session)
    }

    async fn resolve_server_for_delegation(
        &self,
        account: &Account,
    ) -> Result<ValidatedAuthorizationServer, OAuthError> {
        let server = self.resolve_account_server(account).await?;
        if server.supports_device_delegation() {
            return Ok(server);
        }
        // Re-fetch live AS metadata once in case the stored metadata predates
        // the Authorization Server enabling device delegation.
        match self.protocol.discover_issuer(server.issuer()).await {
            Ok(fresh) => {
                fresh.validates_resource(&account.pds)?;
                Ok(fresh)
            }
            Err(_) => Ok(server),
        }
    }
}

fn same_endpoint(lhs: &url::Url, rhs: &url::Url) -> bool {
    lhs.origin() == rhs.origin() && lhs.path() == rhs.path() && lhs.query() == rhs.query()
}

fn map_delegation_error(response: &Response<Bytes>) -> OAuthError {
    if use_dpop_nonce(response) {
        return OAuthError::NonceRetryExhausted;
    }
    let retry_after = response
        .headers()
        .get(RETRY_AFTER)
        .and_then(|v| v.to_str().ok())
        .and_then(|s| s.trim().parse::<u64>().ok());
    match oauth_error_code(response.body()) {
        Some("invalid_scope") => OAuthError::Scope,
        Some("invalid_grant") => OAuthError::InvalidGrant,
        Some("unauthorized_client") => OAuthError::UnauthorizedClient,
        Some("access_denied") => OAuthError::AuthorizationRejected,
        Some("slow_down") => OAuthError::DeviceDelegationRateLimited {
            retry_after_secs: retry_after,
        },
        Some("invalid_token") => OAuthError::ExpiredSession,
        Some("invalid_request") => OAuthError::InvalidRequest,
        _ => {
            if response.status() == StatusCode::TOO_MANY_REQUESTS {
                OAuthError::DeviceDelegationRateLimited {
                    retry_after_secs: retry_after,
                }
            } else if response.status() == StatusCode::UNAUTHORIZED {
                OAuthError::ExpiredSession
            } else {
                OAuthError::ServerStatus(response.status().as_u16())
            }
        }
    }
}

#[cfg(test)]
mod tests {
    use std::{
        collections::HashMap,
        sync::{Arc, Mutex},
    };

    use bytes::Bytes;
    use http::{Request, Response, header};
    use petrel_core::{AtIdentifier, Did};
    use serde_json::{Value, json};
    use url::Url;

    use super::*;
    use crate::{
        crypto::{EcPublicJwk, sha256, split_compact_jws},
        net::{HttpTransport, SendOptions, TransportError},
        oauth::{
            ClientAuth, OAuthConfig, OAuthIdentity, OAuthIdentityError, OAuthIdentityResolver,
            metadata::{ClientAuthenticationMethod, MetadataError, example_metadata},
        },
        rt::BoxFuture,
        storage::{MemorySecretStore, SessionStore},
    };

    const ISSUER: &str = "https://issuer.deleg.example";
    const PDS: &str = "https://pds.deleg.example";
    const DID_STR: &str = "did:plc:delegationtestaaaaaaaaaa";
    const CLIENT_ID: &str = "https://client.deleg.example/client-metadata.json";
    const REDIRECT_URI: &str = "https://client.deleg.example/callback";

    struct DelegatedCodeEntry {
        sub: String,
        scope: String,
        jkt: String,
        client_id: String,
        consumed: bool,
    }

    struct MockDelegationState {
        supports_delegation: bool,
        as_nonce: String,
        delegation_requests: usize,
        token_requests: usize,
        revocations: Vec<String>,
        access_tokens: HashMap<String, (String, String, String, String)>, // token -> (did, jkt, scope, client_id)
        refresh_tokens: HashMap<String, (String, String, String, String)>,
        delegated_codes: HashMap<String, DelegatedCodeEntry>,
        counter: u64,
        forced_delegation_status: Option<(u16, &'static str, Option<&'static str>)>,
        override_token_sub: Option<String>,
    }

    impl MockDelegationState {
        fn new(supports_delegation: bool) -> Self {
            Self {
                supports_delegation,
                as_nonce: "as-nonce-1".to_owned(),
                delegation_requests: 0,
                token_requests: 0,
                revocations: Vec::new(),
                access_tokens: HashMap::new(),
                refresh_tokens: HashMap::new(),
                delegated_codes: HashMap::new(),
                counter: 0,
                forced_delegation_status: None,
                override_token_sub: None,
            }
        }
    }

    struct MockTransport {
        state: Arc<Mutex<MockDelegationState>>,
    }

    fn json_response(status: u16, extra_headers: &[(&str, &str)], body: &Value) -> Response<Bytes> {
        let mut builder = Response::builder()
            .status(status)
            .header(header::CONTENT_TYPE, "application/json");
        for (name, value) in extra_headers {
            builder = builder.header(*name, *value);
        }
        builder
            .body(Bytes::from(serde_json::to_vec(body).unwrap()))
            .unwrap()
    }

    fn decode_dpop(proof: &str) -> Option<(String, Value)> {
        let jws = split_compact_jws(proof).ok()?;
        let header_json: Value = serde_json::from_slice(&jws.header).ok()?;
        let payload_json: Value = serde_json::from_slice(&jws.claims).ok()?;
        let jwk_obj = header_json.get("jwk")?;
        let jwk = EcPublicJwk {
            x: jwk_obj.get("x")?.as_str()?.to_owned(),
            y: jwk_obj.get("y")?.as_str()?.to_owned(),
        };
        let jkt = jwk.thumbprint().ok()?;
        Some((jkt, payload_json))
    }

    impl MockTransport {
        #[allow(clippy::too_many_lines)]
        fn handle_sync(&self, request: &Request<Bytes>) -> Response<Bytes> {
            let state = Arc::clone(&self.state);
            let uri = request.uri().to_string();
            let mut guard = state.lock().unwrap();
            if uri == format!("{PDS}/.well-known/oauth-protected-resource") {
                return json_response(
                    200,
                    &[],
                    &json!({ "resource": PDS, "authorization_servers": [ISSUER] }),
                );
            }
            if uri == format!("{ISSUER}/.well-known/oauth-authorization-server") {
                let mut meta = json!({
                    "issuer": ISSUER,
                    "authorization_endpoint": format!("{ISSUER}/oauth/authorize"),
                    "token_endpoint": format!("{ISSUER}/oauth/token"),
                    "pushed_authorization_request_endpoint": format!("{ISSUER}/oauth/par"),
                    "revocation_endpoint": format!("{ISSUER}/oauth/revoke"),
                    "response_types_supported": ["code"],
                    "grant_types_supported": if guard.supports_delegation {
                        json!(["authorization_code", "refresh_token", DEVICE_DELEGATION_GRANT_TYPE])
                    } else {
                        json!(["authorization_code", "refresh_token"])
                    },
                    "code_challenge_methods_supported": ["S256"],
                    "token_endpoint_auth_methods_supported": ["none", "private_key_jwt"],
                    "token_endpoint_auth_signing_alg_values_supported": ["ES256"],
                    "scopes_supported": ["atproto", "transition:generic"],
                    "dpop_signing_alg_values_supported": ["ES256"],
                    "authorization_response_iss_parameter_supported": true,
                    "require_pushed_authorization_requests": true,
                    "client_id_metadata_document_supported": true,
                    "protected_resources": [PDS]
                });
                if guard.supports_delegation {
                    meta["atproto_device_delegation_endpoint"] =
                        json!(format!("{ISSUER}/oauth/device-delegation"));
                }
                return json_response(200, &[], &meta);
            }
            if uri == format!("{ISSUER}/oauth/device-delegation") {
                guard.delegation_requests += 1;
                let nonce = guard.as_nonce.clone();
                let auth = request
                    .headers()
                    .get(header::AUTHORIZATION)
                    .and_then(|v| v.to_str().ok())
                    .and_then(|s| s.strip_prefix("DPoP "))
                    .unwrap_or("");
                let proof = request
                    .headers()
                    .get("DPoP")
                    .and_then(|v| v.to_str().ok())
                    .and_then(decode_dpop);
                let Some((jkt, claims)) = proof else {
                    return json_response(
                        401,
                        &[
                            ("DPoP-Nonce", &nonce),
                            ("WWW-Authenticate", "DPoP error=\"use_dpop_nonce\""),
                        ],
                        &json!({ "error": "use_dpop_nonce" }),
                    );
                };
                if claims.get("nonce").and_then(Value::as_str) != Some(nonce.as_str()) {
                    return json_response(
                        401,
                        &[
                            ("DPoP-Nonce", &nonce),
                            ("WWW-Authenticate", "DPoP error=\"use_dpop_nonce\""),
                        ],
                        &json!({ "error": "use_dpop_nonce" }),
                    );
                }
                let expected_ath = base64url(&sha256(auth.as_bytes()));
                if claims.get("ath").and_then(Value::as_str) != Some(expected_ath.as_str()) {
                    return json_response(
                        401,
                        &[
                            ("DPoP-Nonce", &nonce),
                            ("WWW-Authenticate", "DPoP error=\"invalid_dpop_proof\""),
                        ],
                        &json!({ "error": "invalid_dpop_proof" }),
                    );
                }
                let Some((did, bound_jkt, granted_scope, client_id)) =
                    guard.access_tokens.get(auth).cloned()
                else {
                    return json_response(
                        401,
                        &[
                            ("DPoP-Nonce", &nonce),
                            ("WWW-Authenticate", "DPoP error=\"invalid_token\""),
                        ],
                        &json!({ "error": "invalid_token" }),
                    );
                };
                if bound_jkt != jkt {
                    return json_response(
                        401,
                        &[("DPoP-Nonce", &nonce)],
                        &json!({ "error": "invalid_token" }),
                    );
                }
                if let Some((status, err, retry)) = guard.forced_delegation_status {
                    let mut hdrs = vec![("DPoP-Nonce", nonce.as_str())];
                    if let Some(ra) = retry {
                        hdrs.push(("Retry-After", ra));
                    }
                    return json_response(status, &hdrs, &json!({ "error": err }));
                }
                let body: Value = serde_json::from_slice(request.body()).unwrap();
                let obj = body.as_object().unwrap();
                let allowed = ["jkt", "scope", "client_id", "device_label"];
                if !obj.keys().all(|k| allowed.contains(&k.as_str())) {
                    return json_response(
                        400,
                        &[("DPoP-Nonce", &nonce)],
                        &json!({ "error": "invalid_request" }),
                    );
                }
                let new_jkt = obj.get("jkt").and_then(Value::as_str).unwrap_or("");
                let req_scope = obj.get("scope").and_then(Value::as_str).unwrap_or("");
                if let Some(cid) = obj.get("client_id").and_then(Value::as_str)
                    && cid != client_id
                {
                    return json_response(
                        403,
                        &[("DPoP-Nonce", &nonce)],
                        &json!({ "error": "unauthorized_client" }),
                    );
                }
                let granted: Vec<&str> = granted_scope.split_whitespace().collect();
                let requested: Vec<&str> = req_scope.split_whitespace().collect();
                if !requested.contains(&"atproto") || !requested.iter().all(|s| granted.contains(s))
                {
                    return json_response(
                        400,
                        &[("DPoP-Nonce", &nonce)],
                        &json!({ "error": "invalid_scope" }),
                    );
                }
                guard.counter += 1;
                let code = format!("rust-deleg-code-{}", guard.counter);
                guard.delegated_codes.insert(
                    code.clone(),
                    DelegatedCodeEntry {
                        sub: did,
                        scope: req_scope.to_owned(),
                        jkt: new_jkt.to_owned(),
                        client_id,
                        consumed: false,
                    },
                );
                return json_response(
                    201,
                    &[("DPoP-Nonce", &nonce), ("Cache-Control", "no-store")],
                    &json!({
                        "code": code,
                        "expires_in": 60,
                        "scope": req_scope,
                        "jkt": new_jkt,
                        "issuer": ISSUER,
                        "token_endpoint": format!("{ISSUER}/oauth/token")
                    }),
                );
            }
            if uri == format!("{ISSUER}/oauth/token") {
                guard.token_requests += 1;
                let nonce = guard.as_nonce.clone();
                let proof = request
                    .headers()
                    .get("DPoP")
                    .and_then(|v| v.to_str().ok())
                    .and_then(decode_dpop);
                let Some((jkt, claims)) = proof else {
                    return json_response(
                        400,
                        &[("DPoP-Nonce", &nonce)],
                        &json!({ "error": "invalid_dpop_proof" }),
                    );
                };
                if claims.get("nonce").and_then(Value::as_str) != Some(nonce.as_str()) {
                    return json_response(
                        400,
                        &[("DPoP-Nonce", &nonce)],
                        &json!({ "error": "use_dpop_nonce" }),
                    );
                }
                let form: HashMap<String, String> = url::form_urlencoded::parse(request.body())
                    .map(|(k, v)| (k.into_owned(), v.into_owned()))
                    .collect();
                match form.get("grant_type").map(String::as_str) {
                    Some(DEVICE_DELEGATION_GRANT_TYPE) => {
                        let code = form.get("code").map_or("", String::as_str);
                        let client_id = form.get("client_id").map_or("", String::as_str);
                        let Some(entry) = guard.delegated_codes.get_mut(code) else {
                            return json_response(
                                400,
                                &[("DPoP-Nonce", &nonce)],
                                &json!({ "error": "invalid_grant" }),
                            );
                        };
                        if entry.consumed {
                            return json_response(
                                400,
                                &[("DPoP-Nonce", &nonce)],
                                &json!({ "error": "invalid_grant" }),
                            );
                        }
                        entry.consumed = true;
                        if entry.jkt != jkt || entry.client_id != client_id {
                            return json_response(
                                400,
                                &[("DPoP-Nonce", &nonce)],
                                &json!({ "error": "invalid_grant" }),
                            );
                        }
                        let entry_sub = entry.sub.clone();
                        let scope = entry.scope.clone();
                        let cid = entry.client_id.clone();
                        let sub = guard.override_token_sub.clone().unwrap_or(entry_sub);
                        guard.counter += 1;
                        let access = format!("deleg-access-{}", guard.counter);
                        let refresh = format!("deleg-refresh-{}", guard.counter);
                        guard.access_tokens.insert(
                            access.clone(),
                            (sub.clone(), jkt.clone(), scope.clone(), cid.clone()),
                        );
                        guard.refresh_tokens.insert(
                            refresh.clone(),
                            (sub.clone(), jkt.clone(), scope.clone(), cid),
                        );
                        return json_response(
                            200,
                            &[("DPoP-Nonce", &nonce)],
                            &json!({
                                "access_token": access,
                                "refresh_token": refresh,
                                "token_type": "DPoP",
                                "expires_in": 3600,
                                "sub": sub,
                                "scope": scope,
                                "dpop_jkt": jkt
                            }),
                        );
                    }
                    Some("refresh_token") => {
                        let rt = form.get("refresh_token").map_or("", String::as_str);
                        let Some((sub, bound_jkt, scope, cid)) = guard.refresh_tokens.remove(rt)
                        else {
                            return json_response(
                                400,
                                &[("DPoP-Nonce", &nonce)],
                                &json!({ "error": "invalid_grant" }),
                            );
                        };
                        if bound_jkt != jkt {
                            return json_response(
                                400,
                                &[("DPoP-Nonce", &nonce)],
                                &json!({ "error": "invalid_grant" }),
                            );
                        }
                        guard.counter += 1;
                        let access = format!("refreshed-access-{}", guard.counter);
                        let refresh = format!("refreshed-refresh-{}", guard.counter);
                        guard.access_tokens.insert(
                            access.clone(),
                            (sub.clone(), jkt.clone(), scope.clone(), cid.clone()),
                        );
                        guard.refresh_tokens.insert(
                            refresh.clone(),
                            (sub.clone(), jkt.clone(), scope.clone(), cid),
                        );
                        return json_response(
                            200,
                            &[("DPoP-Nonce", &nonce)],
                            &json!({
                                "access_token": access,
                                "refresh_token": refresh,
                                "token_type": "DPoP",
                                "expires_in": 3600,
                                "sub": sub,
                                "scope": scope,
                                "dpop_jkt": jkt
                            }),
                        );
                    }
                    _ => {
                        return json_response(
                            400,
                            &[("DPoP-Nonce", &nonce)],
                            &json!({ "error": "unsupported_grant_type" }),
                        );
                    }
                }
            }
            if uri == format!("{ISSUER}/oauth/revoke") {
                let form: HashMap<String, String> = url::form_urlencoded::parse(request.body())
                    .map(|(k, v)| (k.into_owned(), v.into_owned()))
                    .collect();
                if let Some(tok) = form.get("token") {
                    guard.revocations.push(tok.clone());
                    guard.access_tokens.remove(tok);
                    guard.refresh_tokens.remove(tok);
                }
                return json_response(200, &[("DPoP-Nonce", &guard.as_nonce.clone())], &json!({}));
            }
            json_response(404, &[], &json!({ "error": "not_found" }))
        }
    }

    impl HttpTransport for MockTransport {
        fn send(
            &self,
            request: Request<Bytes>,
            _options: &SendOptions,
        ) -> impl std::future::Future<Output = Result<Response<Bytes>, TransportError>>
        + crate::rt::MaybeSend {
            std::future::ready(Ok(self.handle_sync(&request)))
        }
    }

    struct StaticResolver;

    impl OAuthIdentityResolver for StaticResolver {
        fn resolve_identity<'a>(
            &'a self,
            identifier: &'a AtIdentifier,
            _force_refresh: bool,
        ) -> BoxFuture<'a, Result<OAuthIdentity, OAuthIdentityError>> {
            let did = match identifier {
                AtIdentifier::Did(did) => did.clone(),
                AtIdentifier::Handle(_) => DID_STR.parse().unwrap(),
            };
            Box::pin(async move {
                Ok(OAuthIdentity {
                    did,
                    handle: Some("alice.deleg.example".parse().unwrap()),
                    pds: Url::parse(PDS).unwrap(),
                })
            })
        }
    }

    async fn seed_device_a(client: &OAuthClient, state: &Arc<Mutex<MockDelegationState>>) -> Did {
        let did: Did = DID_STR.parse().unwrap();
        let key_id = "device-a-key";
        let signer = client.keys.create(key_id).await.unwrap();
        let jkt = signer.public_jwk().thumbprint().unwrap();
        let scope = ScopeSet::parse("atproto transition:generic").unwrap();
        let now = unix_now().unwrap();
        let access = "device-a-access-1".to_owned();
        let refresh = "device-a-refresh-1".to_owned();
        {
            let mut g = state.lock().unwrap();
            g.access_tokens.insert(
                access.clone(),
                (
                    DID_STR.to_owned(),
                    jkt.clone(),
                    scope.scope_string(),
                    CLIENT_ID.to_owned(),
                ),
            );
            g.refresh_tokens.insert(
                refresh.clone(),
                (
                    DID_STR.to_owned(),
                    jkt.clone(),
                    scope.scope_string(),
                    CLIENT_ID.to_owned(),
                ),
            );
        }
        let session = Session::new(did.clone(), access, Some(refresh), now, 3600, &scope);
        let record = SessionRecord {
            account: Account {
                did: did.clone(),
                handle: Some("alice.deleg.example".parse().unwrap()),
                pds: PDS.to_owned(),
                authorization_server: None,
                expected_issuer: Some(ISSUER.to_owned()),
            },
            session,
            dpop_key_id: key_id.to_owned(),
            dpop_jkt: jkt,
        };
        client.storage.save_session(&record).await.unwrap();
        did
    }

    fn make_client(state: &Arc<Mutex<MockDelegationState>>) -> OAuthClient {
        let transport: crate::net::SharedTransport = Arc::new(MockTransport {
            state: Arc::clone(state),
        });
        let config = OAuthConfig::new(
            CLIENT_ID,
            Url::parse(REDIRECT_URI).unwrap(),
            "atproto transition:generic",
            ClientAuth::Public,
        )
        .unwrap();
        OAuthClient::new(
            transport,
            Arc::new(StaticResolver),
            SessionStore::new(Arc::new(MemorySecretStore::default()), "deleg-test").unwrap(),
            config,
        )
        .unwrap()
    }

    #[cfg_attr(target_arch = "wasm32", wasm_bindgen_test::wasm_bindgen_test)]
    #[cfg_attr(not(target_arch = "wasm32"), test)]
    fn metadata_validates_optional_device_delegation_fields() {
        // Absent on standard AS -> valid, supports_device_delegation == false.
        let standard = example_metadata(ISSUER)
            .validate(ISSUER, ClientAuthenticationMethod::Public)
            .unwrap();
        assert!(!standard.supports_device_delegation());
        assert!(standard.device_delegation_endpoint().is_none());

        // Present + grant -> valid, supports_device_delegation == true.
        let mut enabled = example_metadata(ISSUER);
        enabled.atproto_device_delegation_endpoint =
            Some(format!("{ISSUER}/oauth/device-delegation"));
        enabled
            .grant_types_supported
            .push(DEVICE_DELEGATION_GRANT_TYPE.to_owned());
        let validated = enabled
            .validate(ISSUER, ClientAuthenticationMethod::Public)
            .unwrap();
        assert!(validated.supports_device_delegation());
        assert_eq!(
            validated.device_delegation_endpoint().unwrap().as_str(),
            format!("{ISSUER}/oauth/device-delegation")
        );

        // Endpoint with query rejected per §2.1.
        let mut with_query = example_metadata(ISSUER);
        with_query.atproto_device_delegation_endpoint =
            Some(format!("{ISSUER}/oauth/device-delegation?foo=bar"));
        let err = with_query
            .validate(ISSUER, ClientAuthenticationMethod::Public)
            .unwrap_err();
        assert_eq!(
            err,
            MetadataError::InvalidEndpoint("atproto_device_delegation_endpoint")
        );
    }

    #[cfg_attr(target_arch = "wasm32", wasm_bindgen_test::wasm_bindgen_test)]
    #[cfg_attr(not(target_arch = "wasm32"), test)]
    fn ephemeral_dpop_key_generates_valid_43_char_jkt() {
        let key = EphemeralDpopKey::generate().unwrap();
        assert_eq!(key.jkt().len(), 43);
        assert!(is_valid_dpop_jkt(key.jkt()));
        let restored = EphemeralDpopKey::from_bytes(&key.to_bytes()).unwrap();
        assert_eq!(restored, key);
        assert!(!is_valid_dpop_jkt("bad"));
    }

    #[cfg_attr(target_arch = "wasm32", wasm_bindgen_test::wasm_bindgen_test)]
    #[cfg_attr(not(target_arch = "wasm32"), tokio::test)]
    async fn end_to_end_delegation_nonce_retry_and_session_isolation() {
        let state = Arc::new(Mutex::new(MockDelegationState::new(true)));
        let device_a = make_client(&state);
        let did = seed_device_a(&device_a, &state).await;
        assert!(device_a.supports_device_delegation(&did).await.unwrap());

        // Pre-login ephemeral key on Device B.
        let key_b = EphemeralDpopKey::generate().unwrap();
        let delegation = device_a
            .request_device_delegation(
                &did,
                DeviceDelegationRequest {
                    jkt: key_b.jkt(),
                    scope: Some("atproto"),
                    client_id: Some(CLIENT_ID),
                    device_label: Some("Linux CLI"),
                },
            )
            .await
            .unwrap();
        assert_eq!(delegation.expires_in, 60);
        assert_eq!(delegation.jkt, key_b.jkt());
        // First request hit 401 use_dpop_nonce, retried once and got 201.
        assert_eq!(state.lock().unwrap().delegation_requests, 2);

        let device_b = make_client(&state);
        let session_b = device_b
            .redeem_device_delegation_with_ephemeral_key(
                &delegation.code,
                &delegation.issuer,
                &key_b,
                RedeemDeviceDelegationOptions {
                    token_endpoint: Some(&delegation.token_endpoint),
                    client_id: Some(CLIENT_ID),
                    expected_did: Some(&did),
                },
            )
            .await
            .unwrap();
        assert_eq!(session_b.did, did);
        assert_eq!(session_b.scope(), "atproto");

        // Revoking Device A does not affect Device B's refresh token.
        device_a.logout(&did).await.unwrap();
        let refreshed_b = device_b.refresh(&did, true).await.unwrap();
        assert_ne!(refreshed_b.access_token(), session_b.access_token());
    }

    #[cfg_attr(target_arch = "wasm32", wasm_bindgen_test::wasm_bindgen_test)]
    #[cfg_attr(not(target_arch = "wasm32"), tokio::test)]
    async fn unsupported_as_fails_gracefully_without_posting() {
        let state = Arc::new(Mutex::new(MockDelegationState::new(false)));
        let device_a = make_client(&state);
        let did = seed_device_a(&device_a, &state).await;
        assert!(!device_a.supports_device_delegation(&did).await.unwrap());

        let key_b = EphemeralDpopKey::generate().unwrap();
        let err = device_a
            .request_device_delegation(
                &did,
                DeviceDelegationRequest {
                    jkt: key_b.jkt(),
                    scope: Some("atproto"),
                    client_id: None,
                    device_label: None,
                },
            )
            .await
            .unwrap_err();
        assert_eq!(err, OAuthError::DeviceDelegationUnsupported);
        assert_eq!(state.lock().unwrap().delegation_requests, 0);

        let device_b = make_client(&state);
        let err = device_b
            .redeem_device_delegation_with_ephemeral_key(
                "unused",
                ISSUER,
                &key_b,
                RedeemDeviceDelegationOptions::default(),
            )
            .await
            .unwrap_err();
        assert_eq!(err, OAuthError::DeviceDelegationUnsupported);
        assert_eq!(state.lock().unwrap().token_requests, 0);
    }

    #[cfg_attr(target_arch = "wasm32", wasm_bindgen_test::wasm_bindgen_test)]
    #[cfg_attr(not(target_arch = "wasm32"), tokio::test)]
    async fn wrong_jkt_rejects_and_burns_code_and_expired_delegator_refreshes() {
        let state = Arc::new(Mutex::new(MockDelegationState::new(true)));
        let device_a = make_client(&state);
        let did = seed_device_a(&device_a, &state).await;

        // Expire Device A's access token -> request_device_delegation refreshes once and succeeds.
        state.lock().unwrap().access_tokens.clear();
        let device_b = make_client(&state);
        let prepared_b = device_b.prepare_device_delegation_key().await.unwrap();
        let delegation = device_a
            .request_device_delegation(
                &did,
                DeviceDelegationRequest {
                    jkt: &prepared_b.jkt,
                    scope: Some("atproto"),
                    client_id: None,
                    device_label: None,
                },
            )
            .await
            .unwrap();

        // Attacker with wrong DPoP key gets InvalidGrant and burns the code.
        let attacker = make_client(&state);
        let attacker_key = attacker.prepare_device_delegation_key().await.unwrap();
        let err = attacker
            .redeem_device_delegation(
                &delegation.code,
                &delegation.issuer,
                &attacker_key,
                RedeemDeviceDelegationOptions::default(),
            )
            .await
            .unwrap_err();
        assert_eq!(err, OAuthError::InvalidGrant);
        assert!(attacker.session(&did).await.unwrap().is_none());

        // Burned code cannot be redeemed even by the legitimate Device B.
        let err = device_b
            .redeem_device_delegation(
                &delegation.code,
                &delegation.issuer,
                &prepared_b,
                RedeemDeviceDelegationOptions::default(),
            )
            .await
            .unwrap_err();
        assert_eq!(err, OAuthError::InvalidGrant);
    }

    #[cfg_attr(target_arch = "wasm32", wasm_bindgen_test::wasm_bindgen_test)]
    #[cfg_attr(not(target_arch = "wasm32"), tokio::test)]
    async fn validates_inputs_maps_slow_down_and_revokes_on_sub_mismatch() {
        let state = Arc::new(Mutex::new(MockDelegationState::new(true)));
        let device_a = make_client(&state);
        let did = seed_device_a(&device_a, &state).await;
        let key_b = EphemeralDpopKey::generate().unwrap();

        assert_eq!(
            device_a
                .request_device_delegation(
                    &did,
                    DeviceDelegationRequest {
                        jkt: "bad-jkt",
                        scope: Some("atproto"),
                        client_id: None,
                        device_label: None,
                    },
                )
                .await
                .unwrap_err(),
            OAuthError::InvalidRequest
        );
        assert_eq!(
            device_a
                .request_device_delegation(
                    &did,
                    DeviceDelegationRequest {
                        jkt: key_b.jkt(),
                        scope: Some("transition:generic"),
                        client_id: None,
                        device_label: None,
                    },
                )
                .await
                .unwrap_err(),
            OAuthError::Scope
        );

        state.lock().unwrap().forced_delegation_status = Some((429, "slow_down", Some("30")));
        assert_eq!(
            device_a
                .request_device_delegation(
                    &did,
                    DeviceDelegationRequest {
                        jkt: key_b.jkt(),
                        scope: Some("atproto"),
                        client_id: None,
                        device_label: None,
                    },
                )
                .await
                .unwrap_err(),
            OAuthError::DeviceDelegationRateLimited {
                retry_after_secs: Some(30)
            }
        );

        // Server returns mismatched `sub` -> client revokes issued token and refuses session.
        state.lock().unwrap().forced_delegation_status = None;
        state.lock().unwrap().override_token_sub =
            Some("did:plc:otheraccountbbbbbbbbbbbb".to_owned());
        let delegation = device_a
            .request_device_delegation(
                &did,
                DeviceDelegationRequest {
                    jkt: key_b.jkt(),
                    scope: Some("atproto"),
                    client_id: None,
                    device_label: None,
                },
            )
            .await
            .unwrap();
        let device_b = make_client(&state);
        let err = device_b
            .redeem_device_delegation_with_ephemeral_key(
                &delegation.code,
                &delegation.issuer,
                &key_b,
                RedeemDeviceDelegationOptions {
                    token_endpoint: Some(&delegation.token_endpoint),
                    client_id: Some(CLIENT_ID),
                    expected_did: Some(&did),
                },
            )
            .await
            .unwrap_err();
        assert_eq!(err, OAuthError::IdentityChanged);
        assert_eq!(state.lock().unwrap().revocations.len(), 1);
    }
}

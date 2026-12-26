#![cfg(not(target_arch = "wasm32"))]

use std::{
    sync::{
        Arc, Mutex,
        atomic::{AtomicUsize, Ordering},
    },
    time::Duration,
};

use bytes::Bytes;
use http::{Request, Response, StatusCode, header};
use petrel::{
    auth::AccountStatusReason,
    crypto::{
        ATProtoSignatureVerificationOptions, CryptoError, DpopSigner, JWTBase64URL, K256Keypair,
        P256Keypair, SoftwareDpopSigner, base64url,
    },
    net::{HttpTransport, SendOptions, TransportError},
    oauth::{
        AssertionSigner, ClientAuth, OAuthClient, OAuthConfig, OAuthIdentity, OAuthIdentityError,
        OAuthIdentityResolver, OAuthStartOptions,
    },
    rt::BoxFuture,
    storage::{MemorySecretStore, SessionStore},
    xrpc::{Sleeper, XrpcClient},
};
use petrel_core::{AtIdentifier, Did, Handle, ServiceRef, SpaceRef};
use petrel_groups::{
    FounderAdmissionRequest, GroupCallAuth, GroupHostClient, GroupHostConfig, GroupHostError,
    ListSpaceRecordsParams, OrgAtgrpPolicyBuilder, OrgAtgrpRoleGrant, PROVISION_GROUP_NSID,
    PolicyBuildError, ProvisionGroupRequest, REDEEM_ADMISSION_NSID, console_admission_url,
    create_founder_admission,
    policy::{decode_policy, encode_tagged_policy},
};
use petrel_oauth_scopes::{ScopeSet, SpacePermission};
use serde_json::{Value, json};
use url::Url;

const FOUNDER_DID: &str = "did:plc:founderabcdef234567abcde";
const FOUNDER_PDS: &str = "https://founder-pds.example";
const HOST_DID: &str = "did:web:groups.example";
const HOST_ORIGIN: &str = "https://groups.example";
const GROUP_DID: &str = "did:plc:newgroupabcdef234567abcd";
const CLIENT_ID: &str = "https://app.example/client-metadata.json";
const REDIRECT_URI: &str = "https://app.example/callback";
const COMBINED_SCOPE: &str = "atproto repo:online.tidder.community space:online.tidder.communitySpace?authority=self&collection=online.tidder.community&collection=online.tidder.post&manage=create&manage=update";

struct InstantSleeper(AtomicUsize);

impl Sleeper for InstantSleeper {
    fn sleep(&self, _duration: Duration) -> BoxFuture<'_, ()> {
        self.0.fetch_add(1, Ordering::SeqCst);
        Box::pin(async {})
    }
}

struct StaticAssertionSigner {
    key: SoftwareDpopSigner,
}

impl AssertionSigner for StaticAssertionSigner {
    fn key_id(&self) -> &'static str {
        "app-key-1"
    }

    fn sign<'a>(&'a self, signing_input: &'a [u8]) -> BoxFuture<'a, Result<[u8; 64], CryptoError>> {
        self.key.sign(signing_input)
    }
}

#[derive(Clone, Copy)]
enum DidVerificationMode {
    Immediate,
    DelayedThenMatch { failures_before_ok: usize },
    WrongPds,
    AlwaysFailing,
}

#[derive(Default)]
struct RecordedCalls {
    provision_attempts: Vec<RecordedProvisionAttempt>,
    revoked_tokens: Vec<String>,
    proxy_headers: Vec<(String, Option<String>)>,
    direct_auth_headers: Vec<(String, Option<String>)>,
    get_group_auth_attempts: usize,
}

struct RecordedProvisionAttempt {
    authorization: Option<String>,
    dpop_claims: Value,
    body: Value,
}

struct MockNetwork {
    founder_service_key: SoftwareDpopSigner,
    did_mode: DidVerificationMode,
    did_lookups: AtomicUsize,
    require_dpop_nonce: bool,
    provision_error: Option<(StatusCode, &'static str, &'static str)>,
    recorded: Mutex<RecordedCalls>,
    sign_in_return_narrowed_scope: bool,
}

impl MockNetwork {
    fn new(did_mode: DidVerificationMode) -> Self {
        Self {
            founder_service_key: SoftwareDpopSigner::generate().unwrap(),
            did_mode,
            did_lookups: AtomicUsize::new(0),
            require_dpop_nonce: true,
            provision_error: None,
            recorded: Mutex::new(RecordedCalls::default()),
            sign_in_return_narrowed_scope: false,
        }
    }

    async fn mint_mock_service_jwt(&self, aud: &str, lxm: &str) -> String {
        let now = std::time::SystemTime::now()
            .duration_since(std::time::UNIX_EPOCH)
            .unwrap()
            .as_secs()
            .cast_signed();
        let header = base64url(br#"{"alg":"ES256","typ":"JWT"}"#);
        let claims = serde_json::to_vec(&json!({
            "iss": FOUNDER_DID,
            "aud": aud,
            "lxm": lxm,
            "iat": now,
            "exp": now + 60,
            "jti": format!("sa-{}", self.did_lookups.load(Ordering::SeqCst)),
        }))
        .unwrap();
        let signing_input = format!("{header}.{}", base64url(&claims));
        let sig = self
            .founder_service_key
            .sign(signing_input.as_bytes())
            .await
            .unwrap();
        format!("{signing_input}.{}", base64url(&sig))
    }

    fn json_response(status: StatusCode, body: &Value) -> Response<Bytes> {
        Response::builder()
            .status(status)
            .header(header::CONTENT_TYPE, "application/json")
            .body(Bytes::from(serde_json::to_vec(body).unwrap()))
            .unwrap()
    }

    fn as_metadata(issuer: &str) -> Value {
        json!({
            "issuer": issuer,
            "authorization_endpoint": format!("{issuer}/oauth/authorize"),
            "token_endpoint": format!("{issuer}/oauth/token"),
            "pushed_authorization_request_endpoint": format!("{issuer}/oauth/par"),
            "revocation_endpoint": format!("{issuer}/oauth/revoke"),
            "response_types_supported": ["code"],
            "grant_types_supported": ["authorization_code", "refresh_token"],
            "code_challenge_methods_supported": ["S256"],
            "token_endpoint_auth_methods_supported": ["none", "private_key_jwt"],
            "token_endpoint_auth_signing_alg_values_supported": ["ES256"],
            "scopes_supported": ["atproto"],
            "dpop_signing_alg_values_supported": ["ES256"],
            "authorization_response_iss_parameter_supported": true,
            "require_pushed_authorization_requests": true,
            "client_id_metadata_document_supported": true
        })
    }
}

fn decode_jwt_claims(compact: &str) -> Value {
    let payload = compact.split('.').nth(1).expect("JWT payload");
    let decoded = JWTBase64URL::decode(payload, 4096).expect("valid base64url");
    serde_json::from_slice(&decoded).expect("valid JSON claims")
}

fn query_param(url: &Url, key: &str) -> Option<String> {
    url.query_pairs()
        .find(|(k, _)| k == key)
        .map(|(_, v)| v.into_owned())
}

impl HttpTransport for MockNetwork {
    #[allow(clippy::too_many_lines)]
    async fn send(
        &self,
        request: Request<Bytes>,
        _options: &SendOptions,
    ) -> Result<Response<Bytes>, TransportError> {
        let url = Url::parse(&request.uri().to_string()).unwrap();
        let origin = url.origin().ascii_serialization();
        let path = url.path().to_owned();

        if path == "/.well-known/oauth-protected-resource" {
            return Ok(Self::json_response(
                StatusCode::OK,
                &json!({
                    "resource": origin,
                    "authorization_servers": [origin],
                }),
            ));
        }
        if path == "/.well-known/oauth-authorization-server" {
            return Ok(Self::json_response(
                StatusCode::OK,
                &Self::as_metadata(&origin),
            ));
        }
        if path == "/xrpc/com.atproto.server.getServiceAuth" {
            let aud = query_param(&url, "aud").unwrap_or_default();
            let lxm = query_param(&url, "lxm").unwrap_or_default();
            let token = self.mint_mock_service_jwt(&aud, &lxm).await;
            return Ok(Self::json_response(
                StatusCode::OK,
                &json!({ "token": token }),
            ));
        }
        if path == "/oauth/revoke" {
            let form_str = std::str::from_utf8(request.body()).unwrap_or_default();
            for (k, v) in url::form_urlencoded::parse(form_str.as_bytes()) {
                if k == "token" {
                    self.recorded
                        .lock()
                        .unwrap()
                        .revoked_tokens
                        .push(v.into_owned());
                }
            }
            return Ok(Self::json_response(StatusCode::OK, &json!({})));
        }
        if path == "/oauth/par" {
            return Ok(Self::json_response(
                StatusCode::CREATED,
                &json!({ "request_uri": "urn:ietf:params:oauth:request_uri:grp-1", "expires_in": 60 }),
            ));
        }
        if path == "/oauth/token" {
            let scope = if self.sign_in_return_narrowed_scope {
                "atproto".to_owned()
            } else {
                format!(
                    "atproto repo:online.tidder.community \
                     space:online.tidder.communitySpace?authority={GROUP_DID}&collection=online.tidder.community&collection=online.tidder.post \
                     space:online.tidder.communitySpace?authority={GROUP_DID}&action=read&manage=create&manage=update"
                )
            };
            return Ok(Self::json_response(
                StatusCode::OK,
                &json!({
                    "access_token": "oauth-group-access",
                    "refresh_token": "oauth-group-refresh",
                    "token_type": "DPoP",
                    "expires_in": 3600,
                    "sub": GROUP_DID,
                    "scope": scope,
                    "member": FOUNDER_DID,
                }),
            ));
        }
        if path == format!("/xrpc/{PROVISION_GROUP_NSID}") {
            let dpop = request
                .headers()
                .get("dpop")
                .and_then(|v| v.to_str().ok())
                .expect("DPoP header");
            let dpop_claims = decode_jwt_claims(dpop);
            let body: Value = serde_json::from_slice(request.body()).unwrap();
            let auth = request
                .headers()
                .get(header::AUTHORIZATION)
                .and_then(|v| v.to_str().ok())
                .map(str::to_owned);
            self.recorded
                .lock()
                .unwrap()
                .provision_attempts
                .push(RecordedProvisionAttempt {
                    authorization: auth,
                    dpop_claims: dpop_claims.clone(),
                    body,
                });

            if self.require_dpop_nonce && dpop_claims.get("nonce").is_none() {
                return Ok(Response::builder()
                    .status(StatusCode::UNAUTHORIZED)
                    .header(header::CONTENT_TYPE, "application/json")
                    .header("dpop-nonce", "srv-nonce-42")
                    .header(header::WWW_AUTHENTICATE, "DPoP error=\"use_dpop_nonce\"")
                    .body(Bytes::from_static(
                        br#"{"error":"use_dpop_nonce","message":"retry with nonce"}"#,
                    ))
                    .unwrap());
            }

            if let Some((status, code, msg)) = self.provision_error {
                return Ok(Self::json_response(
                    status,
                    &json!({ "error": code, "message": msg }),
                ));
            }

            let split_scope = format!(
                "atproto repo:online.tidder.community \
                 space:online.tidder.communitySpace?authority={GROUP_DID}&collection=online.tidder.community&collection=online.tidder.post \
                 space:online.tidder.communitySpace?authority={GROUP_DID}&action=read&manage=create&manage=update"
            );
            return Ok(Self::json_response(
                StatusCode::OK,
                &json!({
                    "did": GROUP_DID,
                    "meta": format!("at:space/{GROUP_DID}/org.atgrp.meta/self"),
                    "members": format!("at:space/{GROUP_DID}/org.atgrp.members/self"),
                    "session": {
                        "access_token": "prov-access-tok",
                        "refresh_token": "prov-refresh-tok",
                        "token_type": "DPoP",
                        "expires_in": 3600,
                        "scope": split_scope,
                        "sub": GROUP_DID,
                        "member": FOUNDER_DID,
                    }
                }),
            ));
        }
        if path == "/xrpc/org.atgrp.internal.getGroupAuth" {
            let dpop = request
                .headers()
                .get("dpop")
                .and_then(|v| v.to_str().ok())
                .expect("DPoP header");
            let dpop_claims = decode_jwt_claims(dpop);
            self.recorded.lock().unwrap().get_group_auth_attempts += 1;
            if dpop_claims.get("nonce").is_none() {
                return Ok(Response::builder()
                    .status(StatusCode::UNAUTHORIZED)
                    .header(header::CONTENT_TYPE, "application/json")
                    .header("dpop-nonce", "ga-nonce-9")
                    .body(Bytes::from_static(br#"{"error":"use_dpop_nonce"}"#))
                    .unwrap());
            }
            return Ok(Self::json_response(
                StatusCode::OK,
                &json!({
                    "did": GROUP_DID,
                    "accessJwt": "short-lived-group-jwt",
                    "pds": HOST_ORIGIN,
                    "collections": [{"collection": "org.atgrp.about"}],
                    "expiresAt": "2026-12-25T03:00:00Z",
                    "scope": "atproto",
                    "repoCollections": []
                }),
            ));
        }

        // Proxy or direct calls for #atgrp endpoints
        if origin == FOUNDER_PDS {
            let proxy = request
                .headers()
                .get("atproto-proxy")
                .and_then(|v| v.to_str().ok())
                .map(str::to_owned);
            self.recorded
                .lock()
                .unwrap()
                .proxy_headers
                .push((path.clone(), proxy));
        } else if origin == HOST_ORIGIN {
            let auth = request
                .headers()
                .get(header::AUTHORIZATION)
                .and_then(|v| v.to_str().ok())
                .map(str::to_owned);
            self.recorded
                .lock()
                .unwrap()
                .direct_auth_headers
                .push((path.clone(), auth));
        }

        match path.as_str() {
            "/xrpc/org.atgrp.internal.getGroup" => Ok(Self::json_response(
                StatusCode::OK,
                &json!({
                    "group": {
                        "did": GROUP_DID,
                        "handle": "rust.groups.example",
                        "displayName": "Rust",
                    },
                    "roles": [],
                    "spaces": []
                }),
            )),
            "/xrpc/org.atgrp.internal.getActorGroups" => Ok(Self::json_response(
                StatusCode::OK,
                &json!({
                    "groups": [{
                        "did": GROUP_DID,
                        "handle": "rust.groups.example",
                        "displayName": "Rust"
                    }]
                }),
            )),
            "/xrpc/org.atgrp.internal.listMembers" => Ok(Self::json_response(
                StatusCode::OK,
                &json!({
                    "members": [{
                        "actor": { "did": FOUNDER_DID, "handle": "founder.example" },
                        "roles": [{ "role": "admin" }],
                        "confirmed": true
                    }]
                }),
            )),
            "/xrpc/org.atgrp.internal.listSpaceRecords" => Ok(Self::json_response(
                StatusCode::OK,
                &json!({
                    "records": [{
                        "uri": format!("at:space/{GROUP_DID}/org.atgrp.meta/self/{GROUP_DID}/org.atgrp.about/self"),
                        "cid": "bafyreihdwdcefgh4dqkjv67uzcmw7ojee6xedzdetojuzjevtenxquvyku",
                        "repo": GROUP_DID,
                        "value": { "name": "Rust" },
                        "createdAt": "2026-12-25T00:00:00Z"
                    }]
                }),
            )),
            "/xrpc/org.atgrp.internal.redeemAdmission" => Ok(Self::json_response(
                StatusCode::OK,
                &json!({ "issuer": "did:web:app.example" }),
            )),
            "/xrpc/org.atgrp.requestJoin" => Ok(Self::json_response(
                StatusCode::OK,
                &json!({ "status": "admitted" }),
            )),
            "/xrpc/org.atgrp.cancelJoinRequest" | "/xrpc/org.atgrp.leaveGroup" => {
                Ok(Self::json_response(StatusCode::OK, &json!({})))
            }
            _ => Ok(Self::json_response(
                StatusCode::NOT_FOUND,
                &json!({ "error": "MethodNotFound" }),
            )),
        }
    }
}

impl OAuthIdentityResolver for MockNetwork {
    fn resolve_identity<'a>(
        &'a self,
        identifier: &'a AtIdentifier,
        _force_refresh: bool,
    ) -> BoxFuture<'a, Result<OAuthIdentity, OAuthIdentityError>> {
        Box::pin(async move {
            let did = match identifier {
                AtIdentifier::Did(did) => did.clone(),
                AtIdentifier::Handle(_) => GROUP_DID.parse().unwrap(),
            };
            if did.as_str() == FOUNDER_DID {
                return Ok(OAuthIdentity {
                    did,
                    handle: Some("founder.example".parse().unwrap()),
                    pds: Url::parse(FOUNDER_PDS).unwrap(),
                });
            }
            let attempt = self.did_lookups.fetch_add(1, Ordering::SeqCst);
            match self.did_mode {
                DidVerificationMode::Immediate => Ok(OAuthIdentity {
                    did,
                    handle: Some("rust.groups.example".parse().unwrap()),
                    pds: Url::parse(HOST_ORIGIN).unwrap(),
                }),
                DidVerificationMode::DelayedThenMatch { failures_before_ok } => {
                    if attempt < failures_before_ok {
                        Err(OAuthIdentityError)
                    } else {
                        Ok(OAuthIdentity {
                            did,
                            handle: Some("rust.groups.example".parse().unwrap()),
                            pds: Url::parse(HOST_ORIGIN).unwrap(),
                        })
                    }
                }
                DidVerificationMode::WrongPds => Ok(OAuthIdentity {
                    did,
                    handle: None,
                    pds: Url::parse("https://evil-pds.example").unwrap(),
                }),
                DidVerificationMode::AlwaysFailing => Err(OAuthIdentityError),
            }
        })
    }
}

async fn setup_founder_session(client: &OAuthClient, founder_did: &Did) {
    let key = client.create_ephemeral_dpop_key().await.unwrap();
    let token_json = serde_json::to_vec(&json!({
        "access_token": "founder-access",
        "refresh_token": "founder-refresh",
        "token_type": "DPoP",
        "expires_in": 3600,
        "sub": founder_did.as_str(),
        "scope": "atproto",
        "dpop_jkt": key.jkt(),
    }))
    .unwrap();
    client
        .adopt_oauth_session(
            key,
            petrel::oauth::AdoptedOAuthSession {
                token_response_json: Bytes::from(token_json),
                expected_did: founder_did.clone(),
                expected_pds: Url::parse(FOUNDER_PDS).unwrap(),
                handle: Some("founder.example".parse().unwrap()),
                select_as_current: true,
            },
        )
        .await
        .unwrap();
}

#[tokio::test]
async fn provision_group_confidential_nonce_retry_did_backoff_and_split_scope_coverage() {
    let network = Arc::new(MockNetwork::new(DidVerificationMode::DelayedThenMatch {
        failures_before_ok: 2,
    }));
    let storage = SessionStore::new(Arc::new(MemorySecretStore::new()), "grp-prov").unwrap();
    let signer = Arc::new(StaticAssertionSigner {
        key: SoftwareDpopSigner::generate().unwrap(),
    });
    let oauth_config = OAuthConfig::new(
        CLIENT_ID,
        Url::parse(REDIRECT_URI).unwrap(),
        COMBINED_SCOPE,
        ClientAuth::PrivateKeyJwt(signer),
    )
    .unwrap();
    let oauth = Arc::new(
        OAuthClient::new(
            network.clone(),
            network.clone(),
            storage.clone(),
            oauth_config,
        )
        .unwrap(),
    );
    let founder: Did = FOUNDER_DID.parse().unwrap();
    setup_founder_session(&oauth, &founder).await;

    let sleeper = Arc::new(InstantSleeper(AtomicUsize::new(0)));
    let host_cfg =
        GroupHostConfig::new(Url::parse(HOST_ORIGIN).unwrap(), HOST_DID.parse().unwrap()).unwrap();
    let group_client = GroupHostClient::new(host_cfg, Arc::clone(&oauth), network.clone())
        .unwrap()
        .with_sleeper(sleeper.clone());

    assert_eq!(group_client.proxy_header(), "did:web:groups.example#atgrp");
    assert_eq!(
        group_client.provision_group_scope(),
        "rpc:org.atgrp.internal.provisionGroup?aud=did:web:groups.example%23atgrp"
    );

    let req = ProvisionGroupRequest::new(
        "rust.groups.example".parse().unwrap(),
        "Rust Community",
        COMBINED_SCOPE,
    );
    let provisioned = group_client.provision_group(&founder, req).await.unwrap();

    assert_eq!(provisioned.did.as_str(), GROUP_DID);
    assert_eq!(provisioned.session.member(), Some(FOUNDER_DID));
    assert_eq!(
        provisioned.meta.to_string(),
        format!("at:space/{GROUP_DID}/org.atgrp.meta/self")
    );
    assert_eq!(
        provisioned.members.to_string(),
        format!("at:space/{GROUP_DID}/org.atgrp.members/self")
    );
    // Split scopes returned by host cover the original combined request!
    let requested_set = ScopeSet::parse_strict(COMBINED_SCOPE).unwrap();
    assert!(provisioned.covers_scopes(&requested_set));
    // Founder stays the selected current account (select_as_current = false).
    assert_eq!(storage.get_current_did().await.unwrap(), Some(founder));
    // Group session was durably stored in OAuthClient with `member` preserved.
    let saved = oauth.session(&provisioned.did).await.unwrap().unwrap();
    assert_eq!(saved.member(), Some(FOUNDER_DID));

    // Verify dual-auth & retry invariants on the recorded wire attempts.
    let recorded = network.recorded.lock().unwrap();
    assert_eq!(recorded.provision_attempts.len(), 2);
    let a1 = &recorded.provision_attempts[0];
    let a2 = &recorded.provision_attempts[1];
    assert!(a1.authorization.as_deref().unwrap().starts_with("Bearer "));
    assert!(a2.authorization.as_deref().unwrap().starts_with("Bearer "));
    assert!(a1.dpop_claims.get("ath").is_none());
    assert!(a2.dpop_claims.get("ath").is_none());
    assert!(a1.dpop_claims.get("nonce").is_none());
    assert_eq!(a2.dpop_claims["nonce"], "srv-nonce-42");
    assert_ne!(a1.dpop_claims["jti"], a2.dpop_claims["jti"]);

    // Confidential client assertions must be freshly minted with distinct `jti`s per attempt.
    let ca1 = decode_jwt_claims(a1.body["clientAssertion"].as_str().unwrap());
    let ca2 = decode_jwt_claims(a2.body["clientAssertion"].as_str().unwrap());
    assert_ne!(ca1["jti"], ca2["jti"]);
    assert_eq!(ca1["aud"], HOST_ORIGIN);
    assert_eq!(
        a1.body["clientAssertionType"],
        "urn:ietf:params:oauth:client-assertion-type:jwt-bearer"
    );
    assert_eq!(sleeper.0.load(Ordering::SeqCst), 2);
}

#[tokio::test]
async fn provision_group_revokes_and_discards_on_did_pds_mismatch_and_timeout() {
    for (mode, expect_mismatch) in [
        (DidVerificationMode::WrongPds, true),
        (DidVerificationMode::AlwaysFailing, false),
    ] {
        let network = Arc::new(MockNetwork::new(mode));
        let storage = SessionStore::new(Arc::new(MemorySecretStore::new()), "grp-bad").unwrap();
        let oauth_config = OAuthConfig::new(
            CLIENT_ID,
            Url::parse(REDIRECT_URI).unwrap(),
            COMBINED_SCOPE,
            ClientAuth::Public,
        )
        .unwrap();
        let oauth = Arc::new(
            OAuthClient::new(network.clone(), network.clone(), storage, oauth_config).unwrap(),
        );
        let founder: Did = FOUNDER_DID.parse().unwrap();
        setup_founder_session(&oauth, &founder).await;

        let sleeper = Arc::new(InstantSleeper(AtomicUsize::new(0)));
        let host_cfg =
            GroupHostConfig::new(Url::parse(HOST_ORIGIN).unwrap(), HOST_DID.parse().unwrap())
                .unwrap();
        let client = GroupHostClient::new(host_cfg, Arc::clone(&oauth), network.clone())
            .unwrap()
            .with_sleeper(sleeper);

        let err = client
            .provision_group(
                &founder,
                ProvisionGroupRequest::new(
                    "rust.groups.example".parse().unwrap(),
                    "Rust",
                    "atproto",
                ),
            )
            .await
            .unwrap_err();

        if expect_mismatch {
            assert!(
                matches!(err, GroupHostError::DidHostMismatch { .. }),
                "{err:?}"
            );
        } else {
            assert!(
                matches!(err, GroupHostError::DidVerificationTimeout { .. }),
                "{err:?}"
            );
        }
        // Session MUST NOT be saved, and returned token MUST be revoked.
        let group_did: Did = GROUP_DID.parse().unwrap();
        assert!(oauth.session(&group_did).await.unwrap().is_none());
        assert!(
            network
                .recorded
                .lock()
                .unwrap()
                .revoked_tokens
                .iter()
                .any(|t| t == "prov-refresh-tok"),
            "failed DID verification must revoke returned group token"
        );
    }
}

#[tokio::test]
async fn provision_group_maps_host_and_repo_status_errors() {
    for (status, code, check) in [
        (
            StatusCode::FORBIDDEN,
            "NotAllowed",
            Box::new(|e: &GroupHostError| matches!(e, GroupHostError::NotAllowed(_)))
                as Box<dyn Fn(&GroupHostError) -> bool>,
        ),
        (
            StatusCode::BAD_REQUEST,
            "UntrustedApp",
            Box::new(|e| matches!(e, GroupHostError::UntrustedApp(_))),
        ),
        (
            StatusCode::BAD_REQUEST,
            "HandleTaken",
            Box::new(|e| matches!(e, GroupHostError::HandleTaken(_))),
        ),
        (
            StatusCode::BAD_REQUEST,
            "RepoDeactivated",
            Box::new(|e| {
                matches!(
                    e,
                    GroupHostError::AccountStatus(s) if s.status.reason == Some(AccountStatusReason::Deactivated)
                )
            }),
        ),
        (
            StatusCode::BAD_REQUEST,
            "RepoTakendown",
            Box::new(|e| {
                matches!(
                    e,
                    GroupHostError::AccountStatus(s) if s.status.reason == Some(AccountStatusReason::Takendown)
                )
            }),
        ),
    ] {
        let mut net = MockNetwork::new(DidVerificationMode::Immediate);
        net.require_dpop_nonce = false;
        net.provision_error = Some((status, code, "denied"));
        let network = Arc::new(net);
        let storage = SessionStore::new(Arc::new(MemorySecretStore::new()), "grp-err").unwrap();
        let oauth_config = OAuthConfig::new(
            CLIENT_ID,
            Url::parse(REDIRECT_URI).unwrap(),
            "atproto",
            ClientAuth::Public,
        )
        .unwrap();
        let oauth = Arc::new(
            OAuthClient::new(network.clone(), network.clone(), storage, oauth_config).unwrap(),
        );
        let founder: Did = FOUNDER_DID.parse().unwrap();
        setup_founder_session(&oauth, &founder).await;

        let host_cfg =
            GroupHostConfig::new(Url::parse(HOST_ORIGIN).unwrap(), HOST_DID.parse().unwrap())
                .unwrap();
        let client = GroupHostClient::new(host_cfg, oauth, network).unwrap();
        let err = client
            .provision_group(
                &founder,
                ProvisionGroupRequest::new(
                    "rust.groups.example".parse().unwrap(),
                    "Rust",
                    "atproto",
                ),
            )
            .await
            .unwrap_err();
        assert!(check(&err), "unexpected error for {code}: {err:?}");
    }
}

#[tokio::test]
async fn sign_in_as_group_preserves_member_and_enforces_split_scope_requirements() {
    let network = Arc::new(MockNetwork::new(DidVerificationMode::Immediate));
    let storage = SessionStore::new(Arc::new(MemorySecretStore::new()), "grp-signin").unwrap();
    let oauth_config = OAuthConfig::new(
        CLIENT_ID,
        Url::parse(REDIRECT_URI).unwrap(),
        COMBINED_SCOPE,
        ClientAuth::Public,
    )
    .unwrap();
    let oauth = Arc::new(
        OAuthClient::new(network.clone(), network.clone(), storage, oauth_config).unwrap(),
    );
    let host_cfg =
        GroupHostConfig::new(Url::parse(HOST_ORIGIN).unwrap(), HOST_DID.parse().unwrap()).unwrap();
    let client = GroupHostClient::new(host_cfg, Arc::clone(&oauth), network.clone()).unwrap();

    let pending = client
        .sign_in_as_group(None, OAuthStartOptions::default())
        .await
        .unwrap();
    let callback = Url::parse_with_params(
        REDIRECT_URI,
        &[
            ("code", "auth-code-1"),
            ("state", &pending.state),
            ("iss", HOST_ORIGIN),
        ],
    )
    .unwrap();

    let required = ScopeSet::parse_strict(COMBINED_SCOPE).unwrap();
    let group_session = client
        .complete_group_sign_in_requiring_scopes(&callback, &required)
        .await
        .unwrap();
    assert_eq!(group_session.group_did().as_str(), GROUP_DID);
    assert_eq!(group_session.approving_member_did(), Some(FOUNDER_DID));
    assert!(group_session.covers_scopes(&required));

    // When host narrows grant below required scopes, session is revoked & rejected.
    let mut narrowed_net = MockNetwork::new(DidVerificationMode::Immediate);
    narrowed_net.sign_in_return_narrowed_scope = true;
    let narrowed_net = Arc::new(narrowed_net);
    let storage2 = SessionStore::new(Arc::new(MemorySecretStore::new()), "grp-narrow").unwrap();
    let oauth2 = Arc::new(
        OAuthClient::new(
            narrowed_net.clone(),
            narrowed_net.clone(),
            storage2,
            OAuthConfig::new(
                CLIENT_ID,
                Url::parse(REDIRECT_URI).unwrap(),
                COMBINED_SCOPE,
                ClientAuth::Public,
            )
            .unwrap(),
        )
        .unwrap(),
    );
    let client2 = GroupHostClient::new(
        GroupHostConfig::new(Url::parse(HOST_ORIGIN).unwrap(), HOST_DID.parse().unwrap()).unwrap(),
        Arc::clone(&oauth2),
        narrowed_net.clone(),
    )
    .unwrap();
    let pending2 = client2
        .sign_in_as_group(None, OAuthStartOptions::default())
        .await
        .unwrap();
    let cb2 = Url::parse_with_params(
        REDIRECT_URI,
        &[
            ("code", "auth-code-2"),
            ("state", &pending2.state),
            ("iss", HOST_ORIGIN),
        ],
    )
    .unwrap();
    let err = client2
        .complete_group_sign_in_requiring_scopes(&cb2, &required)
        .await
        .unwrap_err();
    assert!(matches!(
        err,
        GroupHostError::InsufficientGroupScopes { .. }
    ));
    assert!(
        oauth2
            .session(&GROUP_DID.parse().unwrap())
            .await
            .unwrap()
            .is_none()
    );
}

#[tokio::test]
async fn proxy_and_direct_helpers_work_for_all_atgrp_endpoints() {
    let network = Arc::new(MockNetwork::new(DidVerificationMode::Immediate));
    let storage = SessionStore::new(Arc::new(MemorySecretStore::new()), "grp-api").unwrap();
    let oauth_config = OAuthConfig::new(
        CLIENT_ID,
        Url::parse(REDIRECT_URI).unwrap(),
        "atproto",
        ClientAuth::Public,
    )
    .unwrap();
    let oauth = Arc::new(
        OAuthClient::new(network.clone(), network.clone(), storage, oauth_config).unwrap(),
    );
    let founder: Did = FOUNDER_DID.parse().unwrap();
    setup_founder_session(&oauth, &founder).await;

    let host_cfg =
        GroupHostConfig::new(Url::parse(HOST_ORIGIN).unwrap(), HOST_DID.parse().unwrap()).unwrap();
    let client = GroupHostClient::new(host_cfg, Arc::clone(&oauth), network.clone()).unwrap();

    let xrpc = XrpcClient::new(Url::parse(FOUNDER_PDS).unwrap(), network.clone())
        .unwrap()
        .with_auth_provider(Arc::new(oauth.session_auth(founder.clone())));
    let proxy_auth = GroupCallAuth::proxy_via_pds(xrpc);
    let direct_auth = GroupCallAuth::DirectServiceAuth {
        member_did: founder.clone(),
    };
    let group_did: Did = GROUP_DID.parse().unwrap();
    let meta_space: SpaceRef = format!("at:space/{GROUP_DID}/org.atgrp.meta/self")
        .parse()
        .unwrap();

    // Proxy-routed calls attach `atproto-proxy: did:web:groups.example#atgrp`.
    let group_view = client.get_group(&proxy_auth, &group_did).await.unwrap();
    assert_eq!(group_view.group.did, group_did);

    let actor_groups = client
        .get_actor_groups(
            &proxy_auth,
            &AtIdentifier::Did(founder.clone()),
            Some(25),
            None,
        )
        .await
        .unwrap();
    assert_eq!(actor_groups.groups.len(), 1);

    let members = client
        .list_members(&proxy_auth, &group_did, None, Some(10), None)
        .await
        .unwrap();
    assert_eq!(members.members.len(), 1);

    let records = client
        .list_space_records(
            &proxy_auth,
            &ListSpaceRecordsParams::new(group_did.clone(), meta_space.clone()),
        )
        .await
        .unwrap();
    assert_eq!(records.records.len(), 1);

    let redeemed = client
        .redeem_admission(&direct_auth, "mock.admission.jwt")
        .await
        .unwrap();
    assert_eq!(redeemed.issuer.as_str(), "did:web:app.example");

    let join = client
        .request_join(&proxy_auth, &group_did, None, Some("hello".into()))
        .await
        .unwrap();
    assert_eq!(join.status.as_str(), "admitted");
    client
        .cancel_join_request(&direct_auth, &group_did)
        .await
        .unwrap();
    client.leave_group(&proxy_auth, &group_did).await.unwrap();

    // `get_group_auth` uses direct service auth + DPoP proof with nonce retry.
    let dpop_key = SoftwareDpopSigner::generate().unwrap();
    let group_auth = client
        .get_group_auth(&founder, &group_did, &meta_space, &dpop_key)
        .await
        .unwrap();
    assert_eq!(group_auth.did, group_did);
    assert_eq!(group_auth.access_jwt, "short-lived-group-jwt");

    let recorded = network.recorded.lock().unwrap();
    assert_eq!(recorded.get_group_auth_attempts, 2);
    assert!(recorded.proxy_headers.len() >= 6);
    for (path, header_val) in &recorded.proxy_headers {
        assert_eq!(
            header_val.as_deref(),
            Some("did:web:groups.example#atgrp"),
            "missing #atgrp proxy header on {path}"
        );
    }
    assert!(recorded.direct_auth_headers.len() >= 2);
    for (path, auth_val) in &recorded.direct_auth_headers {
        assert!(
            auth_val
                .as_deref()
                .is_some_and(|v| v.starts_with("Bearer ")),
            "missing Bearer service-auth on direct call {path}"
        );
    }

    let handle: Handle = "rust.groups.example".parse().unwrap();
    assert_eq!(
        client.console_group_url(&handle).unwrap().as_str(),
        "https://groups.example/g/rust.groups.example"
    );
}

#[tokio::test]
async fn founder_admission_signs_es256_and_es256k_with_required_claims() {
    let issuer: Did = "did:web:app.example".parse().unwrap();
    let subject: Did = FOUNDER_DID.parse().unwrap();
    let aud: ServiceRef = "did:web:groups.example#atgrp".parse().unwrap();
    let req = FounderAdmissionRequest::new(issuer.clone(), subject.clone(), aud.clone())
        .with_issued_at(1_800_000_000);

    let p256 = P256Keypair::generate().unwrap();
    let k256 = K256Keypair::generate().unwrap();

    for (signer, expected_alg, pubkey) in [
        (
            &p256 as &dyn petrel::crypto::ATProtoSigner,
            "ES256",
            p256.public_key(),
        ),
        (
            &k256 as &dyn petrel::crypto::ATProtoSigner,
            "ES256K",
            k256.public_key(),
        ),
    ] {
        let token = create_founder_admission(&req, signer).await.unwrap();
        let parts: Vec<&str> = token.split('.').collect();
        assert_eq!(parts.len(), 3);
        let header: Value =
            serde_json::from_slice(&JWTBase64URL::decode(parts[0], 4096).unwrap()).unwrap();
        let claims: Value =
            serde_json::from_slice(&JWTBase64URL::decode(parts[1], 4096).unwrap()).unwrap();
        let sig = JWTBase64URL::decode(parts[2], 4096).unwrap();
        let signing_input = format!("{}.{}", parts[0], parts[1]);
        assert!(
            pubkey.is_valid_signature(
                &sig,
                signing_input.as_bytes(),
                ATProtoSignatureVerificationOptions::default(),
            ),
            "signature must verify"
        );

        assert_eq!(header["alg"], expected_alg);
        assert_eq!(header["typ"], "JWT");
        assert_eq!(claims["iss"], issuer.as_str());
        assert_eq!(claims["sub"], subject.as_str());
        assert_eq!(claims["aud"], aud.to_string());
        assert_eq!(claims["lxm"], REDEEM_ADMISSION_NSID);
        assert_eq!(claims["iat"], 1_800_000_000);
        assert_eq!(claims["exp"], 1_800_000_600);
        assert!(claims["jti"].as_str().is_some_and(|s| !s.is_empty()));

        let url = console_admission_url(&Url::parse(HOST_ORIGIN).unwrap(), &token).unwrap();
        assert_eq!(url.path(), "/new");
        assert_eq!(query_param(&url, "admit").as_deref(), Some(token.as_str()));
    }

    // Reject out-of-range lifetimes.
    let too_long = req.with_lifetime(Duration::from_secs(7_200));
    assert!(matches!(
        create_founder_admission(&too_long, &p256).await,
        Err(GroupHostError::InvalidRequest(_))
    ));
}

#[test]
fn org_atgrp_policy_builder_validates_normalizes_and_roundtrips() {
    let combined = SpacePermission::parse(
        "space:online.tidder.communitySpace?authority=self&collection=online.tidder.post&manage=update",
    )
    .unwrap();
    let admin_grant = OrgAtgrpRoleGrant::new("admin")
        .read(true)
        .write(true)
        .space_permission(&combined)
        .unwrap();

    let policy = OrgAtgrpPolicyBuilder::new()
        .public_read(false)
        .unlisted(true)
        .grant(admin_grant)
        .member_read_write()
        .build()
        .unwrap();

    assert_eq!(policy.public_read, Some(false));
    assert_eq!(policy.unlisted, Some(true));
    assert_eq!(policy.grants.len(), 2);
    let admin_perms = policy.grants[0].permissions.as_ref().unwrap();
    assert_eq!(admin_perms.len(), 2);
    assert!(admin_perms[0].contains("collection=online.tidder.post"));
    assert!(!admin_perms[0].contains("manage="));
    assert!(admin_perms[1].contains("manage=update"));
    assert!(!admin_perms[1].contains("collection="));

    let tagged = encode_tagged_policy(&policy).unwrap();
    let decoded = decode_policy(tagged).unwrap();
    assert_eq!(decoded.grants.len(), 2);
    assert_eq!(decoded.public_read, Some(false));

    // Reject duplicate roles.
    let dup = OrgAtgrpPolicyBuilder::new()
        .member_read_only()
        .member_read_write()
        .build()
        .unwrap_err();
    assert_eq!(dup, PolicyBuildError::DuplicateRole("member".to_owned()));

    // Reject invalid rkey.
    let bad_rkey = OrgAtgrpPolicyBuilder::new()
        .with_role_grant("..", true, false, Vec::<String>::new())
        .build()
        .unwrap_err();
    assert!(matches!(bad_rkey, PolicyBuildError::InvalidRoleKey(_)));

    // Reject empty permission string.
    let empty_perm = OrgAtgrpPolicyBuilder::new()
        .with_role_grant("admin", true, true, [""])
        .build()
        .unwrap_err();
    assert!(matches!(
        empty_perm,
        PolicyBuildError::InvalidPermissionLength { .. }
    ));
}

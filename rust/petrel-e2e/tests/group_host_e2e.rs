#![cfg(not(target_arch = "wasm32"))]

//! Live local end-to-end test driving the real `bluesky-social/group-host`
//! binary (`v0.16.0`) with Petrel's `OAuthClient` + `GroupHostClient`:
//!
//! 1. Spawns an in-process local PLC directory accepting real signed PLC
//!    genesis ops from `group-host` and serving DID documents for the founder,
//!    the vouching app, and newly provisioned groups.
//! 2. Spawns an in-process founder PDS serving OAuth metadata and real ES256
//!    `com.atproto.server.getServiceAuth` tokens signed by the founder's key.
//! 3. Spawns the real `group-host` binary with `INVITE_REQUIRED=true`,
//!    `FOUNDER_ISSUERS=<app_did>`, and `PROVISIONING_CLIENTS=*`.
//! 4. Verifies end-to-end:
//!    - `provision_group` fails with `NotAllowed` before founder admission.
//!    - `create_founder_admission` + `redeem_admission` admits the founder
//!      (signature verified by `group-host` against the app's DID document).
//!    - `provision_group` completes dual auth (`getServiceAuth` + ephemeral
//!      DPoP with `use_dpop_nonce` retry), verifies the newly published group
//!      DID document's `#atproto_pds` via the local PLC, adopts the session with
//!      `member == Some(founder_did)`, and verifies split-scope coverage.
//!    - Adopted group session executes real DPoP-authenticated `getSession`
//!      and `OAuthClient::refresh` against `group-host`.
//!    - `get_group`, `get_actor_groups`, `list_members`, `list_space_records`,
//!      and `get_group_auth` all succeed against the live `group-host`.

use std::{
    collections::HashMap,
    io::{BufRead, BufReader},
    net::{Ipv4Addr, TcpListener as StdTcpListener},
    path::PathBuf,
    process::{Child, Command, Stdio},
    sync::{
        Arc, Mutex,
        atomic::{AtomicU64, Ordering},
    },
    time::Duration,
};

use axum::{
    Router,
    extract::{Path, State},
    http::{StatusCode, Uri, header},
    response::IntoResponse,
    routing::get,
};
use bytes::Bytes;
use petrel::{
    crypto::{ATProtoKeypair, ATProtoSigner, JWTBase64URL, P256Keypair, SoftwareDpopSigner},
    identity::{DnsError, DnsResolver, IdentityOptions, IdentityResolver},
    net::ReqwestTransport,
    oauth::{
        AdoptedOAuthSession, OAuthClient, OAuthConfig, OAuthIdentityAdapter, OAuthStartOptions,
    },
    storage::{MemorySecretStore, SessionStore},
    xrpc::{CallOptions, XrpcClient},
};
use petrel_core::{AtIdentifier, Did, ServiceRef};
use petrel_groups::{
    FounderAdmissionRequest, GroupCallAuth, GroupHostClient, GroupHostConfig, GroupHostError,
    ListSpaceRecordsParams, ProvisionGroupRequest, create_founder_admission,
};
use petrel_oauth_scopes::ScopeSet;
use serde_json::{Value, json};
use tokio::{net::TcpListener, task::JoinHandle};
use url::Url;

const FOUNDER_DID: &str = "did:plc:founderabcdef234567abcde";
const FOUNDER_HANDLE: &str = "founder.e2e.test";
const APP_DID: &str = "did:plc:vouchappabcdef234567abcd";
const HOST_DID: &str = "did:web:groups.e2e.test";

struct EmptyDns;

impl DnsResolver for EmptyDns {
    fn txt(&self, _name: &str) -> impl std::future::Future<Output = Result<Vec<String>, DnsError>> {
        std::future::ready(Ok(Vec::new()))
    }

    fn lookup_ip(
        &self,
        _host: &str,
    ) -> impl std::future::Future<Output = Result<Vec<std::net::IpAddr>, DnsError>> {
        std::future::ready(Ok(Vec::new()))
    }
}

fn find_group_host_bin() -> Option<PathBuf> {
    if let Ok(path) = std::env::var("GROUP_HOST_BIN") {
        let p = PathBuf::from(path);
        if p.is_file() {
            return Some(p);
        }
    }
    let default =
        PathBuf::from("/Users/joshlacalamito/Developer/group-host/target/debug/group-host");
    if default.is_file() {
        return Some(default);
    }
    None
}

fn json_resp(content_type: &'static str, value: &Value) -> impl IntoResponse + use<> {
    (
        StatusCode::OK,
        [(header::CONTENT_TYPE, content_type)],
        serde_json::to_vec(value).unwrap(),
    )
}

type PlcStore = Arc<Mutex<HashMap<String, Value>>>;
type PlcState = (PlcStore, PlcStore);
type FounderPdsState = (String, String, Arc<P256Keypair>, Arc<AtomicU64>);

struct LocalPlc {
    origin: Url,
    docs: PlcStore,
    ops: PlcStore,
    task: JoinHandle<std::io::Result<()>>,
}

impl LocalPlc {
    async fn start() -> Self {
        let docs: PlcStore = Arc::new(Mutex::new(HashMap::new()));
        let ops: PlcStore = Arc::new(Mutex::new(HashMap::new()));

        let state: PlcState = (Arc::clone(&docs), Arc::clone(&ops));
        let app = Router::new()
            .route(
                "/{did}",
                get(
                    |State((docs, _)): State<PlcState>, Path(did): Path<String>| async move {
                        if let Some(doc) = docs.lock().unwrap().get(&did).cloned() {
                            json_resp("application/did+ld+json", &doc).into_response()
                        } else {
                            StatusCode::NOT_FOUND.into_response()
                        }
                    },
                )
                .post(
                    |State((docs, ops)): State<PlcState>, Path(did): Path<String>, body: Bytes| async move {
                        let op: Value = serde_json::from_slice(&body).unwrap();
                        // Build a W3C DID document from `group-host`'s PLC operation JSON.
                        let mut methods = Vec::new();
                        if let Some(vm) = op.get("verificationMethods").and_then(Value::as_object) {
                            for (name, key) in vm {
                                if let Some(key_str) = key.as_str() {
                                    let multibase = key_str.strip_prefix("did:key:").unwrap_or(key_str);
                                    methods.push(json!({
                                        "id": format!("{did}#{name}"),
                                        "type": "Multikey",
                                        "controller": did,
                                        "publicKeyMultibase": multibase,
                                    }));
                                }
                            }
                        }
                        let mut services = Vec::new();
                        if let Some(svcs) = op.get("services").and_then(Value::as_object) {
                            for (name, svc) in svcs {
                                services.push(json!({
                                    "id": format!("#{name}"),
                                    "type": svc["type"],
                                    "serviceEndpoint": svc["endpoint"],
                                }));
                            }
                        }
                        let doc = json!({
                            "@context": [
                                "https://www.w3.org/ns/did/v1",
                                "https://w3id.org/security/multikey/v1"
                            ],
                            "id": did,
                            "alsoKnownAs": op.get("alsoKnownAs").cloned().unwrap_or_else(|| json!([])),
                            "verificationMethod": methods,
                            "service": services,
                        });
                        docs.lock().unwrap().insert(did.clone(), doc);
                        ops.lock().unwrap().insert(did, op);
                        StatusCode::OK
                    },
                ),
            )
            .route(
                "/{did}/log/last",
                get(
                    |State((_, ops)): State<PlcState>, Path(did): Path<String>| async move {
                        if let Some(op) = ops.lock().unwrap().get(&did).cloned() {
                            json_resp("application/json", &op).into_response()
                        } else {
                            StatusCode::NOT_FOUND.into_response()
                        }
                    },
                ),
            )
            .with_state(state);

        let listener = TcpListener::bind((Ipv4Addr::LOCALHOST, 0)).await.unwrap();
        let origin = Url::parse(&format!("http://{}", listener.local_addr().unwrap())).unwrap();
        let task = tokio::spawn(async move { axum::serve(listener, app).await });
        Self {
            origin,
            docs,
            ops,
            task,
        }
    }

    fn register_did(&self, did: &str, handle: &str, key: &P256Keypair, pds_origin: Option<&Url>) {
        let mut services = Vec::new();
        if let Some(pds) = pds_origin {
            services.push(json!({
                "id": "#atproto_pds",
                "type": "AtprotoPersonalDataServer",
                "serviceEndpoint": pds.as_str().trim_end_matches('/'),
            }));
        }
        let doc = json!({
            "@context": [
                "https://www.w3.org/ns/did/v1",
                "https://w3id.org/security/multikey/v1"
            ],
            "id": did,
            "alsoKnownAs": [format!("at://{handle}")],
            "verificationMethod": [{
                "id": format!("{did}#atproto"),
                "type": "Multikey",
                "controller": did,
                "publicKeyMultibase": key.multikey(),
            }],
            "service": services,
        });
        self.docs.lock().unwrap().insert(did.to_owned(), doc);
        let _ = &self.ops;
    }
}

impl Drop for LocalPlc {
    fn drop(&mut self) {
        self.task.abort();
    }
}

struct MiniFounderPds {
    origin: Url,
    task: JoinHandle<std::io::Result<()>>,
}

impl MiniFounderPds {
    async fn handle_get_service_auth(
        State((_, founder_did, founder_key, jti_seq)): State<FounderPdsState>,
        uri: Uri,
    ) -> impl IntoResponse {
        let params: HashMap<String, String> = uri
            .query()
            .map(|q| {
                url::form_urlencoded::parse(q.as_bytes())
                    .into_owned()
                    .collect()
            })
            .unwrap_or_default();
        let aud = params.get("aud").cloned().unwrap_or_default();
        let lxm = params.get("lxm").cloned();
        let now = std::time::SystemTime::now()
            .duration_since(std::time::UNIX_EPOCH)
            .unwrap()
            .as_secs();
        let exp = params
            .get("exp")
            .and_then(|v| v.parse::<u64>().ok())
            .unwrap_or(now + 60);
        let seq = jti_seq.fetch_add(1, Ordering::Relaxed);
        let jti = format!("jti-{now}-{seq}");
        let header = JWTBase64URL::encode(br#"{"alg":"ES256","typ":"JWT"}"#);
        let mut claims = json!({
            "iss": founder_did,
            "aud": aud,
            "iat": now,
            "exp": exp,
            "jti": jti,
        });
        if let Some(lxm) = lxm {
            claims["lxm"] = json!(lxm);
        }
        let claims_b64 = JWTBase64URL::encode(&serde_json::to_vec(&claims).unwrap());
        let signing_input = format!("{header}.{claims_b64}");
        let sig = founder_key.sign(signing_input.as_bytes()).await.unwrap();
        let token = format!("{signing_input}.{}", JWTBase64URL::encode(&sig));
        json_resp("application/json", &json!({ "token": token }))
    }

    async fn start(founder_did: String, founder_key: Arc<P256Keypair>) -> Self {
        let listener = TcpListener::bind((Ipv4Addr::LOCALHOST, 0)).await.unwrap();
        let origin = Url::parse(&format!("http://{}", listener.local_addr().unwrap())).unwrap();
        let origin_str = origin.as_str().trim_end_matches('/').to_owned();

        let jti_seq = Arc::new(AtomicU64::new(1));
        let state: FounderPdsState = (origin_str, founder_did, founder_key, jti_seq);
        let app = Router::new()
            .route(
                "/.well-known/oauth-protected-resource",
                get(|State((origin_str, _, _, _)): State<FounderPdsState>| async move {
                    json_resp(
                        "application/json",
                        &json!({
                            "resource": origin_str,
                            "authorization_servers": [origin_str],
                        }),
                    )
                }),
            )
            .route(
                "/.well-known/oauth-authorization-server",
                get(|State((origin_str, _, _, _)): State<FounderPdsState>| async move {
                    json_resp(
                        "application/json",
                        &json!({
                            "issuer": origin_str,
                            "authorization_endpoint": format!("{origin_str}/oauth/authorize"),
                            "token_endpoint": format!("{origin_str}/oauth/token"),
                            "pushed_authorization_request_endpoint": format!("{origin_str}/oauth/par"),
                            "revocation_endpoint": format!("{origin_str}/oauth/revoke"),
                            "response_types_supported": ["code"],
                            "grant_types_supported": ["authorization_code", "refresh_token"],
                            "code_challenge_methods_supported": ["S256"],
                            "token_endpoint_auth_methods_supported": ["none"],
                            "token_endpoint_auth_signing_alg_values_supported": ["ES256"],
                            "scopes_supported": ["atproto"],
                            "dpop_signing_alg_values_supported": ["ES256"],
                            "authorization_response_iss_parameter_supported": true,
                            "require_pushed_authorization_requests": true,
                            "client_id_metadata_document_supported": true
                        }),
                    )
                }),
            )
            .route(
                "/xrpc/com.atproto.server.getServiceAuth",
                get(Self::handle_get_service_auth),
            )
            .with_state(state);

        let task = tokio::spawn(async move { axum::serve(listener, app).await });
        Self { origin, task }
    }
}

impl Drop for MiniFounderPds {
    fn drop(&mut self) {
        self.task.abort();
    }
}

struct GroupHostProcess {
    child: Child,
    origin: Url,
    _data_dir: tempfile::TempDir,
}

impl GroupHostProcess {
    fn spawn(bin: &PathBuf, plc_url: &Url, founder_issuers: &str) -> Self {
        let data_dir = tempfile::tempdir().unwrap();
        // Reserve a free loopback port so `PUBLIC_URL` matches the bound port.
        let port = {
            let probe = StdTcpListener::bind((Ipv4Addr::LOCALHOST, 0)).unwrap();
            probe.local_addr().unwrap().port()
        };
        let public_url = format!("http://127.0.0.1:{port}");
        let mut child = Command::new(bin)
            .env("PORT", port.to_string())
            .env("PUBLIC_URL", &public_url)
            .env("SERVICE_DID", HOST_DID)
            .env("HANDLE_DOMAIN", ".groups.test")
            .env("DATA_DIR", data_dir.path())
            .env("PLC_URL", plc_url.as_str().trim_end_matches('/'))
            .env("DID_WEB_SCHEME", "http")
            .env("INVITE_REQUIRED", "true")
            .env("FOUNDER_ISSUERS", founder_issuers)
            .env("PROVISIONING_CLIENTS", "*")
            .env("RATE_LIMITS", "off")
            .env("RUST_LOG", "warn")
            .stdout(Stdio::piped())
            .stderr(Stdio::inherit())
            .spawn()
            .expect("spawn group-host");

        let stdout = child.stdout.take().expect("group-host stdout");
        let mut reader = BufReader::new(stdout);
        let mut line = String::new();
        reader.read_line(&mut line).expect("read listening line");
        assert!(
            line.trim().starts_with("listening on "),
            "unexpected group-host startup line: {line:?}"
        );
        std::thread::spawn(move || {
            let mut sink = String::new();
            while reader.read_line(&mut sink).unwrap_or(0) > 0 {
                sink.clear();
            }
        });

        Self {
            child,
            origin: Url::parse(&public_url).unwrap(),
            _data_dir: data_dir,
        }
    }
}

impl Drop for GroupHostProcess {
    fn drop(&mut self) {
        let _ = self.child.kill();
        let _ = self.child.wait();
    }
}

#[tokio::test]
#[allow(clippy::too_many_lines)]
async fn live_group_host_admission_provision_adopt_refresh_and_queries() {
    let Some(bin) = find_group_host_bin() else {
        eprintln!(
            "skipping live group-host E2E: binary not found (set GROUP_HOST_BIN or build /Users/joshlacalamito/Developer/group-host)"
        );
        return;
    };

    let plc = LocalPlc::start().await;
    let founder_key = Arc::new(P256Keypair::generate().unwrap());
    let app_key = P256Keypair::generate().unwrap();
    let founder_pds = MiniFounderPds::start(FOUNDER_DID.to_owned(), Arc::clone(&founder_key)).await;
    plc.register_did(
        FOUNDER_DID,
        FOUNDER_HANDLE,
        &founder_key,
        Some(&founder_pds.origin),
    );
    plc.register_did(APP_DID, "app.e2e.test", &app_key, None);

    let host = GroupHostProcess::spawn(&bin, &plc.origin, APP_DID);
    let transport = Arc::new(ReqwestTransport::new().unwrap());
    let id_opts = IdentityOptions {
        plc_directory: plc.origin.clone(),
        allow_development_identifiers: true,
        ..IdentityOptions::default()
    };
    let id_resolver = IdentityResolver::new(transport.clone(), EmptyDns, id_opts);
    let oauth_resolver =
        Arc::new(OAuthIdentityAdapter::new(id_resolver).with_loopback_development());

    let requested_scope = "atproto \
        space:online.tidder.communitySpace?authority=self&collection=online.tidder.community&collection=online.tidder.post&manage=create&manage=update";
    let oauth_config = OAuthConfig::loopback(14567, "/cb", requested_scope).unwrap();
    let storage = SessionStore::new(Arc::new(MemorySecretStore::new()), "e2e-groups").unwrap();
    let oauth = Arc::new(
        OAuthClient::new(
            transport.clone(),
            oauth_resolver.clone(),
            storage,
            oauth_config,
        )
        .unwrap(),
    );

    // Seed founder personal session bound to our mini founder PDS.
    let founder_did: Did = FOUNDER_DID.parse().unwrap();
    let founder_key_handle = oauth.create_ephemeral_dpop_key().await.unwrap();
    let founder_tok_json = serde_json::to_vec(&json!({
        "access_token": "e2e-founder-access",
        "refresh_token": "e2e-founder-refresh",
        "token_type": "DPoP",
        "expires_in": 3600,
        "sub": FOUNDER_DID,
        "scope": "atproto",
        "dpop_jkt": founder_key_handle.jkt(),
    }))
    .unwrap();
    oauth
        .adopt_oauth_session(
            founder_key_handle,
            AdoptedOAuthSession {
                token_response_json: Bytes::from(founder_tok_json),
                expected_did: founder_did.clone(),
                expected_pds: founder_pds.origin.clone(),
                handle: Some(FOUNDER_HANDLE.parse().unwrap()),
                select_as_current: true,
            },
        )
        .await
        .unwrap();

    let host_did: Did = HOST_DID.parse().unwrap();
    let host_cfg = GroupHostConfig::new_loopback(host.origin.clone(), host_did.clone())
        .unwrap()
        .with_did_verification_delays(vec![
            Duration::from_millis(0),
            Duration::from_millis(100),
            Duration::from_millis(250),
        ]);
    let client =
        GroupHostClient::new(host_cfg, Arc::clone(&oauth), oauth_resolver.clone()).unwrap();

    // 1. Before admission, INVITE_REQUIRED=true must reject provisionGroup with NotAllowed.
    let first_attempt = client
        .provision_group(
            &founder_did,
            ProvisionGroupRequest::new(
                "rustclub.groups.test".parse().unwrap(),
                "Rust Club",
                requested_scope,
            ),
        )
        .await
        .unwrap_err();
    assert!(
        matches!(first_attempt, GroupHostError::NotAllowed(_)),
        "expected NotAllowed before founder admission, got {first_attempt:?}"
    );

    // 2. Mint real ES256 founder admission JWT and redeem it against live `group-host`.
    let admission_req = FounderAdmissionRequest::new(
        APP_DID.parse().unwrap(),
        founder_did.clone(),
        ServiceRef::parse(&format!("{HOST_DID}#atgrp")).unwrap(),
    );
    let admission_jwt = create_founder_admission(&admission_req, &app_key)
        .await
        .unwrap();
    let direct_auth = GroupCallAuth::DirectServiceAuth {
        member_did: founder_did.clone(),
    };
    let redeemed = client
        .redeem_admission(&direct_auth, &admission_jwt)
        .await
        .unwrap();
    assert_eq!(redeemed.issuer.as_str(), APP_DID);

    // 3. Provision group against live `group-host` (hits real DPoP nonce challenge + retry,
    //    creates real did:plc genesis op in our local PLC, verifies #atproto_pds, adopts session).
    let provisioned = client
        .provision_group(
            &founder_did,
            ProvisionGroupRequest::new(
                "rustclub.groups.test".parse().unwrap(),
                "Rust Club",
                requested_scope,
            ),
        )
        .await
        .unwrap();
    assert!(provisioned.did.as_str().starts_with("did:plc:"));
    assert_eq!(provisioned.session.member(), Some(FOUNDER_DID));
    let required_scopes = ScopeSet::parse_strict(requested_scope).unwrap();
    assert!(
        provisioned.covers_scopes(&required_scopes),
        "live group-host split scope `{}` must cover `{requested_scope}`",
        provisioned.session.scope()
    );

    verify_live_group_session_and_queries(
        &client,
        &oauth,
        &transport,
        &host.origin,
        &founder_did,
        &direct_auth,
        &provisioned,
    )
    .await;
}

async fn verify_live_group_session_and_queries(
    client: &GroupHostClient,
    oauth: &Arc<OAuthClient>,
    transport: &Arc<ReqwestTransport>,
    host_origin: &Url,
    founder_did: &Did,
    direct_auth: &GroupCallAuth,
    provisioned: &petrel_groups::ProvisionedGroup,
) {
    // 4. Adopted group session works for real DPoP-authenticated `getSession` and token refresh!
    let group_xrpc = XrpcClient::new(host_origin.clone(), transport.clone())
        .unwrap()
        .with_auth_provider(Arc::new(oauth.session_auth(provisioned.did.clone())));
    let mut call_opts = CallOptions::default();
    call_opts.transport.allow_loopback = true;
    let sess_resp = group_xrpc
        .query(
            "com.atproto.server.getSession",
            std::iter::empty::<(&str, &str)>(),
            &call_opts,
        )
        .await
        .unwrap();
    let sess_json: Value = serde_json::from_slice(&sess_resp.body).unwrap();
    assert_eq!(sess_json["did"], provisioned.did.as_str());
    assert_eq!(sess_json["active"], true);

    let refreshed = oauth.refresh(&provisioned.did, true).await.unwrap();
    assert_eq!(refreshed.did, provisioned.did);
    assert_eq!(refreshed.member(), Some(FOUNDER_DID));

    // 5. Query live host via direct service auth (`get_group`, `get_actor_groups`, `list_members`,
    //    `list_space_records`, `get_group_auth`) and start interactive `sign_in_as_group` PAR.
    let group_view = client
        .get_group(direct_auth, &provisioned.did)
        .await
        .unwrap();
    assert_eq!(group_view.group.did, provisioned.did);

    let actor_groups = client
        .get_actor_groups(
            direct_auth,
            &AtIdentifier::Did(founder_did.clone()),
            Some(20),
            None,
        )
        .await
        .unwrap();
    assert_eq!(actor_groups.groups.len(), 1);
    assert_eq!(actor_groups.groups[0].did, provisioned.did);

    let members = client
        .list_members(direct_auth, &provisioned.did, None, Some(20), None)
        .await
        .unwrap();
    assert_eq!(members.members.len(), 1);
    assert_eq!(members.members[0].actor.did, *founder_did);

    let space_records = client
        .list_space_records(
            direct_auth,
            &ListSpaceRecordsParams::new(provisioned.did.clone(), provisioned.meta.clone()),
        )
        .await
        .unwrap();
    assert_ne!(space_records.records.len(), 0);

    let ga_dpop = SoftwareDpopSigner::generate().unwrap();
    let group_auth = client
        .get_group_auth(founder_did, &provisioned.did, &provisioned.meta, &ga_dpop)
        .await
        .unwrap();
    assert_eq!(group_auth.did, provisioned.did);
    assert_ne!(group_auth.access_jwt, "");

    let pending_signin = client
        .sign_in_as_group(None, OAuthStartOptions::default())
        .await
        .unwrap();
    assert!(
        pending_signin
            .authorize_url
            .as_str()
            .contains("request_uri=")
    );
}

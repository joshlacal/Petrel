#![cfg(not(target_arch = "wasm32"))]
//! Production-hardening behaviour of the Axum adapters: body limits, route-bound `lxm`,
//! error redaction, XRPC fallbacks, optional service auth, proxy-aware CAB rate limiting,
//! and `DPoP-Nonce` issuance.

mod common;

use std::collections::HashMap;
use std::sync::Arc;
use std::time::UNIX_EPOCH;

use axum::Router;
use axum::body::Body;
use axum::http::{HeaderName, Request, StatusCode};
use axum::response::{IntoResponse, Response};
use axum::routing::get;
use common::{TestClock, TestRandom, TestServer};
use petrel_api::generated::app::bsky::feed::get_timeline;
use petrel_api::generated::com::atproto::repo::put_record::{Output as PutRecordOutput, PutRecord};
use petrel_api::generated::com::atproto::repo::upload_blob::UploadBlob;
use petrel_core::{CidString, Datetime, XrpcRequest};
use petrel_server::axum::{
    AxumAdapterOptions, ClientIpSource, DpopNonceLayer, DpopResourceAuth, DpopVerifierState,
    ServiceAuth, ServiceAuthLayer, ServiceAuthRejection, ServiceAuthState, XrpcLxmBinding,
    XrpcRouteOptions, XrpcRouter, bind_xrpc_route_nsid, cab_router_with_options,
    oauth_router_with_options,
};
use petrel_server::cab::{
    CabKeyStore, CabServerConfig, CabServerCore, InMemoryCabDeviceStore, InMemoryCabReplayStore,
};
use petrel_server::jose::{OAuthCompactJwt, OAuthJwsAlgorithm, OAuthSigningKey};
use petrel_server::oauth::config::OAuthAccessTokenFormat;
use petrel_server::service_auth::{
    ServiceAuthAudience, ServiceAuthError, ServiceAuthMethodPolicy, ServiceAuthVerifier,
    StaticServiceAuthKeyResolver, public_key_from_jwk,
};
use petrel_server::xrpc::XrpcServerError;
use serde::Serialize;
use tower_service::Service as _;

const AUD: &str = "did:web:api.example.com";
const MIB: usize = 1024 * 1024;

#[derive(Serialize)]
struct Claims<'a> {
    iss: &'a str,
    aud: &'a str,
    exp: i64,
    iat: i64,
    #[serde(skip_serializing_if = "Option::is_none")]
    lxm: Option<&'a str>,
    jti: String,
}

struct Harness {
    key: OAuthSigningKey,
    state: ServiceAuthState,
}

impl Harness {
    fn new() -> Self {
        let key = OAuthSigningKey::generate(OAuthJwsAlgorithm::Es256, None).unwrap();
        let resolver = Arc::new(StaticServiceAuthKeyResolver::new(HashMap::from([(
            common::ALICE_DID.to_owned(),
            public_key_from_jwk(&key.public_jwk(false).unwrap()).unwrap(),
        )])));
        let verifier = Arc::new(ServiceAuthVerifier::new(
            ServiceAuthAudience::exactly(AUD),
            resolver,
        ));
        Self {
            key,
            state: ServiceAuthState::new(verifier),
        }
    }

    fn token(&self, lxm: Option<&str>) -> String {
        static COUNTER: std::sync::atomic::AtomicU64 = std::sync::atomic::AtomicU64::new(0);
        let now = std::time::SystemTime::now()
            .duration_since(UNIX_EPOCH)
            .unwrap()
            .as_secs()
            .cast_signed();
        let n = COUNTER.fetch_add(1, std::sync::atomic::Ordering::SeqCst);
        OAuthCompactJwt::sign(
            &Claims {
                iss: common::ALICE_DID,
                aud: AUD,
                exp: now + 60,
                iat: now,
                lxm,
                jti: format!("hardening-{n}"),
            },
            &self.key,
            Some("JWT"),
            false,
        )
        .unwrap()
    }
}

async fn body_json(resp: Response) -> serde_json::Value {
    let bytes = axum::body::to_bytes(resp.into_body(), 64 * 1024)
        .await
        .unwrap();
    serde_json::from_slice(&bytes).unwrap_or(serde_json::Value::Null)
}

async fn body_text(resp: Response) -> String {
    let bytes = axum::body::to_bytes(resp.into_body(), 64 * 1024)
        .await
        .unwrap();
    String::from_utf8_lossy(&bytes).into_owned()
}

fn put_record_ok() -> PutRecordOutput {
    PutRecordOutput {
        cid: CidString::parse("bafyreie5cvv4h45feadgeuwhbcutmh6t2ceseocckahdoe6uat64zmz454")
            .unwrap(),
        uri: "at://did:plc:alice/app.bsky.feed.post/1".parse().unwrap(),
        commit: None,
        validation_status: None,
    }
}

fn put_record_body(extra: &serde_json::Value) -> serde_json::Value {
    let mut body = serde_json::json!({
        "repo": common::ALICE_DID,
        "collection": "app.bsky.feed.post",
        "rkey": "3k7b",
        "record": { "$type": "app.bsky.feed.post", "text": "hi", "createdAt": Datetime::now().unwrap().as_str() }
    });
    if let (Some(dst), Some(src)) = (body.as_object_mut(), extra.as_object()) {
        for (k, v) in src {
            dst.insert(k.clone(), v.clone());
        }
    }
    body
}

fn padded_put_record(size: usize) -> String {
    let pad = "x".repeat(size);
    put_record_body(&serde_json::json!({ "padding": pad })).to_string()
}

fn post_json(uri: &str, body: String) -> Request<Body> {
    Request::post(uri)
        .header("Content-Type", "application/json")
        .body(Body::from(body))
        .unwrap()
}

fn timeline_output() -> get_timeline::Output {
    get_timeline::Output {
        cursor: None,
        feed: Vec::new(),
        start_cursor: None,
    }
}

// ---------------------------------------------------------------------------
// 1. Body limits
// ---------------------------------------------------------------------------

#[tokio::test]
async fn xrpc_body_limit_defaults_to_2mib_and_rejects_with_413_envelope() {
    let mut app: Router = XrpcRouter::<()>::new()
        .procedure::<PutRecord, _, _>(|(), _p, _i| async move { Ok(put_record_ok()) })
        .with_state(());

    let under = app
        .call(post_json(
            "/xrpc/com.atproto.repo.putRecord",
            padded_put_record(MIB),
        ))
        .await
        .unwrap();
    assert_eq!(under.status(), StatusCode::OK);

    let over = app
        .call(post_json(
            "/xrpc/com.atproto.repo.putRecord",
            padded_put_record(2 * MIB + 1),
        ))
        .await
        .unwrap();
    assert_eq!(over.status(), StatusCode::PAYLOAD_TOO_LARGE);
    let json = body_json(over).await;
    assert_eq!(json["error"], "PayloadTooLarge");
    assert!(json["message"].is_string());
}

#[tokio::test]
async fn xrpc_body_limit_router_default_and_per_route_override() {
    let mut app: Router = XrpcRouter::<()>::new()
        .procedure::<PutRecord, _, _>(|(), _p, _i| async move { Ok(put_record_ok()) })
        .procedure_bytes_with::<UploadBlob, _, _>(
            XrpcRouteOptions::new().body_limit(16 * MIB),
            |(), _p, body| async move {
                Err(XrpcServerError::InvalidRequest(format!(
                    "received {} bytes",
                    body.0.len()
                )))
            },
        )
        // Router-wide default set after registration still applies (order independent).
        .with_body_limit(4 * MIB)
        .with_state(());

    // 3 MiB JSON passes under the raised 4 MiB router default.
    let json_ok = app
        .call(post_json(
            "/xrpc/com.atproto.repo.putRecord",
            padded_put_record(3 * MIB),
        ))
        .await
        .unwrap();
    assert_eq!(json_ok.status(), StatusCode::OK);

    // 5 MiB JSON exceeds the router default.
    let json_over = app
        .call(post_json(
            "/xrpc/com.atproto.repo.putRecord",
            padded_put_record(5 * MIB),
        ))
        .await
        .unwrap();
    assert_eq!(json_over.status(), StatusCode::PAYLOAD_TOO_LARGE);

    // 10 MiB raw body reaches the handler on the 16 MiB per-route override.
    let raw_ok = app
        .call(
            Request::post("/xrpc/com.atproto.repo.uploadBlob")
                .header("Content-Type", "application/octet-stream")
                .body(Body::from(vec![0_u8; 10 * MIB]))
                .unwrap(),
        )
        .await
        .unwrap();
    assert_eq!(raw_ok.status(), StatusCode::BAD_REQUEST);
    assert_eq!(
        body_json(raw_ok).await["message"],
        format!("received {} bytes", 10 * MIB)
    );

    let raw_over = app
        .call(
            Request::post("/xrpc/com.atproto.repo.uploadBlob")
                .body(Body::from(vec![0_u8; 16 * MIB + 1]))
                .unwrap(),
        )
        .await
        .unwrap();
    assert_eq!(raw_over.status(), StatusCode::PAYLOAD_TOO_LARGE);
    assert_eq!(body_json(raw_over).await["error"], "PayloadTooLarge");
}

#[tokio::test]
async fn oauth_adapter_rejects_oversized_body_with_413_instead_of_empty_body() {
    let harness = TestServer::new(OAuthAccessTokenFormat::Opaque).await;
    let mut app: Router = oauth_router_with_options(
        Arc::new(harness.server),
        AxumAdapterOptions::default().with_body_limit(1024),
    );
    let resp = app
        .call(
            Request::post("/oauth/par")
                .header("Content-Type", "application/x-www-form-urlencoded")
                .body(Body::from(vec![b'a'; 2048]))
                .unwrap(),
        )
        .await
        .unwrap();
    assert_eq!(resp.status(), StatusCode::PAYLOAD_TOO_LARGE);
    let json = body_json(resp).await;
    assert_eq!(json["error"], "invalid_request");
}

// ---------------------------------------------------------------------------
// 2. lxm binding
// ---------------------------------------------------------------------------

fn bearer(uri: &str, token: &str) -> Request<Body> {
    Request::get(uri)
        .header("Authorization", format!("Bearer {token}"))
        .body(Body::empty())
        .unwrap()
}

#[tokio::test]
async fn authenticated_routes_require_lxm_equal_to_route_nsid_by_default() {
    let h = Harness::new();
    let mut app: Router = XrpcRouter::<ServiceAuthState>::new()
        .authenticated_query::<get_timeline::GetTimeline, _, _>(|_s, _a, _p| async move {
            Ok(timeline_output())
        })
        .with_state(h.state.clone());
    let uri = "/xrpc/app.bsky.feed.getTimeline";

    let ok = app
        .call(bearer(uri, &h.token(Some(get_timeline::GetTimeline::NSID))))
        .await
        .unwrap();
    assert_eq!(ok.status(), StatusCode::OK);

    let missing = app.call(bearer(uri, &h.token(None))).await.unwrap();
    assert_eq!(missing.status(), StatusCode::UNAUTHORIZED);
    assert_eq!(body_json(missing).await["error"], "BadJwtLexiconMethod");

    let wrong = app
        .call(bearer(uri, &h.token(Some("com.atproto.repo.putRecord"))))
        .await
        .unwrap();
    assert_eq!(wrong.status(), StatusCode::UNAUTHORIZED);
    assert_eq!(body_json(wrong).await["error"], "BadJwtLexiconMethod");
}

/// Item J + SV-14: `ServiceAuthState::new` defaults to `MatchRoute` (fail-closed), so even
/// unbound hand-built `/xrpc/...` routes reject `lxm`-less tokens unless explicitly opted down
/// via `.with_policy(ServiceAuthMethodPolicy::Optional)`.
#[tokio::test]
async fn hand_built_merged_routes_can_bind_nsid_and_require_lxm() {
    let h = Harness::new();
    let nsid = get_timeline::GetTimeline::NSID;
    let uri = "/xrpc/app.bsky.feed.getTimeline";
    let handler = |ServiceAuth(grant): ServiceAuth| async move { grant.issuer };
    let mut bound: Router = XrpcRouter::<ServiceAuthState>::new()
        .merge_router(Router::new().route(uri, bind_xrpc_route_nsid(get(handler), nsid)))
        .with_state(h.state.clone());
    let ok = bound.call(bearer(uri, &h.token(Some(nsid)))).await.unwrap();
    assert_eq!(ok.status(), StatusCode::OK);
    let missing = bound.call(bearer(uri, &h.token(None))).await.unwrap();
    assert_eq!(missing.status(), StatusCode::UNAUTHORIZED);
    assert_eq!(body_json(missing).await["error"], "BadJwtLexiconMethod");

    // SV-14: Even without bind_xrpc_route_nsid, default MatchRoute rejects lxm-less tokens on /xrpc/...
    let mut unbound: Router = XrpcRouter::<ServiceAuthState>::new()
        .merge_router(Router::new().route(uri, get(handler)))
        .with_state(h.state.clone());
    let rejected = unbound.call(bearer(uri, &h.token(None))).await.unwrap();
    assert_eq!(rejected.status(), StatusCode::UNAUTHORIZED);
    assert_eq!(body_json(rejected).await["error"], "BadJwtLexiconMethod");
    let matching = unbound
        .call(bearer(uri, &h.token(Some(nsid))))
        .await
        .unwrap();
    assert_eq!(matching.status(), StatusCode::OK);

    // Explicit opt-down to Optional still accepts an lxm-less token on an unbound route.
    let mut optional_unbound: Router = XrpcRouter::<ServiceAuthState>::new()
        .merge_router(Router::new().route(uri, get(handler)))
        .with_state(
            h.state
                .clone()
                .with_policy(ServiceAuthMethodPolicy::Optional),
        );
    let accepted = optional_unbound
        .call(bearer(uri, &h.token(None)))
        .await
        .unwrap();
    assert_eq!(accepted.status(), StatusCode::OK);
}

#[tokio::test]
async fn authenticated_routes_can_opt_down_to_lxm_if_present() {
    let h = Harness::new();
    let routes = |router: XrpcRouter<ServiceAuthState>| {
        router.authenticated_query::<get_timeline::GetTimeline, _, _>(|_s, _a, _p| async move {
            Ok(timeline_output())
        })
    };
    let uri = "/xrpc/app.bsky.feed.getTimeline";

    // Router-wide opt-down.
    let mut app: Router = routes(XrpcRouter::new())
        .with_lxm_binding(XrpcLxmBinding::IfPresent)
        .with_state(h.state.clone());
    assert_eq!(
        app.call(bearer(uri, &h.token(None)))
            .await
            .unwrap()
            .status(),
        StatusCode::OK
    );
    assert_eq!(
        app.call(bearer(uri, &h.token(Some("com.atproto.repo.putRecord"))))
            .await
            .unwrap()
            .status(),
        StatusCode::UNAUTHORIZED
    );

    // Per-route opt-down.
    let mut per_route: Router = XrpcRouter::<ServiceAuthState>::new()
        .authenticated_query_with::<get_timeline::GetTimeline, _, _>(
            XrpcRouteOptions::new().lxm_binding(XrpcLxmBinding::IfPresent),
            |_s, _a, _p| async move { Ok(timeline_output()) },
        )
        .with_state(h.state.clone());
    assert_eq!(
        per_route
            .call(bearer(uri, &h.token(None)))
            .await
            .unwrap()
            .status(),
        StatusCode::OK
    );
}

#[tokio::test]
async fn match_route_policy_uses_original_uri_under_nest_and_fails_closed_off_xrpc() {
    let h = Harness::new();
    let state = h
        .state
        .clone()
        .with_policy(ServiceAuthMethodPolicy::MatchRoute);
    let inner: Router<ServiceAuthState> = Router::new().route(
        "/com.example.ping",
        get(|ServiceAuth(a): ServiceAuth| async move { a.issuer }),
    );
    let mut app: Router = Router::new()
        .nest("/xrpc", inner)
        .route(
            "/health",
            get(|ServiceAuth(a): ServiceAuth| async move { a.issuer }),
        )
        .with_state(state);

    let ok = app
        .call(bearer(
            "/xrpc/com.example.ping",
            &h.token(Some("com.example.ping")),
        ))
        .await
        .unwrap();
    assert_eq!(ok.status(), StatusCode::OK);

    let missing = app
        .call(bearer("/xrpc/com.example.ping", &h.token(None)))
        .await
        .unwrap();
    assert_eq!(missing.status(), StatusCode::UNAUTHORIZED);

    let wrong = app
        .call(bearer(
            "/xrpc/com.example.ping",
            &h.token(Some("com.example.other")),
        ))
        .await
        .unwrap();
    assert_eq!(wrong.status(), StatusCode::UNAUTHORIZED);

    // Non-XRPC path cannot derive an NSID: the required policy fails closed.
    let off_xrpc = app
        .call(bearer("/health", &h.token(Some("com.example.ping"))))
        .await
        .unwrap();
    assert_eq!(off_xrpc.status(), StatusCode::UNAUTHORIZED);
}

#[test]
fn match_route_policy_checked_without_route_fails_closed() {
    assert!(
        ServiceAuthMethodPolicy::MatchRoute
            .check(Some("com.example.ping"))
            .is_err()
    );
    assert!(ServiceAuthMethodPolicy::MatchRoute.check(None).is_err());
}

// ---------------------------------------------------------------------------
// 4. Error redaction
// ---------------------------------------------------------------------------

#[tokio::test]
async fn service_auth_and_internal_errors_do_not_leak_details_to_clients() {
    let key_err = ServiceAuthRejection(ServiceAuthError::KeyResolutionFailed {
        did: "did:plc:x".into(),
        key_id: "#atproto".into(),
        reason: "postgres://secret@db:5432 timed out".into(),
    })
    .into_response();
    assert_eq!(key_err.status(), StatusCode::UNAUTHORIZED);
    let text = body_text(key_err).await;
    assert!(!text.contains("secret"), "leaked: {text}");
    assert!(text.contains("BadJwtSignature"));

    let replay_err = ServiceAuthRejection(ServiceAuthError::ReplayStoreFailed(
        "redis://internal-host:6379 connection refused".into(),
    ))
    .into_response();
    assert_eq!(replay_err.status(), StatusCode::SERVICE_UNAVAILABLE);
    let text = body_text(replay_err).await;
    assert!(!text.contains("internal-host"), "leaked: {text}");

    let internal = XrpcServerError::<petrel_core::xrpc::UndeclaredError>::Internal(
        "relation \"users\" does not exist".into(),
    );
    let wire = internal.to_wire_body();
    assert_eq!(wire.error, "InternalServerError");
    assert!(!wire.message.unwrap_or_default().contains("users"));
    let text = body_text(internal.into_response()).await;
    assert!(!text.contains("users"), "leaked: {text}");
}

// ---------------------------------------------------------------------------
// 5. Input decoding: unknown fields
// ---------------------------------------------------------------------------

#[tokio::test]
async fn strict_input_decoding_accepts_unknown_fields_at_any_depth() {
    let mut app: Router = XrpcRouter::<()>::new()
        .procedure::<PutRecord, _, _>(|(), _p, _i| async move { Ok(put_record_ok()) })
        .with_state(());
    let mut body = put_record_body(&serde_json::json!({ "futureTopLevel": { "a": [1, 2] } }));
    body["record"]["futureNested"] = serde_json::json!({ "deep": true });
    let resp = app
        .call(post_json(
            "/xrpc/com.atproto.repo.putRecord",
            body.to_string(),
        ))
        .await
        .unwrap();
    assert_eq!(resp.status(), StatusCode::OK);
}

// ---------------------------------------------------------------------------
// 7. Fallbacks, optional auth, DPoP-Nonce
// ---------------------------------------------------------------------------

#[tokio::test]
async fn xrpc_fallbacks_return_xrpc_envelopes() {
    let mut app: Router = XrpcRouter::<()>::new()
        .procedure::<PutRecord, _, _>(|(), _p, _i| async move { Ok(put_record_ok()) })
        .with_xrpc_fallbacks()
        .with_state(());

    let unknown = app
        .call(
            Request::get("/xrpc/com.example.nope")
                .body(Body::empty())
                .unwrap(),
        )
        .await
        .unwrap();
    assert_eq!(unknown.status(), StatusCode::NOT_IMPLEMENTED);
    assert_eq!(body_json(unknown).await["error"], "MethodNotImplemented");

    let wrong_method = app
        .call(
            Request::get("/xrpc/com.atproto.repo.putRecord")
                .body(Body::empty())
                .unwrap(),
        )
        .await
        .unwrap();
    assert_eq!(wrong_method.status(), StatusCode::BAD_REQUEST);
    assert_eq!(body_json(wrong_method).await["error"], "InvalidRequest");
}

#[tokio::test]
async fn optional_service_auth_extractor() {
    let h = Harness::new();
    let mut app: Router = Router::new()
        .route(
            "/xrpc/com.example.maybe",
            get(|auth: Option<ServiceAuth>| async move {
                auth.map_or_else(|| "anon".to_owned(), |ServiceAuth(a)| a.issuer)
            }),
        )
        .with_state(h.state.clone());

    let anon = app
        .call(
            Request::get("/xrpc/com.example.maybe")
                .body(Body::empty())
                .unwrap(),
        )
        .await
        .unwrap();
    assert_eq!(anon.status(), StatusCode::OK);
    assert_eq!(body_text(anon).await, "anon");

    let authed = app
        .call(bearer(
            "/xrpc/com.example.maybe",
            &h.token(Some("com.example.maybe")),
        ))
        .await
        .unwrap();
    assert_eq!(authed.status(), StatusCode::OK);
    assert_eq!(body_text(authed).await, common::ALICE_DID);

    let bad = app
        .call(bearer("/xrpc/com.example.maybe", "not-a-jwt"))
        .await
        .unwrap();
    assert_eq!(bad.status(), StatusCode::UNAUTHORIZED);
}

#[tokio::test]
async fn dpop_nonce_layer_attaches_fresh_nonce_to_responses() {
    let harness = TestServer::new(OAuthAccessTokenFormat::Opaque).await;
    let verifier = Arc::new(harness.server.resource_verifier());
    let mut app: Router = Router::new()
        .route("/resource", get(|| async { "ok" }))
        .layer(DpopNonceLayer::new(verifier.clone()));
    let resp = app
        .call(Request::get("/resource").body(Body::empty()).unwrap())
        .await
        .unwrap();
    assert_eq!(resp.status(), StatusCode::OK);
    let nonce = resp
        .headers()
        .get("dpop-nonce")
        .expect("DPoP-Nonce header")
        .to_str()
        .unwrap()
        .to_owned();
    assert_eq!(nonce, verifier.current_nonce());
}

// ---------------------------------------------------------------------------
// 6. CAB client key source behind a reverse proxy
// ---------------------------------------------------------------------------

fn make_cab(max_requests: usize) -> Arc<CabServerCore> {
    let key =
        OAuthSigningKey::generate(OAuthJwsAlgorithm::Es256, Some("cab-key-1".into())).unwrap();
    let key_store = CabKeyStore::new(vec![key], "cab-key-1").unwrap();
    let mut cfg = CabServerConfig::new(
        "https://cab.example.com",
        "https://cab.example.com/oauth-client-metadata.json",
    );
    cfg.allowed_audiences = vec!["https://auth.example.com".into()];
    cfg.rate_limit_max_requests = max_requests;
    cfg.rate_limit_window_secs = 60;
    Arc::new(
        CabServerCore::with_clock_and_random(
            cfg,
            key_store,
            &[11_u8; 32],
            Arc::new(InMemoryCabDeviceStore::new()),
            Arc::new(InMemoryCabReplayStore::new()),
            Arc::new(TestClock::new(1_700_000_000)),
            Arc::new(TestRandom::new()),
        )
        .unwrap(),
    )
}

fn health(xff: Option<&str>) -> Request<Body> {
    let mut b = Request::get("/health");
    if let Some(v) = xff {
        b = b.header("X-Forwarded-For", v);
    }
    b.body(Body::empty()).unwrap()
}

#[tokio::test]
async fn cab_rate_limit_keys_on_trusted_proxy_header_when_configured() {
    let mut app: Router = cab_router_with_options(
        make_cab(1),
        AxumAdapterOptions::default().with_client_ip_source(ClientIpSource::TrustedHeader(
            HeaderName::from_static("x-forwarded-for"),
        )),
    );
    assert_eq!(
        app.call(health(Some("203.0.113.1")))
            .await
            .unwrap()
            .status(),
        StatusCode::OK
    );
    // Distinct client behind the same proxy has its own bucket.
    assert_eq!(
        app.call(health(Some("203.0.113.2")))
            .await
            .unwrap()
            .status(),
        StatusCode::OK
    );
    // Right-most value is the one the trusted proxy appended; a spoofed left value is ignored.
    assert_eq!(
        app.call(health(Some("198.51.100.9, 203.0.113.1")))
            .await
            .unwrap()
            .status(),
        StatusCode::TOO_MANY_REQUESTS
    );
}

#[tokio::test]
async fn cab_ignores_forwarded_header_unless_configured() {
    let mut app: Router = cab_router_with_options(make_cab(1), AxumAdapterOptions::default());
    // Without ConnectInfo and without a trusted header, the client IP is unknown, so failed
    // DPoP requests share the single unauthenticated bucket regardless of X-Forwarded-For.
    // (Static endpoints such as /health are deliberately never limited by a shared bucket.)
    let bad_dpop = |xff: &str| {
        Request::post("/v1/assertions")
            .header("X-Forwarded-For", xff)
            .header("Content-Type", "application/x-www-form-urlencoded")
            .header("DPoP", "not.a.valid-jwt")
            .body(Body::from("aud=https%3A%2F%2Fauth.example.com"))
            .unwrap()
    };
    assert_eq!(
        app.call(bad_dpop("203.0.113.1")).await.unwrap().status(),
        StatusCode::BAD_REQUEST
    );
    assert_eq!(
        app.call(bad_dpop("203.0.113.2")).await.unwrap().status(),
        StatusCode::TOO_MANY_REQUESTS
    );
    for _ in 0..5 {
        assert_eq!(
            app.call(health(Some("203.0.113.3")))
                .await
                .unwrap()
                .status(),
            StatusCode::OK
        );
    }
}

/// SV-14: when an upstream `ServiceAuthLayer` runs with a looser policy (e.g. `Optional`) and
/// inserts `VerifiedServiceAuth` into request extensions, a downstream `ServiceAuth` extractor
/// MUST still enforce its own `ServiceAuthState` policy (e.g. `MatchRoute` or `Exactly`) even
/// without an `XrpcRouteNsid` extension.
#[tokio::test]
async fn sv14_reused_verified_service_auth_always_checks_downstream_policy() {
    let h = Harness::new();
    let uri = "/xrpc/app.bsky.feed.getTimeline";
    let mut app: Router = Router::new()
        .route(
            uri,
            get(|ServiceAuth(grant): ServiceAuth| async move { grant.issuer }),
        )
        .with_state(h.state.clone())
        .layer(ServiceAuthLayer::with_policy(
            h.state.verifier.clone(),
            ServiceAuthMethodPolicy::Optional,
        ));

    // Token with lxm: None passes the outer Optional layer, but MUST fail the inner MatchRoute extractor.
    let missing_lxm = app.call(bearer(uri, &h.token(None))).await.unwrap();
    assert_eq!(missing_lxm.status(), StatusCode::UNAUTHORIZED);
    assert_eq!(body_json(missing_lxm).await["error"], "BadJwtLexiconMethod");

    // Token with wrong lxm also fails the inner MatchRoute extractor.
    let wrong_lxm = app
        .call(bearer(uri, &h.token(Some("com.atproto.repo.putRecord"))))
        .await
        .unwrap();
    assert_eq!(wrong_lxm.status(), StatusCode::UNAUTHORIZED);
    assert_eq!(body_json(wrong_lxm).await["error"], "BadJwtLexiconMethod");

    // Token with matching lxm succeeds.
    let ok = app
        .call(bearer(uri, &h.token(Some(get_timeline::GetTimeline::NSID))))
        .await
        .unwrap();
    assert_eq!(ok.status(), StatusCode::OK);
}

/// SV-12: non-UTF-8 security headers return 400 (never silently dropped); duplicate Authorization
/// headers fail with 400 in ServiceAuth and ServiceAuthLayer; StrictXrpcJson requires a single
/// valid UTF-8 application/json Content-Type.
#[tokio::test]
#[allow(clippy::too_many_lines)]
async fn sv12_header_validation_non_utf8_duplicates_and_strict_content_type() {
    use axum::http::HeaderValue;

    let non_utf8 = HeaderValue::from_bytes(&[0xff, 0xfe]).unwrap();
    let h = Harness::new();

    // 1. ServiceAuth extractor: non-UTF-8 Authorization & duplicate Authorization -> 400 InvalidRequest
    let mut sa_app: Router = Router::new()
        .route(
            "/xrpc/app.bsky.feed.getTimeline",
            get(|ServiceAuth(a): ServiceAuth| async move { a.issuer }),
        )
        .with_state(h.state.clone());

    let bad_utf8_req = Request::get("/xrpc/app.bsky.feed.getTimeline")
        .header("Authorization", non_utf8.clone())
        .body(Body::empty())
        .unwrap();
    let resp = sa_app.call(bad_utf8_req).await.unwrap();
    assert_eq!(resp.status(), StatusCode::BAD_REQUEST);
    assert_eq!(body_json(resp).await["error"], "InvalidRequest");

    let tok = h.token(Some(get_timeline::GetTimeline::NSID));
    let mut dup_req = Request::get("/xrpc/app.bsky.feed.getTimeline")
        .body(Body::empty())
        .unwrap();
    dup_req
        .headers_mut()
        .append("authorization", format!("Bearer {tok}").parse().unwrap());
    dup_req
        .headers_mut()
        .append("authorization", format!("Bearer {tok}").parse().unwrap());
    let dup_resp = sa_app.call(dup_req).await.unwrap();
    assert_eq!(dup_resp.status(), StatusCode::BAD_REQUEST);
    assert_eq!(body_json(dup_resp).await["error"], "InvalidRequest");

    // 2. ServiceAuthLayer: non-UTF-8 & duplicate Authorization -> 400 InvalidRequest
    let mut layer_app: Router = Router::new()
        .route("/xrpc/app.bsky.feed.getTimeline", get(|| async { "ok" }))
        .layer(ServiceAuthLayer::new(h.state.verifier.clone()));

    let bad_layer_req = Request::get("/xrpc/app.bsky.feed.getTimeline")
        .header("Authorization", non_utf8.clone())
        .body(Body::empty())
        .unwrap();
    assert_eq!(
        layer_app.call(bad_layer_req).await.unwrap().status(),
        StatusCode::BAD_REQUEST
    );

    let mut dup_layer_req = Request::get("/xrpc/app.bsky.feed.getTimeline")
        .body(Body::empty())
        .unwrap();
    dup_layer_req
        .headers_mut()
        .append("authorization", format!("Bearer {tok}").parse().unwrap());
    dup_layer_req
        .headers_mut()
        .append("authorization", format!("Bearer {tok}").parse().unwrap());
    assert_eq!(
        layer_app.call(dup_layer_req).await.unwrap().status(),
        StatusCode::BAD_REQUEST
    );

    // 3. DpopResourceAuth: non-UTF-8 Authorization or DPoP -> 400
    let oauth_harness = TestServer::new(OAuthAccessTokenFormat::Opaque).await;
    let dpop_verifier = Arc::new(oauth_harness.server.resource_verifier());
    let mut dpop_app: Router = Router::new()
        .route(
            "/protected",
            get(|DpopResourceAuth(g): DpopResourceAuth| async move { g.did }),
        )
        .with_state(DpopVerifierState::new(
            dpop_verifier,
            Some("https://api.example.com".into()),
        ));
    let bad_dpop_hdr = Request::get("/protected")
        .header("DPoP", non_utf8.clone())
        .body(Body::empty())
        .unwrap();
    assert_eq!(
        dpop_app.call(bad_dpop_hdr).await.unwrap().status(),
        StatusCode::BAD_REQUEST
    );

    // 4. oauth_router & cab_router: non-UTF-8 Cookie / Origin / X-Forwarded-For (when trusted) -> 400
    let mut oauth_app: Router = oauth_router_with_options(
        Arc::new(oauth_harness.server),
        AxumAdapterOptions::default().with_client_ip_source(ClientIpSource::TrustedHeader(
            HeaderName::from_static("x-forwarded-for"),
        )),
    );
    let bad_cookie = Request::get("/.well-known/oauth-authorization-server")
        .header("Cookie", non_utf8.clone())
        .body(Body::empty())
        .unwrap();
    assert_eq!(
        oauth_app.call(bad_cookie).await.unwrap().status(),
        StatusCode::BAD_REQUEST
    );
    let bad_xff = Request::get("/.well-known/oauth-authorization-server")
        .header("X-Forwarded-For", non_utf8.clone())
        .body(Body::empty())
        .unwrap();
    assert_eq!(
        oauth_app.call(bad_xff).await.unwrap().status(),
        StatusCode::BAD_REQUEST
    );

    let mut cab_app: Router = cab_router_with_options(make_cab(10), AxumAdapterOptions::default());
    let bad_origin = Request::get("/health")
        .header("Origin", non_utf8.clone())
        .body(Body::empty())
        .unwrap();
    assert_eq!(
        cab_app.call(bad_origin).await.unwrap().status(),
        StatusCode::BAD_REQUEST
    );

    // 5. StrictXrpcJson: missing / wrong / duplicate Content-Type -> 415; non-UTF-8 Content-Type -> 400
    let mut xrpc_app: Router = XrpcRouter::<()>::new()
        .procedure::<PutRecord, _, _>(|(), _p, _i| async move { Ok(put_record_ok()) })
        .with_state(());
    let payload = put_record_body(&serde_json::json!({})).to_string();

    let missing_ct = Request::post("/xrpc/com.atproto.repo.putRecord")
        .body(Body::from(payload.clone()))
        .unwrap();
    assert_eq!(
        xrpc_app.call(missing_ct).await.unwrap().status(),
        StatusCode::UNSUPPORTED_MEDIA_TYPE
    );

    let wrong_ct = Request::post("/xrpc/com.atproto.repo.putRecord")
        .header("Content-Type", "text/plain")
        .body(Body::from(payload.clone()))
        .unwrap();
    assert_eq!(
        xrpc_app.call(wrong_ct).await.unwrap().status(),
        StatusCode::UNSUPPORTED_MEDIA_TYPE
    );

    let mut dup_ct = Request::post("/xrpc/com.atproto.repo.putRecord")
        .body(Body::from(payload.clone()))
        .unwrap();
    dup_ct
        .headers_mut()
        .append("content-type", HeaderValue::from_static("application/json"));
    dup_ct
        .headers_mut()
        .append("content-type", HeaderValue::from_static("application/json"));
    assert_eq!(
        xrpc_app.call(dup_ct).await.unwrap().status(),
        StatusCode::UNSUPPORTED_MEDIA_TYPE
    );

    let non_utf8_ct = Request::post("/xrpc/com.atproto.repo.putRecord")
        .header("Content-Type", non_utf8)
        .body(Body::from(payload))
        .unwrap();
    assert_eq!(
        xrpc_app.call(non_utf8_ct).await.unwrap().status(),
        StatusCode::BAD_REQUEST
    );
}

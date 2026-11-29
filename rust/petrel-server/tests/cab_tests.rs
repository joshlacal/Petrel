#![cfg(not(target_arch = "wasm32"))]

mod common;

use std::sync::Arc;

use axum::body::Body;
use axum::http::{Request, StatusCode};
use common::{TestClock, TestRandom, make_dpop_proof};
use petrel_server::axum::cab_router;
use petrel_server::cab::{
    CabKeyStore, CabRateLimiter, CabReplayStore, CabServerConfig, CabServerCore,
    InMemoryCabDeviceStore, InMemoryCabReplayStore,
};
use petrel_server::http::{OAuthHttpHeaders, OAuthHttpRequest};
use petrel_server::jose::{
    OAuthCompactJwt, OAuthJsonWebKeySet, OAuthJwsAlgorithm, OAuthJwtVerificationConstraints,
    OAuthSigningKey,
};
use petrel_server::support::OAuthClock;
use serde::Deserialize;
use tower_service::Service as _;

fn make_cab(
    mutate: impl FnOnce(&mut CabServerConfig),
) -> (Arc<CabServerCore>, OAuthSigningKey, Arc<TestClock>) {
    let key =
        OAuthSigningKey::generate(OAuthJwsAlgorithm::Es256, Some("cab-key-1".into())).unwrap();
    let key_store = CabKeyStore::new(vec![key.clone()], "cab-key-1").unwrap();
    let mut cfg = CabServerConfig::new(
        "https://cab.example.com",
        "https://cab.example.com/oauth-client-metadata.json",
    );
    cfg.allowed_audiences = vec!["https://auth.example.com".into()];
    mutate(&mut cfg);
    let clock = Arc::new(TestClock::new(1_700_000_000));
    let cab = Arc::new(
        CabServerCore::with_clock_and_random(
            cfg,
            key_store,
            &[11_u8; 32],
            Arc::new(InMemoryCabDeviceStore::new()),
            Arc::new(InMemoryCabReplayStore::new()),
            clock.clone(),
            Arc::new(TestRandom::new()),
        )
        .unwrap(),
    );
    (cab, key, clock)
}

#[tokio::test]
async fn cab_happy_path_mints_verifiable_client_assertion_with_cnf_jkt() {
    #[derive(Deserialize)]
    struct MintBody {
        client_id: String,
        client_assertion: String,
    }
    #[derive(Deserialize)]
    struct Cnf {
        jkt: String,
    }
    #[derive(Deserialize)]
    struct AssertionClaims {
        iss: String,
        sub: String,
        aud: String,
        cnf: Cnf,
    }
    let (cab, server_key, clock) = make_cab(|_| {});
    let device_key = OAuthSigningKey::generate(OAuthJwsAlgorithm::Es256, None).unwrap();
    let proof = make_dpop_proof(
        &device_key,
        "POST",
        "https://cab.example.com/oauth/client-assertion",
        None,
        None,
        clock.now_secs(),
        "cab-jti-1",
    );
    let mut headers = OAuthHttpHeaders::new([("DPoP", proof.as_str())]);
    headers.set("Content-Type", "application/x-www-form-urlencoded");
    let resp = cab
        .handle(
            OAuthHttpRequest::new("POST", "/oauth/client-assertion")
                .with_headers(headers)
                .with_body(b"aud=https%3A%2F%2Fauth.example.com".to_vec()),
        )
        .await;
    assert_eq!(resp.status, 200, "body: {}", resp.text());
    assert_eq!(resp.headers.get("Cache-Control"), Some("no-store"));

    let body: MintBody = serde_json::from_slice(&resp.body).unwrap();
    assert_eq!(
        body.client_id,
        "https://cab.example.com/oauth-client-metadata.json"
    );
    let pub_jwk = server_key.public_jwk(true).unwrap();
    let mut constraints = OAuthJwtVerificationConstraints::new(clock.now_secs());
    constraints.expected_issuer = Some(body.client_id.clone());
    constraints.expected_audience = Some("https://auth.example.com".into());
    let verified = OAuthCompactJwt::verify_with_jwk::<AssertionClaims>(
        &body.client_assertion,
        &pub_jwk,
        &constraints,
    )
    .unwrap();
    assert_eq!(verified.claims.iss, body.client_id);
    assert_eq!(verified.claims.sub, body.client_id);
    assert_eq!(verified.claims.aud, "https://auth.example.com");
    assert_eq!(verified.claims.cnf.jkt, device_key.thumbprint().unwrap());

    // Replay of same proof fails
    let mut headers2 = OAuthHttpHeaders::new([("DPoP", proof.as_str())]);
    headers2.set("Content-Type", "application/x-www-form-urlencoded");
    let replay = cab
        .handle(
            OAuthHttpRequest::new("POST", "/oauth/client-assertion")
                .with_headers(headers2)
                .with_body(b"aud=https%3A%2F%2Fauth.example.com".to_vec()),
        )
        .await;
    assert_eq!(replay.status, 400);
    assert!(replay.text().contains("invalid_dpop_proof"));
}

#[tokio::test]
#[allow(clippy::too_many_lines)]
async fn cab_enforces_denied_jkts_aud_allowlist_origin_policy_rate_limit_and_nonce() {
    let denied_key = OAuthSigningKey::generate(OAuthJwsAlgorithm::Es256, None).unwrap();
    let denied_jkt = denied_key.thumbprint().unwrap();
    let (cab, _, clock) = make_cab(|cfg| {
        cfg.denied_jkts = vec![denied_jkt];
        cfg.allowed_audiences = vec!["https://auth.example.com".into()];
        cfg.allowed_origins = vec!["https://app.example.com".into()];
        cfg.require_dpop_nonce = true;
        cfg.rate_limit_max_requests = 4;
        cfg.client_metadata = Some(serde_json::json!({
            "client_id": "https://cab.example.com/oauth-client-metadata.json",
            "token_endpoint_auth_method": "private_key_jwt",
            "dpop_bound_access_tokens": true
        }));
    });

    // Metadata endpoint & JWKS & health
    let meta = cab
        .handle(OAuthHttpRequest::new("GET", "/oauth-client-metadata.json"))
        .await;
    assert_eq!(meta.status, 200);
    let jwks_resp = cab
        .handle(OAuthHttpRequest::new("GET", "/.well-known/jwks.json"))
        .await;
    assert_eq!(jwks_resp.status, 200);
    let jwks = OAuthJsonWebKeySet::decode_validated(&jwks_resp.body).unwrap();
    assert_eq!(jwks.keys.len(), 1);

    // Nonce challenge -> retry
    let good_key = OAuthSigningKey::generate(OAuthJwsAlgorithm::Es256, None).unwrap();
    let proof1 = make_dpop_proof(
        &good_key,
        "POST",
        "https://cab.example.com/oauth/client-assertion",
        None,
        None,
        clock.now_secs(),
        "c-1",
    );
    let mut hdrs = OAuthHttpHeaders::new([
        ("DPoP", proof1.as_str()),
        ("Origin", "https://app.example.com"),
    ]);
    hdrs.set("Content-Type", "application/x-www-form-urlencoded");
    let chal = cab
        .handle(
            OAuthHttpRequest::new("POST", "/oauth/client-assertion")
                .with_headers(hdrs)
                .with_body(b"aud=https%3A%2F%2Fauth.example.com".to_vec()),
        )
        .await;
    assert_eq!(chal.status, 400);
    assert!(chal.text().contains("use_dpop_nonce"));
    let nonce = chal.headers.get("DPoP-Nonce").unwrap().to_owned();

    let proof2 = make_dpop_proof(
        &good_key,
        "POST",
        "https://cab.example.com/oauth/client-assertion",
        Some(&nonce),
        None,
        clock.now_secs(),
        "c-2",
    );
    let mut hdrs2 = OAuthHttpHeaders::new([
        ("DPoP", proof2.as_str()),
        ("Origin", "https://app.example.com"),
    ]);
    hdrs2.set("Content-Type", "application/x-www-form-urlencoded");
    let ok = cab
        .handle(
            OAuthHttpRequest::new("POST", "/oauth/client-assertion")
                .with_headers(hdrs2)
                .with_body(b"aud=https%3A%2F%2Fauth.example.com".to_vec()),
        )
        .await;
    assert_eq!(ok.status, 200);
    assert_eq!(
        ok.headers.get("Access-Control-Allow-Origin"),
        Some("https://app.example.com")
    );

    // Denied origin -> 403
    let bad_origin = OAuthHttpHeaders::new([("Origin", "https://evil.example.com")]);
    let r_origin = cab
        .handle(
            OAuthHttpRequest::new("POST", "/oauth/client-assertion")
                .with_headers(bad_origin)
                .with_body(b"aud=https%3A%2F%2Fauth.example.com".to_vec()),
        )
        .await;
    assert_eq!(r_origin.status, 403);

    // Static read-only endpoints with an unknown client IP are never limited by a shared bucket
    // (they must not be globally lockable), so repeated GETs keep succeeding.
    let mut app = cab_router::<()>(cab.clone());
    assert_eq!(
        app.call(Request::get("/health").body(Body::empty()).unwrap())
            .await
            .unwrap()
            .status(),
        StatusCode::OK
    );
    assert_eq!(
        app.call(Request::get("/health").body(Body::empty()).unwrap())
            .await
            .unwrap()
            .status(),
        StatusCode::OK
    );
    let resp = app
        .call(Request::get("/health").body(Body::empty()).unwrap())
        .await
        .unwrap();
    assert_eq!(resp.status(), StatusCode::OK);

    // Distinct DPoP caller (`other_key`) has its own jkt rate-limit bucket even when remote_address is None
    let other_key = OAuthSigningKey::generate(OAuthJwsAlgorithm::Es256, None).unwrap();
    let other_proof = make_dpop_proof(
        &other_key,
        "POST",
        "https://cab.example.com/oauth/client-assertion",
        Some(&nonce),
        None,
        clock.now_secs(),
        "other-1",
    );
    let mut other_hdrs = OAuthHttpHeaders::new([
        ("DPoP", other_proof.as_str()),
        ("Origin", "https://app.example.com"),
    ]);
    other_hdrs.set("Content-Type", "application/x-www-form-urlencoded");
    let other_ok = cab
        .handle(
            OAuthHttpRequest::new("POST", "/oauth/client-assertion")
                .with_headers(other_hdrs)
                .with_body(b"aud=https%3A%2F%2Fauth.example.com".to_vec()),
        )
        .await;
    assert_eq!(other_ok.status, 200);

    // Direct unit check on CabRateLimiter capacity & expired-bucket eviction
    let limiter = CabRateLimiter::with_max_keys(2, 60, 2);
    assert!(limiter.check("k1", 100).await.is_ok());
    assert!(limiter.check("k1", 100).await.is_ok());
    assert!(limiter.check("k1", 100).await.is_err());
    assert!(limiter.check("k2", 100).await.is_ok());
    assert!(limiter.check("k3", 100).await.is_err());
    assert!(limiter.check("k3", 200).await.is_ok());
}

#[tokio::test]
async fn cab_cors_preflight_options_handled_on_core_and_axum_router() {
    let (cab, _, _) = make_cab(|c| {
        c.allowed_origins = vec!["https://app.example.com".into()];
    });

    // Core OPTIONS preflight for /oauth/client-assertion
    let preflight = cab
        .handle(
            OAuthHttpRequest::new("OPTIONS", "/oauth/client-assertion").with_headers(
                OAuthHttpHeaders::new([
                    ("Origin", "https://app.example.com"),
                    ("Access-Control-Request-Method", "POST"),
                    ("Access-Control-Request-Headers", "content-type, dpop"),
                ]),
            ),
        )
        .await;
    assert_eq!(preflight.status, 204);
    assert_eq!(
        preflight.headers.get("Access-Control-Allow-Origin"),
        Some("https://app.example.com")
    );
    assert!(
        preflight
            .headers
            .get("Access-Control-Allow-Methods")
            .is_some_and(|v| v.contains("POST") && v.contains("OPTIONS"))
    );
    assert!(
        preflight
            .headers
            .get("Access-Control-Allow-Headers")
            .is_some_and(|v| v.contains("DPoP") && v.contains("Content-Type"))
    );

    // Axum cab_router passes OPTIONS through instead of returning 405
    let mut app = cab_router::<()>(cab);
    let axum_req = Request::builder()
        .method("OPTIONS")
        .uri("/v1/assertions")
        .header("Origin", "https://app.example.com")
        .header("Access-Control-Request-Method", "POST")
        .header("Access-Control-Request-Headers", "content-type, dpop")
        .body(Body::empty())
        .unwrap();
    let axum_resp = app.call(axum_req).await.unwrap();
    assert_eq!(axum_resp.status(), StatusCode::NO_CONTENT);
    assert_eq!(
        axum_resp
            .headers()
            .get("Access-Control-Allow-Origin")
            .and_then(|v| v.to_str().ok()),
        Some("https://app.example.com")
    );
    assert!(
        axum_resp
            .headers()
            .get("Access-Control-Allow-Headers")
            .and_then(|v| v.to_str().ok())
            .is_some_and(|v| v.contains("DPoP"))
    );

    // Non-allowed Origin OPTIONS is rejected with 403
    let evil_req = Request::builder()
        .method("OPTIONS")
        .uri("/oauth/client-assertion")
        .header("Origin", "https://evil.example.com")
        .body(Body::empty())
        .unwrap();
    let evil_resp = app.call(evil_req).await.unwrap();
    assert_eq!(evil_resp.status(), StatusCode::FORBIDDEN);
}

#[tokio::test]
#[allow(clippy::too_many_lines)]
async fn cab_register_device_rejects_conflicting_key_replacement_and_allows_idempotent_same_key() {
    let (cab, _, clock) = make_cab(|c| {
        c.require_registered_device = true;
    });
    let key1 = OAuthSigningKey::generate(OAuthJwsAlgorithm::Es256, None).unwrap();
    let jwk1 = key1.public_jwk(false).unwrap();
    let key2 = OAuthSigningKey::generate(OAuthJwsAlgorithm::Es256, None).unwrap();
    let jwk2 = key2.public_jwk(false).unwrap();

    // Unauthenticated registration without DPoP proof fails closed
    let reg_body = serde_json::to_vec(&serde_json::json!({
        "device_id": "dev-locked-1",
        "jwk": jwk1
    }))
    .unwrap();
    let mut base_hdrs = OAuthHttpHeaders::default();
    base_hdrs.set("Content-Type", "application/json");
    let unauth = cab
        .handle(
            OAuthHttpRequest::new("POST", "/v1/devices/register")
                .with_headers(base_hdrs.clone())
                .with_body(reg_body.clone()),
        )
        .await;
    assert_eq!(unauth.status, 400);
    assert!(unauth.text().contains("invalid_dpop_proof"));

    // Body JWK mismatching verified DPoP proof key fails closed
    let mismatch_proof = make_dpop_proof(
        &key1,
        "POST",
        "https://cab.example.com/v1/devices/register",
        None,
        None,
        clock.now_secs(),
        "reg-mismatch",
    );
    let mut mismatch_hdrs = base_hdrs.clone();
    mismatch_hdrs.set("DPoP", mismatch_proof);
    let mismatch = cab
        .handle(
            OAuthHttpRequest::new("POST", "/v1/devices/register")
                .with_headers(mismatch_hdrs)
                .with_body(
                    serde_json::to_vec(&serde_json::json!({
                        "device_id": "dev-locked-1",
                        "jwk": jwk2
                    }))
                    .unwrap(),
                ),
        )
        .await;
    assert_eq!(mismatch.status, 400);
    assert!(mismatch.text().contains("invalid_dpop_proof"));

    // Proof-derived registration (jkt comes from verified DPoP proof) succeeds
    let proof1 = make_dpop_proof(
        &key1,
        "POST",
        "https://cab.example.com/v1/devices/register",
        None,
        None,
        clock.now_secs(),
        "reg-1",
    );
    let mut hdrs1 = base_hdrs.clone();
    hdrs1.set("DPoP", proof1);
    let first = cab
        .handle(
            OAuthHttpRequest::new("POST", "/v1/devices/register")
                .with_headers(hdrs1)
                .with_body(
                    serde_json::to_vec(&serde_json::json!({"device_id": "dev-locked-1"})).unwrap(),
                ),
        )
        .await;
    assert_eq!(first.status, 201, "body: {}", first.text());

    // Idempotent re-registration with identical key proof succeeds
    let proof1b = make_dpop_proof(
        &key1,
        "POST",
        "https://cab.example.com/v1/devices/register",
        None,
        None,
        clock.now_secs(),
        "reg-1b",
    );
    let mut hdrs1b = base_hdrs.clone();
    hdrs1b.set("DPoP", proof1b);
    let same = cab
        .handle(
            OAuthHttpRequest::new("POST", "/v1/devices/register")
                .with_headers(hdrs1b)
                .with_body(reg_body),
        )
        .await;
    assert_eq!(same.status, 201);

    // Conflicting key replacement for existing device_id is rejected with 409
    let proof2 = make_dpop_proof(
        &key2,
        "POST",
        "https://cab.example.com/v1/devices/register",
        None,
        None,
        clock.now_secs(),
        "reg-2",
    );
    let mut hdrs2 = base_hdrs;
    hdrs2.set("DPoP", proof2);
    let conflict = cab
        .handle(
            OAuthHttpRequest::new("POST", "/v1/devices/register")
                .with_headers(hdrs2)
                .with_body(
                    serde_json::to_vec(&serde_json::json!({
                        "device_id": "dev-locked-1",
                        "jwk": jwk2
                    }))
                    .unwrap(),
                ),
        )
        .await;
    assert_eq!(conflict.status, 409);
    assert!(conflict.text().contains("device_already_registered"));
}

#[tokio::test]
async fn cab_fails_closed_on_empty_audiences_origins_and_clamps_assertion_lifetime() {
    // Empty allowed_audiences & empty allowed_origins both fail closed
    let (cab, _, clock) = make_cab(|c| {
        c.allowed_audiences.clear();
        c.allowed_origins.clear();
    });
    let device_key = OAuthSigningKey::generate(OAuthJwsAlgorithm::Es256, None).unwrap();
    let proof = make_dpop_proof(
        &device_key,
        "POST",
        "https://cab.example.com/oauth/client-assertion",
        None,
        None,
        clock.now_secs(),
        "fail-closed-aud",
    );
    let mut no_origin_hdrs = OAuthHttpHeaders::new([("DPoP", proof.as_str())]);
    no_origin_hdrs.set("Content-Type", "application/x-www-form-urlencoded");
    let aud_rejected = cab
        .handle(
            OAuthHttpRequest::new("POST", "/oauth/client-assertion")
                .with_headers(no_origin_hdrs)
                .with_body(b"aud=https%3A%2F%2Fauth.example.com".to_vec()),
        )
        .await;
    assert_eq!(aud_rejected.status, 400);
    assert!(
        aud_rejected
            .text()
            .contains("aud is not in allowed_audiences")
    );

    let origin_rejected = cab
        .handle(
            OAuthHttpRequest::new("POST", "/oauth/client-assertion")
                .with_headers(OAuthHttpHeaders::new([("Origin", "https://evil.example")])),
        )
        .await;
    assert_eq!(origin_rejected.status, 403);
    assert!(
        origin_rejected
            .headers
            .get("Access-Control-Allow-Origin")
            .is_none()
    );

    // assertion_lifetime_secs outside 1..=60 is rejected at construction
    let key =
        OAuthSigningKey::generate(OAuthJwsAlgorithm::Es256, Some("cab-key-1".into())).unwrap();
    let key_store = CabKeyStore::new(vec![key], "cab-key-1").unwrap();
    for bad_ttl in [0, 61] {
        let mut cfg = CabServerConfig::new(
            "https://cab.example.com",
            "https://cab.example.com/oauth-client-metadata.json",
        );
        cfg.assertion_lifetime_secs = bad_ttl;
        assert!(
            CabServerCore::with_clock_and_random(
                cfg,
                key_store.clone(),
                &[11_u8; 32],
                Arc::new(InMemoryCabDeviceStore::new()),
                Arc::new(InMemoryCabReplayStore::new()),
                clock.clone(),
                Arc::new(TestRandom::new()),
            )
            .is_err()
        );
    }
}

#[tokio::test]
#[allow(clippy::too_many_lines)]
async fn cab_enforces_unauth_rate_limit_before_dpop_crypto_when_remote_address_is_none() {
    // /v1/assertions (via direct handle & cab_router without ConnectInfo): invalid DPoP proofs
    // with distinct random keys / bad signatures hit the shared unauth rate limit before per-JKT
    // or ECDSA verification limits.
    let (cab_assertions, _, _) = make_cab(|c| {
        c.rate_limit_max_requests = 2;
        c.rate_limit_window_secs = 60;
    });
    let mut assertion_headers = OAuthHttpHeaders::new([("DPoP", "not.a.valid-jwt")]);
    assertion_headers.set("Content-Type", "application/x-www-form-urlencoded");
    let assertion_body = b"aud=https%3A%2F%2Fauth.example.com".to_vec();

    for attempt in 0..2 {
        let resp = cab_assertions
            .handle(
                OAuthHttpRequest::new("POST", "/v1/assertions")
                    .with_headers(assertion_headers.clone())
                    .with_body(assertion_body.clone()),
            )
            .await;
        assert_eq!(
            resp.status,
            400,
            "attempt {attempt} should fail DPoP validation: {}",
            resp.text()
        );
        assert!(resp.text().contains("invalid_dpop_proof"));
    }

    let throttled_assertion = cab_assertions
        .handle(
            OAuthHttpRequest::new("POST", "/v1/assertions")
                .with_headers(assertion_headers)
                .with_body(assertion_body.clone()),
        )
        .await;
    assert_eq!(throttled_assertion.status, 429);
    assert!(throttled_assertion.text().contains("rate_limited"));

    // Axum cab_router without ConnectInfo leaves remote_address = None and also enforces 429.
    let mut app = cab_router::<()>(cab_assertions);
    let axum_resp = app
        .call(
            Request::post("/v1/assertions")
                .header("Content-Type", "application/x-www-form-urlencoded")
                .header("DPoP", "not.a.valid-jwt")
                .body(Body::from(assertion_body))
                .unwrap(),
        )
        .await
        .unwrap();
    assert_eq!(axum_resp.status(), StatusCode::TOO_MANY_REQUESTS);

    // /v1/devices/register without remote_address also enforces shared unauth rate limit upfront.
    let (cab_register, _, _) = make_cab(|c| {
        c.rate_limit_max_requests = 2;
        c.rate_limit_window_secs = 60;
    });
    let mut reg_headers = OAuthHttpHeaders::new([("DPoP", "still.not.valid")]);
    reg_headers.set("Content-Type", "application/json");
    let reg_body = br#"{"device_id":"dev-flood"}"#.to_vec();

    for attempt in 0..2 {
        let resp = cab_register
            .handle(
                OAuthHttpRequest::new("POST", "/v1/devices/register")
                    .with_headers(reg_headers.clone())
                    .with_body(reg_body.clone()),
            )
            .await;
        assert_eq!(
            resp.status,
            400,
            "attempt {attempt} should return 400 before throttling: {}",
            resp.text()
        );
        assert!(resp.text().contains("invalid_dpop_proof"));
    }

    let throttled_register = cab_register
        .handle(
            OAuthHttpRequest::new("POST", "/v1/devices/register")
                .with_headers(reg_headers)
                .with_body(reg_body),
        )
        .await;
    assert_eq!(throttled_register.status, 429);
    assert!(throttled_register.text().contains("rate_limited"));
}

#[tokio::test]
async fn cab_enforces_per_jkt_rate_limit_even_with_distinct_remote_addresses() {
    let (cab, _, clock) = make_cab(|c| {
        c.rate_limit_max_requests = 2;
        c.rate_limit_window_secs = 60;
    });
    let device_key = OAuthSigningKey::generate(OAuthJwsAlgorithm::Es256, None).unwrap();

    // Same DPoP key across 3 distinct client IPs must still trip the per-jkt limit on the 3rd hit.
    for (idx, ip) in ["198.51.100.1", "198.51.100.2", "198.51.100.3"]
        .into_iter()
        .enumerate()
    {
        let proof = make_dpop_proof(
            &device_key,
            "POST",
            "https://cab.example.com/oauth/client-assertion",
            None,
            None,
            clock.now_secs(),
            &format!("dist-ip-{idx}"),
        );
        let mut headers = OAuthHttpHeaders::new([("DPoP", proof.as_str())]);
        headers.set("Content-Type", "application/x-www-form-urlencoded");
        let resp = cab
            .handle(
                OAuthHttpRequest::new("POST", "/oauth/client-assertion")
                    .with_remote_address(ip)
                    .with_headers(headers)
                    .with_body(b"aud=https%3A%2F%2Fauth.example.com".to_vec()),
            )
            .await;
        if idx < 2 {
            assert_eq!(resp.status, 200, "attempt {idx}: {}", resp.text());
        } else {
            assert_eq!(resp.status, 429, "3rd hit for same jkt must throttle");
            assert!(resp.text().contains("rate_limited"));
        }
    }

    // Also verify /v1/devices/register enforces per-jkt rate limiting when remote_address is Some.
    let reg_key = OAuthSigningKey::generate(OAuthJwsAlgorithm::Es256, None).unwrap();
    for (idx, ip) in ["203.0.113.10", "203.0.113.11", "203.0.113.12"]
        .into_iter()
        .enumerate()
    {
        let proof = make_dpop_proof(
            &reg_key,
            "POST",
            "https://cab.example.com/v1/devices/register",
            None,
            None,
            clock.now_secs(),
            &format!("dist-reg-{idx}"),
        );
        let mut headers = OAuthHttpHeaders::new([("DPoP", proof.as_str())]);
        headers.set("Content-Type", "application/json");
        let resp = cab
            .handle(
                OAuthHttpRequest::new("POST", "/v1/devices/register")
                    .with_remote_address(ip)
                    .with_headers(headers)
                    .with_body(
                        serde_json::to_vec(
                            &serde_json::json!({ "device_id": format!("dev-{idx}") }),
                        )
                        .unwrap(),
                    ),
            )
            .await;
        if idx < 2 {
            assert_eq!(resp.status, 201, "reg attempt {idx}: {}", resp.text());
        } else {
            assert_eq!(resp.status, 429);
        }
    }
}

#[tokio::test]
#[allow(clippy::too_many_lines)]
async fn cab_isolates_unauth_flood_and_ip_spraying_from_authenticated_dpop_clients() {
    // 1. remote_address == None: unauthenticated flood saturates unauth:dpop (429) without
    // starving valid DPoP clients, which stay isolated in their own per-jkt buckets.
    let (cab, _, clock) = make_cab(|c| {
        c.rate_limit_max_requests = 2;
        c.rate_limit_window_secs = 60;
        c.rate_limit_max_keys = 3;
    });
    let mut bad_headers = OAuthHttpHeaders::new([("DPoP", "not.a.valid-jwt")]);
    bad_headers.set("Content-Type", "application/x-www-form-urlencoded");
    let body = b"aud=https%3A%2F%2Fauth.example.com".to_vec();

    for attempt in 0..4 {
        let resp = cab
            .handle(
                OAuthHttpRequest::new("POST", "/v1/assertions")
                    .with_headers(bad_headers.clone())
                    .with_body(body.clone()),
            )
            .await;
        assert_eq!(resp.status, if attempt < 2 { 400 } else { 429 });
    }

    let legit_key = OAuthSigningKey::generate(OAuthJwsAlgorithm::Es256, None).unwrap();
    for idx in 0..3 {
        let proof = make_dpop_proof(
            &legit_key,
            "POST",
            "https://cab.example.com/v1/assertions",
            None,
            None,
            clock.now_secs(),
            &format!("legit-no-ip-{idx}"),
        );
        let mut hdrs = OAuthHttpHeaders::new([("DPoP", proof.as_str())]);
        hdrs.set("Content-Type", "application/x-www-form-urlencoded");
        let resp = cab
            .handle(
                OAuthHttpRequest::new("POST", "/v1/assertions")
                    .with_headers(hdrs)
                    .with_body(body.clone()),
            )
            .await;
        assert_eq!(
            resp.status,
            if idx < 2 { 200 } else { 429 },
            "valid DPoP client must not be starved by unauth flood (idx={idx}): {}",
            resp.text()
        );
    }

    // 2. IP-spraying saturates ip_rate_limiter (max_keys = 3); new IPs beyond the map capacity
    // fail open on public routes, and a valid DPoP client arriving from a brand-new IP still
    // succeeds.
    for ip_idx in 0..5 {
        let resp = cab
            .handle(
                OAuthHttpRequest::new("GET", "/health")
                    .with_remote_address(format!("10.0.0.{ip_idx}")),
            )
            .await;
        assert_eq!(resp.status, 200);
    }

    let sprayed_legit_key = OAuthSigningKey::generate(OAuthJwsAlgorithm::Es256, None).unwrap();
    let proof = make_dpop_proof(
        &sprayed_legit_key,
        "POST",
        "https://cab.example.com/oauth/client-assertion",
        None,
        None,
        clock.now_secs(),
        "post-ip-spray-1",
    );
    let mut hdrs = OAuthHttpHeaders::new([("DPoP", proof.as_str())]);
    hdrs.set("Content-Type", "application/x-www-form-urlencoded");
    let ok = cab
        .handle(
            OAuthHttpRequest::new("POST", "/oauth/client-assertion")
                .with_remote_address("203.0.113.99")
                .with_headers(hdrs)
                .with_body(body.clone()),
        )
        .await;
    assert_eq!(
        ok.status,
        200,
        "authenticated DPoP client on fresh IP must not be locked out by IP spraying: {}",
        ok.text()
    );

    // Unauthenticated invalid DPoP from a sprayed-out fresh IP still fails closed with 429.
    let unauth_after_spray = cab
        .handle(
            OAuthHttpRequest::new("POST", "/oauth/client-assertion")
                .with_remote_address("203.0.113.100")
                .with_headers(bad_headers)
                .with_body(body),
        )
        .await;
    assert_eq!(unauth_after_spray.status, 429);
}

#[tokio::test]
async fn cab_in_memory_replay_store_is_capacity_bounded_and_evicts_expired_via_heap() {
    let store = InMemoryCabReplayStore::with_capacity(3);
    assert!(store.is_empty().await);

    assert!(store.record_if_fresh(vec![1], 110, 100).await.unwrap());
    assert!(store.record_if_fresh(vec![2], 120, 100).await.unwrap());
    assert!(store.record_if_fresh(vec![3], 130, 100).await.unwrap());
    assert_eq!(store.len().await, 3);

    // Replay of an unexpired entry returns Ok(false).
    assert!(!store.record_if_fresh(vec![1], 110, 100).await.unwrap());

    // Already-expired entry does not consume capacity.
    assert!(store.record_if_fresh(vec![9], 99, 100).await.unwrap());
    assert_eq!(store.len().await, 3);

    // Full of unexpired entries -> fails closed with 503 temporarily_unavailable.
    let full = store.record_if_fresh(vec![4], 140, 100).await.unwrap_err();
    assert_eq!(full.status, 503);
    assert_eq!(full.error, "temporarily_unavailable");
    assert_eq!(store.len().await, 3);

    // Once entry [1] expires at t=110, min-heap eviction immediately frees its slot while
    // retaining unexpired entries [2] and [3].
    assert!(store.record_if_fresh(vec![4], 140, 110).await.unwrap());
    assert_eq!(store.len().await, 3);
    assert!(!store.record_if_fresh(vec![2], 120, 110).await.unwrap());
    assert!(store.record_if_fresh(vec![1], 150, 110).await.is_err());
}

fn make_cab_with_replay_store(
    mutate: impl FnOnce(&mut CabServerConfig),
    replay_store: Arc<InMemoryCabReplayStore>,
) -> (Arc<CabServerCore>, Arc<TestClock>) {
    let key =
        OAuthSigningKey::generate(OAuthJwsAlgorithm::Es256, Some("cab-key-1".into())).unwrap();
    let key_store = CabKeyStore::new(vec![key], "cab-key-1").unwrap();
    let mut cfg = CabServerConfig::new(
        "https://cab.example.com",
        "https://cab.example.com/oauth-client-metadata.json",
    );
    cfg.allowed_audiences = vec!["https://auth.example.com".into()];
    mutate(&mut cfg);
    let clock = Arc::new(TestClock::new(1_700_000_000));
    let cab = Arc::new(
        CabServerCore::with_clock_and_random(
            cfg,
            key_store,
            &[11_u8; 32],
            Arc::new(InMemoryCabDeviceStore::new()),
            replay_store,
            clock.clone(),
            Arc::new(TestRandom::new()),
        )
        .unwrap(),
    );
    (cab, clock)
}

fn mint_request(proof: &str, ip: Option<&str>) -> OAuthHttpRequest {
    let mut headers = OAuthHttpHeaders::new([("DPoP", proof)]);
    headers.set("Content-Type", "application/x-www-form-urlencoded");
    let mut req = OAuthHttpRequest::new("POST", "/oauth/client-assertion")
        .with_headers(headers)
        .with_body(b"aud=https%3A%2F%2Fauth.example.com".to_vec());
    if let Some(ip) = ip {
        req = req.with_remote_address(ip);
    }
    req
}

fn register_request(proof: &str, device_id: &str, ip: Option<&str>) -> OAuthHttpRequest {
    let mut headers = OAuthHttpHeaders::new([("DPoP", proof)]);
    headers.set("Content-Type", "application/json");
    let mut req = OAuthHttpRequest::new("POST", "/v1/devices/register")
        .with_headers(headers)
        .with_body(serde_json::to_vec(&serde_json::json!({ "device_id": device_id })).unwrap());
    if let Some(ip) = ip {
        req = req.with_remote_address(ip);
    }
    req
}

/// Item A: a rate-limited DPoP request must not consume a replay-store slot, and the same
/// (never-accepted) proof must remain usable once the limit window passes.
#[tokio::test]
async fn cab_rate_limited_dpop_requests_do_not_consume_replay_store_capacity() {
    let replay = Arc::new(InMemoryCabReplayStore::with_capacity(1_000));
    let (cab, clock) = make_cab_with_replay_store(
        |c| {
            c.rate_limit_max_requests = 1;
            c.rate_limit_window_secs = 60;
        },
        replay.clone(),
    );
    let key = OAuthSigningKey::generate(OAuthJwsAlgorithm::Es256, None).unwrap();
    let url = "https://cab.example.com/oauth/client-assertion";
    let p1 = make_dpop_proof(&key, "POST", url, None, None, clock.now_secs(), "rl-1");
    assert_eq!(
        cab.handle(mint_request(&p1, Some("198.51.100.7")))
            .await
            .status,
        200
    );
    assert_eq!(replay.len().await, 1);

    let p2 = make_dpop_proof(&key, "POST", url, None, None, clock.now_secs(), "rl-2");
    // Distinct IPs (and no IP at all) so the request passes the IP pre-check and reaches the
    // post-signature per-jkt limit.
    for idx in 0..5 {
        let ip = format!("198.51.100.{}", 20 + idx);
        let resp = cab.handle(mint_request(&p2, Some(&ip))).await;
        assert_eq!(resp.status, 429, "{}", resp.text());
    }
    let resp = cab.handle(mint_request(&p2, None)).await;
    assert_eq!(resp.status, 429, "{}", resp.text());
    assert_eq!(
        replay.len().await,
        1,
        "rate-limited proofs must not be recorded in the replay store"
    );

    clock.advance(61);
    let retried = cab.handle(mint_request(&p2, Some("198.51.100.7"))).await;
    assert_eq!(
        retried.status,
        200,
        "a proof that was only rate limited must not be treated as replayed: {}",
        retried.text()
    );
    // Real replays are still rejected.
    clock.advance(61);
    let replayed = cab.handle(mint_request(&p2, Some("198.51.100.8"))).await;
    assert_eq!(replayed.status, 400);
    assert!(replayed.text().contains("invalid_dpop_proof"));
}

/// Item B: attacker-minted jkts that fill the jkt limiter's bucket map must not 429 every new
/// key; existing buckets keep being enforced.
#[tokio::test]
async fn cab_jkt_limiter_fails_open_for_new_keys_when_bucket_map_is_full() {
    let (cab, clock) = make_cab_with_replay_store(
        |c| {
            c.rate_limit_max_requests = 2;
            c.rate_limit_window_secs = 60;
            c.rate_limit_max_keys = 3;
        },
        Arc::new(InMemoryCabReplayStore::new()),
    );
    let reg_url = "https://cab.example.com/v1/devices/register";
    let first = OAuthSigningKey::generate(OAuthJwsAlgorithm::Es256, None).unwrap();
    for idx in 0..2 {
        let proof = make_dpop_proof(
            &first,
            "POST",
            reg_url,
            None,
            None,
            clock.now_secs(),
            &format!("first-{idx}"),
        );
        let ip = format!("192.0.2.{idx}");
        let resp = cab
            .handle(register_request(
                &proof,
                &format!("first-dev-{idx}"),
                Some(&ip),
            ))
            .await;
        assert_eq!(resp.status, 201, "{}", resp.text());
    }
    // Fill the jkt bucket map with freshly minted keys from distinct IPs.
    for idx in 0..4 {
        let k = OAuthSigningKey::generate(OAuthJwsAlgorithm::Es256, None).unwrap();
        let proof = make_dpop_proof(
            &k,
            "POST",
            reg_url,
            None,
            None,
            clock.now_secs(),
            &format!("sybil-{idx}"),
        );
        let ip = format!("192.0.2.{}", 10 + idx);
        let resp = cab
            .handle(register_request(
                &proof,
                &format!("sybil-dev-{idx}"),
                Some(&ip),
            ))
            .await;
        assert_eq!(resp.status, 201, "sybil {idx}: {}", resp.text());
    }
    // A brand-new legitimate key is still admitted.
    let legit = OAuthSigningKey::generate(OAuthJwsAlgorithm::Es256, None).unwrap();
    let proof = make_dpop_proof(
        &legit,
        "POST",
        reg_url,
        None,
        None,
        clock.now_secs(),
        "legit-1",
    );
    let resp = cab
        .handle(register_request(&proof, "legit-dev", Some("192.0.2.200")))
        .await;
    assert_eq!(
        resp.status,
        201,
        "new jkt must not be globally locked out: {}",
        resp.text()
    );
    // The already-tracked key is still limited.
    let proof = make_dpop_proof(
        &first,
        "POST",
        reg_url,
        None,
        None,
        clock.now_secs(),
        "first-3",
    );
    let resp = cab
        .handle(register_request(&proof, "first-dev-3", Some("192.0.2.201")))
        .await;
    assert_eq!(resp.status, 429);
}

/// Item C: static public endpoints are never globally lockable; `/nonce` keeps a generous
/// shared limit when the client IP is unknown; new IPs fail open when the IP map is full; IPv6
/// clients are aggregated to their /64.
#[tokio::test]
async fn cab_public_endpoints_cannot_be_globally_locked_out() {
    let (cab, _clock) = make_cab_with_replay_store(
        |c| {
            c.rate_limit_max_requests = 2;
            c.rate_limit_window_secs = 60;
            c.rate_limit_max_keys = 3;
        },
        Arc::new(InMemoryCabReplayStore::new()),
    );
    // Unknown IP: static endpoints never 429 regardless of volume.
    for _ in 0..10 {
        for path in ["/health", "/.well-known/jwks.json"] {
            let resp = cab.handle(OAuthHttpRequest::new("GET", path)).await;
            assert_eq!(resp.status, 200, "{path}");
        }
    }
    // Unknown IP: /nonce uses a generous shared bucket, not the per-IP limit.
    for _ in 0..10 {
        let resp = cab.handle(OAuthHttpRequest::new("POST", "/nonce")).await;
        assert_eq!(resp.status, 200);
    }
    // Known IP: per-IP limit still enforced.
    for idx in 0..3 {
        let resp = cab
            .handle(OAuthHttpRequest::new("GET", "/health").with_remote_address("198.51.100.1"))
            .await;
        assert_eq!(resp.status, if idx < 2 { 200 } else { 429 });
    }
    // IP spray fills the map; new IPs are admitted (fail open), existing ones stay enforced.
    for idx in 0..10 {
        let resp = cab
            .handle(
                OAuthHttpRequest::new("GET", "/health")
                    .with_remote_address(format!("10.1.0.{idx}")),
            )
            .await;
        assert_eq!(resp.status, 200, "sprayed ip {idx}");
    }
    let resp = cab
        .handle(OAuthHttpRequest::new("GET", "/health").with_remote_address("198.51.100.1"))
        .await;
    assert_eq!(resp.status, 429);

    // IPv6 addresses within one /64 share a bucket.
    let (cab6, _) = make_cab_with_replay_store(
        |c| {
            c.rate_limit_max_requests = 2;
            c.rate_limit_window_secs = 60;
        },
        Arc::new(InMemoryCabReplayStore::new()),
    );
    for (idx, ip) in [
        "2001:db8:1:2::1",
        "2001:db8:1:2::2",
        "[2001:db8:1:2:ffff::3]:443",
    ]
    .into_iter()
    .enumerate()
    {
        let resp = cab6
            .handle(OAuthHttpRequest::new("GET", "/health").with_remote_address(ip))
            .await;
        assert_eq!(resp.status, if idx < 2 { 200 } else { 429 }, "{ip}");
    }
    let other64 = cab6
        .handle(OAuthHttpRequest::new("GET", "/health").with_remote_address("2001:db8:1:3::1"))
        .await;
    assert_eq!(other64.status, 200);
}

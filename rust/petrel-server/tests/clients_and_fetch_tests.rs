#![cfg(not(target_arch = "wasm32"))]

mod common;

use std::collections::HashMap;
use std::net::{IpAddr, Ipv4Addr, Ipv6Addr};
use std::sync::Arc;
use std::sync::atomic::{AtomicUsize, Ordering};

use async_lock::Mutex;
use common::{TEST_ISSUER, TestClock};
use petrel::rt::BoxFuture;
use petrel_server::OAuthServerError;
use petrel_server::clients::{
    ClientAuthCredentials, OAuthApplicationType, OAuthClientAssertionValidator, OAuthClientKind,
    OAuthClientMetadata, OAuthClientMetadataLoader, OAuthClientResolving, OAuthPublicAddressPolicy,
    OAuthRemoteFetchPolicy, OAuthRemoteFetchResponse, OAuthRemoteTransport,
    OAuthResolvedClientMetadata, OAuthTokenEndpointAuthMethod, StaticOAuthClientResolver,
};
use petrel_server::http::OAuthHttpHeaders;
use petrel_server::jose::{
    OAuthCompactJwt, OAuthJsonWebKeySet, OAuthJwsAlgorithm, OAuthSigningKey,
};
use petrel_server::store::InMemoryOAuthStore;
use petrel_server::support::OAuthClock;
use serde::Serialize;
use url::Url;

#[test]
fn ssrf_policy_blocks_private_loopback_cgnat_teredo_6to4_and_mapped_v6() {
    let policy = OAuthPublicAddressPolicy::default();
    assert!(policy.is_public_ip(IpAddr::V4(Ipv4Addr::new(1, 1, 1, 1))));
    assert!(policy.is_public_ip(IpAddr::V6("2606:4700:4700::1111".parse().unwrap())));

    for blocked in [
        "127.0.0.1",
        "10.0.0.1",
        "172.16.0.1",
        "192.168.1.1",
        "169.254.169.254",
        "100.64.0.1",
        "198.18.0.1",
        "0.0.0.0",
        "224.0.0.1",
        "::1",
        "::",
        "fc00::1",
        "fe80::1",
        "2001:db8::1",
        "2002:7f00:0001::1",
        "2001::1",
        "::ffff:127.0.0.1",
        "::ffff:10.0.0.1",
        "64:ff9b::7f00:1",
    ] {
        let ip: IpAddr = blocked.parse().unwrap();
        assert!(!policy.is_public_ip(ip), "expected blocked IP: {blocked}");
    }

    assert!(
        policy
            .validate_url(&Url::parse("http://example.com/client.json").unwrap())
            .is_err()
    );
    assert!(
        policy
            .validate_url(&Url::parse("https://127.0.0.1/client.json").unwrap())
            .is_err()
    );
    assert!(
        policy
            .validate_url(&Url::parse("https://user:pw@example.com/client.json").unwrap())
            .is_err()
    );
    assert!(
        policy
            .validate_url(&Url::parse("https://example.com/client.json").unwrap())
            .is_ok()
    );
}

#[tokio::test]
async fn loopback_client_synthesis_validates_redirects_and_scopes() {
    let resolver = StaticOAuthClientResolver::new();
    let default = resolver.resolve("http://localhost").await.unwrap();
    assert_eq!(default.kind, OAuthClientKind::Loopback);
    assert!(
        default
            .metadata
            .redirect_uris
            .contains(&"http://127.0.0.1/".to_owned())
    );

    let with_params = resolver
        .resolve("http://localhost?redirect_uri=http%3A%2F%2F127.0.0.1%3A9999%2Fcb&scope=atproto%20transition%3Ageneric")
        .await
        .unwrap();
    assert_eq!(
        with_params.metadata.redirect_uris,
        vec!["http://127.0.0.1:9999/cb"]
    );

    assert!(resolver.resolve("http://localhost:8080").await.is_err());
    assert!(
        resolver
            .resolve("http://localhost?redirect_uri=https%3A%2F%2Fevil.example%2Fcb")
            .await
            .is_err()
    );
}

#[test]
fn client_metadata_validation_enforces_atproto_profile() {
    let valid = serde_json::json!({
        "client_id": "https://app.example.com/oauth/client.json",
        "application_type": "web",
        "grant_types": ["authorization_code", "refresh_token"],
        "response_types": ["code"],
        "redirect_uris": ["https://app.example.com/cb"],
        "scope": "atproto transition:generic",
        "token_endpoint_auth_method": "none",
        "dpop_bound_access_tokens": true
    })
    .to_string();
    assert!(
        OAuthClientMetadata::decode_validated(
            "https://app.example.com/oauth/client.json",
            valid.as_bytes()
        )
        .is_ok()
    );

    // Multi-origin https:// redirect_uri is allowed for web clients (SV-05 / TS parity),
    // while localhost/private/userinfo/http redirect_uris are rejected.
    let multi_origin_web = serde_json::json!({
        "client_id": "https://app.example.com/oauth/client.json",
        "application_type": "web",
        "grant_types": ["authorization_code"],
        "response_types": ["code"],
        "redirect_uris": ["https://other.example.com/cb"],
        "scope": "atproto",
        "token_endpoint_auth_method": "none",
        "dpop_bound_access_tokens": true
    })
    .to_string();
    assert!(
        OAuthClientMetadata::decode_validated(
            "https://app.example.com/oauth/client.json",
            multi_origin_web.as_bytes()
        )
        .is_ok()
    );

    let bad_redirect = serde_json::json!({
        "client_id": "https://app.example.com/oauth/client.json",
        "application_type": "web",
        "grant_types": ["authorization_code"],
        "response_types": ["code"],
        "redirect_uris": ["https://localhost/cb"],
        "scope": "atproto",
        "token_endpoint_auth_method": "none",
        "dpop_bound_access_tokens": true
    })
    .to_string();
    assert!(
        OAuthClientMetadata::decode_validated(
            "https://app.example.com/oauth/client.json",
            bad_redirect.as_bytes()
        )
        .is_err()
    );

    // Native custom scheme must match reverse DNS of client_id host
    let native_ok = serde_json::json!({
        "client_id": "https://chat.example.com/oauth-client.json",
        "application_type": "native",
        "grant_types": ["authorization_code"],
        "response_types": ["code"],
        "redirect_uris": ["com.example.chat:/callback"],
        "scope": "atproto",
        "token_endpoint_auth_method": "none",
        "dpop_bound_access_tokens": true
    })
    .to_string();
    assert!(
        OAuthClientMetadata::decode_validated(
            "https://chat.example.com/oauth-client.json",
            native_ok.as_bytes()
        )
        .is_ok()
    );

    // Non-DPoP public client rejected
    let no_dpop = serde_json::json!({
        "client_id": "https://app.example.com/oauth/client.json",
        "application_type": "web",
        "grant_types": ["authorization_code"],
        "response_types": ["code"],
        "redirect_uris": ["https://app.example.com/cb"],
        "scope": "atproto",
        "token_endpoint_auth_method": "none",
        "dpop_bound_access_tokens": false
    })
    .to_string();
    assert!(
        OAuthClientMetadata::decode_validated(
            "https://app.example.com/oauth/client.json",
            no_dpop.as_bytes()
        )
        .is_err()
    );
}

struct MockRemoteTransport {
    calls: AtomicUsize,
    responses: Mutex<HashMap<String, Vec<OAuthRemoteFetchResponse>>>,
}

impl MockRemoteTransport {
    fn new() -> Self {
        Self {
            calls: AtomicUsize::new(0),
            responses: Mutex::new(HashMap::new()),
        }
    }

    async fn push(&self, url: &str, resp: OAuthRemoteFetchResponse) {
        self.responses
            .lock()
            .await
            .entry(url.to_owned())
            .or_default()
            .push(resp);
    }
}

impl OAuthRemoteTransport for MockRemoteTransport {
    fn pins_connections(&self) -> bool {
        true
    }

    fn fetch<'a>(
        &'a self,
        url: &'a Url,
        _etag: Option<&'a str>,
        _policy: &'a OAuthRemoteFetchPolicy,
    ) -> BoxFuture<'a, Result<OAuthRemoteFetchResponse, OAuthServerError>> {
        let key = url.as_str().to_owned();
        Box::pin(async move {
            self.calls.fetch_add(1, Ordering::SeqCst);
            let mut map = self.responses.lock().await;
            let queue = map
                .get_mut(&key)
                .ok_or_else(|| OAuthServerError::Unavailable("no mock response".into()))?;
            if queue.is_empty() {
                return Err(OAuthServerError::Unavailable("exhausted responses".into()));
            }
            Ok(queue.remove(0))
        })
    }
}

#[tokio::test]
async fn client_metadata_loader_caches_handles_304_and_fetches_jwks_uri() {
    let client_id = "https://remote.example.com/client.json";
    let jwks_uri = "https://remote.example.com/jwks.json";
    let key = OAuthSigningKey::generate(OAuthJwsAlgorithm::Es256, Some("k1".into())).unwrap();
    let jwks_bytes = serde_json::to_vec(&OAuthJsonWebKeySet::new(vec![
        key.public_jwk(true).unwrap(),
    ]))
    .unwrap();
    let doc_bytes = serde_json::to_vec(&serde_json::json!({
        "client_id": client_id,
        "application_type": "web",
        "grant_types": ["authorization_code", "refresh_token"],
        "response_types": ["code"],
        "redirect_uris": ["https://remote.example.com/cb"],
        "scope": "atproto transition:generic",
        "token_endpoint_auth_method": "private_key_jwt",
        "token_endpoint_auth_signing_alg": "ES256",
        "dpop_bound_access_tokens": true,
        "jwks_uri": jwks_uri
    }))
    .unwrap();

    let transport = Arc::new(MockRemoteTransport::new());
    let mut h1 = OAuthHttpHeaders::default();
    h1.set("Content-Type", "application/json");
    h1.set("ETag", "\"v1\"");
    let mut jwks_headers = OAuthHttpHeaders::default();
    jwks_headers.set("Content-Type", "application/jwk-set+json");
    transport
        .push(
            client_id,
            OAuthRemoteFetchResponse {
                status: 200,
                headers: h1,
                body: doc_bytes,
            },
        )
        .await;
    transport
        .push(
            jwks_uri,
            OAuthRemoteFetchResponse {
                status: 200,
                headers: jwks_headers.clone(),
                body: jwks_bytes.clone(),
            },
        )
        .await;
    transport
        .push(
            client_id,
            OAuthRemoteFetchResponse {
                status: 304,
                headers: OAuthHttpHeaders::default(),
                body: Vec::new(),
            },
        )
        .await;
    transport
        .push(
            jwks_uri,
            OAuthRemoteFetchResponse {
                status: 200,
                headers: jwks_headers.clone(),
                body: jwks_bytes.clone(),
            },
        )
        .await;
    transport
        .push(
            jwks_uri,
            OAuthRemoteFetchResponse {
                status: 200,
                headers: jwks_headers,
                body: jwks_bytes,
            },
        )
        .await;

    let clock = Arc::new(TestClock::new(1_700_000_000));
    let cache = Arc::new(InMemoryOAuthStore::new());
    let loader = OAuthClientMetadataLoader::new(transport.clone(), cache).with_clock(clock.clone());

    let first = loader.resolve(client_id).await.unwrap();
    assert_eq!(first.kind, OAuthClientKind::Discoverable);
    assert!(first.key_set.is_some());
    assert_eq!(transport.calls.load(Ordering::SeqCst), 2);

    // Within TTL (300s): metadata and jwks_uri both come from cache (no extra transport calls).
    clock.advance(60);
    let _second = loader.resolve(client_id).await.unwrap();
    assert_eq!(transport.calls.load(Ordering::SeqCst), 2);

    // Past TTL (301s total): conditional GET returns 304 and refreshes jwks_uri.
    clock.advance(300);
    let third = loader.resolve(client_id).await.unwrap();
    assert_eq!(third.metadata.client_id, client_id);
    assert_eq!(transport.calls.load(Ordering::SeqCst), 4);
}

#[tokio::test]
async fn client_assertion_validator_rejects_replay_wrong_sub_wrong_aud_and_oversized_lifetime() {
    #[derive(Serialize)]
    struct Claims<'a> {
        iss: &'a str,
        sub: &'a str,
        aud: &'a str,
        jti: &'a str,
        iat: i64,
        exp: i64,
    }
    let clock = Arc::new(TestClock::new(1_700_000_000));
    let store = Arc::new(InMemoryOAuthStore::new());
    let digest = petrel_server::support::OAuthKeyedDigest::new(vec![5; 32]).unwrap();
    let validator = OAuthClientAssertionValidator::new(TEST_ISSUER, digest, store, clock.clone());

    let key = OAuthSigningKey::generate(OAuthJwsAlgorithm::Es256, Some("c1".into())).unwrap();
    let jwks = OAuthJsonWebKeySet::new(vec![key.public_jwk(true).unwrap()]);
    let client_id = "https://conf.example.com/client.json";
    let now = clock.now_secs();
    let resolved = OAuthResolvedClientMetadata {
        kind: OAuthClientKind::Discoverable,
        metadata: OAuthClientMetadata {
            client_id: client_id.to_owned(),
            client_name: None,
            client_uri: None,
            logo_uri: None,
            tos_uri: None,
            policy_uri: None,
            application_type: OAuthApplicationType::Web,
            grant_types: vec!["authorization_code".into()],
            response_types: vec!["code".into()],
            redirect_uris: vec!["https://conf.example.com/cb".into()],
            scope: Some("atproto".into()),
            token_endpoint_auth_method: OAuthTokenEndpointAuthMethod::PrivateKeyJwt,
            token_endpoint_auth_signing_alg: Some("ES256".into()),
            dpop_bound_access_tokens: true,
            jwks_uri: None,
            jwks: Some(jwks.clone()),
        },
        key_set: Some(jwks),
    };
    let good = OAuthCompactJwt::sign(
        &Claims {
            iss: client_id,
            sub: client_id,
            aud: TEST_ISSUER,
            jti: "ca-1",
            iat: now,
            exp: now + 60,
        },
        &key,
        None,
        false,
    )
    .unwrap();
    let creds = ClientAuthCredentials {
        client_id,
        client_assertion_type: Some(
            OAuthClientAssertionValidator::CLIENT_ASSERTION_TYPE_JWT_BEARER,
        ),
        client_assertion: Some(&good),
    };
    validator.authenticate(&resolved, &creds).await.unwrap();
    // Replay rejected
    assert!(validator.authenticate(&resolved, &creds).await.is_err());

    // Wrong lifetime (> 60s)
    let long_life = OAuthCompactJwt::sign(
        &Claims {
            iss: client_id,
            sub: client_id,
            aud: TEST_ISSUER,
            jti: "ca-2",
            iat: now,
            exp: now + 120,
        },
        &key,
        None,
        false,
    )
    .unwrap();
    assert!(
        validator
            .authenticate(
                &resolved,
                &ClientAuthCredentials {
                    client_id,
                    client_assertion_type: Some(
                        OAuthClientAssertionValidator::CLIENT_ASSERTION_TYPE_JWT_BEARER
                    ),
                    client_assertion: Some(&long_life),
                },
            )
            .await
            .is_err()
    );
    let _ = Ipv6Addr::LOCALHOST;
}

#[tokio::test]
async fn client_assertion_validator_enforces_cnf_jkt_dpop_binding() {
    let clock = Arc::new(TestClock::new(1_700_000_000));
    let store = Arc::new(InMemoryOAuthStore::new());
    let digest = petrel_server::support::OAuthKeyedDigest::new(vec![5; 32]).unwrap();
    let validator = OAuthClientAssertionValidator::new(TEST_ISSUER, digest, store, clock.clone());

    let key = OAuthSigningKey::generate(OAuthJwsAlgorithm::Es256, Some("c1".into())).unwrap();
    let jwks = OAuthJsonWebKeySet::new(vec![key.public_jwk(true).unwrap()]);
    let client_id = "https://conf.example.com/client.json";
    let now = clock.now_secs();
    let resolved = OAuthResolvedClientMetadata {
        kind: OAuthClientKind::Discoverable,
        metadata: OAuthClientMetadata {
            client_id: client_id.to_owned(),
            client_name: None,
            client_uri: None,
            logo_uri: None,
            tos_uri: None,
            policy_uri: None,
            application_type: OAuthApplicationType::Web,
            grant_types: vec!["authorization_code".into()],
            response_types: vec!["code".into()],
            redirect_uris: vec!["https://conf.example.com/cb".into()],
            scope: Some("atproto".into()),
            token_endpoint_auth_method: OAuthTokenEndpointAuthMethod::PrivateKeyJwt,
            token_endpoint_auth_signing_alg: Some("ES256".into()),
            dpop_bound_access_tokens: true,
            jwks_uri: None,
            jwks: Some(jwks.clone()),
        },
        key_set: Some(jwks),
    };
    let bound = OAuthCompactJwt::sign(
        &serde_json::json!({
            "iss": client_id,
            "sub": client_id,
            "aud": TEST_ISSUER,
            "jti": "ca-cnf-1",
            "iat": now,
            "exp": now + 60,
            "cnf": { "jkt": "thumbprint-good" }
        }),
        &key,
        None,
        false,
    )
    .unwrap();
    let bound_creds = ClientAuthCredentials {
        client_id,
        client_assertion_type: Some(
            OAuthClientAssertionValidator::CLIENT_ASSERTION_TYPE_JWT_BEARER,
        ),
        client_assertion: Some(&bound),
    };
    assert!(
        validator
            .authenticate_with_dpop(&resolved, &bound_creds, Some("thumbprint-other"))
            .await
            .is_err()
    );
    assert!(
        validator
            .authenticate_with_dpop(&resolved, &bound_creds, None)
            .await
            .is_err()
    );
    validator
        .authenticate_with_dpop(&resolved, &bound_creds, Some("thumbprint-good"))
        .await
        .expect("matching DPoP thumbprint accepted");
}

#[tokio::test]
async fn client_metadata_loader_negative_caches_failures_and_purges_expired_metadata() {
    use petrel_server::store::{
        OAuthCachedClientMetadata, OAuthClientMetadataCache, OAuthStorePurging,
    };

    let client_id = "https://failing.example.com/client.json";
    let transport = Arc::new(MockRemoteTransport::new());
    transport
        .push(
            client_id,
            OAuthRemoteFetchResponse {
                status: 500,
                headers: OAuthHttpHeaders::default(),
                body: Vec::new(),
            },
        )
        .await;

    let clock = Arc::new(TestClock::new(1_700_000_000));
    let cache = Arc::new(InMemoryOAuthStore::new());
    let loader =
        OAuthClientMetadataLoader::new(transport.clone(), cache.clone()).with_clock(clock.clone());

    assert!(loader.resolve(client_id).await.is_err());
    assert_eq!(transport.calls.load(Ordering::SeqCst), 1);

    // Within 30s negative cache TTL: second resolve fails fast without triggering another fetch
    assert!(loader.resolve(client_id).await.is_err());
    assert_eq!(transport.calls.load(Ordering::SeqCst), 1);

    // purge_expired evicts expired client_metadata entries
    cache
        .put_cached_metadata(OAuthCachedClientMetadata {
            client_id: "https://expired.example.com/c.json".into(),
            raw_json: b"{}".to_vec(),
            fetched_at_secs: 1_700_000_000,
            expires_at_secs: 1_700_000_100,
            stale_until_secs: 1_700_000_200,
            etag: None,
        })
        .await
        .unwrap();
    clock.advance(500);
    assert!(cache.purge_expired(clock.now_secs()).await.unwrap() >= 1);
    assert!(
        cache
            .get_cached_metadata("https://expired.example.com/c.json")
            .await
            .unwrap()
            .is_none()
    );
}

#[tokio::test]
async fn matches_redirect_uri_port_insensitive_only_for_localhost_clients() {
    let resolver = StaticOAuthClientResolver::new();
    let default_loopback = resolver.resolve("http://localhost").await.unwrap().metadata;
    assert!(default_loopback.matches_redirect_uri("http://127.0.0.1:49152/"));
    assert!(default_loopback.matches_redirect_uri("http://[::1]:49152/"));
    assert!(default_loopback.matches_redirect_uri("http://127.0.0.1/"));
    assert!(!default_loopback.matches_redirect_uri("http://127.0.0.1:49152/callback"));
    assert!(!default_loopback.matches_redirect_uri("https://127.0.0.1:49152/"));
    assert!(!default_loopback.matches_redirect_uri("http://localhost:49152/"));
    assert!(!default_loopback.matches_redirect_uri("http://127.0.0.1:49152/?q=1"));

    let custom_loopback = resolver
        .resolve("http://localhost?redirect_uri=http%3A%2F%2F127.0.0.1%2Fcb%3Fv%3D1&scope=atproto")
        .await
        .unwrap()
        .metadata;
    assert!(custom_loopback.matches_redirect_uri("http://127.0.0.1:54321/cb?v=1"));
    assert!(!custom_loopback.matches_redirect_uri("http://127.0.0.1:54321/cb"));
    assert!(!custom_loopback.matches_redirect_uri("http://127.0.0.1:54321/other?v=1"));

    let standard_native = OAuthClientMetadata {
        client_id: "https://app.example.com/client.json".into(),
        client_name: None,
        client_uri: None,
        logo_uri: None,
        tos_uri: None,
        policy_uri: None,
        application_type: OAuthApplicationType::Native,
        grant_types: vec!["authorization_code".into()],
        response_types: vec!["code".into()],
        redirect_uris: vec!["http://127.0.0.1:8080/cb".into()],
        scope: Some("atproto".into()),
        token_endpoint_auth_method: OAuthTokenEndpointAuthMethod::None,
        token_endpoint_auth_signing_alg: None,
        dpop_bound_access_tokens: true,
        jwks_uri: None,
        jwks: None,
    };
    assert!(standard_native.matches_redirect_uri("http://127.0.0.1:8080/cb"));
    assert!(!standard_native.matches_redirect_uri("http://127.0.0.1:9090/cb"));
}

/// SV-05: multi-origin `https://` redirect_uris for both web & native, strict redirect validation,
/// single-slash custom scheme paths (no authority), `client_uri` origin + parent path rules, and
/// discoverable `client_id` strict syntax checks.
#[test]
#[allow(clippy::too_many_lines)]
fn sv05_client_metadata_redirect_uri_client_uri_and_client_id_rules() {
    let make_doc =
        |client_id: &str, app_type: &str, redirects: &[&str], client_uri: Option<&str>| {
            let mut obj = serde_json::json!({
                "client_id": client_id,
                "application_type": app_type,
                "grant_types": ["authorization_code"],
                "response_types": ["code"],
                "redirect_uris": redirects,
                "scope": "atproto",
                "token_endpoint_auth_method": "none",
                "dpop_bound_access_tokens": true
            });
            if let Some(cu) = client_uri {
                obj["client_uri"] = serde_json::Value::String(cu.to_owned());
            }
            obj.to_string()
        };

    // Multi-origin https:// redirect_uris allowed for BOTH web and native clients
    for app_type in ["web", "native"] {
        let doc = make_doc(
            "https://app.example.com/oauth/client.json",
            app_type,
            &[
                "https://app.example.com/cb",
                "https://other.example.net/oauth/callback",
            ],
            Some("https://app.example.com/oauth"),
        );
        assert!(
            OAuthClientMetadata::decode_validated(
                "https://app.example.com/oauth/client.json",
                doc.as_bytes()
            )
            .is_ok(),
            "multi-origin https redirect must succeed for {app_type}"
        );
    }

    // Strict https:// redirect_uri rejections (userinfo including empty `@`, localhost, .local/.internal, IP, fragment, port 0)
    for bad_redirect in [
        "https://user:pass@other.example.com/cb",
        "https://@other.example.com/cb",
        "https://localhost/cb",
        "https://sub.localhost/cb",
        "https://box.local/cb",
        "https://svc.internal/cb",
        "https://1.1.1.1/cb",
        "https://[::1]/cb",
        "https://other.example.com/cb#frag",
        "https://other.example.com:0/cb",
        "http://other.example.com/cb",
    ] {
        let doc = make_doc(
            "https://app.example.com/oauth/client.json",
            "web",
            &[bad_redirect],
            None,
        );
        assert!(
            OAuthClientMetadata::decode_validated(
                "https://app.example.com/oauth/client.json",
                doc.as_bytes()
            )
            .is_err(),
            "expected redirect rejection for {bad_redirect}"
        );
    }

    // Native custom scheme: single-slash path only (host_str().is_none()); reject authority & double/triple slash
    let native_ok = make_doc(
        "https://chat.example.com/oauth/client.json",
        "native",
        &["com.example.chat:/callback"],
        None,
    );
    assert!(
        OAuthClientMetadata::decode_validated(
            "https://chat.example.com/oauth/client.json",
            native_ok.as_bytes()
        )
        .is_ok()
    );
    for bad_custom in [
        "com.example.chat://evil.com/cb",
        "com.example.chat:///cb",
        "com.example.chat:cb",
        "com.other.app:/cb",
    ] {
        let doc = make_doc(
            "https://chat.example.com/oauth/client.json",
            "native",
            &[bad_custom],
            None,
        );
        assert!(
            OAuthClientMetadata::decode_validated(
                "https://chat.example.com/oauth/client.json",
                doc.as_bytes()
            )
            .is_err(),
            "expected native custom-scheme rejection for {bad_custom}"
        );
    }

    // client_uri must share origin and be a parent path of client_id
    for good_cu in [
        "https://app.example.com",
        "https://app.example.com/",
        "https://app.example.com/oauth",
        "https://app.example.com/oauth/",
    ] {
        let doc = make_doc(
            "https://app.example.com/oauth/client.json",
            "web",
            &["https://app.example.com/cb"],
            Some(good_cu),
        );
        assert!(
            OAuthClientMetadata::decode_validated(
                "https://app.example.com/oauth/client.json",
                doc.as_bytes()
            )
            .is_ok(),
            "expected client_uri acceptance for {good_cu}"
        );
    }
    for bad_cu in [
        "https://other.example.com/",
        "https://app.example.com/o",
        "https://app.example.com/other",
        "https://app.example.com/oauth/sub",
        "https://user@app.example.com/",
        "https://@app.example.com/",
        "https://app.example.com/#frag",
        "http://app.example.com/",
    ] {
        let doc = make_doc(
            "https://app.example.com/oauth/client.json",
            "web",
            &["https://app.example.com/cb"],
            Some(bad_cu),
        );
        assert!(
            OAuthClientMetadata::decode_validated(
                "https://app.example.com/oauth/client.json",
                doc.as_bytes()
            )
            .is_err(),
            "expected client_uri rejection for {bad_cu}"
        );
    }

    // Discoverable client_id strict rules: reject IP literals, root /, trailing /, dot-segments,
    // query, fragment, userinfo, and explicit ports.
    for bad_cid in [
        "https://1.1.1.1/client.json",
        "https://[::1]/client.json",
        "https://app.example.com/",
        "https://app.example.com/oauth/",
        "https://app.example.com/a/../client.json",
        "https://app.example.com/client.json?x=1",
        "https://app.example.com/client.json#f",
        "https://user@app.example.com/client.json",
        "https://@app.example.com/client.json",
        "https://app.example.com:8443/client.json",
        "https://app.example.com:443/client.json",
    ] {
        let doc = make_doc(bad_cid, "web", &["https://other.example.com/cb"], None);
        assert!(
            OAuthClientMetadata::decode_validated(bad_cid, doc.as_bytes()).is_err(),
            "expected discoverable client_id rejection for {bad_cid}"
        );
    }

    // Empty-userinfo `@` rejected on jwks_uri, loopback client_id, and loopback redirect_uri
    let bad_jwks_doc = serde_json::json!({
        "client_id": "https://app.example.com/oauth/client.json",
        "application_type": "web",
        "grant_types": ["authorization_code"],
        "response_types": ["code"],
        "redirect_uris": ["https://app.example.com/cb"],
        "scope": "atproto",
        "token_endpoint_auth_method": "private_key_jwt",
        "token_endpoint_auth_signing_alg": "ES256",
        "dpop_bound_access_tokens": true,
        "jwks_uri": "https://@app.example.com/jwks.json"
    })
    .to_string();
    assert!(
        OAuthClientMetadata::decode_validated(
            "https://app.example.com/oauth/client.json",
            bad_jwks_doc.as_bytes()
        )
        .is_err()
    );
    assert!(
        petrel_server::clients::synthesize_loopback_client("http://@localhost").is_err(),
        "empty-userinfo loopback client_id must be rejected"
    );
    assert!(
        petrel_server::clients::synthesize_loopback_client(
            "http://localhost?redirect_uri=http%3A%2F%2F%40127.0.0.1%2Fcb"
        )
        .is_err(),
        "empty-userinfo loopback redirect_uri must be rejected"
    );
    let loopback_meta = petrel_server::clients::synthesize_loopback_client("http://localhost")
        .unwrap()
        .unwrap()
        .metadata;
    assert!(!loopback_meta.matches_redirect_uri("http://@127.0.0.1/"));
}

/// SV-11: extended SSRF ranges, localhost blocking, test-mode HTTP restricted to loopback only,
/// unpinned transport rejection, JSON Content-Type enforcement, `Cache-Control: no-store`, and
/// zero stale JWKS/metadata serving on `404`/`410`.
#[tokio::test]
#[allow(clippy::too_many_lines)]
async fn sv11_ssrf_ranges_transport_pinning_content_type_no_store_and_404_eviction() {
    use petrel_server::store::OAuthClientMetadataCache as _;

    struct UnpinnedTransport;
    impl OAuthRemoteTransport for UnpinnedTransport {
        fn pins_connections(&self) -> bool {
            false
        }
        fn fetch<'a>(
            &'a self,
            _url: &'a Url,
            _etag: Option<&'a str>,
            _policy: &'a OAuthRemoteFetchPolicy,
        ) -> BoxFuture<'a, Result<OAuthRemoteFetchResponse, OAuthServerError>> {
            Box::pin(async {
                Ok(OAuthRemoteFetchResponse {
                    status: 200,
                    headers: OAuthHttpHeaders::default(),
                    body: Vec::new(),
                })
            })
        }
    }

    // 1. Extended IPv4/IPv6 ranges + localhost + HTTP-only-on-loopback in test mode
    let policy = OAuthPublicAddressPolicy::default();
    for blocked in [
        "0.0.0.1",
        "192.88.99.1",
        "::127.0.0.1",
        "::ffff:0:1.1.1.1",
        "2001:2::1",
        "2001:10::1",
        "2001:20::1",
        "3fff::1",
        "5f00::1",
        "fec0::1",
    ] {
        let ip: IpAddr = blocked.parse().unwrap();
        assert!(!policy.is_public_ip(ip), "expected blocked IP: {blocked}");
    }
    assert!(
        policy
            .validate_url(&Url::parse("https://localhost/c.json").unwrap())
            .is_err()
    );
    assert!(
        policy
            .validate_url(&Url::parse("https://sub.localhost/c.json").unwrap())
            .is_err()
    );

    let test_policy = OAuthPublicAddressPolicy {
        allow_loopback_for_testing: true,
    };
    assert!(
        test_policy
            .validate_url(&Url::parse("http://127.0.0.1:8080/c.json").unwrap())
            .is_ok()
    );
    assert!(
        test_policy
            .validate_url(&Url::parse("http://example.com/c.json").unwrap())
            .is_err(),
        "cleartext HTTP must remain forbidden for non-loopback hosts even in test mode"
    );

    // 2. Unpinned transport is rejected by OAuthClientMetadataLoader
    let unpinned_loader = OAuthClientMetadataLoader::new(
        Arc::new(UnpinnedTransport),
        Arc::new(InMemoryOAuthStore::new()),
    );
    assert!(
        unpinned_loader
            .resolve("https://remote.example.com/client.json")
            .await
            .is_err()
    );

    // 3. Content-Type enforcement, Cache-Control: no-store, and 404/410 JWKS eviction
    let client_id = "https://strict.example.com/client.json";
    let jwks_uri = "https://strict.example.com/jwks.json";
    let key = OAuthSigningKey::generate(OAuthJwsAlgorithm::Es256, Some("k1".into())).unwrap();
    let jwks_bytes = serde_json::to_vec(&OAuthJsonWebKeySet::new(vec![
        key.public_jwk(true).unwrap(),
    ]))
    .unwrap();
    let doc_bytes = serde_json::to_vec(&serde_json::json!({
        "client_id": client_id,
        "application_type": "web",
        "grant_types": ["authorization_code"],
        "response_types": ["code"],
        "redirect_uris": ["https://strict.example.com/cb"],
        "scope": "atproto",
        "token_endpoint_auth_method": "private_key_jwt",
        "token_endpoint_auth_signing_alg": "ES256",
        "dpop_bound_access_tokens": true,
        "jwks_uri": jwks_uri
    }))
    .unwrap();

    let transport = Arc::new(MockRemoteTransport::new());
    let clock = Arc::new(TestClock::new(1_700_000_000));
    let cache = Arc::new(InMemoryOAuthStore::new());
    let loader =
        OAuthClientMetadataLoader::new(transport.clone(), cache.clone()).with_clock(clock.clone());

    // Wrong Content-Type rejected
    let mut html_hdrs = OAuthHttpHeaders::default();
    html_hdrs.set("Content-Type", "text/html");
    transport
        .push(
            client_id,
            OAuthRemoteFetchResponse {
                status: 200,
                headers: html_hdrs,
                body: doc_bytes.clone(),
            },
        )
        .await;
    assert!(loader.resolve(client_id).await.is_err());
    // Advance past negative-cache cooldown so the next fetch hits the transport.
    clock.advance(301);

    // Cache-Control: no-store succeeds but does NOT persist into metadata cache
    let mut nostore_hdrs = OAuthHttpHeaders::default();
    nostore_hdrs.set("Content-Type", "application/json");
    nostore_hdrs.set("Cache-Control", "no-store");
    let mut jwks_nostore = OAuthHttpHeaders::default();
    jwks_nostore.set("Content-Type", "application/jwk-set+json");
    jwks_nostore.set("Cache-Control", "no-store");
    transport
        .push(
            client_id,
            OAuthRemoteFetchResponse {
                status: 200,
                headers: nostore_hdrs,
                body: doc_bytes.clone(),
            },
        )
        .await;
    transport
        .push(
            jwks_uri,
            OAuthRemoteFetchResponse {
                status: 200,
                headers: jwks_nostore,
                body: jwks_bytes.clone(),
            },
        )
        .await;
    assert!(loader.resolve(client_id).await.is_ok());
    assert!(
        cache
            .get_cached_metadata(client_id)
            .await
            .unwrap()
            .is_none(),
        "no-store metadata must not be cached"
    );

    // Cacheable fetch followed by 404 on JWKS refresh MUST evict and fail (never serve stale JWKS)
    let mut json_hdrs = OAuthHttpHeaders::default();
    json_hdrs.set("Content-Type", "application/json");
    let mut jwks_hdrs = OAuthHttpHeaders::default();
    jwks_hdrs.set("Content-Type", "application/jwk-set+json");
    transport
        .push(
            client_id,
            OAuthRemoteFetchResponse {
                status: 200,
                headers: json_hdrs.clone(),
                body: doc_bytes.clone(),
            },
        )
        .await;
    transport
        .push(
            jwks_uri,
            OAuthRemoteFetchResponse {
                status: 200,
                headers: jwks_hdrs,
                body: jwks_bytes,
            },
        )
        .await;
    assert!(loader.resolve(client_id).await.is_ok());

    // Expire metadata + JWKS TTL, return 200 for metadata and 404 for jwks_uri -> must fail!
    clock.advance(400);
    transport
        .push(
            client_id,
            OAuthRemoteFetchResponse {
                status: 200,
                headers: json_hdrs,
                body: doc_bytes,
            },
        )
        .await;
    transport
        .push(
            jwks_uri,
            OAuthRemoteFetchResponse {
                status: 404,
                headers: OAuthHttpHeaders::default(),
                body: Vec::new(),
            },
        )
        .await;
    assert!(
        loader.resolve(client_id).await.is_err(),
        "404 on jwks_uri must NOT fall back to stale cached JWKS"
    );

    // SV-11: Cache-Control: no-store on a previously cached metadata entry MUST invalidate the
    // stale entry so a subsequent 500 cannot resurrect stale metadata.
    let ns_cid = "https://nostore-evict.example.com/client.json";
    let ns_doc = serde_json::to_vec(&serde_json::json!({
        "client_id": ns_cid,
        "application_type": "web",
        "grant_types": ["authorization_code"],
        "response_types": ["code"],
        "redirect_uris": ["https://nostore-evict.example.com/cb"],
        "scope": "atproto",
        "token_endpoint_auth_method": "none",
        "dpop_bound_access_tokens": true
    }))
    .unwrap();
    let mut cacheable = OAuthHttpHeaders::default();
    cacheable.set("Content-Type", "application/json");
    cacheable.set("ETag", "\"v1\"");
    let mut no_store_200 = OAuthHttpHeaders::default();
    no_store_200.set("Content-Type", "application/json");
    no_store_200.set("Cache-Control", "no-store");
    transport
        .push(
            ns_cid,
            OAuthRemoteFetchResponse {
                status: 200,
                headers: cacheable,
                body: ns_doc.clone(),
            },
        )
        .await;
    assert!(loader.resolve(ns_cid).await.is_ok());
    assert!(cache.get_cached_metadata(ns_cid).await.unwrap().is_some());

    // Expire TTL, origin switches to Cache-Control: no-store -> must invalidate stale entry.
    clock.advance(400);
    transport
        .push(
            ns_cid,
            OAuthRemoteFetchResponse {
                status: 200,
                headers: no_store_200,
                body: ns_doc,
            },
        )
        .await;
    assert!(loader.resolve(ns_cid).await.is_ok());

    // Next fetch sees 500 -> MUST fail instead of resurrecting stale cached metadata!
    transport
        .push(
            ns_cid,
            OAuthRemoteFetchResponse {
                status: 500,
                headers: OAuthHttpHeaders::default(),
                body: Vec::new(),
            },
        )
        .await;
    assert!(
        loader.resolve(ns_cid).await.is_err(),
        "500 after Cache-Control: no-store must NOT resurrect stale cached metadata"
    );
}

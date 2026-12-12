#![cfg(all(not(target_arch = "wasm32"), feature = "native"))]

mod common;

use std::collections::BTreeMap;
use std::sync::Arc;
use std::sync::atomic::{AtomicUsize, Ordering};
use std::time::Duration;

use async_lock::Mutex;
use bytes::Bytes;
use futures_util::StreamExt;
use http::{Request, Response, StatusCode, header::LOCATION};
use petrel::net::{HttpTransport, SendOptions, SharedTransport, TransportError};
use petrel::rt::BoxFuture;
use petrel_core::Cid;
use petrel_firehose::repo_seam::CANONICAL_EMPTY_MST_CID;
use petrel_firehose::{
    CanonicalHostResolver, FirehoseBackoffConfiguration, FirehoseFrameEncoder, FirehoseStreamError,
    FirehoseSubscription, FirehoseSubscriptionConfiguration, FirehoseSubscriptionError,
    HttpRepositoryResyncFetcher, PublicFirehoseCommitMaterial, PublicFirehoseRepoAction,
    PublicFirehoseSyncMaterial, RelayCommitEvent, RelayRepoAction, RelayRepoOp, RelaySyncEvent,
    RepositoryResynchronizer, ResyncError, ResyncOutcome,
};
use url::Url;

#[cfg(not(target_arch = "wasm32"))]
use tokio::test as async_test;
#[cfg(target_arch = "wasm32")]
use wasm_bindgen_test::wasm_bindgen_test as async_test;

use common::{
    BuiltCommit, ScriptedSession, ScriptedWebSocketFactory, TestKeyResolver, TestRepoState,
    TestSigningKey, encode_car,
};

const TEST_DID: &str = "did:plc:ewvi7nxzyoun6zhxrhs64oiz";
const TEST_TIME: &str = "2026-08-08T12:00:00.000Z";

fn relay_commit(seq: i64, did: &str, built: &BuiltCommit) -> RelayCommitEvent {
    let empty_cid: Cid = CANONICAL_EMPTY_MST_CID.parse().unwrap();
    RelayCommitEvent {
        seq,
        repo: did.to_owned(),
        commit_cid: built.commit_cid.clone(),
        rev: built.rev.clone(),
        since: built.since.clone(),
        blocks: built.full_car.clone(),
        ops: built
            .ops
            .iter()
            .map(|op| RelayRepoOp {
                action: match op.action {
                    PublicFirehoseRepoAction::Create => RelayRepoAction::Create,
                    PublicFirehoseRepoAction::Update => RelayRepoAction::Update,
                    PublicFirehoseRepoAction::Delete => RelayRepoAction::Delete,
                },
                path: op.path.clone(),
                cid: op.cid.as_deref().map(|s| s.parse().unwrap()),
                prev: op.prev.as_deref().map(|s| s.parse().unwrap()),
            })
            .collect(),
        prev_data_cid: Some(built.prev_data_cid.clone().unwrap_or(empty_cid)),
        time: TEST_TIME.to_owned(),
    }
}

fn relay_sync(seq: i64, did: &str, built: &BuiltCommit) -> RelaySyncEvent {
    let commit_bytes = built.all_blocks.get(&built.commit_cid).unwrap().clone();
    let sync_car = encode_car(
        std::slice::from_ref(&built.commit_cid),
        &[(built.commit_cid.clone(), commit_bytes)],
    );
    RelaySyncEvent {
        seq,
        did: did.to_owned(),
        blocks: sync_car,
        rev: built.rev.clone(),
        time: TEST_TIME.to_owned(),
    }
}

fn commit_frame(seq: i64, did: &str, built: &BuiltCommit) -> Vec<u8> {
    let empty_cid = CANONICAL_EMPTY_MST_CID.to_owned();
    FirehoseFrameEncoder::commit_frame(
        seq,
        &PublicFirehoseCommitMaterial {
            did: did.to_owned(),
            rev: built.rev.clone(),
            since: built.since.clone(),
            commit_cid: built.commit_cid.to_string(),
            ops: built.ops.clone(),
            prev_data_cid: Some(
                built
                    .prev_data_cid
                    .as_ref()
                    .map_or(empty_cid, ToString::to_string),
            ),
            time: TEST_TIME.to_owned(),
        },
        &built.full_car,
    )
    .unwrap()
}

fn sync_frame(seq: i64, did: &str, built: &BuiltCommit) -> Vec<u8> {
    let sync = relay_sync(seq, did, built);
    FirehoseFrameEncoder::sync_frame(
        seq,
        &PublicFirehoseSyncMaterial {
            did: sync.did,
            rev: sync.rev,
            commit_cid: built.commit_cid.to_string(),
            time: sync.time,
        },
        &sync.blocks,
    )
    .unwrap()
}

#[derive(Debug, Clone)]
enum FakeRoute {
    Ok(Vec<u8>),
    Redirect {
        status: StatusCode,
        location: String,
    },
    Status(StatusCode),
}

/// Fake single-hop HTTP transport for testing direct upstream preference, redirects, SSRF,
/// and gated/concurrent fetches without touching the real network.
struct FakeHttpTransport {
    routes: Mutex<BTreeMap<String, FakeRoute>>,
    requests: Mutex<Vec<String>>,
    gate_started: Option<Arc<tokio::sync::Notify>>,
    gate_release: Option<Arc<tokio::sync::Notify>>,
}

impl FakeHttpTransport {
    fn new(routes: BTreeMap<String, FakeRoute>) -> Self {
        Self {
            routes: Mutex::new(routes),
            requests: Mutex::new(Vec::new()),
            gate_started: None,
            gate_release: None,
        }
    }

    fn with_gate(
        routes: BTreeMap<String, FakeRoute>,
        gate_started: Arc<tokio::sync::Notify>,
        gate_release: Arc<tokio::sync::Notify>,
    ) -> Self {
        Self {
            routes: Mutex::new(routes),
            requests: Mutex::new(Vec::new()),
            gate_started: Some(gate_started),
            gate_release: Some(gate_release),
        }
    }

    async fn recorded_requests(&self) -> Vec<String> {
        self.requests.lock().await.clone()
    }
}

impl HttpTransport for FakeHttpTransport {
    async fn send(
        &self,
        request: Request<Bytes>,
        _options: &SendOptions,
    ) -> Result<Response<Bytes>, TransportError> {
        let uri = request.uri().to_string();
        self.requests.lock().await.push(uri.clone());

        if let (Some(started), Some(release)) = (&self.gate_started, &self.gate_release) {
            started.notify_one();
            release.notified().await;
        }

        let route = self.routes.lock().await.get(&uri).cloned();
        match route {
            Some(FakeRoute::Ok(body)) => Ok(Response::builder()
                .status(StatusCode::OK)
                .body(Bytes::from(body))
                .unwrap()),
            Some(FakeRoute::Redirect { status, location }) => Ok(Response::builder()
                .status(status)
                .header(LOCATION, location)
                .body(Bytes::new())
                .unwrap()),
            Some(FakeRoute::Status(status)) => Ok(Response::builder()
                .status(status)
                .body(Bytes::new())
                .unwrap()),
            None => Ok(Response::builder()
                .status(StatusCode::NOT_FOUND)
                .body(Bytes::new())
                .unwrap()),
        }
    }
}

#[derive(Debug)]
struct StaticCanonicalHostResolver {
    host: Url,
    calls: AtomicUsize,
}

impl StaticCanonicalHostResolver {
    fn new(host: &str) -> Self {
        Self {
            host: Url::parse(host).unwrap(),
            calls: AtomicUsize::new(0),
        }
    }
}

impl CanonicalHostResolver for StaticCanonicalHostResolver {
    fn resolve_canonical_host<'a>(
        &'a self,
        _did: &'a str,
    ) -> BoxFuture<'a, Result<Option<Url>, ResyncError>> {
        Box::pin(async move {
            self.calls.fetch_add(1, Ordering::SeqCst);
            Ok(Some(self.host.clone()))
        })
    }
}

fn get_repo_key(origin: &str, did: &str) -> String {
    HttpRepositoryResyncFetcher::get_repo_url(&Url::parse(origin).unwrap(), did)
        .unwrap()
        .to_string()
}

#[async_test]
async fn prev_data_mismatch_triggers_fetch_prefers_upstream_and_rebuilds_map() {
    let key = TestSigningKey::p256_deterministic(11);
    let keys = Arc::new(TestKeyResolver::new());
    keys.insert(TEST_DID, key.public_key()).await;

    let mut repo = TestRepoState::new(TEST_DID, key);
    let c1 = repo.commit(&[("app.bsky.feed.post/a", Some(("hello", vec![])))]);
    let c2 = repo.commit(&[("app.bsky.feed.post/b", Some(("missed", vec![])))]);
    let c3 = repo.commit(&[("app.bsky.feed.post/c", Some(("after gap", vec![])))]);

    let upstream_url = get_repo_key("https://relay.example", TEST_DID);
    let mut routes = BTreeMap::new();
    // Upstream serves the repository at c3 (already includes missed c2 and c3).
    routes.insert(upstream_url.clone(), FakeRoute::Ok(c3.full_car.clone()));
    let transport = Arc::new(FakeHttpTransport::new(routes));
    let canonical = Arc::new(StaticCanonicalHostResolver::new("https://pds.example"));

    let fetcher = Arc::new(
        HttpRepositoryResyncFetcher::new(transport.clone() as SharedTransport)
            .with_canonical_host_resolver(canonical.clone()),
    );
    let resync = RepositoryResynchronizer::new(fetcher, keys).with_upstream(
        Url::parse("wss://relay.example/xrpc/com.atproto.sync.subscribeRepos").unwrap(),
    );

    // Apply c1 cleanly in-sync.
    let o1 = resync
        .handle_commit(&relay_commit(1, TEST_DID, &c1))
        .await
        .unwrap();
    assert!(matches!(o1, ResyncOutcome::Applied(ref r) if r.rev == c1.rev && r.records.len() == 1));
    assert_eq!(transport.recorded_requests().await, Vec::<String>::new());

    // Skip c2 and deliver c3: prevData != c1.data_cid -> triggers fetch from direct upstream.
    let o3 = resync
        .handle_commit(&relay_commit(3, TEST_DID, &c3))
        .await
        .unwrap();
    match o3 {
        ResyncOutcome::Resynchronized {
            repository,
            replayed_commits,
        } => {
            assert_eq!(repository.rev, c3.rev);
            assert_eq!(repository.data_cid, c3.data_cid);
            assert_eq!(replayed_commits, 0);
            assert_eq!(repository.records.len(), 3);
            assert!(repository.records.contains_key("app.bsky.feed.post/a"));
            assert!(repository.records.contains_key("app.bsky.feed.post/b"));
            assert!(repository.records.contains_key("app.bsky.feed.post/c"));
        }
        other => panic!("expected Resynchronized, got {other:?}"),
    }

    // Direct upstream was preferred; canonical host resolver was never called.
    assert_eq!(transport.recorded_requests().await, vec![upstream_url]);
    assert_eq!(canonical.calls.load(Ordering::SeqCst), 0);

    // Silence unused warning for c2.
    assert_ne!(c2.rev, c3.rev);
}

#[async_test]
async fn commits_during_inflight_fetch_are_buffered_and_replayed_in_order() {
    let key = TestSigningKey::p256_deterministic(22);
    let keys = Arc::new(TestKeyResolver::new());
    keys.insert(TEST_DID, key.public_key()).await;

    let mut repo = TestRepoState::new(TEST_DID, key);
    let c1 = repo.commit(&[("app.bsky.feed.post/1", Some(("one", vec![])))]);
    let c2 = repo.commit(&[("app.bsky.feed.post/2", Some(("two", vec![])))]);
    let c3 = repo.commit(&[("app.bsky.feed.post/3", Some(("three", vec![])))]);
    let c4 = repo.commit(&[
        ("app.bsky.feed.post/2", Some(("two edited", vec![]))),
        ("app.bsky.feed.post/1", None),
    ]);
    let c5 = repo.commit(&[("app.bsky.feed.post/4", Some(("four", vec![])))]);

    let upstream_url = get_repo_key("https://relay.example", TEST_DID);
    let mut routes = BTreeMap::new();
    // Upstream serves snapshot at c3; c4 and c5 arrive while fetch is in flight!
    routes.insert(upstream_url, FakeRoute::Ok(c3.full_car.clone()));

    let started = Arc::new(tokio::sync::Notify::new());
    let release = Arc::new(tokio::sync::Notify::new());
    let transport = Arc::new(FakeHttpTransport::with_gate(
        routes,
        started.clone(),
        release.clone(),
    ));
    let fetcher = Arc::new(HttpRepositoryResyncFetcher::new(
        transport.clone() as SharedTransport
    ));
    let resync = Arc::new(
        RepositoryResynchronizer::new(fetcher, keys)
            .with_upstream(Url::parse("https://relay.example").unwrap()),
    );

    // Seed at c1.
    resync
        .handle_commit(&relay_commit(1, TEST_DID, &c1))
        .await
        .unwrap();

    // Deliver c3 (skipped c2 -> prevData mismatch) on a background task; it suspends on the fetch gate.
    let resync_bg = Arc::clone(&resync);
    let c3_ev = relay_commit(3, TEST_DID, &c3);
    let fetch_task = tokio::spawn(async move { resync_bg.handle_commit(&c3_ev).await });

    // Wait until the getRepo request is actually in flight.
    started.notified().await;

    // While fetch is in flight, c4 and c5 arrive and must be buffered immediately.
    let b4 = resync
        .handle_commit(&relay_commit(4, TEST_DID, &c4))
        .await
        .unwrap();
    let b5 = resync
        .handle_commit(&relay_commit(5, TEST_DID, &c5))
        .await
        .unwrap();
    assert_eq!(b4, ResyncOutcome::Buffered);
    assert_eq!(b5, ResyncOutcome::Buffered);

    // Release the upstream fetch; c3 is skipped (covered by snapshot), c4 and c5 replay in order.
    release.notify_one();
    let final_outcome = fetch_task.await.unwrap().unwrap();
    match final_outcome {
        ResyncOutcome::Resynchronized {
            repository,
            replayed_commits,
        } => {
            assert_eq!(replayed_commits, 2);
            assert_eq!(repository.rev, c5.rev);
            assert_eq!(repository.data_cid, c5.data_cid);
            assert_eq!(repository.records.len(), 3);
            assert!(!repository.records.contains_key("app.bsky.feed.post/1"));
            assert_eq!(
                repository.records.get("app.bsky.feed.post/2"),
                c4.ops
                    .iter()
                    .find(|o| o.path == "app.bsky.feed.post/2")
                    .and_then(|o| o.cid.as_deref())
                    .map(|s| s.parse::<Cid>().unwrap())
                    .as_ref()
            );
            assert!(repository.records.contains_key("app.bsky.feed.post/3"));
            assert!(repository.records.contains_key("app.bsky.feed.post/4"));
        }
        other => panic!("expected Resynchronized, got {other:?}"),
    }

    assert_ne!(c2.rev, c3.rev);
}

#[async_test]
async fn follows_valid_redirect_and_refuses_redirects_to_private_or_loopback_addresses() {
    let key = TestSigningKey::p256_deterministic(33);
    let keys = Arc::new(TestKeyResolver::new());
    keys.insert(TEST_DID, key.public_key()).await;

    let mut repo = TestRepoState::new(TEST_DID, key);
    let c1 = repo.commit(&[("app.bsky.feed.post/1", Some(("one", vec![])))]);
    let c2 = repo.commit(&[("app.bsky.feed.post/2", Some(("two", vec![])))]);
    let c3 = repo.commit(&[("app.bsky.feed.post/3", Some(("three", vec![])))]);

    // 1. Valid HTTPS redirect to another public host succeeds.
    let upstream_url = get_repo_key("https://relay.example", TEST_DID);
    let cdn_url = get_repo_key("https://cdn.example", TEST_DID);
    let mut routes = BTreeMap::new();
    routes.insert(
        upstream_url.clone(),
        FakeRoute::Redirect {
            status: StatusCode::TEMPORARY_REDIRECT,
            location: cdn_url.clone(),
        },
    );
    routes.insert(cdn_url.clone(), FakeRoute::Ok(c3.full_car.clone()));

    let transport = Arc::new(FakeHttpTransport::new(routes));
    let fetcher = Arc::new(HttpRepositoryResyncFetcher::new(
        transport.clone() as SharedTransport
    ));
    let resync = RepositoryResynchronizer::new(fetcher, keys.clone())
        .with_upstream(Url::parse("https://relay.example").unwrap());
    resync
        .handle_commit(&relay_commit(1, TEST_DID, &c1))
        .await
        .unwrap();
    let ok = resync
        .handle_commit(&relay_commit(3, TEST_DID, &c3))
        .await
        .unwrap();
    assert!(matches!(ok, ResyncOutcome::Resynchronized { .. }));
    assert_eq!(
        transport.recorded_requests().await,
        vec![upstream_url.clone(), cdn_url]
    );

    // 2. Redirects to private, link-local, loopback, or cleartext hosts are all refused
    //    and never sent to the transport or fallen back to canonical host.
    let bad_targets = [
        "https://10.0.0.1/xrpc/com.atproto.sync.getRepo?did=did:plc:x",
        "https://192.168.1.10/xrpc/com.atproto.sync.getRepo?did=did:plc:x",
        "https://169.254.169.254/latest/meta-data/",
        "https://127.0.0.1/xrpc/com.atproto.sync.getRepo?did=did:plc:x",
        "http://127.0.0.1:8080/xrpc/com.atproto.sync.getRepo?did=did:plc:x",
        "https://[::1]/xrpc/com.atproto.sync.getRepo?did=did:plc:x",
        "https://[fe80::1]/xrpc/com.atproto.sync.getRepo?did=did:plc:x",
        "http://cdn.example/xrpc/com.atproto.sync.getRepo?did=did:plc:x",
    ];

    for bad_location in bad_targets {
        let mut bad_routes = BTreeMap::new();
        bad_routes.insert(
            upstream_url.clone(),
            FakeRoute::Redirect {
                status: StatusCode::FOUND,
                location: bad_location.to_owned(),
            },
        );
        let bad_transport = Arc::new(FakeHttpTransport::new(bad_routes));
        let canonical = Arc::new(StaticCanonicalHostResolver::new("https://pds.example"));
        // Even with allow_loopback = true, remote -> loopback and remote -> private MUST fail!
        let mut opts = SendOptions::new();
        opts.allow_loopback = true;
        let bad_fetcher = Arc::new(
            HttpRepositoryResyncFetcher::new(bad_transport.clone() as SharedTransport)
                .with_send_options(opts)
                .with_canonical_host_resolver(canonical.clone()),
        );
        let bad_resync = RepositoryResynchronizer::new(bad_fetcher, keys.clone())
            .with_upstream(Url::parse("https://relay.example").unwrap());
        bad_resync
            .handle_commit(&relay_commit(1, TEST_DID, &c1))
            .await
            .unwrap();

        let err = bad_resync
            .handle_commit(&relay_commit(3, TEST_DID, &c3))
            .await
            .expect_err(&format!("redirect to {bad_location} must be refused"));
        assert!(
            matches!(err, ResyncError::SecurityViolation(_)),
            "expected SecurityViolation for {bad_location}, got {err:?}"
        );
        // Only the initial upstream request was sent; the private target was never contacted,
        // and the canonical host fallback was not invoked.
        assert_eq!(
            bad_transport.recorded_requests().await,
            vec![upstream_url.clone()]
        );
        assert_eq!(canonical.calls.load(Ordering::SeqCst), 0);
    }

    assert_ne!(c2.rev, c3.rev);
}

#[async_test]
async fn rollback_sync_is_ignored_and_newer_sync_triggers_resync() {
    let key = TestSigningKey::p256_deterministic(44);
    let keys = Arc::new(TestKeyResolver::new());
    keys.insert(TEST_DID, key.public_key()).await;

    let mut repo = TestRepoState::new(TEST_DID, key);
    let c1 = repo.commit(&[("app.bsky.feed.post/1", Some(("one", vec![])))]);
    let c2 = repo.commit(&[("app.bsky.feed.post/2", Some(("two", vec![])))]);
    let c3 = repo.commit(&[("app.bsky.feed.post/3", Some(("three", vec![])))]);

    let upstream_url = get_repo_key("https://relay.example", TEST_DID);
    let mut routes = BTreeMap::new();
    routes.insert(upstream_url.clone(), FakeRoute::Ok(c3.full_car.clone()));
    let transport = Arc::new(FakeHttpTransport::new(routes));
    let fetcher = Arc::new(HttpRepositoryResyncFetcher::new(
        transport.clone() as SharedTransport
    ));
    let resync = RepositoryResynchronizer::new(fetcher, keys)
        .with_upstream(Url::parse("https://relay.example").unwrap());

    // Advance tracked state to c2.
    resync
        .handle_commit(&relay_commit(1, TEST_DID, &c1))
        .await
        .unwrap();
    resync
        .handle_commit(&relay_commit(2, TEST_DID, &c2))
        .await
        .unwrap();

    // Rollback #sync (rev < tracked.rev) and equal-rev #sync (rev == tracked.rev) are ignored.
    let older = resync
        .handle_sync(&relay_sync(3, TEST_DID, &c1))
        .await
        .unwrap();
    let equal = resync
        .handle_sync(&relay_sync(4, TEST_DID, &c2))
        .await
        .unwrap();
    assert_eq!(older, ResyncOutcome::Ignored);
    assert_eq!(equal, ResyncOutcome::Ignored);
    assert_eq!(transport.recorded_requests().await, Vec::<String>::new());
    assert_eq!(resync.repository(TEST_DID).await.unwrap().rev, c2.rev);

    // Newer #sync (rev > tracked.rev) triggers full repo fetch and rebuilds path -> CID map.
    let newer = resync
        .handle_sync(&relay_sync(5, TEST_DID, &c3))
        .await
        .unwrap();
    assert!(matches!(
        newer,
        ResyncOutcome::Resynchronized { ref repository, replayed_commits: 0 }
            if repository.rev == c3.rev && repository.records.len() == 3
    ));
    assert_eq!(transport.recorded_requests().await, vec![upstream_url]);
}

#[async_test]
async fn forged_commit_is_rejected_before_triggering_fetch() {
    let key = TestSigningKey::p256_deterministic(55);
    let wrong_key = TestSigningKey::p256_deterministic(56);
    let keys = Arc::new(TestKeyResolver::new());
    keys.insert(TEST_DID, key.public_key()).await;

    let mut repo = TestRepoState::new(TEST_DID, key);
    let c1 = repo.commit(&[("app.bsky.feed.post/1", Some(("one", vec![])))]);

    let mut forged_repo = TestRepoState::new(TEST_DID, wrong_key);
    let _ = forged_repo.commit(&[("app.bsky.feed.post/a", Some(("a", vec![])))]);
    let forged = forged_repo.commit(&[("app.bsky.feed.post/b", Some(("forged", vec![])))]);

    let transport = Arc::new(FakeHttpTransport::new(BTreeMap::new()));
    let fetcher = Arc::new(HttpRepositoryResyncFetcher::new(
        transport.clone() as SharedTransport
    ));
    let resync = RepositoryResynchronizer::new(fetcher, keys)
        .with_upstream(Url::parse("https://relay.example").unwrap());

    resync
        .handle_commit(&relay_commit(1, TEST_DID, &c1))
        .await
        .unwrap();
    let err = resync
        .handle_commit(&relay_commit(2, TEST_DID, &forged))
        .await
        .unwrap_err();
    assert!(matches!(err, ResyncError::VerificationFailed(_)));
    assert_eq!(transport.recorded_requests().await, Vec::<String>::new());
}

#[async_test]
async fn firehose_subscription_opt_in_resync_stream_integration() {
    let key = TestSigningKey::p256_deterministic(66);
    let keys = Arc::new(TestKeyResolver::new());
    keys.insert(TEST_DID, key.public_key()).await;

    let mut repo = TestRepoState::new(TEST_DID, key);
    let c1 = repo.commit(&[("app.bsky.feed.post/1", Some(("one", vec![])))]);
    let _c2 = repo.commit(&[("app.bsky.feed.post/2", Some(("two", vec![])))]);
    let c3 = repo.commit(&[("app.bsky.feed.post/3", Some(("three", vec![])))]);

    let upstream_url = get_repo_key("https://relay.example", TEST_DID);
    let mut routes = BTreeMap::new();
    routes.insert(upstream_url.clone(), FakeRoute::Ok(c3.full_car.clone()));
    let transport = Arc::new(FakeHttpTransport::new(routes));
    let fetcher = Arc::new(HttpRepositoryResyncFetcher::new(
        transport.clone() as SharedTransport
    ));
    // Note: no explicit upstream set on resync; events_with_resync derives https://relay.example
    // from wss://relay.example/xrpc/com.atproto.sync.subscribeRepos.
    let resync = Arc::new(RepositoryResynchronizer::new(fetcher, keys));

    let session = Arc::new(ScriptedSession::from_actions(vec![
        Ok(commit_frame(1, TEST_DID, &c1)),
        Ok(commit_frame(3, TEST_DID, &c3)), // prevData mismatch -> triggers resync
        Ok(sync_frame(4, TEST_DID, &c1)),   // rollback #sync -> ignored
        Ok(FirehoseFrameEncoder::error_frame("FutureCursor", Some("done")).unwrap()),
    ]));
    let factory = Arc::new(ScriptedWebSocketFactory::new(vec![Ok(session)]));
    let mut cfg = FirehoseSubscriptionConfiguration::new(
        Url::parse("wss://relay.example/xrpc/com.atproto.sync.subscribeRepos").unwrap(),
    );
    cfg.session_factory = factory;
    cfg.backoff = FirehoseBackoffConfiguration {
        initial_delay: Duration::from_millis(1),
        max_delay: Duration::from_millis(5),
        multiplier: 2.0,
        jitter: 0.0,
    };

    let sub = FirehoseSubscription::new(cfg);
    let mut stream = sub.events_with_resync(Arc::clone(&resync));

    let e1 = stream.next().await.unwrap().unwrap();
    assert!(matches!(e1.resync, Some(ResyncOutcome::Applied(_))));

    // SequenceGap 2..3 is surfaced with resync: None.
    let gap = stream.next().await.unwrap().unwrap();
    assert!(gap.resync.is_none());

    let e3 = stream.next().await.unwrap().unwrap();
    assert!(matches!(
        e3.resync,
        Some(ResyncOutcome::Resynchronized { ref repository, .. }) if repository.records.len() == 3
    ));

    let e4 = stream.next().await.unwrap().unwrap();
    assert_eq!(e4.resync, Some(ResyncOutcome::Ignored));

    assert_eq!(transport.recorded_requests().await, vec![upstream_url]);
}

#[async_test]
async fn upstream_failure_falls_back_to_canonical_host_and_stream_maps_failure_to_resync_required()
{
    let key = TestSigningKey::p256_deterministic(77);
    let keys = Arc::new(TestKeyResolver::new());
    keys.insert(TEST_DID, key.public_key()).await;

    let mut repo = TestRepoState::new(TEST_DID, key);
    let c1 = repo.commit(&[("app.bsky.feed.post/1", Some(("one", vec![])))]);
    let _c2 = repo.commit(&[("app.bsky.feed.post/2", Some(("two", vec![])))]);
    let c3 = repo.commit(&[("app.bsky.feed.post/3", Some(("three", vec![])))]);

    let upstream_url = get_repo_key("https://relay.example", TEST_DID);
    let pds_url = get_repo_key("https://pds.example", TEST_DID);
    let mut routes = BTreeMap::new();
    routes.insert(
        upstream_url.clone(),
        FakeRoute::Status(StatusCode::SERVICE_UNAVAILABLE),
    );
    routes.insert(pds_url.clone(), FakeRoute::Ok(c3.full_car.clone()));

    let transport = Arc::new(FakeHttpTransport::new(routes));
    let canonical = Arc::new(StaticCanonicalHostResolver::new("https://pds.example"));
    let fetcher = Arc::new(
        HttpRepositoryResyncFetcher::new(transport.clone() as SharedTransport)
            .with_canonical_host_resolver(canonical),
    );
    let resync = RepositoryResynchronizer::new(fetcher, keys.clone())
        .with_upstream(Url::parse("https://relay.example").unwrap());

    resync
        .handle_commit(&relay_commit(1, TEST_DID, &c1))
        .await
        .unwrap();
    let res = resync
        .handle_commit(&relay_commit(3, TEST_DID, &c3))
        .await
        .unwrap();
    assert!(matches!(res, ResyncOutcome::Resynchronized { .. }));
    assert_eq!(
        transport.recorded_requests().await,
        vec![upstream_url, pds_url]
    );

    // When both upstream and fallback fail on a stream, FirehoseSubscriptionError::ResynchronizationRequired is surfaced.
    let failing_transport = Arc::new(FakeHttpTransport::new(BTreeMap::new()));
    let failing_fetcher = Arc::new(HttpRepositoryResyncFetcher::new(
        failing_transport as SharedTransport,
    ));
    let failing_resync = Arc::new(RepositoryResynchronizer::new(failing_fetcher, keys));

    let session = Arc::new(ScriptedSession::from_actions(vec![
        Ok(commit_frame(1, TEST_DID, &c1)),
        Ok(commit_frame(3, TEST_DID, &c3)),
    ]));
    let factory = Arc::new(ScriptedWebSocketFactory::new(vec![Ok(session)]));
    let mut cfg = FirehoseSubscriptionConfiguration::new(
        Url::parse("wss://relay.example/xrpc/com.atproto.sync.subscribeRepos").unwrap(),
    );
    cfg.session_factory = factory;

    let sub = FirehoseSubscription::new(cfg);
    let mut stream = sub.events_with_resync(failing_resync);
    let _ = stream.next().await.unwrap().unwrap(); // c1
    let _ = stream.next().await.unwrap().unwrap(); // gap
    let err = stream.next().await.unwrap().unwrap_err();
    assert!(matches!(
        err,
        FirehoseStreamError::Subscription(FirehoseSubscriptionError::ResynchronizationRequired)
    ));
}

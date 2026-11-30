#![cfg_attr(target_arch = "wasm32", allow(clippy::arc_with_non_send_sync))]

use std::sync::Arc;

use bytes::Bytes;
use http::{Method, Request};
use petrel::net::{RequestKey, ServerSentEvent, ServerSentEventParser, SseError};

#[cfg(not(target_arch = "wasm32"))]
use std::{
    future::ready,
    sync::atomic::{AtomicUsize, Ordering},
};

#[cfg(not(target_arch = "wasm32"))]
use http::{HeaderMap, Response, StatusCode};
#[cfg(not(target_arch = "wasm32"))]
use petrel::{
    media::ImageMetadataStripper,
    net::{
        HttpTransport, RequestDeduplicator, SendOptions, TransportError,
        sse::{events_via_transport, fetch_events},
    },
    xrpc::{CallOptions, XrpcClient, XrpcLabeler},
};
#[cfg(not(target_arch = "wasm32"))]
use url::Url;

#[cfg(not(target_arch = "wasm32"))]
struct MockTransport<F>(F);

#[cfg(not(target_arch = "wasm32"))]
impl<F> HttpTransport for MockTransport<F>
where
    F: Fn(&Request<Bytes>, &SendOptions) -> Result<Response<Bytes>, TransportError>
        + petrel::rt::MaybeSend
        + petrel::rt::MaybeSync,
{
    fn send(
        &self,
        request: Request<Bytes>,
        options: &SendOptions,
    ) -> impl std::future::Future<Output = Result<Response<Bytes>, TransportError>> + petrel::rt::MaybeSend
    {
        ready((self.0)(&request, options))
    }
}

fn get_request(headers: &[(&str, &str)]) -> Request<Bytes> {
    let mut builder = Request::builder()
        .method(Method::GET)
        .uri("https://pds.example.com/xrpc/app.bsky.feed.getTimeline");
    for &(name, value) in headers {
        builder = builder.header(name, value);
    }
    builder.body(Bytes::new()).unwrap()
}

#[cfg_attr(not(target_arch = "wasm32"), test)]
#[cfg_attr(target_arch = "wasm32", wasm_bindgen_test::wasm_bindgen_test)]
fn request_key_partitioning_matches_swift_parity() {
    let key = |headers: &[(&str, &str)], ignored: &[&str]| {
        RequestKey::from_request(&get_request(headers), Some("did:plc:user"), ignored)
    };

    let base = key(
        &[("atproto-proxy", "did:web:api.bsky.app#bsky_appview")],
        &[],
    );
    assert!(base.is_some());
    assert_ne!(
        base,
        key(
            &[("atproto-proxy", "did:web:other.example.com#bsky_appview")],
            &[]
        )
    );
    assert_ne!(base, key(&[], &[]));
    assert_ne!(
        key(&[("atproto-accept-labelers", "did:plc:a")], &[]),
        key(&[("atproto-accept-labelers", "did:plc:b")], &[])
    );
    assert_ne!(
        key(&[("X-Widget-Variant", "a")], &[]),
        key(&[("X-Widget-Variant", "b")], &[])
    );

    // Authorization, DPoP, and ignored x-request-id do not split keys.
    let first = key(
        &[
            ("atproto-proxy", "did:web:api.bsky.app#bsky_appview"),
            ("Authorization", "DPoP token-1"),
            ("DPoP", "proof-1"),
            ("X-Request-Id", "11111111-1111-1111-1111-111111111111"),
        ],
        &["x-request-id"],
    );
    let second = key(
        &[
            ("atproto-proxy", "did:web:api.bsky.app#bsky_appview"),
            ("Authorization", "DPoP token-1"),
            ("DPoP", "proof-2"),
            ("X-Request-Id", "22222222-2222-2222-2222-222222222222"),
        ],
        &["X-REQUEST-ID"],
    );
    assert_eq!(first, second);

    // Unconfigured X-Request-Id splits keys.
    assert_ne!(
        key(&[("X-Request-Id", "a")], &[]),
        key(&[("X-Request-Id", "b")], &[])
    );

    // Header names are matched case-insensitively.
    assert_eq!(
        key(&[("Atproto-Proxy", "did:web:x#y")], &[]),
        key(&[("atproto-proxy", "did:web:x#y")], &[])
    );

    // Non-GET/HEAD requests do not deduplicate.
    let post = Request::builder()
        .method(Method::POST)
        .uri("https://pds.example.com/xrpc/app.bsky.feed.post")
        .body(Bytes::new())
        .unwrap();
    assert!(RequestKey::from_request(&post, Some("did:plc:user"), &[]).is_none());
}

#[cfg_attr(not(target_arch = "wasm32"), test)]
#[cfg_attr(target_arch = "wasm32", wasm_bindgen_test::wasm_bindgen_test)]
fn request_key_redacts_debug_and_isolates_auth_states() {
    let secret_token = "Bearer super-secret-oauth-token-123";
    let secret_cookie = "sid=top-secret-cookie";
    let authed_req = get_request(&[
        ("Authorization", secret_token),
        ("Cookie", secret_cookie),
        ("atproto-proxy", "did:web:api.bsky.app#bsky_appview"),
    ]);
    let authed_key = RequestKey::from_request(&authed_req, None, &[]).unwrap();

    // Debug output must redact `auth_identity` and header values, and never retain raw token.
    let debug_str = format!("{authed_key:?}");
    assert!(!debug_str.contains(secret_token));
    assert!(!debug_str.contains("super-secret-oauth-token-123"));
    assert!(!debug_str.contains(secret_cookie));
    assert_ne!(authed_key.auth_identity.as_deref(), Some(secret_token));

    // Different `Authorization` tokens (when `auth_identity` is None) must not collide.
    let other_token_req = get_request(&[
        ("Authorization", "Bearer different-token-456"),
        ("Cookie", secret_cookie),
        ("atproto-proxy", "did:web:api.bsky.app#bsky_appview"),
    ]);
    let other_token_key = RequestKey::from_request(&other_token_req, None, &[]).unwrap();
    assert_ne!(authed_key, other_token_key);

    // Pre-auth (no Authorization) vs authenticated (with Authorization) never coalesce even if
    // the same DID is supplied, and different accounts never coalesce.
    let pre_auth_req = get_request(&[("atproto-proxy", "did:web:api.bsky.app#bsky_appview")]);
    let with_auth_req = get_request(&[
        ("Authorization", secret_token),
        ("atproto-proxy", "did:web:api.bsky.app#bsky_appview"),
    ]);
    let alice_pre = RequestKey::from_request(&pre_auth_req, Some("did:plc:alice"), &[]).unwrap();
    let alice_authed =
        RequestKey::from_request(&with_auth_req, Some("did:plc:alice"), &[]).unwrap();
    let bob_authed = RequestKey::from_request(&with_auth_req, Some("did:plc:bob"), &[]).unwrap();
    let anon = RequestKey::from_request(&pre_auth_req, None, &[]).unwrap();
    assert_ne!(alice_pre, alice_authed);
    assert_ne!(alice_authed, bob_authed);
    assert_ne!(alice_pre, anon);

    // NI-05: Same explicit `auth_identity` with distinct `Authorization` tokens never coalesce.
    let alice_scope_b_req = get_request(&[
        ("Authorization", "Bearer different-token-456"),
        ("atproto-proxy", "did:web:api.bsky.app#bsky_appview"),
    ]);
    let alice_scope_b =
        RequestKey::from_request(&alice_scope_b_req, Some("did:plc:alice"), &[]).unwrap();
    assert_ne!(alice_authed, alice_scope_b);

    // NI-05: Caller-supplied `auth_identity` starting with `auth-sha256:` cannot collide with
    // unlabelled authenticated requests.
    let forged_identity = RequestKey::from_request(
        &pre_auth_req,
        Some("auth-sha256:0000000000000000000000000000000000000000000000000000000000000000"),
        &[],
    )
    .unwrap();
    assert_ne!(forged_identity, authed_key);

    // NI-05: Non-UTF-8 header values (valid RFC obs-text bytes) are retained as raw bytes rather
    // than silently dropped via `to_str().ok()`.
    let mut raw_req_a = get_request(&[]);
    raw_req_a.headers_mut().insert(
        "x-binary-tag",
        http::HeaderValue::from_bytes(&[0xFF, 0xFE]).unwrap(),
    );
    let mut raw_req_b = get_request(&[]);
    raw_req_b.headers_mut().insert(
        "x-binary-tag",
        http::HeaderValue::from_bytes(&[0xFF, 0xFD]).unwrap(),
    );
    let raw_key_a = RequestKey::from_request(&raw_req_a, Some("did:plc:alice"), &[]).unwrap();
    let raw_key_b = RequestKey::from_request(&raw_req_b, Some("did:plc:alice"), &[]).unwrap();
    assert_ne!(raw_key_a, raw_key_b);
    assert_ne!(raw_key_a, alice_pre);
}

#[cfg_attr(not(target_arch = "wasm32"), test)]
#[cfg_attr(target_arch = "wasm32", wasm_bindgen_test::wasm_bindgen_test)]
fn sse_parser_whatwg_parity() {
    let parse_chunks = |chunks: &[&[u8]]| -> Result<Vec<ServerSentEvent>, SseError> {
        let mut parser = ServerSentEventParser::default();
        let mut out = Vec::new();
        for chunk in chunks {
            out.extend(parser.consume(chunk)?);
        }
        Ok(out)
    };

    let events =
        parse_chunks(&[b"data: {\"a\":1}\n\nevent: tick\ndata:first\ndata: second\nid: 7\n\n"])
            .unwrap();
    assert_eq!(
        events,
        vec![
            ServerSentEvent {
                event_type: "message".to_owned(),
                data: "{\"a\":1}".to_owned(),
                last_event_id: Arc::from(""),
            },
            ServerSentEvent {
                event_type: "tick".to_owned(),
                data: "first\nsecond".to_owned(),
                last_event_id: Arc::from("7"),
            },
        ]
    );

    // CR, LF, CRLF across chunk boundaries.
    let line_endings =
        parse_chunks(&[b"data: a\r\n\r\ndata: b\r\r", b"data: c\r", b"\n\r", b"\n"]).unwrap();
    let datas: Vec<&str> = line_endings.iter().map(|e| e.data.as_str()).collect();
    assert_eq!(datas, vec!["a", "b", "c"]);

    // Split multi-byte UTF-8 across chunks.
    let raw = "data: café \u{1F426}\n\n".as_bytes();
    let split = raw.iter().position(|&b| b == 0xC3).unwrap() + 1;
    let utf8_events = parse_chunks(&[&raw[..split], &raw[split..]]).unwrap();
    assert_eq!(utf8_events.len(), 1);
    assert_eq!(utf8_events[0].data, "café \u{1F426}");

    // BOM, comments, unknown fields, and unterminated trailing event.
    let ignored_input = [
        &[0xEF_u8, 0xBB, 0xBF][..],
        b": keep-alive\n\nretry: 10\nfoo: bar\n\ndata: x\n\ndata: cut",
    ]
    .concat();
    let ignored = parse_chunks(&[&ignored_input]).unwrap();
    assert_eq!(ignored.len(), 1);
    assert_eq!(ignored[0].data, "x");

    // Maximum event bytes enforced.
    let mut small = ServerSentEventParser::new(16);
    assert!(matches!(
        small.consume(b"data: 0123456789\ndata: 0123456789\n\n"),
        Err(SseError::EventTooLarge { limit: 16 })
    ));
}

#[cfg_attr(not(target_arch = "wasm32"), test)]
#[cfg_attr(target_arch = "wasm32", wasm_bindgen_test::wasm_bindgen_test)]
fn sse_parser_blocks_utf8_expansion_and_last_event_id_amplification() {
    use petrel::net::sse::{
        DEFAULT_MAXIMUM_BATCH_EVENTS, DEFAULT_MAXIMUM_EVENT_ID_BYTES,
        DEFAULT_MAXIMUM_EVENT_TYPE_BYTES,
    };

    // 1. Oversized `id:` (> 4 KiB) is rejected even under the 8 MiB event ceiling.
    let mut oversized_id = Vec::from(&b"id: "[..]);
    oversized_id.extend(std::iter::repeat_n(
        b'a',
        DEFAULT_MAXIMUM_EVENT_ID_BYTES + 1,
    ));
    oversized_id.extend_from_slice(b"\ndata:\r\r");
    let mut parser = ServerSentEventParser::default();
    assert_eq!(
        parser.consume(&oversized_id),
        Err(SseError::EventTooLarge {
            limit: DEFAULT_MAXIMUM_EVENT_ID_BYTES
        })
    );

    // 2. Invalid UTF-8 `id:` whose raw bytes fit under 4 KiB expands 3x under lossy decoding
    //    (1366 * 3 = 4098 > 4096) and must be rejected against post-UTF-8 length.
    let mut lossy_id = Vec::from(&b"id: "[..]);
    lossy_id.extend(std::iter::repeat_n(
        0xFF_u8,
        (DEFAULT_MAXIMUM_EVENT_ID_BYTES / 3) + 1,
    ));
    lossy_id.extend_from_slice(b"\ndata:\r\r");
    let mut parser = ServerSentEventParser::default();
    assert_eq!(
        parser.consume(&lossy_id),
        Err(SseError::EventTooLarge {
            limit: DEFAULT_MAXIMUM_EVENT_ID_BYTES
        })
    );

    // 3. Invalid UTF-8 `event:` expanding past 4 KiB is rejected against post-UTF-8 length.
    let mut lossy_event = Vec::from(&b"event: "[..]);
    lossy_event.extend(std::iter::repeat_n(
        0xFF_u8,
        (DEFAULT_MAXIMUM_EVENT_TYPE_BYTES / 3) + 1,
    ));
    lossy_event.extend_from_slice(b"\ndata:\r\r");
    let mut parser = ServerSentEventParser::default();
    assert_eq!(
        parser.consume(&lossy_event),
        Err(SseError::EventTooLarge {
            limit: DEFAULT_MAXIMUM_EVENT_TYPE_BYTES
        })
    );

    // 4. Invalid UTF-8 `data:` expanding 3x past `maximum_event_bytes` is rejected.
    //    6 invalid bytes -> 18 UTF-8 replacement bytes (+ '\n' = 19) > 16.
    let mut parser = ServerSentEventParser::new(16);
    assert_eq!(
        parser.consume(b"data: \xFF\xFF\xFF\xFF\xFF\xFF\n\n"),
        Err(SseError::EventTooLarge { limit: 16 })
    );

    // 5. Max-size valid `id:` (4 KiB) followed by dense `data:\r\r` events shares one `Arc<str>`
    //    without deep-cloning, and `consume()` bounds total materialized events per batch.
    let mut dense = Vec::from(&b"id: "[..]);
    dense.extend(std::iter::repeat_n(b'x', DEFAULT_MAXIMUM_EVENT_ID_BYTES));
    dense.push(b'\n');
    for _ in 0..=DEFAULT_MAXIMUM_BATCH_EVENTS {
        dense.extend_from_slice(b"data:\r\r");
    }
    let mut batch_parser = ServerSentEventParser::default();
    assert_eq!(
        batch_parser.consume(&dense),
        Err(SseError::TooManyEvents {
            limit: DEFAULT_MAXIMUM_BATCH_EVENTS
        })
    );

    // Incremental `consume_next` processes the entire burst one event at a time while sharing
    // the exact same `Arc<str>` allocation for `last_event_id`.
    let mut inc_parser = ServerSentEventParser::default();
    let mut offset = 0;
    let mut first_id: Option<Arc<str>> = None;
    let mut count = 0usize;
    while offset < dense.len() {
        let (event, consumed) = inc_parser.consume_next(&dense[offset..]).unwrap();
        assert!(consumed > 0);
        offset += consumed;
        if let Some(ev) = event {
            assert_eq!(ev.last_event_id.len(), DEFAULT_MAXIMUM_EVENT_ID_BYTES);
            if let Some(ref shared) = first_id {
                assert!(Arc::ptr_eq(shared, &ev.last_event_id));
            } else {
                first_id = Some(Arc::clone(&ev.last_event_id));
            }
            count += 1;
        }
    }
    assert_eq!(count, DEFAULT_MAXIMUM_BATCH_EVENTS + 1);
}

#[cfg(not(target_arch = "wasm32"))]
#[tokio::test]
async fn native_sse_stream_parses_dense_burst_incrementally_and_shares_last_event_id() {
    use petrel::net::sse::{DEFAULT_MAXIMUM_BATCH_EVENTS, DEFAULT_MAXIMUM_EVENT_ID_BYTES};
    use tokio::io::{AsyncReadExt, AsyncWriteExt};

    let mut payload = Vec::from(
        &b"HTTP/1.1 200 OK\r\nContent-Type: text/event-stream\r\nConnection: close\r\n\r\nid: "[..],
    );
    payload.extend(std::iter::repeat_n(b'k', DEFAULT_MAXIMUM_EVENT_ID_BYTES));
    payload.push(b'\n');
    // Exceed `DEFAULT_MAXIMUM_BATCH_EVENTS` in one TCP burst: `NativeSseStream` must parse
    // strictly one event per `next_event()` without hitting a batch-materialization limit or OOM.
    let total_events = DEFAULT_MAXIMUM_BATCH_EVENTS + 64;
    for _ in 0..total_events {
        payload.extend_from_slice(b"data:\r\r");
    }

    let listener = tokio::net::TcpListener::bind("127.0.0.1:0").await.unwrap();
    let addr = listener.local_addr().unwrap();
    let server = tokio::spawn(async move {
        let (mut sock, _) = listener.accept().await.unwrap();
        let mut req_buf = [0_u8; 1024];
        let _ = sock.read(&mut req_buf).await;
        sock.write_all(&payload).await.unwrap();
    });

    let sse = petrel::net::sse::NativeSseClient::system().unwrap();
    let req = Request::builder()
        .uri(format!("http://{addr}/events"))
        .body(Bytes::new())
        .unwrap();
    let mut opts = SendOptions::new();
    opts.allow_loopback = true;
    let mut stream = sse
        .connect(req, &opts, petrel::net::sse::DEFAULT_MAXIMUM_EVENT_BYTES)
        .await
        .unwrap();

    let first = stream.next_event().await.unwrap().unwrap();
    assert_eq!(first.last_event_id.len(), DEFAULT_MAXIMUM_EVENT_ID_BYTES);
    let mut seen = 1usize;
    while let Some(ev) = stream.next_event().await.unwrap() {
        assert!(Arc::ptr_eq(&first.last_event_id, &ev.last_event_id));
        seen += 1;
    }
    assert_eq!(seen, total_events);
    server.await.unwrap();
}

#[cfg(not(target_arch = "wasm32"))]
#[tokio::test]
async fn request_deduplicator_coalesces_concurrent_gets_and_isolates_proxies() {
    let deduplicator = Arc::new(RequestDeduplicator::new());
    let executed = Arc::new(AtomicUsize::new(0));
    let joined = Arc::new(AtomicUsize::new(0));
    let notify = Arc::new(tokio::sync::Notify::new());

    let req1 = get_request(&[("X-Request-Id", "11111111-1111-1111-1111-111111111111")]);
    let req2 = get_request(&[("X-Request-Id", "22222222-2222-2222-2222-222222222222")]);

    let d1 = Arc::clone(&deduplicator);
    let e1 = Arc::clone(&executed);
    let n1 = Arc::clone(&notify);
    let h1 = tokio::spawn(async move {
        d1.deduplicate(
            &req1,
            Some("did:plc:user"),
            &["X-Request-Id"],
            move || async move {
                e1.fetch_add(1, Ordering::SeqCst);
                n1.notified().await;
                Ok(Response::builder()
                    .status(StatusCode::OK)
                    .body(Bytes::from_static(b"shared"))
                    .unwrap())
            },
        )
        .await
    });

    while executed.load(Ordering::SeqCst) == 0 {
        tokio::task::yield_now().await;
    }
    assert!(
        deduplicator
            .is_request_in_flight(&req2, Some("did:plc:user"), &["X-Request-Id"])
            .await
    );

    let d2 = Arc::clone(&deduplicator);
    let e2 = Arc::clone(&executed);
    let j2 = Arc::clone(&joined);
    let h2 = tokio::spawn(async move {
        d2.deduplicate_with_hook(
            &req2,
            Some("did:plc:user"),
            &["X-Request-Id"],
            move || {
                j2.fetch_add(1, Ordering::SeqCst);
            },
            move || async move {
                e2.fetch_add(1, Ordering::SeqCst);
                Ok(Response::builder()
                    .status(StatusCode::OK)
                    .body(Bytes::from_static(b"second"))
                    .unwrap())
            },
        )
        .await
    });

    let (ra, rb) = {
        while joined.load(Ordering::SeqCst) == 0 {
            tokio::task::yield_now().await;
        }
        notify.notify_waiters();
        tokio::join!(h1, h2)
    };
    assert_eq!(ra.unwrap().unwrap().body(), &Bytes::from_static(b"shared"));
    assert_eq!(rb.unwrap().unwrap().body(), &Bytes::from_static(b"shared"));
    assert_eq!(executed.load(Ordering::SeqCst), 1);

    // Different proxies do not coalesce.
    let appview = get_request(&[("atproto-proxy", "did:web:api.bsky.app#bsky_appview")]);
    let other = get_request(&[("atproto-proxy", "did:web:other.example.com#bsky_appview")]);
    let (a, b) = tokio::join!(
        deduplicator.deduplicate(&appview, Some("did:plc:user"), &[], || async {
            Ok(Response::new(Bytes::from_static(b"appview")))
        }),
        deduplicator.deduplicate(&other, Some("did:plc:user"), &[], || async {
            Ok(Response::new(Bytes::from_static(b"other")))
        }),
    );
    assert_eq!(a.unwrap().body(), &Bytes::from_static(b"appview"));
    assert_eq!(b.unwrap().body(), &Bytes::from_static(b"other"));
}

#[cfg(not(target_arch = "wasm32"))]
#[tokio::test]
async fn request_deduplicator_drops_abandoned_entries_and_has_no_arc_cycle() {
    struct Sentinel(Arc<AtomicUsize>);
    impl Drop for Sentinel {
        fn drop(&mut self) {
            self.0.fetch_add(1, Ordering::SeqCst);
        }
    }

    // 1. When all waiters for an in-flight key cancel, the entry is cleaned up immediately,
    // dropping `work`'s captured state and allowing a subsequent call to run fresh work.
    let deduplicator = RequestDeduplicator::new();
    let req = get_request(&[("atproto-proxy", "did:web:api.bsky.app#bsky_appview")]);
    let dropped = Arc::new(AtomicUsize::new(0));
    let started = Arc::new(tokio::sync::Notify::new());
    let gate = Arc::new(tokio::sync::Notify::new());

    {
        let sentinel = Sentinel(Arc::clone(&dropped));
        let started_inner = Arc::clone(&started);
        let gate_inner = Arc::clone(&gate);
        let fut = Box::pin(deduplicator.deduplicate(
            &req,
            Some("did:plc:user"),
            &[],
            move || async move {
                let _keep = sentinel;
                started_inner.notify_one();
                gate_inner.notified().await;
                Ok(Response::new(Bytes::from_static(b"first")))
            },
        ));
        tokio::select! {
            _ = fut => panic!("should stay pending until cancelled"),
            () = started.notified() => {}
        }
    }

    assert_eq!(dropped.load(Ordering::SeqCst), 1);
    assert!(
        !deduplicator
            .is_request_in_flight(&req, Some("did:plc:user"), &[])
            .await
    );

    let second = deduplicator
        .deduplicate(&req, Some("did:plc:user"), &[], || async {
            Ok(Response::new(Bytes::from_static(b"second")))
        })
        .await
        .unwrap();
    assert_eq!(second.body(), &Bytes::from_static(b"second"));

    // 2. Two concurrent waiters: dropping the first preserves the entry for the second;
    // dropping the second cleans up the entry and drops `work`'s captured state immediately.
    let dropped_two = Arc::new(AtomicUsize::new(0));
    let req_two = get_request(&[("atproto-proxy", "did:web:two.example.com#bsky_appview")]);
    let started_two = Arc::new(tokio::sync::Notify::new());
    let joined_two = Arc::new(tokio::sync::Notify::new());
    let gate_two = Arc::new(tokio::sync::Notify::new());
    {
        let dropped_clone = Arc::clone(&dropped_two);
        let started_clone = Arc::clone(&started_two);
        let gate_clone = Arc::clone(&gate_two);
        let mut fut1 = Box::pin(deduplicator.deduplicate(
            &req_two,
            Some("did:plc:user"),
            &[],
            move || async move {
                let _keep = Sentinel(dropped_clone);
                started_clone.notify_one();
                gate_clone.notified().await;
                Ok(Response::new(Bytes::from_static(b"never")))
            },
        ));
        tokio::select! {
            _ = &mut fut1 => panic!("first future should stay pending"),
            () = started_two.notified() => {}
        }

        let joined_clone = Arc::clone(&joined_two);
        let mut fut2 = Box::pin(deduplicator.deduplicate_with_hook(
            &req_two,
            Some("did:plc:user"),
            &[],
            move || joined_clone.notify_one(),
            || async { Ok(Response::new(Bytes::from_static(b"never-2"))) },
        ));
        tokio::select! {
            _ = &mut fut2 => panic!("second future should stay pending"),
            () = joined_two.notified() => {}
        }

        // First waiter cancels: second waiter keeps the in-flight entry alive.
        drop(fut1);
        assert_eq!(dropped_two.load(Ordering::SeqCst), 0);
        assert!(
            deduplicator
                .is_request_in_flight(&req_two, Some("did:plc:user"), &[])
                .await
        );

        // Last waiter cancels: entry is removed immediately without leaking.
        drop(fut2);
        assert_eq!(dropped_two.load(Ordering::SeqCst), 1);
        assert!(
            !deduplicator
                .is_request_in_flight(&req_two, Some("did:plc:user"), &[])
                .await
        );
    }
}

#[cfg(not(target_arch = "wasm32"))]
#[tokio::test]
async fn sse_transport_validates_headers_and_refuses_redirects() {
    use futures_util::StreamExt;

    let transport = MockTransport(|req: &Request<Bytes>, _: &SendOptions| {
        let path = req.uri().path();
        match path {
            "/events" => Ok(Response::builder()
                .status(StatusCode::OK)
                .header("Content-Type", "text/event-stream; charset=utf-8")
                .body(Bytes::from_static(
                    b"data: {\"seq\":1}\n\n: ping\n\ndata: {\"seq\":2}\n\n",
                ))
                .unwrap()),
            "/json" => Ok(Response::builder()
                .status(StatusCode::OK)
                .header("Content-Type", "application/json")
                .body(Bytes::from_static(b"data: {}\n\n"))
                .unwrap()),
            "/fail" => Ok(Response::builder()
                .status(StatusCode::INTERNAL_SERVER_ERROR)
                .header("Content-Type", "text/event-stream")
                .body(Bytes::from_static(b"data: {}\n\n"))
                .unwrap()),
            "/redirect" => Ok(Response::builder()
                .status(StatusCode::FOUND)
                .header("Location", "https://example.com/events")
                .body(Bytes::new())
                .unwrap()),
            _ => unreachable!(),
        }
    });

    let opts = SendOptions::new();
    let ok_req = Request::builder()
        .uri("https://pds.example.com/events")
        .body(Bytes::new())
        .unwrap();
    let events = fetch_events(&transport, ok_req, &opts, 1024 * 1024)
        .await
        .unwrap();
    assert_eq!(events.len(), 2);
    assert_eq!(events[0].data, r#"{"seq":1}"#);
    assert_eq!(events[1].data, r#"{"seq":2}"#);

    let stream_req = Request::builder()
        .uri("https://pds.example.com/events")
        .body(Bytes::new())
        .unwrap();
    let streamed: Vec<_> = events_via_transport(&transport, stream_req, &opts, 1024)
        .collect()
        .await;
    assert_eq!(streamed.len(), 2);

    let json_req = Request::builder()
        .uri("https://pds.example.com/json")
        .body(Bytes::new())
        .unwrap();
    assert!(matches!(
        fetch_events(&transport, json_req, &opts, 1024).await,
        Err(SseError::InvalidContentType { .. })
    ));

    let fail_req = Request::builder()
        .uri("https://pds.example.com/fail")
        .body(Bytes::new())
        .unwrap();
    assert!(matches!(
        fetch_events(&transport, fail_req, &opts, 1024).await,
        Err(SseError::HttpStatus {
            status: StatusCode::INTERNAL_SERVER_ERROR
        })
    ));

    let redir_req = Request::builder()
        .uri("https://pds.example.com/redirect")
        .body(Bytes::new())
        .unwrap();
    assert!(matches!(
        fetch_events(&transport, redir_req, &opts, 1024).await,
        Err(SseError::InvalidContentType { .. } | SseError::HttpStatus { .. })
    ));
}

#[cfg(not(target_arch = "wasm32"))]
#[tokio::test]
async fn native_sse_client_validates_dns_answers_and_strips_anonymous_headers() {
    use std::net::IpAddr;
    use tokio::io::{AsyncReadExt, AsyncWriteExt};

    struct StaticDns(Vec<IpAddr>);
    impl petrel::identity::DnsResolver for StaticDns {
        fn txt(
            &self,
            _name: &str,
        ) -> impl std::future::Future<Output = Result<Vec<String>, petrel::identity::DnsError>> + Send
        {
            ready(Ok(Vec::new()))
        }

        fn lookup_ip(
            &self,
            _host: &str,
        ) -> impl std::future::Future<Output = Result<Vec<IpAddr>, petrel::identity::DnsError>> + Send
        {
            ready(Ok(self.0.clone()))
        }
    }

    // 1. Non-literal HTTPS host resolving to private/loopback IP must fail policy before connecting.
    for addr in ["127.0.0.1".parse().unwrap(), "10.0.0.1".parse().unwrap()] {
        let client = petrel::net::sse::NativeSseClient::new(StaticDns(vec![addr])).unwrap();
        let req = Request::builder()
            .uri("https://evil.example/events")
            .body(Bytes::new())
            .unwrap();
        let err = client
            .connect(req, &SendOptions::new(), 1024)
            .await
            .unwrap_err();
        assert!(matches!(
            err,
            SseError::Transport(TransportError::PolicyViolation(_))
        ));
    }

    // 2. `SendOptions { anonymous: true, .. }` strips Authorization, Cookie, and DPoP headers.
    let listener = tokio::net::TcpListener::bind("127.0.0.1:0").await.unwrap();
    let addr = listener.local_addr().unwrap();
    let server = tokio::spawn(async move {
        let (mut sock, _) = listener.accept().await.unwrap();
        let mut buf = vec![0_u8; 4096];
        let n = sock.read(&mut buf).await.unwrap();
        let raw_req = String::from_utf8_lossy(&buf[..n]).to_string();
        sock.write_all(
            b"HTTP/1.1 200 OK\r\nContent-Type: text/event-stream\r\nConnection: close\r\n\r\ndata: ok\n\n",
        )
        .await
        .unwrap();
        raw_req
    });

    let sse = petrel::net::sse::NativeSseClient::system().unwrap();
    let req = Request::builder()
        .uri(format!("http://{addr}/events"))
        .header("accept", "text/event-stream")
        .header("authorization", "Bearer secret-token")
        .header("cookie", "sid=secret")
        .header("dpop", "secret-proof")
        .header("x-custom", "strip-non-allowlisted")
        .body(Bytes::new())
        .unwrap();
    let mut opts = SendOptions::new();
    opts.allow_loopback = true;
    opts.anonymous = true;
    let mut stream = sse.connect(req, &opts, 1024).await.unwrap();
    let ev = stream.next_event().await.unwrap().unwrap();
    assert_eq!(ev.data, "ok");
    let raw_req = server.await.unwrap().to_ascii_lowercase();
    assert!(!raw_req.contains("authorization:"));
    assert!(!raw_req.contains("cookie:"));
    assert!(!raw_req.contains("dpop:"));
    assert!(!raw_req.contains("x-custom:"));
    assert!(raw_req.contains("accept: text/event-stream"));
}

#[cfg(not(target_arch = "wasm32"))]
#[tokio::test]
async fn labelers_empty_list_sends_empty_header_and_upload_blob_checks_mime_and_size() {
    let seen_headers = Arc::new(std::sync::Mutex::new(Vec::<HeaderMap>::new()));
    let seen_ref = Arc::clone(&seen_headers);
    let transport = Arc::new(MockTransport(
        move |req: &Request<Bytes>, _: &SendOptions| {
            seen_ref.lock().unwrap().push(req.headers().clone());
            if req.uri().path().ends_with("uploadBlob") {
                Ok(Response::builder()
                .status(StatusCode::OK)
                .header("Content-Type", "application/json")
                .body(Bytes::from_static(
                    br#"{"blob":{"$type":"blob","ref":{"$link":"bafkreiccldh766hwcnuxnf2wh6jgzepf2nlu2lvcllt63eww5p6chi4ity"},"mimeType":"image/png","size":8}}"#,
                ))
                .unwrap())
            } else {
                Ok(Response::builder()
                    .status(StatusCode::OK)
                    .header("Content-Type", "application/json")
                    .body(Bytes::from_static(b"{}"))
                    .unwrap())
            }
        },
    ));

    let client =
        XrpcClient::new(Url::parse("https://pds.example.com").unwrap(), transport).unwrap();

    // Empty accept_labelers explicitly sends empty header value "".
    let opts_empty = CallOptions {
        accept_labelers: Some(Vec::new()),
        ..CallOptions::default()
    };
    client
        .query("app.bsky.feed.getTimeline", [("limit", "5")], &opts_empty)
        .await
        .unwrap();
    {
        let headers = seen_headers.lock().unwrap();
        assert_eq!(
            headers[0]
                .get("atproto-accept-labelers")
                .and_then(|v| v.to_str().ok()),
            Some("")
        );
    }

    // Deduplication preserves order and prefers redact=true.
    let deduped = XrpcLabeler::parse_header(
        "did:plc:ar7c4by46qjdydhdevvrndac, invalid-did, did:plc:ar7c4by46qjdydhdevvrndac;redact, did:plc:ewvi7nxzyoun6zhxrhs64oiz",
    );
    assert_eq!(deduped.len(), 2);
    assert!(deduped[0].redact);
    assert!(!deduped[1].redact);

    // upload_blob rejects oversized blobs and invalid MIME types before hitting transport.
    assert!(
        client
            .upload_blob(
                Bytes::from_static(b"123456"),
                "image/png",
                Some(5),
                &CallOptions::default()
            )
            .await
            .is_err()
    );
    assert!(
        client
            .upload_blob(
                Bytes::from_static(b"123"),
                "not-a-mime",
                None,
                &CallOptions::default()
            )
            .await
            .is_err()
    );

    let out = client
        .upload_blob(
            Bytes::from_static(b"12345678"),
            "image/png",
            Some(1024),
            &CallOptions::default(),
        )
        .await
        .unwrap();
    assert!(matches!(
        out.blob,
        petrel_core::Blob::Typed { ref mime_type, size: 8, .. } if mime_type == "image/png"
    ));
    assert_eq!(ImageMetadataStripper::strip_sniffed(b"not-an-image"), None);
}

#[cfg(all(not(target_arch = "wasm32"), feature = "debug-fixture"))]
mod debug_fixture_tests {
    use base64::{Engine as _, engine::general_purpose::STANDARD as BASE64_STANDARD};
    use petrel::net::debug_fixture::{
        DebugFixtureError, DebugFixtureTransport, FixtureTunnel, HostPolicy,
    };
    use sha2::{Digest, Sha256};
    use url::Url;

    fn der_tlv(tag: u8, body: &[u8]) -> Vec<u8> {
        let mut out = vec![tag];
        if body.len() < 0x80 {
            out.push(u8::try_from(body.len()).unwrap());
        } else if body.len() <= 0xFF {
            out.push(0x81);
            out.push(u8::try_from(body.len()).unwrap());
        } else {
            out.push(0x82);
            out.extend_from_slice(&u16::try_from(body.len()).unwrap().to_be_bytes());
        }
        out.extend_from_slice(body);
        out
    }

    fn build_test_cert_der(include_v3_version: bool, key_byte: u8) -> (Vec<u8>, String) {
        let alg_id = der_tlv(0x30, &[0x06, 0x03, 0x55, 0x04, 0x03]);
        let spki_key = der_tlv(0x03, &[0x00, key_byte, 0x02, 0x03, 0x04]);
        let mut spki_body = alg_id.clone();
        spki_body.extend_from_slice(&spki_key);
        let spki = der_tlv(0x30, &spki_body);
        let spki_sha256 = BASE64_STANDARD.encode(Sha256::digest(&spki));

        let mut tbs_body = Vec::new();
        if include_v3_version {
            tbs_body.extend_from_slice(&der_tlv(0xA0, &der_tlv(0x02, &[0x02])));
        }
        tbs_body.extend_from_slice(&der_tlv(0x02, &[0x01]));
        tbs_body.extend_from_slice(&alg_id);
        tbs_body.extend_from_slice(&der_tlv(0x30, &[]));
        tbs_body.extend_from_slice(&der_tlv(0x30, &[]));
        tbs_body.extend_from_slice(&der_tlv(0x30, &[]));
        tbs_body.extend_from_slice(&spki);

        let mut cert_body = der_tlv(0x30, &tbs_body);
        cert_body.extend_from_slice(&alg_id);
        cert_body.extend_from_slice(&der_tlv(0x03, &[0x00, 0xAA, 0xBB]));
        (der_tlv(0x30, &cert_body), spki_sha256)
    }

    fn sample_cert() -> Vec<u8> {
        build_test_cert_der(true, 0x42).0
    }

    fn sample_manifest() -> serde_json::Value {
        let (_, spki_sha256) = build_test_cert_der(true, 0x42);
        serde_json::json!({
            "fixtureOnly": true,
            "origin": "https://gateway-test.request-fixture.catbird.blue",
            "corsOrigin": "http://127.0.0.1:5173",
            "caPem": "/fixture/ca.pem",
            "tlsCertificatePem": "/fixture/server.pem",
            "tlsSpkiSha256": spki_sha256,
            "hosts": {
                "gateway-test.request-fixture.catbird.blue": "127.0.0.1:34567",
                "alice-test.request-fixture.catbird.blue": "127.0.0.1:34567",
                "bob-test.request-fixture.catbird.blue": "127.0.0.1:34567",
                "chat.catbird.blue": "127.0.0.1:34567",
                "public.api.bsky.app": "127.0.0.1:34567",
            },
            "accounts": [
                {
                    "label": "alice",
                    "did": "did:web:alice-test.request-fixture.catbird.blue",
                    "deviceId": "00000000-0000-4000-8000-000000000001"
                },
                {
                    "label": "bob",
                    "did": "did:web:bob-test.request-fixture.catbird.blue",
                    "deviceId": "00000000-0000-4000-8000-000000000002"
                }
            ]
        })
    }

    fn legacy_policy() -> HostPolicy {
        HostPolicy::new(
            "request-fixture.catbird.blue",
            [
                "chat.catbird.blue".to_owned(),
                "public.api.bsky.app".to_owned(),
            ],
            std::iter::empty::<String>(),
        )
        .unwrap()
    }

    #[test]
    fn host_policy_validation_and_manifest_scoping() {
        for bad in [
            "",
            ".example.com",
            "Example.com",
            "example..com",
            "-x.example.com",
            "example.com.",
        ] {
            assert!(HostPolicy::new(bad, [], []).is_err(), "{bad}");
        }
        assert!(HostPolicy::new("fx.example.com", ["CHAT.example.com".to_owned()], []).is_err());
        assert!(HostPolicy::new("fx.example.com", ["a.fx.example.com".to_owned()], []).is_err());

        let manifest_bytes = serde_json::to_vec(&sample_manifest()).unwrap();
        let transport =
            DebugFixtureTransport::from_manifest(&manifest_bytes, &sample_cert(), &legacy_policy())
                .unwrap();

        assert!(
            transport
                .permits(&Url::parse("https://chat.catbird.blue/.well-known/did.json").unwrap())
        );
        for denied in [
            "https://example.com",
            "http://chat.catbird.blue",
            "https://chat.catbird.blue:444",
            "https://user@chat.catbird.blue",
            "https://chat.catbird.blue/#fragment",
            "https://127.0.0.1",
        ] {
            assert!(!transport.permits(&Url::parse(denied).unwrap()), "{denied}");
        }
        assert_eq!(transport.accounts().len(), 2);
        assert!(
            transport
                .approved_addresses(&Url::parse("https://chat.catbird.blue/x").unwrap())
                .is_ok()
        );
    }

    #[test]
    fn duplicate_json_keys_and_nonlocal_manifests_rejected() {
        let mut manifest = sample_manifest();
        manifest["fixtureOnly"] = serde_json::json!(false);
        assert!(
            DebugFixtureTransport::from_manifest(
                &serde_json::to_vec(&manifest).unwrap(),
                &sample_cert(),
                &legacy_policy(),
            )
            .is_err()
        );

        let text = serde_json::to_string(&sample_manifest()).unwrap();
        let dup = format!("{{\"fixtureOnly\":true,{}", &text[1..]);
        assert!(
            DebugFixtureTransport::from_manifest(dup.as_bytes(), &sample_cert(), &legacy_policy())
                .is_err()
        );

        let nested = text.replacen(
            "\"label\":\"alice\"",
            "\"label\":\"alice\",\"label\":\"alice\"",
            1,
        );
        assert_ne!(nested, text);
        assert!(
            DebugFixtureTransport::from_manifest(
                nested.as_bytes(),
                &sample_cert(),
                &legacy_policy()
            )
            .is_err()
        );
    }

    #[test]
    fn connect_tunnel_validation_matches_urlsession_and_rejects_smuggling() {
        assert_eq!(
            FixtureTunnel::authority(
                b"CONNECT chat.catbird.blue:443 HTTP/1.1\r\nHost: chat.catbird.blue:443\r\n\r\n"
            )
            .unwrap(),
            "chat.catbird.blue"
        );
        assert_eq!(
            FixtureTunnel::authority(
                b"CONNECT chat.catbird.blue:443 HTTP/1.1\r\nHost: chat.catbird.blue\r\nProxy-Connection: keep-alive\r\nConnection: keep-alive\r\n\r\n"
            )
            .unwrap(),
            "chat.catbird.blue"
        );

        for rejected in [
            &b"GET chat.catbird.blue:443 HTTP/1.1\r\nHost: chat.catbird.blue:443\r\n\r\n"[..],
            b"CONNECT chat.catbird.blue:444 HTTP/1.1\r\nHost: chat.catbird.blue\r\n\r\n",
            b"CONNECT chat.catbird.blue:443 HTTP/1.1\r\nHost: other.catbird.blue\r\n\r\n",
            b"CONNECT chat.catbird.blue:443 HTTP/1.1\r\nHost: chat.catbird.blue\r\nHost: chat.catbird.blue:443\r\n\r\n",
            b"CONNECT chat.catbird.blue:443 HTTP/1.1\r\nHost: chat.catbird.blue:443\r\nContent-Length: 2\r\n\r\n",
            b"CONNECT chat.catbird.blue:443 HTTP/1.1\r\nHost: chat.catbird.blue:443\r\n\r\ntrailing",
        ] {
            assert!(FixtureTunnel::authority(rejected).is_err());
        }
    }

    #[test]
    fn certificate_der_must_match_manifest_tls_spki_sha256() {
        let policy = legacy_policy();
        let manifest_bytes = serde_json::to_vec(&sample_manifest()).unwrap();

        // X.509 v1 certificate (no [0] version) with matching SPKI hash succeeds.
        let (v1_cert, v1_spki) = build_test_cert_der(false, 0x99);
        let mut v1_manifest = sample_manifest();
        v1_manifest["tlsSpkiSha256"] = serde_json::json!(v1_spki);
        assert!(
            DebugFixtureTransport::from_manifest(
                &serde_json::to_vec(&v1_manifest).unwrap(),
                &v1_cert,
                &policy,
            )
            .is_ok()
        );

        // Mismatched certificate SPKI is rejected.
        let (wrong_cert, _) = build_test_cert_der(true, 0x43);
        assert!(matches!(
            DebugFixtureTransport::from_manifest(&manifest_bytes, &wrong_cert, &policy),
            Err(DebugFixtureError::InvalidConfiguration(_))
        ));

        // Truncated / non-X.509 DER or trailing bytes are rejected.
        assert!(matches!(
            DebugFixtureTransport::from_manifest(
                &manifest_bytes,
                &[0x30, 0x82, 0x01, 0x00],
                &policy
            ),
            Err(DebugFixtureError::InvalidConfiguration(_))
        ));
        let mut with_trailing = sample_cert();
        with_trailing.push(0x00);
        assert!(matches!(
            DebugFixtureTransport::from_manifest(&manifest_bytes, &with_trailing, &policy),
            Err(DebugFixtureError::InvalidConfiguration(_))
        ));
    }
}

#![cfg(all(not(target_arch = "wasm32"), feature = "native"))]

use std::io::Cursor;
use std::time::Duration;

use petrel_firehose::{
    FirehoseSubscriptionError, FirehoseWebSocketOptions, FirehoseWebSocketSessionFactory,
    TungsteniteWebSocketFactory,
};
use rustls::CipherSuite;
use rustls::crypto::{CryptoProvider, ring};
use rustls::server::Acceptor;
use tokio::io::AsyncReadExt;
use tokio::net::TcpListener;
use url::Url;

/// Accepts one TCP connection, reads its TLS `ClientHello` via `rustls::server::Acceptor`,
/// returns the offered cipher suites, and drops the socket so the client fails cleanly.
async fn capture_client_hello_suites(listener: TcpListener) -> Vec<CipherSuite> {
    let (mut socket, _) = tokio::time::timeout(Duration::from_secs(5), listener.accept())
        .await
        .expect("client did not connect to loopback TCP listener in time")
        .expect("accept failed");

    let mut acceptor = Acceptor::default();
    let mut buf = [0u8; 4096];
    loop {
        let n = tokio::time::timeout(Duration::from_secs(5), socket.read(&mut buf))
            .await
            .expect("client did not send TLS ClientHello in time")
            .expect("read failed");
        assert!(n > 0, "client closed TCP socket before sending ClientHello");

        let mut cursor = Cursor::new(&buf[..n]);
        acceptor
            .read_tls(&mut cursor)
            .expect("failed to feed ClientHello bytes to rustls Acceptor");
        if let Some(accepted) = acceptor.accept().expect("invalid TLS ClientHello") {
            return accepted.client_hello().cipher_suites().to_vec();
        }
    }
}

/// Runs sequentially inside one integration-test binary so `CryptoProvider::get_default()`
/// starts strictly `None` with no parallel-test race on the process-wide `OnceLock`.
#[tokio::test]
async fn wss_connect_works_without_process_default_provider_and_honors_installed_default() {
    // Precondition: this test binary links both `aws_lc_rs` (via petrel/reqwest) and `ring`
    // (via dev-dependencies) with no process-level default installed, so any code relying on
    // `rustls::ClientConfig::builder()` panics.
    assert!(
        CryptoProvider::get_default().is_none(),
        "expected no process-level CryptoProvider before test begins"
    );
    #[allow(deprecated)] // Intentionally proves ambient ClientConfig::builder() panics here.
    let ambient_builder_panics = std::panic::catch_unwind(rustls::ClientConfig::builder).is_err();
    assert!(
        ambient_builder_panics,
        "expected dual rustls providers without an installed default to panic in ClientConfig::builder()"
    );

    let mut opts = FirehoseWebSocketOptions::new();
    opts.allow_loopback = true;
    opts.connect_timeout = Some(Duration::from_secs(5));
    let factory = TungsteniteWebSocketFactory::with_options(opts);

    // Phase 1: with no process default installed, a `wss://` connection must not panic,
    // must send a real TLS ClientHello over the socket, and must leave the global default unset.
    let listener = TcpListener::bind("127.0.0.1:0").await.unwrap();
    let port = listener.local_addr().unwrap().port();
    let server = tokio::spawn(capture_client_hello_suites(listener));

    let url = Url::parse(&format!(
        "wss://127.0.0.1:{port}/xrpc/com.atproto.sync.subscribeRepos"
    ))
    .unwrap();
    let err = factory
        .make_session(url)
        .await
        .expect_err("peer drops socket after reading ClientHello");
    assert!(
        matches!(
            err,
            FirehoseSubscriptionError::Network(_) | FirehoseSubscriptionError::ConnectionClosed
        ),
        "expected clean transport error after peer drop, got {err:?}"
    );

    let default_suites = server.await.unwrap();
    assert!(
        default_suites.contains(&CipherSuite::TLS13_AES_128_GCM_SHA256),
        "expected fallback aws-lc-rs ClientHello to offer TLS13_AES_128_GCM_SHA256, got {default_suites:?}"
    );
    assert!(
        CryptoProvider::get_default().is_none(),
        "petrel-firehose must not mutate the process-level rustls CryptoProvider"
    );

    // Phase 2: if the embedding application installs its own process-level CryptoProvider,
    // `TungsteniteWebSocketFactory` must honor it instead of overriding it with `aws-lc-rs`.
    #[allow(deprecated)] // Intentionally exercises a non-aws-lc-rs ring CryptoProvider.
    let custom_provider = CryptoProvider {
        cipher_suites: vec![ring::cipher_suite::TLS13_CHACHA20_POLY1305_SHA256],
        ..ring::default_provider()
    };
    custom_provider
        .install_default()
        .expect("process default should still be unset before Phase 2 installs it");

    let listener = TcpListener::bind("127.0.0.1:0").await.unwrap();
    let port = listener.local_addr().unwrap().port();
    let server = tokio::spawn(capture_client_hello_suites(listener));

    let url = Url::parse(&format!(
        "wss://127.0.0.1:{port}/xrpc/com.atproto.sync.subscribeRepos"
    ))
    .unwrap();
    let err = factory
        .make_session(url)
        .await
        .expect_err("peer drops socket after reading ClientHello");
    assert!(
        matches!(
            err,
            FirehoseSubscriptionError::Network(_) | FirehoseSubscriptionError::ConnectionClosed
        ),
        "expected clean transport error after peer drop, got {err:?}"
    );

    let custom_suites = server.await.unwrap();
    assert!(
        custom_suites.contains(&CipherSuite::TLS13_CHACHA20_POLY1305_SHA256),
        "expected ClientHello to offer the installed custom suite, got {custom_suites:?}"
    );
    assert!(
        !custom_suites.contains(&CipherSuite::TLS13_AES_128_GCM_SHA256),
        "expected ClientHello to honor the installed single-suite provider rather than aws-lc-rs default, got {custom_suites:?}"
    );
}

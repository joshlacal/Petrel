#![cfg(all(not(target_arch = "wasm32"), feature = "native"))]

use std::sync::Arc;
use std::time::Duration;
use tokio::io::AsyncReadExt;
use tokio::net::TcpListener;

const X25519MLKEM768: u16 = 0x11EC;
const EXT_SUPPORTED_GROUPS: u16 = 10;
const EXT_KEY_SHARE: u16 = 51;

struct ClientHelloGroups {
    supported_groups: Vec<u16>,
    key_share_groups: Vec<u16>,
}

struct Reader<'a> {
    bytes: &'a [u8],
}

impl<'a> Reader<'a> {
    fn take(&mut self, len: usize) -> &'a [u8] {
        assert!(self.bytes.len() >= len, "ClientHello is truncated");
        let (head, tail) = self.bytes.split_at(len);
        self.bytes = tail;
        head
    }
    fn u8(&mut self) -> usize {
        self.take(1)[0] as usize
    }
    fn u16(&mut self) -> u16 {
        let b = self.take(2);
        u16::from_be_bytes([b[0], b[1]])
    }
    fn is_empty(&self) -> bool {
        self.bytes.is_empty()
    }
}

async fn read_client_hello(stream: &mut tokio::net::TcpStream) -> Vec<u8> {
    let mut handshake = Vec::new();
    loop {
        let mut header = [0u8; 5];
        stream.read_exact(&mut header).await.expect("record header");
        assert_eq!(header[0], 22, "first record must be a handshake record");
        let len = u16::from_be_bytes([header[3], header[4]]) as usize;
        let mut fragment = vec![0u8; len];
        stream.read_exact(&mut fragment).await.expect("record body");
        handshake.extend_from_slice(&fragment);
        if handshake.len() >= 4 {
            assert_eq!(handshake[0], 1, "first handshake message must be ClientHello");
            let body_len =
                (handshake[1] as usize) << 16 | (handshake[2] as usize) << 8 | handshake[3] as usize;
            if handshake.len() >= 4 + body_len {
                return handshake[4..4 + body_len].to_vec();
            }
        }
    }
}

fn parse_groups(client_hello: &[u8]) -> ClientHelloGroups {
    let mut hello = Reader { bytes: client_hello };
    hello.take(2 + 32);
    let sid_len = hello.u8();
    hello.take(sid_len);
    let cs_len = hello.u16() as usize;
    hello.take(cs_len);
    let comp_len = hello.u8();
    hello.take(comp_len);
    let ext_len = hello.u16() as usize;
    let mut exts = Reader { bytes: hello.take(ext_len) };

    let mut groups = ClientHelloGroups {
        supported_groups: Vec::new(),
        key_share_groups: Vec::new(),
    };
    while !exts.is_empty() {
        let kind = exts.u16();
        let len = exts.u16() as usize;
        let mut body = Reader { bytes: exts.take(len) };
        match kind {
            EXT_SUPPORTED_GROUPS => {
                let n = body.u16() as usize;
                let mut list = Reader { bytes: body.take(n) };
                while !list.is_empty() {
                    groups.supported_groups.push(list.u16());
                }
            }
            EXT_KEY_SHARE => {
                let n = body.u16() as usize;
                let mut shares = Reader { bytes: body.take(n) };
                while !shares.is_empty() {
                    groups.key_share_groups.push(shares.u16());
                    let klen = shares.u16() as usize;
                    shares.take(klen);
                }
            }
            _ => {}
        }
    }
    groups
}

#[tokio::test]
async fn firehose_rustls_provider_sends_hybrid_key_share_first() {
    let provider = Arc::new(rustls::crypto::aws_lc_rs::default_provider());
    let roots = Arc::new(rustls::RootCertStore {
        roots: webpki_roots::TLS_SERVER_ROOTS.to_vec(),
    });
    let cfg = Arc::new(
        rustls::ClientConfig::builder_with_provider(provider)
            .with_safe_default_protocol_versions()
            .expect("versions")
            .with_root_certificates(roots)
            .with_no_client_auth(),
    );
    let listener = TcpListener::bind("127.0.0.1:0").await.expect("bind");
    let port = listener.local_addr().expect("addr").port();
    let req = tokio::spawn(async move {
        let _ = tokio_tungstenite::connect_async_tls_with_config(
            format!("wss://127.0.0.1:{port}/"),
            None,
            false,
            Some(tokio_tungstenite::Connector::Rustls(cfg)),
        )
        .await;
    });
    let (mut stream, _) = tokio::time::timeout(Duration::from_secs(5), listener.accept())
        .await
        .expect("accept timeout")
        .expect("accept");
    let hello = tokio::time::timeout(Duration::from_secs(5), read_client_hello(&mut stream))
        .await
        .expect("hello timeout");
    drop(stream);
    let _ = req.await;
    let groups = parse_groups(&hello);
    assert_eq!(
        groups.supported_groups.first(),
        Some(&X25519MLKEM768),
        "X25519MLKEM768 must lead supported_groups, got {:#06x?}",
        groups.supported_groups
    );
    assert_eq!(
        groups.key_share_groups.first(),
        Some(&X25519MLKEM768),
        "X25519MLKEM768 must lead key_share, got {:#06x?}",
        groups.key_share_groups
    );
}

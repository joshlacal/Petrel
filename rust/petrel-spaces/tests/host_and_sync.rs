#![cfg(test)]

#[cfg(target_arch = "wasm32")]
wasm_bindgen_test::wasm_bindgen_test_configure!(run_in_browser);

use std::collections::{BTreeMap, HashSet};
use std::future::Future;
use std::pin::Pin;
use std::sync::{Arc, Mutex};
use std::task::{Context, Poll, Waker};

use bytes::Bytes;
use http::{Request, Response, StatusCode};
use petrel::net::{HttpTransport, SendOptions, SharedTransport, TransportError};
use petrel_api::generated::com::atproto::memberspace::policy::Policy as MemberspacePolicy;
use petrel_api::generated::com::atproto::space::{
    authorize_space_sync::Input as AuthorizeSpaceSyncInput,
    confirm_registration::Output as ConfirmRegistrationOutput,
    defs::Commit,
    get_latest_commit::Output as GetLatestCommitOutput,
    get_record::Output as GetRecordOutput,
    get_space::OutputPolicy,
    list_repo_ops::{OpEntry, Output as ListRepoOpsOutput},
    notify_repo_update::Input as NotifyRepoUpdateInput,
    remove_writer::Input as RemoveWriterInput,
};
use petrel_core::{
    Bytes as AtBytes, Cid, CidString, Did, Nsid, RecordKey, SpaceRef, Tid, Value, dagcbor::encode,
};
use petrel_crypto::SpaceSetHash;
use petrel_spaces::{
    CredentialExchanger, HttpCredentialExchanger, InMemorySpaceHostBackend, SigningKeyPair,
    SpaceCredential, SpaceCredentialManager, SpaceDidDocument, SpaceError, SpaceHost,
    SpaceHostResolver, SpaceSyncEngine, StaticDidResolver, classify_authorize_space_sync_error,
    decapsulate_p256, did_document_url, extract_authority_endpoints, generate_p256_keypair,
    mint_credential_token, mint_delegation_token, parse_accept_signature, parse_space_ref,
    sign_commit_mac, sign_record_mac, write_star_repo,
};
use url::Url;

fn block_on<F: Future>(fut: F) -> F::Output {
    let waker = Waker::noop().clone();
    let mut cx = Context::from_waker(&waker);
    let mut pinned = Box::pin(fut);
    match Pin::as_mut(&mut pinned).poll(&mut cx) {
        Poll::Ready(val) => val,
        Poll::Pending => panic!("unexpected Pending in synchronous mock test future"),
    }
}

#[cfg(not(target_arch = "wasm32"))]
type RouteHandler = Box<dyn Fn(&Request<Bytes>) -> Option<Response<Bytes>> + Send + Sync>;
#[cfg(target_arch = "wasm32")]
type RouteHandler = Box<dyn Fn(&Request<Bytes>) -> Option<Response<Bytes>>>;

#[derive(Default)]
struct ScriptedTransport {
    routes: Mutex<Vec<RouteHandler>>,
}

impl ScriptedTransport {
    fn push<F>(&self, handler: F)
    where
        F: Fn(&Request<Bytes>) -> Option<Response<Bytes>>
            + petrel::rt::MaybeSend
            + petrel::rt::MaybeSync
            + 'static,
    {
        self.routes.lock().unwrap().push(Box::new(handler));
    }
}

impl HttpTransport for ScriptedTransport {
    fn send(
        &self,
        request: Request<Bytes>,
        options: &SendOptions,
    ) -> impl Future<Output = Result<Response<Bytes>, TransportError>> + petrel::rt::MaybeSend {
        let limit = options.max_response_bytes.unwrap_or(10 * 1024 * 1024);
        let result = {
            let guard = self.routes.lock().unwrap();
            let mut matched = None;
            for handler in guard.iter().rev() {
                if let Some(resp) = handler(&request) {
                    matched = Some(resp);
                    break;
                }
            }
            match matched {
                Some(resp) if resp.body().len() as u64 > limit => {
                    Err(TransportError::Other(format!(
                        "response {} bytes exceeds max_response_bytes {limit}",
                        resp.body().len()
                    )))
                }
                Some(resp) => Ok(resp),
                None => Err(TransportError::Other(format!(
                    "unhandled mock request: {} {}",
                    request.method(),
                    request.uri()
                ))),
            }
        };
        std::future::ready(result)
    }
}

struct LocalMinter {
    reader_did: Did,
    reader_kp: SigningKeyPair,
    host_did: Did,
    now: i64,
}

impl petrel_spaces::DelegationMinter for LocalMinter {
    fn get_delegation_token<'a>(
        &'a self,
        space: &'a SpaceRef,
    ) -> petrel_spaces::BoxFuture<'a, petrel_spaces::Result<String>> {
        Box::pin(async move {
            mint_delegation_token(
                &self.reader_kp,
                &self.reader_did,
                &self.host_did,
                space,
                self.now,
                self.now + 60,
                None,
                None,
            )
        })
    }
}

fn json_resp(status: u16, body: &impl serde::Serialize) -> Response<Bytes> {
    Response::builder()
        .status(status)
        .header("content-type", "application/json")
        .body(Bytes::from(serde_json::to_vec(body).unwrap()))
        .unwrap()
}

#[cfg_attr(target_arch = "wasm32", wasm_bindgen_test::wasm_bindgen_test)]
#[allow(clippy::too_many_lines)]
#[test]
fn host_resolver_did_document_urls_and_jwk_kem_extraction() {
    let plc_base = Url::parse("https://plc.directory").unwrap();

    let plc_did = Did::parse("did:plc:ewvi7nxzyoun6zhxrhs64oiz").unwrap();
    assert_eq!(
        did_document_url(&plc_did, &plc_base, false)
            .unwrap()
            .as_str(),
        "https://plc.directory/did:plc:ewvi7nxzyoun6zhxrhs64oiz"
    );

    let web_did = Did::parse("did:web:space.example.com").unwrap();
    assert_eq!(
        did_document_url(&web_did, &plc_base, false)
            .unwrap()
            .as_str(),
        "https://space.example.com/.well-known/did.json"
    );

    // Subpaths and non-localhost ports in did:web must be rejected
    let path_did = Did::parse("did:web:example.com:users:alice").unwrap();
    assert!(did_document_url(&path_did, &plc_base, false).is_err());
    let port_did = Did::parse("did:web:example.com%3A8443").unwrap();
    assert!(did_document_url(&port_did, &plc_base, false).is_err());

    // JWK #atproto signing + #atproto_kem + #atproto_space vs #atproto_pds preference
    let kp = SigningKeyPair::generate_p256().unwrap();
    let pub_uncomp = kp.public_key().uncompressed_representation();
    let x_b64 = petrel_crypto::JWTBase64URL::encode(&pub_uncomp[1..33]);
    let y_b64 = petrel_crypto::JWTBase64URL::encode(&pub_uncomp[33..65]);
    let (_, kem_did_key) = generate_p256_keypair().unwrap();
    let kem_mb = kem_did_key.strip_prefix("did:key:").unwrap();

    let doc_json = serde_json::json!({
        "id": "did:web:space.example.com",
        "service": [
            { "id": "#atproto_pds", "type": "AtprotoPersonalDataServer", "serviceEndpoint": "https://pds.example.com" },
            { "id": "#atproto_space", "type": "AtprotoSpaceHost", "serviceEndpoint": "https://space.example.com" }
        ],
        "verificationMethod": [
            {
                "id": "did:web:space.example.com#atproto",
                "type": "JsonWebKey2020",
                "controller": "did:web:space.example.com",
                "publicKeyJwk": { "kty": "EC", "crv": "P-256", "x": x_b64, "y": y_b64 }
            },
            {
                "id": "did:web:space.example.com#atproto_kem",
                "type": "P256KeyAgreement",
                "controller": "did:web:space.example.com",
                "publicKeyMultibase": kem_mb
            }
        ]
    });
    let doc = SpaceDidDocument::from_json_bytes(&serde_json::to_vec(&doc_json).unwrap()).unwrap();
    let endpoints = extract_authority_endpoints(&doc, false).unwrap();
    assert_eq!(endpoints.service_url.as_str(), "https://pds.example.com/");
    assert_eq!(endpoints.service_type, "AtprotoPersonalDataServer");
    assert_eq!(endpoints.kem_key.as_deref(), Some(kem_did_key.as_str()));
    assert!(endpoints.signing_key.is_some());
    assert!(
        doc.service(
            "did:web:space.example.com#atproto_space",
            Some("AtprotoSpaceHost")
        )
        .is_some()
    );
    // Legacy #atproto_space still serves as fallback when #atproto_pds is absent
    let legacy_svc_doc_json = serde_json::json!({
        "id": "did:web:space.example.com",
        "service": [
            { "id": "#atproto_space", "type": "AtprotoSpaceHost", "serviceEndpoint": "https://space.example.com" }
        ]
    });
    let legacy_svc_doc =
        SpaceDidDocument::from_json_bytes(&serde_json::to_vec(&legacy_svc_doc_json).unwrap())
            .unwrap();
    let legacy_endpoints = extract_authority_endpoints(&legacy_svc_doc, false).unwrap();
    assert_eq!(
        legacy_endpoints.service_url.as_str(),
        "https://space.example.com/"
    );
    assert_eq!(legacy_endpoints.service_type, "AtprotoSpaceHost");

    // Interchangeable relative (`#atproto`) vs absolute (`<did>#atproto`) matching
    assert!(petrel_spaces::extract_signing_key(&doc, "#atproto").is_ok());
    assert!(petrel_spaces::extract_signing_key(&doc, "did:web:space.example.com#atproto").is_ok());
    assert!(matches!(
        petrel_spaces::extract_signing_key(&doc, "did:web:other.example.com#atproto"),
        Err(SpaceError::SigningKeyNotFound(_))
    ));

    let rel_doc_json = serde_json::json!({
        "id": "did:web:space.example.com",
        "service": [
            { "id": "#atproto_space", "type": "AtprotoSpaceHost", "serviceEndpoint": "https://space.example.com" }
        ],
        "verificationMethod": [
            {
                "id": "#atproto",
                "type": "JsonWebKey2020",
                "controller": "did:web:space.example.com",
                "publicKeyJwk": { "kty": "EC", "crv": "P-256", "x": x_b64, "y": y_b64 }
            }
        ]
    });
    let rel_doc =
        SpaceDidDocument::from_json_bytes(&serde_json::to_vec(&rel_doc_json).unwrap()).unwrap();
    assert!(petrel_spaces::extract_signing_key(&rel_doc, "#atproto").is_ok());
    assert!(
        petrel_spaces::extract_signing_key(&rel_doc, "did:web:space.example.com#atproto").is_ok()
    );
    assert!(matches!(
        petrel_spaces::extract_signing_key(&rel_doc, "did:web:other.example.com#atproto"),
        Err(SpaceError::SigningKeyNotFound(_))
    ));

    let foreign_doc_json = serde_json::json!({
        "id": "did:web:space.example.com",
        "verificationMethod": [
            {
                "id": "did:web:other.example.com#atproto",
                "type": "JsonWebKey2020",
                "controller": "did:web:other.example.com",
                "publicKeyJwk": { "kty": "EC", "crv": "P-256", "x": x_b64, "y": y_b64 }
            }
        ]
    });
    let foreign_doc =
        SpaceDidDocument::from_json_bytes(&serde_json::to_vec(&foreign_doc_json).unwrap()).unwrap();
    assert!(matches!(
        petrel_spaces::extract_signing_key(&foreign_doc, "#atproto"),
        Err(SpaceError::SigningKeyNotFound(_))
    ));
    assert!(matches!(
        petrel_spaces::extract_signing_key(&foreign_doc, "did:web:space.example.com#atproto"),
        Err(SpaceError::SigningKeyNotFound(_))
    ));
}

#[cfg_attr(target_arch = "wasm32", wasm_bindgen_test::wasm_bindgen_test)]
#[test]
fn credential_manager_refresh_deadline_revocation_and_error_classification() {
    let space =
        parse_space_ref("at:space/did:web:ds.catbird.blue/blue.catbird.mlsChat/3l2aaaaaaaaaa")
            .unwrap();
    let host_did = Did::parse("did:web:ds.catbird.blue").unwrap();
    let host_kp = SigningKeyPair::generate_p256().unwrap();
    let proof_kp = SigningKeyPair::generate_p256().unwrap();

    // refreshDeadline formula: min(exp - 30, iat + (exp - iat) / 2)
    let jwt_900 = mint_credential_token(
        &host_kp,
        &host_did,
        &space,
        &proof_kp.did_key().unwrap(),
        1000,
        1900,
        Some("jti-a"),
        None,
    )
    .unwrap();
    let cred_900 =
        SpaceCredential::from_issued_jwt(jwt_900, proof_kp.clone(), &space, None).unwrap();
    assert_eq!(cred_900.refresh_deadline(), 1450);

    let jwt_40 = mint_credential_token(
        &host_kp,
        &host_did,
        &space,
        &proof_kp.did_key().unwrap(),
        1000,
        1040,
        Some("jti-b"),
        None,
    )
    .unwrap();
    let cred_40 = SpaceCredential::from_issued_jwt(jwt_40, proof_kp.clone(), &space, None).unwrap();
    assert_eq!(cred_40.refresh_deadline(), 1010);

    // authorizeSpaceSync error classification
    assert!(matches!(
        classify_authorize_space_sync_error(&space, 410, br#"{"error":"SpaceDeleted"}"#),
        SpaceError::SpaceDeleted(_)
    ));
    assert!(matches!(
        classify_authorize_space_sync_error(&space, 404, br#"{"error":"SpaceNotFound"}"#),
        SpaceError::SpaceNotFound(_)
    ));
    assert!(matches!(
        classify_authorize_space_sync_error(&space, 403, br#"{"error":"NotAuthorized"}"#),
        SpaceError::AuthorizationRefused { .. }
    ));
    assert!(matches!(
        classify_authorize_space_sync_error(&space, 401, br#"{"error":"InvalidToken"}"#),
        SpaceError::TokenRejected { .. }
    ));
    assert!(matches!(
        classify_authorize_space_sync_error(&space, 429, b""),
        SpaceError::TooManyRequests { .. }
    ));
}

#[cfg_attr(target_arch = "wasm32", wasm_bindgen_test::wasm_bindgen_test)]
#[test]
fn credential_manager_single_flight_and_invalidation_during_exchange() {
    struct CountingExchanger {
        host_did: Did,
        host_kp: SigningKeyPair,
        calls: std::sync::atomic::AtomicUsize,
        invalidate_during:
            Mutex<Option<(Arc<SpaceCredentialManager<CountingExchanger>>, SpaceRef)>>,
    }
    impl CredentialExchanger for CountingExchanger {
        fn exchange<'a>(
            &'a self,
            space: &'a SpaceRef,
            proof_key: &'a SigningKeyPair,
            now: i64,
        ) -> petrel_spaces::BoxFuture<'a, petrel_spaces::Result<SpaceCredential>> {
            Box::pin(async move {
                self.calls.fetch_add(1, std::sync::atomic::Ordering::SeqCst);
                if let Some((mgr, target)) = self.invalidate_during.lock().unwrap().take() {
                    mgr.invalidate(&target);
                }
                let jwt = mint_credential_token(
                    &self.host_kp,
                    &self.host_did,
                    space,
                    &proof_key.did_key()?,
                    now,
                    now + 600,
                    None,
                    None,
                )?;
                SpaceCredential::from_issued_jwt(jwt, proof_key.clone(), space, None)
            })
        }
    }

    let space =
        parse_space_ref("at:space/did:web:ds.catbird.blue/blue.catbird.mlsChat/3l2aaaaaaaaaa")
            .unwrap();
    let exchanger = Arc::new(CountingExchanger {
        host_did: Did::parse("did:web:ds.catbird.blue").unwrap(),
        host_kp: SigningKeyPair::generate_p256().unwrap(),
        calls: std::sync::atomic::AtomicUsize::new(0),
        invalidate_during: Mutex::new(None),
    });
    let mgr = Arc::new(SpaceCredentialManager::new(exchanger.clone()));
    let now = 1_800_000_000i64;

    // Two fetches in a row: second hits cache (1 exchange call)
    let c1 = block_on(mgr.credential(&space, false, now)).unwrap();
    let c2 = block_on(mgr.credential(&space, false, now + 10)).unwrap();
    assert_eq!(c1.jwt, c2.jwt);
    assert_eq!(exchanger.calls.load(std::sync::atomic::Ordering::SeqCst), 1);

    // 401 CredentialRevoked evicts cached entry
    assert!(mgr.evict_if_revoked(
        &space,
        StatusCode::UNAUTHORIZED,
        br#"{"error":"CredentialRevoked"}"#,
    ));
    let c3 = block_on(mgr.credential(&space, false, now + 10)).unwrap();
    assert_ne!(c3.jwt, c1.jwt);
    assert_eq!(exchanger.calls.load(std::sync::atomic::Ordering::SeqCst), 2);

    // Invalidation during in-flight exchange fails with InvalidationDuringExchange & does not cache
    mgr.invalidate(&space);
    *exchanger.invalidate_during.lock().unwrap() = Some((mgr.clone(), space.clone()));
    let err = block_on(mgr.credential(&space, false, now + 20)).unwrap_err();
    assert!(matches!(err, SpaceError::InvalidationDuringExchange));
    // Subsequent call must exchange fresh credential rather than reading a stale cancelled one
    let c4 = block_on(mgr.credential(&space, false, now + 20)).unwrap();
    assert_ne!(c4.jwt, c3.jwt);
}

#[cfg(not(target_arch = "wasm32"))]
#[allow(clippy::too_many_lines)]
#[tokio::test]
async fn credential_manager_true_concurrent_single_flight_coalescing() {
    struct YieldingExchanger {
        host_did: Did,
        host_kp: SigningKeyPair,
        calls: std::sync::atomic::AtomicUsize,
    }
    impl CredentialExchanger for YieldingExchanger {
        fn exchange<'a>(
            &'a self,
            space: &'a SpaceRef,
            proof_key: &'a SigningKeyPair,
            now: i64,
        ) -> petrel_spaces::BoxFuture<'a, petrel_spaces::Result<SpaceCredential>> {
            Box::pin(async move {
                tokio::time::sleep(std::time::Duration::from_millis(25)).await;
                self.calls.fetch_add(1, std::sync::atomic::Ordering::SeqCst);
                let jwt = mint_credential_token(
                    &self.host_kp,
                    &self.host_did,
                    space,
                    &proof_key.did_key()?,
                    now,
                    now + 600,
                    None,
                    None,
                )?;
                SpaceCredential::from_issued_jwt(jwt, proof_key.clone(), space, None)
            })
        }
    }

    let space =
        parse_space_ref("at:space/did:web:ds.catbird.blue/blue.catbird.mlsChat/3l2aaaaaaaaaa")
            .unwrap();
    let exchanger = Arc::new(YieldingExchanger {
        host_did: Did::parse("did:web:ds.catbird.blue").unwrap(),
        host_kp: SigningKeyPair::generate_p256().unwrap(),
        calls: std::sync::atomic::AtomicUsize::new(0),
    });
    let mgr = Arc::new(SpaceCredentialManager::new(exchanger.clone()));
    let now = 1_800_000_000i64;
    let (r1, r2, r3) = tokio::join!(
        mgr.credential(&space, false, now),
        mgr.credential(&space, false, now),
        mgr.credential(&space, false, now),
    );
    let c1 = r1.unwrap();
    assert_eq!(c1.jwt, r2.unwrap().jwt);
    assert_eq!(c1.jwt, r3.unwrap().jwt);
    assert_eq!(exchanger.calls.load(std::sync::atomic::Ordering::SeqCst), 1);
}

struct EchoRegistrationConfirmer;

impl petrel_spaces::RegistrationConfirmer for EchoRegistrationConfirmer {
    fn confirm<'a>(
        &'a self,
        _endpoint: &'a Url,
        input: &'a petrel_api::generated::com::atproto::space::confirm_registration::Input,
    ) -> petrel_spaces::BoxFuture<'a, petrel_spaces::Result<ConfirmRegistrationOutput>> {
        Box::pin(async move { Ok(ConfirmRegistrationOutput::new(input.challenge.clone())) })
    }
}

#[cfg_attr(target_arch = "wasm32", wasm_bindgen_test::wasm_bindgen_test)]
#[cfg_attr(target_arch = "wasm32", allow(clippy::arc_with_non_send_sync))]
#[allow(clippy::too_many_lines)]
#[test]
fn end_to_end_space_host_and_sync_engine_full_lifecycle() {
    let now = 1_800_000_000i64;
    let space =
        parse_space_ref("at:space/did:web:host.example.com/blue.catbird.mlsChat/3l2aaaaaaaaaa")
            .unwrap();
    let host_did = Did::parse("did:web:host.example.com").unwrap();
    let writer_did = Did::parse("did:plc:writer111111111111111111").unwrap();
    let reader_did = Did::parse("did:plc:reader111111111111111111").unwrap();
    let pds_did = Did::parse("did:web:pds.example.com").unwrap();

    let host_kp = SigningKeyPair::generate_p256().unwrap();
    let reader_kp = SigningKeyPair::generate_p256().unwrap();
    let (pds_kem_sk, pds_kem_did_key) = generate_p256_keypair().unwrap();

    let mut static_resolver = StaticDidResolver::new();
    static_resolver.insert_keypair(&host_did, &host_kp, Some("https://host.example.com"));
    static_resolver.insert_keypair(&reader_did, &reader_kp, Some("https://pds.example.com"));

    let backend = Arc::new(InMemorySpaceHostBackend::new());
    let mut readers = HashSet::new();
    readers.insert(reader_did.clone());
    let mut writers = HashSet::new();
    writers.insert(writer_did.clone());
    backend
        .put_space(petrel_spaces::HostedSpace {
            space: space.clone(),
            policy: OutputPolicy::MemberspacePolicy(Box::new(MemberspacePolicy::new())),
            allowed_readers: readers,
            allowed_writers: writers,
            deleted: false,
        })
        .unwrap();

    let host = Arc::new(
        SpaceHost::with_in_memory_replay(
            host_did.clone(),
            host_kp.clone(),
            backend.clone(),
            Arc::new(static_resolver),
        )
        .with_registration_confirmer(Arc::new(EchoRegistrationConfirmer)),
    );

    // Prepare writer record + STAR + Commit
    let col = Nsid::parse("blue.catbird.mlsChat.message").unwrap();
    let rkey = RecordKey::parse("3l2aaaaaaaaab").unwrap();
    let mut rec_map = BTreeMap::new();
    rec_map.insert(
        "$type".to_owned(),
        Value::String("blue.catbird.mlsChat.message".to_owned()),
    );
    rec_map.insert("text".to_owned(), Value::String("hi from rust".to_owned()));
    let rec_val = Value::Object(rec_map.into());
    let rec_cbor = encode(&rec_val);
    let rec_cid = Cid::for_dag_cbor(&rec_cbor);
    let rec_path = format!("{col}/{rkey}");

    let mut set_hash = SpaceSetHash::new();
    set_hash.add(&rec_path, &rec_cid.to_string());
    let data = set_hash.digest();
    let writer_rev = Tid::parse("3l2aaaaaaaaac").unwrap();
    let star_bytes = write_star_repo(
        &space,
        &writer_did,
        &writer_rev,
        &[(rec_path.as_str(), &rec_val)],
    )
    .unwrap();

    // Host processes notifyRepoUpdate
    let space_rev_1 = backend.next_space_rev(1_800_000_000_000_000).unwrap();
    block_on(host.handle_notify_repo_update(
        &writer_did,
        &NotifyRepoUpdateInput::new(
            space.clone(),
            writer_did.clone(),
            writer_rev.clone(),
            AtBytes(data.to_vec()),
        ),
        space_rev_1.clone(),
        now,
    ))
    .unwrap();

    // Scripted HTTP transport serving host DID doc, PDS DID doc (#atproto_kem), authorizeSpaceSync,
    // listWriters, getLatestCommit, getRecord, listRepoOps, and getRepo
    let transport_impl = Arc::new(ScriptedTransport::default());
    let host_doc_json = serde_json::json!({
        "id": host_did.as_str(),
        "service": [{
            "id": "#atproto_space",
            "type": "AtprotoSpaceHost",
            "serviceEndpoint": "https://host.example.com"
        }],
        "verificationMethod": [{
            "id": format!("{host_did}#atproto"),
            "type": "Multikey",
            "controller": host_did.as_str(),
            "publicKeyMultibase": host_kp.did_key().unwrap().strip_prefix("did:key:").unwrap()
        }]
    });
    let writer_doc_json = serde_json::json!({
        "id": writer_did.as_str(),
        "service": [{
            "id": "#atproto_pds",
            "type": "AtprotoPersonalDataServer",
            "serviceEndpoint": "https://pds.example.com"
        }],
        "verificationMethod": [{
            "id": format!("{writer_did}#atproto_kem"),
            "type": "P256KeyAgreement",
            "controller": writer_did.as_str(),
            "publicKeyMultibase": pds_kem_did_key.strip_prefix("did:key:").unwrap()
        }]
    });

    let space_c = space.clone();
    let host_c = host.clone();
    let host_did_c = host_did.clone();
    let pds_did_c = pds_did.clone();
    let writer_did_c = writer_did.clone();
    let writer_rev_c = writer_rev.clone();
    let rec_val_c = rec_val.clone();
    let col_c = col.clone();
    let rkey_c = rkey.clone();
    let rec_cid_c = rec_cid.clone();
    let star_c = star_bytes.clone();
    let revoked_once = Arc::new(std::sync::atomic::AtomicBool::new(false));
    let revoked_once_c = revoked_once.clone();

    transport_impl.push(move |req| {
        let uri_str = req.uri().to_string();
        if uri_str == "https://host.example.com/.well-known/did.json" {
            return Some(json_resp(200, &host_doc_json));
        }
        if uri_str == format!("https://plc.directory/{writer_did_c}") {
            return Some(json_resp(200, &writer_doc_json));
        }
        if uri_str.contains("/xrpc/com.atproto.space.authorizeSpaceSync") {
            let input: AuthorizeSpaceSyncInput = serde_json::from_slice(req.body()).unwrap();
            let (out, reg) =
                block_on(host_c.handle_authorize_space_sync(&input, None, now)).unwrap();
            assert!(out.space_rev.is_some());
            if let Some(r) = reg {
                assert!(r.confirmed);
                let confirm_in = host_c.build_confirm_registration(&r);
                assert_eq!(confirm_in.token, r.token.as_str());
                block_on(host_c.verify_confirm_registration_response(
                    &r,
                    &ConfirmRegistrationOutput::new(r.challenge.to_string()),
                ))
                .unwrap();
            }
            return Some(json_resp(200, &out));
        }
        if uri_str.contains("/xrpc/com.atproto.space.listWriters") {
            let verified =
                block_on(host_c.verify_presentation(req.headers(), &space_c, now)).unwrap();
            assert_eq!(verified.claims.iss, host_did_c.as_str());
            assert!(verified.nonce.is_some());
            let out = block_on(host_c.handle_list_writers(&space_c, None, 100)).unwrap();
            return Some(json_resp(200, &out));
        }
        if uri_str.contains("/xrpc/com.atproto.space.getLatestCommit") {
            // Simulate one 401 CredentialRevoked on very first hit to prove transparent re-exchange!
            if !revoked_once_c.swap(true, std::sync::atomic::Ordering::SeqCst) {
                return Some(json_resp(
                    401,
                    &serde_json::json!({"error": "CredentialRevoked", "message": "rotated"}),
                ));
            }
            let accept = parse_accept_signature(
                req.headers()
                    .get("accept-signature")
                    .unwrap()
                    .to_str()
                    .unwrap(),
            )
            .unwrap();
            let secret = decapsulate_p256(&pds_kem_sk, &accept.keyid).unwrap();
            let mac = sign_commit_mac(
                &secret,
                &space_c,
                &writer_did_c,
                &writer_rev_c,
                &data,
                &accept.keyid,
            )
            .unwrap();
            let commit = Commit::new(
                1,
                writer_did_c.clone(),
                space_c.clone(),
                writer_rev_c.clone(),
                AtBytes(data.to_vec()),
            );
            let body = serde_json::to_vec(&GetLatestCommitOutput::new(commit)).unwrap();
            return Some(
                Response::builder()
                    .status(200)
                    .header("content-type", "application/json")
                    .header("atproto-space-commit", mac.covered_signature)
                    .header("signature-input", mac.signature_input)
                    .header("signature", mac.signature)
                    .body(Bytes::from(body))
                    .unwrap(),
            );
        }
        if uri_str.contains("/xrpc/com.atproto.space.getRepo") {
            let accept = parse_accept_signature(
                req.headers()
                    .get("accept-signature")
                    .unwrap()
                    .to_str()
                    .unwrap(),
            )
            .unwrap();
            let secret = decapsulate_p256(&pds_kem_sk, &accept.keyid).unwrap();
            let mac = sign_commit_mac(
                &secret,
                &space_c,
                &writer_did_c,
                &writer_rev_c,
                &data,
                &accept.keyid,
            )
            .unwrap();
            return Some(
                Response::builder()
                    .status(200)
                    .header("atproto-space-commit", mac.covered_signature)
                    .header("signature-input", mac.signature_input)
                    .header("signature", mac.signature)
                    .body(Bytes::from(star_c.clone()))
                    .unwrap(),
            );
        }
        if uri_str.contains("/xrpc/com.atproto.space.getRecord") {
            let accept = parse_accept_signature(
                req.headers()
                    .get("accept-signature")
                    .unwrap()
                    .to_str()
                    .unwrap(),
            )
            .unwrap();
            let secret = decapsulate_p256(&pds_kem_sk, &accept.keyid).unwrap();
            let rec_uri = space_c.record_uri(&writer_did_c, &col_c, &rkey_c).unwrap();
            let mac = sign_record_mac(&secret, &rec_uri, &rec_cid_c, &accept.keyid).unwrap();
            let out = GetRecordOutput::new(
                rec_uri,
                CidString::parse(rec_cid_c.to_string()).unwrap(),
                rec_val_c.clone(),
            );
            return Some(
                Response::builder()
                    .status(200)
                    .header("content-type", "application/json")
                    .header("atproto-space-record", mac.covered_signature)
                    .header("signature-input", mac.signature_input)
                    .header("signature", mac.signature)
                    .body(Bytes::from(serde_json::to_vec(&out).unwrap()))
                    .unwrap(),
            );
        }
        if uri_str.contains("/xrpc/com.atproto.space.listRepoOps") {
            let accept = parse_accept_signature(
                req.headers()
                    .get("accept-signature")
                    .unwrap()
                    .to_str()
                    .unwrap(),
            )
            .unwrap();
            let secret = decapsulate_p256(&pds_kem_sk, &accept.keyid).unwrap();
            let mac = sign_commit_mac(
                &secret,
                &space_c,
                &writer_did_c,
                &writer_rev_c,
                &data,
                &accept.keyid,
            )
            .unwrap();
            let mut op = OpEntry::new(
                writer_rev_c.clone(),
                col_c.clone(),
                rkey_c.clone(),
                Some(CidString::parse(rec_cid_c.to_string()).unwrap()),
                None,
            );
            op.value = Some(rec_val_c.clone());
            let commit = Commit::new(
                1,
                writer_did_c.clone(),
                space_c.clone(),
                writer_rev_c.clone(),
                AtBytes(data.to_vec()),
            );
            let out = ListRepoOpsOutput::new(vec![op], commit);
            return Some(
                Response::builder()
                    .status(200)
                    .header("content-type", "application/json")
                    .header("atproto-space-commit", mac.covered_signature)
                    .header("signature-input", mac.signature_input)
                    .header("signature", mac.signature)
                    .body(Bytes::from(serde_json::to_vec(&out).unwrap()))
                    .unwrap(),
            );
        }
        let _ = &pds_did_c;
        None
    });

    let transport: SharedTransport = transport_impl;
    let host_resolver = Arc::new(SpaceHostResolver::new(transport.clone()));

    let minter = Arc::new(LocalMinter {
        reader_did: reader_did.clone(),
        reader_kp,
        host_did: host_did.clone(),
        now,
    });
    let exchanger = Arc::new(
        HttpCredentialExchanger::new(transport.clone(), host_resolver.clone(), minter)
            .with_notify_endpoint(
                &Url::parse("https://syncer.example.com/notify").unwrap(),
                Some("reg-tok".into()),
            )
            .unwrap(),
    );
    let cred_mgr = Arc::new(SpaceCredentialManager::new(exchanger));
    let engine = SpaceSyncEngine::new(transport.clone(), cred_mgr.clone(), host_resolver);

    let host_url = Url::parse("https://host.example.com").unwrap();
    let pds_url = Url::parse("https://pds.example.com").unwrap();

    // 1. list_active_writers
    let active =
        block_on(engine.list_active_writers(&space, &host_url, Some(&host_did), None, now))
            .unwrap();
    assert_eq!(active.active.len(), 1);
    assert_eq!(active.active[0].repo, writer_did);

    // 2. getLatestCommit (triggers 401 CredentialRevoked once, retries cleanly)
    let latest = block_on(engine.get_latest_commit_verified(
        &space,
        &writer_did,
        &pds_url,
        Some(&pds_did),
        now,
    ))
    .unwrap();
    assert!(revoked_once.load(std::sync::atomic::Ordering::SeqCst));
    assert_eq!(latest.commit.rev, writer_rev);

    // 3. getRecord verified (MAC + Nov 24 6-part URI + DAG-CBOR CID)
    let rec_out = block_on(engine.get_record_verified(
        &space,
        &writer_did,
        &col,
        &rkey,
        &pds_url,
        Some(&pds_did),
        now,
    ))
    .unwrap();
    assert_eq!(rec_out.cid, rec_cid);

    // 4. recover_writer_repo_via_star verified
    let star_recovered = block_on(engine.recover_writer_repo_via_star(
        &space,
        &writer_did,
        &pds_url,
        Some(&pds_did),
        now,
    ))
    .unwrap();
    assert_eq!(star_recovered.records.len(), 1);
    assert_eq!(star_recovered.records[0].value, rec_val);

    // 5. sync_writer_ops_verified updates local_records + SpaceSetHash matching commit.data
    let mut local_records: BTreeMap<String, Cid> = BTreeMap::new();
    let mut local_hash = SpaceSetHash::new();
    let synced = block_on(engine.sync_writer_ops_verified(
        &space,
        &writer_did,
        &pds_url,
        Some(&pds_did),
        None,
        &mut local_records,
        &mut local_hash,
        now,
    ))
    .unwrap();
    assert_eq!(synced.set_hash_digest, data);
    assert_eq!(local_records.get(&rec_path), Some(&rec_cid));

    // 6. removeWriter & revokeCredentials notice
    let space_rev_2 = backend.next_space_rev(1_800_000_000_000_000).unwrap();
    let removed_update = block_on(host.handle_remove_writer(
        &host_did,
        &RemoveWriterInput::new(space.clone(), writer_did.clone()),
        space_rev_2,
        now,
    ))
    .unwrap();
    assert!(matches!(
        removed_update,
        Some(
            petrel_api::generated::com::atproto::space::notify_space_update::InputUpdate::RepoRemoved(
                _
            )
        )
    ));

    let notices =
        block_on(host.revoke_user_credentials_and_build_notices(&space, &reader_did)).unwrap();
    assert_eq!(notices.len(), 1);
    assert_ne!(notices[0].credentials.len(), 0);
}

#[cfg_attr(target_arch = "wasm32", wasm_bindgen_test::wasm_bindgen_test)]
#[cfg_attr(target_arch = "wasm32", allow(clippy::arc_with_non_send_sync))]
#[allow(clippy::too_many_lines)]
#[test]
fn host_tracks_space_wide_prev_space_rev_across_writers_and_removals() {
    use petrel_api::generated::com::atproto::space::notify_space_update::InputUpdate;

    let now = 1_800_000_000_i64;
    let space =
        parse_space_ref("at:space/did:web:host.example.com/blue.catbird.mlsChat/3l2aaaaaaaaab")
            .unwrap();
    let host_did = Did::parse("did:web:host.example.com").unwrap();
    let writer_a = Did::parse("did:plc:writera11111111111111111").unwrap();
    let writer_b = Did::parse("did:plc:writerb11111111111111111").unwrap();
    let host_kp = SigningKeyPair::generate_p256().unwrap();

    let mut resolver = StaticDidResolver::new();
    resolver.insert_keypair(&host_did, &host_kp, Some("https://host.example.com"));

    let backend = Arc::new(InMemorySpaceHostBackend::new());
    let mut writers = HashSet::new();
    writers.insert(writer_a.clone());
    writers.insert(writer_b.clone());
    backend
        .put_space(petrel_spaces::HostedSpace {
            space: space.clone(),
            policy: OutputPolicy::MemberspacePolicy(Box::new(MemberspacePolicy::new())),
            allowed_readers: HashSet::new(),
            allowed_writers: writers,
            deleted: false,
        })
        .unwrap();

    let host = SpaceHost::with_in_memory_replay(
        host_did.clone(),
        host_kp,
        backend.clone(),
        Arc::new(resolver),
    );

    let r1 = backend.next_space_rev(1_800_000_000_000_001).unwrap();
    let r2 = backend.next_space_rev(1_800_000_000_000_002).unwrap();
    let r3 = backend.next_space_rev(1_800_000_000_000_003).unwrap();
    let r4 = backend.next_space_rev(1_800_000_000_000_004).unwrap();
    let r5 = backend.next_space_rev(1_800_000_000_000_005).unwrap();
    let writer_rev_1 = Tid::parse("3l2aaaaaaaaac").unwrap();
    let writer_rev_2 = Tid::parse("3l2aaaaaaaaad").unwrap();
    let writer_rev_3 = Tid::parse("3l2aaaaaaaaae").unwrap();
    let empty_hash = vec![0_u8; 32];

    let u1 = block_on(host.handle_notify_repo_update(
        &writer_a,
        &NotifyRepoUpdateInput::new(
            space.clone(),
            writer_a.clone(),
            writer_rev_1.clone(),
            AtBytes(empty_hash.clone()),
        ),
        r1.clone(),
        now,
    ))
    .unwrap();
    match u1 {
        InputUpdate::RepoWrite(w) => assert_eq!(w.prev_space_rev, None),
        other => panic!("unexpected update: {other:?}"),
    }

    let u2 = block_on(host.handle_notify_repo_update(
        &writer_b,
        &NotifyRepoUpdateInput::new(
            space.clone(),
            writer_b.clone(),
            writer_rev_1,
            AtBytes(empty_hash.clone()),
        ),
        r2.clone(),
        now,
    ))
    .unwrap();
    match u2 {
        InputUpdate::RepoWrite(w) => assert_eq!(w.prev_space_rev.as_ref(), Some(&r1)),
        other => panic!("unexpected update: {other:?}"),
    }

    let u3 = block_on(host.handle_notify_repo_update(
        &writer_a,
        &NotifyRepoUpdateInput::new(
            space.clone(),
            writer_a.clone(),
            writer_rev_2,
            AtBytes(empty_hash.clone()),
        ),
        r3.clone(),
        now,
    ))
    .unwrap();
    match u3 {
        InputUpdate::RepoWrite(w) => assert_eq!(w.prev_space_rev.as_ref(), Some(&r2)),
        other => panic!("unexpected update: {other:?}"),
    }

    let u4 = block_on(host.handle_remove_writer(
        &host_did,
        &RemoveWriterInput::new(space.clone(), writer_b),
        r4.clone(),
        now,
    ))
    .unwrap();
    match u4 {
        Some(InputUpdate::RepoRemoved(rem)) => assert_eq!(rem.prev_space_rev.as_ref(), Some(&r3)),
        other => panic!("unexpected update: {other:?}"),
    }

    let u5 = block_on(host.handle_notify_repo_update(
        &writer_a.clone(),
        &NotifyRepoUpdateInput::new(space, writer_a, writer_rev_3, AtBytes(empty_hash)),
        r5,
        now,
    ))
    .unwrap();
    match u5 {
        InputUpdate::RepoWrite(w) => assert_eq!(w.prev_space_rev.as_ref(), Some(&r4)),
        other => panic!("unexpected update: {other:?}"),
    }
}

#[cfg_attr(target_arch = "wasm32", wasm_bindgen_test::wasm_bindgen_test)]
#[cfg_attr(target_arch = "wasm32", allow(clippy::arc_with_non_send_sync))]
#[allow(clippy::too_many_lines)]
#[test]
fn sync_writer_ops_verified_rolls_back_on_later_page_failure() {
    let now = 1_800_000_000_i64;
    let space =
        parse_space_ref("at:space/did:web:host.example.com/blue.catbird.mlsChat/3l2aaaaaaaaac")
            .unwrap();
    let host_did = Did::parse("did:web:host.example.com").unwrap();
    let writer_did = Did::parse("did:plc:writer222222222222222222").unwrap();
    let reader_did = Did::parse("did:plc:reader222222222222222222").unwrap();
    let pds_did = Did::parse("did:web:pds.example.com").unwrap();

    let host_kp = SigningKeyPair::generate_p256().unwrap();
    let reader_kp = SigningKeyPair::generate_p256().unwrap();
    let (pds_kem_sk, pds_kem_did_key) = generate_p256_keypair().unwrap();

    let col = Nsid::parse("blue.catbird.mlsChat.message").unwrap();
    let seed_rkey = RecordKey::parse("3l2aaaaaaaaaa").unwrap();
    let page1_rkey = RecordKey::parse("3l2aaaaaaaaab").unwrap();
    let page2_rkey = RecordKey::parse("3l2aaaaaaaaac").unwrap();

    let mut seed_map = BTreeMap::new();
    seed_map.insert("text".to_owned(), Value::String("seed".to_owned()));
    let seed_cid = Cid::for_dag_cbor(&encode(&Value::Object(seed_map.into())));
    let seed_path = format!("{col}/{seed_rkey}");

    let mut page1_map = BTreeMap::new();
    page1_map.insert("text".to_owned(), Value::String("page1".to_owned()));
    let page1_val = Value::Object(page1_map.into());
    let page1_cid = Cid::for_dag_cbor(&encode(&page1_val));

    let mut page2_map = BTreeMap::new();
    page2_map.insert("text".to_owned(), Value::String("page2".to_owned()));
    let page2_val = Value::Object(page2_map.into());
    let page2_cid = Cid::for_dag_cbor(&encode(&page2_val));

    let mut initial_records = BTreeMap::new();
    initial_records.insert(seed_path.clone(), seed_cid.clone());
    let mut initial_hash = SpaceSetHash::new();
    initial_hash.add(&seed_path, &seed_cid.to_string());
    let initial_digest = initial_hash.digest();

    let rev_p1 = Tid::parse("3l2aaaaaaaaad").unwrap();
    let rev_p2 = Tid::parse("3l2aaaaaaaaae").unwrap();
    let bogus_data = [0xEE_u8; 32];

    let transport_impl = Arc::new(ScriptedTransport::default());
    let host_doc_json = serde_json::json!({
        "id": host_did.as_str(),
        "service": [{
            "id": "#atproto_space",
            "type": "AtprotoSpaceHost",
            "serviceEndpoint": "https://host.example.com"
        }],
        "verificationMethod": [{
            "id": format!("{host_did}#atproto"),
            "type": "Multikey",
            "controller": host_did.as_str(),
            "publicKeyMultibase": host_kp.did_key().unwrap().strip_prefix("did:key:").unwrap()
        }]
    });
    let writer_doc_json = serde_json::json!({
        "id": writer_did.as_str(),
        "service": [{
            "id": "#atproto_pds",
            "type": "AtprotoPersonalDataServer",
            "serviceEndpoint": "https://pds.example.com"
        }],
        "verificationMethod": [{
            "id": format!("{writer_did}#atproto_kem"),
            "type": "P256KeyAgreement",
            "controller": writer_did.as_str(),
            "publicKeyMultibase": pds_kem_did_key.strip_prefix("did:key:").unwrap()
        }]
    });

    let space_c = space.clone();
    let host_did_c = host_did.clone();
    let host_kp_c = host_kp.clone();
    let writer_did_c = writer_did.clone();
    let col_c = col.clone();
    let fail_with_bad_mac = Arc::new(std::sync::atomic::AtomicBool::new(false));
    let fail_with_bad_mac_c = fail_with_bad_mac.clone();

    transport_impl.push(move |req| {
        let uri_str = req.uri().to_string();
        if uri_str == "https://host.example.com/.well-known/did.json" {
            return Some(json_resp(200, &host_doc_json));
        }
        if uri_str == format!("https://plc.directory/{writer_did_c}") {
            return Some(json_resp(200, &writer_doc_json));
        }
        if uri_str.contains("/xrpc/com.atproto.space.authorizeSpaceSync") {
            let input: AuthorizeSpaceSyncInput = serde_json::from_slice(req.body()).unwrap();
            let jwt = mint_credential_token(
                &host_kp_c,
                &host_did_c,
                &space_c,
                &input.credential_key,
                now,
                now + 600,
                Some("jti-sync-rollback"),
                None,
            )
            .unwrap();
            return Some(json_resp(
                200,
                &petrel_api::generated::com::atproto::space::authorize_space_sync::Output::new(jwt),
            ));
        }
        if uri_str.contains("/xrpc/com.atproto.space.listRepoOps") {
            let accept = parse_accept_signature(
                req.headers()
                    .get("accept-signature")
                    .unwrap()
                    .to_str()
                    .unwrap(),
            )
            .unwrap();
            let secret = decapsulate_p256(&pds_kem_sk, &accept.keyid).unwrap();
            if uri_str.contains("cursor=p2") {
                if fail_with_bad_mac_c.load(std::sync::atomic::Ordering::SeqCst) {
                    return Some(
                        Response::builder()
                            .status(200)
                            .header("content-type", "application/json")
                            .body(Bytes::from_static(b"{}"))
                            .unwrap(),
                    );
                }
                let mac = sign_commit_mac(
                    &secret,
                    &space_c,
                    &writer_did_c,
                    &rev_p2,
                    &bogus_data,
                    &accept.keyid,
                )
                .unwrap();
                let mut op = OpEntry::new(
                    rev_p2.clone(),
                    col_c.clone(),
                    page2_rkey.clone(),
                    Some(CidString::parse(page2_cid.to_string()).unwrap()),
                    None,
                );
                op.value = Some(page2_val.clone());
                let commit = Commit::new(
                    1,
                    writer_did_c.clone(),
                    space_c.clone(),
                    rev_p2.clone(),
                    AtBytes(bogus_data.to_vec()),
                );
                let out = ListRepoOpsOutput::new(vec![op], commit);
                return Some(
                    Response::builder()
                        .status(200)
                        .header("content-type", "application/json")
                        .header("atproto-space-commit", mac.covered_signature)
                        .header("signature-input", mac.signature_input)
                        .header("signature", mac.signature)
                        .body(Bytes::from(serde_json::to_vec(&out).unwrap()))
                        .unwrap(),
                );
            }
            let mac = sign_commit_mac(
                &secret,
                &space_c,
                &writer_did_c,
                &rev_p1,
                &bogus_data,
                &accept.keyid,
            )
            .unwrap();
            let mut op = OpEntry::new(
                rev_p1.clone(),
                col_c.clone(),
                page1_rkey.clone(),
                Some(CidString::parse(page1_cid.to_string()).unwrap()),
                None,
            );
            op.value = Some(page1_val.clone());
            let commit = Commit::new(
                1,
                writer_did_c.clone(),
                space_c.clone(),
                rev_p1.clone(),
                AtBytes(bogus_data.to_vec()),
            );
            let mut out = ListRepoOpsOutput::new(vec![op], commit);
            out.cursor = Some("p2".to_owned());
            return Some(
                Response::builder()
                    .status(200)
                    .header("content-type", "application/json")
                    .header("atproto-space-commit", mac.covered_signature)
                    .header("signature-input", mac.signature_input)
                    .header("signature", mac.signature)
                    .body(Bytes::from(serde_json::to_vec(&out).unwrap()))
                    .unwrap(),
            );
        }
        None
    });

    let transport: SharedTransport = transport_impl;
    let host_resolver = Arc::new(SpaceHostResolver::new(transport.clone()));
    let minter = Arc::new(LocalMinter {
        reader_did,
        reader_kp,
        host_did,
        now,
    });
    let exchanger = Arc::new(HttpCredentialExchanger::new(
        transport.clone(),
        host_resolver.clone(),
        minter,
    ));
    let cred_mgr = Arc::new(SpaceCredentialManager::new(exchanger));
    let engine = SpaceSyncEngine::new(transport.clone(), cred_mgr.clone(), host_resolver);
    let pds_url = Url::parse("https://pds.example.com").unwrap();

    // Case 1: Page 1 mutates staged state; Page 2 fails final commit.data hash check.
    let mut records = initial_records.clone();
    let mut hash = initial_hash.clone();
    let err = block_on(engine.sync_writer_ops_verified(
        &space,
        &writer_did,
        &pds_url,
        Some(&pds_did),
        None,
        &mut records,
        &mut hash,
        now,
    ))
    .unwrap_err();
    assert!(matches!(err, SpaceError::DataHashMismatch { .. }));
    assert_eq!(records, initial_records);
    assert_eq!(hash.digest(), initial_digest);

    // Case 2: Page 1 mutates staged state; Page 2 fails mid-pagination header/MAC check.
    fail_with_bad_mac.store(true, std::sync::atomic::Ordering::SeqCst);
    let err2 = block_on(engine.sync_writer_ops_verified(
        &space,
        &writer_did,
        &pds_url,
        Some(&pds_did),
        None,
        &mut records,
        &mut hash,
        now,
    ))
    .unwrap_err();
    assert!(matches!(err2, SpaceError::MissingHeader(_)));
    assert_eq!(records, initial_records);
    assert_eq!(hash.digest(), initial_digest);
}

#[cfg_attr(target_arch = "wasm32", wasm_bindgen_test::wasm_bindgen_test)]
#[cfg_attr(target_arch = "wasm32", allow(clippy::arc_with_non_send_sync))]
#[test]
fn list_active_writers_errors_when_pagination_hits_page_limit() {
    use petrel_api::generated::com::atproto::space::{
        defs::RepoWrite,
        list_writers::{Output as ListWritersOutput, OutputRepos},
    };
    use std::sync::atomic::{AtomicUsize, Ordering};

    let now = 1_800_000_000_i64;
    let space =
        parse_space_ref("at:space/did:web:host.example.com/blue.catbird.mlsChat/3l2aaaaaaaaad")
            .unwrap();
    let host_did = Did::parse("did:web:host.example.com").unwrap();
    let writer_did = Did::parse("did:plc:writer333333333333333333").unwrap();
    let reader_did = Did::parse("did:plc:reader333333333333333333").unwrap();

    let host_kp = SigningKeyPair::generate_p256().unwrap();
    let reader_kp = SigningKeyPair::generate_p256().unwrap();
    let host_doc_json = serde_json::json!({
        "id": host_did.as_str(),
        "service": [{
            "id": "#atproto_space",
            "type": "AtprotoSpaceHost",
            "serviceEndpoint": "https://host.example.com"
        }],
        "verificationMethod": [{
            "id": format!("{host_did}#atproto"),
            "type": "Multikey",
            "controller": host_did.as_str(),
            "publicKeyMultibase": host_kp.did_key().unwrap().strip_prefix("did:key:").unwrap()
        }]
    });

    let page_counter = Arc::new(AtomicUsize::new(0));
    let page_counter_c = page_counter.clone();
    let space_c = space.clone();
    let host_did_c = host_did.clone();
    let host_kp_c = host_kp.clone();
    let writer_did_c = writer_did.clone();
    let writer_rev = Tid::parse("3l2aaaaaaaaae").unwrap();
    let space_rev = Tid::parse("3l2aaaaaaaaaf").unwrap();

    let transport_impl = Arc::new(ScriptedTransport::default());
    transport_impl.push(move |req| {
        let uri_str = req.uri().to_string();
        if uri_str == "https://host.example.com/.well-known/did.json" {
            return Some(json_resp(200, &host_doc_json));
        }
        if uri_str.contains("/xrpc/com.atproto.space.authorizeSpaceSync") {
            let input: AuthorizeSpaceSyncInput = serde_json::from_slice(req.body()).unwrap();
            let jwt = mint_credential_token(
                &host_kp_c,
                &host_did_c,
                &space_c,
                &input.credential_key,
                now,
                now + 600,
                Some("jti-listwriters-limit"),
                None,
            )
            .unwrap();
            return Some(json_resp(
                200,
                &petrel_api::generated::com::atproto::space::authorize_space_sync::Output::new(jwt),
            ));
        }
        if uri_str.contains("/xrpc/com.atproto.space.listWriters") {
            let n = page_counter_c.fetch_add(1, Ordering::SeqCst);
            let out = ListWritersOutput {
                repos: vec![OutputRepos::RepoWrite(Box::new(RepoWrite::new(
                    writer_did_c.clone(),
                    writer_rev.clone(),
                    AtBytes(vec![0_u8; 32]),
                    space_rev.clone(),
                )))],
                cursor: Some(format!("cur-{n}")),
            };
            return Some(json_resp(200, &out));
        }
        None
    });

    let transport: SharedTransport = transport_impl;
    let host_resolver = Arc::new(SpaceHostResolver::new(transport.clone()));
    let minter = Arc::new(LocalMinter {
        reader_did,
        reader_kp,
        host_did: host_did.clone(),
        now,
    });
    let exchanger = Arc::new(HttpCredentialExchanger::new(
        transport.clone(),
        host_resolver.clone(),
        minter,
    ));
    let cred_mgr = Arc::new(SpaceCredentialManager::new(exchanger));
    let engine = SpaceSyncEngine::new(transport.clone(), cred_mgr.clone(), host_resolver);
    let host_url = Url::parse("https://host.example.com").unwrap();

    let err = block_on(engine.list_active_writers(&space, &host_url, Some(&host_did), None, now))
        .unwrap_err();
    assert!(matches!(err, SpaceError::MalformedPayload(_)));
    assert_eq!(page_counter.load(Ordering::SeqCst), 1000);
}

#[cfg_attr(target_arch = "wasm32", wasm_bindgen_test::wasm_bindgen_test)]
#[cfg_attr(target_arch = "wasm32", allow(clippy::arc_with_non_send_sync))]
#[allow(clippy::too_many_lines)]
#[test]
fn host_rejects_stale_and_duplicate_notify_repo_update() {
    use petrel_api::generated::com::atproto::space::{
        list_writers::OutputRepos, notify_space_update::InputUpdate,
    };

    let space =
        parse_space_ref("at:space/did:web:host.example.com/blue.catbird.mlsChat/3l2aaaaaaaaae")
            .unwrap();
    let host_did = Did::parse("did:web:host.example.com").unwrap();
    let writer = Did::parse("did:plc:writer444444444444444444").unwrap();
    let host_kp = SigningKeyPair::generate_p256().unwrap();

    let mut resolver = StaticDidResolver::new();
    resolver.insert_keypair(&host_did, &host_kp, Some("https://host.example.com"));

    let backend = Arc::new(InMemorySpaceHostBackend::new());
    let mut writers = HashSet::new();
    writers.insert(writer.clone());
    backend
        .put_space(petrel_spaces::HostedSpace {
            space: space.clone(),
            policy: OutputPolicy::MemberspacePolicy(Box::new(MemberspacePolicy::new())),
            allowed_readers: HashSet::new(),
            allowed_writers: writers,
            deleted: false,
        })
        .unwrap();

    let host =
        SpaceHost::with_in_memory_replay(host_did, host_kp, backend.clone(), Arc::new(resolver));

    let rev_old = Tid::parse("3l2aaaaaaaaaa").unwrap();
    let rev_cur = Tid::parse("3l2aaaaaaaaab").unwrap();
    let rev_new = Tid::parse("3l2aaaaaaaaac").unwrap();

    let s1 = backend.next_space_rev(1_800_000_000_000_010).unwrap();
    let s2 = backend.next_space_rev(1_800_000_000_000_020).unwrap();
    let s3 = backend.next_space_rev(1_800_000_000_000_030).unwrap();
    let s4 = backend.next_space_rev(1_800_000_000_000_040).unwrap();

    let data_cur = vec![0x22_u8; 32];
    let data_stale = vec![0x11_u8; 32];
    let data_dup = vec![0x99_u8; 32];
    let data_new = vec![0x33_u8; 32];

    let now = 1_800_000_000_i64;
    let ok1 = block_on(host.handle_notify_repo_update(
        &writer,
        &NotifyRepoUpdateInput::new(
            space.clone(),
            writer.clone(),
            rev_cur.clone(),
            AtBytes(data_cur.clone()),
        ),
        s1.clone(),
        now,
    ))
    .unwrap();
    match ok1 {
        InputUpdate::RepoWrite(w) => assert_eq!(w.prev_space_rev, None),
        other => panic!("unexpected update: {other:?}"),
    }

    // Stale (older) repo_rev must fail without mutating state or advancing latest_space_rev.
    let stale_err = block_on(host.handle_notify_repo_update(
        &writer,
        &NotifyRepoUpdateInput::new(space.clone(), writer.clone(), rev_old, AtBytes(data_stale)),
        s2,
        now,
    ))
    .unwrap_err();
    assert!(matches!(
        stale_err,
        SpaceError::Xrpc {
            status: 409,
            ref error,
            ..
        } if error == "StaleRepoRev"
    ));

    // Duplicate repo_rev must also be rejected without publishing a new space_rev.
    let dup_err = block_on(host.handle_notify_repo_update(
        &writer,
        &NotifyRepoUpdateInput::new(
            space.clone(),
            writer.clone(),
            rev_cur.clone(),
            AtBytes(data_dup),
        ),
        s3,
        now,
    ))
    .unwrap_err();
    assert!(matches!(
        dup_err,
        SpaceError::Xrpc {
            status: 409,
            ref error,
            ..
        } if error == "StaleRepoRev"
    ));

    let listed = block_on(host.handle_list_writers(&space, None, 10)).unwrap();
    assert_eq!(listed.repos.len(), 1);
    match &listed.repos[0] {
        OutputRepos::RepoWrite(w) => {
            assert_eq!(w.repo_rev, rev_cur);
            assert_eq!(w.data.0, data_cur);
            assert_eq!(w.space_rev, s1);
        }
        other => panic!("unexpected listed writer state: {other:?}"),
    }

    // Subsequent newer repo_rev still links prev_space_rev directly to s1.
    let ok2 = block_on(host.handle_notify_repo_update(
        &writer.clone(),
        &NotifyRepoUpdateInput::new(space, writer, rev_new, AtBytes(data_new)),
        s4,
        now,
    ))
    .unwrap();
    match ok2 {
        InputUpdate::RepoWrite(w) => assert_eq!(w.prev_space_rev.as_ref(), Some(&s1)),
        other => panic!("unexpected update: {other:?}"),
    }
}

#[cfg_attr(target_arch = "wasm32", wasm_bindgen_test::wasm_bindgen_test)]
#[cfg_attr(target_arch = "wasm32", allow(clippy::arc_with_non_send_sync))]
#[allow(clippy::too_many_lines)]
#[test]
fn recover_writer_repo_via_star_propagates_max_archive_bytes_above_10mib() {
    let now = 1_800_000_000_i64;
    let space =
        parse_space_ref("at:space/did:web:host.example.com/blue.catbird.mlsChat/3l2aaaaaaaaaf")
            .unwrap();
    let host_did = Did::parse("did:web:host.example.com").unwrap();
    let writer_did = Did::parse("did:plc:writer555555555555555555").unwrap();
    let reader_did = Did::parse("did:plc:reader555555555555555555").unwrap();
    let pds_did = Did::parse("did:web:pds.example.com").unwrap();

    let host_kp = SigningKeyPair::generate_p256().unwrap();
    let reader_kp = SigningKeyPair::generate_p256().unwrap();
    let (pds_kem_sk, pds_kem_did_key) = generate_p256_keypair().unwrap();

    // Build a valid STAR archive > 10 MiB (12 records x ~920 KiB ~= 11 MiB).
    let col = Nsid::parse("blue.catbird.mlsChat.message").unwrap();
    let payload = "x".repeat(920 * 1024);
    let mut records_owned: Vec<(String, Value)> = Vec::with_capacity(12);
    let mut set_hash = SpaceSetHash::new();
    for idx in 0_u8..12 {
        let suffix = char::from(b'a' + idx);
        let rkey = RecordKey::parse(format!("3l2aaaaaaaaa{suffix}")).unwrap();
        let mut map = BTreeMap::new();
        map.insert(
            "$type".to_owned(),
            Value::String("blue.catbird.mlsChat.message".to_owned()),
        );
        map.insert("body".to_owned(), Value::String(payload.clone()));
        let val = Value::Object(map.into());
        let cid = Cid::for_dag_cbor(&encode(&val));
        let path = format!("{col}/{rkey}");
        set_hash.add(&path, &cid.to_string());
        records_owned.push((path, val));
    }
    let record_refs: Vec<(&str, &Value)> =
        records_owned.iter().map(|(p, v)| (p.as_str(), v)).collect();
    let writer_rev = Tid::parse("3l2aaaaaaaaag").unwrap();
    let star_bytes = write_star_repo(&space, &writer_did, &writer_rev, &record_refs).unwrap();
    assert!(
        star_bytes.len() > 10 * 1024 * 1024,
        "test STAR archive must exceed default 10 MiB transport cap"
    );
    let data = set_hash.digest();

    let host_doc_json = serde_json::json!({
        "id": host_did.as_str(),
        "service": [{
            "id": "#atproto_space",
            "type": "AtprotoSpaceHost",
            "serviceEndpoint": "https://host.example.com"
        }],
        "verificationMethod": [{
            "id": format!("{host_did}#atproto"),
            "type": "Multikey",
            "controller": host_did.as_str(),
            "publicKeyMultibase": host_kp.did_key().unwrap().strip_prefix("did:key:").unwrap()
        }]
    });
    let writer_doc_json = serde_json::json!({
        "id": writer_did.as_str(),
        "service": [{
            "id": "#atproto_pds",
            "type": "AtprotoPersonalDataServer",
            "serviceEndpoint": "https://pds.example.com"
        }],
        "verificationMethod": [{
            "id": format!("{writer_did}#atproto_kem"),
            "type": "P256KeyAgreement",
            "controller": writer_did.as_str(),
            "publicKeyMultibase": pds_kem_did_key.strip_prefix("did:key:").unwrap()
        }]
    });

    let space_c = space.clone();
    let host_did_c = host_did.clone();
    let host_kp_c = host_kp.clone();
    let writer_did_c = writer_did.clone();
    let star_c = Arc::new(Bytes::from(star_bytes));

    let transport_impl = Arc::new(ScriptedTransport::default());
    transport_impl.push(move |req| {
        let uri_str = req.uri().to_string();
        if uri_str == "https://host.example.com/.well-known/did.json" {
            return Some(json_resp(200, &host_doc_json));
        }
        if uri_str == format!("https://plc.directory/{writer_did_c}") {
            return Some(json_resp(200, &writer_doc_json));
        }
        if uri_str.contains("/xrpc/com.atproto.space.authorizeSpaceSync") {
            let input: AuthorizeSpaceSyncInput = serde_json::from_slice(req.body()).unwrap();
            let jwt = mint_credential_token(
                &host_kp_c,
                &host_did_c,
                &space_c,
                &input.credential_key,
                now,
                now + 600,
                Some("jti-large-star"),
                None,
            )
            .unwrap();
            return Some(json_resp(
                200,
                &petrel_api::generated::com::atproto::space::authorize_space_sync::Output::new(jwt),
            ));
        }
        if uri_str.contains("/xrpc/com.atproto.space.getRepo") {
            let accept = parse_accept_signature(
                req.headers()
                    .get("accept-signature")
                    .unwrap()
                    .to_str()
                    .unwrap(),
            )
            .unwrap();
            let secret = decapsulate_p256(&pds_kem_sk, &accept.keyid).unwrap();
            let mac = sign_commit_mac(
                &secret,
                &space_c,
                &writer_did_c,
                &writer_rev,
                &data,
                &accept.keyid,
            )
            .unwrap();
            return Some(
                Response::builder()
                    .status(200)
                    .header("atproto-space-commit", mac.covered_signature)
                    .header("signature-input", mac.signature_input)
                    .header("signature", mac.signature)
                    .body((*star_c).clone())
                    .unwrap(),
            );
        }
        None
    });

    let transport: SharedTransport = transport_impl;
    let host_resolver = Arc::new(SpaceHostResolver::new(transport.clone()));
    let minter = Arc::new(LocalMinter {
        reader_did,
        reader_kp,
        host_did,
        now,
    });
    let exchanger = Arc::new(HttpCredentialExchanger::new(
        transport.clone(),
        host_resolver.clone(),
        minter,
    ));
    let cred_mgr =
        Arc::new(SpaceCredentialManager::new(exchanger).with_max_archive_bytes(16 * 1024 * 1024));
    let engine = SpaceSyncEngine::new(transport.clone(), cred_mgr.clone(), host_resolver);
    let pds_url = Url::parse("https://pds.example.com").unwrap();

    let recovered = block_on(engine.recover_writer_repo_via_star(
        &space,
        &writer_did,
        &pds_url,
        Some(&pds_did),
        now,
    ))
    .unwrap();
    assert_eq!(recovered.records.len(), 12);
}

#[cfg_attr(target_arch = "wasm32", wasm_bindgen_test::wasm_bindgen_test)]
#[cfg_attr(target_arch = "wasm32", allow(clippy::arc_with_non_send_sync))]
#[allow(clippy::too_many_lines)]
#[test]
fn sync_engine_uses_writer_did_for_audience_and_kem_and_retries_once_on_mac_mismatch() {
    use petrel_spaces::verify_credential_request;
    use std::sync::atomic::{AtomicBool, AtomicUsize, Ordering};

    let now = 1_800_000_000_i64;
    let space =
        parse_space_ref("at:space/did:web:host.example.com/blue.catbird.mlsChat/3l2aaaaaaaaag")
            .unwrap();
    let host_did = Did::parse("did:web:host.example.com").unwrap();
    let writer_did = Did::parse("did:plc:writer666666666666666666").unwrap();
    let reader_did = Did::parse("did:plc:reader666666666666666666").unwrap();
    let pds_did = Did::parse("did:web:pds.example.com").unwrap();

    let host_kp = SigningKeyPair::generate_p256().unwrap();
    let reader_kp = SigningKeyPair::generate_p256().unwrap();
    let (_old_kem_sk, old_kem_did_key) = generate_p256_keypair().unwrap();
    let (new_kem_sk, new_kem_did_key) = generate_p256_keypair().unwrap();
    let (rogue_kem_sk, _) = generate_p256_keypair().unwrap();
    let (_decoy_pds_sk, decoy_pds_did_key) = generate_p256_keypair().unwrap();

    let mut did_resolver = StaticDidResolver::new();
    did_resolver.insert_keypair(&host_did, &host_kp, Some("https://host.example.com"));
    let did_resolver = Arc::new(did_resolver);

    let host_doc_json = serde_json::json!({
        "id": host_did.as_str(),
        "service": [{
            "id": "#atproto_space",
            "type": "AtprotoSpaceHost",
            "serviceEndpoint": "https://host.example.com"
        }],
        "verificationMethod": [{
            "id": format!("{host_did}#atproto"),
            "type": "Multikey",
            "controller": host_did.as_str(),
            "publicKeyMultibase": host_kp.did_key().unwrap().strip_prefix("did:key:").unwrap()
        }]
    });
    let pds_doc_json = serde_json::json!({
        "id": pds_did.as_str(),
        "verificationMethod": [{
            "id": format!("{pds_did}#atproto_kem"),
            "type": "P256KeyAgreement",
            "controller": pds_did.as_str(),
            "publicKeyMultibase": decoy_pds_did_key.strip_prefix("did:key:").unwrap()
        }]
    });
    let writer_doc_with_key = |kem_did_key: &str| {
        serde_json::json!({
            "id": writer_did.as_str(),
            "service": [{
                "id": "#atproto_pds",
                "type": "AtprotoPersonalDataServer",
                "serviceEndpoint": "https://pds.example.com"
            }],
            "verificationMethod": [{
                "id": format!("{writer_did}#atproto_kem"),
                "type": "P256KeyAgreement",
                "controller": writer_did.as_str(),
                "publicKeyMultibase": kem_did_key.strip_prefix("did:key:").unwrap()
            }]
        })
    };
    let writer_doc_old = writer_doc_with_key(&old_kem_did_key);
    let writer_doc_new = writer_doc_with_key(&new_kem_did_key);

    let writer_rev = Tid::parse("3l2aaaaaaaaah").unwrap();
    let data = [0x44_u8; 32];

    let pds_doc_fetches = Arc::new(AtomicUsize::new(0));
    let writer_doc_fetches = Arc::new(AtomicUsize::new(0));
    let get_latest_hits = Arc::new(AtomicUsize::new(0));
    let use_rogue_kem = Arc::new(AtomicBool::new(false));

    let pds_doc_fetches_c = pds_doc_fetches.clone();
    let writer_doc_fetches_c = writer_doc_fetches.clone();
    let get_latest_hits_c = get_latest_hits.clone();
    let use_rogue_kem_c = use_rogue_kem.clone();
    let space_c = space.clone();
    let host_did_c = host_did.clone();
    let host_kp_c = host_kp.clone();
    let writer_did_c = writer_did.clone();
    let writer_rev_c = writer_rev.clone();
    let did_resolver_c = did_resolver.clone();

    let transport_impl = Arc::new(ScriptedTransport::default());
    transport_impl.push(move |req| {
        let uri_str = req.uri().to_string();
        if uri_str == "https://host.example.com/.well-known/did.json" {
            return Some(json_resp(200, &host_doc_json));
        }
        if uri_str == "https://pds.example.com/.well-known/did.json" {
            pds_doc_fetches_c.fetch_add(1, Ordering::SeqCst);
            return Some(json_resp(200, &pds_doc_json));
        }
        if uri_str == format!("https://plc.directory/{writer_did_c}") {
            let fetch_idx = writer_doc_fetches_c.fetch_add(1, Ordering::SeqCst);
            return if fetch_idx == 0 {
                Some(json_resp(200, &writer_doc_old))
            } else {
                Some(json_resp(200, &writer_doc_new))
            };
        }
        if uri_str.contains("/xrpc/com.atproto.space.authorizeSpaceSync") {
            let input: AuthorizeSpaceSyncInput = serde_json::from_slice(req.body()).unwrap();
            let jwt = mint_credential_token(
                &host_kp_c,
                &host_did_c,
                &space_c,
                &input.credential_key,
                now,
                now + 600,
                Some("jti-writer-aud"),
                None,
            )
            .unwrap();
            return Some(json_resp(
                200,
                &petrel_api::generated::com::atproto::space::authorize_space_sync::Output::new(jwt),
            ));
        }
        if uri_str.contains("/xrpc/com.atproto.space.getLatestCommit") {
            get_latest_hits_c.fetch_add(1, Ordering::SeqCst);

            // Audience MUST be writer_did (repo owner), never pds_did or did:web:<pds-host>.
            assert_eq!(
                req.headers()
                    .get("atproto-space-audience")
                    .and_then(|v| v.to_str().ok()),
                Some(writer_did_c.as_str())
            );
            let verified = block_on(verify_credential_request(
                req.headers(),
                writer_did_c.as_str(),
                now,
                did_resolver_c.as_ref(),
            ))
            .unwrap();
            assert_eq!(verified.audience, writer_did_c.as_str());

            let accept = parse_accept_signature(
                req.headers()
                    .get("accept-signature")
                    .unwrap()
                    .to_str()
                    .unwrap(),
            )
            .unwrap();
            let server_sk = if use_rogue_kem_c.load(Ordering::SeqCst) {
                &rogue_kem_sk
            } else {
                &new_kem_sk
            };
            let secret = decapsulate_p256(server_sk, &accept.keyid).unwrap();
            let mac = sign_commit_mac(
                &secret,
                &space_c,
                &writer_did_c,
                &writer_rev_c,
                &data,
                &accept.keyid,
            )
            .unwrap();
            let commit = Commit::new(
                1,
                writer_did_c.clone(),
                space_c.clone(),
                writer_rev_c.clone(),
                AtBytes(data.to_vec()),
            );
            let body = serde_json::to_vec(&GetLatestCommitOutput::new(commit)).unwrap();
            return Some(
                Response::builder()
                    .status(200)
                    .header("content-type", "application/json")
                    .header("atproto-space-commit", mac.covered_signature)
                    .header("signature-input", mac.signature_input)
                    .header("signature", mac.signature)
                    .body(Bytes::from(body))
                    .unwrap(),
            );
        }
        None
    });

    let transport: SharedTransport = transport_impl;
    let host_resolver = Arc::new(SpaceHostResolver::new(transport.clone()));
    let minter = Arc::new(LocalMinter {
        reader_did,
        reader_kp,
        host_did,
        now,
    });
    let exchanger = Arc::new(HttpCredentialExchanger::new(
        transport.clone(),
        host_resolver.clone(),
        minter,
    ));
    let cred_mgr = Arc::new(SpaceCredentialManager::new(exchanger));
    let engine = SpaceSyncEngine::new(transport.clone(), cred_mgr.clone(), host_resolver);
    let pds_url = Url::parse("https://pds.example.com").unwrap();

    // First attempt uses cached old_kem_did_key -> HTTP 200 MacMismatch -> refreshes writer_did KEM once -> succeeds.
    let latest = block_on(engine.get_latest_commit_verified(
        &space,
        &writer_did,
        &pds_url,
        Some(&pds_did),
        now,
    ))
    .unwrap();
    assert_eq!(latest.commit.rev, writer_rev);
    assert_eq!(pds_doc_fetches.load(Ordering::SeqCst), 0);
    assert_eq!(writer_doc_fetches.load(Ordering::SeqCst), 2);
    assert_eq!(get_latest_hits.load(Ordering::SeqCst), 2);

    // When server signs with an unrelated key immediately after a forced refresh, resolver cooldown
    // prevents DID fetch amplification (stays at 2) and sync fails with MacMismatch after retrying once.
    use_rogue_kem.store(true, Ordering::SeqCst);
    let err = block_on(engine.get_latest_commit_verified(
        &space,
        &writer_did,
        &pds_url,
        Some(&pds_did),
        now,
    ))
    .unwrap_err();
    assert!(matches!(err, SpaceError::MacMismatch));
    assert_eq!(pds_doc_fetches.load(Ordering::SeqCst), 0);
    assert_eq!(writer_doc_fetches.load(Ordering::SeqCst), 2);
    assert_eq!(get_latest_hits.load(Ordering::SeqCst), 4);

    // Without force-refresh cooldown (e.g. after cooldown window elapses), MacMismatch refreshes
    // writer_did KEM at most once per call and still stops with MacMismatch.
    let unthrottled_resolver = Arc::new(
        SpaceHostResolver::new(transport.clone())
            .with_force_refresh_cooldown(std::time::Duration::ZERO),
    );
    let unthrottled_engine = SpaceSyncEngine::new(transport, cred_mgr, unthrottled_resolver);
    let err2 = block_on(unthrottled_engine.get_latest_commit_verified(
        &space,
        &writer_did,
        &pds_url,
        Some(&pds_did),
        now,
    ))
    .unwrap_err();
    assert!(matches!(err2, SpaceError::MacMismatch));
    assert_eq!(pds_doc_fetches.load(Ordering::SeqCst), 0);
    assert_eq!(writer_doc_fetches.load(Ordering::SeqCst), 4); // 1 initial cache fill + 1 forced refresh
    assert_eq!(get_latest_hits.load(Ordering::SeqCst), 6);
}

#[cfg_attr(target_arch = "wasm32", wasm_bindgen_test::wasm_bindgen_test)]
#[cfg_attr(target_arch = "wasm32", allow(clippy::arc_with_non_send_sync))]
#[allow(clippy::too_many_lines)]
#[test]
fn host_enforces_delegation_replay_cnf_binding_presentation_nonce_and_caller_authz() {
    use http::HeaderMap;
    use petrel_spaces::{
        NotifyRegistration, mint_delegation_token_with_cnf, sign_credential_request,
        sign_credential_request_minimal,
    };

    let now = 1_800_000_000_i64;
    let host_did = Did::parse("did:web:host.example.com").unwrap();
    let other_host = Did::parse("did:web:other.example.com").unwrap();
    let space_a =
        parse_space_ref("at:space/did:web:host.example.com/blue.catbird.mlsChat/3l2aaaaaaaaaa")
            .unwrap();
    let space_b =
        parse_space_ref("at:space/did:web:host.example.com/blue.catbird.mlsChat/3l2aaaaaaaaab")
            .unwrap();
    let foreign_space =
        parse_space_ref("at:space/did:web:other.example.com/blue.catbird.mlsChat/3l2aaaaaaaaac")
            .unwrap();

    let writer = Did::parse("did:plc:writer777777777777777777").unwrap();
    let reader = Did::parse("did:plc:reader777777777777777777").unwrap();
    let outsider = Did::parse("did:plc:outsider7777777777777777").unwrap();

    let host_kp = SigningKeyPair::generate_p256().unwrap();
    let reader_kp = SigningKeyPair::generate_p256().unwrap();
    let holder_kp_1 = SigningKeyPair::generate_p256().unwrap();
    let holder_kp_2 = SigningKeyPair::generate_p256().unwrap();
    let holder_kid_1 = holder_kp_1.did_key().unwrap();
    let holder_kid_2 = holder_kp_2.did_key().unwrap();

    let mut resolver = StaticDidResolver::new();
    resolver.insert_keypair(&host_did, &host_kp, Some("https://host.example.com"));
    resolver.insert_keypair(&reader, &reader_kp, None);
    let resolver = Arc::new(resolver);

    let backend = Arc::new(InMemorySpaceHostBackend::new());
    let mut readers = HashSet::new();
    readers.insert(reader.clone());
    let mut writers = HashSet::new();
    writers.insert(writer.clone());
    for space in [&space_a, &space_b] {
        backend
            .put_space(petrel_spaces::HostedSpace {
                space: space.clone(),
                policy: OutputPolicy::MemberspacePolicy(Box::new(MemberspacePolicy::new())),
                allowed_readers: readers.clone(),
                allowed_writers: writers.clone(),
                deleted: false,
            })
            .unwrap();
    }

    let host = SpaceHost::with_in_memory_replay(
        host_did.clone(),
        host_kp.clone(),
        backend.clone(),
        resolver.clone(),
    );

    // 1. Foreign space authority rejected on authorizeSpaceSync / verify_presentation / notify / remove.
    let foreign_del = mint_delegation_token(
        &reader_kp,
        &reader,
        &other_host,
        &foreign_space,
        now,
        now + 60,
        None,
        None,
    )
    .unwrap();
    assert!(matches!(
        block_on(host.handle_authorize_space_sync(
            &AuthorizeSpaceSyncInput::new(foreign_space.clone(), holder_kid_1.clone()),
            Some(&foreign_del),
            now,
        )),
        Err(SpaceError::InvalidSubject(_))
    ));

    // 2. Delegation cnf.kid binding mismatch rejected; matching cnf.kid succeeds once and cannot replay.
    let bound_del = mint_delegation_token_with_cnf(
        &reader_kp,
        &reader,
        &host_did,
        &space_a,
        Some(&holder_kid_1),
        now,
        now + 60,
        Some("del-jti-once"),
        None,
    )
    .unwrap();
    assert!(matches!(
        block_on(host.handle_authorize_space_sync(
            &AuthorizeSpaceSyncInput::new(space_a.clone(), holder_kid_2.clone()),
            Some(&bound_del),
            now,
        )),
        Err(SpaceError::TokenRejected { .. })
    ));

    let (auth_out_1, _) = block_on(host.handle_authorize_space_sync(
        &AuthorizeSpaceSyncInput::new(space_a.clone(), holder_kid_1.clone()),
        Some(&bound_del),
        now,
    ))
    .unwrap();
    assert!(matches!(
        block_on(host.handle_authorize_space_sync(
            &AuthorizeSpaceSyncInput::new(space_a.clone(), holder_kid_1.clone()),
            Some(&bound_del),
            now,
        )),
        Err(SpaceError::TokenRejected { .. })
    ));

    // Mint second credential under holder_kp_2 for cross-holder nonce scoping test.
    let del_2 = mint_delegation_token_with_cnf(
        &reader_kp,
        &reader,
        &host_did,
        &space_a,
        Some(&holder_kid_2),
        now,
        now + 60,
        Some("del-jti-2"),
        None,
    )
    .unwrap();
    let (auth_out_2, _) = block_on(host.handle_authorize_space_sync(
        &AuthorizeSpaceSyncInput::new(space_a.clone(), holder_kid_2.clone()),
        Some(&del_2),
        now,
    ))
    .unwrap();

    // 3. Presentation omits nonce/created by default (Spec 0016 / TS / Go reuse), rejects wrong
    //    target space, scopes optional nonces per holder key, and supports opt-in nonce enforcement.
    let min_hdrs =
        sign_credential_request_minimal(&auth_out_1.credential, &holder_kp_1, host_did.as_str())
            .unwrap();
    let mut min_map = HeaderMap::new();
    min_hdrs.apply_to_header_map(&mut min_map).unwrap();
    // Minimal presentation without created/expires/nonce succeeds and may be reused repeatedly.
    block_on(host.verify_presentation(&min_map, &space_a, now)).unwrap();
    block_on(host.verify_presentation(&min_map, &space_a, now + 5)).unwrap();

    let strict_nonce_host = SpaceHost::with_in_memory_replay(
        host_did.clone(),
        host_kp.clone(),
        backend.clone(),
        resolver.clone(),
    )
    .with_require_presentation_nonce(true);
    assert!(matches!(
        block_on(strict_nonce_host.verify_presentation(&min_map, &space_a, now)),
        Err(SpaceError::MissingHeader(_))
    ));

    let hdrs_1 = sign_credential_request(
        &auth_out_1.credential,
        &holder_kp_1,
        host_did.as_str(),
        now,
        Some("shared-nonce-1"),
    )
    .unwrap();
    let mut map_1 = HeaderMap::new();
    hdrs_1.apply_to_header_map(&mut map_1).unwrap();
    assert!(matches!(
        block_on(host.verify_presentation(&map_1, &space_b, now)),
        Err(SpaceError::InvalidSubject(_))
    ));
    block_on(host.verify_presentation(&map_1, &space_a, now)).unwrap();
    assert!(matches!(
        block_on(host.verify_presentation(&map_1, &space_a, now)),
        Err(SpaceError::SignatureReplay)
    ));

    // Different holder key using the same nonce string succeeds once, then replays.
    let hdrs_2 = sign_credential_request(
        &auth_out_2.credential,
        &holder_kp_2,
        host_did.as_str(),
        now,
        Some("shared-nonce-1"),
    )
    .unwrap();
    let mut map_2 = HeaderMap::new();
    hdrs_2.apply_to_header_map(&mut map_2).unwrap();
    block_on(host.verify_presentation(&map_2, &space_a, now)).unwrap();
    assert!(matches!(
        block_on(host.verify_presentation(&map_2, &space_a, now)),
        Err(SpaceError::SignatureReplay)
    ));

    // 4. notifyRepoUpdate and removeWriter enforce caller identity, 32B commitment, and deleted-space guard.
    let s1 = backend.next_space_rev(1_800_000_000_000_100).unwrap();
    let s2 = backend.next_space_rev(1_800_000_000_000_101).unwrap();
    let s3 = backend.next_space_rev(1_800_000_000_000_102).unwrap();
    let r_rev = Tid::parse("3l2aaaaaaaaaa").unwrap();
    assert!(matches!(
        block_on(host.handle_notify_repo_update(
            &outsider,
            &NotifyRepoUpdateInput::new(
                space_a.clone(),
                writer.clone(),
                r_rev.clone(),
                AtBytes(vec![0_u8; 32]),
            ),
            s1.clone(),
            now,
        )),
        Err(SpaceError::Forbidden(_))
    ));
    assert!(matches!(
        block_on(host.handle_notify_repo_update(
            &writer,
            &NotifyRepoUpdateInput::new(
                space_a.clone(),
                writer.clone(),
                r_rev.clone(),
                AtBytes(vec![0_u8; 31]),
            ),
            s1.clone(),
            now,
        )),
        Err(SpaceError::MalformedPayload(_))
    ));
    assert!(matches!(
        block_on(host.handle_remove_writer(
            &outsider,
            &RemoveWriterInput::new(space_a.clone(), writer.clone()),
            s1.clone(),
            now,
        )),
        Err(SpaceError::Forbidden(_))
    ));
    // Non-authority self-removal by writer is forbidden (Spec 0016 / CR-03).
    assert!(matches!(
        block_on(host.handle_remove_writer(
            &writer,
            &RemoveWriterInput::new(space_a.clone(), writer.clone()),
            s1.clone(),
            now,
        )),
        Err(SpaceError::Forbidden(_))
    ));
    // Authority removing a writer that has never written is a clean no-op (no Removed row).
    assert!(
        block_on(host.handle_remove_writer(
            &host_did,
            &RemoveWriterInput::new(space_a.clone(), writer.clone()),
            s1.clone(),
            now,
        ))
        .unwrap()
        .is_none()
    );
    // After writer writes, authority removal emits RepoRemoved and a repeat removal is a no-op.
    block_on(host.handle_notify_repo_update(
        &writer,
        &NotifyRepoUpdateInput::new(
            space_a.clone(),
            writer.clone(),
            r_rev.clone(),
            AtBytes(vec![0_u8; 32]),
        ),
        s1,
        now,
    ))
    .unwrap();
    assert!(
        block_on(host.handle_remove_writer(
            &host_did,
            &RemoveWriterInput::new(space_a.clone(), writer.clone()),
            s2.clone(),
            now,
        ))
        .unwrap()
        .is_some()
    );
    assert!(
        block_on(host.handle_remove_writer(
            &host_did,
            &RemoveWriterInput::new(space_a.clone(), writer.clone()),
            s3.clone(),
            now,
        ))
        .unwrap()
        .is_none()
    );

    // Deleted space rejects both notifyRepoUpdate and removeWriter.
    backend
        .put_space(petrel_spaces::HostedSpace {
            space: space_a.clone(),
            policy: OutputPolicy::MemberspacePolicy(Box::new(MemberspacePolicy::new())),
            allowed_readers: readers,
            allowed_writers: writers,
            deleted: true,
        })
        .unwrap();
    assert!(matches!(
        block_on(host.handle_notify_repo_update(
            &writer,
            &NotifyRepoUpdateInput::new(
                space_a.clone(),
                writer.clone(),
                r_rev,
                AtBytes(vec![0_u8; 32]),
            ),
            s3.clone(),
            now,
        )),
        Err(SpaceError::SpaceDeleted(_))
    ));
    assert!(matches!(
        block_on(host.handle_remove_writer(
            &host_did,
            &RemoveWriterInput::new(space_a.clone(), writer),
            s3,
            now,
        )),
        Err(SpaceError::SpaceDeleted(_))
    ));

    // 5. Redacted Debug impls on SpaceCredential and NotifyRegistration hide secret tokens.
    let cred = SpaceCredential::from_issued_jwt(
        auth_out_1.credential.clone(),
        holder_kp_1,
        &space_a,
        None,
    )
    .unwrap();
    let cred_dbg = format!("{cred:?}");
    assert!(!cred_dbg.contains(&auth_out_1.credential));
    assert!(cred_dbg.contains("[REDACTED]"));

    let reg = NotifyRegistration {
        space: space_a,
        endpoint: "https://syncer.example.com/notify".to_owned(),
        token: "secret-notify-token".to_owned().into(),
        challenge: "secret-notify-challenge".to_owned().into(),
        confirmed: false,
        created_at: now,
    };
    let reg_dbg = format!("{reg:?}");
    assert!(!reg_dbg.contains("secret-notify-token"));
    assert!(!reg_dbg.contains("secret-notify-challenge"));
    assert!(reg_dbg.contains("[REDACTED]"));
}

#[cfg_attr(target_arch = "wasm32", wasm_bindgen_test::wasm_bindgen_test)]
#[cfg_attr(target_arch = "wasm32", allow(clippy::arc_with_non_send_sync))]
#[test]
fn resolver_throttles_force_refresh_caches_negative_and_bounds_entries() {
    use petrel_spaces::SpaceDidResolver;
    use std::sync::atomic::{AtomicUsize, Ordering};
    use std::time::Duration;

    let did_1 = Did::parse("did:plc:cache1111111111111111111").unwrap();
    let did_2 = Did::parse("did:plc:cache2222222222222222222").unwrap();
    let did_3 = Did::parse("did:plc:cache3333333333333333333").unwrap();
    let did_404 = Did::parse("did:plc:missing40444444444444444").unwrap();

    let hits = Arc::new(AtomicUsize::new(0));
    let hits_c = hits.clone();
    let transport_impl = Arc::new(ScriptedTransport::default());
    transport_impl.push(move |req| {
        hits_c.fetch_add(1, Ordering::SeqCst);
        let uri_str = req.uri().to_string();
        if let Some(did_str) = uri_str.strip_prefix("https://plc.directory/") {
            if did_str == "did:plc:missing40444444444444444" {
                return Some(Response::builder().status(404).body(Bytes::new()).unwrap());
            }
            return Some(json_resp(
                200,
                &serde_json::json!({
                    "id": did_str,
                    "service": [{
                        "id": "#atproto_space",
                        "type": "AtprotoSpaceHost",
                        "serviceEndpoint": "https://space.example.com"
                    }]
                }),
            ));
        }
        None
    });

    let transport: SharedTransport = transport_impl;
    let resolver = SpaceHostResolver::new(transport)
        .with_max_cache_entries(2)
        .with_negative_cache_ttl(Duration::from_secs(60))
        .with_force_refresh_cooldown(Duration::from_secs(60));

    // Negative cache: 404 fetched once, second !force_refresh hits negative cache, first force_refresh retries once,
    // second force_refresh within cooldown is throttled.
    assert!(matches!(
        block_on(resolver.resolve_did_document(&did_404, false)),
        Err(SpaceError::DidDocumentNotFound(_))
    ));
    assert_eq!(hits.load(Ordering::SeqCst), 1);
    assert!(matches!(
        block_on(resolver.resolve_did_document(&did_404, false)),
        Err(SpaceError::DidDocumentNotFound(_))
    ));
    assert_eq!(hits.load(Ordering::SeqCst), 1);
    assert!(matches!(
        block_on(resolver.resolve_did_document(&did_404, true)),
        Err(SpaceError::DidDocumentNotFound(_))
    ));
    assert_eq!(hits.load(Ordering::SeqCst), 2);
    assert!(matches!(
        block_on(resolver.resolve_did_document(&did_404, true)),
        Err(SpaceError::DidDocumentNotFound(_))
    ));
    assert_eq!(hits.load(Ordering::SeqCst), 2);

    // Cache bounding (max_cache_entries = 2): loading did_1, did_2, did_3 evicts oldest entries cleanly.
    block_on(resolver.resolve_did_document(&did_1, false)).unwrap();
    block_on(resolver.resolve_did_document(&did_2, false)).unwrap();
    block_on(resolver.resolve_did_document(&did_3, false)).unwrap();
    let before = hits.load(Ordering::SeqCst);
    // did_2 and did_3 are cached (0 network hits); did_1 was evicted so resolving it hits network once.
    block_on(resolver.resolve_did_document(&did_3, false)).unwrap();
    block_on(resolver.resolve_did_document(&did_2, false)).unwrap();
    assert_eq!(hits.load(Ordering::SeqCst), before);
    block_on(resolver.resolve_did_document(&did_1, false)).unwrap();
    assert_eq!(hits.load(Ordering::SeqCst), before + 1);
}

#[cfg_attr(target_arch = "wasm32", wasm_bindgen_test::wasm_bindgen_test)]
#[allow(clippy::too_many_lines)]
#[test]
fn host_rejects_non_increasing_space_rev_in_upsert_and_remove_writer() {
    let now = 1_800_000_000_i64;
    let host_did = Did::parse("did:web:host.example.com").unwrap();
    let writer_a = Did::parse("did:plc:writeraaaaaaaaaaaaaaaaaa").unwrap();
    let writer_b = Did::parse("did:plc:writerbbbbbbbbbbbbbbbbbb").unwrap();
    let space =
        parse_space_ref("at:space/did:web:host.example.com/blue.catbird.mlsChat/3l2spacerevord")
            .unwrap();

    let mut allowed_writers = HashSet::new();
    allowed_writers.insert(writer_a.clone());
    allowed_writers.insert(writer_b.clone());

    let backend = Arc::new(InMemorySpaceHostBackend::new());
    backend
        .put_space(petrel_spaces::HostedSpace {
            space: space.clone(),
            policy: OutputPolicy::MemberspacePolicy(Box::new(MemberspacePolicy::new())),
            allowed_readers: HashSet::new(),
            allowed_writers,
            deleted: false,
        })
        .unwrap();

    let host = SpaceHost::with_in_memory_replay(
        host_did.clone(),
        SigningKeyPair::generate_p256().unwrap(),
        backend.clone(),
        Arc::new(StaticDidResolver::new()),
    );

    let s1 = backend.next_space_rev(1_800_000_000_000_200).unwrap();
    let s2 = backend.next_space_rev(1_800_000_000_000_201).unwrap();
    let s3 = backend.next_space_rev(1_800_000_000_000_202).unwrap();
    let s4 = backend.next_space_rev(1_800_000_000_000_203).unwrap();
    let r_a = Tid::parse("3l2aaaaaaaaaa").unwrap();
    let r_b = Tid::parse("3l2aaaaaaaaab").unwrap();

    // Writer A commits at higher space_rev s2.
    block_on(host.handle_notify_repo_update(
        &writer_a,
        &NotifyRepoUpdateInput::new(
            space.clone(),
            writer_a.clone(),
            r_a,
            AtBytes(vec![1_u8; 32]),
        ),
        s2.clone(),
        now,
    ))
    .unwrap();

    // Out-of-order writer B commit at older s1 or equal s2 must fail with 409 StaleSpaceRev.
    for stale in [&s1, &s2] {
        let err = block_on(host.handle_notify_repo_update(
            &writer_b,
            &NotifyRepoUpdateInput::new(
                space.clone(),
                writer_b.clone(),
                r_b.clone(),
                AtBytes(vec![2_u8; 32]),
            ),
            stale.clone(),
            now,
        ))
        .unwrap_err();
        assert!(
            matches!(err, SpaceError::Xrpc { status: 409, ref error, .. } if error == "StaleSpaceRev"),
            "unexpected error for stale upsert: {err:?}"
        );
    }

    // Out-of-order remove_writer at s1 or s2 must also fail with 409 StaleSpaceRev and leave writer A intact.
    for stale in [&s1, &s2] {
        let err = block_on(host.handle_remove_writer(
            &host_did,
            &RemoveWriterInput::new(space.clone(), writer_a.clone()),
            stale.clone(),
            now,
        ))
        .unwrap_err();
        assert!(
            matches!(err, SpaceError::Xrpc { status: 409, ref error, .. } if error == "StaleSpaceRev"),
            "unexpected error for stale remove: {err:?}"
        );
    }

    let initial_list = block_on(host.handle_list_writers(&space, None, 50)).unwrap();
    assert_eq!(initial_list.repos.len(), 1);
    assert!(matches!(
        &initial_list.repos[0],
        petrel_api::generated::com::atproto::space::list_writers::OutputRepos::RepoWrite(w)
            if w.repo == writer_a
    ));
    let after_s2 = block_on(host.handle_list_writers(&space, Some(s2.as_str()), 50)).unwrap();
    assert_eq!(after_s2.repos.len(), 0);

    // Newer space_rev s3 succeeds for writer B and is visible after cursor s2.
    let u_b = block_on(host.handle_notify_repo_update(
        &writer_b,
        &NotifyRepoUpdateInput::new(
            space.clone(),
            writer_b.clone(),
            r_b,
            AtBytes(vec![2_u8; 32]),
        ),
        s3.clone(),
        now,
    ))
    .unwrap();
    assert!(matches!(
        u_b,
        petrel_api::generated::com::atproto::space::notify_space_update::InputUpdate::RepoWrite(w)
            if w.prev_space_rev.as_ref() == Some(&s2)
    ));
    let delta_after_s2 = block_on(host.handle_list_writers(&space, Some(s2.as_str()), 50)).unwrap();
    assert_eq!(delta_after_s2.repos.len(), 1);

    // Newer space_rev s4 removes writer A with prev_space_rev == Some(s3).
    let rem_a = block_on(host.handle_remove_writer(
        &host_did,
        &RemoveWriterInput::new(space.clone(), writer_a),
        s4,
        now,
    ))
    .unwrap();
    assert!(matches!(
        rem_a,
        Some(
            petrel_api::generated::com::atproto::space::notify_space_update::InputUpdate::RepoRemoved(
                r
            )
        ) if r.prev_space_rev.as_ref() == Some(&s3)
    ));
}

#[cfg(not(target_arch = "wasm32"))]
#[allow(clippy::too_many_lines)]
#[tokio::test]
async fn credential_manager_concurrent_401_revocation_preserves_in_flight_refresh_and_replacement()
{
    use std::sync::atomic::{AtomicUsize, Ordering};
    use tokio::sync::Notify;

    struct BlockingExchanger {
        host_did: Did,
        host_kp: SigningKeyPair,
        calls: AtomicUsize,
        second_started: Arc<Notify>,
        allow_second_finish: Arc<Notify>,
    }

    impl CredentialExchanger for BlockingExchanger {
        fn exchange<'a>(
            &'a self,
            space: &'a SpaceRef,
            proof_key: &'a SigningKeyPair,
            now: i64,
        ) -> petrel_spaces::BoxFuture<'a, petrel_spaces::Result<SpaceCredential>> {
            Box::pin(async move {
                let n = self.calls.fetch_add(1, Ordering::SeqCst) + 1;
                if n == 2 {
                    self.second_started.notify_one();
                    self.allow_second_finish.notified().await;
                }
                let jwt = mint_credential_token(
                    &self.host_kp,
                    &self.host_did,
                    space,
                    &proof_key.did_key()?,
                    now,
                    now + 600,
                    None,
                    None,
                )?;
                SpaceCredential::from_issued_jwt(jwt, proof_key.clone(), space, None)
            })
        }
    }

    struct ConcurrentRevokeTransport {
        revoked_cred_jwt: String,
        both_sent_cred0: Arc<tokio::sync::Barrier>,
        release_second_401: Arc<Notify>,
        second_401_sent: Arc<Notify>,
        first_401_sent: AtomicUsize,
        hits: AtomicUsize,
    }

    impl HttpTransport for ConcurrentRevokeTransport {
        fn send(
            &self,
            request: Request<Bytes>,
            _options: &SendOptions,
        ) -> impl Future<Output = Result<Response<Bytes>, TransportError>> + petrel::rt::MaybeSend
        {
            self.hits.fetch_add(1, Ordering::SeqCst);
            let auth_hdr = request
                .headers()
                .get(http::header::AUTHORIZATION)
                .and_then(|v| v.to_str().ok())
                .unwrap_or_default()
                .to_owned();
            let is_revoked = auth_hdr.contains(&self.revoked_cred_jwt);
            let both_sent = self.both_sent_cred0.clone();
            let release_second = self.release_second_401.clone();
            let second_sent = self.second_401_sent.clone();
            let which = if is_revoked {
                Some(self.first_401_sent.fetch_add(1, Ordering::SeqCst))
            } else {
                None
            };
            async move {
                if let Some(idx) = which {
                    // Wait until BOTH concurrent requests have signed with cred_0 and reached HTTP send.
                    both_sent.wait().await;
                    if idx == 1 {
                        // Hold Request 2's 401 until Request 1 has already started exchange #2.
                        release_second.notified().await;
                        second_sent.notify_one();
                    }
                    return Ok(Response::builder()
                        .status(401)
                        .header("content-type", "application/json")
                        .body(Bytes::from_static(br#"{"error":"CredentialRevoked"}"#))
                        .unwrap());
                }
                Ok(Response::builder()
                    .status(200)
                    .body(Bytes::from_static(b"ok"))
                    .unwrap())
            }
        }
    }

    let now = 1_800_000_000_i64;
    let space =
        parse_space_ref("at:space/did:web:ds.catbird.blue/blue.catbird.mlsChat/3l2conc401rev")
            .unwrap();
    let second_started = Arc::new(Notify::new());
    let allow_second_finish = Arc::new(Notify::new());
    let release_second_401 = Arc::new(Notify::new());
    let second_401_sent = Arc::new(Notify::new());
    let exchanger = Arc::new(BlockingExchanger {
        host_did: Did::parse("did:web:ds.catbird.blue").unwrap(),
        host_kp: SigningKeyPair::generate_p256().unwrap(),
        calls: AtomicUsize::new(0),
        second_started: second_started.clone(),
        allow_second_finish: allow_second_finish.clone(),
    });
    let mgr = Arc::new(SpaceCredentialManager::new(exchanger.clone()));
    let cred_0 = mgr.credential(&space, false, now).await.unwrap();

    let transport: SharedTransport = Arc::new(ConcurrentRevokeTransport {
        revoked_cred_jwt: cred_0.jwt.to_string(),
        both_sent_cred0: Arc::new(tokio::sync::Barrier::new(2)),
        release_second_401: release_second_401.clone(),
        second_401_sent: second_401_sent.clone(),
        first_401_sent: AtomicUsize::new(0),
        hits: AtomicUsize::new(0),
    });
    let url = Url::parse("https://ds.catbird.blue/xrpc/com.atproto.space.getSpace").unwrap();
    let empty_headers = http::HeaderMap::new();

    // Launch two concurrent requests both using cached cred_0.
    let mgr_1 = mgr.clone();
    let tr_1 = transport.clone();
    let sp_1 = space.clone();
    let url_1 = url.clone();
    let hdr_1 = empty_headers.clone();
    let h1 = tokio::spawn(async move {
        mgr_1
            .send_signed_request(
                &tr_1,
                &sp_1,
                http::Method::GET,
                &url_1,
                None,
                &hdr_1,
                Bytes::new(),
                now,
                None,
            )
            .await
    });
    let mgr_2 = mgr.clone();
    let tr_2 = transport.clone();
    let sp_2 = space.clone();
    let url_2 = url.clone();
    let h2 = tokio::spawn(async move {
        mgr_2
            .send_signed_request(
                &tr_2,
                &sp_2,
                http::Method::GET,
                &url_2,
                None,
                &empty_headers,
                Bytes::new(),
                now,
                None,
            )
            .await
    });

    // Wait until Request 1 gets 401, evicts cred_0, and suspends mid-flight inside exchange #2.
    tokio::time::timeout(std::time::Duration::from_secs(2), second_started.notified())
        .await
        .expect("timed out waiting for exchange #2 to start");
    // Now deliver Request 2's delayed 401 for cred_0 while exchange #2 is in flight.
    release_second_401.notify_one();
    tokio::time::timeout(
        std::time::Duration::from_secs(2),
        second_401_sent.notified(),
    )
    .await
    .expect("timed out waiting for Request 2 401 to be delivered");
    tokio::time::sleep(std::time::Duration::from_millis(20)).await;
    allow_second_finish.notify_one();

    let (r1, r2) = tokio::time::timeout(std::time::Duration::from_secs(2), async {
        tokio::join!(h1, h2)
    })
    .await
    .expect("timed out waiting for h1/h2 completion");
    assert_eq!(r1.unwrap().unwrap().status(), StatusCode::OK);
    assert_eq!(r2.unwrap().unwrap().status(), StatusCode::OK);
    // Both requests share the single replacement credential cred_1 (2 exchanges total, zero InvalidationDuringExchange).
    assert_eq!(exchanger.calls.load(Ordering::SeqCst), 2);

    // Late 401 notification referencing stale cred_0 must NOT evict cached cred_1.
    let cred_1 = mgr.credential(&space, false, now).await.unwrap();
    assert_ne!(cred_1.jwt, cred_0.jwt);
    assert!(mgr.evict_credential_if_revoked(
        &cred_0,
        StatusCode::UNAUTHORIZED,
        br#"{"error":"CredentialRevoked"}"#,
    ));
    let still_cred_1 = mgr.credential(&space, false, now).await.unwrap();
    assert_eq!(still_cred_1.jwt, cred_1.jwt);
    assert_eq!(exchanger.calls.load(Ordering::SeqCst), 2);

    // Matching cred_1 eviction DOES evict cred_1 and trigger exchange #3.
    assert!(mgr.evict_credential_if_revoked(
        &cred_1,
        StatusCode::UNAUTHORIZED,
        br#"{"error":"CredentialRevoked"}"#,
    ));
    let cred_2 = mgr.credential(&space, false, now).await.unwrap();
    assert_ne!(cred_2.jwt, cred_1.jwt);
    assert_eq!(exchanger.calls.load(Ordering::SeqCst), 3);
}

#[cfg_attr(target_arch = "wasm32", wasm_bindgen_test::wasm_bindgen_test)]
#[test]
fn host_batches_revocation_notices_within_max_length_100() {
    use petrel_spaces::{MAX_CREDENTIALS_PER_REVOCATION_NOTICE, SpaceHostBackend};

    let now = 1_800_000_000_i64;
    let host_did = Did::parse("did:web:host.example.com").unwrap();
    let user = Did::parse("did:plc:batchuser1111111111111111").unwrap();
    let space =
        parse_space_ref("at:space/did:web:host.example.com/blue.catbird.mlsChat/3l2batchrevok")
            .unwrap();
    let foreign_space =
        parse_space_ref("at:space/did:web:other.example.com/blue.catbird.mlsChat/3l2batchother")
            .unwrap();

    let backend = Arc::new(InMemorySpaceHostBackend::new());
    let host = SpaceHost::with_in_memory_replay(
        host_did,
        SigningKeyPair::generate_p256().unwrap(),
        backend.clone(),
        Arc::new(StaticDidResolver::new()),
    );

    // Foreign space authority fails closed.
    assert!(matches!(
        block_on(host.revoke_user_credentials_and_build_notices(&foreign_space, &user)),
        Err(SpaceError::InvalidSubject(_))
    ));

    // Zero credentials -> empty Vec.
    let empty_notices =
        block_on(host.revoke_user_credentials_and_build_notices(&space, &user)).unwrap();
    assert_eq!(empty_notices.len(), 0);

    // Exact boundary: 100 credentials -> 1 notice of 100.
    for i in 0..MAX_CREDENTIALS_PER_REVOCATION_NOTICE {
        block_on(backend.record_issued_credential(&space, &user, &format!("jti-100-{i}"), now))
            .unwrap();
    }
    let exact_notices =
        block_on(host.revoke_user_credentials_and_build_notices(&space, &user)).unwrap();
    assert_eq!(exact_notices.len(), 1);
    assert_eq!(exact_notices[0].credentials.len(), 100);

    // Over limit: 205 credentials -> [100, 100, 5] preserving all unique JTIs.
    let mut expected_jtis = Vec::with_capacity(205);
    for i in 0..205 {
        let jti = format!("jti-205-{i}");
        expected_jtis.push(jti.clone());
        block_on(backend.record_issued_credential(&space, &user, &jti, now + i64::from(i)))
            .unwrap();
    }
    let batched = block_on(host.revoke_user_credentials_and_build_notices(&space, &user)).unwrap();
    assert_eq!(batched.len(), 3);
    assert_eq!(batched[0].credentials.len(), 100);
    assert_eq!(batched[1].credentials.len(), 100);
    assert_eq!(batched[2].credentials.len(), 5);
    let mut collected: Vec<String> = Vec::new();
    for notice in batched {
        assert_eq!(notice.space, space);
        assert!((1..=MAX_CREDENTIALS_PER_REVOCATION_NOTICE).contains(&notice.credentials.len()));
        collected.extend(notice.credentials);
    }
    assert_eq!(collected, expected_jtis);

    // Subsequent revocation has no active credentials remaining.
    let after = block_on(host.revoke_user_credentials_and_build_notices(&space, &user)).unwrap();
    assert_eq!(after.len(), 0);
}

#[cfg_attr(target_arch = "wasm32", wasm_bindgen_test::wasm_bindgen_test)]
#[cfg_attr(target_arch = "wasm32", allow(clippy::arc_with_non_send_sync))]
#[allow(clippy::too_many_lines)]
#[test]
fn cr02_resolver_enforces_no_redirects_body_cap_strict_json_and_controller() {
    use petrel_spaces::{
        DEFAULT_DID_DOCUMENT_MAX_BYTES, SpaceDidResolver, extract_kem_key, extract_signing_key,
    };
    use std::sync::atomic::{AtomicBool, AtomicUsize, Ordering};

    struct InspectingTransport {
        last_max_bytes: Mutex<Option<u64>>,
        last_anonymous: Mutex<Option<bool>>,
        last_allow_loopback: Mutex<Option<bool>>,
        redirect_target_hits: Arc<AtomicUsize>,
        serve_oversized: Arc<AtomicBool>,
        serve_duplicate_json: Arc<AtomicBool>,
    }

    impl HttpTransport for InspectingTransport {
        fn send(
            &self,
            request: Request<Bytes>,
            options: &SendOptions,
        ) -> impl Future<Output = Result<Response<Bytes>, TransportError>> + petrel::rt::MaybeSend
        {
            *self.last_max_bytes.lock().unwrap() = options.max_response_bytes;
            *self.last_anonymous.lock().unwrap() = Some(options.anonymous);
            *self.last_allow_loopback.lock().unwrap() = Some(options.allow_loopback);
            let uri = request.uri().to_string();
            let resp = if uri == "https://redirect.example.com/.well-known/did.json" {
                Ok(Response::builder()
                    .status(302)
                    .header("location", "https://evil.example.com/.well-known/did.json")
                    .body(Bytes::new())
                    .unwrap())
            } else if uri == "https://evil.example.com/.well-known/did.json" {
                self.redirect_target_hits.fetch_add(1, Ordering::SeqCst);
                Ok(json_resp(
                    200,
                    &serde_json::json!({ "id": "did:web:redirect.example.com" }),
                ))
            } else if uri == "https://big.example.com/.well-known/did.json"
                && self.serve_oversized.load(Ordering::SeqCst)
            {
                let limit = options.max_response_bytes.unwrap_or(10 * 1024 * 1024);
                let body = vec![b' '; usize::try_from(DEFAULT_DID_DOCUMENT_MAX_BYTES).unwrap() + 1];
                if body.len() as u64 > limit {
                    Err(TransportError::Other(format!(
                        "response {} bytes exceeds max_response_bytes {limit}",
                        body.len()
                    )))
                } else {
                    Ok(Response::builder()
                        .status(200)
                        .body(Bytes::from(body))
                        .unwrap())
                }
            } else if uri == "https://dup.example.com/.well-known/did.json"
                && self.serve_duplicate_json.load(Ordering::SeqCst)
            {
                Ok(Response::builder()
                    .status(200)
                    .header("content-type", "application/json")
                    .body(Bytes::from_static(
                        br#"{"id":"did:web:dup.example.com","id":"did:web:dup.example.com"}"#,
                    ))
                    .unwrap())
            } else {
                Ok(json_resp(
                    200,
                    &serde_json::json!({ "id": "did:web:ok.example.com" }),
                ))
            };
            std::future::ready(resp)
        }
    }

    let redirect_hits = Arc::new(AtomicUsize::new(0));
    let transport_impl = Arc::new(InspectingTransport {
        last_max_bytes: Mutex::new(None),
        last_anonymous: Mutex::new(None),
        last_allow_loopback: Mutex::new(None),
        redirect_target_hits: redirect_hits.clone(),
        serve_oversized: Arc::new(AtomicBool::new(true)),
        serve_duplicate_json: Arc::new(AtomicBool::new(true)),
    });
    let transport: SharedTransport = transport_impl.clone();
    let resolver = SpaceHostResolver::new(transport);

    // 1. Redirects MUST NOT be followed (RedirectPolicy::Never).
    let redir_did = Did::parse("did:web:redirect.example.com").unwrap();
    let redir_err = block_on(resolver.resolve_did_document(&redir_did, false)).unwrap_err();
    assert!(matches!(redir_err, SpaceError::DidResolutionFailed(_)));
    assert_eq!(redirect_hits.load(Ordering::SeqCst), 0);
    assert_eq!(
        *transport_impl.last_max_bytes.lock().unwrap(),
        Some(DEFAULT_DID_DOCUMENT_MAX_BYTES)
    );
    assert_eq!(*transport_impl.last_anonymous.lock().unwrap(), Some(true));
    assert_eq!(
        *transport_impl.last_allow_loopback.lock().unwrap(),
        Some(false)
    );

    // 2. Oversized DID doc (> 64 KiB) rejected by SendOptions::max_response_bytes.
    let big_did = Did::parse("did:web:big.example.com").unwrap();
    assert!(block_on(resolver.resolve_did_document(&big_did, false)).is_err());

    // 3. Duplicate JSON keys rejected by StrictJSON::validate.
    let dup_did = Did::parse("did:web:dup.example.com").unwrap();
    assert!(matches!(
        block_on(resolver.resolve_did_document(&dup_did, false)),
        Err(SpaceError::DidResolutionFailed(_))
    ));
    assert!(matches!(
        SpaceDidDocument::from_json_bytes(
            br#"{"id":"did:web:dup.example.com","service":[],"service":[]}"#
        ),
        Err(SpaceError::DidResolutionFailed(_))
    ));

    // 4. allow_http_localhost propagates into SendOptions::allow_loopback.
    let dev_resolver =
        SpaceHostResolver::new(transport_impl.clone()).with_allow_http_localhost(true);
    let ok_did = Did::parse("did:web:ok.example.com").unwrap();
    block_on(dev_resolver.resolve_did_document(&ok_did, false)).unwrap();
    assert_eq!(
        *transport_impl.last_allow_loopback.lock().unwrap(),
        Some(true)
    );

    // 5. Foreign controller on #atproto and #atproto_kem is rejected, while a subsequent
    //    self-controlled entry is selected.
    let victim_kp = SigningKeyPair::generate_p256().unwrap();
    let attacker_kp = SigningKeyPair::generate_p256().unwrap();
    let (_, victim_kem) = generate_p256_keypair().unwrap();
    let (_, attacker_kem) = generate_p256_keypair().unwrap();

    let foreign_only_doc = SpaceDidDocument::from_json_bytes(
        &serde_json::to_vec(&serde_json::json!({
            "id": "did:web:victim.example.com",
            "verificationMethod": [
                {
                    "id": "did:web:victim.example.com#atproto",
                    "type": "Multikey",
                    "controller": "did:web:attacker.example.com",
                    "publicKeyMultibase": attacker_kp.did_key().unwrap().strip_prefix("did:key:").unwrap()
                },
                {
                    "id": "did:web:victim.example.com#atproto_kem",
                    "type": "Multikey",
                    "controller": "did:web:attacker.example.com",
                    "publicKeyMultibase": attacker_kem.strip_prefix("did:key:").unwrap()
                }
            ]
        }))
        .unwrap(),
    )
    .unwrap();
    assert!(matches!(
        extract_signing_key(&foreign_only_doc, "#atproto"),
        Err(SpaceError::SigningKeyNotFound(_))
    ));
    assert!(matches!(
        extract_kem_key(&foreign_only_doc),
        Err(SpaceError::SigningKeyNotFound(_))
    ));

    // Leading foreign entry skipped in favor of valid self-controlled key.
    let mixed_doc = SpaceDidDocument::from_json_bytes(
        &serde_json::to_vec(&serde_json::json!({
            "id": "did:web:victim.example.com",
            "verificationMethod": [
                {
                    "id": "did:web:victim.example.com#atproto",
                    "type": "Multikey",
                    "controller": "did:web:attacker.example.com",
                    "publicKeyMultibase": attacker_kp.did_key().unwrap().strip_prefix("did:key:").unwrap()
                },
                {
                    "id": "did:web:victim.example.com#atproto",
                    "type": "Multikey",
                    "controller": "did:web:victim.example.com",
                    "publicKeyMultibase": victim_kp.did_key().unwrap().strip_prefix("did:key:").unwrap()
                },
                {
                    "id": "did:web:victim.example.com#atproto_kem",
                    "type": "Multikey",
                    "controller": "did:web:attacker.example.com",
                    "publicKeyMultibase": attacker_kem.strip_prefix("did:key:").unwrap()
                },
                {
                    "id": "did:web:victim.example.com#atproto_kem",
                    "type": "Multikey",
                    "controller": "did:web:victim.example.com",
                    "publicKeyMultibase": victim_kem.strip_prefix("did:key:").unwrap()
                }
            ]
        }))
        .unwrap(),
    )
    .unwrap();
    let extracted_sig = extract_signing_key(&mixed_doc, "#atproto").unwrap();
    assert_eq!(
        extracted_sig.public_key().unwrap().did_key(),
        victim_kp.did_key().unwrap()
    );
    let (_, extracted_kem) = extract_kem_key(&mixed_doc).unwrap();
    assert_eq!(extracted_kem, victim_kem);
}

#[cfg_attr(target_arch = "wasm32", wasm_bindgen_test::wasm_bindgen_test)]
#[cfg_attr(target_arch = "wasm32", allow(clippy::arc_with_non_send_sync))]
#[allow(clippy::too_many_lines)]
#[test]
fn cr02_verify_presentation_and_headers_check_offline_before_did_resolution() {
    use http::HeaderMap;
    use petrel_crypto::ATProtoJWTVerificationKey;
    use petrel_spaces::{
        SigningKeyResolver, sign_credential_request, sign_credential_request_minimal,
        verify_credential_headers,
    };
    use std::sync::atomic::{AtomicUsize, Ordering};

    struct CountingResolver {
        inner: StaticDidResolver,
        calls: Arc<AtomicUsize>,
    }

    impl SigningKeyResolver for CountingResolver {
        fn resolve_signing_key<'a>(
            &'a self,
            did: &'a Did,
            kid: &'a str,
            force_refresh: bool,
        ) -> petrel_spaces::BoxFuture<'a, petrel_spaces::Result<ATProtoJWTVerificationKey>>
        {
            self.calls.fetch_add(1, Ordering::SeqCst);
            self.inner.resolve_signing_key(did, kid, force_refresh)
        }
    }

    let now = 1_800_000_000_i64;
    let host_did = Did::parse("did:web:host.example.com").unwrap();
    let attacker_did = Did::parse("did:web:attacker.example.com").unwrap();
    let space =
        parse_space_ref("at:space/did:web:host.example.com/blue.catbird.mlsChat/3l2cr02space1")
            .unwrap();
    let other_space =
        parse_space_ref("at:space/did:web:host.example.com/blue.catbird.mlsChat/3l2cr02space2")
            .unwrap();
    let attacker_space =
        parse_space_ref("at:space/did:web:attacker.example.com/blue.catbird.mlsChat/3l2cr02atk01")
            .unwrap();

    let host_kp = SigningKeyPair::generate_p256().unwrap();
    let attacker_kp = SigningKeyPair::generate_p256().unwrap();
    let proof_kp = SigningKeyPair::generate_p256().unwrap();
    let wrong_proof_kp = SigningKeyPair::generate_p256().unwrap();

    let mut static_res = StaticDidResolver::new();
    static_res.insert_keypair(&host_did, &host_kp, None);
    static_res.insert_keypair(&attacker_did, &attacker_kp, None);
    let calls = Arc::new(AtomicUsize::new(0));
    let resolver = Arc::new(CountingResolver {
        inner: static_res,
        calls: calls.clone(),
    });

    let backend = Arc::new(InMemorySpaceHostBackend::new());
    let host = SpaceHost::with_in_memory_replay(
        host_did.clone(),
        host_kp.clone(),
        backend,
        resolver.clone(),
    );

    // Valid self-issued credential: SpaceHost::verify_presentation uses local host_kp directly (0 resolver calls).
    let valid_cred = mint_credential_token(
        &host_kp,
        &host_did,
        &space,
        &proof_kp.did_key().unwrap(),
        now,
        now + 600,
        Some("jti-cr02-valid"),
        None,
    )
    .unwrap();
    let valid_hdrs =
        sign_credential_request_minimal(&valid_cred, &proof_kp, host_did.as_str()).unwrap();
    let mut valid_map = HeaderMap::new();
    valid_hdrs.apply_to_header_map(&mut valid_map).unwrap();
    block_on(host.verify_presentation(&valid_map, &space, now)).unwrap();
    assert_eq!(calls.load(Ordering::SeqCst), 0);

    // Foreign-issuer credential against SpaceHost: rejected offline with 0 resolver calls!
    let foreign_cred = mint_credential_token(
        &attacker_kp,
        &attacker_did,
        &attacker_space,
        &proof_kp.did_key().unwrap(),
        now,
        now + 600,
        Some("jti-cr02-foreign"),
        None,
    )
    .unwrap();
    let foreign_hdrs =
        sign_credential_request_minimal(&foreign_cred, &proof_kp, host_did.as_str()).unwrap();
    let mut foreign_map = HeaderMap::new();
    foreign_hdrs.apply_to_header_map(&mut foreign_map).unwrap();
    assert!(matches!(
        block_on(host.verify_presentation(&foreign_map, &space, now)),
        Err(SpaceError::Unauthorized(_))
    ));
    assert_eq!(calls.load(Ordering::SeqCst), 0);

    // Wrong space sub: rejected offline with 0 resolver calls.
    assert!(matches!(
        block_on(host.verify_presentation(&valid_map, &other_space, now)),
        Err(SpaceError::InvalidSubject(_))
    ));
    assert_eq!(calls.load(Ordering::SeqCst), 0);

    // Standalone verify_credential_headers (e.g. repo PDS) MUST reject bad audience, stale
    // timestamp, and bad cnf.kid PoP signature BEFORE touching SigningKeyResolver!
    assert!(matches!(
        block_on(verify_credential_headers(
            &valid_hdrs.authorization,
            "did:web:wrong-audience.example.com",
            &valid_hdrs.signature_input,
            &valid_hdrs.signature,
            host_did.as_str(),
            now,
            300,
            60,
            512,
            resolver.as_ref(),
        )),
        Err(SpaceError::InvalidAudience { .. })
    ));
    assert_eq!(calls.load(Ordering::SeqCst), 0);

    let stale_hdrs =
        sign_credential_request(&valid_cred, &proof_kp, host_did.as_str(), now - 1000, None)
            .unwrap();
    assert!(matches!(
        block_on(verify_credential_headers(
            &stale_hdrs.authorization,
            &stale_hdrs.atproto_space_audience,
            &stale_hdrs.signature_input,
            &stale_hdrs.signature,
            host_did.as_str(),
            now,
            300,
            60,
            512,
            resolver.as_ref(),
        )),
        Err(SpaceError::InvalidTimestamp(_))
    ));
    assert_eq!(calls.load(Ordering::SeqCst), 0);

    let bad_pop_hdrs =
        sign_credential_request_minimal(&valid_cred, &wrong_proof_kp, host_did.as_str()).unwrap();
    assert!(matches!(
        block_on(verify_credential_headers(
            &bad_pop_hdrs.authorization,
            &bad_pop_hdrs.atproto_space_audience,
            &bad_pop_hdrs.signature_input,
            &bad_pop_hdrs.signature,
            host_did.as_str(),
            now,
            300,
            60,
            512,
            resolver.as_ref(),
        )),
        Err(SpaceError::InvalidSignature)
    ));
    assert_eq!(calls.load(Ordering::SeqCst), 0);

    // Once all offline checks & PoP pass, verify_credential_headers resolves issuer DID once.
    block_on(verify_credential_headers(
        &valid_hdrs.authorization,
        &valid_hdrs.atproto_space_audience,
        &valid_hdrs.signature_input,
        &valid_hdrs.signature,
        host_did.as_str(),
        now,
        300,
        60,
        512,
        resolver.as_ref(),
    ))
    .unwrap();
    assert_eq!(calls.load(Ordering::SeqCst), 1);
}

#[cfg_attr(target_arch = "wasm32", wasm_bindgen_test::wasm_bindgen_test)]
#[cfg_attr(target_arch = "wasm32", allow(clippy::arc_with_non_send_sync))]
#[allow(clippy::too_many_lines)]
#[test]
fn cr03_remove_writer_preserves_monotonic_repo_rev_and_rejects_future_rev() {
    use petrel_api::generated::com::atproto::space::{
        list_writers::OutputRepos, notify_space_update::InputUpdate,
    };
    use petrel_spaces::MAX_FUTURE_REPO_REV_SKEW_SECS;

    let now = 1_800_000_000_i64;
    let host_did = Did::parse("did:web:host.example.com").unwrap();
    let writer = Did::parse("did:plc:writer888888888888888888").unwrap();
    let outsider = Did::parse("did:plc:outsider8888888888888888").unwrap();
    let space =
        parse_space_ref("at:space/did:web:host.example.com/blue.catbird.mlsChat/3l2cr03space1")
            .unwrap();
    let missing_space =
        parse_space_ref("at:space/did:web:host.example.com/blue.catbird.mlsChat/3l2cr03miss01")
            .unwrap();

    let mut allowed_writers = HashSet::new();
    allowed_writers.insert(writer.clone());

    let backend = Arc::new(InMemorySpaceHostBackend::new());
    backend
        .put_space(petrel_spaces::HostedSpace {
            space: space.clone(),
            policy: OutputPolicy::MemberspacePolicy(Box::new(MemberspacePolicy::new())),
            allowed_readers: HashSet::new(),
            allowed_writers,
            deleted: false,
        })
        .unwrap();

    let host = SpaceHost::with_in_memory_replay(
        host_did.clone(),
        SigningKeyPair::generate_p256().unwrap(),
        backend.clone(),
        Arc::new(StaticDidResolver::new()),
    );

    let s1 = backend.next_space_rev(1_800_000_000_000_001).unwrap();
    let s2 = backend.next_space_rev(1_800_000_000_000_002).unwrap();
    let s3 = backend.next_space_rev(1_800_000_000_000_003).unwrap();
    let s4 = backend.next_space_rev(1_800_000_000_000_004).unwrap();
    let s5 = backend.next_space_rev(1_800_000_000_000_005).unwrap();

    // Non-authority caller cannot probe missing vs existing space via removeWriter (uniform Forbidden).
    assert!(matches!(
        block_on(host.handle_remove_writer(
            &outsider,
            &RemoveWriterInput::new(missing_space, outsider.clone()),
            s1.clone(),
            now,
        )),
        Err(SpaceError::Forbidden(_))
    ));
    assert!(matches!(
        block_on(host.handle_remove_writer(
            &outsider,
            &RemoveWriterInput::new(space.clone(), outsider.clone()),
            s1.clone(),
            now,
        )),
        Err(SpaceError::Forbidden(_))
    ));

    // Authority removing a non-member is a clean no-op: no Removed row created, space_rev not advanced.
    assert!(
        block_on(host.handle_remove_writer(
            &host_did,
            &RemoveWriterInput::new(space.clone(), outsider),
            s1.clone(),
            now,
        ))
        .unwrap()
        .is_none()
    );
    assert_eq!(
        block_on(host.handle_list_writers(&space, None, 10))
            .unwrap()
            .repos
            .len(),
        0
    );

    // FutureRev guard on notifyRepoUpdate: now + 300s accepted, now + 300s + 1us rejected with 400 FutureRev.
    let exact_edge_micros = u64::try_from(now + MAX_FUTURE_REPO_REV_SKEW_SECS)
        .unwrap()
        .saturating_mul(1_000_000);
    let rev_too_future = Tid::from_parts(exact_edge_micros + 1, 0).unwrap();
    let future_err = block_on(host.handle_notify_repo_update(
        &writer,
        &NotifyRepoUpdateInput::new(
            space.clone(),
            writer.clone(),
            rev_too_future,
            AtBytes(vec![0xaa; 32]),
        ),
        s1.clone(),
        now,
    ))
    .unwrap_err();
    assert!(matches!(
        future_err,
        SpaceError::Xrpc {
            status: 400,
            ref error,
            ..
        } if error == "FutureRev"
    ));

    let rev_1 = Tid::from_parts(u64::try_from(now - 20).unwrap() * 1_000_000, 0).unwrap();
    let rev_2 = Tid::from_parts(u64::try_from(now - 10).unwrap() * 1_000_000, 0).unwrap();
    let rev_3 = Tid::from_parts(exact_edge_micros, 0).unwrap();

    // Writer publishes rev_2, then authority removes writer.
    let u1 = block_on(host.handle_notify_repo_update(
        &writer,
        &NotifyRepoUpdateInput::new(
            space.clone(),
            writer.clone(),
            rev_2.clone(),
            AtBytes(vec![0x11; 32]),
        ),
        s1.clone(),
        now,
    ))
    .unwrap();
    assert!(matches!(u1, InputUpdate::RepoWrite(w) if w.prev_space_rev.is_none()));

    let rem = block_on(host.handle_remove_writer(
        &host_did,
        &RemoveWriterInput::new(space.clone(), writer.clone()),
        s2.clone(),
        now,
    ))
    .unwrap();
    assert!(matches!(
        rem,
        Some(InputUpdate::RepoRemoved(r)) if r.prev_space_rev.as_ref() == Some(&s1)
    ));

    // Re-publishing an older (rev_1) or equal (rev_2) repo_rev MUST still fail with 409 StaleRepoRev!
    for stale_rev in [rev_1, rev_2] {
        let err = block_on(host.handle_notify_repo_update(
            &writer,
            &NotifyRepoUpdateInput::new(
                space.clone(),
                writer.clone(),
                stale_rev,
                AtBytes(vec![0x22; 32]),
            ),
            s3.clone(),
            now,
        ))
        .unwrap_err();
        assert!(matches!(
            err,
            SpaceError::Xrpc {
                status: 409,
                ref error,
                ..
            } if error == "StaleRepoRev"
        ));
    }

    // Re-publishing with strictly newer rev_3 (exact +5m edge) re-activates writer cleanly.
    let reactivated = block_on(host.handle_notify_repo_update(
        &writer,
        &NotifyRepoUpdateInput::new(
            space.clone(),
            writer.clone(),
            rev_3.clone(),
            AtBytes(vec![0x33; 32]),
        ),
        s4.clone(),
        now,
    ))
    .unwrap();
    assert!(matches!(
        reactivated,
        InputUpdate::RepoWrite(w) if w.prev_space_rev.as_ref() == Some(&s2)
    ));
    let listed = block_on(host.handle_list_writers(&space, None, 10)).unwrap();
    assert_eq!(listed.repos.len(), 1);
    assert!(matches!(
        &listed.repos[0],
        OutputRepos::RepoWrite(w) if w.repo == writer && w.repo_rev == rev_3 && w.space_rev == s4
    ));
    let _ = s5;
}

#[cfg_attr(target_arch = "wasm32", wasm_bindgen_test::wasm_bindgen_test)]
#[cfg_attr(target_arch = "wasm32", allow(clippy::arc_with_non_send_sync))]
#[allow(clippy::too_many_lines)]
#[test]
fn cr04_replay_isolation_per_tenant_429_quotas_and_capped_nonce_retention() {
    use http::HeaderMap;
    use petrel_spaces::{
        InMemorySignatureReplayCache, replay_window_end, sign_credential_request_minimal,
        sign_credential_request_with_params,
    };

    let now = 1_800_000_000_i64;
    let host_did = Did::parse("did:web:host.example.com").unwrap();
    let reader_a = Did::parse("did:plc:readeraaaaaaaaaaaaaaaaaa").unwrap();
    let reader_b = Did::parse("did:plc:readerbbbbbbbbbbbbbbbbbb").unwrap();
    let space_a =
        parse_space_ref("at:space/did:web:host.example.com/blue.catbird.mlsChat/3l2cr04spacea")
            .unwrap();
    let space_b =
        parse_space_ref("at:space/did:web:host.example.com/blue.catbird.mlsChat/3l2cr04spaceb")
            .unwrap();

    let host_kp = SigningKeyPair::generate_p256().unwrap();
    let alice_kp = SigningKeyPair::generate_p256().unwrap();
    let bob_kp = SigningKeyPair::generate_p256().unwrap();
    let signer_1 = SigningKeyPair::generate_p256().unwrap();
    let signer_2 = SigningKeyPair::generate_p256().unwrap();
    let signer_3 = SigningKeyPair::generate_p256().unwrap();

    let mut resolver = StaticDidResolver::new();
    resolver.insert_keypair(&host_did, &host_kp, None);
    resolver.insert_keypair(&reader_a, &alice_kp, None);
    resolver.insert_keypair(&reader_b, &bob_kp, None);

    let backend = Arc::new(InMemorySpaceHostBackend::new());
    let mut readers = HashSet::new();
    readers.insert(reader_a.clone());
    readers.insert(reader_b.clone());
    for space in [&space_a, &space_b] {
        backend
            .put_space(petrel_spaces::HostedSpace {
                space: space.clone(),
                policy: OutputPolicy::MemberspacePolicy(Box::new(MemberspacePolicy::new())),
                allowed_readers: readers.clone(),
                allowed_writers: HashSet::new(),
                deleted: false,
            })
            .unwrap();
    }

    let delegation_cache = Arc::new(
        InMemorySignatureReplayCache::new(100)
            .with_per_issuer_limit(2)
            .with_per_space_limit(10),
    );
    let presentation_cache = Arc::new(
        InMemorySignatureReplayCache::new(100)
            .with_per_signer_limit(2)
            .with_per_space_limit(3)
            .without_per_issuer_limit(),
    );

    let host = SpaceHost::new(
        host_did.clone(),
        host_kp.clone(),
        backend,
        Arc::new(resolver),
        delegation_cache,
    )
    .with_presentation_replay_store(presentation_cache);

    // 1. A nonce is retained for the whole acceptance window of its signature: without
    //    `created`/`expires` that is the credential expiry plus skew, never less.
    assert_eq!(
        replay_window_end(None, None, now + 900, 300, 60, 60),
        now + 960
    );
    assert_eq!(
        replay_window_end(Some(now + 60), None, now + 900, 300, 60, 60),
        now + 360
    );

    // 2. Mint credentials for signer_1 (space_a), signer_2 (space_a), signer_3 (space_b).
    let cred_1 = mint_credential_token(
        &host_kp,
        &host_did,
        &space_a,
        &signer_1.did_key().unwrap(),
        now,
        now + 900,
        Some("jti-cr04-1"),
        None,
    )
    .unwrap();
    let cred_2 = mint_credential_token(
        &host_kp,
        &host_did,
        &space_a,
        &signer_2.did_key().unwrap(),
        now,
        now + 900,
        Some("jti-cr04-2"),
        None,
    )
    .unwrap();
    let cred_3 = mint_credential_token(
        &host_kp,
        &host_did,
        &space_b,
        &signer_3.did_key().unwrap(),
        now,
        now + 900,
        Some("jti-cr04-3"),
        None,
    )
    .unwrap();

    // Minimal presentation (no created, no expires, no nonce) succeeds repeatedly (Spec 0016 / TS / Go).
    let minimal = sign_credential_request_minimal(&cred_1, &signer_1, host_did.as_str()).unwrap();
    let mut min_map = HeaderMap::new();
    minimal.apply_to_header_map(&mut min_map).unwrap();
    for _ in 0..5 {
        block_on(host.verify_presentation(&min_map, &space_a, now)).unwrap();
    }

    // Signer 1 sends 2 nonces (omitting created/expires) -> fills signer_1's per-signer quota (2).
    for n in ["n1", "n2"] {
        let hdrs = sign_credential_request_with_params(
            &cred_1,
            &signer_1,
            host_did.as_str(),
            None,
            None,
            Some(n),
        )
        .unwrap();
        let mut map = HeaderMap::new();
        hdrs.apply_to_header_map(&mut map).unwrap();
        block_on(host.verify_presentation(&map, &space_a, now)).unwrap();
    }
    // 3rd nonce from signer_1 hits per-signer quota -> 429 TooManyRequests (NOT 500 Storage!).
    let third_hdrs = sign_credential_request_with_params(
        &cred_1,
        &signer_1,
        host_did.as_str(),
        None,
        None,
        Some("n3"),
    )
    .unwrap();
    let mut third_map = HeaderMap::new();
    third_hdrs.apply_to_header_map(&mut third_map).unwrap();
    let err_signer = block_on(host.verify_presentation(&third_map, &space_a, now)).unwrap_err();
    assert!(matches!(
        err_signer,
        SpaceError::TooManyRequests {
            retry_after: Some(_)
        }
    ));
    assert_eq!(err_signer.http_status(), 429);

    // Signer 2 in space_a can still submit 1 nonce (reaching space_a's per-space quota = 3);
    // 2nd nonce from signer_2 hits per-space quota -> 429 TooManyRequests!
    let hdrs_s2_1 = sign_credential_request_with_params(
        &cred_2,
        &signer_2,
        host_did.as_str(),
        None,
        None,
        Some("s2-1"),
    )
    .unwrap();
    let mut map_s2_1 = HeaderMap::new();
    hdrs_s2_1.apply_to_header_map(&mut map_s2_1).unwrap();
    block_on(host.verify_presentation(&map_s2_1, &space_a, now)).unwrap();

    let hdrs_s2_2 = sign_credential_request_with_params(
        &cred_2,
        &signer_2,
        host_did.as_str(),
        None,
        None,
        Some("s2-2"),
    )
    .unwrap();
    let mut map_s2_2 = HeaderMap::new();
    hdrs_s2_2.apply_to_header_map(&mut map_s2_2).unwrap();
    let err_space = block_on(host.verify_presentation(&map_s2_2, &space_a, now)).unwrap_err();
    assert!(matches!(err_space, SpaceError::TooManyRequests { .. }));
    assert_eq!(err_space.http_status(), 429);

    // Signer 3 in space_b is completely unaffected by space_a exhaustion!
    let other_space_hdrs = sign_credential_request_with_params(
        &cred_3,
        &signer_3,
        host_did.as_str(),
        None,
        None,
        Some("s3-1"),
    )
    .unwrap();
    let mut other_space_map = HeaderMap::new();
    other_space_hdrs
        .apply_to_header_map(&mut other_space_map)
        .unwrap();
    block_on(host.verify_presentation(&other_space_map, &space_b, now)).unwrap();

    // The same signed request stays rejected for as long as its signature would be
    // accepted: with no `created`/`expires` that is until the credential expires, so a
    // replay after the 300 s signature-age window must still be refused.
    for later in [now + 1, now + 301, now + 899] {
        assert!(matches!(
            block_on(host.verify_presentation(&other_space_map, &space_b, later)).unwrap_err(),
            SpaceError::SignatureReplay
        ));
    }

    // 3. Presentation nonce exhaustion does NOT block delegation verification (isolated replay caches),
    //    and delegation per-issuer quota returns 429 while other users proceed cleanly.
    for jti in ["del-a-1", "del-a-2"] {
        let del = mint_delegation_token(
            &alice_kp,
            &reader_a,
            &host_did,
            &space_a,
            now,
            now + 60,
            Some(jti),
            None,
        )
        .unwrap();
        block_on(host.handle_authorize_space_sync(
            &AuthorizeSpaceSyncInput::new(space_a.clone(), signer_1.did_key().unwrap()),
            Some(&del),
            now,
        ))
        .unwrap();
    }
    let alice_third_del = mint_delegation_token(
        &alice_kp,
        &reader_a,
        &host_did,
        &space_a,
        now,
        now + 60,
        Some("del-a-3"),
        None,
    )
    .unwrap();
    let del_err = block_on(host.handle_authorize_space_sync(
        &AuthorizeSpaceSyncInput::new(space_a.clone(), signer_1.did_key().unwrap()),
        Some(&alice_third_del),
        now,
    ))
    .unwrap_err();
    assert!(matches!(del_err, SpaceError::TooManyRequests { .. }));
    assert_eq!(del_err.http_status(), 429);

    // reader_b is unaffected by reader_a's per-issuer delegation quota.
    let bob_first_del = mint_delegation_token(
        &bob_kp,
        &reader_b,
        &host_did,
        &space_a,
        now,
        now + 60,
        Some("del-b-1"),
        None,
    )
    .unwrap();
    block_on(host.handle_authorize_space_sync(
        &AuthorizeSpaceSyncInput::new(space_a.clone(), signer_2.did_key().unwrap()),
        Some(&bob_first_del),
        now,
    ))
    .unwrap();

    // 4. Optional presentation nonces submitted without created/expires are retained until the
    //    credential expires (+ skew): such a signature stays acceptable that long, so expiring
    //    the nonce earlier would reopen a replay window. signer_1's quota is still full at +301.
    assert!(matches!(
        block_on(host.verify_presentation(&third_map, &space_a, now + 301)),
        Err(SpaceError::TooManyRequests { .. })
    ));
}

// ---------------------------------------------------------------------------------------------
// Security review follow-ups (secreview): pre-verification gates, live policy re-check,
// bookkeeping pruning, attestation quota keying, notify oracle, issuer pinning.
// ---------------------------------------------------------------------------------------------

mod secreview {
    use super::*;
    use http::HeaderMap;
    use petrel_crypto::ATProtoJWTVerificationKey;
    use petrel_spaces::{
        HostedSpace, InMemorySignatureReplayCache, SigningKeyResolver, SpaceHostBackend,
        StaticClientJwksResolver, mint_client_attestation_token, mint_delegation_token_with_cnf,
        sign_credential_request_minimal, verify_credential_headers_for_issuer,
        verify_credential_request_for_issuer,
    };
    use std::sync::atomic::{AtomicUsize, Ordering};

    struct CountingResolver {
        inner: StaticDidResolver,
        calls: Arc<AtomicUsize>,
    }

    impl SigningKeyResolver for CountingResolver {
        fn resolve_signing_key<'a>(
            &'a self,
            did: &'a Did,
            kid: &'a str,
            force_refresh: bool,
        ) -> petrel_spaces::BoxFuture<'a, petrel_spaces::Result<ATProtoJWTVerificationKey>>
        {
            self.calls.fetch_add(1, Ordering::SeqCst);
            self.inner.resolve_signing_key(did, kid, force_refresh)
        }
    }

    const NOW: i64 = 1_800_000_000;

    fn host_did() -> Did {
        Did::parse("did:web:host.example.com").unwrap()
    }

    fn space(skey: &str) -> SpaceRef {
        parse_space_ref(&format!(
            "at:space/did:web:host.example.com/blue.catbird.mlsChat/{skey}"
        ))
        .unwrap()
    }

    fn hosted(space: &SpaceRef, readers: &[&Did], writers: &[&Did], deleted: bool) -> HostedSpace {
        HostedSpace {
            space: space.clone(),
            policy: OutputPolicy::MemberspacePolicy(Box::new(MemberspacePolicy::new())),
            allowed_readers: readers.iter().map(|d| (*d).clone()).collect(),
            allowed_writers: writers.iter().map(|d| (*d).clone()).collect(),
            deleted,
        }
    }

    fn assert_uniform_refusal(res: petrel_spaces::Result<impl core::fmt::Debug>) -> String {
        match res {
            Err(SpaceError::AuthorizationRefused { space, detail }) => {
                format!("{space}|{detail:?}")
                    .replace("3l2srv1missng", "S")
                    .replace("3l2srv1delete", "S")
                    .replace("3l2srv1exists", "S")
            }
            other => panic!("expected uniform AuthorizationRefused, got {other:?}"),
        }
    }

    /// Item 1: authorizeSpaceSync must not resolve an unverified `iss` before the local
    /// existence / deleted / policy gate, and that gate must not be an existence oracle.
    #[test]
    fn authorize_space_sync_gates_unverified_issuer_before_network_without_oracle() {
        let host_did = host_did();
        let host_kp = SigningKeyPair::generate_p256().unwrap();
        let reader = Did::parse("did:plc:srvreader11111111111111").unwrap();
        let outsider = Did::parse("did:plc:srvoutsider1111111111111").unwrap();
        let reader_kp = SigningKeyPair::generate_p256().unwrap();
        let outsider_kp = SigningKeyPair::generate_p256().unwrap();
        let holder = SigningKeyPair::generate_p256().unwrap().did_key().unwrap();

        let mut inner = StaticDidResolver::new();
        inner.insert_keypair(&reader, &reader_kp, None);
        inner.insert_keypair(&outsider, &outsider_kp, None);
        let calls = Arc::new(AtomicUsize::new(0));
        let resolver = Arc::new(CountingResolver {
            inner,
            calls: calls.clone(),
        });

        let exists = space("3l2srv1exists");
        let deleted = space("3l2srv1delete");
        let missing = space("3l2srv1missng");
        let backend = Arc::new(InMemorySpaceHostBackend::new());
        backend
            .put_space(hosted(&exists, &[&reader], &[], false))
            .unwrap();
        backend
            .put_space(hosted(&deleted, &[&reader, &outsider], &[], true))
            .unwrap();
        let host = SpaceHost::with_in_memory_replay(host_did.clone(), host_kp, backend, resolver);

        let attempt = |kp: &SigningKeyPair, iss: &Did, sp: &SpaceRef, jti: &str| {
            let del = mint_delegation_token_with_cnf(
                kp,
                iss,
                &host_did,
                sp,
                Some(&holder),
                NOW,
                NOW + 60,
                Some(jti),
                None,
            )
            .unwrap();
            block_on(host.handle_authorize_space_sync(
                &AuthorizeSpaceSyncInput::new(sp.clone(), holder.clone()),
                Some(&del),
                NOW,
            ))
        };

        // Unauthorized issuer on an existing space and any issuer on a missing space: identical
        // uniform refusal, zero DID resolutions.
        let r_a = assert_uniform_refusal(attempt(&outsider_kp, &outsider, &exists, "j-1"));
        let r_b = assert_uniform_refusal(attempt(&outsider_kp, &outsider, &missing, "j-2"));
        let r_c = assert_uniform_refusal(attempt(&reader_kp, &reader, &missing, "j-3"));
        assert!(r_a == r_b && r_b == r_c, "{r_a} {r_b} {r_c}");

        // Deleted space returns uniform pre-auth SpaceDeleted (410) for both outsider and
        // previously authorized reader, with zero DID resolutions (Proposal 0016 / CR-06).
        assert_eq!(
            attempt(&outsider_kp, &outsider, &deleted, "j-4").unwrap_err(),
            SpaceError::SpaceDeleted(deleted.as_str().to_owned())
        );
        assert_eq!(
            attempt(&reader_kp, &reader, &deleted, "j-5").unwrap_err(),
            SpaceError::SpaceDeleted(deleted.as_str().to_owned())
        );
        assert_eq!(
            calls.load(Ordering::SeqCst),
            0,
            "unverified iss was resolved"
        );

        // A forged delegation naming an authorized iss still fails signature verification
        // (post-gate network step), and the authorized happy path still works.
        let forged = attempt(&outsider_kp, &reader, &exists, "j-6");
        assert!(forged.is_err(), "forged delegation accepted");
        assert!(calls.load(Ordering::SeqCst) >= 1);
        attempt(&reader_kp, &reader, &exists, "j-7").unwrap();
    }

    /// Item 2: a reader removed from policy loses access on the next presentation, before
    /// credential expiry, with the same error shape as a revoked credential.
    #[test]
    fn verify_presentation_rechecks_policy_for_removed_reader() {
        let host_did = host_did();
        let host_kp = SigningKeyPair::generate_p256().unwrap();
        let reader = Did::parse("did:plc:srvreader22222222222222").unwrap();
        let reader_kp = SigningKeyPair::generate_p256().unwrap();
        let holder_kp = SigningKeyPair::generate_p256().unwrap();
        let holder = holder_kp.did_key().unwrap();
        let mut resolver = StaticDidResolver::new();
        resolver.insert_keypair(&reader, &reader_kp, None);
        let sp = space("3l2srv2policy");
        let backend = Arc::new(InMemorySpaceHostBackend::new());
        backend
            .put_space(hosted(&sp, &[&reader], &[], false))
            .unwrap();
        let host = SpaceHost::with_in_memory_replay(
            host_did.clone(),
            host_kp,
            backend.clone(),
            Arc::new(resolver),
        )
        .with_credential_ttl_secs(3600);

        let del = mint_delegation_token_with_cnf(
            &reader_kp,
            &reader,
            &host_did,
            &sp,
            Some(&holder),
            NOW,
            NOW + 60,
            Some("del-policy"),
            None,
        )
        .unwrap();
        let (out, _) = block_on(host.handle_authorize_space_sync(
            &AuthorizeSpaceSyncInput::new(sp.clone(), holder.clone()),
            Some(&del),
            NOW,
        ))
        .unwrap();
        let hdrs = sign_credential_request_minimal(&out.credential, &holder_kp, host_did.as_str())
            .unwrap();
        let mut map = HeaderMap::new();
        hdrs.apply_to_header_map(&mut map).unwrap();
        block_on(host.verify_presentation(&map, &sp, NOW + 1)).unwrap();

        // Remove the reader from policy WITHOUT calling revoke_user_credentials.
        backend.put_space(hosted(&sp, &[], &[], false)).unwrap();
        let refused = block_on(host.verify_presentation(&map, &sp, NOW + 2));
        match refused {
            Err(SpaceError::Xrpc { status, error, .. }) => {
                assert_eq!(status, 401);
                assert_eq!(error, "CredentialRevoked");
            }
            other => panic!("expected CredentialRevoked after policy removal, got {other:?}"),
        }

        // Re-admitting the reader restores access to the still-valid credential.
        backend
            .put_space(hosted(&sp, &[&reader], &[], false))
            .unwrap();
        block_on(host.verify_presentation(&map, &sp, NOW + 3)).unwrap();

        // The holder lookup is exposed on the backend trait.
        let jti = petrel_spaces::inspect_credential_token_unverified(&out.credential)
            .unwrap()
            .1
            .jti;
        assert_eq!(
            block_on(backend.credential_holder(&sp, &jti)).unwrap(),
            Some(reader)
        );
    }

    /// Item 2 (compat): a backend that keeps the default `credential_holder` (None) still
    /// compiles and skips the live re-check.
    #[test]
    fn default_credential_holder_is_none() {
        struct Wrapper(InMemorySpaceHostBackend);
        impl SpaceHostBackend for Wrapper {
            fn get_space<'a>(
                &'a self,
                space: &'a SpaceRef,
            ) -> petrel_spaces::BoxFuture<'a, petrel_spaces::Result<Option<HostedSpace>>>
            {
                self.0.get_space(space)
            }
            fn is_sync_authorized<'a>(
                &'a self,
                space: &'a SpaceRef,
                user: &'a Did,
            ) -> petrel_spaces::BoxFuture<'a, petrel_spaces::Result<bool>> {
                self.0.is_sync_authorized(space, user)
            }
            fn record_issued_credential<'a>(
                &'a self,
                space: &'a SpaceRef,
                user: &'a Did,
                jti: &'a str,
                expires_at: i64,
            ) -> petrel_spaces::BoxFuture<'a, petrel_spaces::Result<()>> {
                self.0
                    .record_issued_credential(space, user, jti, expires_at)
            }
            fn is_credential_revoked<'a>(
                &'a self,
                space: &'a SpaceRef,
                jti: &'a str,
            ) -> petrel_spaces::BoxFuture<'a, petrel_spaces::Result<bool>> {
                self.0.is_credential_revoked(space, jti)
            }
            fn revoke_user_credentials<'a>(
                &'a self,
                space: &'a SpaceRef,
                user: &'a Did,
            ) -> petrel_spaces::BoxFuture<'a, petrel_spaces::Result<Vec<String>>> {
                self.0.revoke_user_credentials(space, user)
            }
            fn upsert_writer<'a>(
                &'a self,
                space: &'a SpaceRef,
                repo: &'a Did,
                repo_rev: &'a Tid,
                data: &'a [u8],
                space_rev: &'a Tid,
            ) -> petrel_spaces::BoxFuture<'a, petrel_spaces::Result<Option<Tid>>> {
                self.0.upsert_writer(space, repo, repo_rev, data, space_rev)
            }
            fn remove_writer<'a>(
                &'a self,
                space: &'a SpaceRef,
                repo: &'a Did,
                space_rev: &'a Tid,
                now_secs: i64,
            ) -> petrel_spaces::BoxFuture<'a, petrel_spaces::Result<Option<Option<Tid>>>>
            {
                self.0.remove_writer(space, repo, space_rev, now_secs)
            }
            fn list_writers<'a>(
                &'a self,
                space: &'a SpaceRef,
                cursor: Option<&'a str>,
                limit: usize,
            ) -> petrel_spaces::BoxFuture<'a, petrel_spaces::Result<Vec<petrel_spaces::WriterState>>>
            {
                self.0.list_writers(space, cursor, limit)
            }
            fn save_registration(
                &self,
                reg: petrel_spaces::NotifyRegistration,
            ) -> petrel_spaces::BoxFuture<'_, petrel_spaces::Result<()>> {
                self.0.save_registration(reg)
            }
            fn confirm_registration<'a>(
                &'a self,
                space: &'a SpaceRef,
                endpoint: &'a str,
                token: &'a str,
                challenge: &'a str,
            ) -> petrel_spaces::BoxFuture<'a, petrel_spaces::Result<bool>> {
                self.0
                    .confirm_registration(space, endpoint, token, challenge)
            }
        }
        let sp = space("3l2srv2deflt0");
        let user = Did::parse("did:plc:srvdefault1111111111111").unwrap();
        let w = Wrapper(InMemorySpaceHostBackend::new());
        block_on(w.record_issued_credential(&sp, &user, "jti-d", NOW + 600)).unwrap();
        assert_eq!(block_on(w.credential_holder(&sp, "jti-d")).unwrap(), None);
    }

    /// Item 3: issued / revoked credential bookkeeping is pruned past expiry + 60 s.
    #[test]
    fn in_memory_backend_prunes_expired_credential_bookkeeping() {
        let sp = space("3l2srv3prune0");
        let a = Did::parse("did:plc:srvprunea111111111111111").unwrap();
        let b = Did::parse("did:plc:srvpruneb111111111111111").unwrap();
        let backend = InMemorySpaceHostBackend::new();

        for i in 0..50 {
            block_on(backend.record_issued_credential(&sp, &a, &format!("a-{i}"), NOW + 600))
                .unwrap();
        }
        block_on(backend.record_issued_credential(&sp, &b, "b-0", NOW + 600)).unwrap();
        let revoked = block_on(backend.revoke_user_credentials(&sp, &b)).unwrap();
        assert_eq!(revoked, vec!["b-0".to_owned()]);
        assert_eq!(backend.tracked_credential_counts().unwrap(), (50, 1));
        assert!(block_on(backend.is_credential_revoked(&sp, "b-0")).unwrap());

        // Still within exp + 60 s: nothing pruned.
        backend.prune_expired(NOW + 600 + 60).unwrap();
        assert_eq!(backend.tracked_credential_counts().unwrap(), (50, 1));
        assert!(block_on(backend.is_credential_revoked(&sp, "b-0")).unwrap());

        // Automatic pruning on insert: a credential issued after the old ones are > 60 s past
        // exp (issue time lower bound = exp - MAX_CREDENTIAL_LIFETIME_SECS) drops them.
        let later_exp = NOW + 600 + 61 + 3600;
        block_on(backend.record_issued_credential(&sp, &a, "a-late", later_exp)).unwrap();
        assert_eq!(backend.tracked_credential_counts().unwrap(), (1, 0));
        assert_eq!(
            block_on(backend.credential_holder(&sp, "a-0")).unwrap(),
            None
        );
        assert_eq!(
            block_on(backend.credential_holder(&sp, "a-late")).unwrap(),
            Some(a.clone())
        );

        // Explicit pruning by wall time.
        backend.prune_expired(later_exp + 61).unwrap();
        assert_eq!(backend.tracked_credential_counts().unwrap(), (0, 0));
        assert_eq!(
            block_on(backend.revoke_user_credentials(&sp, &a))
                .unwrap()
                .len(),
            0
        );
    }

    /// Item 5: the attestation issuer quota is keyed by client_id ORIGIN, so many client_id
    /// URLs on one host share a single quota.
    #[test]
    fn attestation_issuer_quota_is_keyed_by_client_id_origin() {
        let host_did = host_did();
        let client_kp = SigningKeyPair::generate_p256().unwrap();
        let mut jwks = StaticClientJwksResolver::new();
        let ids = [
            "https://app.example.com/a/client-metadata.json",
            "https://app.example.com/b/client-metadata.json",
            "https://app.example.com/c/client-metadata.json",
        ];
        for id in ids {
            jwks.insert_keypair(id, "key-1", &client_kp).unwrap();
        }
        let other_origin = "https://other.example.com/client-metadata.json";
        jwks.insert_keypair(other_origin, "key-1", &client_kp)
            .unwrap();

        let host = SpaceHost::with_in_memory_replay(
            host_did.clone(),
            SigningKeyPair::generate_p256().unwrap(),
            Arc::new(InMemorySpaceHostBackend::new()),
            Arc::new(StaticDidResolver::new()),
        )
        .with_attestation_replay_store(Arc::new(
            InMemorySignatureReplayCache::default().with_per_issuer_limit(2),
        ));
        let verify = |id: &str, jti: &str| {
            let att = mint_client_attestation_token(
                &client_kp,
                id,
                &host_did,
                "key-1",
                NOW,
                None,
                Some(jti),
            )
            .unwrap();
            block_on(host.verify_client_attestation(&att, NOW + 1, &jwks))
        };
        verify(ids[0], "att-1").unwrap();
        verify(ids[1], "att-2").unwrap();
        assert!(
            matches!(
                verify(ids[2], "att-3"),
                Err(SpaceError::TooManyRequests { .. })
            ),
            "distinct client_id paths on one origin must share the issuer quota"
        );
        // Another origin has its own quota; replay key stays per client_id + jti.
        verify(other_origin, "att-1").unwrap();
        assert!(matches!(
            verify(other_origin, "att-1"),
            Err(SpaceError::TokenRejected { .. })
        ));
    }

    /// Item 6: notifyRepoUpdate gives non-writers a uniform Forbidden (no existence oracle);
    /// only allowed writers see the deleted-space distinction.
    #[test]
    fn notify_repo_update_has_no_existence_oracle_for_non_writers() {
        let writer = Did::parse("did:plc:srvwriter66666666666666").unwrap();
        let outsider = Did::parse("did:plc:srvoutsider6666666666666").unwrap();
        let exists = space("3l2srv6exists");
        let deleted = space("3l2srv6delete");
        let missing = space("3l2srv6missng");
        let backend = Arc::new(InMemorySpaceHostBackend::new());
        backend
            .put_space(hosted(&exists, &[], &[&writer], false))
            .unwrap();
        backend
            .put_space(hosted(&deleted, &[], &[&writer], true))
            .unwrap();
        let host = SpaceHost::with_in_memory_replay(
            host_did(),
            SigningKeyPair::generate_p256().unwrap(),
            backend.clone(),
            Arc::new(StaticDidResolver::new()),
        );
        let rev = Tid::parse("3l2aaaaaaaaaa").unwrap();
        let notify = |caller: &Did, sp: &SpaceRef| {
            let space_rev = backend.next_space_rev(1_800_000_000_000_000).unwrap();
            block_on(host.handle_notify_repo_update(
                caller,
                &NotifyRepoUpdateInput::new(
                    sp.clone(),
                    caller.clone(),
                    rev.clone(),
                    AtBytes(vec![0_u8; 32]),
                ),
                space_rev,
                NOW,
            ))
        };
        for sp in [&exists, &deleted, &missing] {
            assert!(
                matches!(notify(&outsider, sp), Err(SpaceError::Forbidden(_))),
                "non-writer must get Forbidden for {sp}"
            );
        }
        assert!(matches!(
            notify(&writer, &deleted),
            Err(SpaceError::SpaceDeleted(_))
        ));
        assert!(matches!(
            notify(&writer, &missing),
            Err(SpaceError::Forbidden(_))
        ));
        notify(&writer, &exists).unwrap();
    }

    /// Item 8: issuer-pinned credential verification rejects a foreign `iss` offline, before
    /// any DID resolution (the unpinned variant resolves it).
    #[test]
    fn issuer_pinned_credential_verification_rejects_foreign_iss_offline() {
        let host_did = host_did();
        let attacker_did = Did::parse("did:web:attacker.example.com").unwrap();
        let attacker_kp = SigningKeyPair::generate_p256().unwrap();
        let host_kp = SigningKeyPair::generate_p256().unwrap();
        let proof_kp = SigningKeyPair::generate_p256().unwrap();
        let attacker_space = parse_space_ref(
            "at:space/did:web:attacker.example.com/blue.catbird.mlsChat/3l2srv8atk01",
        )
        .unwrap();
        let mut inner = StaticDidResolver::new();
        inner.insert_keypair(&attacker_did, &attacker_kp, None);
        inner.insert_keypair(&host_did, &host_kp, None);
        let calls = Arc::new(AtomicUsize::new(0));
        let resolver = CountingResolver {
            inner,
            calls: calls.clone(),
        };

        let cred = mint_credential_token(
            &attacker_kp,
            &attacker_did,
            &attacker_space,
            &proof_kp.did_key().unwrap(),
            NOW,
            NOW + 600,
            Some("jti-srv8"),
            None,
        )
        .unwrap();
        let hdrs = sign_credential_request_minimal(&cred, &proof_kp, host_did.as_str()).unwrap();
        let mut map = HeaderMap::new();
        hdrs.apply_to_header_map(&mut map).unwrap();

        assert!(matches!(
            block_on(verify_credential_request_for_issuer(
                &map,
                host_did.as_str(),
                &host_did,
                NOW,
                &resolver,
            )),
            Err(SpaceError::Unauthorized(_))
        ));
        assert!(matches!(
            block_on(verify_credential_headers_for_issuer(
                &hdrs.authorization,
                &hdrs.atproto_space_audience,
                &hdrs.signature_input,
                &hdrs.signature,
                host_did.as_str(),
                &host_did,
                NOW,
                petrel_spaces::MAX_HTTP_SIGNATURE_AGE_SECS,
                petrel_spaces::MAX_HTTP_SIGNATURE_SKEW_SECS,
                petrel_spaces::MAX_NONCE_BYTES,
                &resolver,
            )),
            Err(SpaceError::Unauthorized(_))
        ));
        assert_eq!(calls.load(Ordering::SeqCst), 0);

        // Pinned to the matching issuer: verifies (and resolves exactly that issuer).
        block_on(verify_credential_request_for_issuer(
            &map,
            host_did.as_str(),
            &attacker_did,
            NOW,
            &resolver,
        ))
        .unwrap();
        assert_eq!(calls.load(Ordering::SeqCst), 1);
    }
}

#[cfg(not(target_arch = "wasm32"))]
mod p1_remediation_tests {
    use super::*;
    use http::HeaderMap;
    use petrel_api::generated::com::atproto::space::{
        authorize_space_sync::Notify, confirm_registration::Input as ConfirmRegistrationInput,
        get_delegation_token::Output as GetDelegationTokenOutput,
    };
    use petrel_core::{Float, Uri};
    use petrel_spaces::{
        CredentialCache, HttpRegistrationConfirmer, InMemoryCredentialCache, NotifyRegistration,
        PdsDelegationMinter, SpaceError, constant_time_eq, mint_delegation_token_with_cnf,
        sign_credential_request_with_params, validate_notify_endpoint,
    };
    use std::sync::atomic::{AtomicBool, AtomicUsize, Ordering};

    const NOW: i64 = 1_800_000_000;

    fn test_host_did() -> Did {
        Did::parse("did:web:host.example.com").unwrap()
    }

    fn test_space(skey: &str) -> SpaceRef {
        parse_space_ref(&format!(
            "at:space/did:web:host.example.com/blue.catbird.mlsChat/{skey}"
        ))
        .unwrap()
    }

    #[test]
    #[allow(clippy::too_many_lines, clippy::similar_names)]
    fn cr06_notify_ssrf_token_keying_sync_confirm_before_persist_preauth_deleted_and_space_rev() {
        let host_did = test_host_did();
        let host_kp = SigningKeyPair::generate_p256().unwrap();
        let reader_a = Did::parse("did:plc:cr06readera1111111111111").unwrap();
        let reader_b = Did::parse("did:plc:cr06readerb1111111111111").unwrap();
        let writer = Did::parse("did:plc:cr06writer11111111111111").unwrap();
        let reader_a_kp = SigningKeyPair::generate_p256().unwrap();
        let reader_b_kp = SigningKeyPair::generate_p256().unwrap();
        let holder_a = SigningKeyPair::generate_p256().unwrap().did_key().unwrap();
        let holder_b = SigningKeyPair::generate_p256().unwrap().did_key().unwrap();

        let mut static_resolver = StaticDidResolver::new();
        static_resolver.insert_keypair(&reader_a, &reader_a_kp, None);
        static_resolver.insert_keypair(&reader_b, &reader_b_kp, None);
        let resolver = Arc::new(static_resolver);

        let sp = test_space("3l2cr06space1");
        let sp_deleted = test_space("3l2cr06del001");
        let backend = Arc::new(InMemorySpaceHostBackend::new());
        backend
            .put_space(petrel_spaces::HostedSpace {
                space: sp.clone(),
                policy: OutputPolicy::MemberspacePolicy(Box::new(MemberspacePolicy::new())),
                allowed_readers: HashSet::from([reader_a.clone(), reader_b.clone()]),
                allowed_writers: HashSet::from([writer.clone()]),
                deleted: false,
            })
            .unwrap();
        backend
            .put_space(petrel_spaces::HostedSpace {
                space: sp_deleted.clone(),
                policy: OutputPolicy::MemberspacePolicy(Box::new(MemberspacePolicy::new())),
                allowed_readers: HashSet::from([reader_a.clone()]),
                allowed_writers: HashSet::new(),
                deleted: true,
            })
            .unwrap();

        // 1. SSRF / HTTPS URL validation on validate_notify_endpoint.
        for bad_url in [
            "http://sync.example.com/notify",
            "ws://sync.example.com/notify",
            "wss://sync.example.com/notify",
            "https://127.0.0.1/notify",
            "https://169.254.169.254/latest/meta-data",
            "https://10.0.0.1/notify",
            "https://[::1]/notify",
            "https://localhost/notify",
            "https://localhost./notify",
            "https://sub.localhost/notify",
            "https://sub.localhost./notify",
            "https://user:pass@sync.example.com/notify",
            "https://sync.example.com/notify?q=1",
            "https://sync.example.com/notify#frag",
            "not-a-url",
            "",
        ] {
            assert!(
                validate_notify_endpoint(bad_url, false).is_err(),
                "expected validate_notify_endpoint(false) to reject {bad_url:?}"
            );
        }
        // Even with allow_development=true, WebSocket schemes and non-canonical localhost aliases are rejected.
        for bad_dev_url in [
            "ws://127.0.0.1:8080/notify",
            "wss://sync.example.com/notify",
            "http://sync.example.com/notify",
            "https://localhost./notify",
            "http://localhost./notify",
            "https://sub.localhost/notify",
            "http://sub.localhost/notify",
        ] {
            assert!(
                validate_notify_endpoint(bad_dev_url, true).is_err(),
                "expected validate_notify_endpoint(true) to reject {bad_dev_url:?}"
            );
        }
        assert!(validate_notify_endpoint("https://sync.example.com/notify", false).is_ok());
        assert!(validate_notify_endpoint("http://localhost:8080/notify", true).is_ok());
        assert!(validate_notify_endpoint("http://127.0.0.1:8080/notify", true).is_ok());

        // 2. Pre-auth uniform SpaceDeleted even with missing delegation token.
        let host_no_confirmer = SpaceHost::with_in_memory_replay(
            host_did.clone(),
            host_kp.clone(),
            backend.clone(),
            resolver.clone(),
        );
        assert_eq!(
            block_on(host_no_confirmer.handle_authorize_space_sync(
                &AuthorizeSpaceSyncInput::new(sp_deleted.clone(), holder_a.clone()),
                None,
                NOW,
            ))
            .unwrap_err(),
            SpaceError::SpaceDeleted(sp_deleted.as_str().to_owned())
        );

        let make_del = |kp: &SigningKeyPair, iss: &Did, cnf: &str, jti: &str| {
            mint_delegation_token_with_cnf(
                kp,
                iss,
                &host_did,
                &sp,
                Some(cnf),
                NOW,
                NOW + 60,
                Some(jti),
                None,
            )
            .unwrap()
        };

        // 3. SSRF endpoint rejected before confirmation/persistence; empty or >512B token rejected.
        let mut bad_notify = AuthorizeSpaceSyncInput::new(sp.clone(), holder_a.clone());
        bad_notify.notify = Some(Notify::new(
            Uri::parse("https://169.254.169.254/latest").unwrap(),
            "tok".into(),
        ));
        assert!(matches!(
            block_on(host_no_confirmer.handle_authorize_space_sync(
                &bad_notify,
                Some(&make_del(&reader_a_kp, &reader_a, &holder_a, "j-ssrf")),
                NOW,
            )),
            Err(SpaceError::InvalidUri(_))
        ));

        let mut empty_tok = AuthorizeSpaceSyncInput::new(sp.clone(), holder_a.clone());
        empty_tok.notify = Some(Notify::new(
            Uri::parse("https://sync.example.com/notify").unwrap(),
            String::new(),
        ));
        assert!(matches!(
            block_on(host_no_confirmer.handle_authorize_space_sync(
                &empty_tok,
                Some(&make_del(&reader_a_kp, &reader_a, &holder_a, "j-empty")),
                NOW,
            )),
            Err(SpaceError::MalformedPayload(_))
        ));

        // 4. Without a RegistrationConfirmer configured, notify fails closed and persists nothing.
        let mut ok_notify = AuthorizeSpaceSyncInput::new(sp.clone(), holder_a.clone());
        ok_notify.notify = Some(Notify::new(
            Uri::parse("https://sync.example.com/notify").unwrap(),
            "token-a".into(),
        ));
        assert!(matches!(
            block_on(host_no_confirmer.handle_authorize_space_sync(
                &ok_notify,
                Some(&make_del(&reader_a_kp, &reader_a, &holder_a, "j-noconf")),
                NOW,
            )),
            Err(SpaceError::Configuration(_))
        ));
        assert_eq!(backend.registrations(&sp).unwrap().len(), 0);

        // 5. Synchronous HTTP confirmRegistration: mismatch / error -> RegistrationNotConfirmed, NOTHING persisted!
        let fail_confirm = Arc::new(AtomicBool::new(true));
        let fail_confirm_c = fail_confirm.clone();
        let confirm_hits = Arc::new(AtomicUsize::new(0));
        let confirm_hits_c = confirm_hits.clone();
        let transport_impl = Arc::new(ScriptedTransport::default());
        transport_impl.push(move |req| {
            let uri_str = req.uri().to_string();
            if uri_str
                == "https://sync.example.com/notify/xrpc/com.atproto.space.confirmRegistration"
            {
                confirm_hits_c.fetch_add(1, Ordering::SeqCst);
                let body: ConfirmRegistrationInput = serde_json::from_slice(req.body()).unwrap();
                if fail_confirm_c.load(Ordering::SeqCst) {
                    return Some(json_resp(
                        200,
                        &ConfirmRegistrationOutput::new("wrong-challenge".into()),
                    ));
                }
                return Some(json_resp(
                    200,
                    &ConfirmRegistrationOutput::new(body.challenge),
                ));
            }
            None
        });
        let transport: SharedTransport = transport_impl;
        let host =
            SpaceHost::with_in_memory_replay(host_did.clone(), host_kp, backend.clone(), resolver)
                .with_registration_confirmer(Arc::new(HttpRegistrationConfirmer::new(transport)));

        let err = block_on(host.handle_authorize_space_sync(
            &ok_notify,
            Some(&make_del(&reader_a_kp, &reader_a, &holder_a, "j-badchal")),
            NOW,
        ))
        .unwrap_err();
        assert!(matches!(
            err,
            SpaceError::Xrpc {
                status: 400,
                ref error,
                ..
            } if error == "RegistrationNotConfirmed"
        ));
        assert_eq!(confirm_hits.load(Ordering::SeqCst), 1);
        assert!(
            backend.registrations(&sp).unwrap().is_empty(),
            "failed confirmation must not persist any registration"
        );

        // 6. Successful synchronous confirm persists confirmed=true; spaceRev is None before first write.
        fail_confirm.store(false, Ordering::SeqCst);
        let (out_a, reg_a) = block_on(host.handle_authorize_space_sync(
            &ok_notify,
            Some(&make_del(&reader_a_kp, &reader_a, &holder_a, "j-oka")),
            NOW,
        ))
        .unwrap();
        assert_eq!(out_a.space_rev, None);
        let reg_a = reg_a.unwrap();
        assert!(reg_a.confirmed);
        assert_eq!(reg_a.token.as_str(), "token-a");

        // 7. Keyed by (space, endpoint, token): Reader B registering SAME endpoint with token-b
        // does NOT overwrite Reader A's registration!
        let mut notify_b = AuthorizeSpaceSyncInput::new(sp.clone(), holder_b.clone());
        notify_b.notify = Some(Notify::new(
            Uri::parse("https://sync.example.com/notify").unwrap(),
            "token-b".into(),
        ));
        let space_rev_1 = backend.next_space_rev(1_800_000_000_000_000).unwrap();
        let writer_rev_1 = Tid::parse("3l2cr26wrevaa").unwrap();
        block_on(host.handle_notify_repo_update(
            &writer,
            &NotifyRepoUpdateInput::new(
                sp.clone(),
                writer.clone(),
                writer_rev_1,
                AtBytes(vec![0x11_u8; 32]),
            ),
            space_rev_1.clone(),
            NOW,
        ))
        .unwrap();

        let (out_b, reg_b) = block_on(host.handle_authorize_space_sync(
            &notify_b,
            Some(&make_del(&reader_b_kp, &reader_b, &holder_b, "j-okb")),
            NOW,
        ))
        .unwrap();
        assert_eq!(out_b.space_rev, Some(space_rev_1));
        assert!(reg_b.unwrap().confirmed);

        let all_regs = backend.registrations(&sp).unwrap();
        assert_eq!(
            all_regs.len(),
            2,
            "distinct tokens must not overwrite each other"
        );
        assert!(all_regs.iter().any(|r| r.token.as_str() == "token-a"));
        assert!(all_regs.iter().any(|r| r.token.as_str() == "token-b"));

        // Direct backend confirmation lookup via SHA-256(token) key + constant-time verification.
        assert!(
            block_on(petrel_spaces::SpaceHostBackend::confirm_registration(
                backend.as_ref(),
                &sp,
                "https://sync.example.com/notify",
                "token-a",
                reg_a.challenge.as_str(),
            ))
            .unwrap()
        );
        assert!(
            !block_on(petrel_spaces::SpaceHostBackend::confirm_registration(
                backend.as_ref(),
                &sp,
                "https://sync.example.com/notify",
                "token-b",
                reg_a.challenge.as_str(),
            ))
            .unwrap()
        );
        assert!(
            !block_on(petrel_spaces::SpaceHostBackend::confirm_registration(
                backend.as_ref(),
                &sp,
                "https://sync.example.com/notify",
                "token-wrong",
                reg_a.challenge.as_str(),
            ))
            .unwrap()
        );
    }

    #[test]
    #[allow(clippy::too_many_lines)]
    fn cr07_sync_writer_ops_validation_and_phantom_op_compaction() {
        let host_did = test_host_did();
        let space = test_space("3l2cr07space1");
        let writer_did = Did::parse("did:plc:cr07writer11111111111111").unwrap();
        let reader_did = Did::parse("did:plc:cr07reader11111111111111").unwrap();
        let host_kp = SigningKeyPair::generate_p256().unwrap();
        let reader_kp = SigningKeyPair::generate_p256().unwrap();
        let (kem_sk, kem_did_key) = generate_p256_keypair().unwrap();

        let col = Nsid::parse("blue.catbird.mlsChat.message").unwrap();
        let rkey_real = RecordKey::parse("3l2cr07real01").unwrap();
        let rkey_phantom = RecordKey::parse("3l2cr07phant1").unwrap();
        let rkey_existing = RecordKey::parse("3l2cr07exist1").unwrap();

        let mk_val = |txt: &str| {
            let mut m = BTreeMap::new();
            m.insert("text".to_owned(), Value::String(txt.to_owned()));
            Value::Object(m.into())
        };
        let real_v1 = mk_val("real-v1");
        let real_v2 = mk_val("real-v2");
        let phantom_val = mk_val("injected-phantom");
        let exist_val = mk_val("existing");

        let real_cid_1 = Cid::for_dag_cbor(&encode(&real_v1));
        let real_cid_2 = Cid::for_dag_cbor(&encode(&real_v2));
        let phantom_cid = Cid::for_dag_cbor(&encode(&phantom_val));
        let exist_cid = Cid::for_dag_cbor(&encode(&exist_val));
        let real_path = format!("{col}/{rkey_real}");
        let exist_path = format!("{col}/{rkey_existing}");

        let host_doc_json = serde_json::json!({
            "id": host_did.as_str(),
            "service": [{
                "id": "#atproto_space",
                "type": "AtprotoSpaceHost",
                "serviceEndpoint": "https://host.example.com"
            }],
            "verificationMethod": [{
                "id": format!("{host_did}#atproto"),
                "type": "Multikey",
                "controller": host_did.as_str(),
                "publicKeyMultibase": host_kp.did_key().unwrap().strip_prefix("did:key:").unwrap()
            }]
        });
        let writer_doc_json = serde_json::json!({
            "id": writer_did.as_str(),
            "service": [{
                "id": "#atproto_pds",
                "type": "AtprotoPersonalDataServer",
                "serviceEndpoint": "https://pds.example.com"
            }],
            "verificationMethod": [{
                "id": format!("{writer_did}#atproto_kem"),
                "type": "P256KeyAgreement",
                "controller": writer_did.as_str(),
                "publicKeyMultibase": kem_did_key.strip_prefix("did:key:").unwrap()
            }]
        });

        let scripted_pages: Arc<std::sync::Mutex<Vec<ListRepoOpsOutput>>> =
            Arc::new(std::sync::Mutex::new(Vec::new()));
        let scripted_pages_c = scripted_pages.clone();
        let space_c = space.clone();
        let host_did_c = host_did.clone();
        let host_kp_c = host_kp.clone();
        let writer_did_c = writer_did.clone();

        let transport_impl = Arc::new(ScriptedTransport::default());
        transport_impl.push(move |req| {
            let uri_str = req.uri().to_string();
            if uri_str == "https://host.example.com/.well-known/did.json" {
                return Some(json_resp(200, &host_doc_json));
            }
            if uri_str == format!("https://plc.directory/{writer_did_c}") {
                return Some(json_resp(200, &writer_doc_json));
            }
            if uri_str.contains("/xrpc/com.atproto.space.authorizeSpaceSync") {
                let input: AuthorizeSpaceSyncInput = serde_json::from_slice(req.body()).unwrap();
                let jwt = mint_credential_token(
                    &host_kp_c,
                    &host_did_c,
                    &space_c,
                    &input.credential_key,
                    NOW,
                    NOW + 600,
                    Some("jti-cr07"),
                    None,
                )
                .unwrap();
                return Some(json_resp(
                    200,
                    &petrel_api::generated::com::atproto::space::authorize_space_sync::Output::new(
                        jwt,
                    ),
                ));
            }
            if uri_str.contains("/xrpc/com.atproto.space.listRepoOps") {
                let accept = parse_accept_signature(
                    req.headers()
                        .get("accept-signature")
                        .unwrap()
                        .to_str()
                        .unwrap(),
                )
                .unwrap();
                let secret = decapsulate_p256(&kem_sk, &accept.keyid).unwrap();
                let page = scripted_pages_c.lock().unwrap().remove(0);
                let data_arr: [u8; 32] = page.commit.data.0.as_slice().try_into().unwrap();
                let mac = sign_commit_mac(
                    &secret,
                    &space_c,
                    &writer_did_c,
                    &page.commit.rev,
                    &data_arr,
                    &accept.keyid,
                )
                .unwrap();
                return Some(
                    Response::builder()
                        .status(200)
                        .header("content-type", "application/json")
                        .header("atproto-space-commit", mac.covered_signature)
                        .header("signature-input", mac.signature_input)
                        .header("signature", mac.signature)
                        .body(Bytes::from(serde_json::to_vec(&page).unwrap()))
                        .unwrap(),
                );
            }
            None
        });

        let transport: SharedTransport = transport_impl;
        let host_resolver = Arc::new(SpaceHostResolver::new(transport.clone()));
        let minter = Arc::new(LocalMinter {
            reader_did,
            reader_kp,
            host_did: host_did.clone(),
            now: NOW,
        });
        let exchanger = Arc::new(HttpCredentialExchanger::new(
            transport.clone(),
            host_resolver.clone(),
            minter,
        ));
        let cred_mgr = Arc::new(SpaceCredentialManager::new(exchanger));
        let engine = SpaceSyncEngine::new(transport, cred_mgr, host_resolver);
        let pds_url = Url::parse("https://pds.example.com").unwrap();

        let rev_since = Tid::parse("3l2cr27revaaf").unwrap();
        let rev_old = Tid::parse("3l2cr27revaae").unwrap();
        let rev_1 = Tid::parse("3l2cr27revaba").unwrap();
        let rev_2 = Tid::parse("3l2cr27revaca").unwrap();

        let mut base_records = BTreeMap::new();
        base_records.insert(exist_path.clone(), exist_cid.clone());
        let mut base_hash = SpaceSetHash::new();
        base_hash.add(&exist_path, &exist_cid.to_string());

        // Case 1: Delete op with `value: Some(...)` must be rejected.
        {
            let mut bad_del = OpEntry::new(
                rev_1.clone(),
                col.clone(),
                rkey_existing.clone(),
                None,
                Some(CidString::parse(exist_cid.to_string()).unwrap()),
            );
            bad_del.value = Some(exist_val.clone());
            let commit = Commit::new(
                1,
                writer_did.clone(),
                space.clone(),
                rev_1.clone(),
                AtBytes(SpaceSetHash::new().digest().to_vec()),
            );
            *scripted_pages.lock().unwrap() = vec![ListRepoOpsOutput::new(vec![bad_del], commit)];
            let mut r = base_records.clone();
            let mut h = base_hash.clone();
            assert!(matches!(
                block_on(engine.sync_writer_ops_verified(
                    &space,
                    &writer_did,
                    &pds_url,
                    None,
                    Some(&rev_since),
                    &mut r,
                    &mut h,
                    NOW,
                )),
                Err(SpaceError::MalformedPayload(_))
            ));
            assert_eq!(r, base_records);
        }

        // Case 2: commit.rev < since rejected; cross-page commit.rev regression rejected.
        {
            let commit_old = Commit::new(
                1,
                writer_did.clone(),
                space.clone(),
                rev_old.clone(),
                AtBytes(base_hash.digest().to_vec()),
            );
            *scripted_pages.lock().unwrap() = vec![ListRepoOpsOutput::new(vec![], commit_old)];
            let mut r = base_records.clone();
            let mut h = base_hash.clone();
            assert!(matches!(
                block_on(engine.sync_writer_ops_verified(
                    &space,
                    &writer_did,
                    &pds_url,
                    None,
                    Some(&rev_since),
                    &mut r,
                    &mut h,
                    NOW,
                )),
                Err(SpaceError::MalformedPayload(_))
            ));

            let mut p1 = ListRepoOpsOutput::new(
                vec![],
                Commit::new(
                    1,
                    writer_did.clone(),
                    space.clone(),
                    rev_2.clone(),
                    AtBytes(base_hash.digest().to_vec()),
                ),
            );
            p1.cursor = Some("p2".into());
            let p2 = ListRepoOpsOutput::new(
                vec![],
                Commit::new(
                    1,
                    writer_did.clone(),
                    space.clone(),
                    rev_1.clone(),
                    AtBytes(base_hash.digest().to_vec()),
                ),
            );
            *scripted_pages.lock().unwrap() = vec![p1, p2];
            assert!(matches!(
                block_on(engine.sync_writer_ops_verified(
                    &space,
                    &writer_did,
                    &pds_url,
                    None,
                    Some(&rev_since),
                    &mut r,
                    &mut h,
                    NOW,
                )),
                Err(SpaceError::MalformedPayload(_))
            ));
        }

        // Case 3: op.prev mismatch (claiming create over an existing path) rejected.
        {
            let mut bad_prev = OpEntry::new(
                rev_1.clone(),
                col.clone(),
                rkey_existing.clone(),
                Some(CidString::parse(real_cid_1.to_string()).unwrap()),
                None, // wrong: existing record has exist_cid!
            );
            bad_prev.value = Some(real_v1.clone());
            let commit = Commit::new(
                1,
                writer_did.clone(),
                space.clone(),
                rev_1.clone(),
                AtBytes(base_hash.digest().to_vec()),
            );
            *scripted_pages.lock().unwrap() = vec![ListRepoOpsOutput::new(vec![bad_prev], commit)];
            let mut r = base_records.clone();
            let mut h = base_hash.clone();
            assert!(matches!(
                block_on(engine.sync_writer_ops_verified(
                    &space,
                    &writer_did,
                    &pds_url,
                    None,
                    Some(&rev_since),
                    &mut r,
                    &mut h,
                    NOW,
                )),
                Err(SpaceError::DataHashMismatch { .. })
            ));
        }

        // Case 4: Unsafe integer (> 2^53 - 1) and Float in op.value rejected.
        {
            let mut unsafe_map = BTreeMap::new();
            unsafe_map.insert(
                "big".to_owned(),
                Value::Integer(petrel_spaces::SAFE_INT_MAX + 1),
            );
            let unsafe_val = Value::Object(unsafe_map.into());
            let unsafe_cid = Cid::for_dag_cbor(&encode(&unsafe_val));
            let mut op = OpEntry::new(
                rev_1.clone(),
                col.clone(),
                rkey_real.clone(),
                Some(CidString::parse(unsafe_cid.to_string()).unwrap()),
                None,
            );
            op.value = Some(unsafe_val);
            let mut expected_h = base_hash.clone();
            expected_h.add(&real_path, &unsafe_cid.to_string());
            let commit = Commit::new(
                1,
                writer_did.clone(),
                space.clone(),
                rev_1.clone(),
                AtBytes(expected_h.digest().to_vec()),
            );
            *scripted_pages.lock().unwrap() = vec![ListRepoOpsOutput::new(vec![op], commit)];
            let mut r = base_records.clone();
            let mut h = base_hash.clone();
            assert!(matches!(
                block_on(engine.sync_writer_ops_verified(
                    &space,
                    &writer_did,
                    &pds_url,
                    None,
                    Some(&rev_since),
                    &mut r,
                    &mut h,
                    NOW,
                )),
                Err(SpaceError::UnsafeInteger(_))
            ));

            // Also reject Value::Float (cannot be safely encoded into DAG-CBOR).
            let mut float_map = BTreeMap::new();
            float_map.insert("f".to_owned(), Value::Float(Float::new(1.5).unwrap()));
            let mut fop = OpEntry::new(
                rev_1.clone(),
                col.clone(),
                rkey_real.clone(),
                Some(CidString::parse(real_cid_1.to_string()).unwrap()),
                None,
            );
            fop.value = Some(Value::Object(float_map.into()));
            let commit2 = Commit::new(
                1,
                writer_did.clone(),
                space.clone(),
                rev_1.clone(),
                AtBytes(base_hash.digest().to_vec()),
            );
            *scripted_pages.lock().unwrap() = vec![ListRepoOpsOutput::new(vec![fop], commit2)];
            assert!(matches!(
                block_on(engine.sync_writer_ops_verified(
                    &space,
                    &writer_did,
                    &pds_url,
                    None,
                    Some(&rev_since),
                    &mut r,
                    &mut h,
                    NOW,
                )),
                Err(SpaceError::UnsafeInteger(_))
            ));
        }

        // Case 5: Phantom create+delete LtHash cancellation injection is eliminated by compaction,
        // create+update collapses to one net create, and delete of existing emits one net delete!
        {
            let mut phantom_create = OpEntry::new(
                rev_1.clone(),
                col.clone(),
                rkey_phantom.clone(),
                Some(CidString::parse(phantom_cid.to_string()).unwrap()),
                None,
            );
            phantom_create.value = Some(phantom_val);
            let phantom_delete = OpEntry::new(
                rev_1.clone(),
                col.clone(),
                rkey_phantom.clone(),
                None,
                Some(CidString::parse(phantom_cid.to_string()).unwrap()),
            );
            let mut real_create = OpEntry::new(
                rev_1.clone(),
                col.clone(),
                rkey_real.clone(),
                Some(CidString::parse(real_cid_1.to_string()).unwrap()),
                None,
            );
            real_create.value = Some(real_v1);
            let mut real_update = OpEntry::new(
                rev_2.clone(),
                col.clone(),
                rkey_real.clone(),
                Some(CidString::parse(real_cid_2.to_string()).unwrap()),
                Some(CidString::parse(real_cid_1.to_string()).unwrap()),
            );
            real_update.value = Some(real_v2.clone());
            let exist_delete = OpEntry::new(
                rev_2.clone(),
                col.clone(),
                rkey_existing.clone(),
                None,
                Some(CidString::parse(exist_cid.to_string()).unwrap()),
            );

            let mut final_hash = SpaceSetHash::new();
            final_hash.add(&real_path, &real_cid_2.to_string());
            let commit = Commit::new(
                1,
                writer_did.clone(),
                space.clone(),
                rev_2.clone(),
                AtBytes(final_hash.digest().to_vec()),
            );
            *scripted_pages.lock().unwrap() = vec![ListRepoOpsOutput::new(
                vec![
                    phantom_create,
                    phantom_delete,
                    real_create,
                    real_update,
                    exist_delete,
                ],
                commit,
            )];

            let mut r = base_records.clone();
            let mut h = base_hash.clone();
            let synced = block_on(engine.sync_writer_ops_verified(
                &space,
                &writer_did,
                &pds_url,
                None,
                Some(&rev_since),
                &mut r,
                &mut h,
                NOW,
            ))
            .unwrap();
            assert_eq!(
                synced.ops.len(),
                2,
                "phantom create+delete must be compacted away"
            );
            assert!(
                synced.ops.iter().all(|o| o.rkey != rkey_phantom),
                "phantom rkey must not appear in compacted ops"
            );
            // Compacted create+update -> single net create with prev == None and final value.
            let net_real = synced.ops.iter().find(|o| o.rkey == rkey_real).unwrap();
            assert_eq!(net_real.prev, None);
            assert_eq!(
                net_real.cid.as_ref().map(CidString::as_str),
                Some(real_cid_2.to_string().as_str())
            );
            assert_eq!(net_real.value, Some(real_v2));
            // Compacted delete of existing -> prev == Some(exist_cid), cid == None.
            let net_del = synced.ops.iter().find(|o| o.rkey == rkey_existing).unwrap();
            assert_eq!(net_del.cid, None);
            assert_eq!(
                net_del.prev.as_ref().map(CidString::as_str),
                Some(exist_cid.to_string().as_str())
            );
            assert_eq!(r.len(), 1);
            assert_eq!(r.get(&real_path), Some(&real_cid_2));
        }
    }

    #[test]
    #[allow(clippy::too_many_lines)]
    fn cr08_scoping_access_jwt_invalidation_host_signature_ttl_and_idle_pruning() {
        let host_did = test_host_did();
        let host_kp = SigningKeyPair::generate_p256().unwrap();
        let rogue_kp = SigningKeyPair::generate_p256().unwrap();
        let alice = Did::parse("did:plc:cr08alice111111111111111").unwrap();
        let bob = Did::parse("did:plc:cr08bob11111111111111111").unwrap();
        let space = test_space("3l2cr08space1");

        // 1. InMemoryCredentialCache scopes strictly by (Did, SpaceRef).
        let proof_a = SigningKeyPair::generate_p256().unwrap();
        let proof_b = SigningKeyPair::generate_p256().unwrap();
        let cred_a = SpaceCredential::from_issued_jwt_at(
            mint_credential_token(
                &host_kp,
                &host_did,
                &space,
                &proof_a.did_key().unwrap(),
                NOW,
                NOW + 600,
                Some("jti-a"),
                None,
            )
            .unwrap(),
            proof_a,
            &space,
            None,
            NOW,
        )
        .unwrap();
        let cred_b = SpaceCredential::from_issued_jwt_at(
            mint_credential_token(
                &host_kp,
                &host_did,
                &space,
                &proof_b.did_key().unwrap(),
                NOW,
                NOW + 600,
                Some("jti-b"),
                None,
            )
            .unwrap(),
            proof_b,
            &space,
            None,
            NOW,
        )
        .unwrap();

        let cache = InMemoryCredentialCache::new();
        block_on(cache.put(&alice, cred_a.clone())).unwrap();
        block_on(cache.put(&bob, cred_b.clone())).unwrap();
        assert_eq!(
            block_on(cache.get(&alice, &space)).unwrap().unwrap().jti,
            "jti-a"
        );
        assert_eq!(
            block_on(cache.get(&bob, &space)).unwrap().unwrap().jti,
            "jti-b"
        );
        block_on(cache.invalidate_account(&alice)).unwrap();
        assert!(block_on(cache.get(&alice, &space)).unwrap().is_none());
        assert_eq!(
            block_on(cache.get(&bob, &space)).unwrap().unwrap().jti,
            "jti-b"
        );

        // 2. Far-future exp = i64::MAX (even with exp - iat <= 3600) is rejected by from_issued_jwt_at.
        let proof_pin = SigningKeyPair::generate_p256().unwrap();
        let pin_jwt = mint_credential_token(
            &host_kp,
            &host_did,
            &space,
            &proof_pin.did_key().unwrap(),
            i64::MAX - 600,
            i64::MAX,
            Some("jti-pin"),
            None,
        )
        .unwrap();
        assert!(matches!(
            SpaceCredential::from_issued_jwt_at(pin_jwt, proof_pin, &space, None, NOW),
            Err(SpaceError::TokenNotYetValid { .. })
        ));

        // 3. HttpCredentialExchanger verifies host signature + TTL and PdsDelegationMinter::update_access_jwt
        // automatically invalidates cached credentials in SpaceCredentialManager AND marks Authorization sensitive.
        let host_doc_json = serde_json::json!({
            "id": host_did.as_str(),
            "service": [{
                "id": "#atproto_space",
                "type": "AtprotoSpaceHost",
                "serviceEndpoint": "https://host.example.com"
            }],
            "verificationMethod": [{
                "id": format!("{host_did}#atproto"),
                "type": "Multikey",
                "controller": host_did.as_str(),
                "publicKeyMultibase": host_kp.did_key().unwrap().strip_prefix("did:key:").unwrap()
            }]
        });

        let use_rogue_sig = Arc::new(AtomicBool::new(false));
        let use_rogue_sig_c = use_rogue_sig.clone();
        let exchange_count = Arc::new(AtomicUsize::new(0));
        let exchange_count_c = exchange_count.clone();
        let saw_sensitive_bearer = Arc::new(AtomicBool::new(false));
        let saw_sensitive_bearer_c = saw_sensitive_bearer.clone();
        let last_bearer = Arc::new(std::sync::Mutex::new(String::new()));
        let last_bearer_c = last_bearer.clone();
        let host_did_c = host_did.clone();
        let host_kp_c = host_kp.clone();
        let rogue_kp_c = rogue_kp.clone();
        let space_c = space.clone();

        let transport_impl = Arc::new(ScriptedTransport::default());
        transport_impl.push(move |req| {
            let uri_str = req.uri().to_string();
            if uri_str == "https://host.example.com/.well-known/did.json" {
                return Some(json_resp(200, &host_doc_json));
            }
            if uri_str.contains("/xrpc/com.atproto.space.getDelegationToken") {
                let auth = req.headers().get(http::header::AUTHORIZATION).unwrap();
                saw_sensitive_bearer_c.store(auth.is_sensitive(), Ordering::SeqCst);
                *last_bearer_c.lock().unwrap() = auth.to_str().unwrap().to_owned();
                return Some(json_resp(
                    200,
                    &GetDelegationTokenOutput::new("stub-delegation".into()),
                ));
            }
            if uri_str.contains("/xrpc/com.atproto.space.authorizeSpaceSync") {
                let n = exchange_count_c.fetch_add(1, Ordering::SeqCst);
                let input: AuthorizeSpaceSyncInput = serde_json::from_slice(req.body()).unwrap();
                let signer = if use_rogue_sig_c.load(Ordering::SeqCst) {
                    &rogue_kp_c
                } else {
                    &host_kp_c
                };
                let jwt = mint_credential_token(
                    signer,
                    &host_did_c,
                    &input.space,
                    &input.credential_key,
                    NOW,
                    NOW + 600,
                    Some(&format!("jti-exch-{n}")),
                    None,
                )
                .unwrap();
                return Some(json_resp(
                    200,
                    &petrel_api::generated::com::atproto::space::authorize_space_sync::Output::new(
                        jwt,
                    ),
                ));
            }
            let _ = &space_c;
            None
        });

        let transport: SharedTransport = transport_impl;
        let host_resolver = Arc::new(SpaceHostResolver::new(transport.clone()));
        let minter = Arc::new(PdsDelegationMinter::new_for_account(
            transport.clone(),
            Url::parse("https://pds.example.com").unwrap(),
            alice.clone(),
            "access-jwt-1".into(),
        ));
        let hook_fired = Arc::new(AtomicUsize::new(0));
        let hook_fired_c = hook_fired.clone();
        minter.set_invalidation_hook(move || {
            hook_fired_c.fetch_add(1, Ordering::SeqCst);
        });
        let exchanger = Arc::new(HttpCredentialExchanger::new(
            transport,
            host_resolver,
            minter.clone(),
        ));
        let mgr = SpaceCredentialManager::new(exchanger);

        // First call exchanges and caches under (alice, space); bearer header is marked sensitive (CR-12).
        let c1 = block_on(mgr.credential(&space, false, NOW)).unwrap();
        assert!(saw_sensitive_bearer.load(Ordering::SeqCst));
        assert_eq!(*last_bearer.lock().unwrap(), "Bearer access-jwt-1");
        assert_eq!(exchange_count.load(Ordering::SeqCst), 1);

        // Second call hits cache for alice, while credential_for_account(&bob, ...) misses and exchanges separately.
        let c1_again = block_on(mgr.credential(&space, false, NOW)).unwrap();
        assert_eq!(c1.jti, c1_again.jti);
        let c_bob = block_on(mgr.credential_for_account(&bob, &space, false, NOW)).unwrap();
        assert_ne!(c_bob.jti, c1.jti);
        assert_eq!(exchange_count.load(Ordering::SeqCst), 2);

        // update_access_jwt invalidates cached credentials automatically and invokes hook.
        minter.update_access_jwt("access-jwt-2".into());
        assert_eq!(hook_fired.load(Ordering::SeqCst), 1);
        let c2 = block_on(mgr.credential(&space, false, NOW)).unwrap();
        assert_ne!(c2.jti, c1.jti);
        assert_eq!(*last_bearer.lock().unwrap(), "Bearer access-jwt-2");
        assert_eq!(exchange_count.load(Ordering::SeqCst), 3);

        // Forged credential signed by rogue key is rejected by HttpCredentialExchanger::exchange!
        use_rogue_sig.store(true, Ordering::SeqCst);
        assert!(matches!(
            block_on(mgr.credential(&space, true, NOW)),
            Err(SpaceError::InvalidSignature)
        ));
        use_rogue_sig.store(false, Ordering::SeqCst);

        // 4. Idle locks and generations are pruned across many distinct spaces (zero unbounded growth).
        for i in 0..50 {
            let sp_i = test_space(&format!("3l2cr08idle{i:02}"));
            let _ = block_on(mgr.credential(&sp_i, false, NOW)).unwrap();
            mgr.invalidate(&sp_i);
        }
        assert_eq!(
            mgr.lock_and_generation_counts(),
            (0, 0),
            "idle locks and generations must be pruned after exchanges and invalidations"
        );
    }

    #[test]
    fn cr09_cr12_cr16_constant_time_sensitive_headers_ascii_nonce_and_public_message() {
        // CR-09: constant_time_eq + constant-time NotifyRegistration PartialEq.
        assert!(constant_time_eq(b"secret-1", b"secret-1"));
        assert!(!constant_time_eq(b"secret-1", b"secret-2"));
        assert!(!constant_time_eq(b"short", b"longer"));

        let sp = test_space("3l2cr09space1");
        let reg1 = NotifyRegistration {
            space: sp.clone(),
            endpoint: "https://sync.example.com".into(),
            token: "tok-aaa".to_owned().into(),
            challenge: "chal-111".to_owned().into(),
            confirmed: true,
            created_at: NOW,
        };
        let mut reg2 = reg1.clone();
        assert_eq!(reg1, reg2);
        reg2.token = "tok-aab".to_owned().into();
        assert_ne!(reg1, reg2);

        // CR-12 & CR-16: printable-ASCII nonce check + set_sensitive(true) on Authorization & Signature.
        let proof_kp = SigningKeyPair::generate_p256().unwrap();
        let host_did = test_host_did();
        for bad_nonce in [
            "",
            "bad\r\nnonce",
            "null\0byte",
            "del\x7fchar",
            "tab\tnonce",
            "café",
        ] {
            assert!(
                matches!(
                    sign_credential_request_with_params(
                        "a.b.c",
                        &proof_kp,
                        host_did.as_str(),
                        Some(NOW),
                        None,
                        Some(bad_nonce),
                    ),
                    Err(SpaceError::InvalidSignatureHeader(_))
                ),
                "expected non-printable-ASCII nonce {bad_nonce:?} to be rejected"
            );
        }
        let hdrs = sign_credential_request_with_params(
            "a.b.c",
            &proof_kp,
            host_did.as_str(),
            Some(NOW),
            None,
            Some("valid-nonce-123"),
        )
        .unwrap();
        let mut map = HeaderMap::new();
        hdrs.apply_to_header_map(&mut map).unwrap();
        assert!(map.get(http::header::AUTHORIZATION).unwrap().is_sensitive());
        assert!(map.get("signature").unwrap().is_sensitive());
        assert!(!map.get("atproto-space-audience").unwrap().is_sensitive());
        assert!(!map.get("signature-input").unwrap().is_sensitive());

        // CR-16: SpaceError::public_message() must never expose raw internals.
        let secret = "10.0.0.53/postgres://admin:pw@internal/did:plc:secretsecretsecretsecret";
        let errors = [
            SpaceError::Transport(secret.into()),
            SpaceError::Storage(secret.into()),
            SpaceError::DidResolutionFailed(secret.into()),
            SpaceError::DidDocumentNotFound(secret.into()),
            SpaceError::SigningKeyNotFound(secret.into()),
            SpaceError::Configuration(secret.into()),
            SpaceError::Unauthorized(secret.into()),
            SpaceError::Forbidden(secret.into()),
            SpaceError::SpaceNotFound(secret.into()),
            SpaceError::SpaceDeleted(secret.into()),
            SpaceError::AuthorizationRefused {
                space: secret.into(),
                detail: Some(secret.into()),
            },
            SpaceError::TokenRejected {
                space: secret.into(),
                detail: Some(secret.into()),
            },
            SpaceError::HttpStatus {
                status: 502,
                error: Some(secret.into()),
                message: Some(secret.into()),
            },
            SpaceError::Xrpc {
                status: 500,
                error: secret.into(),
                message: Some(secret.into()),
            },
        ];
        for err in errors {
            let msg = err.public_message();
            assert_ne!(msg, "");
            assert!(
                !msg.contains("10.0.0.53")
                    && !msg.contains("postgres")
                    && !msg.contains("did:plc:secret"),
                "public_message leaked internal detail for {err:?}: {msg:?}"
            );
        }
    }

    #[derive(Clone, Copy)]
    enum Cr14Mode {
        WrongEchoedKeyId,
        DuplicateCommitHeader,
        BothPrimaryAndFallback,
        MultiLineSignatureHeaders,
    }

    #[test]
    #[allow(clippy::too_many_lines)]
    fn cr14_mac_keyid_echo_verification_duplicate_header_rejection_and_multiline_join() {
        let host_did = test_host_did();
        let space = test_space("3l2cr14space1");
        let writer_did = Did::parse("did:plc:cr14writer11111111111111").unwrap();
        let reader_did = Did::parse("did:plc:cr14reader11111111111111").unwrap();
        let host_kp = SigningKeyPair::generate_p256().unwrap();
        let reader_kp = SigningKeyPair::generate_p256().unwrap();
        let (kem_sk, kem_did_key) = generate_p256_keypair().unwrap();
        let (_, decoy_keyid) = generate_p256_keypair().unwrap();
        let writer_rev = Tid::parse("3l2cr24revaab").unwrap();
        let data = [0x55_u8; 32];

        let host_doc_json = serde_json::json!({
            "id": host_did.as_str(),
            "service": [{
                "id": "#atproto_space",
                "type": "AtprotoSpaceHost",
                "serviceEndpoint": "https://host.example.com"
            }],
            "verificationMethod": [{
                "id": format!("{host_did}#atproto"),
                "type": "Multikey",
                "controller": host_did.as_str(),
                "publicKeyMultibase": host_kp.did_key().unwrap().strip_prefix("did:key:").unwrap()
            }]
        });
        let writer_doc_json = serde_json::json!({
            "id": writer_did.as_str(),
            "service": [{
                "id": "#atproto_pds",
                "type": "AtprotoPersonalDataServer",
                "serviceEndpoint": "https://pds.example.com"
            }],
            "verificationMethod": [{
                "id": format!("{writer_did}#atproto_kem"),
                "type": "P256KeyAgreement",
                "controller": writer_did.as_str(),
                "publicKeyMultibase": kem_did_key.strip_prefix("did:key:").unwrap()
            }]
        });

        let mode = Arc::new(std::sync::Mutex::new(Cr14Mode::WrongEchoedKeyId));
        let mode_c = mode.clone();
        let space_c = space.clone();
        let host_did_c = host_did.clone();
        let host_kp_c = host_kp.clone();
        let writer_did_c = writer_did.clone();
        let writer_rev_c = writer_rev.clone();
        let decoy_keyid_c = decoy_keyid.clone();

        let transport_impl = Arc::new(ScriptedTransport::default());
        transport_impl.push(move |req| {
            let uri_str = req.uri().to_string();
            if uri_str == "https://host.example.com/.well-known/did.json" {
                return Some(json_resp(200, &host_doc_json));
            }
            if uri_str == format!("https://plc.directory/{writer_did_c}") {
                return Some(json_resp(200, &writer_doc_json));
            }
            if uri_str.contains("/xrpc/com.atproto.space.authorizeSpaceSync") {
                let input: AuthorizeSpaceSyncInput = serde_json::from_slice(req.body()).unwrap();
                let jwt = mint_credential_token(
                    &host_kp_c,
                    &host_did_c,
                    &space_c,
                    &input.credential_key,
                    NOW,
                    NOW + 600,
                    Some("jti-cr14"),
                    None,
                )
                .unwrap();
                return Some(json_resp(
                    200,
                    &petrel_api::generated::com::atproto::space::authorize_space_sync::Output::new(
                        jwt,
                    ),
                ));
            }
            if uri_str.contains("/xrpc/com.atproto.space.getLatestCommit") {
                let accept = parse_accept_signature(
                    req.headers()
                        .get("accept-signature")
                        .unwrap()
                        .to_str()
                        .unwrap(),
                )
                .unwrap();
                let secret = decapsulate_p256(&kem_sk, &accept.keyid).unwrap();
                let current_mode = *mode_c.lock().unwrap();
                let echoed_kid = match current_mode {
                    Cr14Mode::WrongEchoedKeyId => decoy_keyid_c.as_str(),
                    _ => accept.keyid.as_str(),
                };
                let mac = sign_commit_mac(
                    &secret,
                    &space_c,
                    &writer_did_c,
                    &writer_rev_c,
                    &data,
                    echoed_kid,
                )
                .unwrap();
                let out = GetLatestCommitOutput::new(Commit::new(
                    1,
                    writer_did_c.clone(),
                    space_c.clone(),
                    writer_rev_c.clone(),
                    AtBytes(data.to_vec()),
                ));
                let mut builder = Response::builder()
                    .status(200)
                    .header("content-type", "application/json");
                match current_mode {
                    Cr14Mode::WrongEchoedKeyId => {
                        builder = builder
                            .header("atproto-space-commit", mac.covered_signature)
                            .header("signature-input", mac.signature_input)
                            .header("signature", mac.signature);
                    }
                    Cr14Mode::DuplicateCommitHeader => {
                        builder = builder
                            .header("atproto-space-commit", mac.covered_signature.clone())
                            .header("atproto-space-commit", mac.covered_signature)
                            .header("signature-input", mac.signature_input)
                            .header("signature", mac.signature);
                    }
                    Cr14Mode::BothPrimaryAndFallback => {
                        builder = builder
                            .header("atproto-space-commit", mac.covered_signature.clone())
                            .header("covered-signature", mac.covered_signature)
                            .header("signature-input", mac.signature_input)
                            .header("signature", mac.signature);
                    }
                    Cr14Mode::MultiLineSignatureHeaders => {
                        // Proxy adds an unrelated signature line before the MAC signature line!
                        builder = builder
                            .header("atproto-space-commit", mac.covered_signature)
                            .header("signature-input", "proxy=(\"@status\");tag=\"proxy\"")
                            .header("signature-input", mac.signature_input)
                            .header("signature", "proxy=:AAAA:")
                            .header("signature", mac.signature);
                    }
                }
                return Some(
                    builder
                        .body(Bytes::from(serde_json::to_vec(&out).unwrap()))
                        .unwrap(),
                );
            }
            None
        });

        let transport: SharedTransport = transport_impl;
        let host_resolver = Arc::new(SpaceHostResolver::new(transport.clone()));
        let minter = Arc::new(LocalMinter {
            reader_did,
            reader_kp,
            host_did,
            now: NOW,
        });
        let exchanger = Arc::new(HttpCredentialExchanger::new(
            transport.clone(),
            host_resolver.clone(),
            minter,
        ));
        let cred_mgr = Arc::new(SpaceCredentialManager::new(exchanger));
        let engine = SpaceSyncEngine::new(transport, cred_mgr, host_resolver);
        let pds_url = Url::parse("https://pds.example.com").unwrap();

        // 1. Wrong echoed keyid rejected with MacMismatch even though MAC tag verified under shared_secret!
        *mode.lock().unwrap() = Cr14Mode::WrongEchoedKeyId;
        assert!(matches!(
            block_on(engine.get_latest_commit_verified(&space, &writer_did, &pds_url, None, NOW)),
            Err(SpaceError::MacMismatch)
        ));

        // 2. Duplicate atproto-space-commit header rejected with MalformedHeader.
        *mode.lock().unwrap() = Cr14Mode::DuplicateCommitHeader;
        assert!(matches!(
            block_on(engine.get_latest_commit_verified(&space, &writer_did, &pds_url, None, NOW)),
            Err(SpaceError::MalformedHeader(_))
        ));

        // 3. Both atproto-space-commit and covered-signature present rejected with MalformedHeader.
        *mode.lock().unwrap() = Cr14Mode::BothPrimaryAndFallback;
        assert!(matches!(
            block_on(engine.get_latest_commit_verified(&space, &writer_did, &pds_url, None, NOW)),
            Err(SpaceError::MalformedHeader(_))
        ));

        // 4. Multi-line Signature-Input & Signature headers are joined and verified cleanly!
        *mode.lock().unwrap() = Cr14Mode::MultiLineSignatureHeaders;
        let ok =
            block_on(engine.get_latest_commit_verified(&space, &writer_did, &pds_url, None, NOW))
                .unwrap();
        assert_eq!(ok.commit.rev, writer_rev);
    }
}

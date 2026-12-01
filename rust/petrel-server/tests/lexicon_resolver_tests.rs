#![cfg(not(target_arch = "wasm32"))]

mod common;

use std::collections::{BTreeMap, HashMap};
use std::sync::Arc;
use std::sync::atomic::{AtomicBool, AtomicUsize, Ordering};

use async_lock::Mutex;
use common::{TestClient, TestClock, TestServer, make_dpop_proof};
use petrel::identity::DnsResolver;
use petrel::rt::BoxFuture;
use petrel_core::{Cid, Did, Value, dagcbor};
use petrel_crypto::{ATProtoKeyCurve, ATProtoSigner, K256Keypair, P256Keypair, PublicKey};
use petrel_lexicon::{LexiconDnsResolver, LexiconResolutionError};
use petrel_repo::{
    CommitError, CommitSigner, InMemoryBlockStore, MstKeySyntax, MstOptions, MstProof,
    PublicRepositoryCAR, Repository, RepositoryBlock, RepositoryLimits, RepositoryPath,
    RepositoryReadPolicy, SigningAlgorithm, WriteBatch, WriteOp,
};
use petrel_server::OAuthServerError;
use petrel_server::clients::{
    OAuthApplicationType, OAuthClientKind, OAuthClientMetadata, OAuthClientResolving,
    OAuthRemoteFetchPolicy, OAuthRemoteFetchResponse, OAuthRemoteTransport,
    OAuthResolvedClientMetadata, OAuthTokenEndpointAuthMethod,
};
use petrel_server::dpop::OAuthDpopProofValidator;
use petrel_server::http::{OAuthHttpHeaders, OAuthHttpRequest};
use petrel_server::lexicon::{
    CachingOAuthLexiconResolver, OAuthLexiconDocument, OAuthLexiconResolution,
    OAuthLexiconResolverFailure, OAuthLexiconResolving, OAuthLexiconScopeResolution,
    OAuthScopeDescription, OAuthScopeResolutionStage, PetrelOAuthScopeResolver,
};
use petrel_server::lexicon_resolver::{
    AuthenticatedLexiconResolutionFailure, AuthenticatedOAuthLexiconResolver,
    OAuthLexiconAuthority, OAuthLexiconAuthorityError, OAuthLexiconAuthorityResolving,
    OAuthLexiconResolverConfigurationError,
};
use petrel_server::oauth::config::OAuthAccessTokenFormat;
use petrel_server::store::InMemoryOAuthStore;
use petrel_server::support::OAuthClock;
use url::Url;

const DEFAULT_NSID: &str = "com.example.foo.authBasic";
const DEFAULT_DID: &str = "did:plc:z72i7hdynmk6r22z27h6tvur";
const OTHER_DID: &str = "did:plc:ewvi7nxzyoun6zhxrhs64oiz";
const DEFAULT_PDS: &str = "https://pds.example.com";
const DEFAULT_TXT_NAME: &str = "_lexicon.foo.example.com";

#[derive(Clone)]
enum TestKeypair {
    P256(P256Keypair),
    Secp256k1(K256Keypair),
}

impl TestKeypair {
    fn generate(curve: ATProtoKeyCurve) -> Self {
        match curve {
            ATProtoKeyCurve::P256 => Self::P256(P256Keypair::generate().expect("p256 keypair")),
            ATProtoKeyCurve::Secp256k1 => {
                Self::Secp256k1(K256Keypair::generate().expect("k256 keypair"))
            }
        }
    }

    fn public_key(&self) -> PublicKey {
        match self {
            Self::P256(kp) => kp.public_key().clone(),
            Self::Secp256k1(kp) => kp.public_key().clone(),
        }
    }

    async fn sign_low_s(&self, msg: &[u8]) -> Result<Vec<u8>, CommitError> {
        let sig = match self {
            Self::P256(kp) => ATProtoSigner::sign(kp, msg).await,
            Self::Secp256k1(kp) => ATProtoSigner::sign(kp, msg).await,
        }
        .map_err(|e| CommitError::SigningFailed(e.to_string()))?;
        Ok(sig.to_vec())
    }
}

impl CommitSigner for TestKeypair {
    fn algorithm(&self) -> SigningAlgorithm {
        match self {
            Self::P256(_) => SigningAlgorithm::P256,
            Self::Secp256k1(_) => SigningAlgorithm::Secp256k1,
        }
    }

    fn sign<'a>(
        &'a self,
        unsigned_commit_bytes: &'a [u8],
    ) -> BoxFuture<'a, Result<Vec<u8>, CommitError>> {
        let kp = self.clone();
        Box::pin(async move { kp.sign_low_s(unsigned_commit_bytes).await })
    }
}

#[derive(Clone, Copy)]
enum ProofVariant {
    Valid,
    TwoCarRoots,
    CrossRepositorySubstitution,
    FlippedCommitSignatureByte,
    CommitSignedWithUnnamedKey,
    HighSSignature,
    RecordPresentButUnlinked,
    OmittedPathNode,
    RecordTypeMismatch(&'static str),
    LexiconIdMismatch(&'static str),
}

struct ProofFixture {
    car_bytes: Vec<u8>,
    record_cid: Cid,
    document_public_key: PublicKey,
    commit_public_key: PublicKey,
}

#[allow(clippy::too_many_lines)]
async fn build_proof_fixture_with_record(
    variant: ProofVariant,
    curve: ATProtoKeyCurve,
    record_json: serde_json::Value,
) -> ProofFixture {
    let doc_kp = TestKeypair::generate(curve);
    let alt_kp = TestKeypair::generate(curve);

    let (commit_did, signing_kp) = match variant {
        ProofVariant::CrossRepositorySubstitution => (OTHER_DID, alt_kp.clone()),
        ProofVariant::CommitSignedWithUnnamedKey => (DEFAULT_DID, alt_kp.clone()),
        _ => (DEFAULT_DID, doc_kp.clone()),
    };

    let record_json = match variant {
        ProofVariant::RecordTypeMismatch(wrong_type) => {
            let mut obj = record_json.as_object().expect("object").clone();
            obj.insert("$type".into(), serde_json::Value::String(wrong_type.into()));
            serde_json::Value::Object(obj)
        }
        ProofVariant::LexiconIdMismatch(wrong_id) => {
            let mut obj = record_json.as_object().expect("object").clone();
            obj.insert("id".into(), serde_json::Value::String(wrong_id.into()));
            serde_json::Value::Object(obj)
        }
        _ => record_json,
    };

    let target_bytes = serde_json::to_vec(&record_json).unwrap();
    let target_cbor = dagcbor::encode(&Value::from_json_record(&target_bytes).expect("to Value"));
    let target_cid = Cid::for_dag_cbor(&target_cbor);
    let sibling_bytes = serde_json::to_vec(&serde_json::json!({
        "$type": "com.atproto.lexicon.schema",
        "lexicon": 1,
        "id": "com.example.foo.sibling",
        "defs": { "main": { "type": "query" } }
    }))
    .unwrap();
    let sibling_cbor = dagcbor::encode(&Value::from_json_record(&sibling_bytes).unwrap());

    let write_policy = match variant {
        ProofVariant::RecordTypeMismatch(_) => RepositoryReadPolicy::data_model(),
        _ => RepositoryReadPolicy::strict(),
    };
    let repo = Repository::create_in_store(
        Did::parse(commit_did).unwrap(),
        &signing_kp,
        Arc::new(InMemoryBlockStore::new()),
        RepositoryLimits::standard(),
        write_policy,
    )
    .await
    .unwrap();
    let batch = match variant {
        ProofVariant::RecordPresentButUnlinked => WriteBatch::new(vec![WriteOp::Create {
            path: RepositoryPath::new("com.atproto.lexicon.schema", "com.example.foo.sibling")
                .unwrap(),
            record_cbor: sibling_cbor,
        }])
        .unwrap(),
        _ => WriteBatch::new(vec![
            WriteOp::Create {
                path: RepositoryPath::new("com.atproto.lexicon.schema", DEFAULT_NSID).unwrap(),
                record_cbor: target_cbor.clone(),
            },
            WriteOp::Create {
                path: RepositoryPath::new("com.atproto.lexicon.schema", "com.example.foo.sibling")
                    .unwrap(),
                record_cbor: sibling_cbor,
            },
        ])
        .unwrap(),
    };

    let committed = repo.commit_writes(batch, &signing_kp).await.unwrap();
    let bundle = committed
        .repository
        .record_proof("com.atproto.lexicon.schema", DEFAULT_NSID)
        .await
        .unwrap();

    let car_bytes = match variant {
        ProofVariant::TwoCarRoots => {
            let extra_root = Cid::for_dag_cbor(b"extra-root");
            PublicRepositoryCAR::write(&[bundle.commit_cid.clone(), extra_root], &bundle.blocks)
                .unwrap()
        }
        ProofVariant::FlippedCommitSignatureByte => {
            let mut blocks = bundle.blocks.clone();
            let mut commit_map: BTreeMap<String, Value> =
                match dagcbor::decode(&blocks[0].bytes).unwrap() {
                    Value::Object(m) => m.into(),
                    _ => panic!("commit map"),
                };
            if let Some(Value::Bytes(sig)) = commit_map.get_mut("sig") {
                sig[0] ^= 0xff;
            }
            let new_bytes = dagcbor::encode(&Value::Object(commit_map.into()));
            let new_cid = Cid::for_dag_cbor(&new_bytes);
            blocks[0] = RepositoryBlock::new(new_cid.clone(), new_bytes);
            PublicRepositoryCAR::write(&[new_cid], &blocks).unwrap()
        }
        ProofVariant::HighSSignature => {
            let mut blocks = bundle.blocks.clone();
            let mut commit_map: BTreeMap<String, Value> =
                match dagcbor::decode(&blocks[0].bytes).unwrap() {
                    Value::Object(m) => m.into(),
                    _ => panic!("commit map"),
                };
            if let Some(Value::Bytes(sig)) = commit_map.get("sig") {
                let mut mutated = [0_u8; 64];
                mutated.copy_from_slice(sig);
                match curve {
                    ATProtoKeyCurve::P256 => {
                        let parsed = p256::ecdsa::Signature::from_slice(&mutated).unwrap();
                        let high_s: p256::Scalar = -*parsed.s();
                        mutated[32..64].copy_from_slice(&high_s.to_bytes());
                    }
                    ATProtoKeyCurve::Secp256k1 => {
                        let parsed = k256::ecdsa::Signature::from_slice(&mutated).unwrap();
                        let high_s: k256::Scalar = -*parsed.s();
                        mutated[32..64].copy_from_slice(&high_s.to_bytes());
                    }
                }
                commit_map.insert("sig".into(), Value::Bytes(mutated.to_vec()));
            }
            let new_bytes = dagcbor::encode(&Value::Object(commit_map.into()));
            let new_cid = Cid::for_dag_cbor(&new_bytes);
            blocks[0] = RepositoryBlock::new(new_cid.clone(), new_bytes);
            PublicRepositoryCAR::write(&[new_cid], &blocks).unwrap()
        }
        ProofVariant::RecordPresentButUnlinked => {
            let mut blocks = bundle.blocks.clone();
            blocks.push(RepositoryBlock::new(target_cid.clone(), target_cbor));
            PublicRepositoryCAR::write(std::slice::from_ref(&bundle.commit_cid), &blocks).unwrap()
        }
        ProofVariant::OmittedPathNode => {
            // Drop MST path nodes between commit and target record block.
            let blocks = vec![
                bundle.blocks[0].clone(),
                bundle
                    .blocks
                    .iter()
                    .find(|b| b.cid == target_cid)
                    .cloned()
                    .unwrap(),
            ];
            PublicRepositoryCAR::write(std::slice::from_ref(&bundle.commit_cid), &blocks).unwrap()
        }
        _ => bundle.car().unwrap(),
    };

    let _ = (
        MstProof,
        MstKeySyntax::StrictAtProto,
        MstOptions::default(),
        RepositoryReadPolicy::strict(),
    );

    ProofFixture {
        car_bytes,
        record_cid: target_cid,
        document_public_key: doc_kp.public_key(),
        commit_public_key: signing_kp.public_key(),
    }
}

fn default_permission_set_json() -> serde_json::Value {
    serde_json::json!({
        "$type": "com.atproto.lexicon.schema",
        "lexicon": 1,
        "id": DEFAULT_NSID,
        "defs": {
            "main": {
                "type": "permission-set",
                "title": "Example Foo",
                "permissions": [
                    {
                        "type": "permission",
                        "resource": "repo",
                        "collection": ["com.example.foo.item"]
                    }
                ]
            }
        }
    })
}

#[derive(Default)]
struct StubDns {
    records: Mutex<HashMap<String, Vec<String>>>,
    failing: AtomicBool,
}

impl LexiconDnsResolver for StubDns {
    fn lookup_txt<'a>(
        &'a self,
        domain: &'a str,
    ) -> BoxFuture<'a, Result<Vec<String>, LexiconResolutionError>> {
        let domain = domain.to_owned();
        Box::pin(async move {
            if self.failing.load(Ordering::SeqCst) {
                return Err(LexiconResolutionError::DnsFailed {
                    domain,
                    message: "timed out".into(),
                });
            }
            Ok(self
                .records
                .lock()
                .await
                .get(&domain)
                .cloned()
                .unwrap_or_default())
        })
    }
}

#[allow(clippy::manual_async_fn)]
impl DnsResolver for StubDns {
    fn txt(
        &self,
        name: &str,
    ) -> impl std::future::Future<Output = Result<Vec<String>, petrel::identity::DnsError>>
    + petrel::rt::MaybeSend {
        let name = name.to_owned();
        async move {
            if self.failing.load(Ordering::SeqCst) {
                return Err(petrel::identity::DnsError::Lookup("timed out".into()));
            }
            Ok(self
                .records
                .lock()
                .await
                .get(&name)
                .cloned()
                .unwrap_or_default())
        }
    }

    fn lookup_ip(
        &self,
        _host: &str,
    ) -> impl std::future::Future<Output = Result<Vec<std::net::IpAddr>, petrel::identity::DnsError>>
    + petrel::rt::MaybeSend {
        async { Ok(Vec::new()) }
    }
}

#[derive(Default)]
struct StubAuthorities {
    map: Mutex<HashMap<String, OAuthLexiconAuthority>>,
    forced_error: Mutex<Option<OAuthLexiconAuthorityError>>,
}

impl OAuthLexiconAuthorityResolving for StubAuthorities {
    fn resolve_authority<'a>(
        &'a self,
        did: &'a str,
    ) -> BoxFuture<'a, Result<OAuthLexiconAuthority, OAuthLexiconAuthorityError>> {
        let did = did.to_owned();
        Box::pin(async move {
            if let Some(err) = self.forced_error.lock().await.clone() {
                return Err(err);
            }
            self.map
                .lock()
                .await
                .get(&did)
                .cloned()
                .ok_or(OAuthLexiconAuthorityError::DocumentUnavailable)
        })
    }
}

struct StubTransport {
    pins: bool,
    routes: Mutex<HashMap<String, (u16, Vec<u8>)>>,
    requests: Mutex<Vec<String>>,
}

impl StubTransport {
    fn pinning() -> Self {
        Self {
            pins: true,
            routes: Mutex::new(HashMap::new()),
            requests: Mutex::new(Vec::new()),
        }
    }

    fn non_pinning(inner: &Self, routes: HashMap<String, (u16, Vec<u8>)>) -> Self {
        let _ = inner;
        Self {
            pins: false,
            routes: Mutex::new(routes),
            requests: Mutex::new(Vec::new()),
        }
    }

    async fn serve(&self, url: &str, status: u16, body: Vec<u8>) {
        self.routes
            .lock()
            .await
            .insert(url.to_owned(), (status, body));
    }

    async fn recorded_requests(&self) -> Vec<String> {
        self.requests.lock().await.clone()
    }
}

impl OAuthRemoteTransport for StubTransport {
    fn pins_connections(&self) -> bool {
        self.pins
    }

    fn fetch<'a>(
        &'a self,
        url: &'a Url,
        _etag: Option<&'a str>,
        _policy: &'a OAuthRemoteFetchPolicy,
    ) -> BoxFuture<'a, Result<OAuthRemoteFetchResponse, OAuthServerError>> {
        let key = url.as_str().to_owned();
        Box::pin(async move {
            self.requests.lock().await.push(key.clone());
            let (status, body) = self
                .routes
                .lock()
                .await
                .get(&key)
                .cloned()
                .unwrap_or((404, b"{}".to_vec()));
            Ok(OAuthRemoteFetchResponse {
                status,
                headers: OAuthHttpHeaders::default(),
                body,
            })
        })
    }
}

fn get_record_url() -> String {
    let mut url = Url::parse(DEFAULT_PDS).unwrap();
    url.set_path("/xrpc/com.atproto.sync.getRecord");
    url.query_pairs_mut()
        .append_pair("did", DEFAULT_DID)
        .append_pair("collection", "com.atproto.lexicon.schema")
        .append_pair("rkey", DEFAULT_NSID);
    url.to_string()
}

async fn make_scenario(
    variant: ProofVariant,
    signed_by_commit_key: bool,
    curve: ATProtoKeyCurve,
) -> (
    ProofFixture,
    Arc<StubTransport>,
    Arc<StubDns>,
    Arc<StubAuthorities>,
    Arc<TestClock>,
) {
    let fixture =
        build_proof_fixture_with_record(variant, curve, default_permission_set_json()).await;
    let transport = Arc::new(StubTransport::pinning());
    transport
        .serve(&get_record_url(), 200, fixture.car_bytes.clone())
        .await;
    let dns = Arc::new(StubDns::default());
    dns.records
        .lock()
        .await
        .insert(DEFAULT_TXT_NAME.into(), vec![format!("did={DEFAULT_DID}")]);
    let key = if signed_by_commit_key {
        fixture.commit_public_key.clone()
    } else {
        fixture.document_public_key.clone()
    };
    let authorities = Arc::new(StubAuthorities::default());
    authorities.map.lock().await.insert(
        DEFAULT_DID.into(),
        OAuthLexiconAuthority {
            pds_endpoint: Url::parse(DEFAULT_PDS).unwrap(),
            signing_key: key,
        },
    );
    let clock = Arc::new(TestClock::new(1_700_000_000));
    (fixture, transport, dns, authorities, clock)
}

fn build_resolver(
    transport: Arc<dyn OAuthRemoteTransport>,
    dns: Arc<dyn LexiconDnsResolver>,
    authorities: Arc<dyn OAuthLexiconAuthorityResolving>,
    clock: Arc<TestClock>,
) -> AuthenticatedOAuthLexiconResolver {
    AuthenticatedOAuthLexiconResolver::new(
        transport,
        OAuthRemoteFetchPolicy {
            max_bytes: AuthenticatedOAuthLexiconResolver::MAXIMUM_CAR_BYTES,
            ..OAuthRemoteFetchPolicy::default()
        },
        dns,
        authorities,
        clock,
    )
    .expect("construct AuthenticatedOAuthLexiconResolver")
}

#[tokio::test]
async fn resolves_valid_proof_on_both_curves() {
    for curve in ATProtoKeyCurve::ALL {
        let (fixture, transport, dns, authorities, clock) =
            make_scenario(ProofVariant::Valid, false, curve).await;
        let resolver = build_resolver(transport.clone(), dns, authorities, clock);
        let outcome = resolver
            .resolve(DEFAULT_NSID)
            .await
            .expect("valid proof resolves");
        match outcome {
            OAuthLexiconResolution::Resolved(doc) => {
                assert_eq!(doc.nsid, DEFAULT_NSID);
                assert_eq!(doc.source_did.as_deref(), Some(DEFAULT_DID));
                assert_eq!(
                    doc.cid.as_deref(),
                    Some(fixture.record_cid.to_string().as_str())
                );
                let set = doc.permission_set.as_ref().expect("permission-set");
                assert_eq!(
                    set.permissions
                        .iter()
                        .map(|p| p.resource.as_str())
                        .collect::<Vec<_>>(),
                    vec!["repo"]
                );
            }
            other => panic!("unexpected outcome: {other:?}"),
        }
        assert_eq!(transport.recorded_requests().await, vec![get_record_url()]);
    }
}

#[tokio::test]
async fn refuses_broken_proofs_on_both_curves() {
    let cases = [
        (
            ProofVariant::TwoCarRoots,
            false,
            AuthenticatedLexiconResolutionFailure::CarRootCountInvalid,
        ),
        (
            ProofVariant::CrossRepositorySubstitution,
            false,
            AuthenticatedLexiconResolutionFailure::CommitDidMismatch,
        ),
        (
            ProofVariant::CrossRepositorySubstitution,
            true,
            AuthenticatedLexiconResolutionFailure::CommitDidMismatch,
        ),
        (
            ProofVariant::FlippedCommitSignatureByte,
            false,
            AuthenticatedLexiconResolutionFailure::CommitSignatureInvalid,
        ),
        (
            ProofVariant::CommitSignedWithUnnamedKey,
            false,
            AuthenticatedLexiconResolutionFailure::CommitSignatureInvalid,
        ),
        (
            ProofVariant::HighSSignature,
            false,
            AuthenticatedLexiconResolutionFailure::CommitSignatureInvalid,
        ),
        (
            ProofVariant::RecordPresentButUnlinked,
            false,
            AuthenticatedLexiconResolutionFailure::RecordNotInProof,
        ),
        (
            ProofVariant::OmittedPathNode,
            false,
            AuthenticatedLexiconResolutionFailure::RecordNotInProof,
        ),
        (
            ProofVariant::RecordTypeMismatch("com.example.foo.item"),
            false,
            AuthenticatedLexiconResolutionFailure::RecordTypeMismatch,
        ),
        (
            ProofVariant::LexiconIdMismatch("com.example.foo.other"),
            false,
            AuthenticatedLexiconResolutionFailure::DocumentIdMismatch,
        ),
    ];

    for curve in ATProtoKeyCurve::ALL {
        for (variant, signed_by_commit_key, expected) in cases {
            let (_, transport, dns, authorities, clock) =
                make_scenario(variant, signed_by_commit_key, curve).await;
            let resolver = build_resolver(transport, dns, authorities, clock);
            let err = resolver
                .perform_resolution(DEFAULT_NSID)
                .await
                .expect_err("broken proof must be rejected");
            assert_eq!(err, expected);
            assert!(resolver.resolve(DEFAULT_NSID).await.is_err());
        }
    }
}

#[tokio::test]
async fn txt_record_must_name_exactly_one_did() {
    let cases = [
        (
            vec![],
            AuthenticatedLexiconResolutionFailure::NoAuthorityDidInTxt,
        ),
        (
            vec!["v=spf1 -all".to_owned()],
            AuthenticatedLexiconResolutionFailure::NoAuthorityDidInTxt,
        ),
        (
            vec![format!("did={DEFAULT_DID}"), format!("did={OTHER_DID}")],
            AuthenticatedLexiconResolutionFailure::MultipleAuthorityDidsInTxt,
        ),
        // Two identical lines are still two.
        (
            vec![format!("did={DEFAULT_DID}"), format!("did={DEFAULT_DID}")],
            AuthenticatedLexiconResolutionFailure::MultipleAuthorityDidsInTxt,
        ),
        (
            vec!["did=not-a-did".to_owned()],
            AuthenticatedLexiconResolutionFailure::InvalidAuthorityDidInTxt,
        ),
    ];

    for (records, expected) in cases {
        let (_, transport, dns, authorities, clock) =
            make_scenario(ProofVariant::Valid, false, ATProtoKeyCurve::P256).await;
        dns.records
            .lock()
            .await
            .insert(DEFAULT_TXT_NAME.into(), records);
        let resolver = build_resolver(transport.clone(), dns, authorities, clock);
        assert_eq!(
            resolver.perform_resolution(DEFAULT_NSID).await.unwrap_err(),
            expected
        );
        assert_eq!(transport.recorded_requests().await, Vec::<String>::new());
    }
}

#[tokio::test]
async fn dns_did_document_and_nsid_failures_map_to_typed_failures() {
    let (_, transport, dns, authorities, clock) =
        make_scenario(ProofVariant::Valid, false, ATProtoKeyCurve::P256).await;
    let resolver = build_resolver(transport.clone(), dns.clone(), authorities.clone(), clock);

    assert_eq!(
        resolver
            .perform_resolution("not an nsid")
            .await
            .unwrap_err(),
        AuthenticatedLexiconResolutionFailure::InvalidNsid
    );

    dns.failing.store(true, Ordering::SeqCst);
    assert_eq!(
        resolver.perform_resolution(DEFAULT_NSID).await.unwrap_err(),
        AuthenticatedLexiconResolutionFailure::DnsUnavailable
    );
    dns.failing.store(false, Ordering::SeqCst);

    *authorities.forced_error.lock().await = Some(OAuthLexiconAuthorityError::DocumentIncomplete);
    assert_eq!(
        resolver.perform_resolution(DEFAULT_NSID).await.unwrap_err(),
        AuthenticatedLexiconResolutionFailure::AuthorityDocumentIncomplete
    );

    *authorities.forced_error.lock().await = Some(OAuthLexiconAuthorityError::DocumentUnavailable);
    assert_eq!(
        resolver.perform_resolution(DEFAULT_NSID).await.unwrap_err(),
        AuthenticatedLexiconResolutionFailure::AuthorityDocumentUnavailable
    );
    assert_eq!(transport.recorded_requests().await, Vec::<String>::new());
}

#[tokio::test]
async fn fetch_policy_enforces_pinning_exact_200_and_256kib_cap() {
    let (fixture, transport, dns, authorities, clock) =
        make_scenario(ProofVariant::Valid, false, ATProtoKeyCurve::P256).await;

    // Non-pinning transport is refused before making any HTTP call.
    let non_pinning = Arc::new(StubTransport::non_pinning(
        &transport,
        HashMap::from([(get_record_url(), (200, fixture.car_bytes.clone()))]),
    ));
    let np_resolver = build_resolver(
        non_pinning.clone(),
        dns.clone(),
        authorities.clone(),
        clock.clone(),
    );
    assert_eq!(
        np_resolver
            .perform_resolution(DEFAULT_NSID)
            .await
            .unwrap_err(),
        AuthenticatedLexiconResolutionFailure::RecordFetchFailed
    );
    assert_eq!(non_pinning.recorded_requests().await, Vec::<String>::new());

    // Non-200 status refused.
    transport
        .serve(&get_record_url(), 404, b"{}".to_vec())
        .await;
    let resolver = build_resolver(
        transport.clone(),
        dns.clone(),
        authorities.clone(),
        clock.clone(),
    );
    assert_eq!(
        resolver.perform_resolution(DEFAULT_NSID).await.unwrap_err(),
        AuthenticatedLexiconResolutionFailure::RecordFetchFailed
    );

    // A policy above 256 KiB violates the CPU safety cap.
    let err = AuthenticatedOAuthLexiconResolver::new(
        transport,
        OAuthRemoteFetchPolicy {
            max_bytes: 512 * 1024,
            ..OAuthRemoteFetchPolicy::default()
        },
        dns,
        authorities,
        clock,
    )
    .unwrap_err();
    assert_eq!(
        err,
        OAuthLexiconResolverConfigurationError::FetchPolicyTooPermissive {
            maximum_body_bytes: 512 * 1024
        }
    );
}

#[tokio::test]
async fn authentic_non_permission_set_resolves_as_not_permission_set() {
    let query_json = serde_json::json!({
        "$type": "com.atproto.lexicon.schema",
        "lexicon": 1,
        "id": DEFAULT_NSID,
        "defs": { "main": { "type": "query" } }
    });
    let fixture =
        build_proof_fixture_with_record(ProofVariant::Valid, ATProtoKeyCurve::P256, query_json)
            .await;
    let transport = Arc::new(StubTransport::pinning());
    transport
        .serve(&get_record_url(), 200, fixture.car_bytes)
        .await;
    let dns = Arc::new(StubDns::default());
    dns.records
        .lock()
        .await
        .insert(DEFAULT_TXT_NAME.into(), vec![format!("did={DEFAULT_DID}")]);
    let authorities = Arc::new(StubAuthorities::default());
    authorities.map.lock().await.insert(
        DEFAULT_DID.into(),
        OAuthLexiconAuthority {
            pds_endpoint: Url::parse(DEFAULT_PDS).unwrap(),
            signing_key: fixture.document_public_key,
        },
    );
    let resolver = build_resolver(
        transport,
        dns,
        authorities,
        Arc::new(TestClock::new(1_700_000_000)),
    );
    assert_eq!(
        resolver.resolve(DEFAULT_NSID).await.unwrap(),
        OAuthLexiconResolution::NotPermissionSet
    );
}

fn did_document_json(did: &str, key: &PublicKey, pds: &str) -> Vec<u8> {
    serde_json::to_vec(&serde_json::json!({
        "id": did,
        "verificationMethod": [{
            "id": format!("{did}#atproto"),
            "type": "Multikey",
            "controller": did,
            "publicKeyMultibase": key.multikey(),
        }],
        "service": [{
            "id": "#atproto_pds",
            "type": "AtprotoPersonalDataServer",
            "serviceEndpoint": pds,
        }],
    }))
    .unwrap()
}

#[tokio::test]
async fn identity_authority_fetches_plc_through_same_pinned_transport_and_rotates_on_ttl() {
    let (fixture, transport, dns, _, clock) =
        make_scenario(ProofVariant::Valid, false, ATProtoKeyCurve::P256).await;
    let plc_url = format!("https://plc.directory/{DEFAULT_DID}");
    transport
        .serve(
            &plc_url,
            200,
            did_document_json(DEFAULT_DID, &fixture.document_public_key, DEFAULT_PDS),
        )
        .await;

    let resolver = AuthenticatedOAuthLexiconResolver::with_identity_authorities(
        transport.clone(),
        OAuthRemoteFetchPolicy {
            max_bytes: AuthenticatedOAuthLexiconResolver::MAXIMUM_CAR_BYTES,
            ..OAuthRemoteFetchPolicy::default()
        },
        dns,
        Some(clock.clone()),
    )
    .expect("construct with identity authorities");

    match resolver.resolve(DEFAULT_NSID).await.unwrap() {
        OAuthLexiconResolution::Resolved(doc) => assert!(doc.permission_set.is_some()),
        other => panic!("expected resolved permission set, got {other:?}"),
    }
    assert_eq!(
        transport.recorded_requests().await,
        vec![plc_url.clone(), get_record_url()]
    );

    // Second resolve shares the 5-minute cached authority DID document.
    let _ = resolver.resolve(DEFAULT_NSID).await.unwrap();
    let plc_fetches = transport
        .recorded_requests()
        .await
        .into_iter()
        .filter(|u| u.starts_with("https://plc.directory/"))
        .count();
    assert_eq!(plc_fetches, 1);

    // Authority rotates signing key to secp256k1; once 5 minutes lapse, new DID doc is fetched.
    let rotated = build_proof_fixture_with_record(
        ProofVariant::Valid,
        ATProtoKeyCurve::Secp256k1,
        default_permission_set_json(),
    )
    .await;
    transport
        .serve(
            &plc_url,
            200,
            did_document_json(DEFAULT_DID, &rotated.document_public_key, DEFAULT_PDS),
        )
        .await;
    transport
        .serve(&get_record_url(), 200, rotated.car_bytes)
        .await;
    clock.advance(AuthenticatedOAuthLexiconResolver::AUTHORITY_CACHE_TTL_SECS + 1);

    match resolver.resolve(DEFAULT_NSID).await.unwrap() {
        OAuthLexiconResolution::Resolved(doc) => {
            assert_eq!(
                doc.cid.as_deref(),
                Some(rotated.record_cid.to_string().as_str())
            );
        }
        other => panic!("expected resolved rotated permission set, got {other:?}"),
    }
    let plc_fetches_after = transport
        .recorded_requests()
        .await
        .into_iter()
        .filter(|u| u.starts_with("https://plc.directory/"))
        .count();
    assert_eq!(plc_fetches_after, 2);
}

#[tokio::test]
async fn include_end_to_end_with_authenticated_and_caching_resolver() {
    let (_, transport, dns, authorities, clock) =
        make_scenario(ProofVariant::Valid, false, ATProtoKeyCurve::P256).await;
    let auth_resolver: Arc<dyn OAuthLexiconResolving> =
        Arc::new(build_resolver(transport.clone(), dns, authorities, clock));
    let cache_store = Arc::new(InMemoryOAuthStore::new());
    let caching: Arc<dyn OAuthLexiconResolving> =
        Arc::new(CachingOAuthLexiconResolver::new(auth_resolver, cache_store));
    let scope_resolver: Arc<dyn OAuthLexiconScopeResolution> =
        Arc::new(PetrelOAuthScopeResolver::new(caching));

    let harness =
        TestServer::new_with_scope_resolver(OAuthAccessTokenFormat::Opaque, Some(scope_resolver))
            .await;
    let include_scope = format!("include:{DEFAULT_NSID}");
    let inc_client_id = "https://inc-auth.example.com/client.json";
    let inc_redirect = "https://inc-auth.example.com/cb";
    harness
        .clients
        .register(OAuthResolvedClientMetadata {
            kind: OAuthClientKind::Discoverable,
            metadata: OAuthClientMetadata {
                client_id: inc_client_id.to_owned(),
                client_name: Some("Auth Inc App".to_owned()),
                client_uri: None,
                logo_uri: None,
                tos_uri: None,
                policy_uri: None,
                application_type: OAuthApplicationType::Web,
                grant_types: vec!["authorization_code".into(), "refresh_token".into()],
                response_types: vec!["code".into()],
                redirect_uris: vec![inc_redirect.into()],
                scope: Some(format!("atproto {include_scope}")),
                token_endpoint_auth_method: OAuthTokenEndpointAuthMethod::None,
                token_endpoint_auth_signing_alg: None,
                dpop_bound_access_tokens: true,
                jwks_uri: None,
                jwks: None,
            },
            key_set: None,
        })
        .await;

    let mut client = TestClient::web(&harness);
    client.client_id = inc_client_id.into();
    client.redirect_uri = inc_redirect.into();
    let tok = client
        .sign_in(
            common::ALICE_HANDLE,
            "alice-password",
            &format!("atproto {include_scope}"),
        )
        .await;
    assert_eq!(tok.scope, format!("atproto {include_scope}"));

    let verifier = harness
        .server
        .resource_verifier()
        .with_require_dpop_nonce(false);
    let res_url = "https://pds.example.com/xrpc/com.atproto.repo.createRecord";
    let ath = OAuthDpopProofValidator::access_token_hash(&tok.access_token);
    let proof = make_dpop_proof(
        &client.dpop_key,
        "POST",
        res_url,
        None,
        Some(&ath),
        harness.clock.now_secs(),
        "auth-inc-1",
    );
    let grant = verifier
        .authenticate(
            "POST",
            res_url,
            &OAuthHttpHeaders::new([
                (
                    "Authorization",
                    format!("DPoP {}", tok.access_token).as_str(),
                ),
                ("DPoP", proof.as_str()),
            ]),
        )
        .await
        .expect("resource grant");
    assert!(grant.require_repo("com.example.foo.item", "create").is_ok());
    assert!(
        grant
            .require_repo("com.example.bar.item", "create")
            .is_err()
    );
    assert!(
        transport
            .recorded_requests()
            .await
            .contains(&get_record_url())
    );
}

struct MutableUpstream {
    docs: Mutex<HashMap<String, OAuthLexiconResolution>>,
    failing: AtomicBool,
    calls: AtomicUsize,
}

impl MutableUpstream {
    fn new(docs: HashMap<String, OAuthLexiconResolution>) -> Self {
        Self {
            docs: Mutex::new(docs),
            failing: AtomicBool::new(false),
            calls: AtomicUsize::new(0),
        }
    }
}

impl OAuthLexiconResolving for MutableUpstream {
    fn resolve(
        &self,
        nsid: &str,
    ) -> BoxFuture<'_, Result<OAuthLexiconResolution, OAuthLexiconResolverFailure>> {
        let key = nsid.to_owned();
        Box::pin(async move {
            self.calls.fetch_add(1, Ordering::SeqCst);
            if self.failing.load(Ordering::SeqCst) {
                return Err(OAuthLexiconResolverFailure::Unavailable("outage".into()));
            }
            Ok(self
                .docs
                .lock()
                .await
                .get(&key)
                .cloned()
                .unwrap_or(OAuthLexiconResolution::NotFound))
        })
    }
}

fn auth_basic_json(extra_collection: Option<&str>) -> Vec<u8> {
    let mut collections = vec![serde_json::Value::String("app.example.post".into())];
    if let Some(extra) = extra_collection {
        collections.push(serde_json::Value::String(extra.into()));
    }
    serde_json::to_vec(&serde_json::json!({
        "lexicon": 1,
        "id": "app.example.authBasic",
        "defs": {
            "main": {
                "type": "permission-set",
                "title": "Example basics",
                "detail": "Post and read your feed",
                "title:lang": {
                    "fr": "Bases d'Example"
                },
                "permissions": [
                    { "type": "permission", "resource": "repo", "collection": collections },
                    { "type": "permission", "resource": "rpc", "lxm": ["app.example.getFeed"], "inheritAud": true },
                    { "type": "permission", "resource": "rpc", "lxm": ["app.example.getProfile"], "aud": "*" },
                    { "type": "permission", "resource": "repo", "collection": ["com.other.thing"] },
                    { "type": "permission", "resource": "repo", "collection": ["*"] },
                    { "type": "permission", "resource": "blob", "accept": ["*/*"] },
                    { "type": "permission", "resource": "account", "attr": "email" },
                    { "type": "permission", "resource": "future" },
                    { "type": "permission", "resource": "rpc", "lxm": ["app.example.getThing"], "aud": "did:web:fixed.example.com#x" },
                    { "type": "permission", "resource": "repo", "collection": ["app.example.like"], "unexpected": "value" }
                ]
            }
        }
    }))
    .unwrap()
}

#[tokio::test]
async fn caching_resolver_serves_fresh_refreshes_stale_survives_outages_and_negative_caches() {
    let basic_doc =
        OAuthLexiconDocument::from_json("app.example.authBasic", None, None, auth_basic_json(None))
            .unwrap();
    let upstream = Arc::new(MutableUpstream::new(HashMap::from([(
        "app.example.authBasic".into(),
        OAuthLexiconResolution::Resolved(Box::new(basic_doc.clone())),
    )])));
    let clock = Arc::new(TestClock::new(1_700_000_000));
    let resolver =
        CachingOAuthLexiconResolver::new(upstream.clone(), Arc::new(InMemoryOAuthStore::new()))
            .with_clock(clock.clone())
            .with_ttls(86_400, 90 * 86_400)
            .with_backoffs(300, 300);

    assert!(matches!(
        resolver.resolve("app.example.authBasic").await,
        Ok(OAuthLexiconResolution::Resolved(_))
    ));
    assert!(matches!(
        resolver.resolve("app.example.authBasic").await,
        Ok(OAuthLexiconResolution::Resolved(_))
    ));
    assert_eq!(upstream.calls.load(Ordering::SeqCst), 1);

    clock.advance(86_401);
    assert!(matches!(
        resolver.resolve("app.example.authBasic").await,
        Ok(OAuthLexiconResolution::Resolved(_))
    ));
    assert_eq!(upstream.calls.load(Ordering::SeqCst), 2);

    // Outage serves stale value and respects backoff cooldown.
    upstream.failing.store(true, Ordering::SeqCst);
    clock.advance(86_401);
    assert!(matches!(
        resolver.resolve("app.example.authBasic").await,
        Ok(OAuthLexiconResolution::Resolved(_))
    ));
    assert!(matches!(
        resolver.resolve("app.example.authBasic").await,
        Ok(OAuthLexiconResolution::Resolved(_))
    ));
    assert_eq!(upstream.calls.load(Ordering::SeqCst), 3);

    clock.advance(301);
    assert!(matches!(
        resolver.resolve("app.example.authBasic").await,
        Ok(OAuthLexiconResolution::Resolved(_))
    ));
    assert_eq!(upstream.calls.load(Ordering::SeqCst), 4);

    // Past 90 days stale TTL, fails.
    clock.advance(91 * 86_400);
    assert!(resolver.resolve("app.example.authBasic").await.is_err());

    // Negative cache avoids hammering missing NSIDs, then recovers after cooldown.
    upstream.failing.store(false, Ordering::SeqCst);
    let before = upstream.calls.load(Ordering::SeqCst);
    assert_eq!(
        resolver.resolve("app.example.missing").await.unwrap(),
        OAuthLexiconResolution::NotFound
    );
    assert_eq!(
        resolver.resolve("app.example.missing").await.unwrap(),
        OAuthLexiconResolution::NotFound
    );
    assert_eq!(upstream.calls.load(Ordering::SeqCst), before + 1);

    let missing_doc = OAuthLexiconDocument::from_json("app.example.missing", None, None, {
        let mut v: serde_json::Value = serde_json::from_slice(&auth_basic_json(None)).unwrap();
        v["id"] = serde_json::Value::String("app.example.missing".into());
        serde_json::to_vec(&v).unwrap()
    })
    .unwrap();
    upstream.docs.lock().await.insert(
        "app.example.missing".into(),
        OAuthLexiconResolution::Resolved(Box::new(missing_doc)),
    );
    clock.advance(301);
    assert!(matches!(
        resolver.resolve("app.example.missing").await,
        Ok(OAuthLexiconResolution::Resolved(_))
    ));
}

#[tokio::test]
async fn caching_resolver_evicts_expired_and_caps_backoff_tracking_maps() {
    let basic_doc =
        OAuthLexiconDocument::from_json("app.example.authBasic", None, None, auth_basic_json(None))
            .unwrap();
    let mut initial = HashMap::new();
    for idx in 0..5 {
        let nsid = format!("app.example.outage{idx}");
        let mut v: serde_json::Value = serde_json::from_slice(&auth_basic_json(None)).unwrap();
        v["id"] = serde_json::Value::String(nsid.clone());
        let doc =
            OAuthLexiconDocument::from_json(&nsid, None, None, serde_json::to_vec(&v).unwrap())
                .unwrap();
        initial.insert(nsid, OAuthLexiconResolution::Resolved(Box::new(doc)));
    }
    initial.insert(
        "app.example.authBasic".into(),
        OAuthLexiconResolution::Resolved(Box::new(basic_doc)),
    );
    let upstream = Arc::new(MutableUpstream::new(initial));
    let clock = Arc::new(TestClock::new(1_700_000_000));
    let resolver =
        CachingOAuthLexiconResolver::new(upstream.clone(), Arc::new(InMemoryOAuthStore::new()))
            .with_clock(clock.clone())
            .with_ttls(60, 86_400)
            .with_backoffs(120, 120)
            .with_max_backoff_entries(3);

    // Populate cache for 5 NSIDs while upstream succeeds, then expire fresh TTL and trigger outage.
    for idx in 0..5 {
        assert!(
            resolver
                .resolve(&format!("app.example.outage{idx}"))
                .await
                .is_ok()
        );
    }
    clock.advance(61);
    upstream.failing.store(true, Ordering::SeqCst);
    for idx in 0..5 {
        assert!(
            resolver
                .resolve(&format!("app.example.outage{idx}"))
                .await
                .is_ok()
        );
    }
    // Missing NSIDs populate `negative_until` up to the configured cap of 3.
    upstream.failing.store(false, Ordering::SeqCst);
    for idx in 0..5 {
        assert_eq!(
            resolver
                .resolve(&format!("app.example.never{idx}"))
                .await
                .unwrap(),
            OAuthLexiconResolution::NotFound
        );
    }
    let (neg_len, outage_len) = resolver.backoff_tracking_counts().await;
    assert_eq!(neg_len, 3);
    assert_eq!(outage_len, 3);

    // Advancing past TTL prunes all expired entries even when those NSIDs never succeed again.
    clock.advance(121);
    assert_eq!(resolver.backoff_tracking_counts().await, (0, 0));
}

#[tokio::test]
async fn caching_resolver_honors_negative_backoff_when_expired_cache_entry_exists() {
    let basic_doc =
        OAuthLexiconDocument::from_json("app.example.authBasic", None, None, auth_basic_json(None))
            .unwrap();
    let upstream = Arc::new(MutableUpstream::new(HashMap::from([(
        "app.example.authBasic".into(),
        OAuthLexiconResolution::Resolved(Box::new(basic_doc.clone())),
    )])));
    let clock = Arc::new(TestClock::new(1_700_000_000));
    let resolver =
        CachingOAuthLexiconResolver::new(upstream.clone(), Arc::new(InMemoryOAuthStore::new()))
            .with_clock(clock.clone())
            .with_ttls(60, 120)
            .with_backoffs(300, 300);

    // Populate persistent cache entry first.
    assert!(matches!(
        resolver.resolve("app.example.authBasic").await,
        Ok(OAuthLexiconResolution::Resolved(_))
    ));
    assert_eq!(upstream.calls.load(Ordering::SeqCst), 1);

    // SV-07: Expire past `stale_until_secs` while upstream has a transient outage -> returns Err
    // and MUST NOT negative-cache the transient failure or turn it into Ok(NotFound).
    clock.advance(200);
    upstream.failing.store(true, Ordering::SeqCst);
    assert!(resolver.resolve("app.example.authBasic").await.is_err());
    assert_eq!(upstream.calls.load(Ordering::SeqCst), 2);
    assert!(
        resolver.resolve("app.example.authBasic").await.is_err(),
        "transient failure must not be converted into cached NotFound"
    );
    assert_eq!(upstream.calls.load(Ordering::SeqCst), 3);

    // Uncached transient failure also retries immediately on recovery (never cached).
    assert!(resolver.resolve("app.example.brandNew").await.is_err());
    assert_eq!(upstream.calls.load(Ordering::SeqCst), 4);
    upstream.failing.store(false, Ordering::SeqCst);
    assert!(
        matches!(
            resolver.resolve("app.example.authBasic").await,
            Ok(OAuthLexiconResolution::Resolved(_))
        ),
        "must recover immediately without waiting for negative_ttl_secs"
    );
    assert_eq!(upstream.calls.load(Ordering::SeqCst), 5);

    // Genuine upstream NotFound after stale_until_secs DOES honor negative backoff even though
    // `get_cached_lexicon` still returns `Some(entry)`.
    clock.advance(200);
    upstream.docs.lock().await.remove("app.example.authBasic");
    assert_eq!(
        resolver.resolve("app.example.authBasic").await.unwrap(),
        OAuthLexiconResolution::NotFound
    );
    assert_eq!(upstream.calls.load(Ordering::SeqCst), 6);
    assert_eq!(
        resolver.resolve("app.example.authBasic").await.unwrap(),
        OAuthLexiconResolution::NotFound
    );
    assert_eq!(upstream.calls.load(Ordering::SeqCst), 6);

    // After negative backoff lapses and upstream republishes, cache refreshes.
    upstream.docs.lock().await.insert(
        "app.example.authBasic".into(),
        OAuthLexiconResolution::Resolved(Box::new(basic_doc)),
    );
    clock.advance(301);
    assert!(matches!(
        resolver.resolve("app.example.authBasic").await,
        Ok(OAuthLexiconResolution::Resolved(_))
    ));
    assert_eq!(upstream.calls.load(Ordering::SeqCst), 7);
}

#[tokio::test]
#[allow(clippy::too_many_lines)]
async fn permission_set_percent_audience_consent_and_unresolvable_par() {
    let basic_doc =
        OAuthLexiconDocument::from_json("app.example.authBasic", None, None, auth_basic_json(None))
            .unwrap();
    let other_doc = OAuthLexiconDocument::from_json(
        "app.example.other",
        None,
        None,
        serde_json::to_vec(&serde_json::json!({
            "lexicon": 1,
            "id": "app.example.other",
            "defs": { "main": { "type": "query" } }
        }))
        .unwrap(),
    )
    .unwrap();
    let upstream = Arc::new(MutableUpstream::new(HashMap::from([
        (
            "app.example.authBasic".into(),
            OAuthLexiconResolution::Resolved(Box::new(basic_doc)),
        ),
        (
            "app.example.other".into(),
            OAuthLexiconResolution::Resolved(Box::new(other_doc)),
        ),
    ])));
    let scope_resolver = Arc::new(PetrelOAuthScopeResolver::new(upstream.clone()));

    // Inherited % audience preserves `%26` vs `&`.
    let include_percent =
        "include:app.example.authBasic?aud=did:web:api.example.com%23svc%2526admin";
    let harness = TestServer::new_with_scope_resolver(
        OAuthAccessTokenFormat::Opaque,
        Some(scope_resolver.clone()),
    )
    .await;
    let client_id = "https://perm.example.com/client.json";
    let redirect = "https://perm.example.com/cb";
    harness
        .clients
        .register(OAuthResolvedClientMetadata {
            kind: OAuthClientKind::Discoverable,
            metadata: OAuthClientMetadata {
                client_id: client_id.to_owned(),
                client_name: Some("Perm App".to_owned()),
                client_uri: None,
                logo_uri: None,
                tos_uri: None,
                policy_uri: None,
                application_type: OAuthApplicationType::Web,
                grant_types: vec!["authorization_code".into(), "refresh_token".into()],
                response_types: vec!["code".into()],
                redirect_uris: vec![redirect.into()],
                scope: Some(format!(
                    "atproto {include_percent} include:app.example.other"
                )),
                token_endpoint_auth_method: OAuthTokenEndpointAuthMethod::None,
                token_endpoint_auth_signing_alg: None,
                dpop_bound_access_tokens: true,
                jwks_uri: None,
                jwks: None,
            },
            key_set: None,
        })
        .await;

    let mut client = TestClient::web(&harness);
    client.client_id = client_id.into();
    client.redirect_uri = redirect.into();
    let tok = client
        .sign_in(
            common::ALICE_HANDLE,
            "alice-password",
            &format!("atproto {include_percent}"),
        )
        .await;
    let verifier = harness
        .server
        .resource_verifier()
        .with_require_dpop_nonce(false);
    let rpc_url = "https://api.example.com/xrpc/app.example.getFeed";
    let ath = OAuthDpopProofValidator::access_token_hash(&tok.access_token);
    let proof = make_dpop_proof(
        &client.dpop_key,
        "GET",
        rpc_url,
        None,
        Some(&ath),
        harness.clock.now_secs(),
        "pct-1",
    );
    let grant = verifier
        .authenticate(
            "GET",
            rpc_url,
            &OAuthHttpHeaders::new([
                (
                    "Authorization",
                    format!("DPoP {}", tok.access_token).as_str(),
                ),
                ("DPoP", proof.as_str()),
            ]),
        )
        .await
        .expect("rpc grant");
    assert!(
        grant
            .require_rpc("app.example.getFeed", "did:web:api.example.com#svc%26admin")
            .is_ok()
    );
    assert!(
        grant
            .require_rpc("app.example.getFeed", "did:web:api.example.com#svc&admin")
            .is_err()
    );
    assert!(grant.require_repo("app.example.post", "create").is_ok());
    assert!(grant.require_repo("com.other.thing", "create").is_err());
    assert!(grant.require_repo("app.example.like", "create").is_err());

    // Localized consent description.
    let requested =
        petrel_oauth_scopes::ScopeSet::from_scope_string(&format!("atproto {include_percent}"));
    let expanded = scope_resolver
        .resolve_scopes(
            &requested,
            &requested,
            petrel_oauth_scopes::OAuthUnknownScopePolicy::Reject,
            OAuthScopeResolutionStage::Authorization,
            &["fr-CA", "en"],
        )
        .await
        .expect("localized summary");
    let perm_desc: &OAuthScopeDescription = expanded
        .descriptions
        .iter()
        .find(|d| d.source_nsid.as_deref() == Some("app.example.authBasic"))
        .expect("permission-set description");
    assert_eq!(perm_desc.title.as_deref(), Some("Bases d'Example"));
    assert_eq!(perm_desc.detail.as_deref(), Some("Post and read your feed"));

    // Non-permission-set include rejected at PAR with invalid_scope.
    let challenge = client.challenge();
    let par_non_perm = client
        .send_post(
            "/oauth/par",
            &[
                ("response_type", "code"),
                ("code_challenge", &challenge),
                ("code_challenge_method", "S256"),
                ("state", "s-nonperm"),
                ("redirect_uri", redirect),
                ("scope", "atproto include:app.example.other"),
            ],
        )
        .await;
    assert_eq!(par_non_perm.status, 400);
    assert!(par_non_perm.text().contains("invalid_scope"));

    // No scope_resolver configured -> include fails at PAR too.
    let no_resolver_harness =
        TestServer::new_with_scope_resolver(OAuthAccessTokenFormat::Opaque, None).await;
    no_resolver_harness
        .clients
        .register(harness.clients.resolve(client_id).await.unwrap())
        .await;
    let mut no_res_client = TestClient::web(&no_resolver_harness);
    no_res_client.client_id = client_id.into();
    no_res_client.redirect_uri = redirect.into();
    let challenge2 = no_res_client.challenge();
    let par_no_res = no_res_client
        .send_post(
            "/oauth/par",
            &[
                ("response_type", "code"),
                ("code_challenge", &challenge2),
                ("code_challenge_method", "S256"),
                ("state", "s-nores"),
                ("redirect_uri", redirect),
                ("scope", &format!("atproto {include_percent}")),
            ],
        )
        .await;
    assert_eq!(par_no_res.status, 400);
    assert!(par_no_res.text().contains("invalid_scope"));

    let _ = (OAuthHttpRequest::new("GET", "/"),);
}

/// SV-07: resource verification NEVER re-resolves `include:` scopes live and fails closed on
/// unexpanded `include:`; consent-time expanded scopes + permission-set CIDs are persisted on
/// `OAuthSession`; refresh-time re-expansion applies shrinks immediately across all policies,
/// handles growth per `IncludeRefreshGrowthPolicy::{Apply, RequireReconsent, Pinned}`, emits
/// structured `OAuthPermissionChangeEvent`s, and fails closed (`503`) without rotating the
/// refresh token when upstream resolution fails.
#[tokio::test]
#[allow(clippy::too_many_lines)]
async fn sv07_no_live_resource_resolution_pinned_cids_and_refresh_growth_policies() {
    use petrel_server::lexicon::{
        IncludeRefreshGrowthPolicy, OAuthPermissionChangeEvent, OAuthPermissionChangeObserver,
    };
    use petrel_server::oauth::interface::{
        DefaultOAuthHtmlRenderer, OAuthAuthorizationPageRequest,
    };
    use petrel_server::oauth::{
        OAuthAuthorizationServer, OAuthAuthorizationServerConfiguration,
        OAuthResourceServerVerifier, OAuthResourceVerificationMode,
    };
    use petrel_server::store::{OAuthServerStores, OAuthTokenStore as _};
    use petrel_server::support::OAuthKeyedDigest;

    struct RecordingObserver {
        events: std::sync::Mutex<Vec<OAuthPermissionChangeEvent>>,
    }
    impl OAuthPermissionChangeObserver for RecordingObserver {
        fn on_permission_change(&self, event: OAuthPermissionChangeEvent) {
            self.events.lock().unwrap().push(event);
        }
    }

    let make_doc = |cid: &str, actions: &[&str], include_like: bool| {
        let mut perms = vec![serde_json::json!({
            "type": "permission",
            "resource": "repo",
            "collection": ["app.example.post"],
            "action": actions
        })];
        if include_like {
            perms.push(serde_json::json!({
                "type": "permission",
                "resource": "repo",
                "collection": ["app.example.like"],
                "action": ["create"]
            }));
        }
        OAuthLexiconDocument::from_json(
            "app.example.perm",
            Some(cid.to_owned()),
            Some("did:plc:lexauthority1234567890".to_owned()),
            serde_json::to_vec(&serde_json::json!({
                "lexicon": 1,
                "id": "app.example.perm",
                "defs": {
                    "main": {
                        "type": "permission-set",
                        "title": "Example Perm",
                        "permissions": perms
                    }
                }
            }))
            .unwrap(),
        )
        .unwrap()
    };

    for policy in [
        IncludeRefreshGrowthPolicy::Apply,
        IncludeRefreshGrowthPolicy::RequireReconsent,
        IncludeRefreshGrowthPolicy::Pinned,
    ] {
        let upstream = Arc::new(MutableUpstream::new(HashMap::from([(
            "app.example.perm".into(),
            OAuthLexiconResolution::Resolved(Box::new(make_doc(
                "bafy-cid-v1",
                &["create", "update"],
                false,
            ))),
        )])));
        let scope_resolver: Arc<dyn OAuthLexiconScopeResolution> =
            Arc::new(PetrelOAuthScopeResolver::new(upstream.clone()));
        let observer = Arc::new(RecordingObserver {
            events: std::sync::Mutex::new(Vec::new()),
        });

        let clock = Arc::new(TestClock::new(1_700_000_000));
        let random = Arc::new(common::TestRandom::new());
        let store = Arc::new(InMemoryOAuthStore::new());
        let clients = Arc::new(petrel_server::clients::StaticOAuthClientResolver::new());
        let client_id = "https://sv07.example.com/client.json";
        let redirect = "https://sv07.example.com/cb";
        clients
            .register(OAuthResolvedClientMetadata {
                kind: OAuthClientKind::Discoverable,
                metadata: OAuthClientMetadata {
                    client_id: client_id.to_owned(),
                    client_name: Some("SV07 App".to_owned()),
                    client_uri: None,
                    logo_uri: None,
                    tos_uri: None,
                    policy_uri: None,
                    application_type: OAuthApplicationType::Web,
                    grant_types: vec!["authorization_code".into(), "refresh_token".into()],
                    response_types: vec!["code".into()],
                    redirect_uris: vec![redirect.into()],
                    scope: Some("atproto include:app.example.perm".into()),
                    token_endpoint_auth_method: OAuthTokenEndpointAuthMethod::None,
                    token_endpoint_auth_signing_alg: None,
                    dpop_bound_access_tokens: true,
                    jwks_uri: None,
                    jwks: None,
                },
                key_set: None,
            })
            .await;

        let mut cfg =
            OAuthAuthorizationServerConfiguration::new(common::TEST_ISSUER, vec![9_u8; 32])
                .unwrap();
        cfg.access_token_format = OAuthAccessTokenFormat::Jwt;
        cfg.include_refresh_growth_policy = policy;
        let server = OAuthAuthorizationServer::with_dependencies(
            cfg,
            OAuthServerStores::from_unified(store.clone()),
            Arc::new(common::TestAccounts::with_alice_and_bob()),
            clients.clone(),
            Some(scope_resolver),
            Arc::new(DefaultOAuthHtmlRenderer),
            clock.clone(),
            random.clone(),
        )
        .unwrap()
        .with_permission_change_observer(observer.clone());

        let harness = TestServer {
            issuer: common::TEST_ISSUER.to_owned(),
            clock: clock.clone(),
            random,
            store: store.clone(),
            clients,
            lexicons: Arc::new(petrel_server::lexicon::StaticOAuthLexiconResolver::new()),
            confidential_key: petrel_server::jose::OAuthSigningKey::generate(
                petrel_server::jose::OAuthJwsAlgorithm::Es256,
                Some("unused".into()),
            )
            .unwrap(),
            server,
        };

        let mut client = TestClient::web(&harness);
        client.client_id = client_id.to_owned();
        client.redirect_uri = redirect.to_owned();
        let tok1 = client
            .sign_in(
                common::ALICE_HANDLE,
                "alice-password",
                "atproto include:app.example.perm",
            )
            .await;

        // Consent-time expanded_scope + permission_sets (with CID & source_did) are stored on OAuthSession.
        let digest = OAuthKeyedDigest::new(vec![9_u8; 32]).unwrap();
        let at1_digest = digest.digest_str(
            &tok1.access_token,
            petrel_server::support::DigestPurpose::AccessToken,
        );
        let sess1 = store
            .lookup_by_access_token_digest(&at1_digest)
            .await
            .unwrap()
            .expect("session stored");
        assert!(sess1.expanded_scope.is_some());
        assert_eq!(sess1.permission_sets.len(), 1);
        assert_eq!(sess1.permission_sets[0].cid.as_deref(), Some("bafy-cid-v1"));
        assert_eq!(
            sess1.permission_sets[0].source_did.as_deref(),
            Some("did:plc:lexauthority1234567890")
        );

        // 1. Resource verification NEVER calls upstream lexicon resolver (even when upstream fails!).
        let calls_before_auth = upstream.calls.load(Ordering::SeqCst);
        upstream.failing.store(true, Ordering::SeqCst);
        let shared_verifier = harness
            .server
            .resource_verifier()
            .with_require_dpop_nonce(false);
        let stateless_verifier = OAuthResourceServerVerifier::new(
            OAuthResourceVerificationMode::Stateless {
                issuer: common::TEST_ISSUER.to_owned(),
                expected_audience: common::TEST_ISSUER.to_owned(),
                jwks: harness.server.jwks().unwrap(),
            },
            petrel_server::dpop::OAuthDpopNonceService::new([9_u8; 32], 180, 2).unwrap(),
            digest.clone(),
            store.clone(),
            clock.clone(),
        )
        .with_require_dpop_nonce(false);

        let rpc_url = "https://api.example.com/xrpc/app.example.post";
        let ath1 = OAuthDpopProofValidator::access_token_hash(&tok1.access_token);
        for (label, verifier, jti) in [
            ("shared", &shared_verifier, "sv07-r1-s"),
            ("stateless", &stateless_verifier, "sv07-r1-j"),
        ] {
            let p = make_dpop_proof(
                &client.dpop_key,
                "GET",
                rpc_url,
                None,
                Some(&ath1),
                clock.now_secs(),
                jti,
            );
            let g = verifier
                .authenticate(
                    "GET",
                    rpc_url,
                    &OAuthHttpHeaders::new([
                        (
                            "Authorization",
                            format!("DPoP {}", tok1.access_token).as_str(),
                        ),
                        ("DPoP", p.as_str()),
                    ]),
                )
                .await
                .unwrap_or_else(|e| panic!("{label} auth failed: {e}"));
            assert!(g.require_repo("app.example.post", "create").is_ok());
            assert!(g.require_repo("app.example.post", "update").is_ok());
            assert!(g.require_repo("app.example.like", "create").is_err());
        }
        assert_eq!(
            upstream.calls.load(Ordering::SeqCst),
            calls_before_auth,
            "resource verification must NEVER resolve include: live"
        );

        // 2. Refresh while upstream is failing -> 503 and refresh token is NOT consumed.
        let fail_refresh = client
            .send_post(
                "/oauth/token",
                &[
                    ("grant_type", "refresh_token"),
                    ("refresh_token", &tok1.refresh_token),
                ],
            )
            .await;
        assert_eq!(fail_refresh.status, 503);

        // 3. Upstream lexicon simultaneously SHRINKS (drops `update` on post) and GROWS (adds `app.example.like:create`).
        upstream.failing.store(false, Ordering::SeqCst);
        upstream.docs.lock().await.insert(
            "app.example.perm".into(),
            OAuthLexiconResolution::Resolved(Box::new(make_doc("bafy-cid-v2", &["create"], true))),
        );
        clock.advance(10);
        let ok_refresh = client
            .send_post(
                "/oauth/token",
                &[
                    ("grant_type", "refresh_token"),
                    ("refresh_token", &tok1.refresh_token),
                ],
            )
            .await;
        assert_eq!(
            ok_refresh.status,
            200,
            "refresh after upstream recovery failed ({policy:?}): {}",
            ok_refresh.text()
        );
        let tok2: common::TokenResponse = serde_json::from_slice(&ok_refresh.body).unwrap();

        let ath2 = OAuthDpopProofValidator::access_token_hash(&tok2.access_token);
        for (label, verifier, jti) in [
            ("shared", &shared_verifier, "sv07-r2-s"),
            ("stateless", &stateless_verifier, "sv07-r2-j"),
        ] {
            let p = make_dpop_proof(
                &client.dpop_key,
                "GET",
                rpc_url,
                None,
                Some(&ath2),
                clock.now_secs(),
                jti,
            );
            let g2 = verifier
                .authenticate(
                    "GET",
                    rpc_url,
                    &OAuthHttpHeaders::new([
                        (
                            "Authorization",
                            format!("DPoP {}", tok2.access_token).as_str(),
                        ),
                        ("DPoP", p.as_str()),
                    ]),
                )
                .await
                .unwrap_or_else(|e| panic!("{label} post-refresh auth failed: {e}"));
            // Existing `post:create` retained; removed `post:update` shrunk IMMEDIATELY for ALL policies!
            assert!(g2.require_repo("app.example.post", "create").is_ok());
            assert!(
                g2.require_repo("app.example.post", "update").is_err(),
                "{policy:?}/{label}: shrink must apply immediately"
            );
            // Growth `like:create` depends on IncludeRefreshGrowthPolicy:
            match policy {
                IncludeRefreshGrowthPolicy::Apply => {
                    assert!(
                        g2.require_repo("app.example.like", "create").is_ok(),
                        "Apply must grant newly added scope immediately"
                    );
                }
                IncludeRefreshGrowthPolicy::RequireReconsent
                | IncludeRefreshGrowthPolicy::Pinned => {
                    assert!(
                        g2.require_repo("app.example.like", "create").is_err(),
                        "{policy:?} must NOT auto-grant newly added scope"
                    );
                }
            }
        }

        // Verify persisted session audit fields & observer event
        let at2_digest = digest.digest_str(
            &tok2.access_token,
            petrel_server::support::DigestPurpose::AccessToken,
        );
        let sess2 = store
            .lookup_by_access_token_digest(&at2_digest)
            .await
            .unwrap()
            .expect("refreshed session");
        assert!(sess2.permissions_updated_at_secs.is_some());
        match policy {
            IncludeRefreshGrowthPolicy::Apply => {
                assert!(sess2.pending_scope_upgrade.is_none());
                assert_eq!(sess2.permission_sets[0].cid.as_deref(), Some("bafy-cid-v2"));
            }
            IncludeRefreshGrowthPolicy::RequireReconsent => {
                let pending = sess2
                    .pending_scope_upgrade
                    .as_ref()
                    .expect("RequireReconsent must record pending_scope_upgrade");
                assert!(
                    pending
                        .added_scopes
                        .iter()
                        .any(|s| s.contains("app.example.like")),
                    "pending added_scopes: {:?}",
                    pending.added_scopes
                );
                assert_eq!(
                    pending.candidate_permission_sets[0].cid.as_deref(),
                    Some("bafy-cid-v2")
                );
            }
            IncludeRefreshGrowthPolicy::Pinned => {
                assert!(sess2.pending_scope_upgrade.is_none());
            }
        }
        {
            let events = observer.events.lock().unwrap();
            assert_eq!(events.len(), 1, "observer must fire on permission change");
            assert_eq!(events[0].policy, policy);
            assert_ne!(events[0].removed_scopes.len(), 0);
            match policy {
                IncludeRefreshGrowthPolicy::Apply => {
                    assert_ne!(events[0].applied_added_scopes.len(), 0);
                    assert_eq!(events[0].pending_added_scopes.len(), 0);
                }
                IncludeRefreshGrowthPolicy::RequireReconsent
                | IncludeRefreshGrowthPolicy::Pinned => {
                    assert_eq!(events[0].applied_added_scopes.len(), 0);
                    assert_ne!(events[0].pending_added_scopes.len(), 0);
                }
            }
        }

        // SV-07: Second refresh with UNCHANGED upstream must NOT fire spurious observer events
        // or bump permissions_updated_at_secs / pending_scope_upgrade.detected_at_secs.
        let prev_updated_at = sess2.permissions_updated_at_secs;
        let prev_detected_at = sess2
            .pending_scope_upgrade
            .as_ref()
            .map(|u| u.detected_at_secs);
        clock.advance(25);
        let unchanged_refresh = client
            .send_post(
                "/oauth/token",
                &[
                    ("grant_type", "refresh_token"),
                    ("refresh_token", &tok2.refresh_token),
                ],
            )
            .await;
        assert_eq!(unchanged_refresh.status, 200);
        let tok3: common::TokenResponse = serde_json::from_slice(&unchanged_refresh.body).unwrap();
        let at3_digest = digest.digest_str(
            &tok3.access_token,
            petrel_server::support::DigestPurpose::AccessToken,
        );
        let sess3 = store
            .lookup_by_access_token_digest(&at3_digest)
            .await
            .unwrap()
            .expect("3rd refreshed session");
        assert_eq!(
            observer.events.lock().unwrap().len(),
            1,
            "{policy:?}: unchanged refresh must not emit spurious permission-change event"
        );
        assert_eq!(
            sess3.permissions_updated_at_secs, prev_updated_at,
            "{policy:?}: unchanged refresh must not bump permissions_updated_at_secs"
        );
        assert_eq!(
            sess3
                .pending_scope_upgrade
                .as_ref()
                .map(|u| u.detected_at_secs),
            prev_detected_at,
            "{policy:?}: unchanged refresh must preserve pending_scope_upgrade.detected_at_secs"
        );
    }

    // 3b. SV-07 wildcard narrowing + simultaneous growth under RequireReconsent/Pinned keeps
    // narrowed concrete scope inside `effective_permission_sets[0].expanded_scopes`.
    {
        let wildcard_doc = OAuthLexiconDocument::from_json(
            "app.example.wild",
            Some("bafy-wild-v1".into()),
            Some("did:plc:lexauthority1234567890".into()),
            serde_json::to_vec(&serde_json::json!({
                "lexicon": 1,
                "id": "app.example.wild",
                "defs": {
                    "main": {
                        "type": "permission-set",
                        "title": "Wildcard Perm",
                        "permissions": [{
                            "type": "permission",
                            "resource": "repo",
                            "collection": ["app.example.post"]
                        }]
                    }
                }
            }))
            .unwrap(),
        )
        .unwrap();
        let narrowed_plus_growth = OAuthLexiconDocument::from_json(
            "app.example.wild",
            Some("bafy-wild-v2".into()),
            Some("did:plc:lexauthority1234567890".into()),
            serde_json::to_vec(&serde_json::json!({
                "lexicon": 1,
                "id": "app.example.wild",
                "defs": {
                    "main": {
                        "type": "permission-set",
                        "title": "Wildcard Perm",
                        "permissions": [
                            {
                                "type": "permission",
                                "resource": "repo",
                                "collection": ["app.example.post"],
                                "action": ["create"]
                            },
                            {
                                "type": "permission",
                                "resource": "repo",
                                "collection": ["app.example.like"],
                                "action": ["create"]
                            }
                        ]
                    }
                }
            }))
            .unwrap(),
        )
        .unwrap();
        let upstream = Arc::new(MutableUpstream::new(HashMap::from([(
            "app.example.wild".into(),
            OAuthLexiconResolution::Resolved(Box::new(wildcard_doc)),
        )])));
        let scope_resolver: Arc<dyn OAuthLexiconScopeResolution> =
            Arc::new(PetrelOAuthScopeResolver::new(upstream.clone()));
        let clock = Arc::new(TestClock::new(1_700_000_000));
        let random = Arc::new(common::TestRandom::new());
        let store = Arc::new(InMemoryOAuthStore::new());
        let clients = Arc::new(petrel_server::clients::StaticOAuthClientResolver::new());
        let client_id = "https://wild.example.com/client.json";
        let redirect = "https://wild.example.com/cb";
        clients
            .register(OAuthResolvedClientMetadata {
                kind: OAuthClientKind::Discoverable,
                metadata: OAuthClientMetadata {
                    client_id: client_id.to_owned(),
                    client_name: Some("Wild App".to_owned()),
                    client_uri: None,
                    logo_uri: None,
                    tos_uri: None,
                    policy_uri: None,
                    application_type: OAuthApplicationType::Web,
                    grant_types: vec!["authorization_code".into(), "refresh_token".into()],
                    response_types: vec!["code".into()],
                    redirect_uris: vec![redirect.into()],
                    scope: Some("atproto include:app.example.wild".into()),
                    token_endpoint_auth_method: OAuthTokenEndpointAuthMethod::None,
                    token_endpoint_auth_signing_alg: None,
                    dpop_bound_access_tokens: true,
                    jwks_uri: None,
                    jwks: None,
                },
                key_set: None,
            })
            .await;
        let mut cfg =
            OAuthAuthorizationServerConfiguration::new(common::TEST_ISSUER, vec![9_u8; 32])
                .unwrap();
        cfg.include_refresh_growth_policy = IncludeRefreshGrowthPolicy::RequireReconsent;
        let server = OAuthAuthorizationServer::with_dependencies(
            cfg,
            OAuthServerStores::from_unified(store.clone()),
            Arc::new(common::TestAccounts::with_alice_and_bob()),
            clients.clone(),
            Some(scope_resolver),
            Arc::new(DefaultOAuthHtmlRenderer),
            clock.clone(),
            random.clone(),
        )
        .unwrap();
        let harness = TestServer {
            issuer: common::TEST_ISSUER.to_owned(),
            clock: clock.clone(),
            random,
            store: store.clone(),
            clients,
            lexicons: Arc::new(petrel_server::lexicon::StaticOAuthLexiconResolver::new()),
            confidential_key: petrel_server::jose::OAuthSigningKey::generate(
                petrel_server::jose::OAuthJwsAlgorithm::Es256,
                Some("unused".into()),
            )
            .unwrap(),
            server,
        };
        let mut client = TestClient::web(&harness);
        client.client_id = client_id.to_owned();
        client.redirect_uri = redirect.to_owned();
        let tok1 = client
            .sign_in(
                common::ALICE_HANDLE,
                "alice-password",
                "atproto include:app.example.wild",
            )
            .await;

        upstream.docs.lock().await.insert(
            "app.example.wild".into(),
            OAuthLexiconResolution::Resolved(Box::new(narrowed_plus_growth)),
        );
        clock.advance(10);
        let refresh = client
            .send_post(
                "/oauth/token",
                &[
                    ("grant_type", "refresh_token"),
                    ("refresh_token", &tok1.refresh_token),
                ],
            )
            .await;
        assert_eq!(refresh.status, 200);
        let tok2: common::TokenResponse = serde_json::from_slice(&refresh.body).unwrap();
        let digest = OAuthKeyedDigest::new(vec![9_u8; 32]).unwrap();
        let at2_digest = digest.digest_str(
            &tok2.access_token,
            petrel_server::support::DigestPurpose::AccessToken,
        );
        let sess2 = store
            .lookup_by_access_token_digest(&at2_digest)
            .await
            .unwrap()
            .expect("narrowed session");
        assert!(
            sess2.permission_sets[0]
                .expanded_scopes
                .iter()
                .any(|s| s == "repo:app.example.post?action=create"),
            "narrowed wildcard concrete scope must be retained in pinned audit metadata: {:?}",
            sess2.permission_sets[0].expanded_scopes
        );
        assert!(
            !sess2.permission_sets[0]
                .expanded_scopes
                .iter()
                .any(|s| s.contains("app.example.like")),
            "unconsented growth must not appear in pinned audit metadata: {:?}",
            sess2.permission_sets[0].expanded_scopes
        );
    }

    // 4. Fail-closed: an OAuthSession with `include:` and `expanded_scope: None` MUST be rejected
    // by OAuthResourceServerVerifier with 401 invalid_token.
    let harness = TestServer::new(OAuthAccessTokenFormat::Opaque).await;
    let dpop_key = petrel_server::jose::OAuthSigningKey::generate(
        petrel_server::jose::OAuthJwsAlgorithm::Es256,
        None,
    )
    .unwrap();
    let jkt = dpop_key.thumbprint().unwrap();
    let raw_token = "unexpanded-include-opaque-token";
    let digest = OAuthKeyedDigest::new(vec![7_u8; 32]).unwrap();
    let session = petrel_server::store::OAuthSession {
        session_id: "sess-unexpanded".into(),
        client_id: common::WEB_CLIENT_ID.into(),
        binding: petrel_server::store::OAuthGrantBinding::Subject {
            did: common::ALICE_DID.into(),
        },
        scope: "atproto include:app.example.perm".into(),
        expanded_scope: None,
        permission_sets: Vec::new(),
        pending_scope_upgrade: None,
        permissions_updated_at_secs: None,
        dpop_jkt: Some(jkt),
        access_token_digest: digest.digest_str(
            raw_token,
            petrel_server::support::DigestPurpose::AccessToken,
        ),
        access_token_expires_at_secs: harness.clock.now_secs() + 300,
        refresh_token_digest: None,
        previous_refresh_token_digest: None,
        refresh_token_generation: 1,
        created_at_secs: harness.clock.now_secs(),
        expires_at_secs: harness.clock.now_secs() + 3600,
        hard_expires_at_secs: None,
        revoked_at_secs: None,
    };
    harness.store.store_session(session).await.unwrap();
    let verifier = harness
        .server
        .resource_verifier()
        .with_require_dpop_nonce(false);
    let url = "https://api.example.com/xrpc/app.example.post";
    let ath = OAuthDpopProofValidator::access_token_hash(raw_token);
    let proof = make_dpop_proof(
        &dpop_key,
        "GET",
        url,
        None,
        Some(&ath),
        harness.clock.now_secs(),
        "sv07-unexp-1",
    );
    let err = verifier
        .authenticate(
            "GET",
            url,
            &OAuthHttpHeaders::new([
                ("Authorization", format!("DPoP {raw_token}").as_str()),
                ("DPoP", proof.as_str()),
            ]),
        )
        .await
        .unwrap_err();
    assert_eq!(err.status, 401);
    assert_eq!(err.error, "invalid_token");

    let _ = OAuthAuthorizationPageRequest {
        flow_id: String::new(),
        csrf_token: String::new(),
        action_url: String::new(),
        client: harness
            .clients
            .resolve(common::WEB_CLIENT_ID)
            .await
            .unwrap(),
        redirect_uri: common::WEB_REDIRECT.to_owned(),
        requested_scope: "atproto".to_owned(),
        scope_descriptions: Vec::new(),
        permission_sets: Vec::new(),
        login_hint: None,
        error_message: None,
    };
}

/// SV-07 regression: when an `include:` update narrows one Space target dimension while widening
/// another (e.g., `authority=*&skey=room1` -> `authority=<did>&skey=*`), `Pinned` and
/// `RequireReconsent` refresh reconciliation preserves their exact dimensional intersection
/// (`authority=<did>&skey=room1`) while revoking narrowed-out access and refusing widened access.
#[tokio::test]
#[allow(clippy::too_many_lines)]
async fn sv07_refresh_preserves_partially_overlapping_space_wildcards_under_pinned_and_reconsent() {
    use petrel_oauth_scopes::{SpaceOperation, SpaceTarget};
    use petrel_server::lexicon::{
        IncludeRefreshGrowthPolicy, OAuthPermissionChangeEvent, OAuthPermissionChangeObserver,
    };
    use petrel_server::oauth::interface::DefaultOAuthHtmlRenderer;
    use petrel_server::oauth::{
        OAuthAuthorizationServer, OAuthAuthorizationServerConfiguration,
        OAuthResourceServerVerifier, OAuthResourceVerificationMode,
    };
    use petrel_server::store::{OAuthServerStores, OAuthTokenStore as _};
    use petrel_server::support::OAuthKeyedDigest;

    struct RecordingObserver {
        events: std::sync::Mutex<Vec<OAuthPermissionChangeEvent>>,
    }
    impl OAuthPermissionChangeObserver for RecordingObserver {
        fn on_permission_change(&self, event: OAuthPermissionChangeEvent) {
            self.events.lock().unwrap().push(event);
        }
    }

    let target_authority = "did:plc:z72i7hdynmk6r22z27h6tvur";
    let other_authority = "did:plc:ewvi7nxzyoun6zhxrhs64oiz";

    let make_space_doc = |cid: &str, authority: &str, skey: &str| {
        OAuthLexiconDocument::from_json(
            "app.example.spacePerm",
            Some(cid.to_owned()),
            Some("did:plc:lexauthority1234567890".to_owned()),
            serde_json::to_vec(&serde_json::json!({
                "lexicon": 1,
                "id": "app.example.spacePerm",
                "defs": {
                    "main": {
                        "type": "permission-set",
                        "title": "Space Room Access",
                        "permissions": [{
                            "type": "permission",
                            "resource": "space",
                            "spaceType": "app.example.room",
                            "authority": authority,
                            "skey": skey,
                            "action": ["read"]
                        }]
                    }
                }
            }))
            .unwrap(),
        )
        .unwrap()
    };

    for policy in [
        IncludeRefreshGrowthPolicy::RequireReconsent,
        IncludeRefreshGrowthPolicy::Pinned,
    ] {
        let upstream = Arc::new(MutableUpstream::new(HashMap::from([(
            "app.example.spacePerm".into(),
            OAuthLexiconResolution::Resolved(Box::new(make_space_doc(
                "bafy-space-v1",
                "*",
                "room1",
            ))),
        )])));
        let scope_resolver: Arc<dyn OAuthLexiconScopeResolution> =
            Arc::new(PetrelOAuthScopeResolver::new(upstream.clone()));
        let observer = Arc::new(RecordingObserver {
            events: std::sync::Mutex::new(Vec::new()),
        });

        let clock = Arc::new(TestClock::new(1_700_000_000));
        let random = Arc::new(common::TestRandom::new());
        let store = Arc::new(InMemoryOAuthStore::new());
        let clients = Arc::new(petrel_server::clients::StaticOAuthClientResolver::new());
        let client_id = "https://space-sv07.example.com/client.json";
        let redirect = "https://space-sv07.example.com/cb";
        clients
            .register(OAuthResolvedClientMetadata {
                kind: OAuthClientKind::Discoverable,
                metadata: OAuthClientMetadata {
                    client_id: client_id.to_owned(),
                    client_name: Some("Space SV07 App".to_owned()),
                    client_uri: None,
                    logo_uri: None,
                    tos_uri: None,
                    policy_uri: None,
                    application_type: OAuthApplicationType::Web,
                    grant_types: vec!["authorization_code".into(), "refresh_token".into()],
                    response_types: vec!["code".into()],
                    redirect_uris: vec![redirect.into()],
                    scope: Some("atproto include:app.example.spacePerm".into()),
                    token_endpoint_auth_method: OAuthTokenEndpointAuthMethod::None,
                    token_endpoint_auth_signing_alg: None,
                    dpop_bound_access_tokens: true,
                    jwks_uri: None,
                    jwks: None,
                },
                key_set: None,
            })
            .await;

        let mut cfg =
            OAuthAuthorizationServerConfiguration::new(common::TEST_ISSUER, vec![9_u8; 32])
                .unwrap();
        cfg.access_token_format = OAuthAccessTokenFormat::Jwt;
        cfg.include_refresh_growth_policy = policy;
        let server = OAuthAuthorizationServer::with_dependencies(
            cfg,
            OAuthServerStores::from_unified(store.clone()),
            Arc::new(common::TestAccounts::with_alice_and_bob()),
            clients.clone(),
            Some(scope_resolver),
            Arc::new(DefaultOAuthHtmlRenderer),
            clock.clone(),
            random.clone(),
        )
        .unwrap()
        .with_permission_change_observer(observer.clone());

        let harness = TestServer {
            issuer: common::TEST_ISSUER.to_owned(),
            clock: clock.clone(),
            random,
            store: store.clone(),
            clients,
            lexicons: Arc::new(petrel_server::lexicon::StaticOAuthLexiconResolver::new()),
            confidential_key: petrel_server::jose::OAuthSigningKey::generate(
                petrel_server::jose::OAuthJwsAlgorithm::Es256,
                Some("unused".into()),
            )
            .unwrap(),
            server,
        };

        let mut client = TestClient::web(&harness);
        client.client_id = client_id.to_owned();
        client.redirect_uri = redirect.to_owned();
        let tok1 = client
            .sign_in(
                common::ALICE_HANDLE,
                "alice-password",
                "atproto include:app.example.spacePerm",
            )
            .await;

        // Upstream narrows `authority` (* -> target_authority) while widening `skey` (room1 -> *).
        upstream.docs.lock().await.insert(
            "app.example.spacePerm".into(),
            OAuthLexiconResolution::Resolved(Box::new(make_space_doc(
                "bafy-space-v2",
                target_authority,
                "*",
            ))),
        );
        clock.advance(10);
        let refresh = client
            .send_post(
                "/oauth/token",
                &[
                    ("grant_type", "refresh_token"),
                    ("refresh_token", &tok1.refresh_token),
                ],
            )
            .await;
        assert_eq!(refresh.status, 200, "refresh failed: {}", refresh.text());
        let tok2: common::TokenResponse = serde_json::from_slice(&refresh.body).unwrap();

        let digest = OAuthKeyedDigest::new(vec![9_u8; 32]).unwrap();
        let shared_verifier = harness
            .server
            .resource_verifier()
            .with_require_dpop_nonce(false);
        let stateless_verifier = OAuthResourceServerVerifier::new(
            OAuthResourceVerificationMode::Stateless {
                issuer: common::TEST_ISSUER.to_owned(),
                expected_audience: common::TEST_ISSUER.to_owned(),
                jwks: harness.server.jwks().unwrap(),
            },
            petrel_server::dpop::OAuthDpopNonceService::new([9_u8; 32], 180, 2).unwrap(),
            digest.clone(),
            store.clone(),
            clock.clone(),
        )
        .with_require_dpop_nonce(false);

        let rpc_url = "https://space.example.com/xrpc/com.atproto.space.getRecord";
        let ath2 = OAuthDpopProofValidator::access_token_hash(&tok2.access_token);
        for (label, verifier, jti) in [
            ("shared", &shared_verifier, "sv07-space-s"),
            ("stateless", &stateless_verifier, "sv07-space-j"),
        ] {
            let proof = make_dpop_proof(
                &client.dpop_key,
                "GET",
                rpc_url,
                None,
                Some(&ath2),
                clock.now_secs(),
                jti,
            );
            let grant = verifier
                .authenticate(
                    "GET",
                    rpc_url,
                    &OAuthHttpHeaders::new([
                        (
                            "Authorization",
                            format!("DPoP {}", tok2.access_token).as_str(),
                        ),
                        ("DPoP", proof.as_str()),
                    ]),
                )
                .await
                .unwrap_or_else(|e| panic!("{policy:?}/{label} auth failed: {e}"));

            // Exact intersection `(target_authority, room1)` MUST remain granted!
            assert!(
                grant
                    .expanded_scopes
                    .require_space(
                        SpaceTarget::new("app.example.room", target_authority, "room1"),
                        SpaceOperation::Read,
                    )
                    .is_ok(),
                "{policy:?}/{label}: overlapping wildcard intersection must be preserved"
            );
            // Narrowed-out `other_authority/room1` MUST be revoked immediately.
            assert!(
                grant
                    .expanded_scopes
                    .require_space(
                        SpaceTarget::new("app.example.room", other_authority, "room1"),
                        SpaceOperation::Read,
                    )
                    .is_err(),
                "{policy:?}/{label}: narrowed-out authority must be revoked"
            );
            // Widened `target_authority/room2` MUST NOT be auto-granted under Pinned/RequireReconsent.
            assert!(
                grant
                    .expanded_scopes
                    .require_space(
                        SpaceTarget::new("app.example.room", target_authority, "room2"),
                        SpaceOperation::Read,
                    )
                    .is_err(),
                "{policy:?}/{label}: widened skey must not be auto-granted"
            );
        }

        // Audit metadata on the session also retains the exact intersected Space scope.
        let at2_digest = digest.digest_str(
            &tok2.access_token,
            petrel_server::support::DigestPurpose::AccessToken,
        );
        let sess2 = store
            .lookup_by_access_token_digest(&at2_digest)
            .await
            .unwrap()
            .expect("refreshed session");
        assert!(
            sess2.permission_sets[0].expanded_scopes.iter().any(|s| {
                s == &format!(
                    "space:app.example.room?authority={target_authority}&skey=room1&action=read"
                )
            }),
            "{policy:?}: pinned permission set should record intersected scope, got {:?}",
            sess2.permission_sets[0].expanded_scopes
        );
        assert_eq!(observer.events.lock().unwrap().len(), 1);

        // Second refresh with unchanged upstream must be idempotent (no spurious event).
        clock.advance(15);
        let refresh2 = client
            .send_post(
                "/oauth/token",
                &[
                    ("grant_type", "refresh_token"),
                    ("refresh_token", &tok2.refresh_token),
                ],
            )
            .await;
        assert_eq!(refresh2.status, 200);
        assert_eq!(
            observer.events.lock().unwrap().len(),
            1,
            "{policy:?}: second unchanged refresh must not emit spurious event"
        );
    }
}

/// SV-07 regression: when an `include:` permission set mutates (or goes offline) between initial
/// consent page display and a rejected-credentials retry on `POST /oauth/authorize`, the retry
/// consent page MUST render the original consent-time scope descriptions stored alongside the
/// flow's permission snapshot (without calling the live resolver), so the retry page always
/// matches the exact permissions granted when the user subsequently submits valid credentials.
#[tokio::test]
#[allow(clippy::too_many_lines)]
async fn sv07_rejected_authorize_credentials_retry_renders_stored_consent_snapshot() {
    use petrel_server::http::OAuthForm;
    use petrel_server::oauth::interface::DefaultOAuthHtmlRenderer;
    use petrel_server::oauth::{OAuthAuthorizationServer, OAuthAuthorizationServerConfiguration};
    use petrel_server::store::{OAuthServerStores, OAuthTokenStore as _};
    use petrel_server::support::OAuthKeyedDigest;

    let make_doc = |cid: &str, title: &str, detail: &str, actions: &[&str]| {
        OAuthLexiconDocument::from_json(
            "app.example.perm",
            Some(cid.to_owned()),
            Some("did:plc:lexauthority1234567890".to_owned()),
            serde_json::to_vec(&serde_json::json!({
                "lexicon": 1,
                "id": "app.example.perm",
                "defs": {
                    "main": {
                        "type": "permission-set",
                        "title": title,
                        "detail": detail,
                        "permissions": [{
                            "type": "permission",
                            "resource": "repo",
                            "collection": ["app.example.post"],
                            "action": actions
                        }]
                    }
                }
            }))
            .unwrap(),
        )
        .unwrap()
    };

    let upstream = Arc::new(MutableUpstream::new(HashMap::from([(
        "app.example.perm".into(),
        OAuthLexiconResolution::Resolved(Box::new(make_doc(
            "bafy-retry-v1",
            "Create and Edit Posts (v1)",
            "Allows creating and updating posts",
            &["create", "update"],
        ))),
    )])));
    let scope_resolver: Arc<dyn OAuthLexiconScopeResolution> =
        Arc::new(PetrelOAuthScopeResolver::new(upstream.clone()));

    let clock = Arc::new(TestClock::new(1_700_000_000));
    let random = Arc::new(common::TestRandom::new());
    let store = Arc::new(InMemoryOAuthStore::new());
    let clients = Arc::new(petrel_server::clients::StaticOAuthClientResolver::new());
    let client_id = "https://retry-sv07.example.com/client.json";
    let redirect = "https://retry-sv07.example.com/cb";
    clients
        .register(OAuthResolvedClientMetadata {
            kind: OAuthClientKind::Discoverable,
            metadata: OAuthClientMetadata {
                client_id: client_id.to_owned(),
                client_name: Some("Retry SV07 App".to_owned()),
                client_uri: None,
                logo_uri: None,
                tos_uri: None,
                policy_uri: None,
                application_type: OAuthApplicationType::Web,
                grant_types: vec!["authorization_code".into(), "refresh_token".into()],
                response_types: vec!["code".into()],
                redirect_uris: vec![redirect.into()],
                scope: Some("atproto include:app.example.perm".into()),
                token_endpoint_auth_method: OAuthTokenEndpointAuthMethod::None,
                token_endpoint_auth_signing_alg: None,
                dpop_bound_access_tokens: true,
                jwks_uri: None,
                jwks: None,
            },
            key_set: None,
        })
        .await;

    let mut cfg =
        OAuthAuthorizationServerConfiguration::new(common::TEST_ISSUER, vec![9_u8; 32]).unwrap();
    cfg.access_token_format = OAuthAccessTokenFormat::Jwt;
    let server = OAuthAuthorizationServer::with_dependencies(
        cfg,
        OAuthServerStores::from_unified(store.clone()),
        Arc::new(common::TestAccounts::with_alice_and_bob()),
        clients.clone(),
        Some(scope_resolver),
        Arc::new(DefaultOAuthHtmlRenderer),
        clock.clone(),
        random.clone(),
    )
    .unwrap();

    let harness = TestServer {
        issuer: common::TEST_ISSUER.to_owned(),
        clock: clock.clone(),
        random,
        store: store.clone(),
        clients,
        lexicons: Arc::new(petrel_server::lexicon::StaticOAuthLexiconResolver::new()),
        confidential_key: petrel_server::jose::OAuthSigningKey::generate(
            petrel_server::jose::OAuthJwsAlgorithm::Es256,
            Some("unused".into()),
        )
        .unwrap(),
        server,
    };

    let mut client = TestClient::web(&harness);
    client.client_id = client_id.to_owned();
    client.redirect_uri = redirect.to_owned();
    let request_uri = client
        .push_request("atproto include:app.example.perm")
        .await;
    let query = format!(
        "client_id={}&request_uri={}",
        OAuthForm::encode_component(&client.client_id),
        OAuthForm::encode_component(&request_uri)
    );
    let page = harness.get("/oauth/authorize", Some(&query)).await;
    assert_eq!(page.status, 200);
    let initial_html = page.text();
    assert!(initial_html.contains("Create and Edit Posts (v1)"));
    assert!(initial_html.contains("Allows creating and updating posts"));

    let cookie = page
        .headers
        .get("Set-Cookie")
        .and_then(|c| c.split(';').next())
        .expect("csrf cookie")
        .to_owned();
    let flow_id = common::extract_hidden_input(&initial_html, "flow_id");
    let csrf_token = common::extract_hidden_input(&initial_html, "csrf_token");

    // Upstream permission set SHRINKS and changes its display text after consent page render.
    upstream.docs.lock().await.insert(
        "app.example.perm".into(),
        OAuthLexiconResolution::Resolved(Box::new(make_doc(
            "bafy-retry-v2",
            "Create Posts Only (v2)",
            "Only creates posts",
            &["create"],
        ))),
    );
    let calls_before_retry = upstream.calls.load(Ordering::SeqCst);

    // First retry: wrong password -> 401 page must still display the v1 consent snapshot!
    let wrong_pw = harness
        .post_form(
            "/oauth/authorize",
            &[
                ("flow_id", &flow_id),
                ("csrf_token", &csrf_token),
                ("identifier", common::ALICE_HANDLE),
                ("password", "wrong-password"),
                ("decision", "approve"),
            ],
            &[("Cookie", &cookie)],
        )
        .await;
    assert_eq!(wrong_pw.status, 401);
    let retry_html = wrong_pw.text();
    assert!(retry_html.contains("invalid account credentials"));
    assert!(
        retry_html.contains("Create and Edit Posts (v1)"),
        "retry page must preserve stored v1 consent title: {retry_html}"
    );
    assert!(
        retry_html.contains("Allows creating and updating posts"),
        "retry page must preserve stored v1 consent detail: {retry_html}"
    );
    assert!(
        !retry_html.contains("Create Posts Only (v2)"),
        "retry page must NOT render mutated live v2 title: {retry_html}"
    );
    assert_eq!(
        upstream.calls.load(Ordering::SeqCst),
        calls_before_retry,
        "rejected-credential retry must NOT call live scope resolver"
    );

    // Second retry while upstream is completely unavailable: still renders stored v1 snapshot.
    upstream.failing.store(true, Ordering::SeqCst);
    let wrong_pw_2 = harness
        .post_form(
            "/oauth/authorize",
            &[
                ("flow_id", &flow_id),
                ("csrf_token", &csrf_token),
                ("identifier", common::ALICE_HANDLE),
                ("password", "still-wrong"),
                ("decision", "approve"),
            ],
            &[("Cookie", &cookie)],
        )
        .await;
    assert_eq!(wrong_pw_2.status, 401);
    let retry_html_2 = wrong_pw_2.text();
    assert!(retry_html_2.contains("Create and Edit Posts (v1)"));
    assert!(retry_html_2.contains("Allows creating and updating posts"));

    // Subsequent valid submission grants the exact v1 snapshot displayed on the retry page.
    let retry_flow_id = common::extract_hidden_input(&retry_html_2, "flow_id");
    let retry_csrf = common::extract_hidden_input(&retry_html_2, "csrf_token");
    let approved = harness
        .post_form(
            "/oauth/authorize",
            &[
                ("flow_id", &retry_flow_id),
                ("csrf_token", &retry_csrf),
                ("identifier", common::ALICE_HANDLE),
                ("password", "alice-password"),
                ("decision", "approve"),
            ],
            &[("Cookie", &cookie)],
        )
        .await;
    assert_eq!(
        approved.status,
        303,
        "retry approval failed: {}",
        approved.text()
    );
    let loc = approved.headers.get("Location").expect("Location");
    let code = Url::parse(loc)
        .unwrap()
        .query_pairs()
        .find(|(k, _)| k == "code")
        .map(|(_, v)| v.into_owned())
        .expect("code");

    let verifier_str = client.verifier.clone();
    let tok_resp = client
        .send_post(
            "/oauth/token",
            &[
                ("grant_type", "authorization_code"),
                ("code", &code),
                ("code_verifier", &verifier_str),
                ("redirect_uri", redirect),
            ],
        )
        .await;
    assert_eq!(
        tok_resp.status,
        200,
        "token exchange failed: {}",
        tok_resp.text()
    );
    let tok: common::TokenResponse = serde_json::from_slice(&tok_resp.body).unwrap();

    // Verify stored session CID and enforced permissions match the v1 snapshot rendered on retry.
    let digest = OAuthKeyedDigest::new(vec![9_u8; 32]).unwrap();
    let at_digest = digest.digest_str(
        &tok.access_token,
        petrel_server::support::DigestPurpose::AccessToken,
    );
    let sess = store
        .lookup_by_access_token_digest(&at_digest)
        .await
        .unwrap()
        .expect("session stored");
    assert_eq!(sess.permission_sets.len(), 1);
    assert_eq!(
        sess.permission_sets[0].cid.as_deref(),
        Some("bafy-retry-v1")
    );

    let verifier = harness
        .server
        .resource_verifier()
        .with_require_dpop_nonce(false);
    let rpc_url = "https://api.example.com/xrpc/app.example.post";
    let ath = OAuthDpopProofValidator::access_token_hash(&tok.access_token);
    let proof = make_dpop_proof(
        &client.dpop_key,
        "GET",
        rpc_url,
        None,
        Some(&ath),
        clock.now_secs(),
        "sv07-retry-check",
    );
    let grant = verifier
        .authenticate(
            "GET",
            rpc_url,
            &OAuthHttpHeaders::new([
                (
                    "Authorization",
                    format!("DPoP {}", tok.access_token).as_str(),
                ),
                ("DPoP", proof.as_str()),
            ]),
        )
        .await
        .expect("resource auth");
    assert!(grant.require_repo("app.example.post", "create").is_ok());
    assert!(grant.require_repo("app.example.post", "update").is_ok());
}

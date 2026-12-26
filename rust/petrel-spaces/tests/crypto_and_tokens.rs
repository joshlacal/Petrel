#![cfg(test)]

#[cfg(target_arch = "wasm32")]
wasm_bindgen_test::wasm_bindgen_test_configure!(run_in_browser);

use std::collections::BTreeMap;
use std::future::Future;
use std::pin::Pin;
use std::sync::Arc;
use std::sync::atomic::{AtomicUsize, Ordering};
use std::task::{Context, Poll, Waker};

use http::HeaderMap;
use petrel_core::{AtUri, Bytes, Cid, Did, Nsid, RecordKey, SpaceRef, Tid, Value, syntax::Grammar};
use petrel_crypto::{ATProtoJWTVerificationKey, PublicKey, rt::BoxFuture};
use petrel_spaces::{
    LtHash, MacProfile, SigningKeyPair, SigningKeyResolver, SpaceError, StaticDidResolver,
    decapsulate_p256, decode_p256_did_key, encapsulate_p256, encode_p256_did_key,
    format_accept_signature, generate_p256_keypair, mint_client_attestation_token,
    mint_credential_token, mint_delegation_token, parse_accept_signature, parse_space_ref,
    read_star_metadata, read_star_repo, read_star_repo_authenticated, sign_commit_mac,
    sign_credential_request, sign_credential_request_minimal, sign_record_mac,
    validate_client_id_url, verify_client_attestation_token, verify_commit_mac,
    verify_credential_request, verify_credential_token, verify_delegation_token,
    verify_json_value_for_dag_cbor, verify_record_cid, verify_record_mac, write_star_repo,
};
use serde_json::json;

fn block_on<F: Future>(fut: F) -> F::Output {
    let waker = Waker::noop().clone();
    let mut cx = Context::from_waker(&waker);
    let mut pinned = Box::pin(fut);
    match Pin::as_mut(&mut pinned).poll(&mut cx) {
        Poll::Ready(val) => val,
        Poll::Pending => panic!("unexpected Pending in synchronous mock test future"),
    }
}

struct RotatingResolver {
    old_key: ATProtoJWTVerificationKey,
    new_key: ATProtoJWTVerificationKey,
    refresh_calls: Arc<AtomicUsize>,
}

impl SigningKeyResolver for RotatingResolver {
    fn resolve_signing_key<'a>(
        &'a self,
        _did: &'a Did,
        _kid: &'a str,
        force_refresh: bool,
    ) -> BoxFuture<'a, petrel_spaces::Result<ATProtoJWTVerificationKey>> {
        Box::pin(async move {
            if force_refresh {
                self.refresh_calls.fetch_add(1, Ordering::SeqCst);
                Ok(self.new_key.clone())
            } else {
                Ok(self.old_key.clone())
            }
        })
    }
}

fn sample_space() -> SpaceRef {
    parse_space_ref("at:space/did:web:ds.catbird.blue/blue.catbird.mlsChat/3l2aaaaaaaaaa").unwrap()
}

fn sample_record_value(text: &str) -> Value {
    let mut map = BTreeMap::new();
    map.insert(
        "$type".to_owned(),
        Value::String("app.bsky.feed.post".to_owned()),
    );
    map.insert("text".to_owned(), Value::String(text.to_owned()));
    Value::Object(map.into())
}

#[cfg_attr(target_arch = "wasm32", wasm_bindgen_test::wasm_bindgen_test)]
#[test]
fn space_ref_ports_and_legacy_rejection() {
    let r =
        parse_space_ref("at:space/did:plc:ewvi7nxzyoun6zhxrhs64oiz/app.bsky.group/self").unwrap();
    assert_eq!(r.space_did().as_str(), "did:plc:ewvi7nxzyoun6zhxrhs64oiz");
    assert_eq!(r.space_type().as_str(), "app.bsky.group");
    assert_eq!(r.skey().as_str(), "self");

    let author = Did::parse("did:plc:z72i7hdynmk6r22z27h6tvur").unwrap();
    let col = Nsid::parse("app.bsky.feed.post").unwrap();
    let rkey = RecordKey::parse("3l2aaaaaaaaab").unwrap();
    let rec_uri = r.record_uri(&author, &col, &rkey).unwrap();
    assert_eq!(
        rec_uri.as_str(),
        "at:space/did:plc:ewvi7nxzyoun6zhxrhs64oiz/app.bsky.group/self/did:plc:z72i7hdynmk6r22z27h6tvur/app.bsky.feed.post/3l2aaaaaaaaab"
    );

    // Reject legacy at://.../space/...
    assert!(matches!(
        parse_space_ref("at://did:plc:ewvi7nxzyoun6zhxrhs64oiz/space/app.bsky.group/self"),
        Err(SpaceError::LegacySpaceUriRejected(_))
    ));
    // Reject missing segments or 6-part record URI passed where 3-part SpaceRef is expected
    assert!(parse_space_ref(rec_uri.as_str()).is_err());
    assert!(parse_space_ref("at:space/did:plc:alice/app.bsky.group").is_err());
    assert!(parse_space_ref("at:space/alice.bsky.social/app.bsky.group/self").is_err());
}

#[cfg_attr(target_arch = "wasm32", wasm_bindgen_test::wasm_bindgen_test)]
#[test]
fn kem_roundtrip_and_mac_header_strict_duplicates() {
    let (sk, pk_did) = generate_p256_keypair().unwrap();
    let compressed = decode_p256_did_key(&pk_did).unwrap();
    assert_eq!(compressed.len(), 33);
    assert_eq!(encode_p256_did_key(&compressed).unwrap(), pk_did);

    let encap = encapsulate_p256(&pk_did).unwrap();
    let decap = decapsulate_p256(&sk, &encap.key_share).unwrap();
    assert_eq!(*encap.shared_secret, *decap);

    let accept = format_accept_signature(MacProfile::Commit, &encap.key_share).unwrap();
    let parsed = parse_accept_signature(&accept).unwrap();
    assert_eq!(parsed.profile, MacProfile::Commit);
    assert_eq!(parsed.keyid, encap.key_share);

    // MAC headers reject legacy at://.../space/... URIs and duplicate dictionary/param keys
    let space = sample_space();
    let repo = Did::parse("did:plc:ewvi7nxzyoun6zhxrhs64oiz").unwrap();
    let rev = Tid::parse("3l2aaaaaaaaac").unwrap();
    let data = [7u8; 32];
    let headers = sign_commit_mac(&decap, &space, &repo, &rev, &data, &encap.key_share).unwrap();
    let verified = verify_commit_mac(
        &decap,
        &headers.covered_signature,
        &headers.signature_input,
        &headers.signature,
    )
    .unwrap();
    assert_eq!(verified.data, data);

    // Duplicate dictionary key in Covered-Signature must fail
    let dup_cov = format!("{}, ver=1", headers.covered_signature);
    assert!(
        verify_commit_mac(
            &decap,
            &dup_cov,
            &headers.signature_input,
            &headers.signature
        )
        .is_err()
    );

    // Record MAC rejects non-6-part or legacy record URIs
    let rec_uri = AtUri::parse_with_grammar(
        "at:space/did:web:ds.catbird.blue/blue.catbird.mlsChat/3l2aaaaaaaaaa/did:plc:ewvi7nxzyoun6zhxrhs64oiz/app.bsky.feed.post/3l2aaaaaaaaab",
        Grammar::RestrictedOrSpace,
    )
    .unwrap();
    let cid = Cid::for_dag_cbor(b"\xa0");
    let rec_mac = sign_record_mac(&decap, &rec_uri, &cid, &encap.key_share).unwrap();
    assert!(
        verify_record_mac(
            &decap,
            &rec_mac.covered_signature,
            &rec_mac.signature_input,
            &rec_mac.signature,
        )
        .is_ok()
    );
    // Verify AtUri::parse rejects legacy at://.../space/... AND verify_record_mac rejects it in Covered-Signature
    let legacy_str = "at://did:web:ds.catbird.blue/space/blue.catbird.mlsChat/3l2aaaaaaaaaa/did:plc:ewvi7nxzyoun6zhxrhs64oiz/app.bsky.feed.post/3l2aaaaaaaaab";
    assert!(AtUri::parse(legacy_str).is_err());
    let legacy_cov = format!("uri=\"{legacy_str}\", cid=\"{cid}\"");
    let base_for_legacy = format!(
        "\"atproto-space-record\";sf: {legacy_cov}\n\"@signature-params\": (\"atproto-space-record\";sf);keyid=\"{}\";tag=\"atproto-space-record\"",
        encap.key_share
    );
    let mac_bytes =
        petrel_crypto::SpaceMAC::authentication_code(base_for_legacy.as_bytes(), decap.as_slice())
            .unwrap();
    let b64 = {
        use base64::Engine as _;
        base64::engine::general_purpose::STANDARD.encode(mac_bytes)
    };
    let err = verify_record_mac(
        &decap,
        &legacy_cov,
        &rec_mac.signature_input,
        &format!("mac=:{b64}:"),
    )
    .unwrap_err();
    assert!(matches!(err, SpaceError::LegacySpaceUriRejected(_)));
}

#[cfg_attr(target_arch = "wasm32", wasm_bindgen_test::wasm_bindgen_test)]
#[allow(clippy::too_many_lines)]
#[test]
fn tokens_mint_verify_lifetime_rotation_and_client_attestation() {
    let space = sample_space();
    let user = Did::parse("did:plc:ewvi7nxzyoun6zhxrhs64oiz").unwrap();
    let host = Did::parse("did:web:ds.catbird.blue").unwrap();
    let client_id = "https://client.catbird.blue/client-metadata.json";

    let user_k256 = SigningKeyPair::generate_k256().unwrap();
    let host_p256 = SigningKeyPair::generate_p256().unwrap();
    let client_p256 = SigningKeyPair::generate_p256().unwrap();
    let proof_p256 = SigningKeyPair::generate_p256().unwrap();
    let proof_kid = proof_p256.did_key().unwrap();

    let mut resolver = StaticDidResolver::new();
    resolver.insert_keypair(&user, &user_k256, None);
    resolver.insert_keypair(&host, &host_p256, None);

    let mut jwks_resolver = petrel_spaces::StaticClientJwksResolver::new();
    jwks_resolver
        .insert_keypair(client_id, "key-1", &client_p256)
        .unwrap();

    let now = 1_800_000_000i64;
    let delegation =
        mint_delegation_token(&user_k256, &user, &host, &space, now, now + 60, None, None).unwrap();
    let del_claims = block_on(verify_delegation_token(
        &delegation,
        host.as_str(),
        now + 5,
        &resolver,
    ))
    .unwrap();
    assert_eq!(del_claims.iss, user.as_str());

    // Overlong delegation lifetime (>60s) rejected at mint and verify
    assert!(matches!(
        mint_delegation_token(&user_k256, &user, &host, &space, now, now + 61, None, None),
        Err(SpaceError::TokenLifetimeTooLong { .. })
    ));

    // Wrong audience rejected
    let other_aud = "did:plc:otherhost111111111111111";
    assert!(matches!(
        block_on(verify_delegation_token(
            &delegation,
            other_aud,
            now + 5,
            &resolver
        )),
        Err(SpaceError::InvalidAudience { .. })
    ));

    // Credential mint + RFC 9421 request sign/verify (both full & minimal)
    let cred = mint_credential_token(
        &host_p256,
        &host,
        &space,
        &proof_kid,
        now,
        now + 900,
        Some("jti-1"),
        None,
    )
    .unwrap();
    let cred_claims = block_on(verify_credential_token(&cred, now + 10, &resolver)).unwrap();
    assert_eq!(cred_claims.cnf.kid, proof_kid);

    let req_headers = sign_credential_request(
        &cred,
        &proof_p256,
        "did:plc:targetpds",
        now + 10,
        Some("n-1"),
    )
    .unwrap();
    let mut hmap = HeaderMap::new();
    req_headers.apply_to_header_map(&mut hmap).unwrap();
    let verified = block_on(verify_credential_request(
        &hmap,
        "did:plc:targetpds",
        now + 15,
        &resolver,
    ))
    .unwrap();
    assert_eq!(verified.nonce.as_deref(), Some("n-1"));

    let min_headers =
        sign_credential_request_minimal(&cred, &proof_p256, "did:plc:targetpds").unwrap();
    let mut min_map = HeaderMap::new();
    min_headers.apply_to_header_map(&mut min_map).unwrap();
    assert!(
        block_on(verify_credential_request(
            &min_map,
            "did:plc:targetpds",
            now + 20,
            &resolver,
        ))
        .is_ok()
    );

    // Client attestation mint + verify (Proposal 0016 / TS / Go OAuth client_id + JWKS shape)
    let att =
        mint_client_attestation_token(&client_p256, client_id, &host, "key-1", now, None, None)
            .unwrap();
    let att_claims = block_on(verify_client_attestation_token(
        &att,
        &petrel_spaces::space_host_audience(&host),
        now + 10,
        &jwks_resolver,
    ))
    .unwrap();
    assert_eq!(att_claims.iss, client_id);
    assert_eq!(att_claims.sub, client_id);
    assert_eq!(att_claims.aud, format!("{host}#atproto_pds"));
    assert_eq!(att_claims.exp - att_claims.iat, 60);
}

#[cfg_attr(target_arch = "wasm32", wasm_bindgen_test::wasm_bindgen_test)]
#[test]
fn tokens_key_rotation_triggers_single_refresh() {
    let space = sample_space();
    let user = Did::parse("did:plc:ewvi7nxzyoun6zhxrhs64oiz").unwrap();
    let host = Did::parse("did:web:ds.catbird.blue").unwrap();
    let user_k256 = SigningKeyPair::generate_k256().unwrap();
    let now = 1_800_000_000i64;
    let rotated_key = SigningKeyPair::generate_p256().unwrap();
    let del_rotated = mint_delegation_token(
        &rotated_key,
        &user,
        &host,
        &space,
        now,
        now + 30,
        None,
        None,
    )
    .unwrap();
    let refresh_calls = Arc::new(AtomicUsize::new(0));
    let rot_resolver = RotatingResolver {
        old_key: ATProtoJWTVerificationKey::from_public_key(&user_k256.public_key()),
        new_key: ATProtoJWTVerificationKey::from_public_key(&rotated_key.public_key()),
        refresh_calls: refresh_calls.clone(),
    };
    assert!(
        block_on(verify_delegation_token(
            &del_rotated,
            host.as_str(),
            now + 5,
            &rot_resolver,
        ))
        .is_ok()
    );
    assert_eq!(refresh_calls.load(Ordering::SeqCst), 1);
}

#[cfg_attr(target_arch = "wasm32", wasm_bindgen_test::wasm_bindgen_test)]
#[test]
fn star_archive_errors_limits_and_json_safe_integer_checks() {
    let space = sample_space();
    let repo = Did::parse("did:plc:ewvi7nxzyoun6zhxrhs64oiz").unwrap();
    let rev = Tid::parse("3l2aaaaaaaaac").unwrap();
    let val = sample_record_value("hello");

    let archive = write_star_repo(&space, &repo, &rev, &[("app.bsky.feed.post/1", &val)]).unwrap();
    let meta = read_star_metadata(&archive).unwrap();
    assert_eq!(meta.space, space);

    // Duplicate paths refused when writing & reading
    assert!(matches!(
        write_star_repo(
            &space,
            &repo,
            &rev,
            &[
                ("app.bsky.feed.post/1", &val),
                ("app.bsky.feed.post/1", &val)
            ]
        ),
        Err(SpaceError::InvalidArchive(_))
    ));

    // Size limit enforcement
    assert!(matches!(
        read_star_repo(&archive, archive.len() - 1),
        Err(SpaceError::ArchiveTooLarge { .. })
    ));

    // Trailing byte rejection
    let mut with_trailing = archive.clone();
    with_trailing.push(0x99);
    assert!(matches!(
        read_star_repo(&with_trailing, 1024 * 1024),
        Err(SpaceError::InvalidArchive(_))
    ));

    // Blob tag 0x02 rejection
    let mut with_blob = archive[..archive.len() - 1].to_vec();
    with_blob.push(0x02);
    with_blob.push(0x00);
    assert!(matches!(
        read_star_repo(&with_blob, 1024 * 1024),
        Err(SpaceError::BlobNotSupported(_))
    ));

    // Tampered commit data rejected by authenticated STAR reader
    let wrong_data = [0xabu8; 32];
    assert!(matches!(
        read_star_repo_authenticated(
            &archive,
            &space,
            Some(&repo),
            Some(&rev),
            Some(&wrong_data),
            1024 * 1024
        ),
        Err(SpaceError::DataHashMismatch { .. })
    ));
    assert!(
        read_star_repo_authenticated(
            &archive,
            &space,
            Some(&repo),
            Some(&rev),
            Some(&meta.data),
            1024 * 1024
        )
        .is_ok()
    );

    // Safe JSON integers and getRecord CID verification
    let safe = json!({
        "$type": "app.bsky.feed.post",
        "text": "safe",
        "n": 9_007_199_254_740_991_i64,
        "neg": -9_007_199_254_740_991_i64,
        "blob": { "$bytes": "AQID" }
    });
    let safe_val = verify_json_value_for_dag_cbor(&safe).unwrap();
    let expected_cid = safe_val.cid();
    assert!(verify_record_cid(&safe, &expected_cid).is_ok());

    let unsafe_pos = json!({ "n": 9_007_199_254_740_992_i64 });
    assert!(matches!(
        verify_json_value_for_dag_cbor(&unsafe_pos),
        Err(SpaceError::UnsafeInteger(_))
    ));
    let unsafe_float = json!({ "n": 1.5 });
    assert!(matches!(
        verify_json_value_for_dag_cbor(&unsafe_float),
        Err(SpaceError::UnsafeInteger(_))
    ));

    // Inventory LtHash commutative add/remove
    let mut lt = LtHash::new();
    lt.add_inventory_entry("atproto-space-writer-inventory-v1", "did:plc:alice", "rev1");
    let before = lt.hash();
    lt.add_inventory_entry("atproto-space-writer-inventory-v1", "did:plc:bob", "rev2");
    assert_ne!(lt.hash(), before);
    lt.remove_inventory_entry("atproto-space-writer-inventory-v1", "did:plc:bob", "rev2");
    assert_eq!(lt.hash(), before);

    // Silence unused Bytes / PublicKey import if optimized
    let _ = (Bytes::default(), PublicKey::from_did_key("did:key:invalid"));
}

#[cfg_attr(target_arch = "wasm32", wasm_bindgen_test::wasm_bindgen_test)]
#[test]
fn credential_rejects_issuer_not_matching_space_authority() {
    let victim_space =
        parse_space_ref("at:space/did:web:victim.example.com/blue.catbird.mlsChat/3l2aaaaaaaaaa")
            .unwrap();
    let victim_did = Did::parse("did:web:victim.example.com").unwrap();
    let attacker_did = Did::parse("did:plc:attacker1111111111111111").unwrap();

    let victim_p256 = SigningKeyPair::generate_p256().unwrap();
    let attacker_p256 = SigningKeyPair::generate_p256().unwrap();
    let proof_p256 = SigningKeyPair::generate_p256().unwrap();
    let proof_kid = proof_p256.did_key().unwrap();

    let mut resolver = StaticDidResolver::new();
    resolver.insert_keypair(&victim_did, &victim_p256, None);
    resolver.insert_keypair(&attacker_did, &attacker_p256, None);

    let now = 1_800_000_000i64;
    let forged = mint_credential_token(
        &attacker_p256,
        &attacker_did,
        &victim_space,
        &proof_kid,
        now,
        now + 900,
        Some("jti-attacker"),
        None,
    )
    .unwrap();

    assert!(matches!(
        petrel_spaces::inspect_credential_token_unverified(&forged),
        Err(SpaceError::Unauthorized(_))
    ));
    assert!(matches!(
        block_on(verify_credential_token(&forged, now + 10, &resolver)),
        Err(SpaceError::Unauthorized(_))
    ));

    let req_headers = sign_credential_request(
        &forged,
        &proof_p256,
        "did:plc:targetpds",
        now + 10,
        Some("n-forged"),
    )
    .unwrap();
    let mut hmap = HeaderMap::new();
    req_headers.apply_to_header_map(&mut hmap).unwrap();
    assert!(matches!(
        block_on(verify_credential_request(
            &hmap,
            "did:plc:targetpds",
            now + 15,
            &resolver
        )),
        Err(SpaceError::Unauthorized(_))
    ));
}

#[cfg_attr(target_arch = "wasm32", wasm_bindgen_test::wasm_bindgen_test)]
#[test]
fn replay_cache_fails_closed_when_live_capacity_exhausted() {
    use petrel_spaces::{InMemorySignatureReplayCache, check_presentation_replay};

    let cache = InMemorySignatureReplayCache::new(2);
    let iss = "did:web:host.example.com";

    block_on(check_presentation_replay(
        &cache,
        iss,
        Some("nonce-1"),
        Some(50),
        Some(100),
        100,
        120,
        60,
        60,
        50,
    ))
    .unwrap();
    block_on(check_presentation_replay(
        &cache,
        iss,
        Some("nonce-2"),
        Some(50),
        Some(100),
        100,
        120,
        60,
        60,
        50,
    ))
    .unwrap();

    // Live capacity (2) is full: inserting a 3rd fresh nonce must fail closed.
    let exhausted = block_on(check_presentation_replay(
        &cache,
        iss,
        Some("nonce-3"),
        Some(50),
        Some(100),
        100,
        120,
        60,
        60,
        50,
    ));
    // Global cap exhaustion is a retryable 429 (never a 500 Storage error), with a retry_after
    // hint derived from the earliest live expiry; still fail-closed (no eviction).
    match exhausted {
        Err(SpaceError::TooManyRequests { retry_after }) => {
            assert!(
                retry_after.is_some_and(|s| s >= 1),
                "retry_after={retry_after:?}"
            );
        }
        other => panic!("expected TooManyRequests on global cap, got {other:?}"),
    }
    assert_eq!(
        SpaceError::TooManyRequests { retry_after: None }.http_status(),
        429
    );

    // Previously accepted live nonces must NOT have been evicted.
    assert!(matches!(
        block_on(check_presentation_replay(
            &cache,
            iss,
            Some("nonce-1"),
            Some(60),
            Some(100),
            100,
            120,
            60,
            60,
            60,
        )),
        Err(SpaceError::SignatureReplay)
    ));
    assert!(matches!(
        block_on(check_presentation_replay(
            &cache,
            iss,
            Some("nonce-2"),
            Some(60),
            Some(100),
            100,
            120,
            60,
            60,
            60,
        )),
        Err(SpaceError::SignatureReplay)
    ));

    // Once entries expire (exp_window = min(50+120, 100+60, 100+60) = 160), pruning frees space.
    block_on(check_presentation_replay(
        &cache,
        iss,
        Some("nonce-4"),
        Some(161),
        Some(220),
        220,
        120,
        60,
        60,
        161,
    ))
    .unwrap();
}

#[cfg_attr(target_arch = "wasm32", wasm_bindgen_test::wasm_bindgen_test)]
#[test]
fn star_record_over_10000_nodes_roundtrips() {
    let space = sample_space();
    let repo = Did::parse("did:plc:ewvi7nxzyoun6zhxrhs64oiz").unwrap();
    let rev = Tid::parse("3l2aaaaaaaaac").unwrap();

    let items: Vec<Value> = (0_i64..12_000).map(Value::Integer).collect();
    let mut map = BTreeMap::new();
    map.insert(
        "$type".to_owned(),
        Value::String("blue.catbird.mlsChat.bulk".to_owned()),
    );
    map.insert("items".to_owned(), Value::Array(items));
    let val = Value::Object(map.into());

    let archive = write_star_repo(&space, &repo, &rev, &[("app.bsky.feed.post/1", &val)]).unwrap();
    let decoded = read_star_repo(&archive, 2 * 1024 * 1024).unwrap();
    assert_eq!(decoded.records.len(), 1);
    assert_eq!(decoded.records[0].value, val);
}

#[cfg_attr(target_arch = "wasm32", wasm_bindgen_test::wasm_bindgen_test)]
#[allow(clippy::too_many_lines)]
#[test]
fn credential_restricts_signing_kid_to_authority_atproto_key() {
    struct KidCountingResolver {
        authority_did: Did,
        atproto_key: ATProtoJWTVerificationKey,
        label_key: ATProtoJWTVerificationKey,
        calls: Arc<AtomicUsize>,
    }

    impl SigningKeyResolver for KidCountingResolver {
        fn resolve_signing_key<'a>(
            &'a self,
            did: &'a Did,
            kid: &'a str,
            _force_refresh: bool,
        ) -> BoxFuture<'a, petrel_spaces::Result<ATProtoJWTVerificationKey>> {
            Box::pin(async move {
                self.calls.fetch_add(1, Ordering::SeqCst);
                let full_atproto = format!("{}#atproto", self.authority_did);
                if did == &self.authority_did && (kid == "#atproto" || kid == full_atproto) {
                    return Ok(self.atproto_key.clone());
                }
                if kid == "#atproto_label" {
                    return Ok(self.label_key.clone());
                }
                Err(SpaceError::SigningKeyNotFound(kid.to_owned()))
            })
        }
    }

    let space = sample_space();
    let authority = Did::parse("did:web:ds.catbird.blue").unwrap();
    let atproto_kp = SigningKeyPair::generate_p256().unwrap();
    let label_kp = SigningKeyPair::generate_p256().unwrap();
    let proof_kp = SigningKeyPair::generate_p256().unwrap();
    let proof_kid = proof_kp.did_key().unwrap();

    let calls = Arc::new(AtomicUsize::new(0));
    let resolver = KidCountingResolver {
        authority_did: authority.clone(),
        atproto_key: ATProtoJWTVerificationKey::from_public_key(&atproto_kp.public_key()),
        label_key: ATProtoJWTVerificationKey::from_public_key(&label_kp.public_key()),
        calls: calls.clone(),
    };

    let now = 1_800_000_000_i64;
    let label_cred = mint_credential_token(
        &label_kp,
        &authority,
        &space,
        &proof_kid,
        now,
        now + 900,
        Some("jti-label-kid"),
        Some("#atproto_label"),
    )
    .unwrap();
    assert!(matches!(
        petrel_spaces::inspect_credential_token_unverified(&label_cred),
        Err(SpaceError::Unauthorized(_))
    ));
    assert!(matches!(
        block_on(verify_credential_token(&label_cred, now + 5, &resolver)),
        Err(SpaceError::Unauthorized(_))
    ));
    let kem_cred = mint_credential_token(
        &label_kp,
        &authority,
        &space,
        &proof_kid,
        now,
        now + 900,
        Some("jti-kem-kid"),
        Some("did:web:ds.catbird.blue#atproto_kem"),
    )
    .unwrap();
    assert!(matches!(
        block_on(verify_credential_token(&kem_cred, now + 5, &resolver)),
        Err(SpaceError::Unauthorized(_))
    ));
    // Resolver must not even be queried for disallowed kid values.
    assert_eq!(calls.load(Ordering::SeqCst), 0);

    // Missing kid in JWT header is also rejected before resolver lookup.
    let no_kid_hdr = petrel_crypto::JWTBase64URL::encode(
        br#"{"alg":"ES256","typ":"atproto-space-credential+jwt"}"#,
    );
    let parts: Vec<&str> = label_cred.split('.').collect();
    let sig_input = format!("{no_kid_hdr}.{}", parts[1]);
    let raw_sig = atproto_kp.sign(sig_input.as_bytes()).unwrap();
    let no_kid_jwt = format!(
        "{sig_input}.{}",
        petrel_crypto::JWTBase64URL::encode(&raw_sig)
    );
    assert!(matches!(
        block_on(verify_credential_token(&no_kid_jwt, now + 5, &resolver)),
        Err(SpaceError::MalformedHeader(_))
    ));
    assert_eq!(calls.load(Ordering::SeqCst), 0);

    // Both `#atproto` and `<authorityDID>#atproto` succeed.
    let short_cred = mint_credential_token(
        &atproto_kp,
        &authority,
        &space,
        &proof_kid,
        now,
        now + 900,
        Some("jti-short"),
        Some("#atproto"),
    )
    .unwrap();
    assert!(block_on(verify_credential_token(&short_cred, now + 5, &resolver)).is_ok());

    let full_kid = format!("{authority}#atproto");
    let full_cred = mint_credential_token(
        &atproto_kp,
        &authority,
        &space,
        &proof_kid,
        now,
        now + 900,
        Some("jti-full"),
        Some(&full_kid),
    )
    .unwrap();
    assert!(block_on(verify_credential_token(&full_cred, now + 5, &resolver)).is_ok());
    assert_eq!(calls.load(Ordering::SeqCst), 2);
}

#[cfg_attr(target_arch = "wasm32", wasm_bindgen_test::wasm_bindgen_test)]
#[allow(clippy::too_many_lines)]
#[test]
fn delegation_restricts_signing_kid_to_issuer_atproto_key_and_attestation_allows_jwks_kid() {
    use petrel_spaces::ClientJwksResolver;

    struct TokenKidCountingResolver {
        issuer_did: Did,
        client_id: String,
        atproto_key: ATProtoJWTVerificationKey,
        label_key: ATProtoJWTVerificationKey,
        client_jwks_key: ATProtoJWTVerificationKey,
        calls: Arc<AtomicUsize>,
    }

    impl SigningKeyResolver for TokenKidCountingResolver {
        fn resolve_signing_key<'a>(
            &'a self,
            did: &'a Did,
            kid: &'a str,
            _force_refresh: bool,
        ) -> BoxFuture<'a, petrel_spaces::Result<ATProtoJWTVerificationKey>> {
            Box::pin(async move {
                self.calls.fetch_add(1, Ordering::SeqCst);
                let full_atproto = format!("{}#atproto", self.issuer_did);
                if did == &self.issuer_did && (kid == "#atproto" || kid == full_atproto) {
                    return Ok(self.atproto_key.clone());
                }
                if did == &self.issuer_did && kid == "#atproto_label" {
                    return Ok(self.label_key.clone());
                }
                Err(SpaceError::SigningKeyNotFound(kid.to_owned()))
            })
        }
    }

    impl ClientJwksResolver for TokenKidCountingResolver {
        fn resolve_client_jwks_key<'a>(
            &'a self,
            client_id: &'a url::Url,
            kid: Option<&'a str>,
            _force_refresh: bool,
        ) -> BoxFuture<'a, petrel_spaces::Result<ATProtoJWTVerificationKey>> {
            Box::pin(async move {
                self.calls.fetch_add(1, Ordering::SeqCst);
                if client_id.as_str() == self.client_id && kid == Some("client-jwks-key-1") {
                    return Ok(self.client_jwks_key.clone());
                }
                Err(SpaceError::SigningKeyNotFound(
                    kid.unwrap_or("<none>").to_owned(),
                ))
            })
        }
    }

    let space = sample_space();
    let user = Did::parse("did:plc:ewvi7nxzyoun6zhxrhs64oiz").unwrap();
    let host = Did::parse("did:web:ds.catbird.blue").unwrap();
    let client_id = "https://client.catbird.blue/client-metadata.json";

    let atproto_kp = SigningKeyPair::generate_k256().unwrap();
    let label_kp = SigningKeyPair::generate_k256().unwrap();
    let client_kp = SigningKeyPair::generate_p256().unwrap();

    let calls = Arc::new(AtomicUsize::new(0));
    let resolver = TokenKidCountingResolver {
        issuer_did: user.clone(),
        client_id: client_id.to_owned(),
        atproto_key: ATProtoJWTVerificationKey::from_public_key(&atproto_kp.public_key()),
        label_key: ATProtoJWTVerificationKey::from_public_key(&label_kp.public_key()),
        client_jwks_key: ATProtoJWTVerificationKey::from_public_key(&client_kp.public_key()),
        calls: calls.clone(),
    };

    let now = 1_800_000_000_i64;
    let label_del = mint_delegation_token(
        &label_kp,
        &user,
        &host,
        &space,
        now,
        now + 60,
        Some("del-label"),
        Some("#atproto_label"),
    )
    .unwrap();
    assert!(matches!(
        petrel_spaces::inspect_delegation_token_unverified(&label_del),
        Err(SpaceError::Unauthorized(_))
    ));
    assert!(matches!(
        block_on(verify_delegation_token(
            &label_del,
            host.as_str(),
            now + 5,
            &resolver
        )),
        Err(SpaceError::Unauthorized(_))
    ));

    let full_kem_kid = format!("{user}#atproto_kem");
    let kem_del = mint_delegation_token(
        &label_kp,
        &user,
        &host,
        &space,
        now,
        now + 60,
        Some("del-kem"),
        Some(&full_kem_kid),
    )
    .unwrap();
    assert!(matches!(
        block_on(verify_delegation_token(
            &kem_del,
            host.as_str(),
            now + 5,
            &resolver
        )),
        Err(SpaceError::Unauthorized(_))
    ));
    assert_eq!(calls.load(Ordering::SeqCst), 0);

    // Missing kid in delegation header is also rejected before resolver lookup.
    let no_kid_hdr = petrel_crypto::JWTBase64URL::encode(
        br#"{"alg":"ES256K","typ":"atproto-space-delegation+jwt"}"#,
    );
    let parts: Vec<&str> = label_del.split('.').collect();
    let sig_input = format!("{no_kid_hdr}.{}", parts[1]);
    let raw_sig = atproto_kp.sign(sig_input.as_bytes()).unwrap();
    let no_kid_del = format!(
        "{sig_input}.{}",
        petrel_crypto::JWTBase64URL::encode(&raw_sig)
    );
    assert!(matches!(
        petrel_spaces::inspect_delegation_token_unverified(&no_kid_del),
        Err(SpaceError::MalformedHeader(_))
    ));
    assert!(matches!(
        block_on(verify_delegation_token(
            &no_kid_del,
            host.as_str(),
            now + 5,
            &resolver
        )),
        Err(SpaceError::MalformedHeader(_))
    ));
    assert_eq!(calls.load(Ordering::SeqCst), 0);

    // `#atproto` and `<issuerDID>#atproto` delegations succeed.
    let short_del = mint_delegation_token(
        &atproto_kp,
        &user,
        &host,
        &space,
        now,
        now + 60,
        Some("del-short"),
        Some("#atproto"),
    )
    .unwrap();
    assert!(
        block_on(verify_delegation_token(
            &short_del,
            host.as_str(),
            now + 5,
            &resolver
        ))
        .is_ok()
    );

    let full_atproto_kid = format!("{user}#atproto");
    let full_del = mint_delegation_token(
        &atproto_kp,
        &user,
        &host,
        &space,
        now,
        now + 60,
        Some("del-full"),
        Some(&full_atproto_kid),
    )
    .unwrap();
    assert!(
        block_on(verify_delegation_token(
            &full_del,
            host.as_str(),
            now + 5,
            &resolver
        ))
        .is_ok()
    );

    // Client attestation uses OAuth client JWKS kids while rejecting empty or DID-doc kids.
    let jwks_att = mint_client_attestation_token(
        &client_kp,
        client_id,
        &host,
        "client-jwks-key-1",
        now,
        Some(now + 120),
        Some("att-jwks"),
    )
    .unwrap();
    assert!(
        block_on(verify_client_attestation_token(
            &jwks_att,
            &petrel_spaces::space_host_audience(&host),
            now + 5,
            &resolver
        ))
        .is_ok()
    );
    assert!(matches!(
        mint_client_attestation_token(
            &client_kp,
            client_id,
            &host,
            "",
            now,
            Some(now + 120),
            Some("att-empty-kid"),
        ),
        Err(SpaceError::MalformedHeader(_))
    ));
    let empty_kid_hdr = petrel_crypto::JWTBase64URL::encode(
        br#"{"alg":"ES256","typ":"atproto-client-attestation+jwt","kid":""}"#,
    );
    let att_parts: Vec<&str> = jwks_att.split('.').collect();
    let empty_kid_input = format!("{empty_kid_hdr}.{}", att_parts[1]);
    let empty_kid_sig = client_kp.sign(empty_kid_input.as_bytes()).unwrap();
    let empty_kid_jwt = format!(
        "{empty_kid_input}.{}",
        petrel_crypto::JWTBase64URL::encode(&empty_kid_sig)
    );
    assert!(matches!(
        block_on(verify_client_attestation_token(
            &empty_kid_jwt,
            &petrel_spaces::space_host_audience(&host),
            now + 5,
            &resolver
        )),
        Err(SpaceError::MalformedHeader(_))
    ));
    assert_eq!(calls.load(Ordering::SeqCst), 3);
}

#[cfg_attr(target_arch = "wasm32", wasm_bindgen_test::wasm_bindgen_test)]
#[allow(clippy::too_many_lines)]
#[test]
fn security_hardening_tokens_replay_scoping_and_redacted_debug() {
    use petrel_spaces::{
        SpaceDidDocument, check_presentation_replay_for_signer, extract_signing_key,
    };

    let space = sample_space();
    let user = Did::parse("did:plc:ewvi7nxzyoun6zhxrhs64oiz").unwrap();
    let host = Did::parse("did:web:ds.catbird.blue").unwrap();
    let user_kp = SigningKeyPair::generate_k256().unwrap();
    let host_kp = SigningKeyPair::generate_p256().unwrap();

    let mut resolver = StaticDidResolver::new();
    resolver.insert_keypair(&user, &user_kp, None);
    resolver.insert_keypair(&host, &host_kp, None);

    let now = 1_800_000_000_i64;

    // 1. Forbidden JOSE header parameters (`crit`, `jwk`, `b64`, `x5c`, `jku`) must be rejected.
    let valid_del =
        mint_delegation_token(&user_kp, &user, &host, &space, now, now + 60, None, None).unwrap();
    let parts: Vec<&str> = valid_del.split('.').collect();
    for bad_hdr in [
        r##"{"alg":"ES256K","typ":"atproto-space-delegation+jwt","kid":"#atproto","crit":["exp"]}"##,
        r##"{"alg":"ES256K","typ":"atproto-space-delegation+jwt","kid":"#atproto","jwk":{"kty":"EC"}}"##,
        r##"{"alg":"ES256K","typ":"atproto-space-delegation+jwt","kid":"#atproto","b64":false}"##,
        r##"{"alg":"ES256K","typ":"atproto-space-delegation+jwt","kid":"#atproto","x5c":["AQID"]}"##,
        r##"{"alg":"ES256K","typ":"atproto-space-delegation+jwt","kid":"#atproto","jku":"https://evil.example/jwks"}"##,
    ] {
        let hdr_b64 = petrel_crypto::JWTBase64URL::encode(bad_hdr.as_bytes());
        let signing_input = format!("{hdr_b64}.{}", parts[1]);
        let sig = user_kp.sign(signing_input.as_bytes()).unwrap();
        let bad_jwt = format!(
            "{signing_input}.{}",
            petrel_crypto::JWTBase64URL::encode(&sig)
        );
        assert!(matches!(
            block_on(verify_delegation_token(
                &bad_jwt,
                host.as_str(),
                now + 5,
                &resolver
            )),
            Err(SpaceError::MalformedHeader(_))
        ));
    }

    // 2. Arbitrary audience #fragment rejected (only #atproto_pds / #atproto_space accepted for bare host DID).
    let mint_del_with_raw_aud = |aud_str: &str| -> String {
        let header_b64 = petrel_crypto::JWTBase64URL::encode(
            br##"{"alg":"ES256K","typ":"atproto-space-delegation+jwt","kid":"#atproto"}"##,
        );
        let claims = petrel_spaces::DelegationClaims {
            iss: user.as_str().to_owned(),
            aud: aud_str.to_owned(),
            sub: space.as_str().to_owned(),
            iat: now,
            exp: now + 60,
            jti: "raw-aud-test".to_owned(),
            cnf: None,
        };
        let payload_b64 =
            petrel_crypto::JWTBase64URL::encode(&serde_json::to_vec(&claims).unwrap());
        let signing_input = format!("{header_b64}.{payload_b64}");
        let sig = user_kp.sign(signing_input.as_bytes()).unwrap();
        let sig_b64 = petrel_crypto::JWTBase64URL::encode(&sig);
        format!("{signing_input}.{sig_b64}")
    };
    let bad_aud_del = mint_del_with_raw_aud("did:web:ds.catbird.blue#arbitrary");
    assert!(matches!(
        block_on(verify_delegation_token(
            &bad_aud_del,
            host.as_str(),
            now + 5,
            &resolver
        )),
        Err(SpaceError::InvalidAudience { .. })
    ));
    let good_aud_del = mint_del_with_raw_aud("did:web:ds.catbird.blue#atproto_pds");
    assert!(
        block_on(verify_delegation_token(
            &good_aud_del,
            host.as_str(),
            now + 5,
            &resolver
        ))
        .is_ok()
    );

    // 3. Reject #atproto_kem and key-agreement verification methods for JWT verification.
    let (_, kem_did_key) = generate_p256_keypair().unwrap();
    let kem_doc_json = serde_json::json!({
        "id": host.as_str(),
        "verificationMethod": [
            {
                "id": format!("{host}#atproto_kem"),
                "type": "P256KeyAgreement",
                "controller": host.as_str(),
                "publicKeyMultibase": kem_did_key.strip_prefix("did:key:").unwrap()
            },
            {
                "id": format!("{host}#agreement_alias"),
                "type": "P256KeyAgreement",
                "controller": host.as_str(),
                "publicKeyMultibase": kem_did_key.strip_prefix("did:key:").unwrap()
            }
        ]
    });
    let kem_doc =
        SpaceDidDocument::from_json_bytes(&serde_json::to_vec(&kem_doc_json).unwrap()).unwrap();
    assert!(matches!(
        extract_signing_key(&kem_doc, "#atproto_kem"),
        Err(SpaceError::Unauthorized(_))
    ));
    assert!(matches!(
        extract_signing_key(&kem_doc, "#agreement_alias"),
        Err(SpaceError::Unauthorized(_))
    ));
    assert!(matches!(
        mint_client_attestation_token(
            &host_kp,
            "https://app.example.com/client-metadata.json",
            &host,
            "#atproto_kem",
            now,
            Some(now + 60),
            None,
        ),
        Err(SpaceError::Unauthorized(_))
    ));
    let kem_att_hdr = petrel_crypto::JWTBase64URL::encode(
        br##"{"alg":"ES256","typ":"atproto-client-attestation+jwt","kid":"#atproto_kem"}"##,
    );
    let kem_att_payload = petrel_crypto::JWTBase64URL::encode(
        &serde_json::to_vec(&serde_json::json!({
            "iss": "https://app.example.com/client-metadata.json",
            "sub": "https://app.example.com/client-metadata.json",
            "aud": format!("{host}#atproto_pds"),
            "iat": now,
            "exp": now + 60,
            "jti": "att-kem-test"
        }))
        .unwrap(),
    );
    let kem_att_in = format!("{kem_att_hdr}.{kem_att_payload}");
    let kem_att_sig = host_kp.sign(kem_att_in.as_bytes()).unwrap();
    let att_kem = format!(
        "{kem_att_in}.{}",
        petrel_crypto::JWTBase64URL::encode(&kem_att_sig)
    );
    let empty_jwks_resolver = petrel_spaces::StaticClientJwksResolver::new();
    assert!(matches!(
        block_on(verify_client_attestation_token(
            &att_kem,
            &petrel_spaces::space_host_audience(&host),
            now + 5,
            &empty_jwks_resolver
        )),
        Err(SpaceError::Unauthorized(_))
    ));

    // 4. Signer-scoped replay prevents cross-client nonce collision under shared authority iss.
    let cache = petrel_spaces::InMemorySignatureReplayCache::new(16);
    block_on(check_presentation_replay_for_signer(
        &cache,
        host.as_str(),
        "did:key:zDnaeClientA",
        Some("shared-nonce"),
        Some(now),
        Some(now + 60),
        now + 600,
        300,
        60,
        60,
        now,
    ))
    .unwrap();
    block_on(check_presentation_replay_for_signer(
        &cache,
        host.as_str(),
        "did:key:zDnaeClientB",
        Some("shared-nonce"),
        Some(now),
        Some(now + 60),
        now + 600,
        300,
        60,
        60,
        now,
    ))
    .unwrap();
    assert!(matches!(
        block_on(check_presentation_replay_for_signer(
            &cache,
            host.as_str(),
            "did:key:zDnaeClientA",
            Some("shared-nonce"),
            Some(now),
            Some(now + 60),
            now + 600,
            300,
            60,
            60,
            now,
        )),
        Err(SpaceError::SignatureReplay)
    ));

    // 5. Redacted Debug impls never expose raw credential JWTs or signatures.
    let proof_kp = SigningKeyPair::generate_p256().unwrap();
    let proof_kid = proof_kp.did_key().unwrap();
    let cred_jwt = mint_credential_token(
        &host_kp,
        &host,
        &space,
        &proof_kid,
        now,
        now + 900,
        Some("jti-redact"),
        None,
    )
    .unwrap();
    let hdrs = sign_credential_request(&cred_jwt, &proof_kp, host.as_str(), now, Some("n-redact"))
        .unwrap();
    let dbg_hdrs = format!("{hdrs:?}");
    assert!(!dbg_hdrs.contains(&cred_jwt));
    assert!(dbg_hdrs.contains("[REDACTED]"));

    let mut hmap = HeaderMap::new();
    hdrs.apply_to_header_map(&mut hmap).unwrap();
    let verified = block_on(verify_credential_request(
        &hmap,
        host.as_str(),
        now,
        &resolver,
    ))
    .unwrap();
    let dbg_verified = format!("{verified:?}");
    assert!(!dbg_verified.contains(&cred_jwt));
    assert!(dbg_verified.contains("[REDACTED]"));
}

#[cfg_attr(target_arch = "wasm32", wasm_bindgen_test::wasm_bindgen_test)]
#[test]
fn named_mac_requests_select_the_requested_profile() {
    let (sk, pk_did) = generate_p256_keypair().unwrap();
    let encap = encapsulate_p256(&pk_did).unwrap();
    let decap = decapsulate_p256(&sk, &encap.key_share).unwrap();
    let accept = format_accept_signature(MacProfile::Commit, &encap.key_share).unwrap();
    let space = sample_space();
    let repo = Did::parse("did:plc:ewvi7nxzyoun6zhxrhs64oiz").unwrap();
    let rev = Tid::parse("3l2aaaaaaaaac").unwrap();
    let data = [7u8; 32];
    // A client may use another RFC 9421 dictionary key and request several profiles.
    let named_commit = accept.replacen("mac=", "writer=", 1);
    let named_record = format_accept_signature(MacProfile::Record, &encap.key_share)
        .unwrap()
        .replacen("mac=", "entry=", 1);
    let selection = petrel_spaces::parse_accept_signature_for_profile(
        &format!("{named_record}, {named_commit}"),
        MacProfile::Commit,
    )
    .unwrap();
    let named = selection
        .sign_commit(&decap, &space, &repo, &rev, &data)
        .unwrap();
    assert!(named.signature_input.starts_with("writer="));
    assert!(named.signature.starts_with("writer="));
    let verified_named = verify_commit_mac(
        &decap,
        &named.covered_signature,
        &named.signature_input,
        &named.signature,
    )
    .unwrap();
    assert_eq!(verified_named.keyid, encap.key_share);
    assert_eq!(verified_named.data, data);
    assert!(
        petrel_spaces::parse_accept_signature_for_profile(
            &format!("{accept}, {named_commit}"),
            MacProfile::Commit
        )
        .is_err()
    );
}

#[cfg_attr(target_arch = "wasm32", wasm_bindgen_test::wasm_bindgen_test)]
#[test]
fn response_mac_accepts_rfc9421_created_and_binds_it_while_accept_signature_rejects_it() {
    use base64::Engine as _;
    use base64::engine::general_purpose::STANDARD as BASE64_STANDARD;

    let (sk, pk_did) = generate_p256_keypair().unwrap();
    let encap = encapsulate_p256(&pk_did).unwrap();
    let decap = decapsulate_p256(&sk, &encap.key_share).unwrap();
    let space = sample_space();
    let repo = Did::parse("did:plc:ewvi7nxzyoun6zhxrhs64oiz").unwrap();
    let rev = Tid::parse("3l2aaaaaaaaac").unwrap();
    let data = [7u8; 32];

    let sign_base = |profile: &str, covered: &str, sig_params: &str| {
        let base = format!("\"{profile}\";sf: {covered}\n\"@signature-params\": {sig_params}");
        let mac = petrel_crypto::SpaceMAC::authentication_code(base.as_bytes(), decap.as_slice())
            .unwrap();
        format!("mac=:{}:", BASE64_STANDARD.encode(mac))
    };

    // 1. Commit MAC response with RFC 9421 `created=` (and reordered params + alg) verifies.
    let commit_covered = format!(
        "ver=1, repo=\"{}\", space=\"{}\", rev=\"{}\", data=:{}:",
        repo.as_str(),
        space.as_str(),
        rev.as_str(),
        BASE64_STANDARD.encode(data)
    );
    let commit_params = format!(
        "(\"atproto-space-commit\";sf);tag=\"atproto-space-commit\";created=1700000000;keyid=\"{}\";alg=\"hmac-sha256\"",
        encap.key_share
    );
    let commit_sig_input = format!("mac={commit_params}");
    let commit_sig = sign_base("atproto-space-commit", &commit_covered, &commit_params);
    let verified_commit =
        verify_commit_mac(&decap, &commit_covered, &commit_sig_input, &commit_sig).unwrap();
    assert_eq!(verified_commit.keyid, encap.key_share);
    assert_eq!(verified_commit.data, data);

    // Tampering `created=` after signing must fail MAC verification (it is covered by @signature-params).
    let tampered_commit_input =
        commit_sig_input.replace("created=1700000000", "created=1700000001");
    assert!(matches!(
        verify_commit_mac(&decap, &commit_covered, &tampered_commit_input, &commit_sig),
        Err(SpaceError::MacMismatch)
    ));

    // 2. Record MAC response with RFC 9421 `created=` verifies and binds `created=`.
    let rec_uri = AtUri::parse_with_grammar(
        "at:space/did:web:ds.catbird.blue/blue.catbird.mlsChat/3l2aaaaaaaaaa/did:plc:ewvi7nxzyoun6zhxrhs64oiz/app.bsky.feed.post/3l2aaaaaaaaab",
        Grammar::RestrictedOrSpace,
    )
    .unwrap();
    let cid = Cid::for_dag_cbor(b"\xa0");
    let rec_covered = format!("uri=\"{}\", cid=\"{cid}\"", rec_uri.as_str());
    let rec_params = format!(
        "(\"atproto-space-record\";sf);created=1700000000;keyid=\"{}\";tag=\"atproto-space-record\"",
        encap.key_share
    );
    let rec_sig_input = format!("mac={rec_params}");
    let rec_sig = sign_base("atproto-space-record", &rec_covered, &rec_params);
    let verified_rec = verify_record_mac(&decap, &rec_covered, &rec_sig_input, &rec_sig).unwrap();
    assert_eq!(verified_rec.uri, rec_uri);
    assert_eq!(verified_rec.cid, cid);

    let tampered_rec_input = rec_sig_input.replace("created=1700000000", "created=1700000001");
    assert!(matches!(
        verify_record_mac(&decap, &rec_covered, &tampered_rec_input, &rec_sig),
        Err(SpaceError::MacMismatch)
    ));

    // 3. Invalid `created` syntax/sign on response Signature-Input is rejected.
    for bad_created in [
        "created=-1",
        "created=\"1700000000\"",
        "created=1700000000.5",
    ] {
        let bad_params = format!(
            "(\"atproto-space-commit\";sf);{bad_created};keyid=\"{}\";tag=\"atproto-space-commit\"",
            encap.key_share
        );
        let bad_sig = sign_base("atproto-space-commit", &commit_covered, &bad_params);
        assert!(
            matches!(
                verify_commit_mac(
                    &decap,
                    &commit_covered,
                    &format!("mac={bad_params}"),
                    &bad_sig
                ),
                Err(SpaceError::InvalidMacHeader(_))
            ),
            "expected InvalidMacHeader for {bad_created}"
        );
    }

    // 4. Host-side Accept-Signature parsing still rejects `created=` (strict request negotiation).
    assert!(parse_accept_signature(&commit_sig_input).is_err());
    assert!(
        petrel_spaces::parse_accept_signature_for_profile(&commit_sig_input, MacProfile::Commit)
            .is_err()
    );
}

#[cfg_attr(target_arch = "wasm32", wasm_bindgen_test::wasm_bindgen_test)]
#[test]
fn named_mac_requests_echo_alg_and_custom_label() {
    let (sk, pk_did) = generate_p256_keypair().unwrap();
    let encap = encapsulate_p256(&pk_did).unwrap();
    let decap = decapsulate_p256(&sk, &encap.key_share).unwrap();
    let space = sample_space();
    let repo = Did::parse("did:plc:ewvi7nxzyoun6zhxrhs64oiz").unwrap();
    let rev = Tid::parse("3l2aaaaaaaaac").unwrap();
    let data = [9u8; 32];

    let commit_accept = format!(
        "sig1=(\"atproto-space-commit\";sf);keyid=\"{}\";tag=\"atproto-space-commit\";alg=\"hmac-sha256\"",
        encap.key_share
    );
    let parsed_commit =
        petrel_spaces::parse_accept_signature_for_profile(&commit_accept, MacProfile::Commit)
            .unwrap();
    let signed_commit = parsed_commit
        .sign_commit(&decap, &space, &repo, &rev, &data)
        .unwrap();
    assert_eq!(signed_commit.signature_input, commit_accept);
    assert!(signed_commit.signature.starts_with("sig1=:"));
    let verified_commit = verify_commit_mac(
        &decap,
        &signed_commit.covered_signature,
        &signed_commit.signature_input,
        &signed_commit.signature,
    )
    .unwrap();
    assert_eq!(verified_commit.keyid, encap.key_share);
    assert_eq!(verified_commit.data, data);

    let record_uri = AtUri::parse_with_grammar(
        "at:space/did:web:ds.catbird.blue/blue.catbird.mlsChat/3l2aaaaaaaaaa/did:plc:ewvi7nxzyoun6zhxrhs64oiz/app.bsky.feed.post/3l2aaaaaaaaab",
        Grammar::RestrictedOrSpace,
    )
    .unwrap();
    let cid = Cid::for_dag_cbor(b"\xa0");
    let record_accept = format!(
        "sig2=(\"atproto-space-record\";sf);alg=\"hmac-sha256\";keyid=\"{}\";tag=\"atproto-space-record\"",
        encap.key_share
    );
    let parsed_record =
        petrel_spaces::parse_accept_signature_for_profile(&record_accept, MacProfile::Record)
            .unwrap();
    let signed_record = parsed_record
        .sign_record(&decap, &record_uri, &cid)
        .unwrap();
    assert_eq!(signed_record.signature_input, record_accept);
    assert!(signed_record.signature.starts_with("sig2=:"));
    let verified_record = verify_record_mac(
        &decap,
        &signed_record.covered_signature,
        &signed_record.signature_input,
        &signed_record.signature,
    )
    .unwrap();
    assert_eq!(verified_record.uri.as_str(), record_uri.as_str());
    assert_eq!(verified_record.cid, cid);

    let no_alg_accept = format!(
        "sig3=(\"atproto-space-commit\";sf);keyid=\"{}\";tag=\"atproto-space-commit\"",
        encap.key_share
    );
    let parsed_no_alg =
        petrel_spaces::parse_accept_signature_for_profile(&no_alg_accept, MacProfile::Commit)
            .unwrap();
    let signed_no_alg = parsed_no_alg
        .sign_commit(&decap, &space, &repo, &rev, &data)
        .unwrap();
    assert_eq!(signed_no_alg.signature_input, no_alg_accept);

    let bad_alg_accept = format!(
        "sig1=(\"atproto-space-commit\";sf);keyid=\"{}\";tag=\"atproto-space-commit\";alg=\"hmac-sha512\"",
        encap.key_share
    );
    assert!(
        petrel_spaces::parse_accept_signature_for_profile(&bad_alg_accept, MacProfile::Commit)
            .is_err()
    );
}

#[cfg_attr(target_arch = "wasm32", wasm_bindgen_test::wasm_bindgen_test)]
#[test]
fn star_enforces_frame_order_size_and_record_shape() {
    let space = sample_space();
    let repo = Did::parse("did:plc:ewvi7nxzyoun6zhxrhs64oiz").unwrap();
    let rev = Tid::parse("3l2aaaaaaaaac").unwrap();
    let val = sample_record_value("hello");
    let first_path = "app.bsky.feed.post/1";
    let second_path = "app.bsky.feed.post/2";
    let mut unordered = write_star_repo(
        &space,
        &repo,
        &rev,
        &[(first_path, &val), (second_path, &val)],
    )
    .unwrap();
    let first_idx = unordered
        .windows(first_path.len())
        .position(|w| w == first_path.as_bytes())
        .unwrap();
    let second_idx = unordered
        .windows(second_path.len())
        .position(|w| w == second_path.as_bytes())
        .unwrap();
    unordered[first_idx + first_path.len() - 1] = b'2';
    unordered[second_idx + second_path.len() - 1] = b'1';
    assert!(read_star_repo(&unordered, unordered.len()).is_err());
    assert!(write_star_repo(&space, &repo, &rev, &[(first_path, &Value::Integer(1))]).is_err());
    let large_record = sample_record_value(&"x".repeat(1024 * 1024));
    assert!(write_star_repo(&space, &repo, &rev, &[(first_path, &large_record)]).is_err());
}

#[cfg_attr(target_arch = "wasm32", wasm_bindgen_test::wasm_bindgen_test)]
#[allow(clippy::too_many_lines)]
#[test]
fn sp_new_01_rfc9421_ts_tag_selection_optional_params_case_scheme_and_p256_cnf() {
    use base64::Engine as _;
    use base64::engine::general_purpose::STANDARD as BASE64_STANDARD;
    use petrel_spaces::{
        inspect_credential_token_unverified, mint_delegation_token_with_cnf,
        verify_credential_headers, verify_http_signature_against_key,
    };

    let space = sample_space();
    let host = Did::parse("did:web:ds.catbird.blue").unwrap();
    let user = Did::parse("did:plc:ewvi7nxzyoun6zhxrhs64oiz").unwrap();
    let audience = "did:plc:targetpds11111111111111";
    let now = 1_800_000_000_i64;

    let host_kp = SigningKeyPair::generate_p256().unwrap();
    let proof_p256 = SigningKeyPair::generate_p256().unwrap();
    let proof_kid = proof_p256.did_key().unwrap();
    let other_p256 = SigningKeyPair::generate_p256().unwrap();
    let other_kid = other_p256.did_key().unwrap();
    let k256_kp = SigningKeyPair::generate_k256().unwrap();
    let k256_kid = k256_kp.did_key().unwrap();

    let mut resolver = StaticDidResolver::new();
    resolver.insert_keypair(&host, &host_kp, None);

    let cred = mint_credential_token(
        &host_kp,
        &host,
        &space,
        &proof_kid,
        now,
        now + 600,
        Some("jti-sp-new-01"),
        None,
    )
    .unwrap();

    let sign_raw = |auth_hdr: &str, aud_hdr: &str, label: &str, params: &str| -> (String, String) {
        let base = format!(
            "\"authorization\": {}\n\"atproto-space-audience\": {}\n\"@signature-params\": {params}",
            auth_hdr.trim(),
            aud_hdr.trim()
        );
        let raw_sig = proof_p256.sign(base.as_bytes()).unwrap();
        let sig_input = format!("{label}={params}");
        let sig = format!("{label}=:{}:", BASE64_STANDARD.encode(&raw_sig));
        (sig_input, sig)
    };

    let auth_canonical = format!("Atproto-Space-Credential {cred}");

    // 1. Bluesky TS-style `sig=("authorization" "atproto-space-audience");tag="atproto-space-credential"`
    let ts_params = r#"("authorization" "atproto-space-audience");tag="atproto-space-credential""#;
    let (ts_sig_input, ts_sig) = sign_raw(&auth_canonical, audience, "sig", ts_params);
    let verified_ts = block_on(verify_credential_headers(
        &auth_canonical,
        audience,
        &ts_sig_input,
        &ts_sig,
        audience,
        now + 10,
        300,
        60,
        512,
        &resolver,
    ))
    .unwrap();
    assert_eq!(verified_ts.claims.jti, "jti-sp-new-01");
    assert_eq!(verified_ts.nonce, None);
    assert_eq!(verified_ts.created, None);

    // 2. Intermediary relabeling + co-existing unrelated RFC 9421 signature member succeeds.
    let (relabeled_in, relabeled_sig) = sign_raw(&auth_canonical, audience, "proxy_s1", ts_params);
    let multi_sig_input = format!(r#"edge=("date");tag="cdn-edge", {relabeled_in}"#);
    let multi_sig = format!("edge=:AAAA:, {relabeled_sig}");
    assert!(
        block_on(verify_credential_headers(
            &auth_canonical,
            audience,
            &multi_sig_input,
            &multi_sig,
            audience,
            now + 10,
            300,
            60,
            512,
            &resolver,
        ))
        .is_ok()
    );

    // Duplicate members with tag="atproto-space-credential" MUST be rejected.
    let dup_tag_input = format!("{ts_sig_input}, {relabeled_in}");
    let dup_tag_sig = format!("{ts_sig}, {relabeled_sig}");
    assert!(matches!(
        verify_http_signature_against_key(
            &auth_canonical,
            audience,
            &dup_tag_input,
            &dup_tag_sig,
            audience,
            &proof_kid,
            now + 10,
            300,
            60,
            512,
        ),
        Err(SpaceError::InvalidSignatureHeader(_))
    ));

    // 3. Optional alg="ecdsa-p256-sha256", keyid="<cnf.kid>", and unknown RFC 9421 parameters.
    let full_params = format!(
        r#"("authorization" "atproto-space-audience");alg="ecdsa-p256-sha256";keyid="{proof_kid}";tag="atproto-space-credential";custom="opaque";ver=2"#
    );
    let (full_in, full_sig) = sign_raw(&auth_canonical, audience, "sig", &full_params);
    assert!(
        verify_http_signature_against_key(
            &auth_canonical,
            audience,
            &full_in,
            &full_sig,
            audience,
            &proof_kid,
            now + 10,
            300,
            60,
            512,
        )
        .is_ok()
    );

    // Wrong `alg` rejected.
    let bad_alg_params = r#"("authorization" "atproto-space-audience");alg="ecdsa-p384-sha384";tag="atproto-space-credential""#;
    let (bad_alg_in, bad_alg_sig) = sign_raw(&auth_canonical, audience, "sig", bad_alg_params);
    assert!(matches!(
        verify_http_signature_against_key(
            &auth_canonical,
            audience,
            &bad_alg_in,
            &bad_alg_sig,
            audience,
            &proof_kid,
            now + 10,
            300,
            60,
            512,
        ),
        Err(SpaceError::InvalidSignatureHeader(_))
    ));

    // Mismatched `keyid` rejected with KeyMismatch.
    let bad_kid_params = format!(
        r#"("authorization" "atproto-space-audience");keyid="{other_kid}";tag="atproto-space-credential""#
    );
    let (bad_kid_in, bad_kid_sig) = sign_raw(&auth_canonical, audience, "sig", &bad_kid_params);
    assert!(matches!(
        verify_http_signature_against_key(
            &auth_canonical,
            audience,
            &bad_kid_in,
            &bad_kid_sig,
            audience,
            &proof_kid,
            now + 10,
            300,
            60,
            512,
        ),
        Err(SpaceError::KeyMismatch)
    ));

    // 4. Case-insensitive `Atproto-Space-Credential` scheme preserving raw Authorization bytes.
    let auth_lower = format!("atproto-space-credential {cred}");
    let (lower_in, lower_sig) = sign_raw(&auth_lower, audience, "sig", ts_params);
    assert!(
        block_on(verify_credential_headers(
            &auth_lower,
            audience,
            &lower_in,
            &lower_sig,
            audience,
            now + 10,
            300,
            60,
            512,
            &resolver,
        ))
        .is_ok()
    );
    // Signing canonical case but sending lowercase header MUST fail signature verification
    // (raw header bytes are signed without case normalization).
    assert!(matches!(
        verify_http_signature_against_key(
            &auth_lower,
            audience,
            &ts_sig_input,
            &ts_sig,
            audience,
            &proof_kid,
            now + 10,
            300,
            60,
            512,
        ),
        Err(SpaceError::InvalidSignature)
    ));

    // 5. K-256 `did:key` MUST be rejected for `cnf.kid` everywhere (mint, inspect, verify, HTTP sig).
    assert!(matches!(
        mint_credential_token(
            &host_kp,
            &host,
            &space,
            &k256_kid,
            now,
            now + 600,
            Some("jti-k256"),
            None,
        ),
        Err(SpaceError::InvalidKeyMaterial(_))
    ));
    assert!(matches!(
        mint_delegation_token_with_cnf(
            &host_kp,
            &user,
            &host,
            &space,
            Some(&k256_kid),
            now,
            now + 60,
            Some("del-k256"),
            None,
        ),
        Err(SpaceError::InvalidKeyMaterial(_))
    ));
    assert!(matches!(
        sign_credential_request(&cred, &k256_kp, audience, now, None),
        Err(SpaceError::InvalidKeyMaterial(_))
    ));
    assert!(matches!(
        verify_http_signature_against_key(
            &auth_canonical,
            audience,
            &ts_sig_input,
            &ts_sig,
            audience,
            &k256_kid,
            now + 10,
            300,
            60,
            512,
        ),
        Err(SpaceError::InvalidKeyMaterial(_))
    ));

    // Hand-crafted credential JWT containing a K-256 cnf.kid must be rejected on inspect and verify.
    let hdr_b64 = petrel_crypto::JWTBase64URL::encode(
        br##"{"alg":"ES256","typ":"atproto-space-credential+jwt","kid":"#atproto"}"##,
    );
    let claims_json = serde_json::json!({
        "iss": host.as_str(),
        "sub": space.as_str(),
        "iat": now,
        "exp": now + 600,
        "jti": "jti-k256-raw",
        "cnf": { "kid": k256_kid }
    });
    let payload_b64 =
        petrel_crypto::JWTBase64URL::encode(&serde_json::to_vec(&claims_json).unwrap());
    let signing_input = format!("{hdr_b64}.{payload_b64}");
    let sig = host_kp.sign(signing_input.as_bytes()).unwrap();
    let k256_cred = format!(
        "{signing_input}.{}",
        petrel_crypto::JWTBase64URL::encode(&sig)
    );
    assert!(matches!(
        inspect_credential_token_unverified(&k256_cred),
        Err(SpaceError::InvalidKeyMaterial(_))
    ));
    assert!(matches!(
        block_on(verify_credential_token(&k256_cred, now + 5, &resolver)),
        Err(SpaceError::InvalidKeyMaterial(_))
    ));
}

#[cfg_attr(target_arch = "wasm32", wasm_bindgen_test::wasm_bindgen_test)]
#[allow(clippy::too_many_lines)]
#[test]
fn sp_new_02_client_attestation_ts_go_shape_jwks_verification_and_rejections() {
    use petrel_spaces::{
        ClientJwks, ClientJwksResolver, DEFAULT_CLIENT_ATTESTATION_LIFETIME_SECS,
        InMemorySignatureReplayCache, InMemorySpaceHostBackend, SpaceHost,
        StaticClientJwksResolver, inspect_client_attestation_unverified, space_host_audience,
        verify_client_attestation_with_jwks,
    };

    struct RotatingJwksResolver {
        old_key: ATProtoJWTVerificationKey,
        new_key: ATProtoJWTVerificationKey,
        refreshes: Arc<AtomicUsize>,
    }

    impl ClientJwksResolver for RotatingJwksResolver {
        fn resolve_client_jwks_key<'a>(
            &'a self,
            _client_id: &'a url::Url,
            _kid: Option<&'a str>,
            force_refresh: bool,
        ) -> BoxFuture<'a, petrel_spaces::Result<ATProtoJWTVerificationKey>> {
            Box::pin(async move {
                if force_refresh {
                    self.refreshes.fetch_add(1, Ordering::SeqCst);
                    Ok(self.new_key.clone())
                } else {
                    Ok(self.old_key.clone())
                }
            })
        }
    }

    struct NewKidRotatingJwksResolver {
        cached: ClientJwks,
        refreshed: ClientJwks,
        refreshes: Arc<AtomicUsize>,
    }

    impl ClientJwksResolver for NewKidRotatingJwksResolver {
        fn resolve_client_jwks_key<'a>(
            &'a self,
            _client_id: &'a url::Url,
            kid: Option<&'a str>,
            force_refresh: bool,
        ) -> BoxFuture<'a, petrel_spaces::Result<ATProtoJWTVerificationKey>> {
            Box::pin(async move {
                if force_refresh {
                    self.refreshes.fetch_add(1, Ordering::SeqCst);
                    self.refreshed.resolve_key(kid)
                } else {
                    self.cached.resolve_key(kid)
                }
            })
        }
    }

    struct NonNotFoundErrorJwksResolver {
        refreshes: Arc<AtomicUsize>,
    }

    impl ClientJwksResolver for NonNotFoundErrorJwksResolver {
        fn resolve_client_jwks_key<'a>(
            &'a self,
            _client_id: &'a url::Url,
            _kid: Option<&'a str>,
            force_refresh: bool,
        ) -> BoxFuture<'a, petrel_spaces::Result<ATProtoJWTVerificationKey>> {
            Box::pin(async move {
                if force_refresh {
                    self.refreshes.fetch_add(1, Ordering::SeqCst);
                }
                Err(SpaceError::InvalidKeyMaterial(
                    "malformed remote JWKS".into(),
                ))
            })
        }
    }

    let host_did = Did::parse("did:web:ds.catbird.blue").unwrap();
    let expected_aud = space_host_audience(&host_did);
    assert_eq!(expected_aud, "did:web:ds.catbird.blue#atproto_pds");

    let client_id = "https://app.example.com/client-metadata.json";
    let now = 1_800_000_000_i64;

    let key_1 = SigningKeyPair::generate_p256().unwrap();
    let key_2 = SigningKeyPair::generate_p256().unwrap();

    // 1. Parse mixed public JWKS JSON (skipping non-sig, RSA, OKP, and P-384 entries alongside ES256).
    let enc_jwk = serde_json::json!({
        "kty": "EC",
        "crv": "P-256",
        "x": "aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa",
        "y": "bbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbb",
        "kid": "enc-1",
        "use": "enc"
    });
    let rsa_pub_jwk = serde_json::json!({
        "kty": "RSA",
        "n": "sXchDaQebSXKcvLx2X6P3tA",
        "e": "AQAB",
        "kid": "rsa-pub-1",
        "use": "sig",
        "alg": "RS256"
    });
    let okp_pub_jwk = serde_json::json!({
        "kty": "OKP",
        "crv": "Ed25519",
        "x": "11qYAYKxCrfVS_7TyWQHOg7hcvPapiMlrwIaaPcHURo",
        "kid": "okp-pub-1",
        "use": "sig"
    });
    let p384_pub_jwk = serde_json::json!({
        "kty": "EC",
        "crv": "P-384",
        "x": "MKBCTNIcKUSDii11ySs3526iDZ8AiTo7Tu6KPAqv7D4",
        "y": "4Etl6SRW2YiLUrN5vfvVHuhp7x8PxltmWWlbbM4IFyM",
        "kid": "p384-pub-1",
        "use": "sig",
        "alg": "ES384"
    });
    let jwks_json = serde_json::to_vec(&serde_json::json!({
        "keys": [
            enc_jwk,
            rsa_pub_jwk,
            okp_pub_jwk,
            p384_pub_jwk,
            ClientJwks::public_jwk_json("key-1", &key_1),
            ClientJwks::public_jwk_json("key-2", &key_2),
        ]
    }))
    .unwrap();
    let jwks = ClientJwks::from_json_bytes(&jwks_json).unwrap();
    for skipped_kid in ["enc-1", "rsa-pub-1", "okp-pub-1", "p384-pub-1"] {
        assert!(matches!(
            jwks.resolve_key(Some(skipped_kid)),
            Err(SpaceError::SigningKeyNotFound(_))
        ));
    }

    // Reject JWKS leaking private/symmetric key fields on EC, RSA, OKP, or oct entries (even if `use: "enc"`).
    let leaked_priv_jwks = serde_json::to_vec(&serde_json::json!({
        "keys": [{
            "kty": "EC",
            "crv": "P-256",
            "x": ClientJwks::public_jwk_json("key-1", &key_1)["x"],
            "y": ClientJwks::public_jwk_json("key-1", &key_1)["y"],
            "d": "ccccccccccccccccccccccccccccccccccccccccccc",
            "kid": "key-1"
        }]
    }))
    .unwrap();
    assert!(matches!(
        ClientJwks::from_json_bytes(&leaked_priv_jwks),
        Err(SpaceError::InvalidKeyMaterial(_))
    ));
    for rsa_priv_param in ["d", "p", "q", "dp", "dq", "qi", "oth"] {
        let mut bad_rsa = serde_json::json!({
            "kty": "RSA",
            "n": "sXchDaQebSXKcvLx2X6P3tA",
            "e": "AQAB",
            "kid": "rsa-leaked",
            "use": "enc"
        });
        bad_rsa
            .as_object_mut()
            .unwrap()
            .insert(rsa_priv_param.to_owned(), serde_json::json!("c2VjcmV0"));
        let rsa_priv_jwks = serde_json::to_vec(&serde_json::json!({
            "keys": [bad_rsa, ClientJwks::public_jwk_json("key-1", &key_1)]
        }))
        .unwrap();
        assert!(
            matches!(
                ClientJwks::from_json_bytes(&rsa_priv_jwks),
                Err(SpaceError::InvalidKeyMaterial(_))
            ),
            "RSA private key field '{rsa_priv_param}' must be rejected"
        );
    }
    let oct_secret_jwks = serde_json::to_vec(&serde_json::json!({
        "keys": [
            { "kty": "oct", "k": "GawgguFyGrWKav7AX4VKUg", "kid": "sym-1" },
            ClientJwks::public_jwk_json("key-1", &key_1)
        ]
    }))
    .unwrap();
    assert!(matches!(
        ClientJwks::from_json_bytes(&oct_secret_jwks),
        Err(SpaceError::InvalidKeyMaterial(_))
    ));

    // Still reject malformed EC P-256/secp256k1 keys (mismatched alg or invalid coordinates/point).
    let mut bad_alg_ec = ClientJwks::public_jwk_json("key-bad-alg", &key_1);
    bad_alg_ec
        .as_object_mut()
        .unwrap()
        .insert("alg".to_owned(), serde_json::json!("ES256K"));
    assert!(matches!(
        ClientJwks::from_json_bytes(
            &serde_json::to_vec(&serde_json::json!({ "keys": [bad_alg_ec] })).unwrap()
        ),
        Err(SpaceError::InvalidKeyMaterial(_))
    ));
    let bad_point_ec = serde_json::json!({
        "kty": "EC",
        "crv": "P-256",
        "x": "aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa",
        "y": "bbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbb",
        "kid": "bad-point",
        "use": "sig"
    });
    assert!(matches!(
        ClientJwks::from_json_bytes(
            &serde_json::to_vec(&serde_json::json!({ "keys": [bad_point_ec] })).unwrap()
        ),
        Err(SpaceError::InvalidKeyMaterial(_))
    ));

    // 2. Mint with default 60s TTL -> verify exact TS/Go wire shape & no `cnf`.
    let minted = mint_client_attestation_token(
        &key_1,
        client_id,
        &host_did,
        "key-1",
        now,
        None,
        Some("b3c4d5e6f7a8b9c0d1e2f3a4b5c6d7e8"),
    )
    .unwrap();
    let (hdr, inspected) = inspect_client_attestation_unverified(&minted).unwrap();
    assert_eq!(hdr.typ, "atproto-client-attestation+jwt");
    assert_eq!(hdr.alg, "ES256");
    assert_eq!(hdr.kid.as_deref(), Some("key-1"));
    assert_eq!(inspected.iss, client_id);
    assert_eq!(inspected.sub, client_id);
    assert_eq!(inspected.aud, expected_aud);
    assert_eq!(
        inspected.exp - inspected.iat,
        DEFAULT_CLIENT_ATTESTATION_LIFETIME_SECS
    );

    // Ensure raw JSON payload does NOT include `cnf`.
    let payload_b64 = minted.split('.').nth(1).unwrap();
    let payload_val: serde_json::Value =
        serde_json::from_slice(&petrel_crypto::JWTBase64URL::decode(payload_b64, 8192).unwrap())
            .unwrap();
    assert!(payload_val.get("cnf").is_none());

    // Verify directly against parsed ClientJwks AND via StaticClientJwksResolver.
    let verified_direct =
        verify_client_attestation_with_jwks(&minted, &expected_aud, now + 5, &jwks).unwrap();
    assert_eq!(verified_direct.iss, client_id);

    let mut jwks_resolver = StaticClientJwksResolver::new();
    jwks_resolver
        .insert_jwks_json(client_id, &jwks_json)
        .unwrap();
    let verified_async = block_on(verify_client_attestation_token(
        &minted,
        &expected_aud,
        now + 5,
        &jwks_resolver,
    ))
    .unwrap();
    assert_eq!(verified_async, verified_direct);
    // Passing bare space DID as expected_audience still requires `#atproto_pds` on the token.
    assert!(
        block_on(verify_client_attestation_token(
            &minted,
            host_did.as_str(),
            now + 5,
            &jwks_resolver,
        ))
        .is_ok()
    );

    // 3. Hand-crafted Go/TS-shaped JWT (Go `NewAtprotoClientAttestation` / TS `buildClientAttestation`).
    let sign_raw_att = |header_json: &serde_json::Value,
                        claims_json: &serde_json::Value,
                        kp: &SigningKeyPair|
     -> String {
        let h_b64 = petrel_crypto::JWTBase64URL::encode(&serde_json::to_vec(header_json).unwrap());
        let p_b64 = petrel_crypto::JWTBase64URL::encode(&serde_json::to_vec(claims_json).unwrap());
        let input = format!("{h_b64}.{p_b64}");
        let sig = kp.sign(input.as_bytes()).unwrap();
        format!("{input}.{}", petrel_crypto::JWTBase64URL::encode(&sig))
    };

    let go_shaped = sign_raw_att(
        &serde_json::json!({
            "typ": "atproto-client-attestation+jwt",
            "alg": "ES256",
            "kid": "key-2"
        }),
        &serde_json::json!({
            "iss": client_id,
            "sub": client_id,
            "aud": expected_aud,
            "iat": now,
            "exp": now + 60,
            "jti": "go-style-jti-001"
        }),
        &key_2,
    );
    let go_verified = block_on(verify_client_attestation_token(
        &go_shaped,
        &expected_aud,
        now + 10,
        &jwks_resolver,
    ))
    .unwrap();
    assert_eq!(go_verified.iss, client_id);
    assert_eq!(go_verified.sub, client_id);

    // 4. Reject DID-based attestations (old incompatible Petrel shape) at mint and verify.
    for bad_client_id in [
        "did:web:client.catbird.blue",
        "did:plc:ewvi7nxzyoun6zhxrhs64oiz",
        "http://app.example.com/client-metadata.json",
        "https://localhost/client-metadata.json",
        "https://127.0.0.1/client-metadata.json",
        "https://user:pass@app.example.com/client-metadata.json",
        "https://app.example.com/client-metadata.json#frag",
        "https://app.example.com:8443/client-metadata.json",
        "https://app.example.com",
        "https://app.example.com/",
        "https://app.example.com/client-metadata.json?x=1",
        "https://app.example.com/client-metadata.json?",
    ] {
        assert!(matches!(
            mint_client_attestation_token(
                &key_1,
                bad_client_id,
                &host_did,
                "key-1",
                now,
                None,
                None,
            ),
            Err(SpaceError::InvalidUri(_))
        ));
    }
    let did_based_jwt = sign_raw_att(
        &serde_json::json!({
            "typ": "atproto-client-attestation+jwt",
            "alg": "ES256",
            "kid": "key-1"
        }),
        &serde_json::json!({
            "iss": "did:web:client.catbird.blue",
            "sub": "did:web:client.catbird.blue",
            "aud": expected_aud,
            "iat": now,
            "exp": now + 60,
            "jti": "did-iss-jti"
        }),
        &key_1,
    );
    assert!(matches!(
        block_on(verify_client_attestation_token(
            &did_based_jwt,
            &expected_aud,
            now + 5,
            &jwks_resolver,
        )),
        Err(SpaceError::InvalidUri(_))
    ));

    // 5. Reject iss != sub (including legacy SpaceRef `sub`).
    let mismatched_sub = sign_raw_att(
        &serde_json::json!({
            "typ": "atproto-client-attestation+jwt",
            "alg": "ES256",
            "kid": "key-1"
        }),
        &serde_json::json!({
            "iss": client_id,
            "sub": sample_space().as_str(),
            "aud": expected_aud,
            "iat": now,
            "exp": now + 60,
            "jti": "bad-sub-jti"
        }),
        &key_1,
    );
    assert!(matches!(
        block_on(verify_client_attestation_token(
            &mismatched_sub,
            &expected_aud,
            now + 5,
            &jwks_resolver,
        )),
        Err(SpaceError::InvalidSubject(_))
    ));

    // 6. Reject bare DID `aud` (missing `#atproto_pds`) and unexpected fragments.
    for bad_aud in [
        host_did.as_str().to_owned(),
        format!("{host_did}#atproto_space"),
        format!("{host_did}#arbitrary"),
    ] {
        let bad_aud_jwt = sign_raw_att(
            &serde_json::json!({
                "typ": "atproto-client-attestation+jwt",
                "alg": "ES256",
                "kid": "key-1"
            }),
            &serde_json::json!({
                "iss": client_id,
                "sub": client_id,
                "aud": bad_aud,
                "iat": now,
                "exp": now + 60,
                "jti": "bad-aud-jti"
            }),
            &key_1,
        );
        assert!(matches!(
            block_on(verify_client_attestation_token(
                &bad_aud_jwt,
                &expected_aud,
                now + 5,
                &jwks_resolver,
            )),
            Err(SpaceError::InvalidAudience { .. })
        ));
    }

    // 7. Reject `cnf` claim inside a client attestation and `#atproto` DID-doc kid.
    let with_cnf = sign_raw_att(
        &serde_json::json!({
            "typ": "atproto-client-attestation+jwt",
            "alg": "ES256",
            "kid": "key-1"
        }),
        &serde_json::json!({
            "iss": client_id,
            "sub": client_id,
            "aud": expected_aud,
            "iat": now,
            "exp": now + 60,
            "jti": "cnf-jti",
            "cnf": { "kid": key_1.did_key().unwrap() }
        }),
        &key_1,
    );
    assert!(matches!(
        block_on(verify_client_attestation_token(
            &with_cnf,
            &expected_aud,
            now + 5,
            &jwks_resolver,
        )),
        Err(SpaceError::MalformedPayload(_))
    ));
    assert!(matches!(
        mint_client_attestation_token(&key_1, client_id, &host_did, "#atproto", now, None, None),
        Err(SpaceError::Unauthorized(_))
    ));

    // 8. Client JWKS rotation triggers single refresh retry both on key replacement and on new unknown `kid`.
    let refreshes = Arc::new(AtomicUsize::new(0));
    let rot_jwks = RotatingJwksResolver {
        old_key: ATProtoJWTVerificationKey::from_public_key(&key_1.public_key()),
        new_key: ATProtoJWTVerificationKey::from_public_key(&key_2.public_key()),
        refreshes: refreshes.clone(),
    };
    // An explicit kid whose cached key does not verify is a bad signature, not a rotation:
    // no refresh (each refresh is an outbound fetch an unauthenticated caller could trigger).
    assert!(matches!(
        block_on(verify_client_attestation_token(
            &go_shaped,
            &expected_aud,
            now + 10,
            &rot_jwks,
        )),
        Err(SpaceError::InvalidSignature)
    ));
    assert_eq!(refreshes.load(Ordering::SeqCst), 0);

    // Rotation introducing a brand-new `kid` ("key-2") absent from cached JWKS (`SigningKeyNotFound` -> retry).
    let new_kid_refreshes = Arc::new(AtomicUsize::new(0));
    let new_kid_rot = NewKidRotatingJwksResolver {
        cached: ClientJwks::from_keypair("key-1", &key_1),
        refreshed: jwks.clone(),
        refreshes: new_kid_refreshes.clone(),
    };
    let rotated_verified = block_on(verify_client_attestation_token(
        &go_shaped,
        &expected_aud,
        now + 10,
        &new_kid_rot,
    ))
    .unwrap();
    assert_eq!(rotated_verified.iss, client_id);
    assert_eq!(new_kid_refreshes.load(Ordering::SeqCst), 1);

    // Non-SigningKeyNotFound resolver errors propagate immediately without triggering a refresh retry.
    let err_refreshes = Arc::new(AtomicUsize::new(0));
    let failing_resolver = NonNotFoundErrorJwksResolver {
        refreshes: err_refreshes.clone(),
    };
    assert!(matches!(
        block_on(verify_client_attestation_token(
            &go_shaped,
            &expected_aud,
            now + 10,
            &failing_resolver,
        )),
        Err(SpaceError::InvalidKeyMaterial(_))
    ));
    assert_eq!(err_refreshes.load(Ordering::SeqCst), 0);

    // 9. SpaceHost::verify_client_attestation enforces single-use JTI replay + per-issuer 429 quota.
    let backend = Arc::new(InMemorySpaceHostBackend::new());
    let att_replay = Arc::new(InMemorySignatureReplayCache::new(100).with_per_issuer_limit(1));
    let host = SpaceHost::with_in_memory_replay(
        host_did.clone(),
        SigningKeyPair::generate_p256().unwrap(),
        backend,
        Arc::new(StaticDidResolver::new()),
    )
    .with_attestation_replay_store(att_replay);

    block_on(host.verify_client_attestation(&minted, now + 5, &jwks_resolver)).unwrap();
    // Replaying same JTI rejected as TokenRejected.
    assert!(matches!(
        block_on(host.verify_client_attestation(&minted, now + 6, &jwks_resolver)),
        Err(SpaceError::TokenRejected { .. })
    ));
    // Second fresh JTI from same client_id hits per-issuer quota (1) -> 429 TooManyRequests.
    let err_quota =
        block_on(host.verify_client_attestation(&go_shaped, now + 6, &jwks_resolver)).unwrap_err();
    assert!(matches!(err_quota, SpaceError::TooManyRequests { .. }));
    assert_eq!(err_quota.http_status(), 429);
}

#[cfg_attr(target_arch = "wasm32", wasm_bindgen_test::wasm_bindgen_test)]
#[allow(clippy::too_many_lines)]
#[test]
fn sp_new_03_delegation_aud_fragment_and_3600s_credential_max_ttl() {
    use petrel_api::generated::com::atproto::{
        memberspace::policy::Policy as MemberspacePolicy,
        space::{authorize_space_sync::Input as AuthorizeSpaceSyncInput, get_space::OutputPolicy},
    };
    use petrel_spaces::{
        InMemorySpaceHostBackend, MAX_CREDENTIAL_LIFETIME_SECS, SpaceCredential, SpaceHost,
        inspect_credential_token_unverified, inspect_delegation_token_unverified,
        space_host_audience,
    };
    use std::collections::HashSet;

    assert_eq!(MAX_CREDENTIAL_LIFETIME_SECS, 3600);

    let space = sample_space();
    let user = Did::parse("did:plc:ewvi7nxzyoun6zhxrhs64oiz").unwrap();
    let host_did = Did::parse("did:web:ds.catbird.blue").unwrap();
    let expected_aud = space_host_audience(&host_did);
    assert_eq!(expected_aud, "did:web:ds.catbird.blue#atproto_pds");

    let user_kp = SigningKeyPair::generate_k256().unwrap();
    let host_kp = SigningKeyPair::generate_p256().unwrap();
    let proof_kp = SigningKeyPair::generate_p256().unwrap();
    let proof_kid = proof_kp.did_key().unwrap();

    let mut resolver = StaticDidResolver::new();
    resolver.insert_keypair(&user, &user_kp, None);
    resolver.insert_keypair(&host_did, &host_kp, None);

    let now = 1_800_000_000_i64;

    // 1. 16-minute (960s), 30-minute (1800s), and 60-minute (3600s) credentials all succeed.
    for ttl in [960_i64, 1800, 3600] {
        let cred = mint_credential_token(
            &host_kp,
            &host_did,
            &space,
            &proof_kid,
            now,
            now + ttl,
            Some(&format!("jti-ttl-{ttl}")),
            None,
        )
        .unwrap();
        let verified = block_on(verify_credential_token(&cred, now + 10, &resolver)).unwrap();
        assert_eq!(verified.exp - verified.iat, ttl);
        let parsed =
            SpaceCredential::from_issued_jwt(cred, proof_kp.clone(), &space, None).unwrap();
        assert_eq!(parsed.expires_at - parsed.issued_at, ttl);
    }

    // > 3600s credential rejected at mint, verify, and SpaceCredential::from_issued_jwt.
    assert!(matches!(
        mint_credential_token(
            &host_kp,
            &host_did,
            &space,
            &proof_kid,
            now,
            now + 3601,
            Some("jti-overlong"),
            None,
        ),
        Err(SpaceError::TokenLifetimeTooLong {
            lifetime: 3601,
            max: 3600,
        })
    ));
    let overlong_hdr = petrel_crypto::JWTBase64URL::encode(
        br##"{"alg":"ES256","typ":"atproto-space-credential+jwt","kid":"#atproto"}"##,
    );
    let overlong_payload = petrel_crypto::JWTBase64URL::encode(
        &serde_json::to_vec(&serde_json::json!({
            "iss": host_did.as_str(),
            "sub": space.as_str(),
            "iat": now,
            "exp": now + 3601,
            "jti": "jti-raw-overlong",
            "cnf": { "kid": proof_kid }
        }))
        .unwrap(),
    );
    let overlong_in = format!("{overlong_hdr}.{overlong_payload}");
    let overlong_sig = host_kp.sign(overlong_in.as_bytes()).unwrap();
    let overlong_jwt = format!(
        "{overlong_in}.{}",
        petrel_crypto::JWTBase64URL::encode(&overlong_sig)
    );
    assert!(matches!(
        block_on(verify_credential_token(&overlong_jwt, now + 5, &resolver)),
        Err(SpaceError::TokenLifetimeTooLong {
            lifetime: 3601,
            max: 3600,
        })
    ));
    assert!(matches!(
        SpaceCredential::from_issued_jwt(overlong_jwt, proof_kp, &space, None),
        Err(SpaceError::TokenLifetimeTooLong {
            lifetime: 3601,
            max: 3600,
        })
    ));

    // 2. Delegation mints `${spaceDid}#atproto_pds` aud and inspect_delegation_token_unverified accepts it.
    let del = mint_delegation_token(
        &user_kp,
        &user,
        &host_did,
        &space,
        now,
        now + 60,
        Some("del-sp-new-03"),
        None,
    )
    .unwrap();
    let (_, inspected_del) = inspect_delegation_token_unverified(&del).unwrap();
    assert_eq!(inspected_del.aud, expected_aud);
    assert_eq!(inspected_del.audience_did().unwrap(), host_did);

    let verified_del = block_on(verify_delegation_token(
        &del,
        &expected_aud,
        now + 5,
        &resolver,
    ))
    .unwrap();
    assert_eq!(verified_del.aud, expected_aud);

    // Bare DID `aud` (missing `#atproto_pds`) and legacy `#atproto_space` MUST be rejected.
    let mint_raw_del = |raw_aud: &str| -> String {
        let h_b64 = petrel_crypto::JWTBase64URL::encode(
            br##"{"alg":"ES256K","typ":"atproto-space-delegation+jwt","kid":"#atproto"}"##,
        );
        let p_b64 = petrel_crypto::JWTBase64URL::encode(
            &serde_json::to_vec(&serde_json::json!({
                "iss": user.as_str(),
                "aud": raw_aud,
                "sub": space.as_str(),
                "iat": now,
                "exp": now + 60,
                "jti": "del-raw-aud"
            }))
            .unwrap(),
        );
        let input = format!("{h_b64}.{p_b64}");
        let sig = user_kp.sign(input.as_bytes()).unwrap();
        format!("{input}.{}", petrel_crypto::JWTBase64URL::encode(&sig))
    };
    for bad_aud in [
        host_did.as_str().to_owned(),
        format!("{host_did}#atproto_space"),
        format!("{host_did}#arbitrary"),
    ] {
        let bad_del = mint_raw_del(&bad_aud);
        assert!(matches!(
            block_on(verify_delegation_token(
                &bad_del,
                &expected_aud,
                now + 5,
                &resolver
            )),
            Err(SpaceError::InvalidAudience { .. })
        ));
        assert!(matches!(
            block_on(verify_delegation_token(
                &bad_del,
                host_did.as_str(),
                now + 5,
                &resolver
            )),
            Err(SpaceError::InvalidAudience { .. })
        ));
    }

    // 3. SpaceHost accepts `#atproto_pds` delegation, rejects bare-DID delegation, and supports 3600s TTL.
    let backend = Arc::new(InMemorySpaceHostBackend::new());
    let mut readers = HashSet::new();
    readers.insert(user.clone());
    backend
        .put_space(petrel_spaces::HostedSpace {
            space: space.clone(),
            policy: OutputPolicy::MemberspacePolicy(Box::new(MemberspacePolicy::new())),
            allowed_readers: readers,
            allowed_writers: HashSet::new(),
            deleted: false,
        })
        .unwrap();
    let host =
        SpaceHost::with_in_memory_replay(host_did.clone(), host_kp, backend, Arc::new(resolver))
            .with_credential_ttl_secs(3600);

    let bare_del = mint_raw_del(host_did.as_str());
    assert!(matches!(
        block_on(host.handle_authorize_space_sync(
            &AuthorizeSpaceSyncInput::new(space.clone(), proof_kid.clone()),
            Some(&bare_del),
            now,
        )),
        Err(SpaceError::InvalidAudience { .. })
    ));

    let (auth_out, _) = block_on(host.handle_authorize_space_sync(
        &AuthorizeSpaceSyncInput::new(space, proof_kid),
        Some(&del),
        now,
    ))
    .unwrap();
    let (_, issued_claims) = inspect_credential_token_unverified(&auth_out.credential).unwrap();
    assert_eq!(issued_claims.exp - issued_claims.iat, 3600);
}

#[test]
fn client_id_url_enforces_discoverable_client_id_rules() {
    for ok in [
        "https://app.example.com/client-metadata.json",
        "https://app.example.com:443/client-metadata.json",
        "https://app.example.com/oauth/client.json",
    ] {
        assert!(validate_client_id_url(ok).is_ok(), "{ok} must be accepted");
    }
    for bad in [
        "https://app.example.com:8443/client-metadata.json",
        "https://app.example.com:1/client-metadata.json",
        "https://app.example.com",
        "https://app.example.com/",
        "https://app.example.com/client-metadata.json?x=1",
        "https://app.example.com/client-metadata.json?",
        "https://app.example.com/?a=b",
    ] {
        assert!(
            matches!(validate_client_id_url(bad), Err(SpaceError::InvalidUri(_))),
            "{bad} must be rejected"
        );
    }
}

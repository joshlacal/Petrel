//! Verified Space client sync engine: writer enumeration, MAC-authenticated commit/record/STAR fetching,
//! incremental op application, and KEM-key-rotation single-retry recovery.

use std::collections::{BTreeMap, HashMap, HashSet};
use std::sync::Arc;

use bytes::Bytes;
use http::{HeaderMap, Method, StatusCode};
use petrel::net::{RedirectPolicy, SendOptions, SharedTransport, send_with_redirects};
use petrel_api::generated::com::atproto::space::{
    defs::{Commit, RepoWrite},
    get_latest_commit::{NSID as GET_LATEST_COMMIT_NSID, Output as GetLatestCommitOutput},
    get_record::{NSID as GET_RECORD_NSID, Output as GetRecordOutput},
    get_repo::NSID as GET_REPO_NSID,
    list_repo_ops::{NSID as LIST_REPO_OPS_NSID, OpEntry, Output as ListRepoOpsOutput},
    list_writers::{NSID as LIST_WRITERS_NSID, Output as ListWritersOutput, OutputRepos},
};
use petrel_core::{Cid, CidString, Did, Nsid, RecordKey, SpaceRef, Tid, Value, to_dag_cbor};
use petrel_crypto::SpaceSetHash;
use serde::Deserialize;
use url::Url;

use crate::credential_manager::{CredentialExchanger, SpaceCredentialManager};
use crate::error::{Result, SpaceError, parse_space_ref};
use crate::http_signature::sign_credential_request;
use crate::kem::encapsulate_p256;
use crate::mac_header::{
    MacProfile, VerifiedCommitMac, VerifiedRecordMac, format_accept_signature, verify_commit_mac,
    verify_record_mac,
};
use crate::resolver::SpaceHostResolver;
use crate::star::{
    SAFE_INT_MAX, SAFE_INT_MIN, StarRepo, read_star_repo_authenticated, verify_record_cid,
};

/// Maximum `listWriters` pagination rounds before failing with an error to avoid infinite loops.
const MAX_LIST_PAGES: usize = 1000;

/// Verified active writer state collected from `com.atproto.space.listWriters`.
#[derive(Debug, Clone, PartialEq)]
pub struct ActiveWriterSet {
    pub active: Vec<RepoWrite>,
    pub removed: Vec<Did>,
    pub latest_space_rev: Option<Tid>,
}

/// Verified `getLatestCommit` response paired with its MAC verification result.
#[derive(Debug, Clone)]
pub struct VerifiedLatestCommit {
    pub commit: Commit,
    pub mac: VerifiedCommitMac,
}

/// Verified `getRecord` response paired with canonical DAG-CBOR bytes and MAC verification.
#[derive(Debug, Clone)]
pub struct VerifiedSpaceRecord {
    pub output: GetRecordOutput,
    pub cid: Cid,
    pub cbor: Vec<u8>,
    pub mac: VerifiedRecordMac,
}

/// Result of a verified incremental `listRepoOps` sync for a single writer repo.
#[derive(Debug, Clone)]
pub struct SyncedWriterOps {
    pub commit: Commit,
    pub ops: Vec<OpEntry>,
    pub set_hash_digest: [u8; 32],
}

/// Verified ATProto Space sync client coordinating `SpaceCredentialManager`, `SpaceHostResolver`,
/// RFC 9421 credential presentation, HPKE `Accept-Signature` MACs, and `SpaceSTAR` verification.
pub struct SpaceSyncEngine<E: CredentialExchanger> {
    transport: SharedTransport,
    credentials: Arc<SpaceCredentialManager<E>>,
    resolver: Arc<SpaceHostResolver>,
}

impl<E: CredentialExchanger + core::fmt::Debug> core::fmt::Debug for SpaceSyncEngine<E> {
    fn fmt(&self, f: &mut core::fmt::Formatter<'_>) -> core::fmt::Result {
        f.debug_struct("SpaceSyncEngine")
            .field("credentials", &self.credentials)
            .field("resolver", &self.resolver)
            .finish_non_exhaustive()
    }
}

impl<E: CredentialExchanger> SpaceSyncEngine<E> {
    /// Create a new `SpaceSyncEngine`.
    pub fn new(
        transport: SharedTransport,
        credentials: Arc<SpaceCredentialManager<E>>,
        resolver: Arc<SpaceHostResolver>,
    ) -> Self {
        Self {
            transport,
            credentials,
            resolver,
        }
    }

    /// Fetch a single page of `com.atproto.space.listWriters` from the space host.
    pub async fn list_writers(
        &self,
        space: &SpaceRef,
        host_url: &Url,
        host_did: Option<&Did>,
        cursor: Option<&str>,
        limit: usize,
        now_secs: i64,
    ) -> Result<ListWritersOutput> {
        let mut url = host_url.clone();
        url.set_path(&format!("/xrpc/{LIST_WRITERS_NSID}"));
        {
            let mut q = url.query_pairs_mut();
            q.clear();
            q.append_pair("space", space.as_str());
            q.append_pair("limit", &limit.clamp(1, 500).to_string());
            if let Some(c) = cursor {
                q.append_pair("cursor", c);
            }
        }
        let resp = self
            .credentials
            .send_signed_request(
                &self.transport,
                space,
                Method::GET,
                &url,
                host_did.or(Some(space.space_did())),
                &HeaderMap::new(),
                Bytes::new(),
                now_secs,
                None,
            )
            .await?;
        check_http_status(&resp)?;
        serde_json::from_slice(resp.body()).map_err(|e| SpaceError::MalformedPayload(e.to_string()))
    }

    /// Walk all `listWriters` pages since `since_space_rev` and return the net active/removed sets.
    pub async fn list_active_writers(
        &self,
        space: &SpaceRef,
        host_url: &Url,
        host_did: Option<&Did>,
        since_space_rev: Option<&Tid>,
        now_secs: i64,
    ) -> Result<ActiveWriterSet> {
        let mut cursor = since_space_rev.map(|t| t.as_str().to_owned());
        let mut active_map: BTreeMap<Did, RepoWrite> = BTreeMap::new();
        let mut removed_set: HashSet<Did> = HashSet::new();
        let mut latest_space_rev: Option<Tid> = since_space_rev.cloned();
        let mut completed = false;

        for _ in 0..MAX_LIST_PAGES {
            let page = self
                .list_writers(space, host_url, host_did, cursor.as_deref(), 100, now_secs)
                .await?;
            let empty_page = page.repos.is_empty();
            for entry in page.repos {
                match entry {
                    OutputRepos::RepoWrite(w) => {
                        if latest_space_rev
                            .as_ref()
                            .is_none_or(|cur| w.space_rev.as_str() > cur.as_str())
                        {
                            latest_space_rev = Some(w.space_rev.clone());
                        }
                        removed_set.remove(&w.repo);
                        active_map.insert(w.repo.clone(), *w);
                    }
                    OutputRepos::RepoRemoved(r) => {
                        if latest_space_rev
                            .as_ref()
                            .is_none_or(|cur| r.space_rev.as_str() > cur.as_str())
                        {
                            latest_space_rev = Some(r.space_rev.clone());
                        }
                        active_map.remove(&r.repo);
                        removed_set.insert(r.repo);
                    }
                    OutputRepos::Unknown(_) => {}
                }
            }
            match page.cursor {
                Some(next) if !empty_page && cursor.as_deref() != Some(next.as_str()) => {
                    cursor = Some(next);
                }
                _ => {
                    completed = true;
                    break;
                }
            }
        }

        if !completed {
            return Err(SpaceError::MalformedPayload(format!(
                "listWriters exceeded {MAX_LIST_PAGES} pages"
            )));
        }

        let mut removed: Vec<Did> = removed_set.into_iter().collect();
        removed.sort_by(|a, b| a.as_str().cmp(b.as_str()));
        Ok(ActiveWriterSet {
            active: active_map.into_values().collect(),
            removed,
            latest_space_rev,
        })
    }

    /// Fetch and MAC-verify `com.atproto.space.getLatestCommit` for a writer repo.
    pub async fn get_latest_commit_verified(
        &self,
        space: &SpaceRef,
        writer_did: &Did,
        pds_url: &Url,
        _pds_did: Option<&Did>,
        now_secs: i64,
    ) -> Result<VerifiedLatestCommit> {
        let mut url = pds_url.clone();
        url.set_path(&format!("/xrpc/{GET_LATEST_COMMIT_NSID}"));
        {
            let mut q = url.query_pairs_mut();
            q.clear();
            q.append_pair("space", space.as_str());
            q.append_pair("repo", writer_did.as_str());
        }

        self.send_mac_protected_get(
            space,
            writer_did,
            &url,
            MacProfile::Commit,
            None,
            now_secs,
            |resp, shared_secret, expected_keyid| {
                let (covered, sig_input, sig) =
                    extract_mac_headers(resp.headers(), MacProfile::Commit)?;
                let mac = verify_commit_mac(shared_secret, covered, &sig_input, &sig)?;
                let out: GetLatestCommitOutput = serde_json::from_slice(resp.body())
                    .map_err(|e| SpaceError::MalformedPayload(e.to_string()))?;

                validate_commit_matches_mac(&out.commit, &mac, space, writer_did, expected_keyid)?;
                Ok(VerifiedLatestCommit {
                    commit: out.commit,
                    mac,
                })
            },
        )
        .await
    }

    /// Fetch and MAC+STAR-verify a full writer repository via `com.atproto.space.getRepo`.
    pub async fn recover_writer_repo_via_star(
        &self,
        space: &SpaceRef,
        writer_did: &Did,
        pds_url: &Url,
        _pds_did: Option<&Did>,
        now_secs: i64,
    ) -> Result<StarRepo> {
        let mut url = pds_url.clone();
        url.set_path(&format!("/xrpc/{GET_REPO_NSID}"));
        {
            let mut q = url.query_pairs_mut();
            q.clear();
            q.append_pair("space", space.as_str());
            q.append_pair("repo", writer_did.as_str());
        }

        let max_archive_bytes = self.credentials.max_archive_bytes();
        let max_response_bytes = Some(u64::try_from(max_archive_bytes).unwrap_or(u64::MAX));
        let (resp, mac) = self
            .send_mac_protected_get(
                space,
                writer_did,
                &url,
                MacProfile::Commit,
                max_response_bytes,
                now_secs,
                |resp, shared_secret, expected_keyid| {
                    let (covered, sig_input, sig) =
                        extract_mac_headers(resp.headers(), MacProfile::Commit)?;
                    let mac = verify_commit_mac(shared_secret, covered, &sig_input, &sig)?;
                    if &mac.space != space || &mac.repo != writer_did || mac.keyid != expected_keyid
                    {
                        return Err(SpaceError::MacMismatch);
                    }
                    Ok((resp.clone(), mac))
                },
            )
            .await?;

        read_star_repo_authenticated(
            resp.body(),
            space,
            Some(writer_did),
            Some(&mac.rev),
            Some(&mac.data),
            max_archive_bytes,
        )
    }

    /// Fetch and verify a single record via `com.atproto.space.getRecord` (both `atproto-space-record`
    /// MAC and canonical DAG-CBOR CID match).
    #[allow(clippy::too_many_arguments)]
    pub async fn get_record_verified(
        &self,
        space: &SpaceRef,
        writer_did: &Did,
        collection: &Nsid,
        rkey: &RecordKey,
        pds_url: &Url,
        _pds_did: Option<&Did>,
        now_secs: i64,
    ) -> Result<VerifiedSpaceRecord> {
        let mut url = pds_url.clone();
        url.set_path(&format!("/xrpc/{GET_RECORD_NSID}"));
        {
            let mut q = url.query_pairs_mut();
            q.clear();
            q.append_pair("space", space.as_str());
            q.append_pair("repo", writer_did.as_str());
            q.append_pair("collection", collection.as_str());
            q.append_pair("rkey", rkey.as_str());
        }

        let expected_uri = space
            .record_uri(writer_did, collection, rkey)
            .map_err(|e| SpaceError::InvalidUri(e.to_string()))?;
        self.send_mac_protected_get(
            space,
            writer_did,
            &url,
            MacProfile::Record,
            None,
            now_secs,
            |resp, shared_secret, expected_keyid| {
                let (covered, sig_input, sig) =
                    extract_mac_headers(resp.headers(), MacProfile::Record)?;
                let mac = verify_record_mac(shared_secret, covered, &sig_input, &sig)?;
                if mac.uri.as_str() != expected_uri.as_str() || mac.keyid != expected_keyid {
                    return Err(SpaceError::MacMismatch);
                }

                let out: GetRecordOutput = serde_json::from_slice(resp.body())
                    .map_err(|e| SpaceError::MalformedPayload(e.to_string()))?;
                let out_uri_str = out.uri.as_str();
                let _ = parse_space_ref_record(out_uri_str)?;
                if out_uri_str != expected_uri.as_str() {
                    return Err(SpaceError::InvalidUri(format!(
                        "getRecord uri '{out_uri_str}' != '{expected_uri}'"
                    )));
                }

                let body_cid = Cid::parse(out.cid.as_str())
                    .map_err(|e| SpaceError::InvalidCid(e.to_string()))?;
                if body_cid != mac.cid {
                    return Err(SpaceError::DataHashMismatch {
                        expected: mac.cid.to_string(),
                        actual: body_cid.to_string(),
                    });
                }

                let raw_json: serde_json::Value = serde_json::from_slice(resp.body())
                    .map_err(|e| SpaceError::MalformedPayload(e.to_string()))?;
                let val_json = raw_json.get("value").ok_or_else(|| {
                    SpaceError::MalformedPayload("getRecord output missing value".into())
                })?;
                let cbor = verify_record_cid(val_json, &mac.cid)?;

                Ok(VerifiedSpaceRecord {
                    output: out,
                    cid: body_cid,
                    cbor,
                    mac,
                })
            },
        )
        .await
    }

    /// Incrementally fetch `listRepoOps`, verify the MAC on each page (including echoed `keyid`),
    /// enforce revision monotonicity (`commit.rev >= since`, non-decreasing commit & op revisions),
    /// reject delete ops carrying `value`, verify `op.prev` consistency and JS safe integers on
    /// `op.value`, assert final `set_hash.digest() == commit.data`, and return compacted net-delta
    /// ops matching the verified `staged_records` set (eliminating phantom create+delete LtHash
    /// cancellation injection).
    #[allow(clippy::too_many_arguments, clippy::too_many_lines)]
    pub async fn sync_writer_ops_verified(
        &self,
        space: &SpaceRef,
        writer_did: &Did,
        pds_url: &Url,
        _pds_did: Option<&Did>,
        since: Option<&Tid>,
        local_records: &mut BTreeMap<String, Cid>,
        set_hash: &mut SpaceSetHash,
        now_secs: i64,
    ) -> Result<SyncedWriterOps> {
        let mut cursor: Option<String> = None;
        let mut final_commit: Option<Commit> = None;
        let mut last_commit_rev: Option<Tid> = None;
        let mut last_op_rev: Option<Tid> = None;
        let mut op_seq: usize = 0;
        let mut latest_op_by_path: HashMap<String, (usize, OpEntry)> = HashMap::new();
        let mut staged_records = local_records.clone();
        let mut staged_hash = set_hash.clone();
        let mut completed = false;

        for _ in 0..MAX_LIST_PAGES {
            let mut url = pds_url.clone();
            url.set_path(&format!("/xrpc/{LIST_REPO_OPS_NSID}"));
            {
                let mut q = url.query_pairs_mut();
                q.clear();
                q.append_pair("space", space.as_str());
                q.append_pair("repo", writer_did.as_str());
                if let Some(s) = since {
                    q.append_pair("since", s.as_str());
                }
                q.append_pair("limit", "100");
                if let Some(c) = cursor.as_deref() {
                    q.append_pair("cursor", c);
                }
            }

            let page = self
                .send_mac_protected_get(
                    space,
                    writer_did,
                    &url,
                    MacProfile::Commit,
                    None,
                    now_secs,
                    |resp, shared_secret, expected_keyid| {
                        let (covered, sig_input, sig) =
                            extract_mac_headers(resp.headers(), MacProfile::Commit)?;
                        let mac = verify_commit_mac(shared_secret, covered, &sig_input, &sig)?;
                        let page: ListRepoOpsOutput = serde_json::from_slice(resp.body())
                            .map_err(|e| SpaceError::MalformedPayload(e.to_string()))?;
                        validate_commit_matches_mac(
                            &page.commit,
                            &mac,
                            space,
                            writer_did,
                            expected_keyid,
                        )?;
                        Ok(page)
                    },
                )
                .await?;

            if let Some(since_tid) = since
                && page.commit.rev.as_str() < since_tid.as_str()
            {
                return Err(SpaceError::MalformedPayload(format!(
                    "listRepoOps commit rev '{}' precedes since '{since_tid}'",
                    page.commit.rev
                )));
            }
            if let Some(prev_commit_rev) = &last_commit_rev
                && page.commit.rev.as_str() < prev_commit_rev.as_str()
            {
                return Err(SpaceError::MalformedPayload(format!(
                    "listRepoOps commit rev '{}' regressed below '{prev_commit_rev}'",
                    page.commit.rev
                )));
            }

            for op in page.ops {
                if let Some(since_tid) = since
                    && op.rev.as_str() <= since_tid.as_str()
                {
                    return Err(SpaceError::MalformedPayload(format!(
                        "listRepoOps op rev '{}' is not after since '{since_tid}'",
                        op.rev
                    )));
                }
                if op.rev.as_str() > page.commit.rev.as_str() {
                    return Err(SpaceError::MalformedPayload(format!(
                        "listRepoOps op rev '{}' exceeds commit rev '{}'",
                        op.rev, page.commit.rev
                    )));
                }
                if let Some(prev_op_rev) = &last_op_rev
                    && op.rev.as_str() < prev_op_rev.as_str()
                {
                    return Err(SpaceError::MalformedPayload(format!(
                        "listRepoOps op rev '{}' regressed below '{prev_op_rev}'",
                        op.rev
                    )));
                }
                last_op_rev = Some(op.rev.clone());

                let path = format!("{}/{}", op.collection, op.rkey);
                if op.cid.is_none() && op.value.is_some() {
                    return Err(SpaceError::MalformedPayload(format!(
                        "delete op for '{path}' must not include a value"
                    )));
                }

                let op_prev = op
                    .prev
                    .as_ref()
                    .map(|p| {
                        Cid::parse(p.as_str()).map_err(|e| SpaceError::InvalidCid(e.to_string()))
                    })
                    .transpose()?;
                if op.cid.is_none() && op_prev.is_none() {
                    return Err(SpaceError::MalformedPayload(format!(
                        "delete op for '{path}' is missing prev CID"
                    )));
                }
                let existing = staged_records.get(&path);
                if existing != op_prev.as_ref() {
                    return Err(SpaceError::DataHashMismatch {
                        expected: op_prev.map_or_else(|| "none".into(), |c| c.to_string()),
                        actual: existing.map_or_else(|| "none".into(), ToString::to_string),
                    });
                }

                if let Some(prev_cid) = staged_records.remove(&path) {
                    staged_hash.remove(&path, &prev_cid.to_string());
                }
                if let Some(new_cid_str) = &op.cid {
                    let new_cid = Cid::parse(new_cid_str.as_str())
                        .map_err(|e| SpaceError::InvalidCid(e.to_string()))?;
                    if let Some(val) = &op.value {
                        check_safe_value_integers(val)?;
                        let cbor = to_dag_cbor(val)
                            .map_err(|e| SpaceError::CborEncoding(e.to_string()))?;
                        let actual_cid = Cid::for_dag_cbor(&cbor);
                        if actual_cid != new_cid {
                            return Err(SpaceError::DataHashMismatch {
                                expected: new_cid.to_string(),
                                actual: actual_cid.to_string(),
                            });
                        }
                    }
                    staged_hash.add(&path, &new_cid.to_string());
                    staged_records.insert(path.clone(), new_cid);
                }

                latest_op_by_path.insert(path, (op_seq, op));
                op_seq += 1;
            }

            last_commit_rev = Some(page.commit.rev.clone());
            final_commit = Some(page.commit);
            match page.cursor {
                Some(next) if cursor.as_deref() != Some(next.as_str()) => cursor = Some(next),
                _ => {
                    completed = true;
                    break;
                }
            }
        }

        if !completed {
            return Err(SpaceError::MalformedPayload(format!(
                "listRepoOps exceeded {MAX_LIST_PAGES} pages"
            )));
        }
        let commit = final_commit
            .ok_or_else(|| SpaceError::MalformedPayload("listRepoOps returned no commit".into()))?;
        let digest = staged_hash.digest();
        if digest.as_slice() != commit.data.0.as_slice() {
            return Err(SpaceError::DataHashMismatch {
                expected: petrel_crypto::Hex::encode(&commit.data.0),
                actual: petrel_crypto::Hex::encode(&digest),
            });
        }

        // Compact to the net delta between `local_records` and the verified `staged_records` set,
        // eliminating phantom create+delete or cyclic no-op pairs whose LtHash contributions cancel.
        let mut compacted: Vec<(usize, OpEntry)> = Vec::new();
        for (path, (seq, mut op)) in latest_op_by_path {
            let initial_cid = local_records.get(&path);
            let final_cid = staged_records.get(&path);
            if initial_cid == final_cid {
                continue;
            }
            op.prev = initial_cid
                .map(|c| {
                    CidString::parse(c.to_string())
                        .map_err(|e| SpaceError::InvalidCid(e.to_string()))
                })
                .transpose()?;
            compacted.push((seq, op));
        }
        compacted.sort_by_key(|(seq, _)| *seq);
        let ops: Vec<OpEntry> = compacted.into_iter().map(|(_, op)| op).collect();

        *local_records = staged_records;
        *set_hash = staged_hash;
        Ok(SyncedWriterOps {
            commit,
            ops,
            set_hash_digest: digest,
        })
    }

    /// Execute a GET request carrying both RFC 9421 credential headers (bound to `writer_did` as
    /// audience) and an HPKE `Accept-Signature` header (targeting `writer_did`'s `#atproto_kem`),
    /// retrying once on KEM key rotation (`InvalidSpaceMac` or HTTP 200 `MacMismatch`) or
    /// `401 CredentialRevoked`.
    #[allow(clippy::too_many_arguments)]
    async fn send_mac_protected_get<T, F>(
        &self,
        space: &SpaceRef,
        writer_did: &Did,
        url: &Url,
        profile: MacProfile,
        max_response_bytes: Option<u64>,
        now_secs: i64,
        mut verify: F,
    ) -> Result<T>
    where
        F: FnMut(&http::Response<Bytes>, &[u8; 32], &str) -> Result<T>,
    {
        let mut kem_refreshed = false;
        let mut refresh_kem_next = false;
        let mut cred_refreshed = false;

        for attempt in 0..3 {
            let do_kem_refresh = refresh_kem_next;
            refresh_kem_next = false;

            let recipient_kem_key = self
                .resolver
                .resolve_kem_key(writer_did, do_kem_refresh)
                .await?;

            let encap = encapsulate_p256(&recipient_kem_key)?;
            let accept_sig = format_accept_signature(profile, &encap.key_share)?;
            let shared_secret = encap.shared_secret;
            let expected_keyid = encap.key_share;

            let cred = self.credentials.credential(space, false, now_secs).await?;
            let nonce = crate::tokens::generate_jti()?;
            let sig_headers = sign_credential_request(
                &cred.jwt,
                &cred.proof_key,
                writer_did.as_str(),
                now_secs,
                Some(&nonce),
            )?;

            let mut headers = HeaderMap::new();
            sig_headers.apply_to_header_map(&mut headers)?;
            headers.insert(
                http::header::HeaderName::from_static("accept-signature"),
                http::HeaderValue::from_str(&accept_sig)
                    .map_err(|e| SpaceError::InvalidAcceptSignature(e.to_string()))?,
            );

            let mut builder = http::Request::builder()
                .method(Method::GET)
                .uri(url.as_str());
            if let Some(h) = builder.headers_mut() {
                *h = headers;
            }
            let req = builder
                .body(Bytes::new())
                .map_err(|e| SpaceError::Transport(e.to_string()))?;

            let mut send_options = SendOptions::new();
            send_options.max_response_bytes = max_response_bytes;
            let resp = send_with_redirects(
                self.transport.as_ref(),
                req,
                &send_options,
                RedirectPolicy::Never,
            )
            .await
            .map_err(|e| SpaceError::Transport(e.to_string()))?;

            if attempt < 2 {
                if !cred_refreshed
                    && self.credentials.evict_credential_if_revoked(
                        &cred,
                        resp.status(),
                        resp.body(),
                    )
                {
                    cred_refreshed = true;
                    continue;
                }
                if !kem_refreshed && is_invalid_space_mac(resp.status(), resp.body()) {
                    kem_refreshed = true;
                    refresh_kem_next = true;
                    continue;
                }
            }

            check_http_status(&resp)?;
            match verify(&resp, &shared_secret, &expected_keyid) {
                Ok(out) => return Ok(out),
                Err(SpaceError::MacMismatch) if attempt < 2 && !kem_refreshed => {
                    kem_refreshed = true;
                    refresh_kem_next = true;
                }
                Err(err) => return Err(err),
            }
        }
        unreachable!("loop exits within 3 attempts")
    }
}

fn check_safe_value_integers(val: &Value) -> Result<()> {
    match val {
        Value::Integer(i) => {
            if !(SAFE_INT_MIN..=SAFE_INT_MAX).contains(i) {
                return Err(SpaceError::UnsafeInteger(i.to_string()));
            }
            Ok(())
        }
        Value::Float(f) => Err(SpaceError::UnsafeInteger(format!("{f:?}"))),
        Value::Array(items) => {
            for item in items {
                check_safe_value_integers(item)?;
            }
            Ok(())
        }
        Value::Object(map) => {
            for v in map.values() {
                check_safe_value_integers(v)?;
            }
            Ok(())
        }
        Value::Null | Value::Bool(_) | Value::String(_) | Value::Bytes(_) | Value::Link(_) => {
            Ok(())
        }
    }
}

#[derive(Deserialize)]
struct WireErr {
    error: Option<String>,
    message: Option<String>,
}

fn is_invalid_space_mac(status: StatusCode, body: &[u8]) -> bool {
    if status != StatusCode::BAD_REQUEST {
        return false;
    }
    serde_json::from_slice::<WireErr>(body)
        .ok()
        .and_then(|e| e.error)
        .as_deref()
        == Some("InvalidSpaceMac")
}

fn check_http_status(resp: &http::Response<Bytes>) -> Result<()> {
    let status = resp.status();
    if status.is_success() {
        return Ok(());
    }
    let parsed = serde_json::from_slice::<WireErr>(resp.body()).ok();
    let error = parsed.as_ref().and_then(|p| p.error.clone());
    let message = parsed.as_ref().and_then(|p| p.message.clone());
    if let Some(err_name) = error {
        return Err(SpaceError::Xrpc {
            status: status.as_u16(),
            error: err_name,
            message,
        });
    }
    Err(SpaceError::HttpStatus {
        status: status.as_u16(),
        error: None,
        message,
    })
}

fn single_optional_header_str<'a>(headers: &'a HeaderMap, name: &str) -> Result<Option<&'a str>> {
    let mut iter = headers.get_all(name).iter();
    let Some(first) = iter.next() else {
        return Ok(None);
    };
    if iter.next().is_some() {
        return Err(SpaceError::MalformedHeader(format!(
            "multiple '{name}' headers present"
        )));
    }
    first
        .to_str()
        .map(Some)
        .map_err(|_| SpaceError::MalformedHeader(format!("non-ASCII '{name}' header")))
}

fn joined_mac_header_str(headers: &HeaderMap, name: &str) -> Result<String> {
    let mut parts = Vec::new();
    for val in headers.get_all(name) {
        let s = val
            .to_str()
            .map_err(|_| SpaceError::MalformedHeader(format!("non-ASCII '{name}' header")))?;
        parts.push(s);
    }
    if parts.is_empty() {
        return Err(SpaceError::MissingHeader(name.to_owned()));
    }
    Ok(parts.join(", "))
}

fn extract_mac_headers(headers: &HeaderMap, profile: MacProfile) -> Result<(&str, String, String)> {
    let primary = single_optional_header_str(headers, profile.response_header())?;
    let fallback = single_optional_header_str(headers, "covered-signature")?;
    let covered_hdr = match (primary, fallback) {
        (Some(_), Some(_)) => {
            return Err(SpaceError::MalformedHeader(format!(
                "both '{}' and 'covered-signature' headers present",
                profile.response_header()
            )));
        }
        (Some(v), None) | (None, Some(v)) => v,
        (None, None) => {
            return Err(SpaceError::MissingHeader(
                profile.response_header().to_owned(),
            ));
        }
    };
    Ok((
        covered_hdr,
        joined_mac_header_str(headers, "signature-input")?,
        joined_mac_header_str(headers, "signature")?,
    ))
}

fn validate_commit_matches_mac(
    commit: &Commit,
    mac: &VerifiedCommitMac,
    expected_space: &SpaceRef,
    expected_repo: &Did,
    expected_keyid: &str,
) -> Result<()> {
    if mac.keyid != expected_keyid {
        return Err(SpaceError::MacMismatch);
    }
    let body_space = parse_space_ref(commit.space.as_str())?;
    if &body_space != expected_space || &mac.space != expected_space {
        return Err(SpaceError::MacMismatch);
    }
    if &commit.repo != expected_repo || &mac.repo != expected_repo {
        return Err(SpaceError::MacMismatch);
    }
    if commit.rev != mac.rev || commit.data.0.as_slice() != mac.data.as_slice() {
        return Err(SpaceError::MacMismatch);
    }
    Ok(())
}

fn parse_space_ref_record(uri: &str) -> Result<SpaceRef> {
    if uri.starts_with("at://") && uri[5..].contains("/space/") {
        return Err(SpaceError::LegacySpaceUriRejected(uri.to_owned()));
    }
    let parsed = petrel_core::AtUri::parse_with_grammar(
        uri,
        petrel_core::syntax::Grammar::RestrictedOrSpace,
    )
    .map_err(|e| SpaceError::InvalidUri(e.to_string()))?;
    parsed
        .space_ref()
        .ok_or_else(|| SpaceError::InvalidUri(format!("not a Nov 24 at:space/ URI: {uri}")))
}

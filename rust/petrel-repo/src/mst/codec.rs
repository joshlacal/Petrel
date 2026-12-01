#[cfg(test)]
use std::collections::BTreeMap;

use petrel_core::{Cid, Value, dagcbor};
use sha2::{Digest as _, Sha256};

use crate::error::MstError;
use crate::mst::tree::MstKeySyntax;
use crate::types::{RepositoryPath, RepositoryReadPolicy};

/// Decoded entry within a raw MST node (`RepositoryMSTNodeEntry`).
#[derive(Debug, Clone, PartialEq, Eq)]
pub struct MstNodeEntry {
    pub prefix_len: usize,
    pub key_suffix: Vec<u8>,
    pub value: Cid,
    pub tree: Option<Cid>,
}

/// Decoded MST node block (`RepositoryMSTNode`).
#[derive(Debug, Clone, PartialEq, Eq)]
pub struct MstNode {
    pub left: Option<Cid>,
    pub entries: Vec<MstNodeEntry>,
}

/// Materialized entry with expanded full UTF-8 key.
#[derive(Debug, Clone, PartialEq, Eq)]
pub struct MstNodeEntryView {
    pub key: String,
    pub value: Cid,
    pub tree: Option<Cid>,
}

/// Materialized MST node with expanded keys.
#[derive(Debug, Clone, PartialEq, Eq)]
pub struct MstNodeView {
    pub left: Option<Cid>,
    pub entries: Vec<MstNodeEntryView>,
}

/// Canonical AT Protocol MST key height (`SHA-256(key)` leading 2-bit zero chunks).
pub fn key_depth(key: &[u8]) -> usize {
    let hash: [u8; 32] = Sha256::digest(key).into();
    let mut zeros_pairs = 0_usize;
    for byte in hash {
        if byte == 0 {
            zeros_pairs += 4;
        } else {
            zeros_pairs += (byte.leading_zeros() as usize) / 2;
            break;
        }
    }
    zeros_pairs
}

/// Shared byte prefix length of two keys.
pub fn common_prefix_len(a: &[u8], b: &[u8]) -> usize {
    a.iter().zip(b.iter()).take_while(|(x, y)| x == y).count()
}

/// Validates an MST key against `syntax`.
pub fn validate_mst_key(key: &str, syntax: MstKeySyntax) -> Result<(), MstError> {
    if key.is_empty() || key.len() > RepositoryPath::MAXIMUM_MST_KEY_BYTES {
        return Err(MstError::InvalidKey(format!(
            "MST key byte length {} out of bounds (1..={})",
            key.len(),
            RepositoryPath::MAXIMUM_MST_KEY_BYTES
        )));
    }
    match syntax {
        MstKeySyntax::StrictAtProto => {
            RepositoryPath::validate_mst_key_fast(key)?;
        }
        MstKeySyntax::TwoSegment => {
            let Some((collection, rkey)) = key.split_once('/') else {
                return Err(MstError::InvalidKey(format!(
                    "MST key must have two '/' segments: {key:?}"
                )));
            };
            if collection.is_empty() || rkey.is_empty() || rkey.contains('/') {
                return Err(MstError::InvalidKey(format!(
                    "MST key must have non-empty collection and rkey without extra '/': {key:?}"
                )));
            }
        }
        MstKeySyntax::PermissiveUtf8 => {}
    }
    Ok(())
}

/// Writes a canonical (minimal-length) CBOR head.
#[inline]
fn write_cbor_head(major: u8, arg: u64, out: &mut Vec<u8>) {
    let major = major << 5;
    let bytes = arg.to_be_bytes();
    if arg < 24 {
        out.push(major | bytes[7]);
    } else if arg <= 0xff {
        out.extend_from_slice(&[major | 0x18, bytes[7]]);
    } else if arg <= 0xffff {
        out.push(major | 0x19);
        out.extend_from_slice(&bytes[6..]);
    } else if arg <= 0xffff_ffff {
        out.push(major | 0x1a);
        out.extend_from_slice(&bytes[4..]);
    } else {
        out.push(major | 0x1b);
        out.extend_from_slice(&bytes);
    }
}

/// Writes a DAG-CBOR link: tag 42 over a byte string of `0x00 || cid bytes`.
#[inline]
fn write_cbor_link(cid: &Cid, out: &mut Vec<u8>) {
    let raw = cid.as_bytes();
    out.extend_from_slice(&[0xd8, 0x2a]);
    write_cbor_head(2, raw.len() as u64 + 1, out);
    out.push(0);
    out.extend_from_slice(raw);
}

#[inline]
fn write_cbor_nullable_link(cid: Option<&Cid>, out: &mut Vec<u8>) {
    match cid {
        Some(cid) => write_cbor_link(cid, out),
        None => out.push(0xf6),
    }
}

/// Encodes expanded entries into a canonical AT Protocol MST node DAG-CBOR block
/// (`{"e": [...], "l": left_or_null}`).
///
/// Writes the canonical DAG-CBOR bytes directly instead of building a
/// [`Value`] tree. Map keys are all one byte long, so canonical order is
/// `"e" < "l"` for the node and `"k" < "p" < "t" < "v"` for each entry.
pub fn encode_mst_node(view: &MstNodeView) -> Result<(Cid, Vec<u8>), MstError> {
    // Per entry: map head + 4 one-byte keys (9) + bytes head (≤3) + p (≤9) + two links (≤ 2 * (4 + cid)).
    let estimate = 8
        + view.left.as_ref().map_or(1, |c| c.as_bytes().len() + 5)
        + view
            .entries
            .iter()
            .map(|e| {
                40 + e.key.len() / 2
                    + e.value.as_bytes().len()
                    + e.tree.as_ref().map_or(0, |c| c.as_bytes().len())
            })
            .sum::<usize>();
    let mut out = Vec::with_capacity(estimate);
    out.extend_from_slice(&[0xa2, 0x61, b'e']);
    write_cbor_head(4, view.entries.len() as u64, &mut out);

    let mut prev_bytes: &[u8] = &[];
    for entry in &view.entries {
        let key_bytes = entry.key.as_bytes();
        if !prev_bytes.is_empty() && key_bytes <= prev_bytes {
            return Err(MstError::KeyOrderViolation {
                previous: String::from_utf8_lossy(prev_bytes).into_owned(),
                next: entry.key.clone(),
            });
        }
        let prefix_len = common_prefix_len(prev_bytes, key_bytes);
        let suffix = &key_bytes[prefix_len..];
        prev_bytes = key_bytes;
        let prefix_len_u64 = i64::try_from(prefix_len)
            .ok()
            .and_then(|p| u64::try_from(p).ok())
            .ok_or_else(|| MstError::InvalidNode("MST prefix length exceeds i64::MAX".into()))?;

        out.extend_from_slice(&[0xa4, 0x61, b'k']);
        write_cbor_head(2, suffix.len() as u64, &mut out);
        out.extend_from_slice(suffix);
        out.extend_from_slice(&[0x61, b'p']);
        write_cbor_head(0, prefix_len_u64, &mut out);
        out.extend_from_slice(&[0x61, b't']);
        write_cbor_nullable_link(entry.tree.as_ref(), &mut out);
        out.extend_from_slice(&[0x61, b'v']);
        write_cbor_link(&entry.value, &mut out);
    }

    out.extend_from_slice(&[0x61, b'l']);
    write_cbor_nullable_link(view.left.as_ref(), &mut out);
    let cid = Cid::for_dag_cbor(&out);
    Ok((cid, out))
}

/// Reference implementation of [`encode_mst_node`] via a [`Value`] tree, kept
/// for differential testing of the direct writer.
#[cfg(test)]
pub(crate) fn encode_mst_node_reference(view: &MstNodeView) -> Result<(Cid, Vec<u8>), MstError> {
    let mut encoded_entries = Vec::with_capacity(view.entries.len());
    let mut prev_bytes: Vec<u8> = Vec::new();
    for entry in &view.entries {
        let key_bytes = entry.key.as_bytes();
        if !prev_bytes.is_empty() && key_bytes <= prev_bytes.as_slice() {
            return Err(MstError::KeyOrderViolation {
                previous: String::from_utf8_lossy(&prev_bytes).into_owned(),
                next: entry.key.clone(),
            });
        }
        let prefix_len = common_prefix_len(&prev_bytes, key_bytes);
        let suffix = key_bytes[prefix_len..].to_vec();
        prev_bytes = key_bytes.to_vec();

        let prefix_len_i64 = i64::try_from(prefix_len)
            .map_err(|_| MstError::InvalidNode("MST prefix length exceeds i64::MAX".into()))?;
        let mut map = BTreeMap::new();
        map.insert("k".to_owned(), Value::Bytes(suffix));
        map.insert("p".to_owned(), Value::Integer(prefix_len_i64));
        map.insert(
            "t".to_owned(),
            match &entry.tree {
                Some(cid) => Value::Link(cid.clone()),
                None => Value::Null,
            },
        );
        map.insert("v".to_owned(), Value::Link(entry.value.clone()));
        encoded_entries.push(Value::Object(map.into()));
    }

    let mut root_map = BTreeMap::new();
    root_map.insert("e".to_owned(), Value::Array(encoded_entries));
    root_map.insert(
        "l".to_owned(),
        match &view.left {
            Some(cid) => Value::Link(cid.clone()),
            None => Value::Null,
        },
    );
    let bytes = dagcbor::encode(&Value::Object(root_map.into()));
    let cid = Cid::for_dag_cbor(&bytes);
    Ok((cid, bytes))
}

/// Decodes and structurally validates an MST node block under `syntax` and `policy`.
#[allow(clippy::too_many_lines)]
pub fn decode_mst_node(
    bytes: &[u8],
    syntax: MstKeySyntax,
    policy: &RepositoryReadPolicy,
    require_canonical_prefix: bool,
) -> Result<MstNodeView, MstError> {
    if let Some(res) = try_decode_mst_node_fast(bytes, syntax, *policy, require_canonical_prefix) {
        return res;
    }
    decode_mst_node_via_value(bytes, syntax, *policy, require_canonical_prefix)
}

#[inline]
fn cbor_head(bytes: &[u8], pos: &mut usize) -> Option<(u8, u64)> {
    let &first = bytes.get(*pos)?;
    *pos += 1;
    let (major, info) = (first >> 5, first & 0x1f);
    if major == 7 {
        return Some((major, u64::from(info)));
    }
    let arg = match info {
        0..=23 => u64::from(info),
        24..=27 => {
            let width = 1_usize << (info - 24);
            let end = pos.checked_add(width)?;
            let slice = bytes.get(*pos..end)?;
            *pos = end;
            let mut buf = [0_u8; 8];
            buf[8 - width..].copy_from_slice(slice);
            let arg = u64::from_be_bytes(buf);
            let minimum = match info {
                24 => 24,
                25 => 0x100,
                26 => 0x1_0000,
                _ => 0x1_0000_0000,
            };
            if arg < minimum {
                return None;
            }
            arg
        }
        _ => return None,
    };
    Some((major, arg))
}

#[inline]
fn cbor_bytes<'a>(bytes: &'a [u8], pos: &mut usize) -> Option<&'a [u8]> {
    let (major, arg) = cbor_head(bytes, pos)?;
    if major != 2 {
        return None;
    }
    let len = usize::try_from(arg).ok()?;
    let end = pos.checked_add(len)?;
    let slice = bytes.get(*pos..end)?;
    *pos = end;
    Some(slice)
}

#[inline]
fn cbor_link(bytes: &[u8], pos: &mut usize) -> Option<Cid> {
    if bytes.get(*pos..pos.checked_add(2)?)? != [0xd8, 0x2a] {
        return None;
    }
    *pos += 2;
    let raw = cbor_bytes(bytes, pos)?;
    let [0, cid_bytes @ ..] = raw else {
        return None;
    };
    if cid_bytes.is_empty() {
        return None;
    }
    Cid::from_bytes(cid_bytes).ok()
}

enum NullableLink {
    Null,
    Link(Cid),
}

impl NullableLink {
    #[inline]
    fn into_option(self) -> Option<Cid> {
        match self {
            Self::Null => None,
            Self::Link(cid) => Some(cid),
        }
    }
}

#[inline]
fn cbor_nullable_link(bytes: &[u8], pos: &mut usize) -> Option<NullableLink> {
    if bytes.get(*pos) == Some(&0xf6) {
        *pos += 1;
        return Some(NullableLink::Null);
    }
    cbor_link(bytes, pos).map(NullableLink::Link)
}

#[allow(clippy::too_many_lines)]
fn try_decode_mst_node_fast(
    bytes: &[u8],
    syntax: MstKeySyntax,
    policy: RepositoryReadPolicy,
    require_canonical_prefix: bool,
) -> Option<Result<MstNodeView, MstError>> {
    // Canonical DAG-CBOR MST node: `{"e": [...], "l": null | link}` -> starts with `0xa2, 0x61, b'e'`.
    if bytes.get(..3)? != [0xa2, 0x61, b'e'] {
        return None;
    }
    let mut pos = 3_usize;
    let (arr_major, entry_count_u64) = cbor_head(bytes, &mut pos)?;
    if arr_major != 4 {
        return None;
    }
    let entry_count = usize::try_from(entry_count_u64).ok()?;
    if entry_count > dagcbor::Limits::REPOSITORY_BLOCK.max_container_elements
        || entry_count.checked_mul(8)? > bytes.len() - pos
    {
        return None;
    }
    // Check total node budget against `Limits::REPOSITORY_BLOCK` (root map + "e" + array + "l" + link/null = 5 + 9 * entry_count).
    let total_nodes = 5_usize.checked_add(entry_count.checked_mul(9)?)?;
    if total_nodes > dagcbor::Limits::REPOSITORY_BLOCK.max_nodes {
        return None;
    }

    let mut raw_entries: Vec<(usize, &[u8], Cid, Option<Cid>)> =
        Vec::with_capacity(entry_count.min(64));
    for _ in 0..entry_count {
        // Canonical entry map: `0xa4`, key `"k"` (`0x61, b'k'`), bytes, key `"p"`, uint, key `"t"`, null|link, key `"v"`, link.
        if bytes.get(pos..pos.checked_add(3)?)? != [0xa4, 0x61, b'k'] {
            return None;
        }
        pos += 3;
        let suffix = cbor_bytes(bytes, &mut pos)?;

        if bytes.get(pos..pos.checked_add(2)?)? != [0x61, b'p'] {
            return None;
        }
        pos += 2;
        let (p_major, p_arg) = cbor_head(bytes, &mut pos)?;
        if p_major != 0 || i64::try_from(p_arg).is_err() {
            return None;
        }
        let prefix_len = usize::try_from(p_arg).ok()?;

        if bytes.get(pos..pos.checked_add(2)?)? != [0x61, b't'] {
            return None;
        }
        pos += 2;
        let tree = cbor_nullable_link(bytes, &mut pos)?.into_option();

        if bytes.get(pos..pos.checked_add(2)?)? != [0x61, b'v'] {
            return None;
        }
        pos += 2;
        let value = cbor_link(bytes, &mut pos)?;

        raw_entries.push((prefix_len, suffix, value, tree));
    }

    if bytes.get(pos..pos.checked_add(2)?)? != [0x61, b'l'] {
        return None;
    }
    pos += 2;
    let left = cbor_nullable_link(bytes, &mut pos)?.into_option();
    if pos != bytes.len() {
        return None;
    }

    // All CBOR framing is verified canonical. Run exact MST domain validation.
    Some((|| {
        if let Some(ref cid) = left
            && cid.blessed_kind() != Some(petrel_core::cid::BlessedKind::DagCbor)
        {
            return Err(MstError::UnblessedLink(cid.to_string()));
        }

        let mut entries: Vec<MstNodeEntryView> = Vec::with_capacity(raw_entries.len());
        for (prefix_len, suffix, value, tree) in raw_entries {
            let prev_bytes = entries
                .last()
                .map_or(&[][..], |prev: &MstNodeEntryView| prev.key.as_bytes());
            if prefix_len > prev_bytes.len() {
                return Err(MstError::InvalidNode(format!(
                    "MST prefix length {prefix_len} exceeds previous key length {}",
                    prev_bytes.len()
                )));
            }
            let full_len = prefix_len.saturating_add(suffix.len());
            if full_len == 0 || full_len > RepositoryPath::MAXIMUM_MST_KEY_BYTES {
                return Err(MstError::InvalidKey(format!(
                    "MST key byte length {full_len} out of bounds (1..={})",
                    RepositoryPath::MAXIMUM_MST_KEY_BYTES
                )));
            }
            let mut full_bytes = Vec::with_capacity(full_len);
            full_bytes.extend_from_slice(&prev_bytes[..prefix_len]);
            full_bytes.extend_from_slice(suffix);

            if require_canonical_prefix && prefix_len != common_prefix_len(prev_bytes, &full_bytes)
            {
                return Err(MstError::NonCanonical(format!(
                    "non-canonical MST prefix length {prefix_len} (expected {})",
                    common_prefix_len(prev_bytes, &full_bytes)
                )));
            }

            let key = String::from_utf8(full_bytes)
                .map_err(|_| MstError::InvalidKey("MST key is not valid UTF-8".into()))?;
            validate_mst_key(&key, syntax)?;

            if let Some(prev) = entries.last()
                && key.as_str() <= prev.key.as_str()
            {
                return Err(MstError::KeyOrderViolation {
                    previous: prev.key.clone(),
                    next: key,
                });
            }

            if policy.requires_blessed_record_links_in_mst
                && value.blessed_kind() != Some(petrel_core::cid::BlessedKind::DagCbor)
            {
                return Err(MstError::UnblessedLink(value.to_string()));
            }
            if let Some(ref cid) = tree
                && cid.blessed_kind() != Some(petrel_core::cid::BlessedKind::DagCbor)
            {
                return Err(MstError::UnblessedLink(cid.to_string()));
            }

            entries.push(MstNodeEntryView { key, value, tree });
        }

        Ok(MstNodeView { left, entries })
    })())
}

#[allow(clippy::too_many_lines)]
fn decode_mst_node_via_value(
    bytes: &[u8],
    syntax: MstKeySyntax,
    policy: RepositoryReadPolicy,
    require_canonical_prefix: bool,
) -> Result<MstNodeView, MstError> {
    let val = dagcbor::decode_with(bytes, dagcbor::Limits::REPOSITORY_BLOCK)
        .map_err(|err| MstError::InvalidNode(err.to_string()))?;
    let Value::Object(map) = val else {
        return Err(MstError::InvalidNode("MST node must be a map".into()));
    };
    if map.len() != 2 || !map.contains_key("e") || !map.contains_key("l") {
        return Err(MstError::InvalidNode(
            "MST node map must contain exact keys 'e' and 'l'".into(),
        ));
    }

    let left = match map.get("l") {
        Some(Value::Null) => None,
        Some(Value::Link(cid)) => {
            if cid.blessed_kind() != Some(petrel_core::cid::BlessedKind::DagCbor) {
                return Err(MstError::UnblessedLink(cid.to_string()));
            }
            Some(cid.clone())
        }
        _ => {
            return Err(MstError::InvalidNode(
                "MST node 'l' must be link or null".into(),
            ));
        }
    };

    let Some(Value::Array(raw_entries)) = map.get("e") else {
        return Err(MstError::InvalidNode(
            "MST node 'e' must be an array".into(),
        ));
    };

    let mut entries = Vec::with_capacity(raw_entries.len());
    let mut prev_bytes: Vec<u8> = Vec::new();
    let mut prev_key: Option<String> = None;

    for raw_entry in raw_entries {
        let Value::Object(entry_map) = raw_entry else {
            return Err(MstError::InvalidNode("MST entry must be a map".into()));
        };
        if entry_map.len() != 4
            || !entry_map.contains_key("k")
            || !entry_map.contains_key("p")
            || !entry_map.contains_key("t")
            || !entry_map.contains_key("v")
        {
            return Err(MstError::InvalidNode(
                "MST entry must contain exact keys 'k', 'p', 't', 'v'".into(),
            ));
        }

        let prefix_len = match entry_map.get("p") {
            Some(Value::Integer(p)) if *p >= 0 => usize::try_from(*p)
                .map_err(|_| MstError::InvalidNode("MST 'p' integer overflow".into()))?,
            _ => {
                return Err(MstError::InvalidNode(
                    "MST entry 'p' must be a non-negative integer".into(),
                ));
            }
        };
        if prefix_len > prev_bytes.len() {
            return Err(MstError::InvalidNode(format!(
                "MST prefix length {prefix_len} exceeds previous key length {}",
                prev_bytes.len()
            )));
        }

        let Some(Value::Bytes(suffix)) = entry_map.get("k") else {
            return Err(MstError::InvalidNode(
                "MST entry 'k' must be a byte string".into(),
            ));
        };
        let full_len = prefix_len.saturating_add(suffix.len());
        if full_len == 0 || full_len > RepositoryPath::MAXIMUM_MST_KEY_BYTES {
            return Err(MstError::InvalidKey(format!(
                "MST key byte length {full_len} out of bounds (1..={})",
                RepositoryPath::MAXIMUM_MST_KEY_BYTES
            )));
        }
        let mut full_bytes = Vec::with_capacity(full_len);
        full_bytes.extend_from_slice(&prev_bytes[..prefix_len]);
        full_bytes.extend_from_slice(suffix);

        if require_canonical_prefix && prefix_len != common_prefix_len(&prev_bytes, &full_bytes) {
            return Err(MstError::NonCanonical(format!(
                "non-canonical MST prefix length {prefix_len} (expected {})",
                common_prefix_len(&prev_bytes, &full_bytes)
            )));
        }

        let key = String::from_utf8(full_bytes.clone())
            .map_err(|_| MstError::InvalidKey("MST key is not valid UTF-8".into()))?;
        validate_mst_key(&key, syntax)?;

        if let Some(prev) = &prev_key
            && &key <= prev
        {
            return Err(MstError::KeyOrderViolation {
                previous: prev.clone(),
                next: key,
            });
        }

        let value = match entry_map.get("v") {
            Some(Value::Link(cid)) => {
                if policy.requires_blessed_record_links_in_mst
                    && cid.blessed_kind() != Some(petrel_core::cid::BlessedKind::DagCbor)
                {
                    return Err(MstError::UnblessedLink(cid.to_string()));
                }
                cid.clone()
            }
            _ => {
                return Err(MstError::InvalidNode(
                    "MST entry 'v' must be a CID link".into(),
                ));
            }
        };

        let tree = match entry_map.get("t") {
            Some(Value::Null) => None,
            Some(Value::Link(cid)) => {
                if cid.blessed_kind() != Some(petrel_core::cid::BlessedKind::DagCbor) {
                    return Err(MstError::UnblessedLink(cid.to_string()));
                }
                Some(cid.clone())
            }
            _ => {
                return Err(MstError::InvalidNode(
                    "MST entry 't' must be link or null".into(),
                ));
            }
        };

        prev_bytes = full_bytes;
        prev_key = Some(key.clone());
        entries.push(MstNodeEntryView { key, value, tree });
    }

    Ok(MstNodeView { left, entries })
}

#[cfg(test)]
mod tests {
    use super::*;
    use crate::car::CARReader;
    use crate::mst::tree::{MstOptions, build_mst_from_entries};

    /// Deterministic xorshift64* generator.
    struct Rng(u64);

    impl Rng {
        fn next_u64(&mut self) -> u64 {
            let mut x = self.0;
            x ^= x >> 12;
            x ^= x << 25;
            x ^= x >> 27;
            self.0 = x;
            x.wrapping_mul(0x2545_F491_4F6C_DD1D)
        }

        fn below(&mut self, n: usize) -> usize {
            usize::try_from(self.next_u64() % n as u64).unwrap()
        }

        fn chance(&mut self, num: usize, den: usize) -> bool {
            self.below(den) < num
        }
    }

    fn assert_same(view: &MstNodeView) -> usize {
        let fast = encode_mst_node(view);
        let reference = encode_mst_node_reference(view);
        match (&fast, &reference) {
            (Ok((fast_cid, fast_bytes)), Ok((ref_cid, ref_bytes))) => {
                assert_eq!(fast_bytes, ref_bytes, "bytes differ for {view:?}");
                assert_eq!(fast_cid, ref_cid);
                1
            }
            (Err(a), Err(b)) => {
                assert_eq!(format!("{a:?}"), format!("{b:?}"));
                0
            }
            _ => panic!("encoder disagreement: {fast:?} vs {reference:?}"),
        }
    }

    fn random_cid(rng: &mut Rng) -> Cid {
        let len = rng.below(48);
        let data: Vec<u8> = (0..len).map(|_| rng.next_u64().to_le_bytes()[0]).collect();
        if rng.chance(1, 8) {
            Cid::for_raw(&data)
        } else {
            Cid::for_dag_cbor(&data)
        }
    }

    fn random_key(rng: &mut Rng, base: &str) -> String {
        const ALPHABET: &[char] = &['a', 'b', 'z', '0', '9', '.', '/', '_', '~', 'é', '😀'];
        let mut key = String::new();
        // Long shared prefixes: reuse a prefix of the previous key.
        if !base.is_empty() && rng.chance(3, 4) {
            let mut cut = rng.below(base.len() + 1);
            while !base.is_char_boundary(cut) {
                cut -= 1;
            }
            key.push_str(&base[..cut]);
        }
        let extra = match rng.below(10) {
            0 => 30 + rng.below(300),
            1 => 256 + rng.below(40),
            _ => 1 + rng.below(20),
        };
        for _ in 0..extra {
            key.push(ALPHABET[rng.below(ALPHABET.len())]);
        }
        key
    }

    fn random_view(rng: &mut Rng) -> MstNodeView {
        let count = match rng.below(6) {
            0 => 0,
            1 => 24 + rng.below(16),
            _ => 1 + rng.below(12),
        };
        let mut keys: Vec<String> = Vec::with_capacity(count);
        let mut base = String::new();
        for _ in 0..count {
            let key = random_key(rng, &base);
            base.clone_from(&key);
            keys.push(key);
        }
        keys.sort();
        keys.dedup();
        // Occasionally break ordering to exercise the error path.
        if keys.len() > 1 && rng.chance(1, 20) {
            let i = rng.below(keys.len() - 1);
            keys.swap(i, i + 1);
        }
        let entries = keys
            .into_iter()
            .map(|key| MstNodeEntryView {
                key,
                value: random_cid(rng),
                tree: rng.chance(1, 2).then(|| random_cid(rng)),
            })
            .collect();
        MstNodeView {
            left: rng.chance(1, 2).then(|| random_cid(rng)),
            entries,
        }
    }

    #[test]
    fn direct_encoder_matches_value_tree_reference_on_random_nodes() {
        let mut rng = Rng(0x00d1_ffe7_e571_0001);
        let mut ok = 0_usize;
        let cases = 4_000;
        for _ in 0..cases {
            ok += assert_same(&random_view(&mut rng));
        }
        // Both successful encodes and error paths must be covered.
        assert!(ok > cases / 2 && ok < cases, "ok={ok}");
    }

    #[test]
    fn direct_encoder_matches_reference_on_edge_nodes() {
        let cid = Cid::for_dag_cbor(b"x");
        let entry = |key: &str, tree: Option<Cid>| MstNodeEntryView {
            key: key.to_owned(),
            value: cid.clone(),
            tree,
        };
        let views = [
            MstNodeView {
                left: None,
                entries: vec![],
            },
            MstNodeView {
                left: Some(cid.clone()),
                entries: vec![],
            },
            MstNodeView {
                left: None,
                entries: vec![entry("a", None)],
            },
            MstNodeView {
                left: Some(cid.clone()),
                entries: vec![entry("a", Some(cid.clone()))],
            },
            // Empty first key followed by an equal empty key: legacy accepts this.
            MstNodeView {
                left: None,
                entries: vec![entry("", None), entry("", None)],
            },
            MstNodeView {
                left: None,
                entries: vec![entry("b", None), entry("a", None)],
            },
            MstNodeView {
                left: None,
                entries: vec![entry("a", None), entry("a", None)],
            },
            MstNodeView {
                left: None,
                entries: vec![
                    entry(&"x".repeat(300), None),
                    entry(&format!("{}y", "x".repeat(299)), None),
                ],
            },
            MstNodeView {
                left: None,
                entries: (0..30).map(|i| entry(&format!("k{i:03}"), None)).collect(),
            },
        ];
        for view in &views {
            assert_same(view);
        }
    }

    #[test]
    fn direct_encoder_reproduces_fixture_nodes() {
        let mut checked = 0_usize;
        // Every MST node of the real-repo fixture re-encodes to its exact bytes and CID.
        let car = include_bytes!("../../../../Tests/PetrelRepoTests/Vectors/real-repo/repo.car");
        let reader = CARReader::parse(car).unwrap();
        for (cid, bytes) in &reader.blocks {
            let Ok(view) = decode_mst_node(
                bytes,
                MstKeySyntax::StrictAtProto,
                &RepositoryReadPolicy::strict(),
                true,
            ) else {
                continue;
            };
            let (fast_cid, fast_bytes) = encode_mst_node(&view).unwrap();
            assert_eq!(&fast_bytes, bytes);
            assert_eq!(&fast_cid, cid);
            assert_same(&view);
            checked += 1;
        }
        assert!(checked > 10, "checked={checked}");

        // Bulk-built tree over the interop example keys.
        let keys = include_str!("../../../../Tests/PetrelRepoTests/Vectors/mst/example_keys.txt");
        let value = Cid::for_dag_cbor(b"leaf");
        let entries = keys
            .lines()
            .filter(|l| !l.is_empty())
            .map(|k| (k.to_owned(), value.clone()));
        let options = MstOptions {
            key_syntax: MstKeySyntax::TwoSegment,
            ..MstOptions::default()
        };
        let (_, blocks) = build_mst_from_entries(entries, options).unwrap();
        for block in &blocks {
            let view = decode_mst_node(
                &block.bytes,
                MstKeySyntax::TwoSegment,
                &RepositoryReadPolicy::strict(),
                true,
            )
            .unwrap();
            assert_same(&view);
            assert_eq!(encode_mst_node(&view).unwrap().1, block.bytes);
            checked += 1;
        }
        assert!(checked > 20);
    }
}

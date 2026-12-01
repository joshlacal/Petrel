//! Streaming fast path for the typed frame decoders.
//!
//! [`try_decode`] reads the header and body straight from the frame bytes
//! through `petrel_core::dagcbor::Deserializer` (the same canonical DAG-CBOR
//! rules as `dagcbor::decode_prefix_with` / `decode_with`, under the tighter
//! resource bounds of [`fast_limits`]) into a borrowed tree: strings, keys and the `blocks`
//! payload stay slices of the frame until the event is built, links are read
//! from their binary form, and no `BTreeMap`, owned key or `Value` is made.
//!
//! It answers only when the frame is a well-formed `op: 1` event of a known
//! type that decodes successfully; then the generic path
//! (`RelayFrameDecoder::parse` + `decode_parsed`) would return the same
//! event. Anything else (an error anywhere, `op: -1`, an unknown `op` or `t`,
//! a DRISL float, a non-ASCII map key whose Unicode-collision check the
//! generic path owns, a literal `$link`/`$bytes` key) returns `None`, and the
//! caller runs the generic path, so every refusal and every ignored frame is
//! exactly what it was.
//!
//! The generic path also bounds resources: at most 128 entries in any map,
//! 10,000 CBOR nodes in the whole frame (header and body together) and 64
//! levels of nesting. The fast path never accepts what those bounds refuse:
//! it refuses a larger map itself, and reads the header and the body under
//! [`fast_limits`], whose budgets stay inside the generic ones even when both
//! items use theirs in full. A frame past the fast bounds is not an error
//! here; it takes the generic path, which decides it.

use petrel_core::dagcbor::{Deserializer, LINK_NEWTYPE, Limits};
use petrel_core::{Cid, Did, Nsid, RecordKey, Tid};
use serde::de::{self, DeserializeSeed, MapAccess, SeqAccess, Visitor};

use super::{RelayFrame, RelayFrameDecodingMode};
use crate::limits::FirehoseFrameLimits;
use crate::types::{
    RelayAccountEvent, RelayCommitEvent, RelayEvent, RelayIdentityEvent, RelayInfoEvent,
    RelayRepoAction, RelayRepoOp, RelaySyncEvent, validate_relay_sequence,
};

/// A borrowed data-model value.
#[derive(Debug)]
enum Fast<'de> {
    Null,
    Bool(bool),
    Int(i64),
    Str(&'de str),
    Bytes(&'de [u8]),
    Link(Cid),
    Array(Vec<Fast<'de>>),
    Map(FastMap<'de>),
}

/// Entries in canonical key order; keys are unique (the decoder refuses
/// repeats).
type FastMap<'de> = Vec<(&'de str, Fast<'de>)>;

fn get<'a, 'de>(map: &'a FastMap<'de>, key: &str) -> Option<&'a Fast<'de>> {
    map.iter().find(|(k, _)| *k == key).map(|(_, v)| v)
}

struct FastSeed;

impl<'de> DeserializeSeed<'de> for FastSeed {
    type Value = Fast<'de>;

    fn deserialize<D: de::Deserializer<'de>>(self, deserializer: D) -> Result<Fast<'de>, D::Error> {
        deserializer.deserialize_newtype_struct(LINK_NEWTYPE, FastVisitor)
    }
}

struct FastVisitor;

impl<'de> Visitor<'de> for FastVisitor {
    type Value = Fast<'de>;

    fn expecting(&self, f: &mut std::fmt::Formatter<'_>) -> std::fmt::Result {
        f.write_str("a DAG-CBOR value")
    }

    fn visit_bool<E: de::Error>(self, v: bool) -> Result<Fast<'de>, E> {
        Ok(Fast::Bool(v))
    }

    fn visit_i64<E: de::Error>(self, v: i64) -> Result<Fast<'de>, E> {
        Ok(Fast::Int(v))
    }

    fn visit_u64<E: de::Error>(self, v: u64) -> Result<Fast<'de>, E> {
        i64::try_from(v)
            .map(Fast::Int)
            .map_err(|_| E::custom("integer out of range"))
    }

    fn visit_borrowed_str<E: de::Error>(self, v: &'de str) -> Result<Fast<'de>, E> {
        Ok(Fast::Str(v))
    }

    fn visit_borrowed_bytes<E: de::Error>(self, v: &'de [u8]) -> Result<Fast<'de>, E> {
        Ok(Fast::Bytes(v))
    }

    fn visit_unit<E: de::Error>(self) -> Result<Fast<'de>, E> {
        Ok(Fast::Null)
    }

    fn visit_newtype_struct<D: de::Deserializer<'de>>(
        self,
        deserializer: D,
    ) -> Result<Fast<'de>, D::Error> {
        deserializer.deserialize_bytes(LinkVisitor)
    }

    fn visit_seq<A: SeqAccess<'de>>(self, mut seq: A) -> Result<Fast<'de>, A::Error> {
        let mut items = Vec::with_capacity(seq.size_hint().unwrap_or(0).min(64));
        while let Some(item) = seq.next_element_seed(FastSeed)? {
            items.push(item);
        }
        Ok(Fast::Array(items))
    }

    fn visit_map<A: MapAccess<'de>>(self, mut access: A) -> Result<Fast<'de>, A::Error> {
        let mut entries = Vec::with_capacity(access.size_hint().unwrap_or(0).min(64));
        while let Some(key) = access.next_key::<&'de str>()? {
            if entries.len() >= MAX_MAP_ENTRIES {
                return Err(de::Error::custom("map exceeds the firehose entry limit"));
            }
            // The generic path owns the NFD key-collision check; it can only
            // fire on a non-ASCII key.
            if !key.is_ascii() {
                return Err(de::Error::custom("non-ASCII map key"));
            }
            entries.push((key, access.next_value_seed(FastSeed)?));
        }
        Ok(Fast::Map(entries))
    }
}

struct LinkVisitor;

impl<'de> Visitor<'de> for LinkVisitor {
    type Value = Fast<'de>;

    fn expecting(&self, f: &mut std::fmt::Formatter<'_>) -> std::fmt::Result {
        f.write_str("binary CID bytes")
    }

    fn visit_borrowed_bytes<E: de::Error>(self, v: &'de [u8]) -> Result<Fast<'de>, E> {
        Cid::from_bytes(v).map(Fast::Link).map_err(E::custom)
    }
}

/// Entry limit of every map in a frame, as enforced by the generic reader.
const MAX_MAP_ENTRIES: usize = 128;

/// Limits for one item (the header or the body) on the fast path.
///
/// Both readers count one node per value. The generic reader shares one
/// budget of [`FirehoseFrameLimits::MAXIMUM_AGGREGATE_NODES`] between the
/// header and the body, so each item gets less than half of it here. Depth is
/// capped at half the generic limit, which keeps clear of any difference in
/// how the two readers count levels. A full 200-operation commit uses about
/// 2,000 nodes and four levels.
fn fast_limits() -> Limits {
    let mut limits = Limits::STANDARD;
    limits.max_depth = FirehoseFrameLimits::MAXIMUM_DEPTH / 2;
    limits.max_nodes = FirehoseFrameLimits::MAXIMUM_AGGREGATE_NODES * 2 / 5;
    limits.max_container_elements = limits.max_nodes;
    limits
}

fn read_item(bytes: &[u8]) -> Option<(Fast<'_>, &[u8])> {
    let mut deserializer = Deserializer::new_native(bytes, fast_limits()).ok()?;
    let item = FastSeed.deserialize(&mut deserializer).ok()?;
    Some((item, deserializer.remainder()))
}

/// Decodes a typed event without building `Value`s, or `None` to defer to the
/// generic path. See the module docs.
pub(super) fn try_decode(frame: &[u8], mode: RelayFrameDecodingMode) -> Option<RelayFrame> {
    if frame.is_empty() || frame.len() > FirehoseFrameLimits::MAXIMUM_FRAME_BYTES {
        return None;
    }
    let strict = mode == RelayFrameDecodingMode::Strict;
    let (Fast::Map(header), body_bytes) = read_item(frame)? else {
        return None;
    };
    if body_bytes.is_empty() {
        return None;
    }
    let Some(Fast::Int(1)) = get(&header, "op") else {
        return None;
    };
    let Some(&Fast::Str(event_type)) = get(&header, "t") else {
        return None;
    };
    // `op` and `t` are present, so two entries means exactly those keys.
    if event_type.is_empty() || (strict && header.len() != 2) {
        return None;
    }
    let (Fast::Map(body), []) = read_item(body_bytes)? else {
        return None;
    };
    let event = match event_type {
        "#commit" => RelayEvent::Commit(commit(&body, strict)?),
        "#identity" => RelayEvent::Identity(identity(&body, strict)?),
        "#account" => RelayEvent::Account(account(&body, strict)?),
        "#sync" => RelayEvent::Sync(sync(&body, strict)?),
        "#info" => RelayEvent::Info(info(&body, strict)?),
        _ => return None,
    };
    Some(RelayFrame::Event(event))
}

// The helpers below mirror `require_keys`, `required_text`, ... in the parent
// module over `FastMap`, answering `None` where those return an error.

fn has_keys(map: &FastMap<'_>, required: &[&str], optional: &[&str], exact: bool) -> bool {
    required.iter().all(|key| get(map, key).is_some())
        && (!exact
            || map
                .iter()
                .all(|(key, _)| required.contains(key) || optional.contains(key)))
}

fn text<'de>(map: &FastMap<'de>, key: &str) -> Option<&'de str> {
    match get(map, key) {
        Some(&Fast::Str(s)) if !s.is_empty() => Some(s),
        _ => None,
    }
}

/// `Err(())` is a refusal; `Ok(None)` an absent or null field.
fn optional_text(map: &FastMap<'_>, key: &str) -> Result<Option<String>, ()> {
    match get(map, key) {
        None | Some(Fast::Null) => Ok(None),
        Some(&Fast::Str(s)) if !s.is_empty() => Ok(Some(s.to_owned())),
        _ => Err(()),
    }
}

fn sequence(map: &FastMap<'_>) -> Option<i64> {
    let Some(&Fast::Int(seq)) = get(map, "seq") else {
        return None;
    };
    validate_relay_sequence(seq).ok()
}

fn did(map: &FastMap<'_>, key: &str) -> Option<String> {
    let text = text(map, key)?;
    Did::parse(text).ok()?;
    Some(text.to_owned())
}

fn rev(map: &FastMap<'_>, key: &str) -> Option<String> {
    let text = text(map, key)?;
    Tid::parse(text).ok()?;
    Some(text.to_owned())
}

fn repo_cid(value: Option<&Fast<'_>>) -> Option<Cid> {
    let Some(Fast::Link(cid)) = value else {
        return None;
    };
    (cid.blessed_kind() == Some(petrel_core::cid::BlessedKind::DagCbor)).then(|| cid.clone())
}

fn identity(body: &FastMap<'_>, strict: bool) -> Option<RelayIdentityEvent> {
    if !has_keys(body, &["seq", "did", "time"], &["handle"], strict) {
        return None;
    }
    Some(RelayIdentityEvent {
        seq: sequence(body)?,
        did: did(body, "did")?,
        time: text(body, "time")?.to_owned(),
        handle: optional_text(body, "handle").ok()?,
    })
}

fn account(body: &FastMap<'_>, strict: bool) -> Option<RelayAccountEvent> {
    if !has_keys(body, &["seq", "did", "time", "active"], &["status"], strict) {
        return None;
    }
    let Some(&Fast::Bool(active)) = get(body, "active") else {
        return None;
    };
    let status = optional_text(body, "status").ok()?;
    if strict {
        const ALLOWED: &[&str] = &[
            "deactivated",
            "suspended",
            "takendown",
            "desynchronized",
            "throttled",
            "deleted",
        ];
        let valid_pair = active == status.is_none();
        let valid_status = status.as_deref().is_none_or(|s| ALLOWED.contains(&s));
        if !valid_pair || !valid_status {
            return None;
        }
    }
    Some(RelayAccountEvent {
        seq: sequence(body)?,
        did: did(body, "did")?,
        time: text(body, "time")?.to_owned(),
        active,
        status,
    })
}

fn sync(body: &FastMap<'_>, strict: bool) -> Option<RelaySyncEvent> {
    if !has_keys(body, &["seq", "did", "blocks", "rev", "time"], &[], strict) {
        return None;
    }
    let Some(&Fast::Bytes(blocks)) = get(body, "blocks") else {
        return None;
    };
    if blocks.len() > FirehoseFrameLimits::MAXIMUM_SYNC_BLOCKS_BYTES {
        return None;
    }
    Some(RelaySyncEvent {
        seq: sequence(body)?,
        did: did(body, "did")?,
        rev: rev(body, "rev")?,
        time: text(body, "time")?.to_owned(),
        blocks: blocks.to_vec(),
    })
}

fn info(body: &FastMap<'_>, strict: bool) -> Option<RelayInfoEvent> {
    if !has_keys(body, &["name"], &["message"], strict) {
        return None;
    }
    Some(RelayInfoEvent {
        name: text(body, "name")?.to_owned(),
        message: optional_text(body, "message").ok()?,
    })
}

fn commit(body: &FastMap<'_>, strict: bool) -> Option<RelayCommitEvent> {
    if strict {
        let required = [
            "seq", "rebase", "tooBig", "repo", "commit", "rev", "since", "blocks", "ops", "blobs",
            "time",
        ];
        if !has_keys(body, &required, &["prevData"], true) {
            return None;
        }
        let Some(Fast::Bool(false)) = get(body, "rebase") else {
            return None;
        };
        let Some(Fast::Bool(false)) = get(body, "tooBig") else {
            return None;
        };
        let Some(Fast::Array(blobs)) = get(body, "blobs") else {
            return None;
        };
        if !blobs.iter().all(|blob| matches!(blob, Fast::Link(_))) {
            return None;
        }
    } else if !has_keys(
        body,
        &["seq", "repo", "commit", "rev", "blocks", "ops", "time"],
        &[],
        false,
    ) {
        return None;
    }

    let Some(&Fast::Bytes(blocks)) = get(body, "blocks") else {
        return None;
    };
    let Some(Fast::Array(op_values)) = get(body, "ops") else {
        return None;
    };
    if blocks.len() > FirehoseFrameLimits::MAXIMUM_COMMIT_BLOCKS_BYTES
        || op_values.len() > FirehoseFrameLimits::MAXIMUM_OPS
    {
        return None;
    }
    let since = match get(body, "since") {
        None if !strict => None,
        Some(Fast::Null) => None,
        Some(Fast::Str(_)) => Some(rev(body, "since")?),
        _ => return None,
    };
    let prev_data_cid = match get(body, "prevData") {
        None => None,
        Some(value) => Some(repo_cid(Some(value))?),
    };
    let ops = op_values
        .iter()
        .map(|op| operation(op, strict))
        .collect::<Option<Vec<_>>>()?;

    Some(RelayCommitEvent {
        seq: sequence(body)?,
        repo: did(body, "repo")?,
        commit_cid: repo_cid(get(body, "commit"))?,
        rev: rev(body, "rev")?,
        since,
        // The one copy of the payload.
        blocks: blocks.to_vec(),
        ops,
        prev_data_cid,
        time: text(body, "time")?.to_owned(),
    })
}

fn operation(encoded: &Fast<'_>, strict: bool) -> Option<RelayRepoOp> {
    let Fast::Map(map) = encoded else {
        return None;
    };
    if !has_keys(map, &["action", "path", "cid"], &["prev"], strict) {
        return None;
    }
    let Some(&Fast::Str(action_text)) = get(map, "action") else {
        return None;
    };
    let action = RelayRepoAction::from_wire(action_text)?;
    let Some(&Fast::Str(path)) = get(map, "path") else {
        return None;
    };
    if strict {
        let (collection, rkey) = path.split_once('/')?;
        if Nsid::parse(collection).is_err() || RecordKey::parse(rkey).is_err() {
            return None;
        }
    } else {
        let mut parts = path.split('/');
        let first = parts.next();
        let second = parts.next();
        if first.is_none_or(str::is_empty)
            || second.is_none_or(str::is_empty)
            || parts.next().is_some()
        {
            return None;
        }
    }
    let current = match get(map, "cid") {
        Some(Fast::Null) => None,
        Some(value @ Fast::Link(_)) => Some(repo_cid(Some(value))?),
        _ => return None,
    };
    let previous = match get(map, "prev") {
        None => None,
        Some(value) => Some(repo_cid(Some(value))?),
    };
    match action {
        RelayRepoAction::Create if current.is_some() && previous.is_none() => {}
        RelayRepoAction::Update if current.is_some() && (previous.is_some() || !strict) => {}
        RelayRepoAction::Delete if current.is_none() && (previous.is_some() || !strict) => {}
        _ => return None,
    }
    Some(RelayRepoOp {
        action,
        path: path.to_owned(),
        cid: current,
        prev: previous,
    })
}

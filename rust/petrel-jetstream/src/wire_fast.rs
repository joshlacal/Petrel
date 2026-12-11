//! Single-pass Jetstream frame decoding.
//!
//! [`crate::wire`] historically parsed each frame into a `serde_json::Value` tree and then
//! picked fields out of it. This module visits the same JSON once and keeps only the envelope
//! fields the decoder reads, borrowing strings from the input where they need no unescaping.
//!
//! Equivalence with the `Value` path is by construction:
//! - every value is consumed through the same `deserialize_any` entry point `Value` uses, so
//!   the parser accepts and rejects exactly the same documents (unknown fields are parsed as
//!   `Value` and dropped rather than skipped, so e.g. `1e400` is still rejected);
//! - duplicate keys overwrite earlier ones, as `Value`'s map does;
//! - fields the old code re-serialized (`record`, `identity`, `account`, `sync`) are still
//!   materialized as `Value`, so `record_json` bytes and detail decoding are unchanged.
//!
//! Any parse failure returns `None` and the caller falls back to the `Value` path, which
//! produces the historical error message.

use std::borrow::Cow;
use std::fmt;

use petrel_firehose::RelayRepoAction;
use serde::Deserialize as _;
use serde::de::{self, DeserializeOwned, DeserializeSeed, Deserializer, MapAccess, Visitor};
use serde_json::{Number, Value as JsonValue};

use crate::event::{
    JetstreamAccountEvent, JetstreamCommitEvent, JetstreamEvent, JetstreamIdentityEvent,
    JetstreamInfoEvent, JetstreamSyncEvent,
};
use crate::wire::{
    JetstreamFrameMetadata, JetstreamWireFrame, microseconds_from_rfc3339, positive_integer,
};

const PAYLOAD_TYPE_PREFIX: &str = "network.bsky.jetstream.subscribeEvents#";

/// A scalar-position field: only strings and numbers are ever read from these.
#[derive(Debug, Default)]
enum Scalar<'a> {
    #[default]
    Absent,
    Str(Cow<'a, str>),
    Num(Number),
    /// Present but neither a string nor a number (validated, then ignored like `as_str`).
    Other,
}

impl Scalar<'_> {
    fn as_str(&self) -> Option<&str> {
        match self {
            Scalar::Str(s) => Some(s),
            _ => None,
        }
    }

    fn positive_integer(&self) -> Option<i64> {
        match self {
            Scalar::Num(n) => positive_integer(Some(&JsonValue::Number(n.clone()))),
            _ => None,
        }
    }
}

/// An object-position field decoded into nested [`Fields`] when it is an object.
#[derive(Debug, Default)]
enum Nested<'a> {
    #[default]
    Absent,
    Object(Box<Fields<'a>>),
    NotObject,
}

/// Every key any Jetstream envelope level (root, payload, legacy commit) reads.
#[derive(Debug, Default)]
pub(crate) struct Fields<'a> {
    r#type: Scalar<'a>,
    error: Scalar<'a>,
    message: Scalar<'a>,
    name: Scalar<'a>,
    seq: Scalar<'a>,
    did: Scalar<'a>,
    time: Scalar<'a>,
    time_us: Scalar<'a>,
    kind: Scalar<'a>,
    rev: Scalar<'a>,
    operation: Scalar<'a>,
    collection: Scalar<'a>,
    rkey: Scalar<'a>,
    cid: Scalar<'a>,
    cursor: Scalar<'a>,
    witnessed_at: Scalar<'a>,
    payload: Nested<'a>,
    commit: Nested<'a>,
    record: Option<JsonValue>,
    identity: Option<JsonValue>,
    account: Option<JsonValue>,
    sync: Option<JsonValue>,
}

struct ScalarVisitor;

impl<'de> Visitor<'de> for ScalarVisitor {
    type Value = Scalar<'de>;

    fn expecting(&self, f: &mut fmt::Formatter<'_>) -> fmt::Result {
        f.write_str("any JSON value")
    }
    fn visit_bool<E: de::Error>(self, _: bool) -> Result<Self::Value, E> {
        Ok(Scalar::Other)
    }
    fn visit_i64<E: de::Error>(self, v: i64) -> Result<Self::Value, E> {
        Ok(Scalar::Num(v.into()))
    }
    fn visit_u64<E: de::Error>(self, v: u64) -> Result<Self::Value, E> {
        Ok(Scalar::Num(v.into()))
    }
    fn visit_f64<E: de::Error>(self, v: f64) -> Result<Self::Value, E> {
        Ok(Number::from_f64(v).map_or(Scalar::Other, Scalar::Num))
    }
    fn visit_borrowed_str<E: de::Error>(self, v: &'de str) -> Result<Self::Value, E> {
        Ok(Scalar::Str(Cow::Borrowed(v)))
    }
    fn visit_str<E: de::Error>(self, v: &str) -> Result<Self::Value, E> {
        Ok(Scalar::Str(Cow::Owned(v.to_owned())))
    }
    fn visit_string<E: de::Error>(self, v: String) -> Result<Self::Value, E> {
        Ok(Scalar::Str(Cow::Owned(v)))
    }
    fn visit_none<E: de::Error>(self) -> Result<Self::Value, E> {
        Ok(Scalar::Other)
    }
    fn visit_unit<E: de::Error>(self) -> Result<Self::Value, E> {
        Ok(Scalar::Other)
    }
    fn visit_seq<A: de::SeqAccess<'de>>(self, seq: A) -> Result<Self::Value, A::Error> {
        JsonValue::deserialize(de::value::SeqAccessDeserializer::new(seq))?;
        Ok(Scalar::Other)
    }
    fn visit_map<A: MapAccess<'de>>(self, map: A) -> Result<Self::Value, A::Error> {
        JsonValue::deserialize(de::value::MapAccessDeserializer::new(map))?;
        Ok(Scalar::Other)
    }
}

struct ScalarSeed;
impl<'de> DeserializeSeed<'de> for ScalarSeed {
    type Value = Scalar<'de>;
    fn deserialize<D: Deserializer<'de>>(self, d: D) -> Result<Self::Value, D::Error> {
        d.deserialize_any(ScalarVisitor)
    }
}

struct NestedVisitor;

impl<'de> Visitor<'de> for NestedVisitor {
    type Value = Nested<'de>;

    fn expecting(&self, f: &mut fmt::Formatter<'_>) -> fmt::Result {
        f.write_str("any JSON value")
    }
    fn visit_map<A: MapAccess<'de>>(self, map: A) -> Result<Self::Value, A::Error> {
        Ok(Nested::Object(Box::new(FieldsVisitor.visit_map(map)?)))
    }
    fn visit_bool<E: de::Error>(self, _: bool) -> Result<Self::Value, E> {
        Ok(Nested::NotObject)
    }
    fn visit_i64<E: de::Error>(self, _: i64) -> Result<Self::Value, E> {
        Ok(Nested::NotObject)
    }
    fn visit_u64<E: de::Error>(self, _: u64) -> Result<Self::Value, E> {
        Ok(Nested::NotObject)
    }
    fn visit_f64<E: de::Error>(self, _: f64) -> Result<Self::Value, E> {
        Ok(Nested::NotObject)
    }
    fn visit_str<E: de::Error>(self, _: &str) -> Result<Self::Value, E> {
        Ok(Nested::NotObject)
    }
    fn visit_none<E: de::Error>(self) -> Result<Self::Value, E> {
        Ok(Nested::NotObject)
    }
    fn visit_unit<E: de::Error>(self) -> Result<Self::Value, E> {
        Ok(Nested::NotObject)
    }
    fn visit_seq<A: de::SeqAccess<'de>>(self, seq: A) -> Result<Self::Value, A::Error> {
        JsonValue::deserialize(de::value::SeqAccessDeserializer::new(seq))?;
        Ok(Nested::NotObject)
    }
}

struct NestedSeed;
impl<'de> DeserializeSeed<'de> for NestedSeed {
    type Value = Nested<'de>;
    fn deserialize<D: Deserializer<'de>>(self, d: D) -> Result<Self::Value, D::Error> {
        d.deserialize_any(NestedVisitor)
    }
}

struct FieldsVisitor;

impl<'de> Visitor<'de> for FieldsVisitor {
    type Value = Fields<'de>;

    fn expecting(&self, f: &mut fmt::Formatter<'_>) -> fmt::Result {
        f.write_str("a JSON object")
    }

    fn visit_map<A: MapAccess<'de>>(self, mut map: A) -> Result<Self::Value, A::Error> {
        let mut out = Fields::default();
        while let Some(key) = map.next_key::<Cow<'de, str>>()? {
            let scalar = match key.as_ref() {
                "$type" => &mut out.r#type,
                "error" => &mut out.error,
                "message" => &mut out.message,
                "name" => &mut out.name,
                "seq" => &mut out.seq,
                "did" => &mut out.did,
                "time" => &mut out.time,
                "time_us" => &mut out.time_us,
                "kind" => &mut out.kind,
                "rev" => &mut out.rev,
                "operation" => &mut out.operation,
                "collection" => &mut out.collection,
                "rkey" => &mut out.rkey,
                "cid" => &mut out.cid,
                "cursor" => &mut out.cursor,
                "witnessedAt" => &mut out.witnessed_at,
                "payload" => {
                    out.payload = map.next_value_seed(NestedSeed)?;
                    continue;
                }
                "commit" => {
                    out.commit = map.next_value_seed(NestedSeed)?;
                    continue;
                }
                "record" => {
                    out.record = Some(map.next_value()?);
                    continue;
                }
                "identity" => {
                    out.identity = Some(map.next_value()?);
                    continue;
                }
                "account" => {
                    out.account = Some(map.next_value()?);
                    continue;
                }
                "sync" => {
                    out.sync = Some(map.next_value()?);
                    continue;
                }
                _ => {
                    // Parsed (not skipped) so acceptance matches a full `Value` parse.
                    map.next_value::<JsonValue>()?;
                    continue;
                }
            };
            *scalar = map.next_value_seed(ScalarSeed)?;
        }
        Ok(out)
    }
}

/// Parses a frame whose root must be a JSON object; `None` on any parse failure or non-object.
fn parse_root(data: &[u8]) -> Option<Fields<'_>> {
    let mut de = serde_json::Deserializer::from_slice(data);
    let fields = match (&mut de).deserialize_any(NestedVisitor).ok()? {
        Nested::Object(fields) => *fields,
        Nested::Absent | Nested::NotObject => return None,
    };
    de.end().ok()?;
    Some(fields)
}

/// Single-pass equivalent of `JetstreamWire::decode_frame`'s success path.
///
/// `witnessedAt` is converted only when `with_metadata` is set; otherwise the metadata is empty.
pub(crate) fn decode_frame(
    data: &[u8],
    with_metadata: bool,
) -> Option<(JetstreamWireFrame, JetstreamFrameMetadata)> {
    let root = parse_root(data)?;
    let mut metadata = JetstreamFrameMetadata::default();
    let frame = match root.r#type.as_str() {
        Some("message") => {
            let Nested::Object(payload) = root.payload else {
                // Same `MalformedFrame` the `Value` path reports; let it produce the message.
                return None;
            };
            if with_metadata {
                metadata.witnessed_at_us = payload
                    .witnessed_at
                    .as_str()
                    .and_then(microseconds_from_rfc3339);
            }
            decode_v2_payload(*payload)
        }
        Some("error") => {
            let name = root.error.as_str()?.to_owned();
            JetstreamWireFrame::Error {
                name,
                message: root.message.as_str().map(str::to_owned),
            }
        }
        other => JetstreamWireFrame::Skipped {
            r#type: other.map(str::to_owned),
            seq: None,
        },
    };
    Some((frame, metadata))
}

/// Single-pass equivalent of `JetstreamWire::decode_legacy_frame`'s success path.
pub(crate) fn decode_legacy_frame(
    data: &[u8],
) -> Option<(JetstreamWireFrame, JetstreamFrameMetadata)> {
    let root = parse_root(data)?;
    let metadata = JetstreamFrameMetadata {
        cursor: root.cursor.positive_integer(),
        witnessed_at_us: None,
    };
    Some((decode_legacy_root(root), metadata))
}

fn decode_legacy_root(root: Fields<'_>) -> JetstreamWireFrame {
    let kind = root.kind.as_str();
    let time_us = root.time_us.positive_integer();
    let did = root.did.as_str();

    let (Some(did), Some(time_us), Some(kind)) = (did, time_us, kind) else {
        return JetstreamWireFrame::Undecodable {
            r#type: kind.map(str::to_owned),
            seq: time_us,
            reason: "event without did, time_us or kind".to_owned(),
        };
    };

    match kind {
        "commit" => {
            let Nested::Object(commit) = root.commit else {
                return JetstreamWireFrame::Undecodable {
                    r#type: Some("commit".to_owned()),
                    seq: Some(time_us),
                    reason: "commit event without a commit object".to_owned(),
                };
            };
            match decode_commit_body(&commit, time_us, did, time_us) {
                Ok(ev) => JetstreamWireFrame::Message(JetstreamEvent::Commit(ev)),
                Err(reason) => JetstreamWireFrame::Undecodable {
                    r#type: Some("commit".to_owned()),
                    seq: Some(time_us),
                    reason,
                },
            }
        }
        "identity" => {
            JetstreamWireFrame::Message(JetstreamEvent::Identity(JetstreamIdentityEvent {
                seq: time_us,
                did: did.to_owned(),
                time_us,
                identity: decode_detail(root.identity),
            }))
        }
        "account" => JetstreamWireFrame::Message(JetstreamEvent::Account(JetstreamAccountEvent {
            seq: time_us,
            did: did.to_owned(),
            time_us,
            account: decode_detail(root.account),
        })),
        other => JetstreamWireFrame::Skipped {
            r#type: Some(other.to_owned()),
            seq: Some(time_us),
        },
    }
}

fn decode_v2_payload(payload: Fields<'_>) -> JetstreamWireFrame {
    let raw_seq = payload.seq.positive_integer();
    let Some(type_str) = payload.r#type.as_str() else {
        return JetstreamWireFrame::Undecodable {
            r#type: None,
            seq: raw_seq,
            reason: "payload without $type".to_owned(),
        };
    };
    let Some(name) = type_str.strip_prefix(PAYLOAD_TYPE_PREFIX) else {
        return JetstreamWireFrame::Skipped {
            r#type: Some(type_str.to_owned()),
            seq: raw_seq,
        };
    };
    let name = name.to_owned();

    let envelope_failure = |name: String| JetstreamWireFrame::Undecodable {
        r#type: Some(name),
        seq: raw_seq,
        reason: "payload without a valid seq, did or time".to_owned(),
    };
    match name.as_str() {
        "commit" => {
            let Some((seq, did, time_us)) = decode_envelope(&payload) else {
                return envelope_failure(name);
            };
            let did = did.to_owned();
            match decode_commit_body(&payload, seq, &did, time_us) {
                Ok(ev) => JetstreamWireFrame::Message(JetstreamEvent::Commit(ev)),
                Err(reason) => JetstreamWireFrame::Undecodable {
                    r#type: Some(name),
                    seq: raw_seq,
                    reason,
                },
            }
        }
        "identity" => {
            let Some((seq, did, time_us)) = decode_envelope(&payload) else {
                return envelope_failure(name);
            };
            let did = did.to_owned();
            JetstreamWireFrame::Message(JetstreamEvent::Identity(JetstreamIdentityEvent {
                seq,
                did,
                time_us,
                identity: decode_detail(payload.identity),
            }))
        }
        "account" => {
            let Some((seq, did, time_us)) = decode_envelope(&payload) else {
                return envelope_failure(name);
            };
            let did = did.to_owned();
            JetstreamWireFrame::Message(JetstreamEvent::Account(JetstreamAccountEvent {
                seq,
                did,
                time_us,
                account: decode_detail(payload.account),
            }))
        }
        "sync" => {
            let Some((seq, did, time_us)) = decode_envelope(&payload) else {
                return envelope_failure(name);
            };
            let did = did.to_owned();
            JetstreamWireFrame::Message(JetstreamEvent::Sync(JetstreamSyncEvent {
                seq,
                did,
                time_us,
                sync: decode_detail(payload.sync),
            }))
        }
        "info" => {
            let Some(info_name) = payload.name.as_str() else {
                return JetstreamWireFrame::Undecodable {
                    r#type: Some(name),
                    seq: raw_seq,
                    reason: "info without name".to_owned(),
                };
            };
            JetstreamWireFrame::Message(JetstreamEvent::Info(JetstreamInfoEvent {
                name: info_name.to_owned(),
                message: payload.message.as_str().map(str::to_owned),
            }))
        }
        _ => JetstreamWireFrame::Skipped {
            r#type: Some(name),
            seq: raw_seq,
        },
    }
}

fn decode_envelope<'f>(payload: &'f Fields<'_>) -> Option<(i64, &'f str, i64)> {
    let seq = payload.seq.positive_integer()?;
    let did = payload.did.as_str()?;
    let time_us = microseconds_from_rfc3339(payload.time.as_str()?)?;
    Some((seq, did, time_us))
}

fn decode_commit_body(
    payload: &Fields<'_>,
    seq: i64,
    did: &str,
    time_us: i64,
) -> Result<JetstreamCommitEvent, String> {
    let rev = payload
        .rev
        .as_str()
        .ok_or_else(|| "commit without rev".to_owned())?;
    let operation = payload
        .operation
        .as_str()
        .and_then(RelayRepoAction::from_wire)
        .ok_or_else(|| "commit without a valid operation".to_owned())?;
    let collection = payload
        .collection
        .as_str()
        .ok_or_else(|| "commit without collection".to_owned())?;
    let rkey = payload
        .rkey
        .as_str()
        .ok_or_else(|| "commit without rkey".to_owned())?;
    let record_json = payload
        .record
        .as_ref()
        .filter(|v| !v.is_null())
        .and_then(|v| serde_json::to_vec(v).ok());

    Ok(JetstreamCommitEvent {
        seq,
        did: did.to_owned(),
        time_us,
        rev: rev.to_owned(),
        operation,
        collection: collection.to_owned(),
        rkey: rkey.to_owned(),
        cid: payload.cid.as_str().map(str::to_owned),
        record_json,
    })
}

/// Same as the `Value` path: only objects decode, via the same JSON round trip.
fn decode_detail<T: DeserializeOwned>(value: Option<JsonValue>) -> Option<T> {
    let val = value?;
    if !val.is_object() {
        return None;
    }
    let bytes = serde_json::to_vec(&val).ok()?;
    serde_json::from_slice(&bytes).ok()
}

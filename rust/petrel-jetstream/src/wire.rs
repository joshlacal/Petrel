//! Wire JSON decoders for Jetstream v2 (`xrpc.v1.json`) and legacy v1 (`/subscribe`).

use petrel_firehose::RelayRepoAction;
use serde::de::DeserializeOwned;
use serde_json::Value as JsonValue;

use crate::event::{
    JetstreamAccountEvent, JetstreamCommitEvent, JetstreamEvent, JetstreamIdentityEvent,
    JetstreamInfoEvent, JetstreamSyncEvent,
};

const PAYLOAD_TYPE_PREFIX: &str = "network.bsky.jetstream.subscribeEvents#";
const MAX_SAFE_JSON_INT: i64 = 9_007_199_254_740_991;

/// Errors returned when a Jetstream frame is not a valid JSON object envelope.
#[derive(Debug, Clone, PartialEq, Eq, thiserror::Error)]
pub enum JetstreamWireError {
    #[error("malformed Jetstream frame: {0}")]
    MalformedFrame(String),
}

/// Decoded outcome of one Jetstream WebSocket message.
#[derive(Debug, Clone, PartialEq)]
pub enum JetstreamWireFrame {
    /// Recognized event decoded into [`JetstreamEvent`].
    Message(JetstreamEvent),
    /// Protocol-level error frame.
    Error {
        name: String,
        message: Option<String>,
    },
    /// Structurally valid frame with an unknown `$type` or legacy `kind` (forward-compat skip).
    Skipped {
        r#type: Option<String>,
        seq: Option<i64>,
    },
    /// Known message type whose body was invalid or missing required fields.
    Undecodable {
        r#type: Option<String>,
        seq: Option<i64>,
        reason: String,
    },
}

/// Wire fields that [`JetstreamEvent`] does not carry, returned next to each decoded frame.
///
/// Values that are absent, of the wrong JSON type or out of range are reported as `None`; they
/// never change whether a frame decodes.
#[derive(Debug, Clone, Copy, Default, PartialEq, Eq, Hash)]
#[non_exhaustive]
pub struct JetstreamFrameMetadata {
    /// Top-level `cursor` of a legacy `/subscribe` frame, as served by Jetstream v2 hosts.
    ///
    /// It is a stream position on that host and differs from `time_us`, which the legacy decoder
    /// reports as the event `seq` and which the subscription keeps using to resume. Always
    /// `None` for v2 frames, whose `seq` is the cursor.
    pub cursor: Option<i64>,
    /// v2 payload `witnessedAt` (when Jetstream received the event) in Unix microseconds.
    ///
    /// The payload `time` (surfaced as `time_us`) can differ for imported commits. Always `None`
    /// for legacy frames.
    pub witnessed_at_us: Option<i64>,
}

/// Decoder for Jetstream v2 JSON envelopes and legacy v1 `/subscribe` objects.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub struct JetstreamWire;

impl JetstreamWire {
    /// Decodes a v2 `xrpc.v1.json` frame:
    /// `{"$type":"message","payload":{...}}` or `{"$type":"error","error":...,"message":...}`.
    pub fn decode_frame(data: &[u8]) -> Result<JetstreamWireFrame, JetstreamWireError> {
        match crate::wire_fast::decode_frame(data, false) {
            Some((frame, _)) => Ok(frame),
            None => Self::decode_frame_value(data).map(|(frame, _)| frame),
        }
    }

    /// [`Self::decode_frame`] plus the wire fields the event does not carry (`witnessedAt`).
    pub fn decode_frame_with_metadata(
        data: &[u8],
    ) -> Result<(JetstreamWireFrame, JetstreamFrameMetadata), JetstreamWireError> {
        match crate::wire_fast::decode_frame(data, true) {
            Some(decoded) => Ok(decoded),
            None => Self::decode_frame_value(data),
        }
    }

    /// Decodes a legacy v1 `/subscribe` frame (`{"did":...,"time_us":...,"kind":...}`),
    /// surfacing `seq == time_us` so cursor tracking works identically across dialects.
    ///
    /// Jetstream v2 hosts also send a separate top-level `cursor`; it is returned by
    /// [`Self::decode_legacy_frame_with_metadata`].
    pub fn decode_legacy_frame(data: &[u8]) -> Result<JetstreamWireFrame, JetstreamWireError> {
        Self::decode_legacy_frame_with_metadata(data).map(|(frame, _)| frame)
    }

    /// [`Self::decode_legacy_frame`] plus the wire fields the event does not carry (`cursor`).
    pub fn decode_legacy_frame_with_metadata(
        data: &[u8],
    ) -> Result<(JetstreamWireFrame, JetstreamFrameMetadata), JetstreamWireError> {
        match crate::wire_fast::decode_legacy_frame(data) {
            Some(decoded) => Ok(decoded),
            None => Self::decode_legacy_frame_value(data),
        }
    }

    /// `Value`-tree decoder: the historical implementation, kept as the error-path fallback
    /// (it owns the exact `MalformedFrame` messages) and as the differential-test oracle.
    pub(crate) fn decode_frame_value(
        data: &[u8],
    ) -> Result<(JetstreamWireFrame, JetstreamFrameMetadata), JetstreamWireError> {
        let root_val: JsonValue = serde_json::from_slice(data)
            .map_err(|e| JetstreamWireError::MalformedFrame(format!("invalid JSON: {e}")))?;
        let Some(root) = root_val.as_object() else {
            return Err(JetstreamWireError::MalformedFrame(
                "frame is not a JSON object".to_owned(),
            ));
        };
        let frame = Self::decode_root_value(root)?;
        let witnessed_at_us = if root.get("$type").and_then(JsonValue::as_str) == Some("message") {
            root.get("payload")
                .and_then(|payload| payload.get("witnessedAt"))
                .and_then(JsonValue::as_str)
                .and_then(microseconds_from_rfc3339)
        } else {
            None
        };
        let metadata = JetstreamFrameMetadata {
            cursor: None,
            witnessed_at_us,
        };
        Ok((frame, metadata))
    }

    fn decode_root_value(
        root: &serde_json::Map<String, JsonValue>,
    ) -> Result<JetstreamWireFrame, JetstreamWireError> {
        match root.get("$type").and_then(JsonValue::as_str) {
            Some("message") => {
                let Some(payload) = root.get("payload").and_then(JsonValue::as_object) else {
                    return Err(JetstreamWireError::MalformedFrame(
                        "message frame without payload object".to_owned(),
                    ));
                };
                Ok(decode_v2_payload(payload))
            }
            Some("error") => {
                let Some(name) = root.get("error").and_then(JsonValue::as_str) else {
                    return Err(JetstreamWireError::MalformedFrame(
                        "error frame without error name".to_owned(),
                    ));
                };
                let message = root
                    .get("message")
                    .and_then(JsonValue::as_str)
                    .map(str::to_owned);
                Ok(JetstreamWireFrame::Error {
                    name: name.to_owned(),
                    message,
                })
            }
            other => Ok(JetstreamWireFrame::Skipped {
                r#type: other.map(str::to_owned),
                seq: None,
            }),
        }
    }

    /// `Value`-tree legacy decoder (fallback and differential-test oracle).
    pub(crate) fn decode_legacy_frame_value(
        data: &[u8],
    ) -> Result<(JetstreamWireFrame, JetstreamFrameMetadata), JetstreamWireError> {
        let root_val: JsonValue = serde_json::from_slice(data)
            .map_err(|e| JetstreamWireError::MalformedFrame(format!("invalid JSON: {e}")))?;
        let Some(root) = root_val.as_object() else {
            return Err(JetstreamWireError::MalformedFrame(
                "frame is not a JSON object".to_owned(),
            ));
        };
        let metadata = JetstreamFrameMetadata {
            cursor: positive_integer(root.get("cursor")),
            witnessed_at_us: None,
        };
        Ok((Self::decode_legacy_root_value(root)?, metadata))
    }

    // Returns `Result` so the historical legacy body stays unchanged next to its v2 twin.
    #[allow(clippy::unnecessary_wraps)]
    fn decode_legacy_root_value(
        root: &serde_json::Map<String, JsonValue>,
    ) -> Result<JetstreamWireFrame, JetstreamWireError> {
        let kind = root.get("kind").and_then(JsonValue::as_str);
        let time_us = positive_integer(root.get("time_us"));
        let did = root.get("did").and_then(JsonValue::as_str);

        let (Some(did), Some(time_us), Some(kind)) = (did, time_us, kind) else {
            return Ok(JetstreamWireFrame::Undecodable {
                r#type: kind.map(str::to_owned),
                seq: time_us,
                reason: "event without did, time_us or kind".to_owned(),
            });
        };

        match kind {
            "commit" => {
                let Some(commit) = root.get("commit").and_then(JsonValue::as_object) else {
                    return Ok(JetstreamWireFrame::Undecodable {
                        r#type: Some("commit".to_owned()),
                        seq: Some(time_us),
                        reason: "commit event without a commit object".to_owned(),
                    });
                };
                match decode_commit_body(commit, time_us, did, time_us) {
                    Ok(ev) => Ok(JetstreamWireFrame::Message(JetstreamEvent::Commit(ev))),
                    Err(reason) => Ok(JetstreamWireFrame::Undecodable {
                        r#type: Some("commit".to_owned()),
                        seq: Some(time_us),
                        reason,
                    }),
                }
            }
            "identity" => Ok(JetstreamWireFrame::Message(JetstreamEvent::Identity(
                JetstreamIdentityEvent {
                    seq: time_us,
                    did: did.to_owned(),
                    time_us,
                    identity: decode_detail(root.get("identity")),
                },
            ))),
            "account" => Ok(JetstreamWireFrame::Message(JetstreamEvent::Account(
                JetstreamAccountEvent {
                    seq: time_us,
                    did: did.to_owned(),
                    time_us,
                    account: decode_detail(root.get("account")),
                },
            ))),
            other => Ok(JetstreamWireFrame::Skipped {
                r#type: Some(other.to_owned()),
                seq: Some(time_us),
            }),
        }
    }

    /// Parses a positive integer cursor/timestamp in `1..=2^53-1`, rejecting floats/bools/strings.
    pub fn positive_integer(value: Option<&JsonValue>) -> Option<i64> {
        positive_integer(value)
    }

    /// Parses an RFC3339 timestamp string into whole Unix microseconds.
    pub fn microseconds_from_rfc3339(input: &str) -> Option<i64> {
        microseconds_from_rfc3339(input)
    }
}

fn decode_v2_payload(payload: &serde_json::Map<String, JsonValue>) -> JetstreamWireFrame {
    let raw_seq = positive_integer(payload.get("seq"));
    let Some(type_str) = payload.get("$type").and_then(JsonValue::as_str) else {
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

    let envelope_failure = "payload without a valid seq, did or time";
    match name {
        "commit" => {
            let Some((seq, did, time_us)) = decode_envelope(payload) else {
                return JetstreamWireFrame::Undecodable {
                    r#type: Some(name.to_owned()),
                    seq: raw_seq,
                    reason: envelope_failure.to_owned(),
                };
            };
            match decode_commit_body(payload, seq, did, time_us) {
                Ok(ev) => JetstreamWireFrame::Message(JetstreamEvent::Commit(ev)),
                Err(reason) => JetstreamWireFrame::Undecodable {
                    r#type: Some(name.to_owned()),
                    seq: raw_seq,
                    reason,
                },
            }
        }
        "identity" => {
            let Some((seq, did, time_us)) = decode_envelope(payload) else {
                return JetstreamWireFrame::Undecodable {
                    r#type: Some(name.to_owned()),
                    seq: raw_seq,
                    reason: envelope_failure.to_owned(),
                };
            };
            JetstreamWireFrame::Message(JetstreamEvent::Identity(JetstreamIdentityEvent {
                seq,
                did: did.to_owned(),
                time_us,
                identity: decode_detail(payload.get("identity")),
            }))
        }
        "account" => {
            let Some((seq, did, time_us)) = decode_envelope(payload) else {
                return JetstreamWireFrame::Undecodable {
                    r#type: Some(name.to_owned()),
                    seq: raw_seq,
                    reason: envelope_failure.to_owned(),
                };
            };
            JetstreamWireFrame::Message(JetstreamEvent::Account(JetstreamAccountEvent {
                seq,
                did: did.to_owned(),
                time_us,
                account: decode_detail(payload.get("account")),
            }))
        }
        "sync" => {
            let Some((seq, did, time_us)) = decode_envelope(payload) else {
                return JetstreamWireFrame::Undecodable {
                    r#type: Some(name.to_owned()),
                    seq: raw_seq,
                    reason: envelope_failure.to_owned(),
                };
            };
            JetstreamWireFrame::Message(JetstreamEvent::Sync(JetstreamSyncEvent {
                seq,
                did: did.to_owned(),
                time_us,
                sync: decode_detail(payload.get("sync")),
            }))
        }
        "info" => {
            let Some(info_name) = payload.get("name").and_then(JsonValue::as_str) else {
                return JetstreamWireFrame::Undecodable {
                    r#type: Some(name.to_owned()),
                    seq: raw_seq,
                    reason: "info without name".to_owned(),
                };
            };
            JetstreamWireFrame::Message(JetstreamEvent::Info(JetstreamInfoEvent {
                name: info_name.to_owned(),
                message: payload
                    .get("message")
                    .and_then(JsonValue::as_str)
                    .map(str::to_owned),
            }))
        }
        _ => JetstreamWireFrame::Skipped {
            r#type: Some(name.to_owned()),
            seq: raw_seq,
        },
    }
}

fn decode_envelope(payload: &serde_json::Map<String, JsonValue>) -> Option<(i64, &str, i64)> {
    let seq = positive_integer(payload.get("seq"))?;
    let did = payload.get("did").and_then(JsonValue::as_str)?;
    let time = payload.get("time").and_then(JsonValue::as_str)?;
    let time_us = microseconds_from_rfc3339(time)?;
    Some((seq, did, time_us))
}

fn decode_commit_body(
    payload: &serde_json::Map<String, JsonValue>,
    seq: i64,
    did: &str,
    time_us: i64,
) -> Result<JetstreamCommitEvent, String> {
    let rev = payload
        .get("rev")
        .and_then(JsonValue::as_str)
        .ok_or_else(|| "commit without rev".to_owned())?;
    let op_str = payload
        .get("operation")
        .and_then(JsonValue::as_str)
        .ok_or_else(|| "commit without a valid operation".to_owned())?;
    let operation = RelayRepoAction::from_wire(op_str)
        .ok_or_else(|| "commit without a valid operation".to_owned())?;
    let collection = payload
        .get("collection")
        .and_then(JsonValue::as_str)
        .ok_or_else(|| "commit without collection".to_owned())?;
    let rkey = payload
        .get("rkey")
        .and_then(JsonValue::as_str)
        .ok_or_else(|| "commit without rkey".to_owned())?;
    let cid = payload
        .get("cid")
        .and_then(JsonValue::as_str)
        .map(str::to_owned);
    let record_json = payload
        .get("record")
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
        cid,
        record_json,
    })
}

fn decode_detail<T: DeserializeOwned>(value: Option<&JsonValue>) -> Option<T> {
    let val = value?;
    if !val.is_object() {
        return None;
    }
    let bytes = serde_json::to_vec(val).ok()?;
    serde_json::from_slice(&bytes).ok()
}

pub(crate) fn positive_integer(value: Option<&JsonValue>) -> Option<i64> {
    let JsonValue::Number(num) = value? else {
        return None;
    };
    if let Some(i) = num.as_i64() {
        return (1..=MAX_SAFE_JSON_INT).contains(&i).then_some(i);
    }
    if let Some(u) = num.as_u64() {
        let i = i64::try_from(u).ok()?;
        return (1..=MAX_SAFE_JSON_INT).contains(&i).then_some(i);
    }
    // Note: serde_json preserves exact integral floats? Wait: Swift rejects `1000000.5` AND accepts exact integers.
    // Wait: what about `10.0`? In JSON `10.0` is parsed as `f64` by serde_json; if fractional == 0, check if exact int?
    // Actually JSON spec integer timestamps/seqs have no decimal point, or if finite integral float:
    None
}

pub(crate) fn microseconds_from_rfc3339(s: &str) -> Option<i64> {
    let dt = petrel_core::Datetime::parse(s).ok()?;
    dt.unix_seconds()
        .checked_mul(1_000_000)?
        .checked_add(i64::from(dt.subsec_nanos() / 1_000))
}

#[cfg(test)]
mod differential_tests {
    //! The single-pass decoder must agree with the `Value` decoder on every input: when it
    //! returns a frame the `Value` path returns the same frame, and it only declines inputs
    //! the `Value` path rejects.
    use super::*;

    struct Rng(u64);
    impl Rng {
        fn next(&mut self) -> u64 {
            self.0 ^= self.0 >> 12;
            self.0 ^= self.0 << 25;
            self.0 ^= self.0 >> 27;
            self.0.wrapping_mul(0x2545_F491_4F6C_DD1D)
        }
        fn below(&mut self, n: usize) -> usize {
            usize::try_from(self.next() % (n.max(1) as u64)).unwrap()
        }
    }

    const P: &str = "network.bsky.jetstream.subscribeEvents#";

    fn corpus() -> Vec<String> {
        let time = "2026-01-01T00:00:00.123456Z";
        let rec = r#"{"$type":"app.bsky.feed.post","text":"h\u00e9llo \"q\"","createdAt":"2026-01-01T00:00:00Z","n":[1,2.5,-3,1e2],"z":{"b":1,"a":null}}"#;
        let ident =
            r#"{"did":"did:plc:a","handle":"a.bsky.social","seq":5,"time":"2026-01-01T00:00:00Z"}"#;
        let acct = r#"{"active":false,"did":"did:plc:a","seq":5,"status":"takendown","time":"2026-01-01T00:00:00Z"}"#;
        let sync = r#"{"did":"did:plc:a","blocks":{"$bytes":"AAAA"},"rev":"3k","seq":5,"time":"2026-01-01T00:00:00Z"}"#;
        let mut v = vec![
            format!(
                r#"{{"$type":"message","payload":{{"$type":"{P}commit","seq":7,"did":"did:plc:abc","time":"{time}","rev":"3k7","operation":"create","collection":"app.bsky.feed.post","rkey":"3k7","cid":"bafy","record":{rec}}}}}"#
            ),
            format!(
                r#"{{"$type":"message","payload":{{"$type":"{P}commit","seq":8,"did":"did:plc:abc","time":"{time}","rev":"3k7","operation":"update","collection":"c","rkey":"self","record":null}}}}"#
            ),
            format!(
                r#"{{"$type":"message","payload":{{"$type":"{P}commit","seq":9,"did":"did:plc:abc","time":"{time}","rev":"3k7","operation":"delete","collection":"c","rkey":"k"}}}}"#
            ),
            format!(
                r#"{{"$type":"message","payload":{{"$type":"{P}identity","seq":10,"did":"did:plc:a","time":"{time}","identity":{ident}}}}}"#
            ),
            format!(
                r#"{{"$type":"message","payload":{{"$type":"{P}identity","seq":15,"did":"did:plc:a","time":"{time}","witnessedAt":"{time}","identity":{ident}}}}}"#
            ),
            format!(
                r#"{{"$type":"message","payload":{{"$type":"{P}commit","seq":16,"did":"did:plc:abc","time":"{time}","witnessedAt":"2026-12-10T16:02:50.421020Z","rev":"3k7","operation":"delete","collection":"c","rkey":"k"}}}}"#
            ),
            format!(
                r#"{{"$type":"message","payload":{{"$type":"{P}account","seq":11,"did":"did:plc:a","time":"{time}","account":{acct}}}}}"#
            ),
            format!(
                r#"{{"$type":"message","payload":{{"$type":"{P}sync","seq":12,"did":"did:plc:a","time":"{time}","sync":{sync}}}}}"#
            ),
            format!(
                r#"{{"$type":"message","payload":{{"$type":"{P}info","name":"OutdatedCursor","message":"m"}}}}"#
            ),
            format!(
                r#"{{"$type":"message","payload":{{"$type":"{P}futureKind","seq":13,"x":[1,{{"y":2}}]}}}}"#
            ),
            r#"{"$type":"message","payload":{"$type":"com.example.other#thing","seq":14}}"#
                .to_owned(),
            r#"{"$type":"error","error":"FutureCursor","message":"too far"}"#.to_owned(),
            r#"{"$type":"error","error":"X"}"#.to_owned(),
            r#"{"$type":"somethingNew","a":1}"#.to_owned(),
            r#"{"\u0024type":"message","payload":{"$type":"x","seq":9007199254740991}}"#.to_owned(),
            format!(
                r#"{{"$type":"message","payload":{{"$type":"{P}commit","seq":1,"seq":2,"did":"d","time":"{time}","rev":"r","operation":"create","collection":"c","rkey":"k"}}}}"#
            ),
        ];
        let legacy = [
            format!(r#"{{"did":"did:plc:a","time_us":1700000000000000,"kind":"commit","commit":{{"rev":"r","operation":"create","collection":"c","rkey":"k","record":{rec},"cid":"bafy"}}}}"#),
            r#"{"did":"did:plc:a","time_us":1700000000000001,"kind":"commit","commit":{"rev":"r","operation":"delete","collection":"c","rkey":"k"}}"#.to_owned(),
            format!(r#"{{"did":"did:plc:a","time_us":1700000000000002,"kind":"identity","identity":{ident}}}"#),
            format!(r#"{{"did":"did:plc:a","time_us":1700000000000003,"kind":"account","account":{acct}}}"#),
            r#"{"did":"did:plc:a","time_us":1700000000000004,"kind":"mystery","mystery":{}}"#.to_owned(),
            r#"{"did":"did:plc:a","time_us":1.5,"kind":"commit"}"#.to_owned(),
            r#"{"did":"did:plc:a","time_us":5,"kind":"commit","commit":[1]}"#.to_owned(),
            format!(r#"{{"did":"did:plc:a","time_us":1700000000000005,"cursor":28462861146,"kind":"identity","identity":{ident}}}"#),
            r#"{"did":"did:plc:a","time_us":1700000000000006,"cursor":1.5,"kind":"mystery"}"#.to_owned(),
        ];
        v.extend(legacy);
        v
    }

    const SNIPPETS: &[&str] = &[
        "\"",
        "{",
        "}",
        "[",
        "]",
        ",",
        ":",
        "null",
        "true",
        "1",
        "-1",
        "0",
        "1.5",
        "1e400",
        "9007199254740992",
        "18446744073709551616",
        "\"\\ud800\"",
        "\"\\u0041\"",
        " ",
        "\"$type\":",
        "\"seq\":3,",
        "\"did\":7,",
        "\"record\":1,",
        "\"payload\":[],",
        "\"operation\":\"bogus\",",
        "\"time\":\"2026-13-01T00:00:00Z\",",
        "\"cursor\":42,",
        "\"cursor\":\"42\",",
        "\"witnessedAt\":\"2026-01-01T00:00:00.5Z\",",
        "\"witnessedAt\":7,",
    ];

    fn mutate(rng: &mut Rng, s: &str) -> Vec<u8> {
        let mut b = s.as_bytes().to_vec();
        for _ in 0..=rng.below(2) {
            match rng.below(4) {
                0 => {
                    let i = rng.below(b.len());
                    b.remove(i);
                }
                1 => {
                    let i = rng.below(b.len());
                    let snip = SNIPPETS[rng.below(SNIPPETS.len())].as_bytes();
                    b.splice(i..i, snip.iter().copied());
                }
                2 => {
                    // Replace a token-ish span with a snippet.
                    let i = rng.below(b.len());
                    let j = (i + 1 + rng.below(12)).min(b.len());
                    let snip = SNIPPETS[rng.below(SNIPPETS.len())].as_bytes();
                    b.splice(i..j, snip.iter().copied());
                }
                _ => {
                    let i = rng.below(b.len());
                    b[i] = u8::try_from(rng.below(128)).unwrap();
                }
            }
            if b.is_empty() {
                b.push(b'{');
            }
        }
        b
    }

    fn check(input: &[u8], fast_ok: &mut usize) {
        for (fast, slow) in [
            (
                crate::wire_fast::decode_frame(input, true),
                JetstreamWire::decode_frame_value(input),
            ),
            (
                crate::wire_fast::decode_legacy_frame(input),
                JetstreamWire::decode_legacy_frame_value(input),
            ),
        ] {
            match fast {
                Some(decoded) => {
                    *fast_ok += 1;
                    assert_eq!(
                        Ok(decoded),
                        slow,
                        "input {}",
                        String::from_utf8_lossy(input)
                    );
                }
                None => assert!(
                    slow.is_err(),
                    "fast path declined {}",
                    String::from_utf8_lossy(input)
                ),
            }
        }
        // The public entry points are the composition of both paths.
        assert_eq!(
            JetstreamWire::decode_frame_with_metadata(input),
            JetstreamWire::decode_frame_value(input)
        );
        assert_eq!(
            JetstreamWire::decode_legacy_frame_with_metadata(input),
            JetstreamWire::decode_legacy_frame_value(input)
        );
        assert_eq!(
            JetstreamWire::decode_frame(input),
            JetstreamWire::decode_frame_value(input).map(|(frame, _)| frame)
        );
        assert_eq!(
            JetstreamWire::decode_legacy_frame(input),
            JetstreamWire::decode_legacy_frame_value(input).map(|(frame, _)| frame)
        );
    }

    #[test]
    fn single_pass_decoder_matches_value_decoder() {
        let corpus = corpus();
        let mut rng = Rng(0x005e_ed0f_3e75_7ea1);
        let mut fast_ok = 0;
        let mut cases = 0;
        for doc in &corpus {
            check(doc.as_bytes(), &mut fast_ok);
            cases += 1;
        }
        for round in 0..40_000 {
            let doc = &corpus[round % corpus.len()];
            check(&mutate(&mut rng, doc), &mut fast_ok);
            cases += 1;
        }
        assert!(cases >= 20_000);
        // Most mutated documents are still valid JSON objects; the fast path must carry them.
        assert!(
            fast_ok > 20_000,
            "fast path decoded only {fast_ok} of {cases}"
        );
    }
}

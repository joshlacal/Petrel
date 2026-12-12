//! Relay frame decoder built on `petrel_core::dagcbor`.

use std::collections::BTreeSet;

use petrel_core::Map;

use petrel_core::{Cid, DagCborError, Did, Nsid, RecordKey, Tid, Value};

use crate::limits::FirehoseFrameLimits;

mod stream;
use crate::types::{
    RelayAccountEvent, RelayCommitEvent, RelayErrorEvent, RelayEvent, RelayIdentityEvent,
    RelayInfoEvent, RelayRepoAction, RelayRepoOp, RelaySyncEvent, RelayVerifierError,
    validate_relay_sequence,
};

/// How strictly [`RelayFrameDecoder`] validates a frame.
#[derive(Debug, Clone, Copy, PartialEq, Eq, Hash)]
pub enum RelayFrameDecodingMode {
    /// Consumer behaviour: unknown header and payload fields are ignored, `#account` status is
    /// an open set, deprecated `tooBig`/`rebase`/`blobs` fields are ignored, and `prev` is
    /// optional on updates/deletes.
    Lenient,
    /// Producer conformance checking against draft-holmgren-at-repository-04: required keys
    /// present (additional fields, unknown `#account` statuses and unknown message types are
    /// allowed), `tooBig` present and false, `blobs` present as an array, `rebase` absent or
    /// false, known-inactive account statuses carry `active == false`, and `prev` is required
    /// on updates and deletes.
    Strict,
}

/// Why a frame was skipped by a stream consumer.
#[derive(Debug, Clone, PartialEq, Eq)]
pub enum IgnoredFrameReason {
    /// The header `op` is neither `1` nor `-1`.
    UnknownOperation,
    /// The header `t` names an unknown message type (`#handle`, `#migrate`, `#tombstone`, etc.).
    UnknownType,
    /// Well-formed CBOR with a known type, but the payload did not match its schema.
    UndecodablePayload(String),
    /// The frame failed framing or canonical DAG-CBOR checks (non-canonical encoding, key
    /// order, map or node limits, key collisions, trailing bytes, truncation). `operation`,
    /// `type`, and `sequence` on the ignored frame are best-effort values read leniently from
    /// the raw bytes (`operation` is `0` when the header is unreadable); the payload is the
    /// decoder error.
    MalformedFrame(String),
    /// The transport refused a message larger than its configured maximum. Nothing of the
    /// frame was read (`operation` is `0`, no type or sequence); the stream reconnects from
    /// the same cursor with backoff (see `FirehoseSubscriptionConfiguration::oversize_frame_retry_limit`).
    FrameTooLarge,
}

/// A frame the consumer skipped instead of failing on.
#[derive(Debug, Clone, PartialEq, Eq)]
pub struct EventStreamIgnoredFrame {
    pub operation: i64,
    pub r#type: Option<String>,
    pub sequence: Option<i64>,
    pub reason: IgnoredFrameReason,
}

/// The result of decoding one `com.atproto.sync.subscribeRepos` frame.
#[derive(Debug, Clone, PartialEq, Eq)]
pub enum RelayFrame {
    Event(RelayEvent),
    Ignored(EventStreamIgnoredFrame),
}

/// Header and payload after hard framing checks.
#[derive(Debug, Clone)]
pub struct ParsedRelayFrame {
    pub operation: i64,
    pub r#type: Option<String>,
    pub header_keys: BTreeSet<String>,
    pub body: Map,
    pub sequence: Option<i64>,
}

/// Canonical DAG-CBOR frame decoder for `com.atproto.sync.subscribeRepos`.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub struct RelayFrameDecoder;

impl RelayFrameDecoder {
    /// Decodes one frame into a typed event using [`RelayFrameDecodingMode::Lenient`].
    pub fn decode(frame: &[u8]) -> Result<RelayEvent, RelayVerifierError> {
        Self::decode_with_mode(frame, RelayFrameDecodingMode::Lenient)
    }

    /// Decodes one frame into a typed event with an explicit mode.
    pub fn decode_with_mode(
        frame: &[u8],
        mode: RelayFrameDecodingMode,
    ) -> Result<RelayEvent, RelayVerifierError> {
        match Self::decode_frame(frame, mode)? {
            RelayFrame::Event(event) => Ok(event),
            RelayFrame::Ignored(ignored) => Err(match ignored.reason {
                IgnoredFrameReason::UnknownOperation => RelayVerifierError::InvalidFrameHeader,
                IgnoredFrameReason::UnknownType | IgnoredFrameReason::UndecodablePayload(_) => {
                    RelayVerifierError::UnknownEventKind
                }
                // Never produced by `decode_frame` (parse failures are returned as errors).
                IgnoredFrameReason::MalformedFrame(_) => RelayVerifierError::InvalidCbor,
                IgnoredFrameReason::FrameTooLarge => RelayVerifierError::FrameTooLarge,
            }),
        }
    }

    /// Decodes one frame, returning [`RelayFrame::Ignored`] for unknown `op` and `t` values
    /// in lenient mode.
    pub fn decode_frame(
        frame: &[u8],
        mode: RelayFrameDecodingMode,
    ) -> Result<RelayFrame, RelayVerifierError> {
        // Fast path: a well-formed event of a known type, decoded straight from
        // the frame bytes. Anything else (every error and ignored frame) takes
        // the generic path below, which decides it exactly as before.
        if let Some(decoded) = stream::try_decode(frame, mode) {
            return Ok(decoded);
        }
        Self::decode_frame_generic(frame, mode)
    }

    /// [`decode_frame`](Self::decode_frame) without the streaming fast path:
    /// [`parse`](Self::parse) then [`decode_parsed`](Self::decode_parsed). The
    /// two always return the same result; this is the reference the fast path
    /// is tested against.
    pub fn decode_frame_generic(
        frame: &[u8],
        mode: RelayFrameDecodingMode,
    ) -> Result<RelayFrame, RelayVerifierError> {
        let parsed = Self::parse(frame)?;
        Self::decode_parsed(&parsed, mode)
    }

    /// Performs hard framing and canonical CBOR checks on a raw frame in a single pass.
    pub fn parse(frame: &[u8]) -> Result<ParsedRelayFrame, RelayVerifierError> {
        if frame.is_empty() {
            return Err(RelayVerifierError::TruncatedFrame);
        }
        if frame.len() > FirehoseFrameLimits::MAXIMUM_FRAME_BYTES {
            return Err(RelayVerifierError::FrameTooLarge);
        }

        // Decode header and body once via `petrel_core::dagcbor`. Floats are rejected anywhere
        // in a frame (draft-holmgren-at-repository-04 Appendix A.2: "Floating-point values are
        // not used"), so `FloatNotAllowed` maps to an invalid-CBOR frame error.
        let (header_val, remainder) = match petrel_core::dagcbor::decode_prefix_with(
            frame,
            petrel_core::dagcbor::Limits::STANDARD,
        ) {
            Ok(pair) => pair,
            Err(err) => return Err(map_dag_cbor_error(&err)),
        };

        let Value::Object(mut header_map) = header_val else {
            return Err(RelayVerifierError::InvalidFrameHeader);
        };
        check_map_invariants(&header_map)?;
        let header_keys: BTreeSet<String> = header_map.keys().cloned().collect();
        let Some(&Value::Integer(operation)) = header_map.get("op") else {
            return Err(RelayVerifierError::InvalidFrameHeader);
        };

        let raw_type = match operation {
            1 => {
                let Some(Value::String(t)) = header_map.remove("t") else {
                    return Err(RelayVerifierError::InvalidFrameHeader);
                };
                if t.is_empty() {
                    return Err(RelayVerifierError::InvalidFrameHeader);
                }
                Some(t)
            }
            -1 => None,
            _ => match header_map.remove("t") {
                Some(Value::String(t)) => Some(t),
                _ => None,
            },
        };

        if remainder.is_empty() {
            return Err(RelayVerifierError::TruncatedFrame);
        }
        let body_val = match petrel_core::dagcbor::decode_with(
            remainder,
            petrel_core::dagcbor::Limits::STANDARD,
        ) {
            Ok(val) => val,
            Err(err) => return Err(map_dag_cbor_error(&err)),
        };

        let body = match (operation, body_val) {
            (-1, Value::Object(map)) => {
                if !matches!(map.get("error"), Some(Value::String(_))) {
                    return Err(RelayVerifierError::InvalidEventBody);
                }
                check_map_invariants(&map)?;
                map
            }
            (1, Value::Object(map)) => {
                check_map_invariants(&map)?;
                map
            }
            (-1 | 1, _) => return Err(RelayVerifierError::InvalidEventBody),
            (_, Value::Object(map)) => {
                check_map_invariants(&map)?;
                map
            }
            (_, _) => Map::new(),
        };

        let sequence = if operation == -1 {
            None
        } else {
            body.get("seq").and_then(|v| match v {
                Value::Integer(s) => validate_relay_sequence(*s).ok(),
                _ => None,
            })
        };

        Ok(ParsedRelayFrame {
            operation,
            r#type: raw_type,
            header_keys,
            sequence,
            body,
        })
    }

    /// Decodes a pre-parsed frame under the given mode.
    pub fn decode_parsed(
        parsed: &ParsedRelayFrame,
        mode: RelayFrameDecodingMode,
    ) -> Result<RelayFrame, RelayVerifierError> {
        let strict = mode == RelayFrameDecodingMode::Strict;
        if parsed.operation == -1 {
            return Ok(RelayFrame::Event(RelayEvent::Error(decode_error(
                &parsed.body,
            )?)));
        }

        if parsed.operation != 1 {
            if strict {
                return Err(RelayVerifierError::InvalidFrameHeader);
            }
            return Ok(RelayFrame::Ignored(EventStreamIgnoredFrame {
                operation: parsed.operation,
                r#type: parsed.r#type.clone(),
                sequence: parsed.sequence,
                reason: IgnoredFrameReason::UnknownOperation,
            }));
        }

        let Some(raw_type) = &parsed.r#type else {
            return Err(RelayVerifierError::InvalidFrameHeader);
        };

        match raw_type.as_str() {
            "#identity" => Ok(RelayFrame::Event(RelayEvent::Identity(decode_identity(
                &parsed.body,
            )?))),
            "#account" => Ok(RelayFrame::Event(RelayEvent::Account(decode_account(
                &parsed.body,
                strict,
            )?))),
            "#sync" => Ok(RelayFrame::Event(RelayEvent::Sync(decode_sync(
                &parsed.body,
            )?))),
            "#commit" => Ok(RelayFrame::Event(RelayEvent::Commit(decode_commit(
                &parsed.body,
                strict,
            )?))),
            "#info" => Ok(RelayFrame::Event(RelayEvent::Info(decode_info(
                &parsed.body,
            )?))),
            // Consumers MUST ignore messages with unknown message types (draft §8.2.1), in
            // every mode.
            _ => Ok(RelayFrame::Ignored(EventStreamIgnoredFrame {
                operation: parsed.operation,
                r#type: Some(raw_type.clone()),
                sequence: parsed.sequence,
                reason: IgnoredFrameReason::UnknownType,
            })),
        }
    }
}

/// Header and sequence values read from a frame that failed canonical parsing.
///
/// Best effort only: produced by a permissive CBOR walk that ignores canonical-form rules
/// (minimal integers, key order, map caps, trailing bytes). Values are never used to decode
/// an event, only to label an ignored frame and to move the cursor past it.
#[derive(Debug, Clone, Default, PartialEq, Eq)]
pub(crate) struct LenientFrameHints {
    pub(crate) operation: Option<i64>,
    pub(crate) r#type: Option<String>,
    pub(crate) sequence: Option<i64>,
}

/// Reads `op`, `t`, and body `seq` from `frame` without canonical checks.
///
/// A key that appears twice with different values yields `None` for that field. The body
/// `seq` is only read for `op: 1` and must be a valid relay sequence number.
pub(crate) fn lenient_frame_hints(frame: &[u8]) -> LenientFrameHints {
    let mut hints = LenientFrameHints::default();
    let mut walker = LenientCbor {
        bytes: frame,
        offset: 0,
    };
    let mut op = Field::Unset;
    let mut ty = Field::Unset;
    let header_complete = walker
        .map_entries(|key, value| match key {
            "op" => op.observe(value.as_i64()),
            "t" => ty.observe(value.into_text()),
            _ => {}
        })
        .is_some();
    hints.operation = op.into_option();
    hints.r#type = ty.into_option();
    if !header_complete || hints.operation != Some(1) {
        return hints;
    }
    let mut seq = Field::Unset;
    // A walk that fails after `seq` was seen still yields it: the failure is past that key.
    let _ = walker.map_entries(|key, value| {
        if key == "seq" {
            seq.observe(value.as_i64());
        }
    });
    hints.sequence = seq
        .into_option()
        .and_then(|s| validate_relay_sequence(s).ok());
    hints
}

enum Field<T> {
    Unset,
    Set(T),
    Conflict,
}

impl<T: PartialEq> Field<T> {
    fn observe(&mut self, value: Option<T>) {
        *self = match (std::mem::replace(self, Self::Conflict), value) {
            (Self::Unset, Some(v)) => Self::Set(v),
            (Self::Set(old), Some(v)) if old == v => Self::Set(old),
            (Self::Unset, None) => Self::Unset,
            _ => Self::Conflict,
        };
    }

    fn into_option(self) -> Option<T> {
        match self {
            Self::Set(v) => Some(v),
            Self::Unset | Self::Conflict => None,
        }
    }
}

enum LenientItem {
    Integer(i128),
    Text(String),
    Other,
}

impl LenientItem {
    fn as_i64(&self) -> Option<i64> {
        match self {
            Self::Integer(v) => i64::try_from(*v).ok(),
            _ => None,
        }
    }

    fn into_text(self) -> Option<String> {
        match self {
            Self::Text(s) => Some(s),
            _ => None,
        }
    }
}

/// Permissive definite-length CBOR walker (no canonical-form checks, bounded nesting).
struct LenientCbor<'a> {
    bytes: &'a [u8],
    offset: usize,
}

impl LenientCbor<'_> {
    const MAX_DEPTH: usize = 64;

    fn take(&mut self, n: u64) -> Option<&[u8]> {
        let n = usize::try_from(n).ok()?;
        let end = self.offset.checked_add(n)?;
        let slice = self.bytes.get(self.offset..end)?;
        self.offset = end;
        Some(slice)
    }

    fn head(&mut self) -> Option<(u8, u64)> {
        let initial = *self.take(1)?.first()?;
        let width = match initial & 0x1f {
            info @ 0..=23 => return Some((initial >> 5, u64::from(info))),
            24 => 1,
            25 => 2,
            26 => 4,
            27 => 8,
            _ => return None,
        };
        let arg = self
            .take(width)?
            .iter()
            .fold(0_u64, |acc, b| (acc << 8) | u64::from(*b));
        Some((initial >> 5, arg))
    }

    fn item(&mut self, depth: usize) -> Option<LenientItem> {
        if depth > Self::MAX_DEPTH {
            return None;
        }
        let (major, arg) = self.head()?;
        match major {
            0 => Some(LenientItem::Integer(i128::from(arg))),
            1 => Some(LenientItem::Integer(-1 - i128::from(arg))),
            2 => self.take(arg).map(|_| LenientItem::Other),
            3 => {
                let raw = self.take(arg)?;
                Some(
                    std::str::from_utf8(raw)
                        .map_or(LenientItem::Other, |s| LenientItem::Text(s.to_owned())),
                )
            }
            4 => {
                for _ in 0..arg {
                    self.item(depth + 1)?;
                }
                Some(LenientItem::Other)
            }
            5 => {
                for _ in 0..arg {
                    self.item(depth + 1)?;
                    self.item(depth + 1)?;
                }
                Some(LenientItem::Other)
            }
            6 => self.item(depth + 1).map(|_| LenientItem::Other),
            // Simple values and floats: the argument bytes were consumed by `head`.
            _ => Some(LenientItem::Other),
        }
    }

    /// Walks one top-level map, passing text keys and their values to `visit`. Returns `None`
    /// if the next item is not a map or the walk hits malformed or truncated input.
    fn map_entries(&mut self, mut visit: impl FnMut(&str, LenientItem)) -> Option<()> {
        let (major, entries) = self.head()?;
        if major != 5 {
            return None;
        }
        for _ in 0..entries {
            let key = self.item(1)?;
            let value = self.item(1)?;
            if let LenientItem::Text(key) = key {
                visit(&key, value);
            }
        }
        Some(())
    }
}

fn check_map_invariants(map: &Map) -> Result<(), RelayVerifierError> {
    if map.len() > 128 {
        return Err(RelayVerifierError::InvalidCbor);
    }
    check_unicode_key_collisions(map)?;
    for value in map.values() {
        check_value_invariants(value)?;
    }
    Ok(())
}

fn check_value_invariants(value: &Value) -> Result<(), RelayVerifierError> {
    match value {
        Value::Array(items) => {
            for item in items {
                check_value_invariants(item)?;
            }
            Ok(())
        }
        Value::Object(map) => check_map_invariants(map),
        _ => Ok(()),
    }
}

/// Rejects canonically equivalent UTF-8 spellings (e.g. NFC `\u{E9}` vs NFD `e\u{301}`)
/// matching Swift's `RelayCBORMap` guard.
fn check_unicode_key_collisions(map: &Map) -> Result<(), RelayVerifierError> {
    if map.len() < 2 || map.keys().all(|k| k.is_ascii()) {
        return Ok(());
    }
    let mut normalized = BTreeSet::new();
    for key in map.keys() {
        let canon = canonicalize_map_key_nfd(key);
        if !normalized.insert(canon) {
            return Err(RelayVerifierError::InvalidCbor);
        }
    }
    Ok(())
}

/// Canonical NFD normalizer for map-key collision detection without external Unicode crates.
///
/// Covers all Latin-1 Supplement precomposed characters (`U+00C0..=U+00FF`), all 11,172
/// Hangul syllables (`U+AC00..=U+D7A3`, UAX #15 §12), common canonical singletons
/// (`Å`, `Ω`, `K`), and canonical combining class (CCC) reordering for `U+0300..=U+036F`.
fn canonicalize_map_key_nfd(s: &str) -> String {
    if s.is_ascii() {
        return s.to_owned();
    }
    let mut chars = Vec::with_capacity(s.len());
    for c in s.chars() {
        decompose_canonical(c, &mut chars);
    }
    // Canonical Ordering Algorithm (UAX #15): stable-sort consecutive combining marks by CCC.
    let mut i = 0;
    while i < chars.len() {
        if combining_class(chars[i]) == 0 {
            i += 1;
            continue;
        }
        let start = i;
        while i < chars.len() && combining_class(chars[i]) != 0 {
            i += 1;
        }
        chars[start..i].sort_by_key(|&ch| combining_class(ch));
    }
    chars.into_iter().collect()
}

fn decompose_canonical(c: char, out: &mut Vec<char>) {
    // Hangul algorithmic NFD decomposition (UAX #15 §12): U+AC00..=U+D7A3.
    const S_BASE: u32 = 0xAC00;
    const L_BASE: u32 = 0x1100;
    const V_BASE: u32 = 0x1161;
    const T_BASE: u32 = 0x11A7;
    const V_COUNT: u32 = 21;
    const T_COUNT: u32 = 28;
    const N_COUNT: u32 = V_COUNT * T_COUNT; // 588
    const S_COUNT: u32 = 19 * N_COUNT; // 11172

    let cp = c as u32;

    if (S_BASE..S_BASE + S_COUNT).contains(&cp) {
        let s_index = cp - S_BASE;
        let l = L_BASE + s_index / N_COUNT;
        let v = V_BASE + (s_index % N_COUNT) / T_COUNT;
        let t = s_index % T_COUNT;
        if let Some(ch) = char::from_u32(l) {
            out.push(ch);
        }
        if let Some(ch) = char::from_u32(v) {
            out.push(ch);
        }
        if t != 0
            && let Some(ch) = char::from_u32(T_BASE + t)
        {
            out.push(ch);
        }
        return;
    }

    match c {
        '\u{00C0}' => out.extend(['A', '\u{0300}']),
        '\u{00C1}' => out.extend(['A', '\u{0301}']),
        '\u{00C2}' => out.extend(['A', '\u{0302}']),
        '\u{00C3}' => out.extend(['A', '\u{0303}']),
        '\u{00C4}' => out.extend(['A', '\u{0308}']),
        '\u{00C5}' | '\u{212B}' => out.extend(['A', '\u{030A}']),
        '\u{00C7}' => out.extend(['C', '\u{0327}']),
        '\u{00C8}' => out.extend(['E', '\u{0300}']),
        '\u{00C9}' => out.extend(['E', '\u{0301}']),
        '\u{00CA}' => out.extend(['E', '\u{0302}']),
        '\u{00CB}' => out.extend(['E', '\u{0308}']),
        '\u{00CC}' => out.extend(['I', '\u{0300}']),
        '\u{00CD}' => out.extend(['I', '\u{0301}']),
        '\u{00CE}' => out.extend(['I', '\u{0302}']),
        '\u{00CF}' => out.extend(['I', '\u{0308}']),
        '\u{00D1}' => out.extend(['N', '\u{0303}']),
        '\u{00D2}' => out.extend(['O', '\u{0300}']),
        '\u{00D3}' => out.extend(['O', '\u{0301}']),
        '\u{00D4}' => out.extend(['O', '\u{0302}']),
        '\u{00D5}' => out.extend(['O', '\u{0303}']),
        '\u{00D6}' => out.extend(['O', '\u{0308}']),
        '\u{00D9}' => out.extend(['U', '\u{0300}']),
        '\u{00DA}' => out.extend(['U', '\u{0301}']),
        '\u{00DB}' => out.extend(['U', '\u{0302}']),
        '\u{00DC}' => out.extend(['U', '\u{0308}']),
        '\u{00DD}' => out.extend(['Y', '\u{0301}']),
        '\u{00E0}' => out.extend(['a', '\u{0300}']),
        '\u{00E1}' => out.extend(['a', '\u{0301}']),
        '\u{00E2}' => out.extend(['a', '\u{0302}']),
        '\u{00E3}' => out.extend(['a', '\u{0303}']),
        '\u{00E4}' => out.extend(['a', '\u{0308}']),
        '\u{00E5}' => out.extend(['a', '\u{030A}']),
        '\u{00E7}' => out.extend(['c', '\u{0327}']),
        '\u{00E8}' => out.extend(['e', '\u{0300}']),
        '\u{00E9}' => out.extend(['e', '\u{0301}']),
        '\u{00EA}' => out.extend(['e', '\u{0302}']),
        '\u{00EB}' => out.extend(['e', '\u{0308}']),
        '\u{00EC}' => out.extend(['i', '\u{0300}']),
        '\u{00ED}' => out.extend(['i', '\u{0301}']),
        '\u{00EE}' => out.extend(['i', '\u{0302}']),
        '\u{00EF}' => out.extend(['i', '\u{0308}']),
        '\u{00F1}' => out.extend(['n', '\u{0303}']),
        '\u{00F2}' => out.extend(['o', '\u{0300}']),
        '\u{00F3}' => out.extend(['o', '\u{0301}']),
        '\u{00F4}' => out.extend(['o', '\u{0302}']),
        '\u{00F5}' => out.extend(['o', '\u{0303}']),
        '\u{00F6}' => out.extend(['o', '\u{0308}']),
        '\u{00F9}' => out.extend(['u', '\u{0300}']),
        '\u{00FA}' => out.extend(['u', '\u{0301}']),
        '\u{00FB}' => out.extend(['u', '\u{0302}']),
        '\u{00FC}' => out.extend(['u', '\u{0308}']),
        '\u{00FD}' => out.extend(['y', '\u{0301}']),
        '\u{00FF}' => out.extend(['y', '\u{0308}']),
        '\u{2126}' => out.push('\u{03A9}'),
        '\u{212A}' => out.push('K'),
        other => out.push(other),
    }
}

/// Canonical Combining Class (CCC) for the Combining Diacritical Marks block (`U+0300..=U+036F`).
fn combining_class(c: char) -> u8 {
    match c as u32 {
        0x0334..=0x0338 => 1,
        0x0321 | 0x0322 | 0x0327 | 0x0328 => 202,
        0x031B => 216,
        0x0316..=0x0319
        | 0x031C..=0x0320
        | 0x0323..=0x0326
        | 0x0329..=0x0333
        | 0x0339..=0x033C
        | 0x0347..=0x0349
        | 0x034D
        | 0x034E
        | 0x0353..=0x0356
        | 0x0359
        | 0x035A => 220,
        0x0300..=0x0314
        | 0x033D..=0x0344
        | 0x0346
        | 0x034A..=0x034C
        | 0x0350..=0x0352
        | 0x0357
        | 0x035B
        | 0x0363..=0x036F => 230,
        0x0315 | 0x031A | 0x0358 => 232,
        0x035C | 0x035F | 0x0362 => 233,
        0x035D | 0x035E | 0x0360 | 0x0361 => 234,
        0x0345 => 240,
        _ => 0,
    }
}

fn map_dag_cbor_error(err: &DagCborError) -> RelayVerifierError {
    match err {
        DagCborError::UnexpectedEof | DagCborError::LengthExceedsInput => {
            RelayVerifierError::TruncatedFrame
        }
        DagCborError::TrailingBytes => RelayVerifierError::TrailingFrameBytes,
        DagCborError::KeyOrder | DagCborError::NonMinimalEncoding => {
            RelayVerifierError::NonCanonicalCbor
        }
        DagCborError::InvalidLink(_) => RelayVerifierError::InvalidCidLink,
        _ => RelayVerifierError::InvalidCbor,
    }
}

/// Requires every key in `required`; additional fields are always tolerated (producers MAY
/// include them).
fn require_keys(map: &Map, required: &[&str]) -> Result<(), RelayVerifierError> {
    for key in required {
        if !map.contains_key(key) {
            return Err(RelayVerifierError::InvalidEventBody);
        }
    }
    Ok(())
}

fn required_text(map: &Map, key: &str) -> Result<String, RelayVerifierError> {
    match map.get(key) {
        Some(Value::String(s)) if !s.is_empty() => Ok(s.clone()),
        _ => Err(RelayVerifierError::InvalidEventBody),
    }
}

fn optional_text(map: &Map, key: &str) -> Result<Option<String>, RelayVerifierError> {
    match map.get(key) {
        None | Some(Value::Null) => Ok(None),
        Some(Value::String(s)) if !s.is_empty() => Ok(Some(s.clone())),
        _ => Err(RelayVerifierError::InvalidEventBody),
    }
}

fn required_sequence(map: &Map) -> Result<i64, RelayVerifierError> {
    let Some(Value::Integer(seq)) = map.get("seq") else {
        return Err(RelayVerifierError::InvalidEventBody);
    };
    validate_relay_sequence(*seq)
}

fn required_did(map: &Map, key: &str) -> Result<String, RelayVerifierError> {
    let text = required_text(map, key)?;
    Did::parse(&text).map_err(|_| RelayVerifierError::InvalidEventBody)?;
    Ok(text)
}

fn required_rev(map: &Map, key: &str) -> Result<String, RelayVerifierError> {
    let text = required_text(map, key)?;
    Tid::parse(&text).map_err(|_| RelayVerifierError::InvalidEventBody)?;
    Ok(text)
}

fn require_repo_cid(value: Option<&Value>) -> Result<Cid, RelayVerifierError> {
    let Some(Value::Link(cid)) = value else {
        return Err(RelayVerifierError::InvalidCidLink);
    };
    if cid.blessed_kind() != Some(petrel_core::cid::BlessedKind::DagCbor) {
        return Err(RelayVerifierError::InvalidCidLink);
    }
    Ok(cid.clone())
}

fn decode_identity(body: &Map) -> Result<RelayIdentityEvent, RelayVerifierError> {
    require_keys(body, &["seq", "did", "time"])?;
    Ok(RelayIdentityEvent {
        seq: required_sequence(body)?,
        did: required_did(body, "did")?,
        time: required_text(body, "time")?,
        handle: optional_text(body, "handle")?,
    })
}

fn decode_account(body: &Map, strict: bool) -> Result<RelayAccountEvent, RelayVerifierError> {
    require_keys(body, &["seq", "did", "time", "active"])?;
    let Some(&Value::Bool(active)) = body.get("active") else {
        return Err(RelayVerifierError::InvalidEventBody);
    };
    let status = optional_text(body, "status")?;
    if strict {
        // Known inactive statuses require `active == false`. The status set is open and
        // `active` may be true for `desynchronized`/`throttled`, so nothing else is coupled.
        const INACTIVE: &[&str] = &["deactivated", "suspended", "takendown", "deleted"];
        if active && status.as_deref().is_some_and(|s| INACTIVE.contains(&s)) {
            return Err(RelayVerifierError::InvalidAccountStatus);
        }
    }
    Ok(RelayAccountEvent {
        seq: required_sequence(body)?,
        did: required_did(body, "did")?,
        time: required_text(body, "time")?,
        active,
        status,
    })
}

fn decode_sync(body: &Map) -> Result<RelaySyncEvent, RelayVerifierError> {
    require_keys(body, &["seq", "did", "blocks", "rev", "time"])?;
    let Some(Value::Bytes(blocks)) = body.get("blocks") else {
        return Err(RelayVerifierError::InvalidEventBody);
    };
    if blocks.len() > FirehoseFrameLimits::MAXIMUM_SYNC_BLOCKS_BYTES {
        return Err(RelayVerifierError::SyncBlocksTooLarge);
    }
    Ok(RelaySyncEvent {
        seq: required_sequence(body)?,
        did: required_did(body, "did")?,
        blocks: blocks.clone(),
        rev: required_rev(body, "rev")?,
        time: required_text(body, "time")?,
    })
}

fn decode_commit(body: &Map, strict: bool) -> Result<RelayCommitEvent, RelayVerifierError> {
    if strict {
        require_keys(
            body,
            &[
                "seq", "tooBig", "repo", "commit", "rev", "since", "blocks", "ops", "blobs", "time",
            ],
        )?;
        // `rebase` was removed from the draft; if a legacy producer still sends it, it is false.
        if body
            .get("rebase")
            .is_some_and(|v| !matches!(v, Value::Bool(false)))
        {
            return Err(RelayVerifierError::InvalidEventBody);
        }
        let Some(Value::Bool(false)) = body.get("tooBig") else {
            return Err(RelayVerifierError::InvalidEventBody);
        };
        // `blobs` is deprecated: it must be an array, but its contents are ignored.
        if !matches!(body.get("blobs"), Some(Value::Array(_))) {
            return Err(RelayVerifierError::InvalidEventBody);
        }
    } else {
        require_keys(
            body,
            &["seq", "repo", "commit", "rev", "blocks", "ops", "time"],
        )?;
    }

    let Some(Value::Bytes(blocks)) = body.get("blocks") else {
        return Err(RelayVerifierError::InvalidEventBody);
    };
    let Some(Value::Array(op_values)) = body.get("ops") else {
        return Err(RelayVerifierError::InvalidEventBody);
    };
    if blocks.len() > FirehoseFrameLimits::MAXIMUM_COMMIT_BLOCKS_BYTES {
        return Err(RelayVerifierError::CommitBlocksTooLarge);
    }
    if op_values.len() > FirehoseFrameLimits::MAXIMUM_OPS {
        return Err(RelayVerifierError::TooManyOperations);
    }

    let since = match body.get("since") {
        None if !strict => None,
        Some(Value::Null) => None,
        Some(Value::String(_)) => Some(required_rev(body, "since")?),
        _ => return Err(RelayVerifierError::InvalidEventBody),
    };

    let prev_data_cid = match body.get("prevData") {
        None => None,
        Some(val) => Some(require_repo_cid(Some(val))?),
    };

    let mut ops = Vec::with_capacity(op_values.len());
    for op_val in op_values {
        ops.push(decode_operation(op_val, strict)?);
    }

    Ok(RelayCommitEvent {
        seq: required_sequence(body)?,
        repo: required_did(body, "repo")?,
        commit_cid: require_repo_cid(body.get("commit"))?,
        rev: required_rev(body, "rev")?,
        since,
        blocks: blocks.clone(),
        ops,
        prev_data_cid,
        time: required_text(body, "time")?,
    })
}

fn decode_operation(encoded: &Value, strict: bool) -> Result<RelayRepoOp, RelayVerifierError> {
    let Value::Object(map) = encoded else {
        return Err(RelayVerifierError::InvalidRepositoryOperation);
    };
    require_keys(map, &["action", "path", "cid"])
        .map_err(|_| RelayVerifierError::InvalidRepositoryOperation)?;

    let Some(Value::String(action_text)) = map.get("action") else {
        return Err(RelayVerifierError::InvalidRepositoryOperation);
    };
    let Some(action) = RelayRepoAction::from_wire(action_text) else {
        return Err(RelayVerifierError::InvalidRepositoryOperation);
    };
    let Some(Value::String(path_text)) = map.get("path") else {
        return Err(RelayVerifierError::InvalidRepositoryOperation);
    };

    if strict {
        let Some((collection, rkey)) = path_text.split_once('/') else {
            return Err(RelayVerifierError::InvalidRepositoryOperation);
        };
        if Nsid::parse(collection).is_err() || RecordKey::parse(rkey).is_err() {
            return Err(RelayVerifierError::InvalidRepositoryOperation);
        }
    } else {
        let mut parts = path_text.split('/');
        let first = parts.next();
        let second = parts.next();
        if first.is_none_or(str::is_empty)
            || second.is_none_or(str::is_empty)
            || parts.next().is_some()
        {
            return Err(RelayVerifierError::InvalidRepositoryOperation);
        }
    }

    let current = match map.get("cid") {
        Some(Value::Null) => None,
        Some(Value::Link(_)) => Some(require_repo_cid(map.get("cid"))?),
        _ => return Err(RelayVerifierError::InvalidRepositoryOperation),
    };
    let previous = match map.get("prev") {
        None => None,
        Some(val) => Some(require_repo_cid(Some(val))?),
    };

    match action {
        RelayRepoAction::Create if current.is_some() && previous.is_none() => {}
        RelayRepoAction::Update if current.is_some() && (previous.is_some() || !strict) => {}
        RelayRepoAction::Delete if current.is_none() && (previous.is_some() || !strict) => {}
        _ => return Err(RelayVerifierError::InvalidRepositoryOperation),
    }

    Ok(RelayRepoOp {
        action,
        path: path_text.clone(),
        cid: current,
        prev: previous,
    })
}

fn decode_info(body: &Map) -> Result<RelayInfoEvent, RelayVerifierError> {
    require_keys(body, &["name"])?;
    Ok(RelayInfoEvent {
        name: required_text(body, "name")?,
        message: optional_text(body, "message")?,
    })
}

fn decode_error(body: &Map) -> Result<RelayErrorEvent, RelayVerifierError> {
    require_keys(body, &["error"])?;
    Ok(RelayErrorEvent {
        error: required_text(body, "error")?,
        message: optional_text(body, "message")?,
    })
}

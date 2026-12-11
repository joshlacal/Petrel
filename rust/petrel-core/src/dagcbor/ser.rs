//! Typed DAG-CBOR encoding through [`ToValue::serialize_value`], without an
//! intermediate [`Value`](crate::Value) tree.
//!
//! The serializer writes each item as it arrives. A map writes its head from
//! the length hint, then its entries in the order they are streamed; at the
//! end of the map the entries are reordered in place into canonical order
//! (length, then bytewise), so only one map level is buffered at a time.
//!
//! While this encoder runs, the data model's own link and byte types (and
//! [`Value::Link`](crate::Value::Link) / [`Value::Bytes`](crate::Value::Bytes))
//! stream their binary form through private newtype names instead of their
//! JSON wrapper objects. A thread-local flag scopes that to this encoder, so
//! every other serializer sees exactly the JSON form it saw before.
//!
//! Otherwise the streamed form is the JSON form, so a one-entry map whose key is
//! `$link` or `$bytes` and whose value is text is read back as a link or a
//! byte string, exactly as the JSON reader would. The generic
//! [`Value`](crate::Value) serializer refuses to stream a map that would read
//! back that way, so no data map is mistaken for one.
//!
//! This is a fast path only. Anything it does not handle exactly as
//! [`encode`](super::encode) would (floats, a missing length hint, a repeated
//! key, a serde shape the data model has no form for) stops it, and the
//! caller falls back to building a [`Value`](crate::Value). The bytes it
//! produces are therefore those of `try_encode(&value.to_value()?)`, and every
//! refusal comes from that path.
use std::cell::Cell;
use std::fmt;

use serde::Serialize;
use serde::ser::{self, Impossible};

use super::{canonical_order, write_head};
use crate::cid::Cid;
use crate::serde_bridge::ToValue;

/// Encodes `value` as canonical DAG-CBOR through its streaming serializer.
/// `None` means the fast path stopped and the caller must use the `Value`
/// path, which decides the result.
pub fn encode_streaming<T: ToValue + ?Sized>(value: &T) -> Option<Vec<u8>> {
    let mut encoder = Encoder {
        out: Vec::with_capacity(256),
        entries: Vec::with_capacity(32),
        scratch: Vec::with_capacity(256),
        pending: None,
    };
    let _direct = DirectGuard::enter();
    value.serialize_value(&mut encoder).ok()?;
    Some(encoder.out)
}

const LINK_TOKEN: &str = "$petrel::dagcbor::ser::Link";
const BYTES_TOKEN: &str = "$petrel::dagcbor::ser::Bytes";

thread_local! {
    static DIRECT: Cell<bool> = const { Cell::new(false) };
}

/// Whether the serializer now running on this thread is this encoder, so a
/// link or byte string may stream its binary form.
#[inline]
pub(crate) fn direct() -> bool {
    DIRECT.with(Cell::get)
}

struct DirectGuard(bool);

impl DirectGuard {
    fn enter() -> Self {
        Self(DIRECT.with(|flag| flag.replace(true)))
    }
}

impl Drop for DirectGuard {
    fn drop(&mut self) {
        DIRECT.with(|flag| flag.set(self.0));
    }
}

struct RawBytes<'a>(&'a [u8]);

impl Serialize for RawBytes<'_> {
    fn serialize<S: ser::Serializer>(&self, serializer: S) -> Result<S::Ok, S::Error> {
        serializer.serialize_bytes(self.0)
    }
}

/// Streams a link in direct mode: see [`direct`].
pub(crate) fn serialize_link<S: ser::Serializer>(
    serializer: S,
    cid: &Cid,
) -> Result<S::Ok, S::Error> {
    serializer.serialize_newtype_struct(LINK_TOKEN, &RawBytes(cid.as_bytes()))
}

/// Streams a byte string in direct mode: see [`direct`].
pub(crate) fn serialize_raw_bytes<S: ser::Serializer>(
    serializer: S,
    bytes: &[u8],
) -> Result<S::Ok, S::Error> {
    serializer.serialize_newtype_struct(BYTES_TOKEN, &RawBytes(bytes))
}

#[derive(Clone, Copy, PartialEq, Eq)]
enum Pending {
    Link,
    Bytes,
}

/// Stops the fast path. Carries nothing: the `Value` path reports the error.
#[derive(Debug)]
pub(crate) struct Fallback;

impl fmt::Display for Fallback {
    fn fmt(&self, f: &mut fmt::Formatter<'_>) -> fmt::Result {
        f.write_str("value has no direct DAG-CBOR form")
    }
}

impl std::error::Error for Fallback {}

impl ser::Error for Fallback {
    fn custom<T: fmt::Display>(_msg: T) -> Self {
        Self
    }
}

/// One streamed map entry, as absolute offsets into `Encoder::out`.
#[derive(Clone, Copy)]
struct Entry {
    /// Start of the key's head.
    start: usize,
    /// Start of the key's text.
    text: usize,
    /// Start of the value (end of the key).
    value: usize,
    /// End of the value.
    end: usize,
}

struct Encoder {
    out: Vec<u8>,
    /// Entries of every open map, innermost last.
    entries: Vec<Entry>,
    /// Copy of one map body while it is rewritten in canonical order.
    scratch: Vec<u8>,
    /// Set by a direct-mode newtype for the byte string it streams next.
    pending: Option<Pending>,
}

/// Reads one definite head at the start of `bytes`: `(major, argument, head length)`.
fn read_head(bytes: &[u8]) -> Option<(u8, u64, usize)> {
    let first = *bytes.first()?;
    let (major, info) = (first >> 5, first & 0x1f);
    let width = match info {
        0..=23 => return Some((major, u64::from(info), 1)),
        24 => 1,
        25 => 2,
        26 => 4,
        27 => 8,
        _ => return None,
    };
    let arg = bytes.get(1..=width)?;
    let mut buf = [0_u8; 8];
    buf[8 - width..].copy_from_slice(arg);
    Some((major, u64::from_be_bytes(buf), 1 + width))
}

/// The text of a complete text-string item, if `bytes` is exactly one.
fn whole_text(bytes: &[u8]) -> Option<&str> {
    let (major, len, head) = read_head(bytes)?;
    if major != 3 || usize::try_from(len).ok()? != bytes.len() - head {
        return None;
    }
    std::str::from_utf8(&bytes[head..]).ok()
}

impl Encoder {
    fn write_integer(&mut self, n: i64) {
        if n >= 0 {
            write_head(0, n.unsigned_abs(), &mut self.out);
        } else {
            write_head(1, n.unsigned_abs() - 1, &mut self.out);
        }
    }

    fn key_text(&self, entry: Entry) -> &[u8] {
        &self.out[entry.text..entry.value]
    }

    /// Finishes the map whose head starts at `head` and whose entries start
    /// at `self.entries[base..]`.
    fn finish_map(&mut self, head: usize, body: usize, base: usize) -> Result<(), Fallback> {
        let count = self.entries.len() - base;
        if count == 1 {
            let entry = self.entries[base];
            let key = self.key_text(entry);
            if key == b"$link" || key == b"$bytes" {
                let is_link = key == b"$link";
                if let Some(text) = whole_text(&self.out[entry.value..entry.end]) {
                    let replacement = if is_link {
                        Replacement::Link(Cid::parse(text).map_err(|_| Fallback)?)
                    } else {
                        Replacement::Bytes(crate::value::decode_base64(text).map_err(|_| Fallback)?)
                    };
                    self.out.truncate(head);
                    match replacement {
                        Replacement::Link(cid) => {
                            write_head(6, 42, &mut self.out);
                            write_head(2, cid.as_bytes().len() as u64 + 1, &mut self.out);
                            self.out.push(0);
                            self.out.extend_from_slice(cid.as_bytes());
                        }
                        Replacement::Bytes(bytes) => {
                            write_head(2, bytes.len() as u64, &mut self.out);
                            self.out.extend_from_slice(&bytes);
                        }
                    }
                }
            }
            self.entries.truncate(base);
            return Ok(());
        }
        if count > 1 {
            let mut sorted = true;
            for pair in self.entries[base..].windows(2) {
                match canonical_order(self.key_text(pair[0]), self.key_text(pair[1])) {
                    std::cmp::Ordering::Less => {}
                    std::cmp::Ordering::Equal => return Err(Fallback),
                    std::cmp::Ordering::Greater => sorted = false,
                }
            }
            if !sorted {
                let out = &self.out;
                self.entries[base..].sort_unstable_by(|a, b| {
                    canonical_order(&out[a.text..a.value], &out[b.text..b.value])
                });
                for pair in self.entries[base..].windows(2) {
                    if self.key_text(pair[0]) == self.key_text(pair[1]) {
                        return Err(Fallback);
                    }
                }
                self.scratch.clear();
                self.scratch.extend_from_slice(&self.out[body..]);
                self.out.truncate(body);
                for entry in &self.entries[base..] {
                    self.out
                        .extend_from_slice(&self.scratch[entry.start - body..entry.end - body]);
                }
            }
        }
        self.entries.truncate(base);
        Ok(())
    }
}

enum Replacement {
    Link(Cid),
    Bytes(Vec<u8>),
}

impl<'a> ser::Serializer for &'a mut Encoder {
    type Ok = ();
    type Error = Fallback;
    type SerializeSeq = SeqEncoder<'a>;
    type SerializeTuple = Impossible<(), Fallback>;
    type SerializeTupleStruct = Impossible<(), Fallback>;
    type SerializeTupleVariant = Impossible<(), Fallback>;
    type SerializeMap = MapEncoder<'a>;
    type SerializeStruct = Impossible<(), Fallback>;
    type SerializeStructVariant = Impossible<(), Fallback>;

    fn is_human_readable(&self) -> bool {
        // The streamed form is the JSON form; see the module docs.
        true
    }

    fn serialize_bool(self, v: bool) -> Result<(), Fallback> {
        self.out.push(if v { 0xf5 } else { 0xf4 });
        Ok(())
    }

    fn serialize_i8(self, v: i8) -> Result<(), Fallback> {
        self.serialize_i64(i64::from(v))
    }

    fn serialize_i16(self, v: i16) -> Result<(), Fallback> {
        self.serialize_i64(i64::from(v))
    }

    fn serialize_i32(self, v: i32) -> Result<(), Fallback> {
        self.serialize_i64(i64::from(v))
    }

    fn serialize_i64(self, v: i64) -> Result<(), Fallback> {
        self.write_integer(v);
        Ok(())
    }

    fn serialize_u8(self, v: u8) -> Result<(), Fallback> {
        self.serialize_i64(i64::from(v))
    }

    fn serialize_u16(self, v: u16) -> Result<(), Fallback> {
        self.serialize_i64(i64::from(v))
    }

    fn serialize_u32(self, v: u32) -> Result<(), Fallback> {
        self.serialize_i64(i64::from(v))
    }

    fn serialize_u64(self, v: u64) -> Result<(), Fallback> {
        // `Value::Integer` is an `i64`.
        self.serialize_i64(i64::try_from(v).map_err(|_| Fallback)?)
    }

    fn serialize_f32(self, _v: f32) -> Result<(), Fallback> {
        Err(Fallback)
    }

    fn serialize_f64(self, _v: f64) -> Result<(), Fallback> {
        Err(Fallback)
    }

    fn serialize_char(self, _v: char) -> Result<(), Fallback> {
        Err(Fallback)
    }

    fn serialize_str(self, v: &str) -> Result<(), Fallback> {
        write_head(3, v.len() as u64, &mut self.out);
        self.out.extend_from_slice(v.as_bytes());
        Ok(())
    }

    fn serialize_bytes(self, v: &[u8]) -> Result<(), Fallback> {
        match self.pending.take().ok_or(Fallback)? {
            Pending::Link => {
                write_head(6, 42, &mut self.out);
                write_head(2, v.len() as u64 + 1, &mut self.out);
                self.out.push(0);
            }
            Pending::Bytes => write_head(2, v.len() as u64, &mut self.out),
        }
        self.out.extend_from_slice(v);
        Ok(())
    }

    fn serialize_none(self) -> Result<(), Fallback> {
        self.serialize_unit()
    }

    fn serialize_some<T: ?Sized + Serialize>(self, value: &T) -> Result<(), Fallback> {
        value.serialize(self)
    }

    fn serialize_unit(self) -> Result<(), Fallback> {
        self.out.push(0xf6);
        Ok(())
    }

    fn serialize_unit_struct(self, _name: &'static str) -> Result<(), Fallback> {
        Err(Fallback)
    }

    fn serialize_unit_variant(
        self,
        _name: &'static str,
        _index: u32,
        _variant: &'static str,
    ) -> Result<(), Fallback> {
        Err(Fallback)
    }

    fn serialize_newtype_struct<T: ?Sized + Serialize>(
        self,
        name: &'static str,
        value: &T,
    ) -> Result<(), Fallback> {
        let pending = match name {
            LINK_TOKEN => Some(Pending::Link),
            BYTES_TOKEN => Some(Pending::Bytes),
            // Transparent, as in the JSON form.
            _ => None,
        };
        if self.pending.is_some() {
            return Err(Fallback);
        }
        self.pending = pending;
        value.serialize(&mut *self)?;
        // The direct-mode newtype streams exactly one byte string.
        if self.pending.is_some() {
            return Err(Fallback);
        }
        Ok(())
    }

    fn serialize_newtype_variant<T: ?Sized + Serialize>(
        self,
        _name: &'static str,
        _index: u32,
        _variant: &'static str,
        _value: &T,
    ) -> Result<(), Fallback> {
        Err(Fallback)
    }

    fn serialize_seq(self, len: Option<usize>) -> Result<SeqEncoder<'a>, Fallback> {
        let len = len.ok_or(Fallback)?;
        write_head(4, len as u64, &mut self.out);
        Ok(SeqEncoder {
            encoder: self,
            remaining: len,
        })
    }

    fn serialize_tuple(self, _len: usize) -> Result<Self::SerializeTuple, Fallback> {
        Err(Fallback)
    }

    fn serialize_tuple_struct(
        self,
        _name: &'static str,
        _len: usize,
    ) -> Result<Self::SerializeTupleStruct, Fallback> {
        Err(Fallback)
    }

    fn serialize_tuple_variant(
        self,
        _name: &'static str,
        _index: u32,
        _variant: &'static str,
        _len: usize,
    ) -> Result<Self::SerializeTupleVariant, Fallback> {
        Err(Fallback)
    }

    fn serialize_map(self, len: Option<usize>) -> Result<MapEncoder<'a>, Fallback> {
        let len = len.ok_or(Fallback)?;
        let head = self.out.len();
        write_head(5, len as u64, &mut self.out);
        let body = self.out.len();
        let base = self.entries.len();
        Ok(MapEncoder {
            encoder: self,
            declared: len,
            head,
            body,
            base,
            key: None,
        })
    }

    fn serialize_struct(
        self,
        _name: &'static str,
        _len: usize,
    ) -> Result<Self::SerializeStruct, Fallback> {
        Err(Fallback)
    }

    fn serialize_struct_variant(
        self,
        _name: &'static str,
        _index: u32,
        _variant: &'static str,
        _len: usize,
    ) -> Result<Self::SerializeStructVariant, Fallback> {
        Err(Fallback)
    }
}

pub(crate) struct SeqEncoder<'a> {
    encoder: &'a mut Encoder,
    remaining: usize,
}

impl ser::SerializeSeq for SeqEncoder<'_> {
    type Ok = ();
    type Error = Fallback;

    fn serialize_element<T: ?Sized + Serialize>(&mut self, value: &T) -> Result<(), Fallback> {
        self.remaining = self.remaining.checked_sub(1).ok_or(Fallback)?;
        value.serialize(&mut *self.encoder)
    }

    fn end(self) -> Result<(), Fallback> {
        if self.remaining == 0 {
            Ok(())
        } else {
            Err(Fallback)
        }
    }
}

pub(crate) struct MapEncoder<'a> {
    encoder: &'a mut Encoder,
    declared: usize,
    head: usize,
    body: usize,
    base: usize,
    /// `(key head start, key text start)` of the key awaiting its value.
    key: Option<(usize, usize)>,
}

impl ser::SerializeMap for MapEncoder<'_> {
    type Ok = ();
    type Error = Fallback;

    fn serialize_key<T: ?Sized + Serialize>(&mut self, key: &T) -> Result<(), Fallback> {
        if self.key.is_some() {
            return Err(Fallback);
        }
        let start = self.encoder.out.len();
        key.serialize(&mut *self.encoder)?;
        // Keys must be text: a key written as anything else stops here.
        let (major, len, head) = read_head(&self.encoder.out[start..]).ok_or(Fallback)?;
        if major != 3 || usize::try_from(len).ok() != Some(self.encoder.out.len() - start - head) {
            return Err(Fallback);
        }
        self.key = Some((start, start + head));
        Ok(())
    }

    fn serialize_value<T: ?Sized + Serialize>(&mut self, value: &T) -> Result<(), Fallback> {
        let (start, text) = self.key.take().ok_or(Fallback)?;
        let value_start = self.encoder.out.len();
        value.serialize(&mut *self.encoder)?;
        self.encoder.entries.push(Entry {
            start,
            text,
            value: value_start,
            end: self.encoder.out.len(),
        });
        Ok(())
    }

    fn end(self) -> Result<(), Fallback> {
        if self.key.is_some() || self.encoder.entries.len() - self.base != self.declared {
            return Err(Fallback);
        }
        self.encoder.finish_map(self.head, self.body, self.base)
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    use crate::map::Map;
    use crate::value::{Bytes, CidLink, Value};

    fn old_path(value: &Value) -> Option<Vec<u8>> {
        super::super::try_encode(value).ok()
    }

    fn object(entries: Vec<(&str, Value)>) -> Value {
        let mut map = Map::new();
        for (key, value) in entries {
            map.insert(key.to_owned(), value);
        }
        Value::Object(map)
    }

    fn cid() -> Cid {
        Cid::parse("bafyreie5737gdxlw5i64vzichcalba3z2v5n6icifvx5xytvske7mr3hpm").unwrap()
    }

    #[test]
    fn streams_a_nested_value_in_canonical_order() {
        let value = object(vec![
            ("zz", Value::Integer(-5)),
            ("a", Value::Array(vec![Value::Null, Value::Bool(true)])),
            (
                "bbb",
                object(vec![
                    ("link", Value::Link(cid())),
                    ("bytes", Value::Bytes(vec![1, 2, 3])),
                    ("$type", Value::String("x.y.z".into())),
                ]),
            ),
            ("b", Value::String("text".into())),
        ]);
        let fast = encode_streaming(&value).expect("fast path handles a plain value");
        assert_eq!(Some(fast), old_path(&value));
    }

    #[test]
    fn typed_links_and_bytes_become_tag_42_and_byte_strings() {
        let link = CidLink::new(cid()).unwrap();
        assert_eq!(encode_streaming(&link), old_path(&link.to_value().unwrap()));
        let bytes = Bytes(vec![0, 255, 7]);
        assert_eq!(
            encode_streaming(&bytes),
            old_path(&bytes.to_value().unwrap())
        );
    }

    /// xorshift64*: deterministic, no dependency.
    struct Rng(u64);

    impl Rng {
        fn next(&mut self) -> u64 {
            self.0 ^= self.0 >> 12;
            self.0 ^= self.0 << 25;
            self.0 ^= self.0 >> 27;
            self.0.wrapping_mul(0x2545_f491_4f6c_dd1d)
        }

        fn below(&mut self, n: u64) -> usize {
            usize::try_from(self.next() % n).unwrap()
        }
    }

    const KEYS: &[&str] = &[
        "",
        "a",
        "b",
        "aa",
        "ab",
        "ba",
        "$type",
        "$link",
        "$bytes",
        "text",
        "\u{e9}",
        "z",
        "zz",
        "createdAt",
    ];

    fn texts() -> Vec<String> {
        vec![
            String::new(),
            "x".into(),
            cid().to_string(),
            "AAEC".into(),
            "AAEC==".into(),
            "nope".into(),
            "\u{1F426}".into(),
        ]
    }

    fn arbitrary(rng: &mut Rng, depth: usize) -> Value {
        let leaf = depth >= 4;
        match rng.below(if leaf { 7 } else { 9 }) {
            0 => Value::Null,
            1 => Value::Bool(rng.next() & 1 == 1),
            2 => {
                let edges = [
                    0,
                    23,
                    24,
                    255,
                    256,
                    65_535,
                    65_536,
                    -1,
                    -24,
                    -25,
                    i64::MIN,
                    i64::MAX,
                ];
                Value::Integer(if rng.next() & 1 == 1 {
                    edges[rng.below(edges.len() as u64)]
                } else {
                    i64::from_ne_bytes(rng.next().to_ne_bytes())
                })
            }
            3 => {
                let texts = texts();
                Value::String(texts[rng.below(texts.len() as u64)].clone())
            }
            4 => Value::Bytes(
                (0..rng.below(40))
                    .map(|i| u8::try_from(i).unwrap())
                    .collect(),
            ),
            5 => Value::Link(cid()),
            6 => {
                if rng.below(20) == 0 {
                    Value::Float(crate::value::Float::new(0.5).unwrap())
                } else {
                    Value::Integer(7)
                }
            }
            7 => Value::Array(
                (0..rng.below(5))
                    .map(|_| arbitrary(rng, depth + 1))
                    .collect(),
            ),
            _ => {
                let mut map = Map::new();
                for _ in 0..rng.below(6) {
                    let key = KEYS[rng.below(KEYS.len() as u64)].to_owned();
                    map.insert(key, arbitrary(rng, depth + 1));
                }
                Value::Object(map)
            }
        }
    }

    #[test]
    fn arbitrary_values_stream_to_the_value_path_bytes() {
        let mut rng = Rng(0x9e37_79b9_7f4a_7c15);
        let mut streamed = 0;
        for case in 0..20_000 {
            let value = arbitrary(&mut rng, 0);
            let expected = super::super::try_encode(&value);
            if let Some(bytes) = encode_streaming(&value) {
                streamed += 1;
                assert_eq!(
                    Some(&bytes),
                    expected.as_ref().ok(),
                    "case {case}: {value:?}"
                );
            }
            let public = crate::serde_bridge::to_dag_cbor(&value);
            match (&public, &expected) {
                (Ok(a), Ok(b)) => assert_eq!(a, b, "case {case}"),
                (Err(a), Err(b)) => assert_eq!(a.to_string(), b.to_string(), "case {case}"),
                _ => panic!("case {case}: {public:?} vs {expected:?}"),
            }
        }
        assert!(streamed > 15_000, "only {streamed} of 20000 streamed");
    }

    #[test]
    fn direct_mode_is_scoped_to_the_encoder() {
        let link = CidLink::new(cid()).unwrap();
        let before = crate::serde_bridge::to_json(&link).unwrap();
        assert!(!direct());
        assert!(encode_streaming(&link).is_some());
        assert!(!direct(), "the flag outlives the encoder");
        assert_eq!(crate::serde_bridge::to_json(&link).unwrap(), before);
        assert_eq!(
            String::from_utf8(before).unwrap(),
            format!(r#"{{"$link":"{}"}}"#, cid())
        );
    }

    #[test]
    fn stops_on_floats_and_wrapper_lookalikes() {
        let float = object(vec![(
            "n",
            Value::Float(crate::value::Float::new(1.5).unwrap()),
        )]);
        assert!(encode_streaming(&float).is_none());
        // Text that is not a CID: the generic serializer streams it as a map,
        // and the fast path hands it back to the `Value` path.
        let fake = object(vec![("$link", Value::String("nope".into()))]);
        assert!(encode_streaming(&fake).is_none());
        // A map holding a real link under `$link` stays a map.
        let nested = object(vec![("$link", Value::Link(cid()))]);
        assert_eq!(encode_streaming(&nested), old_path(&nested));
    }
}

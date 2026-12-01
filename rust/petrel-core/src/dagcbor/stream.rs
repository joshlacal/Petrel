//! Streaming typed DAG-CBOR decoding: a [`serde::Deserializer`] straight over
//! the input bytes, so a typed value is built without an intermediate
//! [`Value`](crate::Value) tree.
//!
//! # Same rules as [`decode_with`](super::decode_with)
//!
//! The deserializer is driven by the same [`Reader`](super::Reader) as the
//! tree decoder: every head goes through `Reader::head` (minimal-length
//! integers and lengths, no indefinite lengths), strings through
//! `Reader::length`/`Reader::text` (length within the unreserved input,
//! UTF-8), containers through `Reader::descend` and `Reader::reserve_container`
//! (depth, per-container element and aggregate node [`Limits`], byte
//! reservation), map keys through the same text-only, strictly ascending
//! canonical-order check (which also refuses duplicate keys), tag 42 through
//! the same `0x00`-prefixed binary CID check, and major type 7 through the
//! same float/`undefined`/simple-value refusals. [`from_slice_with`] refuses
//! trailing bytes.
//!
//! # Same results as the `Value` path
//!
//! Generated types read DAG-CBOR today as `T::from_value(decode(bytes)?)`.
//! [`from_slice`] instead drives `T`'s serde-bridge reader
//! ([`FromValue::deserialize_lenient`], what every generated
//! `impl Deserialize` calls), which streams with JSON data-model
//! conventions. So the deserializer presents the item exactly as the JSON
//! encoding of the same value would arrive:
//!
//! - a tag-42 link as the one-entry map `{"$link": "<cid string>"}`, which the
//!   serde bridge reads back as [`Value::Link`](crate::Value::Link);
//! - a byte string as `{"$bytes": "<unpadded base64>"}`, which reads as
//!   [`Value::Bytes`](crate::Value::Bytes) (handing raw bytes to `visit_bytes` would let serde's
//!   own `String` impl, which the bridge uses for `String`, accept a byte
//!   string as text);
//! - `null` through `visit_unit` (`visit_none` from `deserialize_option`),
//!   unsigned integers through `visit_u64` and negative ones through
//!   `visit_i64`, text through `visit_borrowed_str`.
//!
//! A literal CBOR map with a `"$link"` or `"$bytes"` key would be ambiguous
//! under those conventions, so the deserializer stops on one. Any error from
//! the streaming pass (that one included) makes [`from_slice`] and its
//! variants re-run the reference path, `T::from_value(decode_with(..)?)`, and
//! return its result. An error is therefore always the reference path's
//! error, and the streaming pass only ever answers for input the reference
//! decoder accepts.

use std::fmt;

use base64::Engine as _;
use base64::engine::general_purpose::STANDARD_NO_PAD;
use serde::de::{self, DeserializeSeed, MapAccess, SeqAccess, Visitor};

use super::{DagCborError, Limits, Reader, canonical_order, decode_prefix_with, decode_with};
use crate::cid::Cid;
use crate::error::DecodeError;
use crate::serde_bridge::FromValue;

/// Newtype-struct name that asks the deserializer for a tag-42 link as raw
/// binary CID bytes instead of a `{"$link": ...}` map.
///
/// When the next item is a link, `deserialize_newtype_struct(LINK_NEWTYPE, v)`
/// calls `v.visit_newtype_struct(d)`, where `d` hands the CID bytes (without
/// the `0x00` prefix, already validated by [`Cid::from_bytes`]) to
/// `visit_borrowed_bytes`. Any other item is deserialized as by
/// `deserialize_any`.
pub const LINK_NEWTYPE: &str = "$petrel::dagcbor::Link";

/// The error of a streaming pass. Public callers of [`from_slice`] never see
/// it: they get the reference path's [`DecodeError`] instead.
#[derive(Debug, Clone, PartialEq, Eq)]
pub enum StreamError {
    /// The input is not canonical DAG-CBOR within the limits.
    Cbor(DagCborError),
    /// A map holds a literal `"$link"` or `"$bytes"` key.
    AmbiguousWrapperKey,
    /// A container was not read to its end.
    UnreadElements,
    /// The visitor refused the value.
    Custom(String),
}

impl fmt::Display for StreamError {
    fn fmt(&self, f: &mut fmt::Formatter<'_>) -> fmt::Result {
        match self {
            Self::Cbor(error) => write!(f, "{error}"),
            Self::AmbiguousWrapperKey => {
                f.write_str("literal $link/$bytes map key (ambiguous for the serde bridge)")
            }
            Self::UnreadElements => f.write_str("container elements left unread"),
            Self::Custom(message) => f.write_str(message),
        }
    }
}

impl std::error::Error for StreamError {}

impl de::Error for StreamError {
    fn custom<T: fmt::Display>(msg: T) -> Self {
        Self::Custom(msg.to_string())
    }
}

impl From<DagCborError> for StreamError {
    fn from(error: DagCborError) -> Self {
        Self::Cbor(error)
    }
}

/// A canonical DAG-CBOR [`serde::Deserializer`] over a byte slice.
///
/// Reads one item per `deserialize_*` call. Use [`remainder`](Self::remainder)
/// or [`end`](Self::end) afterwards: the deserializer does not check for
/// trailing bytes by itself.
pub struct Deserializer<'de> {
    reader: Reader<'de>,
    depth: usize,
    native_bytes: bool,
}

impl fmt::Debug for Deserializer<'_> {
    fn fmt(&self, f: &mut fmt::Formatter<'_>) -> fmt::Result {
        f.debug_struct("Deserializer")
            .field("pos", &self.reader.pos)
            .field("len", &self.reader.bytes.len())
            .finish_non_exhaustive()
    }
}

impl<'de> Deserializer<'de> {
    /// Starts reading `bytes` under `limits`, with the same node accounting
    /// as [`decode_prefix_with`], presenting items as the JSON data-model
    /// encoding of the value would: a byte string as `{"$bytes": "<base64>"}`
    /// and a link as `{"$link": "<cid>"}`. This is the form the serde bridge
    /// (and so every generated type) reads.
    pub fn new(bytes: &'de [u8], limits: Limits) -> Result<Self, DagCborError> {
        Self::with_mode(bytes, limits, false)
    }

    /// Like [`new`](Self::new), but hands a byte string to
    /// `visit_borrowed_bytes`, for hand-written visitors that want the input
    /// bytes without a copy. A link is still a `{"$link": ...}` map unless
    /// requested through [`LINK_NEWTYPE`].
    pub fn new_native(bytes: &'de [u8], limits: Limits) -> Result<Self, DagCborError> {
        Self::with_mode(bytes, limits, true)
    }

    fn with_mode(
        bytes: &'de [u8],
        limits: Limits,
        native_bytes: bool,
    ) -> Result<Self, DagCborError> {
        let remaining_nodes = limits
            .max_nodes
            .checked_sub(1)
            .ok_or(DagCborError::NodeLimitExceeded(limits.max_nodes))?;
        Ok(Self {
            reader: Reader {
                bytes,
                pos: 0,
                limits,
                remaining_nodes,
                reserved_bytes: 0,
            },
            depth: 0,
            native_bytes,
        })
    }

    /// The bytes after the items read so far.
    pub fn remainder(&self) -> &'de [u8] {
        &self.reader.bytes[self.reader.pos..]
    }

    /// Refuses trailing bytes.
    pub fn end(&self) -> Result<(), DagCborError> {
        if self.reader.pos == self.reader.bytes.len() {
            Ok(())
        } else {
            Err(DagCborError::TrailingBytes)
        }
    }

    fn peek(&self) -> Option<u8> {
        self.reader.bytes.get(self.reader.pos).copied()
    }

    /// Reads the body of tag 42 (the tag head already consumed), exactly as
    /// `Reader::link`, returning the binary CID bytes.
    fn link_bytes(&mut self, tag: u64) -> Result<(&'de [u8], Cid), DagCborError> {
        if tag != 42 {
            return Err(DagCborError::UnsupportedTag(tag));
        }
        let (major, arg) = self.reader.head()?;
        if major != 2 {
            return Err(DagCborError::InvalidLink(
                "tag 42 must wrap a byte string".into(),
            ));
        }
        let len = self.reader.length(arg)?;
        match self.reader.take(len)? {
            [0, cid @ ..] if !cid.is_empty() => Cid::from_bytes(cid)
                .map(|parsed| (cid, parsed))
                .map_err(|error| DagCborError::InvalidLink(error.to_string())),
            _ => Err(DagCborError::InvalidLink(
                "missing the 0x00 multibase prefix".into(),
            )),
        }
    }

    fn enter(&mut self) -> Result<usize, DagCborError> {
        let outer = self.depth;
        self.depth = self.reader.descend(outer)?;
        Ok(outer)
    }
}

impl<'de> de::Deserializer<'de> for &mut Deserializer<'de> {
    type Error = StreamError;

    fn deserialize_any<V: Visitor<'de>>(self, visitor: V) -> Result<V::Value, StreamError> {
        let (major, arg) = self.reader.head()?;
        match major {
            0 => {
                i64::try_from(arg).map_err(|_| DagCborError::IntegerOutOfRange)?;
                visitor.visit_u64(arg)
            }
            1 => {
                let n = i64::try_from(arg).map_err(|_| DagCborError::IntegerOutOfRange)?;
                visitor.visit_i64(-1 - n)
            }
            2 => {
                let len = self.reader.length(arg)?;
                let bytes = self.reader.take(len)?;
                if self.native_bytes {
                    visitor.visit_borrowed_bytes(bytes)
                } else {
                    visitor.visit_map(WrapperMap {
                        key: "$bytes",
                        value: Some(STANDARD_NO_PAD.encode(bytes)),
                    })
                }
            }
            3 => visitor.visit_borrowed_str(self.reader.text(arg)?),
            4 => {
                let outer = self.enter()?;
                let len = self.reader.reserve_container(arg, 1, 1)?;
                let mut access = Seq {
                    de: &mut *self,
                    left: len,
                };
                let value = visitor.visit_seq(&mut access)?;
                if access.left != 0 {
                    return Err(StreamError::UnreadElements);
                }
                self.depth = outer;
                Ok(value)
            }
            5 => {
                let outer = self.enter()?;
                let len = self.reader.reserve_container(arg, 2, 2)?;
                let mut access = Map {
                    de: &mut *self,
                    left: len,
                    previous: None,
                };
                let value = visitor.visit_map(&mut access)?;
                if access.left != 0 {
                    return Err(StreamError::UnreadElements);
                }
                self.depth = outer;
                Ok(value)
            }
            6 => {
                let (_, cid) = self.link_bytes(arg)?;
                let text = cid.to_string();
                // The bridge reads the map back with `Cid::parse`; a CID whose
                // string form does not parse back to it would read as a
                // plain map instead of a link, so leave it to the reference
                // path.
                if Cid::parse(&text).ok().as_ref() != Some(&cid) {
                    return Err(StreamError::Custom("link does not round-trip".into()));
                }
                visitor.visit_map(WrapperMap {
                    key: "$link",
                    value: Some(text),
                })
            }
            _ => match arg {
                20 => visitor.visit_bool(false),
                21 => visitor.visit_bool(true),
                22 => visitor.visit_unit(),
                25..=27 => Err(DagCborError::FloatNotAllowed.into()),
                31 => Err(DagCborError::IndefiniteLength.into()),
                other => Err(DagCborError::Unsupported(0xe0 | other.to_be_bytes()[7]).into()),
            },
        }
    }

    fn deserialize_option<V: Visitor<'de>>(self, visitor: V) -> Result<V::Value, StreamError> {
        if self.peek() == Some(0xf6) {
            self.reader.take(1)?;
            visitor.visit_none()
        } else {
            visitor.visit_some(self)
        }
    }

    fn deserialize_newtype_struct<V: Visitor<'de>>(
        self,
        name: &'static str,
        visitor: V,
    ) -> Result<V::Value, StreamError> {
        if name != LINK_NEWTYPE {
            return visitor.visit_newtype_struct(self);
        }
        // 0xd8 0x2a is the minimal head of tag 42.
        if self.reader.bytes.get(self.reader.pos..self.reader.pos + 2) == Some(&[0xd8, 0x2a]) {
            let (_, arg) = self.reader.head()?;
            let (bytes, _) = self.link_bytes(arg)?;
            visitor.visit_newtype_struct(de::value::BorrowedBytesDeserializer::<StreamError>::new(
                bytes,
            ))
        } else {
            self.deserialize_any(visitor)
        }
    }

    serde::forward_to_deserialize_any! {
        bool i8 i16 i32 i64 i128 u8 u16 u32 u64 u128 f32 f64 char str string
        bytes byte_buf unit unit_struct seq tuple tuple_struct map struct enum
        identifier ignored_any
    }
}

struct Seq<'a, 'de> {
    de: &'a mut Deserializer<'de>,
    left: usize,
}

impl<'de> SeqAccess<'de> for Seq<'_, 'de> {
    type Error = StreamError;

    fn next_element_seed<T: DeserializeSeed<'de>>(
        &mut self,
        seed: T,
    ) -> Result<Option<T::Value>, StreamError> {
        if self.left == 0 {
            return Ok(None);
        }
        self.left -= 1;
        self.de.reader.reserved_bytes -= 1;
        seed.deserialize(&mut *self.de).map(Some)
    }

    fn size_hint(&self) -> Option<usize> {
        Some(self.left)
    }
}

struct Map<'a, 'de> {
    de: &'a mut Deserializer<'de>,
    left: usize,
    previous: Option<&'de str>,
}

impl<'de> MapAccess<'de> for Map<'_, 'de> {
    type Error = StreamError;

    fn next_key_seed<K: DeserializeSeed<'de>>(
        &mut self,
        seed: K,
    ) -> Result<Option<K::Value>, StreamError> {
        if self.left == 0 {
            return Ok(None);
        }
        self.left -= 1;
        let reader = &mut self.de.reader;
        reader.reserved_bytes -= 1;
        let (major, key_arg) = reader.head()?;
        if major != 3 {
            return Err(DagCborError::NonStringKey.into());
        }
        let key = reader.text(key_arg)?;
        if let Some(previous) = self.previous
            && canonical_order(previous.as_bytes(), key.as_bytes()).is_ge()
        {
            return Err(DagCborError::KeyOrder.into());
        }
        self.previous = Some(key);
        if key == "$link" || key == "$bytes" {
            return Err(StreamError::AmbiguousWrapperKey);
        }
        seed.deserialize(de::value::BorrowedStrDeserializer::new(key))
            .map(Some)
    }

    fn next_value_seed<V: DeserializeSeed<'de>>(
        &mut self,
        seed: V,
    ) -> Result<V::Value, StreamError> {
        self.de.reader.reserved_bytes -= 1;
        seed.deserialize(&mut *self.de)
    }

    fn size_hint(&self) -> Option<usize> {
        Some(self.left)
    }
}

/// Presents a link or byte string as its one-entry JSON wrapper map.
struct WrapperMap {
    key: &'static str,
    value: Option<String>,
}

impl<'de> MapAccess<'de> for WrapperMap {
    type Error = StreamError;

    fn next_key_seed<K: DeserializeSeed<'de>>(
        &mut self,
        seed: K,
    ) -> Result<Option<K::Value>, StreamError> {
        if self.value.is_none() {
            return Ok(None);
        }
        seed.deserialize(de::value::BorrowedStrDeserializer::new(self.key))
            .map(Some)
    }

    fn next_value_seed<V: DeserializeSeed<'de>>(
        &mut self,
        seed: V,
    ) -> Result<V::Value, StreamError> {
        let value = self
            .value
            .take()
            .ok_or_else(|| <StreamError as de::Error>::custom("wrapper value read twice"))?;
        seed.deserialize(de::value::StringDeserializer::new(value))
    }

    fn size_hint(&self) -> Option<usize> {
        Some(usize::from(self.value.is_some()))
    }
}

/// The raw streaming pass behind [`from_slice_prefix_with`], without the
/// reference fallback: reads one item from the front of `bytes` through
/// `T`'s serde-bridge reader and returns it with the remaining bytes.
///
/// An `Err` here does not mean the reference path refuses the input: the
/// streaming pass also stops on inputs it cannot present unambiguously, such
/// as a literal `"$link"` or `"$bytes"` map key. Prefer [`from_slice`], which
/// falls back to the reference path on any streaming error.
pub fn stream_prefix_with<T: FromValue>(
    bytes: &[u8],
    limits: Limits,
) -> Result<(T, &[u8]), StreamError> {
    let mut deserializer = Deserializer::new(bytes, limits)?;
    let value = T::deserialize_lenient(&mut deserializer)?;
    Ok((value, deserializer.remainder()))
}

/// Decodes one canonical DAG-CBOR item into `T` with [`Limits::STANDARD`],
/// without building a [`Value`](crate::Value) tree.
///
/// Accepts and refuses exactly what `T::from_value(decode(bytes)?)` does and
/// returns the same value or error: any error from the streaming pass re-runs
/// that reference path and returns its result.
pub fn from_slice<T: FromValue>(bytes: &[u8]) -> Result<T, DecodeError> {
    from_slice_with(bytes, Limits::STANDARD)
}

/// [`from_slice`] with explicit [`Limits`]; matches
/// `T::from_value(decode_with(bytes, limits)?)`.
pub fn from_slice_with<T: FromValue>(bytes: &[u8], limits: Limits) -> Result<T, DecodeError> {
    match stream_prefix_with::<T>(bytes, limits) {
        Ok((value, [])) => Ok(value),
        _ => T::from_value(decode_with(bytes, limits)?),
    }
}

/// Decodes the first canonical item into `T` and returns the remaining bytes;
/// matches [`decode_prefix_with`] followed by `T::from_value`.
pub fn from_slice_prefix_with<T: FromValue>(
    bytes: &[u8],
    limits: Limits,
) -> Result<(T, &[u8]), DecodeError> {
    if let Ok(pair) = stream_prefix_with::<T>(bytes, limits) {
        return Ok(pair);
    }
    let (value, rest) = decode_prefix_with(bytes, limits)?;
    Ok((T::from_value(value)?, rest))
}

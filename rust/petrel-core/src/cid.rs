//! Content identifiers.
//!
//! Petrel owns its [`Cid`] type instead of re-exporting the `cid` crate (plan
//! decision 3): the public API must not be tied to `ipld-core`, and Petrel
//! parses only the canonical string form.
//!
//! The generic value codec preserves any well-formed CIDv1 with a supported
//! digest length. Use `parse_blessed` when a link requires the AT Protocol
//! SHA-256 profile.

use std::fmt;
use std::str::FromStr;

use sha2::{Digest, Sha256};

use crate::error::{CidError, DecodeError, EncodeError};
use crate::serde_bridge::{FromValue, ToValue};
use crate::value::{Value, serde_via_value};

const BASE32_ALPHABET: &[u8; 32] = b"abcdefghijklmnopqrstuvwxyz234567";
const MAX_DIGEST_LEN: usize = 64;
const MAX_BINARY_LEN: usize = 1 + 10 + 10 + 1 + MAX_DIGEST_LEN;
const MAX_STRING_LEN: usize = 1 + (MAX_BINARY_LEN * 8).div_ceil(5);
const INLINE_BINARY_CAP: usize = 37;
const RAW_CODE: u8 = 0x55;
const DAG_CBOR_CODE: u8 = 0x71;
const SHA2_256_CODE: u8 = 0x12;

#[derive(Clone)]
struct CidHeap {
    bytes: Box<[u8]>,
    codec: u64,
    hash_code: u64,
    digest_start: u8,
}

#[derive(Clone)]
enum CidRepr {
    Inline {
        len: u8,
        digest_start: u8,
        buf: [u8; INLINE_BINARY_CAP],
    },
    Heap(Box<CidHeap>),
}

/// The two content codecs blessed for SHA-256 CIDs in AT Protocol.
#[derive(Debug, Clone, Copy, PartialEq, Eq, Hash)]
pub enum BlessedKind {
    /// Raw bytes, used for blobs.
    Raw,
    /// DAG-CBOR blocks, used for records, commits and MST nodes.
    DagCbor,
}

/// A CIDv1, stored as its binary form.
///
/// Bare CIDs accept their string or link form on decode and serialize as
/// strings. Use [`CidLink`](crate::CidLink) for a typed CBOR link.
#[derive(Clone)]
pub struct Cid {
    repr: CidRepr,
}

impl PartialEq for Cid {
    #[inline]
    fn eq(&self, other: &Self) -> bool {
        self.as_bytes() == other.as_bytes()
    }
}

impl Eq for Cid {}

impl std::hash::Hash for Cid {
    #[inline]
    fn hash<H: std::hash::Hasher>(&self, state: &mut H) {
        self.as_bytes().hash(state);
    }
}

impl PartialOrd for Cid {
    #[inline]
    fn partial_cmp(&self, other: &Self) -> Option<std::cmp::Ordering> {
        Some(self.cmp(other))
    }
}

impl Ord for Cid {
    #[inline]
    fn cmp(&self, other: &Self) -> std::cmp::Ordering {
        self.as_bytes().cmp(other.as_bytes())
    }
}

impl Cid {
    /// Multicodec code for raw bytes (blobs).
    pub const CODEC_RAW: u64 = RAW_CODE as u64;
    /// Multicodec code for DAG-CBOR (records, commits, MST nodes).
    pub const CODEC_DAG_CBOR: u64 = DAG_CBOR_CODE as u64;
    /// Multihash code for SHA-256.
    pub const HASH_SHA2_256: u64 = SHA2_256_CODE as u64;

    /// Parses CIDv1 with canonical unsigned-varint codec and multihash codes
    /// and a 1–64 byte digest. The resulting CID keeps the binary form.
    pub fn from_bytes(bytes: &[u8]) -> Result<Self, CidError> {
        let Some((&1, mut header)) = bytes.split_first() else {
            return Err(CidError::Invalid("only CIDv1 is supported".into()));
        };
        let codec = take_varint(&mut header)?;
        let hash_code = take_varint(&mut header)?;
        let digest_len = take_varint(&mut header)?;
        if header.is_empty() || header.len() > MAX_DIGEST_LEN || header.len() as u64 != digest_len {
            return Err(CidError::Invalid(
                "digest length must match its header and be in 1..=64".into(),
            ));
        }
        let digest_start = u8::try_from(bytes.len() - header.len())
            .map_err(|_| CidError::Invalid("CID header exceeds bounds".into()))?;
        let repr = if let Ok(len) = u8::try_from(bytes.len())
            && bytes.len() <= INLINE_BINARY_CAP
        {
            let mut buf = [0_u8; INLINE_BINARY_CAP];
            buf[..bytes.len()].copy_from_slice(bytes);
            CidRepr::Inline {
                len,
                digest_start,
                buf,
            }
        } else {
            CidRepr::Heap(Box::new(CidHeap {
                bytes: bytes.into(),
                codec,
                hash_code,
                digest_start,
            }))
        };
        Ok(Self { repr })
    }

    /// Parses the canonical string form: multibase `b`, lowercase unpadded
    /// base32. Any other spelling of the same CID is refused.
    pub fn parse(text: &str) -> Result<Self, CidError> {
        let Some(body) = text.strip_prefix('b') else {
            return Err(CidError::Invalid(
                "only multibase base32 (`b` prefix) is accepted".into(),
            ));
        };
        if !(9..=MAX_STRING_LEN).contains(&text.len()) {
            return Err(CidError::Invalid("CID string length out of range".into()));
        }
        let mut buf = [0_u8; MAX_BINARY_LEN];
        let bytes = base32_decode_canonical(body, &mut buf)
            .ok_or_else(|| CidError::Invalid("not canonical lowercase unpadded base32".into()))?;
        Self::from_bytes(bytes)
    }

    /// Parses a canonical CID in either blessed content codec.
    pub fn parse_blessed(text: &str) -> Result<Self, CidError> {
        let cid = Self::parse(text)?;
        if cid.is_blessed() {
            Ok(cid)
        } else {
            Err(CidError::NotBlessed)
        }
    }

    /// Identifies a DAG-CBOR or raw CID using SHA-256 and a 32-byte digest.
    #[inline]
    pub fn blessed_kind(&self) -> Option<BlessedKind> {
        match &self.repr {
            CidRepr::Inline { len, buf, .. } => {
                if *len != 36 || buf[0] != 1 || buf[2] != SHA2_256_CODE || buf[3] != 32 {
                    return None;
                }
                match buf[1] {
                    RAW_CODE => Some(BlessedKind::Raw),
                    DAG_CBOR_CODE => Some(BlessedKind::DagCbor),
                    _ => None,
                }
            }
            CidRepr::Heap(heap) => {
                if heap.hash_code != Self::HASH_SHA2_256
                    || heap.bytes.len() - usize::from(heap.digest_start) != 32
                {
                    return None;
                }
                match heap.codec {
                    Self::CODEC_RAW => Some(BlessedKind::Raw),
                    Self::CODEC_DAG_CBOR => Some(BlessedKind::DagCbor),
                    _ => None,
                }
            }
        }
    }

    /// Whether the CID uses a blessed codec and hash.
    #[inline]
    pub fn is_blessed(&self) -> bool {
        self.blessed_kind().is_some()
    }

    /// Checks the SHA-256 digest of the given content. Returns false for a
    /// non-blessed CID since Petrel cannot verify its format.
    pub fn matches_content(&self, content: &[u8]) -> bool {
        self.is_blessed() && self.digest() == &Sha256::digest(content)[..]
    }

    /// The CID of a DAG-CBOR block: SHA-256 over its bytes.
    pub fn for_dag_cbor(block: &[u8]) -> Self {
        Self::sha256(DAG_CBOR_CODE, block)
    }

    /// The CID of a raw block (a blob): SHA-256 over its bytes.
    pub fn for_raw(block: &[u8]) -> Self {
        Self::sha256(RAW_CODE, block)
    }

    fn sha256(codec: u8, block: &[u8]) -> Self {
        let digest = Sha256::digest(block);
        let mut buf = [0_u8; INLINE_BINARY_CAP];
        buf[..4].copy_from_slice(&[1, codec, SHA2_256_CODE, 32]);
        buf[4..36].copy_from_slice(&digest);
        Self {
            repr: CidRepr::Inline {
                len: 36,
                digest_start: 4,
                buf,
            },
        }
    }

    /// The binary form.
    #[inline]
    pub fn as_bytes(&self) -> &[u8] {
        match &self.repr {
            CidRepr::Inline { len, buf, .. } => &buf[..usize::from(*len)],
            CidRepr::Heap(heap) => &heap.bytes,
        }
    }

    /// The multicodec content code.
    #[inline]
    pub fn codec(&self) -> u64 {
        match &self.repr {
            CidRepr::Inline { len, buf, .. } => {
                if buf[1] < 0x80 {
                    u64::from(buf[1])
                } else {
                    let mut rest = &buf[1..usize::from(*len)];
                    take_varint(&mut rest).unwrap_or(0)
                }
            }
            CidRepr::Heap(heap) => heap.codec,
        }
    }

    /// The multihash function code.
    #[inline]
    pub fn hash_code(&self) -> u64 {
        match &self.repr {
            CidRepr::Inline { len, buf, .. } => {
                if buf[1] < 0x80 && buf[2] < 0x80 {
                    u64::from(buf[2])
                } else {
                    let mut rest = &buf[1..usize::from(*len)];
                    let _ = take_varint(&mut rest);
                    take_varint(&mut rest).unwrap_or(0)
                }
            }
            CidRepr::Heap(heap) => heap.hash_code,
        }
    }

    /// The digest bytes.
    #[inline]
    pub fn digest(&self) -> &[u8] {
        match &self.repr {
            CidRepr::Inline {
                len,
                digest_start,
                buf,
            } => &buf[usize::from(*digest_start)..usize::from(*len)],
            CidRepr::Heap(heap) => &heap.bytes[usize::from(heap.digest_start)..],
        }
    }

    #[inline]
    pub(crate) fn format_stack<'a>(&self, out: &'a mut [u8; 140]) -> &'a str {
        let len = base32_encode_with_prefix(self.as_bytes(), out);
        std::str::from_utf8(&out[..len]).expect("base32 alphabet is ASCII")
    }
}

impl fmt::Display for Cid {
    fn fmt(&self, f: &mut fmt::Formatter<'_>) -> fmt::Result {
        let mut buf = [0_u8; 140];
        f.write_str(self.format_stack(&mut buf))
    }
}

impl fmt::Debug for Cid {
    fn fmt(&self, f: &mut fmt::Formatter<'_>) -> fmt::Result {
        write!(f, "Cid({self})")
    }
}

impl FromStr for Cid {
    type Err = CidError;

    fn from_str(s: &str) -> Result<Self, Self::Err> {
        Self::parse(s)
    }
}

impl ToValue for Cid {
    fn to_value(&self) -> Result<Value, EncodeError> {
        let mut buf = [0_u8; 140];
        Ok(Value::String(self.format_stack(&mut buf).to_owned()))
    }

    fn serialize_value<S: serde::Serializer>(&self, serializer: S) -> Result<S::Ok, S::Error> {
        let mut buf = [0_u8; 140];
        serializer.serialize_str(self.format_stack(&mut buf))
    }
}

impl FromValue for Cid {
    const SUPPORTS_RAW_RECOVERY: bool = true;

    fn from_value(value: Value) -> Result<Self, DecodeError> {
        Self::try_from_value(value).map_err(|(err, _)| err)
    }

    fn into_raw_value_lossy(self) -> Option<Value> {
        self.to_value().ok()
    }

    fn try_from_value(value: Value) -> Result<Self, (DecodeError, Value)> {
        match value {
            Value::String(text) => match Self::parse(&text) {
                Ok(cid) => Ok(cid),
                Err(err) => Err((err.into(), Value::String(text))),
            },
            Value::Link(cid) => Ok(cid),
            Value::Object(fields) => {
                let Some(link) = fields.get("$link") else {
                    return Err((
                        DecodeError::MissingField("$link".into()),
                        Value::Object(fields),
                    ));
                };
                if fields.len() != 1 {
                    return Err((
                        DecodeError::Custom("a `$link` object must have no other fields".into()),
                        Value::Object(fields),
                    ));
                }
                let Value::String(text) = link else {
                    let err = DecodeError::TypeMismatch {
                        expected: "string",
                        found: link.kind(),
                    }
                    .in_field("$link");
                    return Err((err, Value::Object(fields)));
                };
                match Self::parse(text) {
                    Ok(cid) => Ok(cid),
                    Err(err) => Err((err.into(), Value::Object(fields))),
                }
            }
            other => Err((
                DecodeError::TypeMismatch {
                    expected: "CID string or link",
                    found: other.kind(),
                },
                other,
            )),
        }
    }

    fn deserialize_lenient<'de, D: serde::Deserializer<'de>>(
        deserializer: D,
    ) -> Result<Self, D::Error> {
        struct CidVisitor;

        impl<'de> serde::de::Visitor<'de> for CidVisitor {
            type Value = Cid;

            fn expecting(&self, f: &mut fmt::Formatter<'_>) -> fmt::Result {
                f.write_str("a CID string or link")
            }

            fn visit_str<E: serde::de::Error>(self, v: &str) -> Result<Cid, E> {
                Cid::parse(v).map_err(E::custom)
            }

            fn visit_map<A: serde::de::MapAccess<'de>>(self, map: A) -> Result<Cid, A::Error> {
                let val = crate::value::ValueVisitor::lenient_at_depth(
                    crate::serde_bridge::current_stream_depth(),
                )
                .visit_map(map)?;
                Cid::from_value(val).map_err(serde::de::Error::custom)
            }
        }

        deserializer.deserialize_any(CidVisitor)
    }

    fn deserialize_lenient_opt<'de, D: serde::Deserializer<'de>>(
        deserializer: D,
    ) -> Result<crate::serde_bridge::LenientOpt<Self>, D::Error> {
        use crate::serde_bridge::LenientOpt;

        struct CidOptVisitor;

        impl<'de> serde::de::Visitor<'de> for CidOptVisitor {
            type Value = LenientOpt<Cid>;

            fn expecting(&self, f: &mut fmt::Formatter<'_>) -> fmt::Result {
                f.write_str("an optional CID string or link")
            }

            fn visit_unit<E: serde::de::Error>(self) -> Result<Self::Value, E> {
                Ok(LenientOpt::Null)
            }

            fn visit_none<E: serde::de::Error>(self) -> Result<Self::Value, E> {
                Ok(LenientOpt::Null)
            }

            fn visit_str<E: serde::de::Error>(self, v: &str) -> Result<Self::Value, E> {
                Ok(match Cid::parse(v) {
                    Ok(cid) => LenientOpt::Some(cid),
                    Err(_) => LenientOpt::Degraded(Value::String(v.to_owned())),
                })
            }

            fn visit_string<E: serde::de::Error>(self, v: String) -> Result<Self::Value, E> {
                Ok(match Cid::parse(&v) {
                    Ok(cid) => LenientOpt::Some(cid),
                    Err(_) => LenientOpt::Degraded(Value::String(v)),
                })
            }

            fn visit_bool<E: serde::de::Error>(self, v: bool) -> Result<Self::Value, E> {
                Ok(LenientOpt::Degraded(Value::Bool(v)))
            }

            fn visit_i64<E: serde::de::Error>(self, v: i64) -> Result<Self::Value, E> {
                Ok(LenientOpt::Degraded(Value::Integer(v)))
            }

            fn visit_u64<E: serde::de::Error>(self, v: u64) -> Result<Self::Value, E> {
                crate::value::ValueVisitor::lenient_at_depth(
                    crate::serde_bridge::current_stream_depth(),
                )
                .visit_u64(v)
                .map(LenientOpt::Degraded)
            }

            fn visit_f64<E: serde::de::Error>(self, v: f64) -> Result<Self::Value, E> {
                crate::value::ValueVisitor::lenient_at_depth(
                    crate::serde_bridge::current_stream_depth(),
                )
                .visit_f64(v)
                .map(LenientOpt::Degraded)
            }

            fn visit_bytes<E: serde::de::Error>(self, v: &[u8]) -> Result<Self::Value, E> {
                Ok(LenientOpt::Degraded(Value::Bytes(v.to_vec())))
            }

            fn visit_byte_buf<E: serde::de::Error>(self, v: Vec<u8>) -> Result<Self::Value, E> {
                Ok(LenientOpt::Degraded(Value::Bytes(v)))
            }

            fn visit_seq<A: serde::de::SeqAccess<'de>>(
                self,
                seq: A,
            ) -> Result<Self::Value, A::Error> {
                crate::value::ValueVisitor::lenient_at_depth(
                    crate::serde_bridge::current_stream_depth(),
                )
                .visit_seq(seq)
                .map(LenientOpt::Degraded)
            }

            fn visit_map<A: serde::de::MapAccess<'de>>(
                self,
                map: A,
            ) -> Result<Self::Value, A::Error> {
                let val = crate::value::ValueVisitor::lenient_at_depth(
                    crate::serde_bridge::current_stream_depth(),
                )
                .visit_map(map)?;
                Ok(match Cid::try_from_value(val) {
                    Ok(cid) => LenientOpt::Some(cid),
                    Err((_, raw)) => LenientOpt::Degraded(raw),
                })
            }
        }

        deserializer.deserialize_any(CidOptVisitor)
    }
}

serde_via_value!(Cid);

#[cfg(feature = "ipld-interop")]
impl TryFrom<::cid::Cid> for Cid {
    type Error = CidError;

    fn try_from(value: ::cid::Cid) -> Result<Self, Self::Error> {
        Self::from_bytes(&value.to_bytes())
    }
}

#[cfg(feature = "ipld-interop")]
impl From<Cid> for ::cid::Cid {
    fn from(value: Cid) -> Self {
        // Construction of Cid always bounds the digest at 64 bytes.
        let hash = ::cid::multihash::Multihash::<64>::wrap(value.hash_code(), value.digest())
            .expect("Petrel CID digest always fits in a 64-byte multihash");
        Self::new_v1(value.codec(), hash)
    }
}

/// Reads one shortest-form LEB128 u64.
fn take_varint(input: &mut &[u8]) -> Result<u64, CidError> {
    let mut value = 0;
    for (index, &byte) in input.iter().take(10).enumerate() {
        let payload = u64::from(byte & 0x7f);
        if index == 9 && payload > 1 {
            break;
        }
        value |= payload << (index * 7);
        if byte < 0x80 {
            if index != 0 && payload == 0 {
                return Err(CidError::Invalid("non-minimal varint".into()));
            }
            *input = &input[index + 1..];
            return Ok(value);
        }
    }
    Err(CidError::Invalid("truncated or overflowing varint".into()))
}

fn base32_encode_with_prefix(bytes: &[u8], out: &mut [u8; 140]) -> usize {
    out[0] = b'b';
    let mut pos = 1;
    let mut buffer: u32 = 0;
    let mut bits = 0;
    for &byte in bytes {
        buffer = (buffer << 8) | u32::from(byte);
        bits += 8;
        while bits >= 5 {
            bits -= 5;
            out[pos] = BASE32_ALPHABET[((buffer >> bits) & 31) as usize];
            pos += 1;
        }
    }
    if bits > 0 {
        out[pos] = BASE32_ALPHABET[((buffer << (5 - bits)) & 31) as usize];
        pos += 1;
    }
    pos
}

fn base32_decode_canonical<'a>(text: &str, out: &'a mut [u8; MAX_BINARY_LEN]) -> Option<&'a [u8]> {
    let mut pos = 0;
    let mut buffer: u32 = 0;
    let mut bits = 0_u32;
    for ch in text.bytes() {
        let value = match ch {
            b'a'..=b'z' => ch - b'a',
            b'2'..=b'7' => ch - b'2' + 26,
            _ => return None,
        };
        buffer = (buffer << 5) | u32::from(value);
        bits += 5;
        if bits >= 8 {
            bits -= 8;
            if pos >= out.len() {
                return None;
            }
            out[pos] = u8::try_from((buffer >> bits) & 0xff).ok()?;
            pos += 1;
        }
    }
    if bits >= 5 || (buffer & ((1_u32 << bits) - 1)) != 0 {
        return None;
    }
    Some(&out[..pos])
}

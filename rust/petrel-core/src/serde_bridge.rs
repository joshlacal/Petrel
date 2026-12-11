//! The bridge between typed structs and [`Value`], and from there to JSON and
//! DAG-CBOR.
//!
//! This module is what plan decision 4 rests on. Generated types do **not**
//! derive serde traits and never use `#[serde(flatten)]`. Instead the
//! generator emits, for every object, record and union:
//!
//! - `impl ToValue` and `impl FromValue`, written as straight-line calls on
//!   [`ObjectWriter`] and [`ObjectReader`];
//! - a two-line `impl serde::Serialize` and `impl serde::Deserialize` that
//!   delegate to [`serialize`] and [`deserialize`] here, so the types also
//!   work with any serde consumer.
//!
//! Why not derive: serde's flatten and tagged-enum support buffer through a
//! private `Content` type that loses CID links and byte strings; derive
//! treats a missing required-nullable key as `None`; and neither can do the
//! lenient rule below. Why a `Value` hop rather than hand-written serde
//! visitors: every one of those behaviours needs the raw value in hand anyway
//! (union dispatch on `$type`, unknown-field retention, keeping a malformed
//! field's raw form), and one small non-generic reader compiles far faster
//! than a monomorphized visitor per generated type.
//!
//! # Field rules (mirroring the Swift generator)
//!
//! | Lexicon property | Rust field | Read with | Written with |
//! |---|---|---|---|
//! | required | `T` | [`ObjectReader::required`] | [`ObjectWriter::field`] |
//! | optional | `Option<T>` | [`ObjectReader::optional`] | [`ObjectWriter::optional`] |
//! | required and nullable | `Option<T>` | [`ObjectReader::required_nullable`] | [`ObjectWriter::required_nullable`] |
//! | optional and nullable | `Option<Nullable<T>>` | [`ObjectReader::optional_nullable`] | [`ObjectWriter::optional_nullable`] |
//!
//! Decoding is lenient by default (plan decision 5): an optional field whose
//! value does not decode becomes `None`, and its raw value is kept in
//! `extra_data` under the same key, so re-encoding reproduces the original
//! bytes. The raw value is written back only while the typed field is still
//! `None`. One case does not round-trip: an explicit `null` in an optional
//! field that the lexicon does not mark nullable reads as absent and is not
//! written back, so a record's CID is that of its original bytes, never of
//! the re-encoded value. A required field that does not decode fails the
//! whole object.
//!
//! # Strict decoding (XRPC inputs)
//!
//! A server must not read a malformed optional field of a request as
//! "absent": it would then act on a request the caller did not make (skip a
//! compare-and-swap, apply a default). So an XRPC input decodes strictly: a
//! reader made with [`ObjectReader::new_strict`] fails on an optional field
//! that does not decode, and decodes every nested value with
//! [`FromValue::from_value_strict`], so the rule holds all the way down,
//! through arrays, maps, boxes and unions. Unknown fields and unknown members
//! of an open union are still accepted, as the lexicon rules require. The
//! same generated type decodes leniently when it is reached from a record or
//! an output and strictly when it is reached from an input.
//!
//! # Preservation of optional fields
//!
//! [`ObjectReader::optional`] clones the raw value before decoding so it can
//! keep it on failure. If profiling shows this matters, give [`FromValue`] a
//! provided `try_from_value` that hands the value back on error; the
//! generated code does not need to change.

use std::borrow::Cow;
use std::cell::Cell;
use std::collections::{BTreeMap, BTreeSet};

use crate::map::{Map, MapBuilder};
use std::fmt;

use serde::de::{self, DeserializeSeed, Error as _, MapAccess, SeqAccess, Visitor};
use serde::ser::Error as _;

use crate::cid::Cid;
use crate::dagcbor;
use crate::error::{DecodeError, EncodeError};
use crate::value::{
    Float, MAX_EXACT_F64_INTEGER, MAX_JSON_DEPTH, Nullable, Value, ValueVisitor, decode_base64,
};
use union_replay::{BeforeType, ReplayMapAccess};

/// A type that can be written to the data model.
pub trait ToValue {
    /// Builds the wire value.
    fn to_value(&self) -> Result<Value, EncodeError>;

    /// Streams this value directly to a serde serializer without allocating an
    /// intermediate [`Value`] tree when possible.
    fn serialize_value<S: serde::Serializer>(&self, serializer: S) -> Result<S::Ok, S::Error> {
        serde::Serialize::serialize(&self.to_value().map_err(S::Error::custom)?, serializer)
    }

    /// Streams this value as a `$type`-tagged union member object.
    fn serialize_tagged_value<S: serde::Serializer>(
        &self,
        type_id: &str,
        serializer: S,
    ) -> Result<S::Ok, S::Error> {
        let tagged = crate::unknown::tagged(self.to_value().map_err(S::Error::custom)?, type_id)
            .map_err(S::Error::custom)?;
        serde::Serialize::serialize(&tagged, serializer)
    }
}

/// Thin adapter routing [`serde::Serialize`] through [`ToValue::serialize_value`].
#[doc(hidden)]
pub struct SerializeValue<'a, T: ?Sized>(pub &'a T);

impl<T: ?Sized> fmt::Debug for SerializeValue<'_, T> {
    fn fmt(&self, f: &mut fmt::Formatter<'_>) -> fmt::Result {
        f.debug_tuple("SerializeValue").finish_non_exhaustive()
    }
}

impl<T: ToValue + ?Sized> serde::Serialize for SerializeValue<'_, T> {
    #[inline]
    fn serialize<S: serde::Serializer>(&self, serializer: S) -> Result<S::Ok, S::Error> {
        self.0.serialize_value(serializer)
    }
}

/// Thin adapter for required-nullable (`Option<T>`) fields during streaming serialization.
#[doc(hidden)]
pub struct SerializeNullableField<'a, T>(pub &'a Option<T>);

impl<T> fmt::Debug for SerializeNullableField<'_, T> {
    fn fmt(&self, f: &mut fmt::Formatter<'_>) -> fmt::Result {
        f.debug_tuple("SerializeNullableField")
            .finish_non_exhaustive()
    }
}

impl<T: ToValue> serde::Serialize for SerializeNullableField<'_, T> {
    #[inline]
    fn serialize<S: serde::Serializer>(&self, serializer: S) -> Result<S::Ok, S::Error> {
        match self.0 {
            Some(value) => value.serialize_value(serializer),
            None => serializer.serialize_unit(),
        }
    }
}

/// Streams a required field into `map`.
#[doc(hidden)]
#[inline]
pub fn ser_field<M: serde::ser::SerializeMap, T: ToValue + ?Sized>(
    map: &mut M,
    name: &str,
    value: &T,
) -> Result<(), M::Error> {
    map.serialize_entry(name, &SerializeValue(value))
}

/// Streams an optional (or optional-nullable) field into `map` when `Some`.
#[doc(hidden)]
#[inline]
pub fn ser_optional<M: serde::ser::SerializeMap, T: ToValue>(
    map: &mut M,
    name: &str,
    value: &Option<T>,
) -> Result<(), M::Error> {
    if let Some(inner) = value {
        map.serialize_entry(name, &SerializeValue(inner))?;
    }
    Ok(())
}

/// Streams a required-nullable field into `map` (`null` when `None`).
#[doc(hidden)]
#[inline]
pub fn ser_required_nullable<M: serde::ser::SerializeMap, T: ToValue>(
    map: &mut M,
    name: &str,
    value: &Option<T>,
) -> Result<(), M::Error> {
    map.serialize_entry(name, &SerializeNullableField(value))
}

/// A type that can be read from the data model.
pub trait FromValue: Sized {
    /// Whether [`into_lossless_value`](Self::into_lossless_value) always
    /// reconstructs the exact wire [`Value`] this instance was decoded from.
    #[doc(hidden)]
    const IS_LOSSLESS_FROM_VALUE: bool = false;

    /// Whether [`into_raw_value_lossy`](Self::into_raw_value_lossy) can recover
    /// a [`Value`] when an enclosing optional container degrades on a sibling item.
    #[doc(hidden)]
    const SUPPORTS_RAW_RECOVERY: bool = Self::IS_LOSSLESS_FROM_VALUE;

    /// Reads the typed value, consuming the wire value.
    fn from_value(value: Value) -> Result<Self, DecodeError>;

    /// Reads the typed value as part of an XRPC input: a malformed optional
    /// field anywhere inside it is an error. See the [module docs](self).
    ///
    /// The default is [`from_value`](Self::from_value), which is right for a
    /// type with no optional fields and nothing nested. An object overrides
    /// it to read with [`ObjectReader::new_strict`]; a container overrides it
    /// to pass the strictness on to what it holds.
    fn from_value_strict(value: Value) -> Result<Self, DecodeError> {
        Self::from_value(value)
    }

    /// Reads the typed value leniently, returning the untouched wire value on
    /// error so [`ObjectReader::optional`] can retain degraded values without
    /// cloning upfront.
    fn try_from_value(value: Value) -> Result<Self, (DecodeError, Value)> {
        let backup = value.clone();
        Self::from_value(value).map_err(|error| (error, backup))
    }

    /// Reconstructs the exact wire [`Value`] when `Self::IS_LOSSLESS_FROM_VALUE` is true.
    #[doc(hidden)]
    fn into_lossless_value(self) -> Option<Value> {
        None
    }

    /// Reconstructs a wire [`Value`] for degraded optional recovery when
    /// `Self::SUPPORTS_RAW_RECOVERY` is true.
    #[doc(hidden)]
    fn into_raw_value_lossy(self) -> Option<Value> {
        self.into_lossless_value()
    }

    /// Streams this value leniently directly from a serde deserializer without
    /// allocating an intermediate [`Value`] tree when possible.
    #[doc(hidden)]
    fn deserialize_lenient<'de, D: serde::Deserializer<'de>>(
        deserializer: D,
    ) -> Result<Self, D::Error> {
        let value =
            ValueVisitor::lenient_at_depth(current_stream_depth()).deserialize(deserializer)?;
        Self::from_value(value).map_err(D::Error::custom)
    }

    /// Streams an optional field value leniently without allocating [`Value`] on
    /// the happy path when specialized.
    #[doc(hidden)]
    fn deserialize_lenient_opt<'de, D: serde::Deserializer<'de>>(
        deserializer: D,
    ) -> Result<LenientOpt<Self>, D::Error> {
        let value =
            ValueVisitor::lenient_at_depth(current_stream_depth()).deserialize(deserializer)?;
        if matches!(value, Value::Null) {
            return Ok(LenientOpt::Null);
        }
        match Self::try_from_value(value) {
            Ok(typed) => Ok(LenientOpt::Some(typed)),
            Err((_, raw)) => Ok(LenientOpt::Degraded(raw)),
        }
    }

    /// Streams a union member object whose leading `"$type"` key has already
    /// been consumed.
    #[doc(hidden)]
    fn deserialize_untagged_after_type<'de, A: MapAccess<'de>>(
        mut access: A,
    ) -> Result<Self, A::Error> {
        let _depth = enter_stream_depth::<A::Error>()?;
        let child = ValueVisitor::lenient_at_depth(current_stream_depth());
        let mut map = MapBuilder::new();
        while let Some(key) = access.next_key::<String>()? {
            if key == "$type" {
                return Err(de::Error::custom("duplicate JSON object key"));
            }
            let val = access.next_value_seed(child)?;
            if map.try_push(key, val).is_err() {
                return Err(de::Error::custom("duplicate JSON object key"));
            }
        }
        let map = map.finish();
        Self::from_value(Value::Object(map)).map_err(de::Error::custom)
    }

    /// Streams an optional union member object whose leading `"$type"` key has
    /// already been consumed, recovering the full tagged [`Value`] if the
    /// member fails to decode.
    #[doc(hidden)]
    fn deserialize_untagged_after_type_opt<'de, A: MapAccess<'de>>(
        type_tag: &str,
        mut access: A,
    ) -> Result<Result<Self, Value>, A::Error> {
        let _depth = enter_stream_depth::<A::Error>()?;
        let child = ValueVisitor::lenient_at_depth(current_stream_depth());
        let mut map = MapBuilder::new();
        while let Some(key) = access.next_key::<String>()? {
            if key == "$type" {
                return Err(de::Error::custom("duplicate JSON object key"));
            }
            let val = access.next_value_seed(child)?;
            if map.try_push(key, val).is_err() {
                return Err(de::Error::custom("duplicate JSON object key"));
            }
        }
        let map = map.finish();
        Ok(match Self::try_from_value(Value::Object(map)) {
            Ok(typed) => Ok(typed),
            Err((_, raw)) => Err(crate::unknown::restore_type_tag(
                raw,
                Some(Value::String(type_tag.to_owned())),
            )),
        })
    }
}

/// Reads a typed value strictly or leniently. Generated unions use this to
/// decode the member they dispatched to in the mode they were asked for.
pub fn decode_value<T: FromValue>(value: Value, strict: bool) -> Result<T, DecodeError> {
    if strict {
        T::from_value_strict(value)
    } else {
        T::from_value(value)
    }
}

/// Encodes a typed value as JSON. Object keys are written in sorted order.
pub fn to_json<T: ToValue + ?Sized>(value: &T) -> Result<Vec<u8>, EncodeError> {
    serde_json::to_vec(&SerializeValue(value))
        .map_err(|error| EncodeError::Custom(error.to_string()))
}

/// Decodes a typed value from JSON. Duplicate keys are refused. A number
/// with a fractional part is kept as [`Value::Float`] in an untyped position
/// and refused by every typed field; one that is an exact integer (`1.0`)
/// reads as an integer.
pub fn from_json<T: FromValue>(json: &[u8]) -> Result<T, DecodeError> {
    // Validating once lets serde_json borrow keys and string values without
    // validating UTF-8 again at every field. Keep the original JSON error
    // reporting for malformed byte input.
    let Ok(text) = std::str::from_utf8(json) else {
        return from_json_fallback(json);
    };
    let reset = StreamDepthReset::new();
    let mut deserializer = serde_json::Deserializer::from_str(text);
    if let Ok(typed) = T::deserialize_lenient(&mut deserializer)
        && deserializer.end().is_ok()
    {
        return Ok(typed);
    }
    drop(reset);
    from_json_fallback(json)
}

#[cold]
fn from_json_fallback<T: FromValue>(json: &[u8]) -> Result<T, DecodeError> {
    let value: Value =
        serde_json::from_slice(json).map_err(|error| DecodeError::Json(error.to_string()))?;
    T::from_value(value)
}

/// Decodes a typed value strictly from JSON (e.g. an XRPC request body).
/// Floats, duplicate keys, and malformed optional fields anywhere in the
/// object tree are refused.
pub fn from_json_strict<T: FromValue>(json: &[u8]) -> Result<T, DecodeError> {
    use serde::de::DeserializeSeed as _;
    let json_error = |error: serde_json::Error| DecodeError::Json(error.to_string());
    let mut deserializer = serde_json::Deserializer::from_slice(json);
    let value = ValueVisitor::STRICT
        .deserialize(&mut deserializer)
        .map_err(json_error)?;
    deserializer.end().map_err(json_error)?;
    T::from_value_strict(value)
}

/// Encodes a typed value as canonical DAG-CBOR. A value holding a
/// [`Value::Float`] is refused.
pub fn to_dag_cbor<T: ToValue + ?Sized>(value: &T) -> Result<Vec<u8>, EncodeError> {
    // Streams through `serialize_value` when that gives the same bytes; any
    // value the stream cannot write exactly is built as a `Value` instead,
    // which also decides every refusal.
    if let Some(bytes) = dagcbor::encode_streaming(value) {
        return Ok(bytes);
    }
    dagcbor::try_encode(&value.to_value()?)
}

/// Computes the CID of a typed value's canonical DAG-CBOR representation. A
/// value holding a [`Value::Float`] is refused.
pub fn cid_of<T: ToValue + ?Sized>(value: &T) -> Result<Cid, EncodeError> {
    Ok(Cid::for_dag_cbor(&to_dag_cbor(value)?))
}

/// Decodes a typed value from canonical DAG-CBOR. Non-canonical input is
/// refused.
pub fn from_dag_cbor<T: FromValue>(bytes: &[u8]) -> Result<T, DecodeError> {
    T::from_value(dagcbor::decode(bytes)?)
}

/// Decodes a typed value strictly from canonical DAG-CBOR. Non-canonical
/// input and malformed optional fields anywhere in the object tree are refused.
pub fn from_dag_cbor_strict<T: FromValue>(bytes: &[u8]) -> Result<T, DecodeError> {
    T::from_value_strict(dagcbor::decode(bytes)?)
}

/// Decodes a typed canonical DAG-CBOR value using custom resource limits.
pub fn from_dag_cbor_with<T: FromValue>(
    bytes: &[u8],
    limits: dagcbor::Limits,
) -> Result<T, DecodeError> {
    T::from_value(dagcbor::decode_with(bytes, limits)?)
}

/// Decodes a typed canonical DAG-CBOR value strictly using custom resource
/// limits.
pub fn from_dag_cbor_with_strict<T: FromValue>(
    bytes: &[u8],
    limits: dagcbor::Limits,
) -> Result<T, DecodeError> {
    T::from_value_strict(dagcbor::decode_with(bytes, limits)?)
}

/// Body of a generated `impl serde::Serialize`.
pub fn serialize<T, S>(value: &T, serializer: S) -> Result<S::Ok, S::Error>
where
    T: ToValue + ?Sized,
    S: serde::Serializer,
{
    value.serialize_value(serializer)
}

/// Body of a generated `impl serde::Deserialize`.
pub fn deserialize<'de, T, D>(deserializer: D) -> Result<T, D::Error>
where
    T: FromValue,
    D: serde::Deserializer<'de>,
{
    let _reset = StreamDepthReset::new_if_outermost();
    T::deserialize_lenient(deserializer)
}

/// Body of a strict generated `impl serde::Deserialize` (XRPC inputs).
///
/// Parses the wire value with `ValueVisitor::STRICT` (rejecting JSON floats,
/// duplicate keys, and malformed `$link`/`$bytes` lookalikes even in untyped
/// [`Value`] positions) and decodes via [`FromValue::from_value_strict`].
///
/// # Errors
///
/// Returns the underlying serde error if parsing fails or strict typed
/// decoding fails.
pub fn deserialize_strict<'de, T, D>(deserializer: D) -> Result<T, D::Error>
where
    T: FromValue,
    D: serde::Deserializer<'de>,
{
    use serde::de::DeserializeSeed as _;
    let value = ValueVisitor::STRICT.deserialize(deserializer)?;
    T::from_value_strict(value).map_err(D::Error::custom)
}

fn mismatch(expected: &'static str, found: &Value) -> DecodeError {
    DecodeError::TypeMismatch {
        expected,
        found: found.kind(),
    }
}

fn reject_floats(value: &Value) -> Result<(), DecodeError> {
    if !value.contains_float() {
        return Ok(());
    }
    let mut stack: Vec<(Option<&str>, &Value)> = vec![(None, value)];
    while let Some((field, current)) = stack.pop() {
        match current {
            Value::Float(_) => {
                let err = DecodeError::Custom(
                    "floats are not allowed in the AT Protocol data model".to_owned(),
                );
                return Err(match field {
                    Some(name) => err.in_field(name),
                    None => err,
                });
            }
            Value::Array(items) => {
                for item in items.iter().rev() {
                    stack.push((field, item));
                }
            }
            Value::Object(map) => {
                // Byte order, so the float reported is the one the earlier
                // `BTreeMap` walk found first.
                for (key, item) in map.sorted_entries().into_iter().rev() {
                    stack.push((Some(key.as_str()), item));
                }
            }
            _ => {}
        }
    }
    Ok(())
}

impl ToValue for Value {
    fn to_value(&self) -> Result<Value, EncodeError> {
        Ok(self.clone())
    }

    fn serialize_value<S: serde::Serializer>(&self, serializer: S) -> Result<S::Ok, S::Error> {
        serde::Serialize::serialize(self, serializer)
    }
}

impl FromValue for Value {
    const IS_LOSSLESS_FROM_VALUE: bool = true;

    fn from_value(value: Value) -> Result<Self, DecodeError> {
        Ok(value)
    }

    fn from_value_strict(value: Value) -> Result<Self, DecodeError> {
        reject_floats(&value)?;
        Ok(value)
    }

    fn try_from_value(value: Value) -> Result<Self, (DecodeError, Value)> {
        Ok(value)
    }

    fn into_lossless_value(self) -> Option<Value> {
        Some(self)
    }

    fn deserialize_lenient<'de, D: serde::Deserializer<'de>>(
        deserializer: D,
    ) -> Result<Self, D::Error> {
        ValueVisitor::lenient_at_depth(current_stream_depth()).deserialize(deserializer)
    }

    fn deserialize_lenient_opt<'de, D: serde::Deserializer<'de>>(
        deserializer: D,
    ) -> Result<LenientOpt<Self>, D::Error> {
        let value =
            ValueVisitor::lenient_at_depth(current_stream_depth()).deserialize(deserializer)?;
        if matches!(value, Value::Null) {
            Ok(LenientOpt::Null)
        } else {
            Ok(LenientOpt::Some(value))
        }
    }
}

impl ToValue for String {
    fn to_value(&self) -> Result<Value, EncodeError> {
        self.as_str().to_value()
    }

    fn serialize_value<S: serde::Serializer>(&self, serializer: S) -> Result<S::Ok, S::Error> {
        serializer.serialize_str(self)
    }
}

impl ToValue for str {
    fn to_value(&self) -> Result<Value, EncodeError> {
        Ok(Value::String(self.to_owned()))
    }

    fn serialize_value<S: serde::Serializer>(&self, serializer: S) -> Result<S::Ok, S::Error> {
        serializer.serialize_str(self)
    }
}

impl FromValue for String {
    const IS_LOSSLESS_FROM_VALUE: bool = true;

    fn from_value(value: Value) -> Result<Self, DecodeError> {
        match value {
            Value::String(text) => Ok(text),
            other => Err(mismatch("string", &other)),
        }
    }

    fn try_from_value(value: Value) -> Result<Self, (DecodeError, Value)> {
        match value {
            Value::String(text) => Ok(text),
            other => Err((mismatch("string", &other), other)),
        }
    }

    fn into_lossless_value(self) -> Option<Value> {
        Some(Value::String(self))
    }

    fn deserialize_lenient<'de, D: serde::Deserializer<'de>>(
        deserializer: D,
    ) -> Result<Self, D::Error> {
        <Self as serde::Deserialize>::deserialize(deserializer)
    }

    fn deserialize_lenient_opt<'de, D: serde::Deserializer<'de>>(
        deserializer: D,
    ) -> Result<LenientOpt<Self>, D::Error> {
        deserializer.deserialize_any(StringOptVisitor)
    }
}

impl ToValue for bool {
    fn to_value(&self) -> Result<Value, EncodeError> {
        Ok(Value::Bool(*self))
    }

    fn serialize_value<S: serde::Serializer>(&self, serializer: S) -> Result<S::Ok, S::Error> {
        serializer.serialize_bool(*self)
    }
}

impl FromValue for bool {
    const IS_LOSSLESS_FROM_VALUE: bool = true;

    fn from_value(value: Value) -> Result<Self, DecodeError> {
        match value {
            Value::Bool(flag) => Ok(flag),
            other => Err(mismatch("boolean", &other)),
        }
    }

    fn try_from_value(value: Value) -> Result<Self, (DecodeError, Value)> {
        match value {
            Value::Bool(flag) => Ok(flag),
            other => Err((mismatch("boolean", &other), other)),
        }
    }

    fn into_lossless_value(self) -> Option<Value> {
        Some(Value::Bool(self))
    }

    fn deserialize_lenient<'de, D: serde::Deserializer<'de>>(
        deserializer: D,
    ) -> Result<Self, D::Error> {
        <Self as serde::Deserialize>::deserialize(deserializer)
    }

    fn deserialize_lenient_opt<'de, D: serde::Deserializer<'de>>(
        deserializer: D,
    ) -> Result<LenientOpt<Self>, D::Error> {
        deserializer.deserialize_any(BoolOptVisitor)
    }
}

impl ToValue for i64 {
    fn to_value(&self) -> Result<Value, EncodeError> {
        Ok(Value::Integer(*self))
    }

    fn serialize_value<S: serde::Serializer>(&self, serializer: S) -> Result<S::Ok, S::Error> {
        serializer.serialize_i64(*self)
    }
}

impl FromValue for i64 {
    const IS_LOSSLESS_FROM_VALUE: bool = true;

    fn from_value(value: Value) -> Result<Self, DecodeError> {
        match value {
            Value::Integer(number) => Ok(number),
            other => Err(mismatch("integer", &other)),
        }
    }

    fn try_from_value(value: Value) -> Result<Self, (DecodeError, Value)> {
        match value {
            Value::Integer(number) => Ok(number),
            other => Err((mismatch("integer", &other), other)),
        }
    }

    fn into_lossless_value(self) -> Option<Value> {
        Some(Value::Integer(self))
    }

    fn deserialize_lenient<'de, D: serde::Deserializer<'de>>(
        deserializer: D,
    ) -> Result<Self, D::Error> {
        deserializer.deserialize_any(I64LenientVisitor)
    }

    fn deserialize_lenient_opt<'de, D: serde::Deserializer<'de>>(
        deserializer: D,
    ) -> Result<LenientOpt<Self>, D::Error> {
        deserializer.deserialize_any(I64OptVisitor)
    }
}

impl<T: ToValue> ToValue for Vec<T> {
    fn to_value(&self) -> Result<Value, EncodeError> {
        self.iter()
            .map(T::to_value)
            .collect::<Result<_, _>>()
            .map(Value::Array)
    }

    fn serialize_value<S: serde::Serializer>(&self, serializer: S) -> Result<S::Ok, S::Error> {
        use serde::ser::SerializeSeq as _;
        let mut seq = serializer.serialize_seq(Some(self.len()))?;
        for item in self {
            seq.serialize_element(&SerializeValue(item))?;
        }
        seq.end()
    }
}

impl<T: FromValue> FromValue for Vec<T> {
    const IS_LOSSLESS_FROM_VALUE: bool = T::IS_LOSSLESS_FROM_VALUE;
    const SUPPORTS_RAW_RECOVERY: bool = T::SUPPORTS_RAW_RECOVERY;

    fn from_value(value: Value) -> Result<Self, DecodeError> {
        match value {
            Value::Array(items) => items.into_iter().map(T::from_value).collect(),
            other => Err(mismatch("array", &other)),
        }
    }

    fn from_value_strict(value: Value) -> Result<Self, DecodeError> {
        match value {
            Value::Array(items) => items.into_iter().map(T::from_value_strict).collect(),
            other => Err(mismatch("array", &other)),
        }
    }

    fn try_from_value(value: Value) -> Result<Self, (DecodeError, Value)> {
        let Value::Array(items) = value else {
            return Err((mismatch("array", &value), value));
        };
        if items.is_empty() {
            return Ok(Self::new());
        }
        if T::SUPPORTS_RAW_RECOVERY {
            let mut out = Self::with_capacity(items.len());
            let mut iter = items.into_iter();
            while let Some(item) = iter.next() {
                match T::try_from_value(item) {
                    Ok(typed) => out.push(typed),
                    Err((err, failed)) => {
                        let mut restored = Vec::with_capacity(out.len() + 1 + iter.len());
                        for prev in out {
                            if let Some(val) = prev.into_raw_value_lossy() {
                                restored.push(val);
                            }
                        }
                        restored.push(failed);
                        restored.extend(iter);
                        return Err((err, Value::Array(restored)));
                    }
                }
            }
            return Ok(out);
        }
        if items.len() == 1 {
            let only = items.into_iter().next().expect("checked len == 1");
            return match T::try_from_value(only) {
                Ok(typed) => Ok(vec![typed]),
                Err((err, raw)) => Err((err, Value::Array(vec![raw]))),
            };
        }
        let backup = Value::Array(items.clone());
        items
            .into_iter()
            .map(T::from_value)
            .collect::<Result<Self, _>>()
            .map_err(|err| (err, backup))
    }

    fn into_lossless_value(self) -> Option<Value> {
        if !T::IS_LOSSLESS_FROM_VALUE {
            return None;
        }
        let mut out = Vec::with_capacity(self.len());
        for item in self {
            out.push(item.into_lossless_value()?);
        }
        Some(Value::Array(out))
    }

    fn into_raw_value_lossy(self) -> Option<Value> {
        if !T::SUPPORTS_RAW_RECOVERY {
            return None;
        }
        let mut out = Vec::with_capacity(self.len());
        for item in self {
            out.push(item.into_raw_value_lossy()?);
        }
        Some(Value::Array(out))
    }

    fn deserialize_lenient<'de, D: serde::Deserializer<'de>>(
        deserializer: D,
    ) -> Result<Self, D::Error> {
        deserializer.deserialize_seq(VecLenientVisitor::<T>(std::marker::PhantomData))
    }

    fn deserialize_lenient_opt<'de, D: serde::Deserializer<'de>>(
        deserializer: D,
    ) -> Result<LenientOpt<Self>, D::Error> {
        deserializer.deserialize_any(VecOptVisitor::<T>(std::marker::PhantomData))
    }
}

impl<T: ToValue + ?Sized> ToValue for Box<T> {
    fn to_value(&self) -> Result<Value, EncodeError> {
        (**self).to_value()
    }

    fn serialize_value<S: serde::Serializer>(&self, serializer: S) -> Result<S::Ok, S::Error> {
        (**self).serialize_value(serializer)
    }

    fn serialize_tagged_value<S: serde::Serializer>(
        &self,
        type_id: &str,
        serializer: S,
    ) -> Result<S::Ok, S::Error> {
        (**self).serialize_tagged_value(type_id, serializer)
    }
}

impl<T: FromValue> FromValue for Box<T> {
    const IS_LOSSLESS_FROM_VALUE: bool = T::IS_LOSSLESS_FROM_VALUE;
    const SUPPORTS_RAW_RECOVERY: bool = T::SUPPORTS_RAW_RECOVERY;

    fn from_value(value: Value) -> Result<Self, DecodeError> {
        T::from_value(value).map(Box::new)
    }

    fn from_value_strict(value: Value) -> Result<Self, DecodeError> {
        T::from_value_strict(value).map(Box::new)
    }

    fn try_from_value(value: Value) -> Result<Self, (DecodeError, Value)> {
        T::try_from_value(value).map(Box::new)
    }

    fn into_lossless_value(self) -> Option<Value> {
        (*self).into_lossless_value()
    }

    fn into_raw_value_lossy(self) -> Option<Value> {
        (*self).into_raw_value_lossy()
    }

    fn deserialize_lenient<'de, D: serde::Deserializer<'de>>(
        deserializer: D,
    ) -> Result<Self, D::Error> {
        T::deserialize_lenient(deserializer).map(Self::new)
    }

    fn deserialize_lenient_opt<'de, D: serde::Deserializer<'de>>(
        deserializer: D,
    ) -> Result<LenientOpt<Self>, D::Error> {
        Ok(match T::deserialize_lenient_opt(deserializer)? {
            LenientOpt::Null => LenientOpt::Null,
            LenientOpt::Some(inner) => LenientOpt::Some(Self::new(inner)),
            LenientOpt::Degraded(raw) => LenientOpt::Degraded(raw),
        })
    }

    fn deserialize_untagged_after_type<'de, A: MapAccess<'de>>(
        access: A,
    ) -> Result<Self, A::Error> {
        T::deserialize_untagged_after_type(access).map(Self::new)
    }

    fn deserialize_untagged_after_type_opt<'de, A: MapAccess<'de>>(
        type_tag: &str,
        access: A,
    ) -> Result<Result<Self, Value>, A::Error> {
        Ok(T::deserialize_untagged_after_type_opt(type_tag, access)?.map(Self::new))
    }
}

impl<T: ToValue> ToValue for BTreeMap<String, T> {
    fn to_value(&self) -> Result<Value, EncodeError> {
        self.iter()
            .map(|(key, item)| Ok((key.clone(), item.to_value()?)))
            .collect::<Result<_, _>>()
            .map(Value::Object)
    }

    fn serialize_value<S: serde::Serializer>(&self, serializer: S) -> Result<S::Ok, S::Error> {
        use serde::ser::SerializeMap as _;
        if self.len() == 1
            && let Some((key, _)) = self.iter().next()
            && matches!(key.as_str(), "$link" | "$bytes")
        {
            return serde::Serialize::serialize(
                &self.to_value().map_err(S::Error::custom)?,
                serializer,
            );
        }
        let mut map = serializer.serialize_map(Some(self.len()))?;
        for (key, item) in self {
            map.serialize_entry(key, &SerializeValue(item))?;
        }
        map.end()
    }
}

impl<T: FromValue> FromValue for BTreeMap<String, T> {
    const SUPPORTS_RAW_RECOVERY: bool = T::SUPPORTS_RAW_RECOVERY;

    fn from_value(value: Value) -> Result<Self, DecodeError> {
        match value {
            Value::Object(map) => map
                .into_iter()
                .map(|(key, item)| Ok((key, T::from_value(item)?)))
                .collect(),
            other => Err(mismatch("object", &other)),
        }
    }

    fn from_value_strict(value: Value) -> Result<Self, DecodeError> {
        match value {
            Value::Object(map) => map
                .into_iter()
                .map(|(key, item)| {
                    let item = T::from_value_strict(item).map_err(|error| error.in_field(&key))?;
                    Ok((key, item))
                })
                .collect(),
            other => Err(mismatch("object", &other)),
        }
    }

    fn into_raw_value_lossy(self) -> Option<Value> {
        if !T::SUPPORTS_RAW_RECOVERY {
            return None;
        }
        let mut out = Map::with_capacity(self.len());
        for (key, item) in self {
            out.push_unchecked(key, item.into_raw_value_lossy()?);
        }
        Some(Value::Object(out))
    }
}

/// Reads the fields of one object. See the [module docs](self) for the rules.
///
/// A reader is lenient ([`new`](Self::new)) or strict
/// ([`new_strict`](Self::new_strict)). The mode decides what an optional
/// field that does not decode becomes, and how nested values are decoded, so
/// the code that reads the fields is the same for both.
#[derive(Debug)]
pub struct ObjectReader {
    fields: Map,
    degraded: BTreeMap<String, Value>,
    strict: bool,
}

impl ObjectReader {
    /// Starts reading an object leniently. Fails if the value is not an
    /// object.
    pub fn new(value: Value) -> Result<Self, DecodeError> {
        Self::with_mode(value, false)
    }

    /// Starts reading an object strictly, as part of an XRPC input. Fails if
    /// the value is not an object.
    pub fn new_strict(value: Value) -> Result<Self, DecodeError> {
        Self::with_mode(value, true)
    }

    /// Starts reading an object leniently, returning the untouched value if it
    /// is not an object.
    pub fn try_new(value: Value) -> Result<Self, (DecodeError, Value)> {
        match value {
            Value::Object(fields) => Ok(Self {
                fields,
                degraded: BTreeMap::new(),
                strict: false,
            }),
            other => Err((mismatch("object", &other), other)),
        }
    }

    fn with_mode(value: Value, strict: bool) -> Result<Self, DecodeError> {
        match value {
            Value::Object(fields) => Ok(Self {
                fields,
                degraded: BTreeMap::new(),
                strict,
            }),
            other => Err(mismatch("object", &other)),
        }
    }

    /// Whether this reader is strict.
    pub fn is_strict(&self) -> bool {
        self.strict
    }

    /// The object's `$type`, if it has a string one.
    pub fn type_id(&self) -> Option<&str> {
        self.fields.get("$type").and_then(Value::as_str)
    }

    fn decode<T: FromValue>(&self, name: &str, value: Value) -> Result<T, DecodeError> {
        decode_value(value, self.strict).map_err(|error| error.in_field(name))
    }

    /// A required field: the key must be present and decode.
    pub fn required<T: FromValue>(&mut self, name: &str) -> Result<T, DecodeError> {
        let value = self
            .fields
            .swap_remove(name)
            .ok_or_else(|| DecodeError::MissingField(name.to_owned()))?;
        self.decode(name, value)
    }

    /// An optional field: absent is `None`, and so is `null` in a lenient reader.
    /// A value that does not decode, `null` included, is an error in a strict reader. In a lenient one it is `None`,
    /// and its raw form is kept for [`finish`](Self::finish) to return, so a
    /// lenient reader never returns an error here.
    pub fn optional<T: FromValue>(&mut self, name: &str) -> Result<Option<T>, DecodeError> {
        match self.fields.swap_remove(name) {
            None => Ok(None),
            // A strict reader rejects an explicit `null` in a field that is not
            // nullable: decoding `null` as `T` fails unless `T` itself accepts it.
            // Treating it as absent would let `"swapCommit": null` skip a
            // compare-and-swap guard.
            Some(Value::Null) if !self.strict => Ok(None),
            Some(value) if self.strict => self.decode(name, value).map(Some),
            Some(value) => Ok(self.lenient(name, value)),
        }
    }

    /// A required, nullable field: the key must be present; `null` is `None`.
    pub fn required_nullable<T: FromValue>(
        &mut self,
        name: &str,
    ) -> Result<Option<T>, DecodeError> {
        match self.fields.swap_remove(name) {
            None => Err(DecodeError::MissingField(name.to_owned())),
            Some(Value::Null) => Ok(None),
            Some(value) => self.decode(name, value).map(Some),
        }
    }

    /// An optional, nullable field (tri-state): absent is `None`, `null` is
    /// `Some(Nullable::Null)`. A value that does not decode is an error in a
    /// strict reader, never silently "absent", and degrades like
    /// [`optional`](Self::optional) in a lenient one.
    pub fn optional_nullable<T: FromValue>(
        &mut self,
        name: &str,
    ) -> Result<Option<Nullable<T>>, DecodeError> {
        match self.fields.swap_remove(name) {
            None => Ok(None),
            Some(Value::Null) => Ok(Some(Nullable::Null)),
            Some(value) if self.strict => self
                .decode(name, value)
                .map(|typed| Some(Nullable::Value(typed))),
            Some(value) => Ok(self.lenient(name, value).map(Nullable::Value)),
        }
    }

    /// Decodes leniently, keeping the raw value when it does not decode.
    fn lenient<T: FromValue>(&mut self, name: &str, value: Value) -> Option<T> {
        match T::try_from_value(value) {
            Ok(typed) => Some(typed),
            Err((_, raw)) => {
                self.degraded.insert(name.to_owned(), raw);
                None
            }
        }
    }

    /// Removes and returns the raw wire value for `name`, if present, without
    /// treating `null` as absent. Used by `x-security-strict-decode` optional
    /// references so explicit `null` is still rejected even when the enclosing
    /// reader is lenient.
    pub fn optional_raw(&mut self, name: &str) -> Option<Value> {
        self.fields.swap_remove(name)
    }

    /// Wire names of the optional fields that failed to decode so far. Only
    /// a lenient reader collects any; [`finish_strict`](Self::finish_strict)
    /// turns them into an error after the fact.
    pub fn degraded(&self) -> impl Iterator<Item = &str> {
        self.degraded.keys().map(String::as_str)
    }

    /// Finishes while rejecting optional fields that failed typed decoding.
    /// Unknown fields remain valid and are returned as extra data.
    pub fn finish_strict(self) -> Result<Option<BTreeMap<String, Value>>, DecodeError> {
        if let Some((key, _)) = self.degraded.first_key_value() {
            return Err(DecodeError::DegradedField(key.clone()));
        }
        Ok(self.finish())
    }

    fn validate_and_filter_type(
        &mut self,
        expected_type: &str,
        keep_matching: bool,
    ) -> Result<(), DecodeError> {
        let Some(type_val) = self.fields.get("$type") else {
            return Ok(());
        };
        if type_val.as_str() == Some(expected_type) {
            if !keep_matching {
                self.fields.swap_remove("$type");
            }
            return Ok(());
        }
        if self.strict {
            return match type_val.as_str() {
                Some(found) if !found.is_empty() => Err(DecodeError::TypeIdMismatch {
                    expected: expected_type.to_owned(),
                    found: found.to_owned(),
                }),
                _ => Err(DecodeError::InvalidType),
            };
        }
        // Lenient mode: never retain an arbitrary or malformed wire `$type`
        // that conflicts with this type's canonical identifier.
        self.fields.swap_remove("$type");
        Ok(())
    }

    /// Finishes a record (or anything else that writes its own `$type`):
    /// everything not read (minus `$type`) plus the raw form of every degraded
    /// field, or `None` when there is nothing. This is the type's
    /// `extra_data`.
    pub fn finish(mut self) -> Option<BTreeMap<String, Value>> {
        self.fields.swap_remove("$type");
        self.finish_preserving_type()
    }

    /// Finishes a record whose canonical `$type` is `expected_type`.
    ///
    /// In strict mode, a present `$type` that does not match `expected_type`
    /// is rejected. In both modes, `$type` is removed from `extra_data`
    /// because the record writes its canonical `$type` itself.
    ///
    /// # Errors
    ///
    /// Returns [`DecodeError::TypeIdMismatch`] or [`DecodeError::InvalidType`]
    /// in strict mode when `$type` is present and does not match `expected_type`.
    pub fn finish_for_type(
        mut self,
        expected_type: &str,
    ) -> Result<Option<BTreeMap<String, Value>>, DecodeError> {
        self.validate_and_filter_type(expected_type, false)?;
        Ok(self.into_extra())
    }

    /// Finishes an object that does not write its own `$type` (a named or
    /// inline object def): like [`finish`](Self::finish), but a valid string
    /// `$type` the input carried stays in `extra_data`, so re-encoding writes
    /// it back and the DAG-CBOR bytes (and CID) do not change. An absent
    /// `$type` stays absent, and a non-string or empty `$type` is discarded.
    pub fn finish_preserving_type(mut self) -> Option<BTreeMap<String, Value>> {
        if let Some(type_val) = self.fields.get("$type")
            && !matches!(type_val, Value::String(tag) if !tag.is_empty())
        {
            self.fields.swap_remove("$type");
        }
        self.into_extra()
    }

    /// Finishes a named or inline object whose canonical `$type` is
    /// `expected_type`.
    ///
    /// If the wire object carries `$type == expected_type`, it is preserved in
    /// `extra_data` so re-encoding keeps the exact bytes and CID. Any other
    /// `$type` (conflicting, empty, or non-string) is rejected in strict mode
    /// and stripped in lenient mode so an arbitrary wire `$type` is never
    /// retained or re-emitted.
    ///
    /// # Errors
    ///
    /// Returns [`DecodeError::TypeIdMismatch`] or [`DecodeError::InvalidType`]
    /// in strict mode when `$type` is present and does not match `expected_type`.
    pub fn finish_preserving_type_for(
        mut self,
        expected_type: &str,
    ) -> Result<Option<BTreeMap<String, Value>>, DecodeError> {
        self.validate_and_filter_type(expected_type, true)?;
        Ok(self.into_extra())
    }

    /// The unread fields plus the raw form of every degraded field, as
    /// `extra_data`, or `None` when there is nothing.
    fn into_extra(self) -> Option<BTreeMap<String, Value>> {
        if self.fields.is_empty() && self.degraded.is_empty() {
            return None;
        }
        let mut extra = self.fields.into_btree_map();
        let mut degraded = self.degraded;
        extra.append(&mut degraded);
        Some(extra)
    }
}

const ABSENT_DECLARED_INLINE_CAP: usize = 256;

/// Writes the fields of one object. See the [module docs](self) for the rules.
#[derive(Debug)]
pub struct ObjectWriter {
    fields: Map,
    absent_buf: [u8; ABSENT_DECLARED_INLINE_CAP],
    absent_len: u16,
    absent_overflow: Vec<String>,
}

impl Default for ObjectWriter {
    fn default() -> Self {
        Self {
            fields: Map::new(),
            absent_buf: [0; ABSENT_DECLARED_INLINE_CAP],
            absent_len: 0,
            absent_overflow: Vec::new(),
        }
    }
}

impl ObjectWriter {
    /// Starts an object with no `$type` (named and inline object defs).
    pub fn new() -> Self {
        Self::default()
    }

    /// Starts an object that carries `$type` (records, blobs).
    pub fn with_type(type_id: &str) -> Self {
        let mut writer = Self::default();
        writer
            .fields
            .insert("$type".to_owned(), Value::String(type_id.to_owned()));
        writer
    }

    fn record_absent_declared(&mut self, name: &str) {
        let cur = usize::from(self.absent_len);
        if let Ok(len_u8) = u8::try_from(name.len())
            && let Some(end) = cur.checked_add(1 + name.len())
            && end <= ABSENT_DECLARED_INLINE_CAP
            && let Ok(end_u16) = u16::try_from(end)
        {
            self.absent_buf[cur] = len_u8;
            self.absent_buf[cur + 1..end].copy_from_slice(name.as_bytes());
            self.absent_len = end_u16;
        } else {
            self.absent_overflow.push(name.to_owned());
        }
    }

    fn is_declared(&self, key: &str) -> bool {
        if self.fields.contains_key(key) {
            return true;
        }
        let target = key.as_bytes();
        let end = usize::from(self.absent_len);
        let mut cursor = 0;
        while cursor < end {
            let entry_len = usize::from(self.absent_buf[cursor]);
            cursor += 1;
            if &self.absent_buf[cursor..cursor + entry_len] == target {
                return true;
            }
            cursor += entry_len;
        }
        self.absent_overflow.iter().any(|item| item == key)
    }

    fn put(&mut self, name: &str, value: &(impl ToValue + ?Sized)) -> Result<(), EncodeError> {
        let value = value.to_value().map_err(|error| EncodeError::Field {
            field: name.to_owned(),
            source: Box::new(error),
        })?;
        self.fields.insert(name.to_owned(), value);
        Ok(())
    }

    /// A required field.
    pub fn field(
        &mut self,
        name: &str,
        value: &(impl ToValue + ?Sized),
    ) -> Result<(), EncodeError> {
        self.put(name, value)
    }

    /// An optional field: omitted when `None`.
    pub fn optional<T: ToValue>(
        &mut self,
        name: &str,
        value: &Option<T>,
    ) -> Result<(), EncodeError> {
        if let Some(value) = value {
            self.put(name, value)
        } else {
            self.record_absent_declared(name);
            Ok(())
        }
    }

    /// A required, nullable field: always written, `null` when `None`.
    pub fn required_nullable<T: ToValue>(
        &mut self,
        name: &str,
        value: &Option<T>,
    ) -> Result<(), EncodeError> {
        match value {
            Some(value) => self.put(name, value),
            None => self.put(name, &Value::Null),
        }
    }

    /// An optional, nullable field: omitted when `None`, `null` for
    /// `Some(Nullable::Null)`.
    pub fn optional_nullable<T: ToValue>(
        &mut self,
        name: &str,
        value: &Option<Nullable<T>>,
    ) -> Result<(), EncodeError> {
        self.optional(name, value)
    }

    fn write_extra_filtered(
        &mut self,
        extra: Option<&BTreeMap<String, Value>>,
        expected_type: Option<&str>,
        skip_declared: bool,
    ) {
        for (key, value) in extra.into_iter().flatten() {
            if skip_declared && self.is_declared(key.as_str()) {
                continue;
            }
            if key == "$type" {
                if self.fields.contains_key("$type") {
                    continue;
                }
                let allowed = match expected_type {
                    Some(expected) => value.as_str() == Some(expected),
                    None => matches!(value, Value::String(tag) if !tag.is_empty()),
                };
                if !allowed {
                    continue;
                }
            }
            if !self.fields.contains_key(key) {
                self.fields.push_unchecked(key.clone(), value.clone());
            }
        }
    }

    /// Writes `extra_data` back. A key that a typed field already wrote is
    /// skipped, which is what makes "the raw form of a degraded field is
    /// written back only while the typed field is `None`" true.
    ///
    /// Canonical `$type` written via [`with_type`](Self::with_type) is never
    /// overridden, and non-string or empty `$type` entries are skipped.
    pub fn extra(&mut self, extra: Option<&BTreeMap<String, Value>>) {
        self.write_extra_filtered(extra, None, false);
    }

    /// Like [`extra`](Self::extra), but also drops any `$type` entry in
    /// `extra_data` that does not match `expected_type`, preventing arbitrary
    /// wire `$type` values from overriding or spoofing an object's canonical
    /// discriminator.
    pub fn extra_for_type(&mut self, extra: Option<&BTreeMap<String, Value>>, expected_type: &str) {
        self.write_extra_filtered(extra, Some(expected_type), false);
    }

    /// Writes only genuinely unknown keys from `extra_data`, skipping every
    /// declared field passed to [`field`](Self::field),
    /// [`optional`](Self::optional), [`required_nullable`](Self::required_nullable),
    /// or [`optional_nullable`](Self::optional_nullable).
    ///
    /// Use this when re-encoding after mutations so clearing an optional field
    /// to `None` never resurrects a previously degraded malformed value.
    pub fn extra_unknown_only(&mut self, extra: Option<&BTreeMap<String, Value>>) {
        self.write_extra_filtered(extra, None, true);
    }

    /// Like [`extra_unknown_only`](Self::extra_unknown_only), also enforcing
    /// that any preserved `$type` matches `expected_type`.
    pub fn extra_unknown_only_for_type(
        &mut self,
        extra: Option<&BTreeMap<String, Value>>,
        expected_type: &str,
    ) {
        self.write_extra_filtered(extra, Some(expected_type), true);
    }

    /// The finished object.
    pub fn finish(self) -> Value {
        Value::Object(self.fields)
    }
}

/// Removes a single wire key from an object's `extra_data` map, collapsing an
/// emptied map back to `None`.
///
/// Generated `clear_<field>` helpers call this alongside setting the typed
/// field to `None` so a degraded raw value is never resurrected on re-encode.
pub fn clear_extra_key(extra: &mut Option<BTreeMap<String, Value>>, key: &str) {
    if let Some(map) = extra {
        map.remove(key);
        if map.is_empty() {
            *extra = None;
        }
    }
}

/// Removes every declared field key from an object's `extra_data` map,
/// collapsing an emptied map back to `None`.
pub fn strip_declared_extra_keys(extra: &mut Option<BTreeMap<String, Value>>, declared: &[&str]) {
    if let Some(map) = extra {
        for key in declared {
            map.remove(*key);
        }
        if map.is_empty() {
            *extra = None;
        }
    }
}

// ---------------------------------------------------------------------------
// Direct streaming lenient deserialization support
// ---------------------------------------------------------------------------

/// Direct streaming switches to compact [`ValueVisitor`] frames past this depth
/// so pathological recursive unions (up to [`MAX_JSON_DEPTH`] = 64) never blow
/// a 2 MiB debug-build thread stack while normal ATProto payloads (depth <= 12)
/// stream 100% zero-`BTreeMap`.
const STREAM_DIRECT_MAX_DEPTH: usize = 12;

thread_local! {
    static STREAM_DEPTH: Cell<usize> = const { Cell::new(0) };
}

#[inline]
pub(crate) fn current_stream_depth() -> usize {
    STREAM_DEPTH.with(Cell::get)
}

struct StreamDepthReset {
    active: bool,
}

impl StreamDepthReset {
    #[inline]
    fn new() -> Self {
        STREAM_DEPTH.with(|d| d.set(0));
        Self { active: true }
    }

    #[inline]
    fn new_if_outermost() -> Self {
        let is_outer = STREAM_DEPTH.with(|d| d.get() == 0);
        Self { active: is_outer }
    }
}

impl Drop for StreamDepthReset {
    #[inline]
    fn drop(&mut self) {
        if self.active {
            STREAM_DEPTH.with(|d| d.set(0));
        }
    }
}

/// RAII guard enforcing [`MAX_JSON_DEPTH`] across streaming containers.
#[doc(hidden)]
pub struct StreamDepthGuard(());

impl fmt::Debug for StreamDepthGuard {
    fn fmt(&self, f: &mut fmt::Formatter<'_>) -> fmt::Result {
        f.debug_tuple("StreamDepthGuard").finish()
    }
}

impl Drop for StreamDepthGuard {
    #[inline]
    fn drop(&mut self) {
        STREAM_DEPTH.with(|d| d.set(d.get().saturating_sub(1)));
    }
}

#[doc(hidden)]
#[inline]
pub fn enter_stream_depth<E: de::Error>() -> Result<StreamDepthGuard, E> {
    STREAM_DEPTH.with(|d| {
        let cur = d.get();
        if cur >= MAX_JSON_DEPTH {
            Err(E::custom(DecodeError::JsonDepthExceeded(MAX_JSON_DEPTH)))
        } else {
            d.set(cur + 1);
            Ok(StreamDepthGuard(()))
        }
    })
}

/// Outcome of reading an optional wire value in lenient mode.
#[doc(hidden)]
#[derive(Debug)]
pub enum LenientOpt<T> {
    Null,
    Some(T),
    Degraded(Value),
}

struct DeserializeLenientSeed<T>(std::marker::PhantomData<T>);

impl<'de, T: FromValue> DeserializeSeed<'de> for DeserializeLenientSeed<T> {
    type Value = T;

    #[inline]
    fn deserialize<D: serde::Deserializer<'de>>(self, deserializer: D) -> Result<T, D::Error> {
        T::deserialize_lenient(deserializer)
    }
}

struct DeserializeLenientOptSeed<T>(std::marker::PhantomData<T>);

impl<'de, T: FromValue> DeserializeSeed<'de> for DeserializeLenientOptSeed<T> {
    type Value = LenientOpt<T>;

    #[inline]
    fn deserialize<D: serde::Deserializer<'de>>(
        self,
        deserializer: D,
    ) -> Result<LenientOpt<T>, D::Error> {
        T::deserialize_lenient_opt(deserializer)
    }
}

macro_rules! forward_non_matching_to_lenient_value {
    ($($method:ident($arg:ident: $ty:ty)),+ $(,)?) => {
        $(
            #[cold]
            fn $method<DeErr: de::Error>(self, $arg: $ty) -> Result<Self::Value, DeErr> {
                ValueVisitor::lenient_at_depth(current_stream_depth())
                    .$method($arg)
                    .map(LenientOpt::Degraded)
            }
        )+
    };
}

struct StringOptVisitor;

impl<'de> Visitor<'de> for StringOptVisitor {
    type Value = LenientOpt<String>;

    fn expecting(&self, f: &mut fmt::Formatter<'_>) -> fmt::Result {
        f.write_str("an optional string")
    }

    fn visit_unit<E: de::Error>(self) -> Result<Self::Value, E> {
        Ok(LenientOpt::Null)
    }

    fn visit_none<E: de::Error>(self) -> Result<Self::Value, E> {
        Ok(LenientOpt::Null)
    }

    fn visit_str<E: de::Error>(self, v: &str) -> Result<Self::Value, E> {
        Ok(LenientOpt::Some(v.to_owned()))
    }

    fn visit_string<E: de::Error>(self, v: String) -> Result<Self::Value, E> {
        Ok(LenientOpt::Some(v))
    }

    forward_non_matching_to_lenient_value!(
        visit_bool(v: bool),
        visit_i64(v: i64),
        visit_u64(v: u64),
        visit_f64(v: f64),
        visit_bytes(v: &[u8]),
        visit_byte_buf(v: Vec<u8>),
    );

    fn visit_seq<A: SeqAccess<'de>>(self, seq: A) -> Result<Self::Value, A::Error> {
        ValueVisitor::lenient_at_depth(current_stream_depth())
            .visit_seq(seq)
            .map(LenientOpt::Degraded)
    }

    fn visit_map<A: MapAccess<'de>>(self, map: A) -> Result<Self::Value, A::Error> {
        ValueVisitor::lenient_at_depth(current_stream_depth())
            .visit_map(map)
            .map(LenientOpt::Degraded)
    }
}

struct BoolOptVisitor;

impl<'de> Visitor<'de> for BoolOptVisitor {
    type Value = LenientOpt<bool>;

    fn expecting(&self, f: &mut fmt::Formatter<'_>) -> fmt::Result {
        f.write_str("an optional boolean")
    }

    fn visit_unit<E: de::Error>(self) -> Result<Self::Value, E> {
        Ok(LenientOpt::Null)
    }

    fn visit_none<E: de::Error>(self) -> Result<Self::Value, E> {
        Ok(LenientOpt::Null)
    }

    fn visit_bool<E: de::Error>(self, v: bool) -> Result<Self::Value, E> {
        Ok(LenientOpt::Some(v))
    }

    forward_non_matching_to_lenient_value!(
        visit_i64(v: i64),
        visit_u64(v: u64),
        visit_f64(v: f64),
        visit_str(v: &str),
        visit_string(v: String),
        visit_bytes(v: &[u8]),
        visit_byte_buf(v: Vec<u8>),
    );

    fn visit_seq<A: SeqAccess<'de>>(self, seq: A) -> Result<Self::Value, A::Error> {
        ValueVisitor::lenient_at_depth(current_stream_depth())
            .visit_seq(seq)
            .map(LenientOpt::Degraded)
    }

    fn visit_map<A: MapAccess<'de>>(self, map: A) -> Result<Self::Value, A::Error> {
        ValueVisitor::lenient_at_depth(current_stream_depth())
            .visit_map(map)
            .map(LenientOpt::Degraded)
    }
}

struct I64LenientVisitor;

impl Visitor<'_> for I64LenientVisitor {
    type Value = i64;

    fn expecting(&self, f: &mut fmt::Formatter<'_>) -> fmt::Result {
        f.write_str("a 64-bit signed integer")
    }

    fn visit_i64<E: de::Error>(self, v: i64) -> Result<i64, E> {
        Ok(v)
    }

    fn visit_u64<E: de::Error>(self, v: u64) -> Result<i64, E> {
        i64::try_from(v).map_err(|_| E::custom("integer outside the signed 64-bit range"))
    }

    fn visit_f64<E: de::Error>(self, v: f64) -> Result<i64, E> {
        if v.fract() == 0.0 && v.abs() < MAX_EXACT_F64_INTEGER {
            #[allow(clippy::cast_possible_truncation)]
            Ok(v as i64)
        } else {
            Err(E::custom("expected integer, got float"))
        }
    }
}

struct I64OptVisitor;

impl<'de> Visitor<'de> for I64OptVisitor {
    type Value = LenientOpt<i64>;

    fn expecting(&self, f: &mut fmt::Formatter<'_>) -> fmt::Result {
        f.write_str("an optional 64-bit signed integer")
    }

    fn visit_unit<E: de::Error>(self) -> Result<Self::Value, E> {
        Ok(LenientOpt::Null)
    }

    fn visit_none<E: de::Error>(self) -> Result<Self::Value, E> {
        Ok(LenientOpt::Null)
    }

    fn visit_i64<E: de::Error>(self, v: i64) -> Result<Self::Value, E> {
        Ok(LenientOpt::Some(v))
    }

    fn visit_u64<E: de::Error>(self, v: u64) -> Result<Self::Value, E> {
        i64::try_from(v)
            .map(LenientOpt::Some)
            .map_err(|_| E::custom("integer outside the signed 64-bit range"))
    }

    fn visit_f64<E: de::Error>(self, v: f64) -> Result<Self::Value, E> {
        if v.fract() == 0.0 && v.abs() < MAX_EXACT_F64_INTEGER {
            #[allow(clippy::cast_possible_truncation)]
            return Ok(LenientOpt::Some(v as i64));
        }
        Float::new(v)
            .map(|f| LenientOpt::Degraded(Value::Float(f)))
            .ok_or_else(|| E::custom("floats are not allowed in the AT Protocol data model"))
    }

    forward_non_matching_to_lenient_value!(
        visit_bool(v: bool),
        visit_str(v: &str),
        visit_string(v: String),
        visit_bytes(v: &[u8]),
        visit_byte_buf(v: Vec<u8>),
    );

    fn visit_seq<A: SeqAccess<'de>>(self, seq: A) -> Result<Self::Value, A::Error> {
        ValueVisitor::lenient_at_depth(current_stream_depth())
            .visit_seq(seq)
            .map(LenientOpt::Degraded)
    }

    fn visit_map<A: MapAccess<'de>>(self, map: A) -> Result<Self::Value, A::Error> {
        ValueVisitor::lenient_at_depth(current_stream_depth())
            .visit_map(map)
            .map(LenientOpt::Degraded)
    }
}

// Returning unit from the seed avoids moving a large generated record through
// SeqAccess's Option before placing it in its destination vector.
struct AppendLenientElement<'a, T>(&'a mut Vec<T>);

impl<'de, T: FromValue> DeserializeSeed<'de> for AppendLenientElement<'_, T> {
    type Value = ();

    fn deserialize<D: serde::Deserializer<'de>>(self, deserializer: D) -> Result<(), D::Error> {
        self.0.push(T::deserialize_lenient(deserializer)?);
        Ok(())
    }
}

struct VecLenientVisitor<T>(std::marker::PhantomData<T>);

impl<'de, T: FromValue> Visitor<'de> for VecLenientVisitor<T> {
    type Value = Vec<T>;

    fn expecting(&self, f: &mut fmt::Formatter<'_>) -> fmt::Result {
        f.write_str("a sequence")
    }

    fn visit_seq<A: SeqAccess<'de>>(self, mut seq: A) -> Result<Vec<T>, A::Error> {
        if current_stream_depth() >= STREAM_DIRECT_MAX_DEPTH {
            let val = ValueVisitor::lenient_at_depth(current_stream_depth()).visit_seq(seq)?;
            return Vec::<T>::from_value(val).map_err(de::Error::custom);
        }
        let _depth = enter_stream_depth::<A::Error>()?;
        let mut out = Vec::with_capacity(seq.size_hint().unwrap_or(0).min(64));
        while seq
            .next_element_seed(AppendLenientElement(&mut out))?
            .is_some()
        {}
        Ok(out)
    }
}

struct VecOptVisitor<T>(std::marker::PhantomData<T>);

impl<'de, T: FromValue> Visitor<'de> for VecOptVisitor<T> {
    type Value = LenientOpt<Vec<T>>;

    fn expecting(&self, f: &mut fmt::Formatter<'_>) -> fmt::Result {
        f.write_str("an optional sequence")
    }

    fn visit_unit<E: de::Error>(self) -> Result<Self::Value, E> {
        Ok(LenientOpt::Null)
    }

    fn visit_none<E: de::Error>(self) -> Result<Self::Value, E> {
        Ok(LenientOpt::Null)
    }

    fn visit_seq<A: SeqAccess<'de>>(self, mut seq: A) -> Result<Self::Value, A::Error> {
        if current_stream_depth() >= STREAM_DIRECT_MAX_DEPTH {
            let val = ValueVisitor::lenient_at_depth(current_stream_depth()).visit_seq(seq)?;
            return Ok(match Vec::<T>::try_from_value(val) {
                Ok(typed) => LenientOpt::Some(typed),
                Err((_, raw)) => LenientOpt::Degraded(raw),
            });
        }
        let _depth = enter_stream_depth::<A::Error>()?;
        if T::SUPPORTS_RAW_RECOVERY {
            let mut out = Vec::with_capacity(seq.size_hint().unwrap_or(0).min(64));
            while let Some(step) =
                seq.next_element_seed(DeserializeLenientOptSeed::<T>(std::marker::PhantomData))?
            {
                match step {
                    LenientOpt::Some(item) => out.push(item),
                    LenientOpt::Null => {
                        return finish_degraded_seq(out, Value::Null, &mut seq);
                    }
                    LenientOpt::Degraded(raw) => {
                        return finish_degraded_seq(out, raw, &mut seq);
                    }
                }
            }
            return Ok(LenientOpt::Some(out));
        }
        let child = ValueVisitor::lenient_at_depth(current_stream_depth());
        let Some(first) = seq.next_element_seed(child)? else {
            return Ok(LenientOpt::Some(Vec::new()));
        };
        let mut items = Vec::with_capacity(seq.size_hint().unwrap_or(0).min(64) + 1);
        items.push(first);
        while let Some(rest) = seq.next_element_seed(child)? {
            items.push(rest);
        }
        Ok(match Vec::<T>::try_from_value(Value::Array(items)) {
            Ok(typed) => LenientOpt::Some(typed),
            Err((_, raw)) => LenientOpt::Degraded(raw),
        })
    }

    forward_non_matching_to_lenient_value!(
        visit_bool(v: bool),
        visit_i64(v: i64),
        visit_u64(v: u64),
        visit_f64(v: f64),
        visit_str(v: &str),
        visit_string(v: String),
        visit_bytes(v: &[u8]),
        visit_byte_buf(v: Vec<u8>),
    );

    fn visit_map<A: MapAccess<'de>>(self, map: A) -> Result<Self::Value, A::Error> {
        ValueVisitor::lenient_at_depth(current_stream_depth())
            .visit_map(map)
            .map(LenientOpt::Degraded)
    }
}

#[cold]
fn finish_degraded_seq<'de, T: FromValue, A: SeqAccess<'de>>(
    prior: Vec<T>,
    failed: Value,
    seq: &mut A,
) -> Result<LenientOpt<Vec<T>>, A::Error> {
    let mut restored = Vec::with_capacity(prior.len() + 2);
    for item in prior {
        if let Some(val) = item.into_raw_value_lossy() {
            restored.push(val);
        }
    }
    restored.push(failed);
    let child = ValueVisitor::lenient_at_depth(current_stream_depth());
    while let Some(rest) = seq.next_element_seed(child)? {
        restored.push(rest);
    }
    Ok(LenientOpt::Degraded(Value::Array(restored)))
}

/// Streams a string-backed syntax value without allocating a [`Value`].
#[doc(hidden)]
#[inline]
pub fn deserialize_str_parsed<'de, D, T, E, FStr, FOwned>(
    deserializer: D,
    parse_str: FStr,
    parse_owned: FOwned,
) -> Result<T, D::Error>
where
    D: serde::Deserializer<'de>,
    E: fmt::Display,
    FStr: FnOnce(&str) -> Result<T, E>,
    FOwned: FnOnce(String) -> Result<T, E>,
{
    struct StrParsedVisitor<FStr, FOwned> {
        parse_str: FStr,
        parse_owned: FOwned,
    }

    impl<T, E, FStr, FOwned> Visitor<'_> for StrParsedVisitor<FStr, FOwned>
    where
        E: fmt::Display,
        FStr: FnOnce(&str) -> Result<T, E>,
        FOwned: FnOnce(String) -> Result<T, E>,
    {
        type Value = T;

        fn expecting(&self, f: &mut fmt::Formatter<'_>) -> fmt::Result {
            f.write_str("a string")
        }

        #[inline]
        fn visit_str<Err: de::Error>(self, v: &str) -> Result<T, Err> {
            (self.parse_str)(v).map_err(Err::custom)
        }

        #[inline]
        fn visit_string<Err: de::Error>(self, v: String) -> Result<T, Err> {
            (self.parse_owned)(v).map_err(Err::custom)
        }
    }

    deserializer.deserialize_str(StrParsedVisitor {
        parse_str,
        parse_owned,
    })
}

/// Streams an optional string-backed syntax value leniently.
#[doc(hidden)]
#[inline]
pub fn deserialize_str_parsed_opt<'de, D, T, E, FStr, FOwned>(
    deserializer: D,
    parse_str: FStr,
    try_parse_owned: FOwned,
) -> Result<LenientOpt<T>, D::Error>
where
    D: serde::Deserializer<'de>,
    FStr: FnOnce(&str) -> Result<T, E>,
    FOwned: FnOnce(String) -> Result<T, (E, String)>,
{
    struct StrParsedOptVisitor<FStr, FOwned> {
        parse_str: FStr,
        try_parse_owned: FOwned,
    }

    impl<'de, T, E, FStr, FOwned> Visitor<'de> for StrParsedOptVisitor<FStr, FOwned>
    where
        FStr: FnOnce(&str) -> Result<T, E>,
        FOwned: FnOnce(String) -> Result<T, (E, String)>,
    {
        type Value = LenientOpt<T>;

        fn expecting(&self, f: &mut fmt::Formatter<'_>) -> fmt::Result {
            f.write_str("an optional string")
        }

        #[inline]
        fn visit_unit<Err: de::Error>(self) -> Result<Self::Value, Err> {
            Ok(LenientOpt::Null)
        }

        #[inline]
        fn visit_none<Err: de::Error>(self) -> Result<Self::Value, Err> {
            Ok(LenientOpt::Null)
        }

        #[inline]
        fn visit_str<Err: de::Error>(self, v: &str) -> Result<Self::Value, Err> {
            Ok(match (self.parse_str)(v) {
                Ok(typed) => LenientOpt::Some(typed),
                Err(_) => LenientOpt::Degraded(Value::String(v.to_owned())),
            })
        }

        #[inline]
        fn visit_string<Err: de::Error>(self, v: String) -> Result<Self::Value, Err> {
            Ok(match (self.try_parse_owned)(v) {
                Ok(typed) => LenientOpt::Some(typed),
                Err((_, raw)) => LenientOpt::Degraded(Value::String(raw)),
            })
        }

        forward_non_matching_to_lenient_value!(
            visit_bool(v: bool),
            visit_i64(v: i64),
            visit_u64(v: u64),
            visit_f64(v: f64),
            visit_bytes(v: &[u8]),
            visit_byte_buf(v: Vec<u8>),
        );

        fn visit_seq<A: SeqAccess<'de>>(self, seq: A) -> Result<Self::Value, A::Error> {
            ValueVisitor::lenient_at_depth(current_stream_depth())
                .visit_seq(seq)
                .map(LenientOpt::Degraded)
        }

        fn visit_map<A: MapAccess<'de>>(self, map: A) -> Result<Self::Value, A::Error> {
            ValueVisitor::lenient_at_depth(current_stream_depth())
                .visit_map(map)
                .map(LenientOpt::Degraded)
        }
    }

    deserializer.deserialize_any(StrParsedOptVisitor {
        parse_str,
        try_parse_owned,
    })
}

/// Streams a string enum implementing `FromStr<Err = Infallible>` without
/// allocating an intermediate `String` for known variants.
#[doc(hidden)]
#[inline]
pub fn deserialize_infallible_str<'de, D, T>(deserializer: D) -> Result<T, D::Error>
where
    D: serde::Deserializer<'de>,
    T: std::str::FromStr<Err = core::convert::Infallible>,
{
    struct InfallibleStrVisitor<T>(std::marker::PhantomData<T>);

    impl<T: std::str::FromStr<Err = core::convert::Infallible>> Visitor<'_>
        for InfallibleStrVisitor<T>
    {
        type Value = T;

        fn expecting(&self, f: &mut fmt::Formatter<'_>) -> fmt::Result {
            f.write_str("a string")
        }

        #[inline]
        fn visit_str<E: de::Error>(self, v: &str) -> Result<T, E> {
            let Ok(parsed) = T::from_str(v);
            Ok(parsed)
        }
    }

    deserializer.deserialize_str(InfallibleStrVisitor(std::marker::PhantomData))
}

/// Streams an optional string enum implementing `FromStr<Err = Infallible>`.
#[doc(hidden)]
#[inline]
pub fn deserialize_infallible_str_opt<'de, D, T>(deserializer: D) -> Result<LenientOpt<T>, D::Error>
where
    D: serde::Deserializer<'de>,
    T: std::str::FromStr<Err = core::convert::Infallible>,
{
    struct InfallibleStrOptVisitor<T>(std::marker::PhantomData<T>);

    impl<'de, T: std::str::FromStr<Err = core::convert::Infallible>> Visitor<'de>
        for InfallibleStrOptVisitor<T>
    {
        type Value = LenientOpt<T>;

        fn expecting(&self, f: &mut fmt::Formatter<'_>) -> fmt::Result {
            f.write_str("an optional string")
        }

        #[inline]
        fn visit_unit<E: de::Error>(self) -> Result<Self::Value, E> {
            Ok(LenientOpt::Null)
        }

        #[inline]
        fn visit_none<E: de::Error>(self) -> Result<Self::Value, E> {
            Ok(LenientOpt::Null)
        }

        #[inline]
        fn visit_str<E: de::Error>(self, v: &str) -> Result<Self::Value, E> {
            let Ok(parsed) = T::from_str(v);
            Ok(LenientOpt::Some(parsed))
        }

        forward_non_matching_to_lenient_value!(
            visit_bool(v: bool),
            visit_i64(v: i64),
            visit_u64(v: u64),
            visit_f64(v: f64),
            visit_bytes(v: &[u8]),
            visit_byte_buf(v: Vec<u8>),
        );

        fn visit_seq<A: SeqAccess<'de>>(self, seq: A) -> Result<Self::Value, A::Error> {
            ValueVisitor::lenient_at_depth(current_stream_depth())
                .visit_seq(seq)
                .map(LenientOpt::Degraded)
        }

        fn visit_map<A: MapAccess<'de>>(self, map: A) -> Result<Self::Value, A::Error> {
            ValueVisitor::lenient_at_depth(current_stream_depth())
                .visit_map(map)
                .map(LenientOpt::Degraded)
        }
    }

    deserializer.deserialize_any(InfallibleStrOptVisitor(std::marker::PhantomData))
}

/// Trait implemented by generated lenient structs to decode directly from a
/// [`serde::de::MapAccess`] without building an intermediate [`Value::Object`].
#[doc(hidden)]
pub trait StreamLenientMap: FromValue {
    const HAS_EXTRA: bool;

    fn deserialize_stream_map_with_state<'de, A: MapAccess<'de>>(
        access: A,
        state: StreamMapState<'_>,
    ) -> Result<Result<Self, Value>, A::Error>;

    #[inline]
    fn deserialize_stream_map<'de, A: MapAccess<'de>>(
        access: A,
    ) -> Result<Result<Self, Value>, A::Error> {
        Self::deserialize_stream_map_with_state(access, StreamMapState::new(Self::HAS_EXTRA))
    }
}

/// Deserializes a [`StreamLenientMap`] struct in required position.
#[doc(hidden)]
#[inline]
pub fn deserialize_map_struct<'de, T, D>(deserializer: D) -> Result<T, D::Error>
where
    T: StreamLenientMap,
    D: serde::Deserializer<'de>,
{
    struct MapStructVisitor<T>(std::marker::PhantomData<T>);

    impl<'de, T: StreamLenientMap> Visitor<'de> for MapStructVisitor<T> {
        type Value = T;

        fn expecting(&self, f: &mut fmt::Formatter<'_>) -> fmt::Result {
            f.write_str("an object")
        }

        #[inline]
        fn visit_map<A: MapAccess<'de>>(self, access: A) -> Result<T, A::Error> {
            if current_stream_depth() >= STREAM_DIRECT_MAX_DEPTH {
                let val =
                    ValueVisitor::lenient_at_depth(current_stream_depth()).visit_map(access)?;
                return T::from_value(val).map_err(de::Error::custom);
            }
            match T::deserialize_stream_map_with_state(access, StreamMapState::new(T::HAS_EXTRA))? {
                Ok(typed) => Ok(typed),
                Err(_) => Err(de::Error::custom("type mismatch: expected object")),
            }
        }
    }

    deserializer.deserialize_map(MapStructVisitor(std::marker::PhantomData))
}

/// Deserializes a [`StreamLenientMap`] struct in optional position, recovering
/// the raw [`Value`] when a required field is missing or malformed.
#[doc(hidden)]
#[inline]
pub fn deserialize_map_struct_opt<'de, T, D>(deserializer: D) -> Result<LenientOpt<T>, D::Error>
where
    T: StreamLenientMap,
    D: serde::Deserializer<'de>,
{
    struct MapStructOptVisitor<T>(std::marker::PhantomData<T>);

    impl<'de, T: StreamLenientMap> Visitor<'de> for MapStructOptVisitor<T> {
        type Value = LenientOpt<T>;

        fn expecting(&self, f: &mut fmt::Formatter<'_>) -> fmt::Result {
            f.write_str("an optional object")
        }

        #[inline]
        fn visit_unit<E: de::Error>(self) -> Result<Self::Value, E> {
            Ok(LenientOpt::Null)
        }

        #[inline]
        fn visit_none<E: de::Error>(self) -> Result<Self::Value, E> {
            Ok(LenientOpt::Null)
        }

        #[inline]
        fn visit_map<A: MapAccess<'de>>(self, access: A) -> Result<Self::Value, A::Error> {
            if current_stream_depth() >= STREAM_DIRECT_MAX_DEPTH {
                let val =
                    ValueVisitor::lenient_at_depth(current_stream_depth()).visit_map(access)?;
                return Ok(match T::try_from_value(val) {
                    Ok(typed) => LenientOpt::Some(typed),
                    Err((_, raw)) => LenientOpt::Degraded(raw),
                });
            }
            Ok(
                match T::deserialize_stream_map_with_state(
                    access,
                    StreamMapState::new_recoverable(T::HAS_EXTRA),
                )? {
                    Ok(typed) => LenientOpt::Some(typed),
                    Err(degraded_val) => LenientOpt::Degraded(degraded_val),
                },
            )
        }

        forward_non_matching_to_lenient_value!(
            visit_bool(v: bool),
            visit_i64(v: i64),
            visit_u64(v: u64),
            visit_f64(v: f64),
            visit_str(v: &str),
            visit_string(v: String),
            visit_bytes(v: &[u8]),
            visit_byte_buf(v: Vec<u8>),
        );

        fn visit_seq<A: SeqAccess<'de>>(self, seq: A) -> Result<Self::Value, A::Error> {
            ValueVisitor::lenient_at_depth(current_stream_depth())
                .visit_seq(seq)
                .map(LenientOpt::Degraded)
        }
    }

    deserializer.deserialize_any(MapStructOptVisitor(std::marker::PhantomData))
}

/// Deserializes a [`StreamLenientMap`] union member after its leading `"$type"` key.
#[doc(hidden)]
#[inline]
pub fn deserialize_map_struct_after_type<'de, T, A>(access: A) -> Result<T, A::Error>
where
    T: StreamLenientMap,
    A: MapAccess<'de>,
{
    match T::deserialize_stream_map_with_state(
        access,
        StreamMapState::after_union_type(T::HAS_EXTRA),
    )? {
        Ok(typed) => Ok(typed),
        Err(_) => Err(de::Error::custom("type mismatch: expected object")),
    }
}

/// Deserializes an optional [`StreamLenientMap`] union member after its leading `"$type"` key.
#[doc(hidden)]
#[inline]
pub fn deserialize_map_struct_after_type_opt<'de, T, A>(
    type_tag: &str,
    access: A,
) -> Result<Result<T, Value>, A::Error>
where
    T: StreamLenientMap,
    A: MapAccess<'de>,
{
    T::deserialize_stream_map_with_state(
        access,
        StreamMapState::after_union_type_recoverable(T::HAS_EXTRA, type_tag),
    )
}

/// Trait implemented by generated lenient unions to dispatch directly on a
/// leading `"$type"` entry without building an intermediate [`Value::Object`].
#[doc(hidden)]
pub trait StreamLenientUnion: FromValue {
    fn decode_stream_variant<'de, A: MapAccess<'de>>(
        tag: Cow<'de, str>,
        access: A,
    ) -> Result<Self, A::Error>;

    fn decode_stream_variant_opt<'de, A: MapAccess<'de>>(
        tag: Cow<'de, str>,
        access: A,
    ) -> Result<LenientOpt<Self>, A::Error>;
}

fn read_union_type_tag_required<'de, A: MapAccess<'de>>(
    access: &mut A,
) -> Result<Cow<'de, str>, A::Error> {
    struct UnionTypeReqSeed;

    impl<'de> DeserializeSeed<'de> for UnionTypeReqSeed {
        type Value = Cow<'de, str>;

        #[inline]
        fn deserialize<D: serde::Deserializer<'de>>(
            self,
            deserializer: D,
        ) -> Result<Cow<'de, str>, D::Error> {
            struct V;

            impl<'de> Visitor<'de> for V {
                type Value = Cow<'de, str>;

                fn expecting(&self, f: &mut fmt::Formatter<'_>) -> fmt::Result {
                    f.write_str("a nonempty $type string")
                }

                #[inline]
                fn visit_borrowed_str<E: de::Error>(self, v: &'de str) -> Result<Cow<'de, str>, E> {
                    if v.is_empty() {
                        Err(E::custom(DecodeError::InvalidType))
                    } else {
                        Ok(Cow::Borrowed(v))
                    }
                }

                #[inline]
                fn visit_str<E: de::Error>(self, v: &str) -> Result<Cow<'de, str>, E> {
                    if v.is_empty() {
                        Err(E::custom(DecodeError::InvalidType))
                    } else {
                        Ok(Cow::Owned(v.to_owned()))
                    }
                }

                #[inline]
                fn visit_string<E: de::Error>(self, v: String) -> Result<Cow<'de, str>, E> {
                    if v.is_empty() {
                        Err(E::custom(DecodeError::InvalidType))
                    } else {
                        Ok(Cow::Owned(v))
                    }
                }
            }

            deserializer.deserialize_str(V)
        }
    }

    let _depth = enter_stream_depth::<A::Error>()?;
    access.next_value_seed(UnionTypeReqSeed)
}

fn read_union_type_tag_opt<'de, A: MapAccess<'de>>(
    access: &mut A,
) -> Result<Result<Cow<'de, str>, Value>, A::Error> {
    struct UnionTypeOptSeed(usize);

    impl<'de> DeserializeSeed<'de> for UnionTypeOptSeed {
        type Value = Result<Cow<'de, str>, Value>;

        #[inline]
        fn deserialize<D: serde::Deserializer<'de>>(
            self,
            deserializer: D,
        ) -> Result<Self::Value, D::Error> {
            deserializer.deserialize_any(self)
        }
    }

    impl<'de> Visitor<'de> for UnionTypeOptSeed {
        type Value = Result<Cow<'de, str>, Value>;

        fn expecting(&self, f: &mut fmt::Formatter<'_>) -> fmt::Result {
            f.write_str("a $type value")
        }

        #[inline]
        fn visit_borrowed_str<E: de::Error>(self, v: &'de str) -> Result<Self::Value, E> {
            if v.is_empty() {
                Ok(Err(Value::String(String::new())))
            } else {
                Ok(Ok(Cow::Borrowed(v)))
            }
        }

        #[inline]
        fn visit_str<E: de::Error>(self, v: &str) -> Result<Self::Value, E> {
            if v.is_empty() {
                Ok(Err(Value::String(String::new())))
            } else {
                Ok(Ok(Cow::Owned(v.to_owned())))
            }
        }

        #[inline]
        fn visit_string<E: de::Error>(self, v: String) -> Result<Self::Value, E> {
            if v.is_empty() {
                Ok(Err(Value::String(v)))
            } else {
                Ok(Ok(Cow::Owned(v)))
            }
        }

        fn visit_unit<E: de::Error>(self) -> Result<Self::Value, E> {
            Ok(Err(Value::Null))
        }

        fn visit_none<E: de::Error>(self) -> Result<Self::Value, E> {
            Ok(Err(Value::Null))
        }

        fn visit_bool<E: de::Error>(self, v: bool) -> Result<Self::Value, E> {
            Ok(Err(Value::Bool(v)))
        }

        fn visit_i64<E: de::Error>(self, v: i64) -> Result<Self::Value, E> {
            Ok(Err(Value::Integer(v)))
        }

        fn visit_u64<E: de::Error>(self, v: u64) -> Result<Self::Value, E> {
            ValueVisitor::lenient_at_depth(self.0).visit_u64(v).map(Err)
        }

        fn visit_f64<E: de::Error>(self, v: f64) -> Result<Self::Value, E> {
            ValueVisitor::lenient_at_depth(self.0).visit_f64(v).map(Err)
        }

        fn visit_bytes<E: de::Error>(self, v: &[u8]) -> Result<Self::Value, E> {
            Ok(Err(Value::Bytes(v.to_vec())))
        }

        fn visit_byte_buf<E: de::Error>(self, v: Vec<u8>) -> Result<Self::Value, E> {
            Ok(Err(Value::Bytes(v)))
        }

        fn visit_seq<S: SeqAccess<'de>>(self, seq: S) -> Result<Self::Value, S::Error> {
            ValueVisitor::lenient_at_depth(self.0)
                .visit_seq(seq)
                .map(Err)
        }

        fn visit_map<M: MapAccess<'de>>(self, map: M) -> Result<Self::Value, M::Error> {
            ValueVisitor::lenient_at_depth(self.0)
                .visit_map(map)
                .map(Err)
        }
    }

    let _depth = enter_stream_depth::<A::Error>()?;
    access.next_value_seed(UnionTypeOptSeed(current_stream_depth()))
}

/// Finishes reading an unknown or degraded union map whose leading `"$type"`
/// string was already read.
#[doc(hidden)]
pub fn finish_union_unknown_map<'de, A: MapAccess<'de>>(
    mut access: A,
    tag: String,
) -> Result<Value, A::Error> {
    let _depth = enter_stream_depth::<A::Error>()?;
    let child = ValueVisitor::lenient_at_depth(current_stream_depth());
    let mut map = MapBuilder::new();
    map.push_new("$type".to_owned(), Value::String(tag));
    crate::value::finish_remaining_map(&mut access, child, map)
}

/// Deserializes a [`StreamLenientUnion`] in required position.
#[doc(hidden)]
#[inline]
pub fn deserialize_union<'de, T, D>(deserializer: D) -> Result<T, D::Error>
where
    T: StreamLenientUnion,
    D: serde::Deserializer<'de>,
{
    struct UnionVisitor<T>(std::marker::PhantomData<T>);

    impl<'de, T: StreamLenientUnion> Visitor<'de> for UnionVisitor<T> {
        type Value = T;

        fn expecting(&self, f: &mut fmt::Formatter<'_>) -> fmt::Result {
            f.write_str("a $type-tagged object")
        }

        #[inline]
        fn visit_map<A: MapAccess<'de>>(self, mut access: A) -> Result<T, A::Error> {
            if current_stream_depth() >= STREAM_DIRECT_MAX_DEPTH {
                let val =
                    ValueVisitor::lenient_at_depth(current_stream_depth()).visit_map(access)?;
                return T::from_value(val).map_err(de::Error::custom);
            }
            let Some(first_key) = de_map_key(&mut access)? else {
                return Err(de::Error::custom(DecodeError::MissingType));
            };
            if first_key == "$type" {
                let tag = read_union_type_tag_required(&mut access)?;
                return T::decode_stream_variant(tag, ReplayMapAccess::new(Vec::new(), access));
            }
            let parent = ValueVisitor::lenient_at_depth(current_stream_depth());
            if first_key == "$link" || first_key == "$bytes" {
                let val = parent.visit_map_after_first_key(first_key, access)?;
                return T::from_value(val).map_err(de::Error::custom);
            }
            let child = parent.descend()?;
            let entries = match union_replay::read_until_type(first_key, &mut access, child)? {
                BeforeType::AtType(entries) => entries,
                BeforeType::NoType(val) => return T::from_value(val).map_err(de::Error::custom),
            };
            match read_union_type_tag_opt(&mut access)? {
                Ok(tag) => T::decode_stream_variant(tag, ReplayMapAccess::new(entries, access)),
                Err(bad_type) => {
                    let val = union_replay::finish_tree(entries, bad_type, &mut access, child)?;
                    T::from_value(val).map_err(de::Error::custom)
                }
            }
        }
    }

    deserializer.deserialize_map(UnionVisitor(std::marker::PhantomData))
}

/// Deserializes a [`StreamLenientUnion`] in optional position.
#[doc(hidden)]
#[inline]
pub fn deserialize_union_opt<'de, T, D>(deserializer: D) -> Result<LenientOpt<T>, D::Error>
where
    T: StreamLenientUnion,
    D: serde::Deserializer<'de>,
{
    struct UnionOptVisitor<T>(std::marker::PhantomData<T>);

    impl<'de, T: StreamLenientUnion> Visitor<'de> for UnionOptVisitor<T> {
        type Value = LenientOpt<T>;

        fn expecting(&self, f: &mut fmt::Formatter<'_>) -> fmt::Result {
            f.write_str("an optional $type-tagged object")
        }

        #[inline]
        fn visit_unit<E: de::Error>(self) -> Result<Self::Value, E> {
            Ok(LenientOpt::Null)
        }

        #[inline]
        fn visit_none<E: de::Error>(self) -> Result<Self::Value, E> {
            Ok(LenientOpt::Null)
        }

        #[inline]
        fn visit_map<A: MapAccess<'de>>(self, mut access: A) -> Result<Self::Value, A::Error> {
            if current_stream_depth() >= STREAM_DIRECT_MAX_DEPTH {
                let val =
                    ValueVisitor::lenient_at_depth(current_stream_depth()).visit_map(access)?;
                return Ok(match T::try_from_value(val) {
                    Ok(typed) => LenientOpt::Some(typed),
                    Err((_, raw)) => LenientOpt::Degraded(raw),
                });
            }
            let Some(first_key) = de_map_key(&mut access)? else {
                return Ok(LenientOpt::Degraded(Value::Object(Map::new())));
            };
            if first_key == "$type" {
                return match read_union_type_tag_opt(&mut access)? {
                    Ok(tag) => {
                        T::decode_stream_variant_opt(tag, ReplayMapAccess::new(Vec::new(), access))
                    }
                    Err(bad_type_val) => {
                        let _depth = enter_stream_depth::<A::Error>()?;
                        let child = ValueVisitor::lenient_at_depth(current_stream_depth());
                        let mut map = MapBuilder::new();
                        map.push_new("$type".to_owned(), bad_type_val);
                        crate::value::finish_remaining_map(&mut access, child, map)
                            .map(LenientOpt::Degraded)
                    }
                };
            }
            let degrade = |val: Value| match T::try_from_value(val) {
                Ok(typed) => LenientOpt::Some(typed),
                Err((_, raw)) => LenientOpt::Degraded(raw),
            };
            let parent = ValueVisitor::lenient_at_depth(current_stream_depth());
            if first_key == "$link" || first_key == "$bytes" {
                return Ok(degrade(
                    parent.visit_map_after_first_key(first_key, access)?,
                ));
            }
            let child = parent.descend()?;
            let entries = match union_replay::read_until_type(first_key, &mut access, child)? {
                BeforeType::AtType(entries) => entries,
                BeforeType::NoType(val) => return Ok(degrade(val)),
            };
            match read_union_type_tag_opt(&mut access)? {
                Ok(tag) => T::decode_stream_variant_opt(tag, ReplayMapAccess::new(entries, access)),
                Err(bad_type) => {
                    let val = union_replay::finish_tree(entries, bad_type, &mut access, child)?;
                    Ok(degrade(val))
                }
            }
        }

        forward_non_matching_to_lenient_value!(
            visit_bool(v: bool),
            visit_i64(v: i64),
            visit_u64(v: u64),
            visit_f64(v: f64),
            visit_str(v: &str),
            visit_string(v: String),
            visit_bytes(v: &[u8]),
            visit_byte_buf(v: Vec<u8>),
        );

        fn visit_seq<A: SeqAccess<'de>>(self, seq: A) -> Result<Self::Value, A::Error> {
            ValueVisitor::lenient_at_depth(current_stream_depth())
                .visit_seq(seq)
                .map(LenientOpt::Degraded)
        }
    }

    deserializer.deserialize_any(UnionOptVisitor(std::marker::PhantomData))
}

struct BorrowedMapKeySeed;

impl<'de> DeserializeSeed<'de> for BorrowedMapKeySeed {
    type Value = Cow<'de, str>;

    #[inline]
    fn deserialize<D: serde::Deserializer<'de>>(
        self,
        deserializer: D,
    ) -> Result<Cow<'de, str>, D::Error> {
        struct KeyVisitor;

        impl<'de> Visitor<'de> for KeyVisitor {
            type Value = Cow<'de, str>;

            fn expecting(&self, f: &mut fmt::Formatter<'_>) -> fmt::Result {
                f.write_str("a map key")
            }

            #[inline]
            fn visit_borrowed_str<E: de::Error>(self, v: &'de str) -> Result<Cow<'de, str>, E> {
                Ok(Cow::Borrowed(v))
            }

            #[inline]
            fn visit_str<E: de::Error>(self, v: &str) -> Result<Cow<'de, str>, E> {
                Ok(Cow::Owned(v.to_owned()))
            }

            #[inline]
            fn visit_string<E: de::Error>(self, v: String) -> Result<Cow<'de, str>, E> {
                Ok(Cow::Owned(v))
            }
        }

        deserializer.deserialize_str(KeyVisitor)
    }
}

/// Reads the next map key without heap allocation when borrowed from JSON slice.
#[doc(hidden)]
#[inline]
pub fn de_map_key<'de, A: MapAccess<'de>>(
    access: &mut A,
) -> Result<Option<Cow<'de, str>>, A::Error> {
    access.next_key_seed(BorrowedMapKeySeed)
}

/// Reads a required field value during streaming struct deserialization.
#[doc(hidden)]
#[inline]
pub fn de_required<'de, A: MapAccess<'de>, T: FromValue>(access: &mut A) -> Result<T, A::Error> {
    access.next_value_seed(DeserializeLenientSeed::<T>(std::marker::PhantomData))
}

/// Reads a required field value, recovering into `state` when decoding an optional enclosing struct.
#[doc(hidden)]
#[inline]
pub fn de_required_field<'de, A: MapAccess<'de>, T: FromValue>(
    access: &mut A,
    name: &'static str,
    state: &mut StreamMapState<'_>,
) -> Result<Option<T>, A::Error> {
    if state.is_recovering() {
        de_required_recoverable(access, name, state)
    } else {
        access
            .next_value_seed(DeserializeLenientSeed::<T>(std::marker::PhantomData))
            .map(Some)
    }
}

#[inline]
fn de_required_recoverable<'de, A: MapAccess<'de>, T: FromValue>(
    access: &mut A,
    name: &'static str,
    state: &mut StreamMapState<'_>,
) -> Result<Option<T>, A::Error> {
    match access.next_value_seed(DeserializeLenientOptSeed::<T>(std::marker::PhantomData))? {
        LenientOpt::Some(typed) => Ok(Some(typed)),
        LenientOpt::Null => {
            state.record_failed_required(name, Value::Null);
            Ok(None)
        }
        LenientOpt::Degraded(raw) => {
            state.record_failed_required(name, raw);
            Ok(None)
        }
    }
}

/// Reads a required-nullable field value (`null` -> `None`, invalid -> error).
#[doc(hidden)]
#[inline]
pub fn de_required_nullable<'de, A: MapAccess<'de>, T: FromValue>(
    access: &mut A,
) -> Result<Option<T>, A::Error> {
    match access.next_value_seed(DeserializeLenientOptSeed::<T>(std::marker::PhantomData))? {
        LenientOpt::Null => Ok(None),
        LenientOpt::Some(typed) => Ok(Some(typed)),
        LenientOpt::Degraded(_) => Err(de::Error::custom("invalid nullable field value")),
    }
}

/// Reads a required-nullable field value, recovering into `state` when decoding an optional enclosing struct.
#[doc(hidden)]
#[inline]
#[allow(clippy::option_option)]
pub fn de_required_nullable_field<'de, A: MapAccess<'de>, T: FromValue>(
    access: &mut A,
    name: &'static str,
    state: &mut StreamMapState<'_>,
) -> Result<Option<Option<T>>, A::Error> {
    if state.is_recovering() {
        de_required_nullable_recoverable(access, name, state)
    } else {
        de_required_nullable(access).map(Some)
    }
}

#[inline]
#[allow(clippy::option_option)]
fn de_required_nullable_recoverable<'de, A: MapAccess<'de>, T: FromValue>(
    access: &mut A,
    name: &'static str,
    state: &mut StreamMapState<'_>,
) -> Result<Option<Option<T>>, A::Error> {
    match access.next_value_seed(DeserializeLenientOptSeed::<T>(std::marker::PhantomData))? {
        LenientOpt::Null => Ok(Some(None)),
        LenientOpt::Some(typed) => Ok(Some(Some(typed))),
        LenientOpt::Degraded(raw) => {
            state.record_failed_required(name, raw);
            Ok(None)
        }
    }
}

/// Reads an optional field value leniently (`null` -> `None`, invalid -> degraded).
#[doc(hidden)]
#[inline]
pub fn de_optional<'de, A: MapAccess<'de>, T: FromValue>(
    access: &mut A,
    name: &str,
    state: &mut StreamMapState<'_>,
) -> Result<Option<T>, A::Error> {
    match access.next_value_seed(DeserializeLenientOptSeed::<T>(std::marker::PhantomData))? {
        LenientOpt::Null => Ok(None),
        LenientOpt::Some(typed) => Ok(Some(typed)),
        LenientOpt::Degraded(raw) => {
            state.record_degraded(name, raw);
            Ok(None)
        }
    }
}

/// Reads an indexed optional field value leniently, recording explicit `null` bitmask when recovering.
#[doc(hidden)]
#[inline]
pub fn de_optional_indexed<'de, A: MapAccess<'de>, T: FromValue>(
    access: &mut A,
    name: &str,
    idx: u8,
    state: &mut StreamMapState<'_>,
) -> Result<Option<T>, A::Error> {
    match access.next_value_seed(DeserializeLenientOptSeed::<T>(std::marker::PhantomData))? {
        LenientOpt::Null => {
            state.record_explicit_null(idx);
            Ok(None)
        }
        LenientOpt::Some(typed) => Ok(Some(typed)),
        LenientOpt::Degraded(raw) => {
            state.record_degraded(name, raw);
            Ok(None)
        }
    }
}

/// Reads a tri-state optional-nullable field value leniently.
#[doc(hidden)]
#[inline]
pub fn de_optional_nullable<'de, A: MapAccess<'de>, T: FromValue>(
    access: &mut A,
    name: &str,
    state: &mut StreamMapState<'_>,
) -> Result<Option<Nullable<T>>, A::Error> {
    match access.next_value_seed(DeserializeLenientOptSeed::<T>(std::marker::PhantomData))? {
        LenientOpt::Null => Ok(Some(Nullable::Null)),
        LenientOpt::Some(typed) => Ok(Some(Nullable::Value(typed))),
        LenientOpt::Degraded(raw) => {
            state.record_degraded(name, raw);
            Ok(None)
        }
    }
}

/// Restores a decoded field into `map` when recovering a degraded enclosing struct.
#[doc(hidden)]
#[cold]
pub fn recover_field<T: ToValue>(map: &mut Map, name: &str, val: Option<&T>) {
    if let Some(v) = val
        && let Ok(raw) = v.to_value()
    {
        map.insert(name.to_owned(), raw);
    }
}

/// Restores a decoded required-nullable field into `map` when recovering a degraded enclosing struct.
#[doc(hidden)]
#[cold]
pub fn recover_req_nullable<T: ToValue>(map: &mut Map, name: &str, val: Option<&Option<T>>) {
    match val {
        Some(Some(v)) => {
            if let Ok(raw) = v.to_value() {
                map.insert(name.to_owned(), raw);
            }
        }
        Some(None) => {
            map.insert(name.to_owned(), Value::Null);
        }
        None => {}
    }
}

const FLAG_KEEP_EXTRA: u8 = 1 << 0;
const FLAG_SEEN_TYPE: u8 = 1 << 1;
const FLAG_RECOVER: u8 = 1 << 2;

#[derive(Debug, Default)]
struct StreamMapColdState {
    has_failed_required: bool,
    wrapper_lookalike: Option<Value>,
    raw_type: Option<Value>,
    extra: Option<BTreeMap<String, Value>>,
    degraded: Option<BTreeMap<String, Value>>,
    failed_required: Option<BTreeMap<String, Value>>,
    discarded_unknown: Option<BTreeSet<String>>,
}

/// Per-object bookkeeping during [`StreamLenientMap::deserialize_stream_map`].
/// Fits in 40 bytes on the stack with a single null-pointer drop check and zero
/// heap allocations on normal objects with no unknown/degraded fields.
#[doc(hidden)]
#[derive(Debug)]
pub struct StreamMapState<'a> {
    flags: u8,
    total_keys: u32,
    null_mask: u64,
    union_type_tag: Option<&'a str>,
    cold: Option<Box<StreamMapColdState>>,
}

impl<'a> StreamMapState<'a> {
    #[inline]
    pub const fn new(keep_extra: bool) -> Self {
        Self {
            flags: if keep_extra { FLAG_KEEP_EXTRA } else { 0 },
            total_keys: 0,
            null_mask: 0,
            union_type_tag: None,
            cold: None,
        }
    }

    #[inline]
    pub const fn new_recoverable(keep_extra: bool) -> Self {
        Self {
            flags: FLAG_RECOVER | if keep_extra { FLAG_KEEP_EXTRA } else { 0 },
            total_keys: 0,
            null_mask: 0,
            union_type_tag: None,
            cold: None,
        }
    }

    #[inline]
    pub const fn after_union_type(keep_extra: bool) -> Self {
        Self {
            flags: FLAG_SEEN_TYPE | if keep_extra { FLAG_KEEP_EXTRA } else { 0 },
            total_keys: 1,
            null_mask: 0,
            union_type_tag: None,
            cold: None,
        }
    }

    #[inline]
    pub const fn after_union_type_recoverable(keep_extra: bool, type_tag: &'a str) -> Self {
        Self {
            flags: FLAG_SEEN_TYPE | FLAG_RECOVER | if keep_extra { FLAG_KEEP_EXTRA } else { 0 },
            total_keys: 1,
            null_mask: 0,
            union_type_tag: Some(type_tag),
            cold: None,
        }
    }

    #[inline]
    pub const fn is_recovering(&self) -> bool {
        (self.flags & FLAG_RECOVER) != 0
    }

    #[inline]
    pub fn has_failed_required(&self) -> bool {
        self.cold.as_ref().is_some_and(|c| c.has_failed_required)
    }

    #[cold]
    fn cold_mut(&mut self) -> &mut StreamMapColdState {
        self.cold.get_or_insert_with(Box::default)
    }

    #[inline]
    pub fn note_key(&mut self) {
        self.total_keys = self.total_keys.saturating_add(1);
        if self.total_keys > 1
            && let Some(cold) = self.cold.as_mut()
        {
            cold.wrapper_lookalike = None;
        }
    }

    #[allow(clippy::too_many_lines)]
    pub fn read_type_tag<'de, A: MapAccess<'de>>(
        &mut self,
        access: &mut A,
        preserve_matching: Option<&str>,
    ) -> Result<(), A::Error> {
        enum TypeVal<'d> {
            Borrowed(&'d str),
            Owned(String),
            Other(Value),
        }

        struct TypeValSeed(usize);

        impl<'d> DeserializeSeed<'d> for TypeValSeed {
            type Value = TypeVal<'d>;

            #[inline]
            fn deserialize<D: serde::Deserializer<'d>>(
                self,
                deserializer: D,
            ) -> Result<TypeVal<'d>, D::Error> {
                deserializer.deserialize_any(self)
            }
        }

        impl<'d> Visitor<'d> for TypeValSeed {
            type Value = TypeVal<'d>;

            fn expecting(&self, f: &mut fmt::Formatter<'_>) -> fmt::Result {
                f.write_str("a $type value")
            }

            #[inline]
            fn visit_borrowed_str<E: de::Error>(self, v: &'d str) -> Result<TypeVal<'d>, E> {
                Ok(TypeVal::Borrowed(v))
            }

            #[inline]
            fn visit_str<E: de::Error>(self, v: &str) -> Result<TypeVal<'d>, E> {
                Ok(TypeVal::Owned(v.to_owned()))
            }

            #[inline]
            fn visit_string<E: de::Error>(self, v: String) -> Result<TypeVal<'d>, E> {
                Ok(TypeVal::Owned(v))
            }

            fn visit_unit<E: de::Error>(self) -> Result<TypeVal<'d>, E> {
                Ok(TypeVal::Other(Value::Null))
            }

            fn visit_none<E: de::Error>(self) -> Result<TypeVal<'d>, E> {
                Ok(TypeVal::Other(Value::Null))
            }

            fn visit_bool<E: de::Error>(self, v: bool) -> Result<TypeVal<'d>, E> {
                Ok(TypeVal::Other(Value::Bool(v)))
            }

            fn visit_i64<E: de::Error>(self, v: i64) -> Result<TypeVal<'d>, E> {
                Ok(TypeVal::Other(Value::Integer(v)))
            }

            fn visit_u64<E: de::Error>(self, v: u64) -> Result<TypeVal<'d>, E> {
                ValueVisitor::lenient_at_depth(self.0)
                    .visit_u64(v)
                    .map(TypeVal::Other)
            }

            fn visit_f64<E: de::Error>(self, v: f64) -> Result<TypeVal<'d>, E> {
                ValueVisitor::lenient_at_depth(self.0)
                    .visit_f64(v)
                    .map(TypeVal::Other)
            }

            fn visit_bytes<E: de::Error>(self, v: &[u8]) -> Result<TypeVal<'d>, E> {
                Ok(TypeVal::Other(Value::Bytes(v.to_vec())))
            }

            fn visit_byte_buf<E: de::Error>(self, v: Vec<u8>) -> Result<TypeVal<'d>, E> {
                Ok(TypeVal::Other(Value::Bytes(v)))
            }

            fn visit_seq<S: SeqAccess<'d>>(self, seq: S) -> Result<TypeVal<'d>, S::Error> {
                ValueVisitor::lenient_at_depth(self.0)
                    .visit_seq(seq)
                    .map(TypeVal::Other)
            }

            fn visit_map<M: MapAccess<'d>>(self, map: M) -> Result<TypeVal<'d>, M::Error> {
                ValueVisitor::lenient_at_depth(self.0)
                    .visit_map(map)
                    .map(TypeVal::Other)
            }
        }

        if (self.flags & FLAG_SEEN_TYPE) != 0 {
            return Err(de::Error::custom("duplicate JSON object key"));
        }
        self.flags |= FLAG_SEEN_TYPE;
        let tv = access.next_value_seed(TypeValSeed(current_stream_depth()))?;
        let keep_extra = (self.flags & FLAG_KEEP_EXTRA) != 0;
        let recover = (self.flags & FLAG_RECOVER) != 0;
        match tv {
            TypeVal::Borrowed(s) => {
                if keep_extra && preserve_matching == Some(s) {
                    self.cold_mut()
                        .extra
                        .get_or_insert_with(BTreeMap::new)
                        .insert("$type".to_owned(), Value::String(s.to_owned()));
                } else if recover {
                    self.cold_mut().raw_type = Some(Value::String(s.to_owned()));
                }
            }
            TypeVal::Owned(s) => {
                if keep_extra && preserve_matching == Some(s.as_str()) {
                    self.cold_mut()
                        .extra
                        .get_or_insert_with(BTreeMap::new)
                        .insert("$type".to_owned(), Value::String(s));
                } else if recover {
                    self.cold_mut().raw_type = Some(Value::String(s));
                }
            }
            TypeVal::Other(val) => {
                if recover {
                    self.cold_mut().raw_type = Some(val);
                }
            }
        }
        Ok(())
    }

    #[cold]
    pub fn read_unknown<'de, A: MapAccess<'de>>(
        &mut self,
        access: &mut A,
        key: Cow<'de, str>,
    ) -> Result<(), A::Error> {
        let val = access.next_value_seed(ValueVisitor::lenient_at_depth(current_stream_depth()))?;
        let keep_or_recover = (self.flags & (FLAG_KEEP_EXTRA | FLAG_RECOVER)) != 0;
        let is_first_key = self.total_keys == 1;
        let cold = self.cold_mut();
        if is_first_key {
            if key == "$link" {
                if let Value::String(ref s) = val
                    && let Ok(cid) = Cid::parse(s)
                {
                    cold.wrapper_lookalike = Some(Value::Link(cid));
                }
            } else if key == "$bytes"
                && let Value::String(ref s) = val
                && let Ok(bytes) = decode_base64(s)
            {
                cold.wrapper_lookalike = Some(Value::Bytes(bytes));
            }
        }
        let owned_key = key.into_owned();
        if keep_or_recover {
            let map = cold.extra.get_or_insert_with(BTreeMap::new);
            let std::collections::btree_map::Entry::Vacant(entry) = map.entry(owned_key) else {
                return Err(de::Error::custom("duplicate JSON object key"));
            };
            entry.insert(val);
        } else {
            let set = cold.discarded_unknown.get_or_insert_with(BTreeSet::new);
            if !set.insert(owned_key) {
                return Err(de::Error::custom("duplicate JSON object key"));
            }
        }
        Ok(())
    }

    #[inline]
    pub fn record_explicit_null(&mut self, idx: u8) {
        if (self.flags & FLAG_RECOVER) != 0 {
            self.null_mask |= 1_u64 << idx;
        }
    }

    #[cold]
    pub fn record_degraded(&mut self, name: &str, raw: Value) {
        if (self.flags & (FLAG_KEEP_EXTRA | FLAG_RECOVER)) != 0 {
            self.cold_mut()
                .degraded
                .get_or_insert_with(BTreeMap::new)
                .insert(name.to_owned(), raw);
        }
    }

    #[cold]
    pub fn record_failed_required(&mut self, name: &str, raw: Value) {
        let cold = self.cold_mut();
        cold.has_failed_required = true;
        cold.failed_required
            .get_or_insert_with(BTreeMap::new)
            .insert(name.to_owned(), raw);
    }

    #[inline]
    pub fn take_single_wrapper(&mut self) -> Option<Value> {
        if self.total_keys == 1 {
            self.cold.as_mut()?.wrapper_lookalike.take()
        } else {
            None
        }
    }

    #[inline]
    pub fn finish_extra(self) -> Option<BTreeMap<String, Value>> {
        if (self.flags & FLAG_KEEP_EXTRA) == 0 {
            return None;
        }
        let cold = self.cold?;
        match (cold.extra, cold.degraded) {
            (None, None) => None,
            (Some(extra), None) => (!extra.is_empty()).then_some(extra),
            (None, Some(deg)) => (!deg.is_empty()).then_some(deg),
            (Some(mut extra), Some(mut deg)) => {
                extra.append(&mut deg);
                (!extra.is_empty()).then_some(extra)
            }
        }
    }

    #[cold]
    pub fn into_degraded_map(self, declared_fields: &[&str]) -> Map {
        let mut map = BTreeMap::new();
        if let Some(tag) = self.union_type_tag {
            map.insert("$type".to_owned(), Value::String(tag.to_owned()));
        }
        if let Some(cold) = self.cold {
            if let Some(raw_type) = cold.raw_type {
                map.insert("$type".to_owned(), raw_type);
            }
            if let Some(mut extra) = cold.extra {
                map.append(&mut extra);
            }
            if let Some(mut deg) = cold.degraded {
                map.append(&mut deg);
            }
            if let Some(mut failed) = cold.failed_required {
                map.append(&mut failed);
            }
        }
        if self.null_mask != 0 {
            for (idx, &name) in declared_fields.iter().enumerate() {
                if (self.null_mask & (1_u64 << idx)) != 0 {
                    map.insert(name.to_owned(), Value::Null);
                }
            }
        }
        Map::from(map)
    }
}

/// Streaming for unions whose `"$type"` is not the first key.
///
/// Canonical DAG-CBOR key order (shorter keys first) and many JSON writers put
/// keys such as `"cid"`, `"uri"` or `"alt"` before `"$type"`. Rather than
/// reading the whole member into a [`Value`] tree and decoding that, the union
/// visitors capture only the entries before `"$type"`, exactly as the
/// deserializer presented them ([`Content`]), and then replay them ahead of
/// the rest of the live map ([`ReplayMapAccess`]) into the variant's streaming
/// decoder.
///
/// Parity with the tree path: capture runs the same checks the
/// [`ValueVisitor`] that used to read these entries ran (depth limit, integers
/// outside `i64`, duplicate keys at every level), so it fails exactly where the
/// tree path failed. A map with no `"$type"`, a leading `"$link"`/`"$bytes"`
/// key, or a `"$type"` that is not a nonempty string still goes through the
/// tree path.
mod union_replay {
    use crate::map::MapBuilder;
    use std::borrow::Cow;
    use std::fmt;
    use std::marker::PhantomData;

    use serde::de::value::{BorrowedStrDeserializer, StringDeserializer};
    use serde::de::{
        self, DeserializeSeed, Deserializer, MapAccess, SeqAccess, Unexpected, Visitor,
    };

    use crate::value::{CowStrSeed, Value, ValueVisitor};

    /// One value exactly as a self-describing deserializer presented it.
    pub(super) enum Content<'de> {
        Bool(bool),
        I64(i64),
        U64(u64),
        F64(f64),
        Str(Cow<'de, str>),
        Bytes(Vec<u8>),
        Unit,
        None,
        Some(Box<Content<'de>>),
        Seq(Vec<Content<'de>>),
        Map(Vec<(Cow<'de, str>, Content<'de>)>),
    }

    pub(super) type Entries<'de> = Vec<(Cow<'de, str>, Content<'de>)>;

    fn duplicate<E: de::Error>() -> E {
        E::custom("duplicate JSON object key")
    }

    /// Captures a value, checking what a [`ValueVisitor`] at the same depth
    /// would check.
    #[derive(Clone, Copy)]
    pub(super) struct CaptureSeed(pub(super) ValueVisitor);

    impl<'de> DeserializeSeed<'de> for CaptureSeed {
        type Value = Content<'de>;

        #[inline]
        fn deserialize<D: Deserializer<'de>>(self, d: D) -> Result<Content<'de>, D::Error> {
            d.deserialize_any(self)
        }
    }

    impl<'de> Visitor<'de> for CaptureSeed {
        type Value = Content<'de>;

        fn expecting(&self, f: &mut fmt::Formatter<'_>) -> fmt::Result {
            f.write_str("an AT Protocol data-model value")
        }

        fn visit_bool<E: de::Error>(self, v: bool) -> Result<Content<'de>, E> {
            Ok(Content::Bool(v))
        }

        fn visit_i64<E: de::Error>(self, v: i64) -> Result<Content<'de>, E> {
            Ok(Content::I64(v))
        }

        fn visit_u64<E: de::Error>(self, v: u64) -> Result<Content<'de>, E> {
            self.0.visit_u64::<E>(v)?;
            Ok(Content::U64(v))
        }

        fn visit_f64<E: de::Error>(self, v: f64) -> Result<Content<'de>, E> {
            self.0.visit_f64::<E>(v)?;
            Ok(Content::F64(v))
        }

        fn visit_borrowed_str<E: de::Error>(self, v: &'de str) -> Result<Content<'de>, E> {
            Ok(Content::Str(Cow::Borrowed(v)))
        }

        fn visit_str<E: de::Error>(self, v: &str) -> Result<Content<'de>, E> {
            Ok(Content::Str(Cow::Owned(v.to_owned())))
        }

        fn visit_string<E: de::Error>(self, v: String) -> Result<Content<'de>, E> {
            Ok(Content::Str(Cow::Owned(v)))
        }

        fn visit_bytes<E: de::Error>(self, v: &[u8]) -> Result<Content<'de>, E> {
            Ok(Content::Bytes(v.to_vec()))
        }

        fn visit_byte_buf<E: de::Error>(self, v: Vec<u8>) -> Result<Content<'de>, E> {
            Ok(Content::Bytes(v))
        }

        fn visit_unit<E: de::Error>(self) -> Result<Content<'de>, E> {
            Ok(Content::Unit)
        }

        fn visit_none<E: de::Error>(self) -> Result<Content<'de>, E> {
            Ok(Content::None)
        }

        fn visit_some<D: Deserializer<'de>>(self, d: D) -> Result<Content<'de>, D::Error> {
            Ok(Content::Some(Box::new(self.deserialize(d)?)))
        }

        fn visit_seq<A: SeqAccess<'de>>(self, mut seq: A) -> Result<Content<'de>, A::Error> {
            let child = Self(self.0.descend()?);
            let mut items = Vec::with_capacity(seq.size_hint().unwrap_or(0).min(64));
            while let Some(item) = seq.next_element_seed(child)? {
                items.push(item);
            }
            Ok(Content::Seq(items))
        }

        fn visit_map<A: MapAccess<'de>>(self, mut access: A) -> Result<Content<'de>, A::Error> {
            let child = Self(self.0.descend()?);
            let mut entries: Entries<'de> = Vec::new();
            while let Some(key) = access.next_key_seed(CowStrSeed)? {
                let val = access.next_value_seed(child)?;
                push_unique(&mut entries, key, val)?;
            }
            ensure_unique(&entries)?;
            Ok(Content::Map(entries))
        }
    }

    /// Appends an entry, refusing a key already present (the tree path's
    /// `BTreeMap` insert refused it too).
    pub(super) fn push_unique<'de, E: de::Error>(
        entries: &mut Entries<'de>,
        key: Cow<'de, str>,
        val: Content<'de>,
    ) -> Result<(), E> {
        if entries.len() < LINEAR_DUP_SCAN && entries.iter().any(|(k, _)| *k == key) {
            return Err(duplicate());
        }
        entries.push((key, val));
        Ok(())
    }

    /// Past this many entries [`push_unique`] stops scanning, and
    /// [`ensure_unique`] checks the whole map once instead.
    const LINEAR_DUP_SCAN: usize = 32;

    /// Refuses duplicate keys [`push_unique`] did not scan for.
    pub(super) fn ensure_unique<E: de::Error>(entries: &Entries<'_>) -> Result<(), E> {
        if entries.len() <= LINEAR_DUP_SCAN {
            return Ok(());
        }
        let mut keys: Vec<&str> = entries.iter().map(|(k, _)| &**k).collect();
        keys.sort_unstable();
        if keys.windows(2).any(|w| w[0] == w[1]) {
            return Err(duplicate());
        }
        Ok(())
    }

    /// Rebuilds the tree-path [`Value`] of captured entries.
    pub(super) fn entries_to_map<E: de::Error>(
        entries: Entries<'_>,
        child: ValueVisitor,
    ) -> Result<MapBuilder, E> {
        let mut map = MapBuilder::new();
        for (key, val) in entries {
            let val = child.deserialize(ContentDeserializer::<E>::new(val))?;
            if map.try_push(key.into_owned(), val).is_err() {
                return Err(duplicate());
            }
        }
        Ok(map)
    }

    fn unexpected<'a>(content: &'a Content<'_>) -> Unexpected<'a> {
        match content {
            Content::Bool(v) => Unexpected::Bool(*v),
            Content::I64(v) => Unexpected::Signed(*v),
            Content::U64(v) => Unexpected::Unsigned(*v),
            Content::F64(v) => Unexpected::Float(*v),
            Content::Str(v) => Unexpected::Str(v),
            Content::Bytes(v) => Unexpected::Bytes(v),
            Content::Unit | Content::None => Unexpected::Unit,
            Content::Some(_) => Unexpected::Option,
            Content::Seq(_) => Unexpected::Seq,
            Content::Map(_) => Unexpected::Map,
        }
    }

    /// Replays a [`Content`] the way `serde_json` presents the value it was
    /// captured from: `deserialize_any` makes the same visitor call, and
    /// typed hints accept and refuse what `serde_json` accepts and refuses.
    pub(super) struct ContentDeserializer<'de, E> {
        content: Content<'de>,
        error: PhantomData<E>,
    }

    impl<'de, E> ContentDeserializer<'de, E> {
        pub(super) fn new(content: Content<'de>) -> Self {
            Self {
                content,
                error: PhantomData,
            }
        }

        fn invalid<V: Visitor<'de>>(self, visitor: &V) -> E
        where
            E: de::Error,
        {
            E::invalid_type(unexpected(&self.content), visitor)
        }
    }

    impl<'de, E: de::Error> Deserializer<'de> for ContentDeserializer<'de, E> {
        type Error = E;

        fn deserialize_any<V: Visitor<'de>>(self, visitor: V) -> Result<V::Value, E> {
            match self.content {
                Content::Bool(v) => visitor.visit_bool(v),
                Content::I64(v) => visitor.visit_i64(v),
                Content::U64(v) => visitor.visit_u64(v),
                Content::F64(v) => visitor.visit_f64(v),
                Content::Str(Cow::Borrowed(v)) => visitor.visit_borrowed_str(v),
                Content::Str(Cow::Owned(v)) => visitor.visit_string(v),
                Content::Bytes(v) => visitor.visit_byte_buf(v),
                Content::Unit => visitor.visit_unit(),
                Content::None => visitor.visit_none(),
                Content::Some(v) => visitor.visit_some(ContentDeserializer::new(*v)),
                Content::Seq(items) => visitor.visit_seq(SeqReplay::<E>::new(items)),
                Content::Map(entries) => visitor.visit_map(MapReplay::<E>::new(entries)),
            }
        }

        fn deserialize_bool<V: Visitor<'de>>(self, visitor: V) -> Result<V::Value, E> {
            match self.content {
                Content::Bool(v) => visitor.visit_bool(v),
                _ => Err(self.invalid(&visitor)),
            }
        }

        fn deserialize_i8<V: Visitor<'de>>(self, visitor: V) -> Result<V::Value, E> {
            self.deserialize_number(visitor)
        }
        fn deserialize_i16<V: Visitor<'de>>(self, visitor: V) -> Result<V::Value, E> {
            self.deserialize_number(visitor)
        }
        fn deserialize_i32<V: Visitor<'de>>(self, visitor: V) -> Result<V::Value, E> {
            self.deserialize_number(visitor)
        }
        fn deserialize_i64<V: Visitor<'de>>(self, visitor: V) -> Result<V::Value, E> {
            self.deserialize_number(visitor)
        }
        fn deserialize_u8<V: Visitor<'de>>(self, visitor: V) -> Result<V::Value, E> {
            self.deserialize_number(visitor)
        }
        fn deserialize_u16<V: Visitor<'de>>(self, visitor: V) -> Result<V::Value, E> {
            self.deserialize_number(visitor)
        }
        fn deserialize_u32<V: Visitor<'de>>(self, visitor: V) -> Result<V::Value, E> {
            self.deserialize_number(visitor)
        }
        fn deserialize_u64<V: Visitor<'de>>(self, visitor: V) -> Result<V::Value, E> {
            self.deserialize_number(visitor)
        }
        fn deserialize_f32<V: Visitor<'de>>(self, visitor: V) -> Result<V::Value, E> {
            self.deserialize_number(visitor)
        }
        fn deserialize_f64<V: Visitor<'de>>(self, visitor: V) -> Result<V::Value, E> {
            self.deserialize_number(visitor)
        }

        fn deserialize_char<V: Visitor<'de>>(self, visitor: V) -> Result<V::Value, E> {
            self.deserialize_str(visitor)
        }

        fn deserialize_str<V: Visitor<'de>>(self, visitor: V) -> Result<V::Value, E> {
            match self.content {
                Content::Str(Cow::Borrowed(v)) => visitor.visit_borrowed_str(v),
                Content::Str(Cow::Owned(v)) => visitor.visit_string(v),
                _ => Err(self.invalid(&visitor)),
            }
        }

        fn deserialize_string<V: Visitor<'de>>(self, visitor: V) -> Result<V::Value, E> {
            self.deserialize_str(visitor)
        }

        fn deserialize_bytes<V: Visitor<'de>>(self, visitor: V) -> Result<V::Value, E> {
            match self.content {
                Content::Str(Cow::Borrowed(v)) => visitor.visit_borrowed_bytes(v.as_bytes()),
                Content::Str(Cow::Owned(v)) => visitor.visit_byte_buf(v.into_bytes()),
                Content::Bytes(v) => visitor.visit_byte_buf(v),
                Content::Seq(items) => visitor.visit_seq(SeqReplay::<E>::new(items)),
                _ => Err(self.invalid(&visitor)),
            }
        }

        fn deserialize_byte_buf<V: Visitor<'de>>(self, visitor: V) -> Result<V::Value, E> {
            self.deserialize_bytes(visitor)
        }

        fn deserialize_option<V: Visitor<'de>>(self, visitor: V) -> Result<V::Value, E> {
            match self.content {
                Content::Unit | Content::None => visitor.visit_none(),
                Content::Some(v) => visitor.visit_some(ContentDeserializer::new(*v)),
                _ => visitor.visit_some(self),
            }
        }

        fn deserialize_unit<V: Visitor<'de>>(self, visitor: V) -> Result<V::Value, E> {
            match self.content {
                Content::Unit | Content::None => visitor.visit_unit(),
                _ => Err(self.invalid(&visitor)),
            }
        }

        fn deserialize_unit_struct<V: Visitor<'de>>(
            self,
            _name: &'static str,
            visitor: V,
        ) -> Result<V::Value, E> {
            self.deserialize_unit(visitor)
        }

        fn deserialize_newtype_struct<V: Visitor<'de>>(
            self,
            _name: &'static str,
            visitor: V,
        ) -> Result<V::Value, E> {
            visitor.visit_newtype_struct(self)
        }

        fn deserialize_seq<V: Visitor<'de>>(self, visitor: V) -> Result<V::Value, E> {
            match self.content {
                Content::Seq(items) => visitor.visit_seq(SeqReplay::<E>::new(items)),
                _ => Err(self.invalid(&visitor)),
            }
        }

        fn deserialize_tuple<V: Visitor<'de>>(
            self,
            _len: usize,
            visitor: V,
        ) -> Result<V::Value, E> {
            self.deserialize_seq(visitor)
        }

        fn deserialize_tuple_struct<V: Visitor<'de>>(
            self,
            _name: &'static str,
            _len: usize,
            visitor: V,
        ) -> Result<V::Value, E> {
            self.deserialize_seq(visitor)
        }

        fn deserialize_map<V: Visitor<'de>>(self, visitor: V) -> Result<V::Value, E> {
            match self.content {
                Content::Map(entries) => visitor.visit_map(MapReplay::<E>::new(entries)),
                _ => Err(self.invalid(&visitor)),
            }
        }

        fn deserialize_struct<V: Visitor<'de>>(
            self,
            _name: &'static str,
            _fields: &'static [&'static str],
            visitor: V,
        ) -> Result<V::Value, E> {
            match self.content {
                Content::Map(entries) => visitor.visit_map(MapReplay::<E>::new(entries)),
                Content::Seq(items) => visitor.visit_seq(SeqReplay::<E>::new(items)),
                _ => Err(self.invalid(&visitor)),
            }
        }

        fn deserialize_enum<V: Visitor<'de>>(
            self,
            _name: &'static str,
            _variants: &'static [&'static str],
            visitor: V,
        ) -> Result<V::Value, E> {
            // Generated data-model types never read serde enums; refuse
            // rather than guess at serde_json's externally tagged form.
            Err(self.invalid(&visitor))
        }

        fn deserialize_identifier<V: Visitor<'de>>(self, visitor: V) -> Result<V::Value, E> {
            self.deserialize_str(visitor)
        }

        fn deserialize_ignored_any<V: Visitor<'de>>(self, visitor: V) -> Result<V::Value, E> {
            visitor.visit_unit()
        }
    }

    impl<'de, E: de::Error> ContentDeserializer<'de, E> {
        fn deserialize_number<V: Visitor<'de>>(self, visitor: V) -> Result<V::Value, E> {
            match self.content {
                Content::I64(v) => visitor.visit_i64(v),
                Content::U64(v) => visitor.visit_u64(v),
                Content::F64(v) => visitor.visit_f64(v),
                _ => Err(self.invalid(&visitor)),
            }
        }
    }

    struct SeqReplay<'de, E> {
        items: std::vec::IntoIter<Content<'de>>,
        error: PhantomData<E>,
    }

    impl<'de, E> SeqReplay<'de, E> {
        fn new(items: Vec<Content<'de>>) -> Self {
            Self {
                items: items.into_iter(),
                error: PhantomData,
            }
        }
    }

    impl<'de, E: de::Error> SeqAccess<'de> for SeqReplay<'de, E> {
        type Error = E;

        fn next_element_seed<T: DeserializeSeed<'de>>(
            &mut self,
            seed: T,
        ) -> Result<Option<T::Value>, E> {
            self.items
                .next()
                .map(|item| seed.deserialize(ContentDeserializer::new(item)))
                .transpose()
        }

        fn size_hint(&self) -> Option<usize> {
            Some(self.items.len())
        }
    }

    fn key_seed<'de, T: DeserializeSeed<'de>, E: de::Error>(
        seed: T,
        key: Cow<'de, str>,
    ) -> Result<T::Value, E> {
        match key {
            Cow::Borrowed(k) => seed.deserialize(BorrowedStrDeserializer::<E>::new(k)),
            Cow::Owned(k) => seed.deserialize(StringDeserializer::<E>::new(k)),
        }
    }

    struct MapReplay<'de, E> {
        entries: std::vec::IntoIter<(Cow<'de, str>, Content<'de>)>,
        value: Option<Content<'de>>,
        error: PhantomData<E>,
    }

    impl<'de, E> MapReplay<'de, E> {
        fn new(entries: Entries<'de>) -> Self {
            Self {
                entries: entries.into_iter(),
                value: None,
                error: PhantomData,
            }
        }
    }

    impl<'de, E: de::Error> MapAccess<'de> for MapReplay<'de, E> {
        type Error = E;

        fn next_key_seed<K: DeserializeSeed<'de>>(
            &mut self,
            seed: K,
        ) -> Result<Option<K::Value>, E> {
            let Some((key, value)) = self.entries.next() else {
                return Ok(None);
            };
            self.value = Some(value);
            key_seed(seed, key).map(Some)
        }

        fn next_value_seed<V: DeserializeSeed<'de>>(&mut self, seed: V) -> Result<V::Value, E> {
            let value = self
                .value
                .take()
                .ok_or_else(|| E::custom("map value requested before its key"))?;
            seed.deserialize(ContentDeserializer::new(value))
        }

        fn size_hint(&self) -> Option<usize> {
            Some(self.entries.len())
        }
    }

    /// The captured entries before `"$type"`, then the rest of the live map.
    pub(super) struct ReplayMapAccess<'de, A> {
        entries: std::vec::IntoIter<(Cow<'de, str>, Content<'de>)>,
        value: Option<Content<'de>>,
        rest: A,
    }

    impl<'de, A> ReplayMapAccess<'de, A> {
        #[inline]
        pub(super) fn new(entries: Entries<'de>, rest: A) -> Self {
            Self {
                entries: entries.into_iter(),
                value: None,
                rest,
            }
        }
    }

    impl<'de, A: MapAccess<'de>> MapAccess<'de> for ReplayMapAccess<'de, A> {
        type Error = A::Error;

        #[inline]
        fn next_key_seed<K: DeserializeSeed<'de>>(
            &mut self,
            seed: K,
        ) -> Result<Option<K::Value>, A::Error> {
            match self.entries.next() {
                Some((key, value)) => {
                    self.value = Some(value);
                    key_seed(seed, key).map(Some)
                }
                None => self.rest.next_key_seed(seed),
            }
        }

        #[inline]
        fn next_value_seed<V: DeserializeSeed<'de>>(
            &mut self,
            seed: V,
        ) -> Result<V::Value, A::Error> {
            match self.value.take() {
                Some(value) => seed.deserialize(ContentDeserializer::new(value)),
                None => self.rest.next_value_seed(seed),
            }
        }

        fn size_hint(&self) -> Option<usize> {
            self.rest.size_hint().map(|n| n + self.entries.len())
        }
    }

    /// Where reading up to a union's `"$type"` ended.
    pub(super) enum BeforeType<'de> {
        /// The next value in the live map is `"$type"`'s.
        AtType(Entries<'de>),
        /// The map ended without `"$type"`: its tree-path value.
        NoType(Value),
    }

    /// Captures entries from `first_key` up to (not including) the value of
    /// `"$type"`. `first_key` must not be `"$type"`, `"$link"` or `"$bytes"`.
    pub(super) fn read_until_type<'de, A: MapAccess<'de>>(
        first_key: Cow<'de, str>,
        access: &mut A,
        child: ValueVisitor,
    ) -> Result<BeforeType<'de>, A::Error> {
        let mut entries: Entries<'de> = Vec::with_capacity(4);
        let mut key = first_key;
        loop {
            let val = access.next_value_seed(CaptureSeed(child))?;
            push_unique(&mut entries, key, val)?;
            match super::de_map_key(access)? {
                Some(next) if next == "$type" => {
                    ensure_unique(&entries)?;
                    return Ok(BeforeType::AtType(entries));
                }
                Some(next) => key = next,
                None => {
                    return entries_to_map(entries, child)
                        .map(|m| BeforeType::NoType(Value::Object(m.finish())));
                }
            }
        }
    }

    /// The tree-path value of a member whose `"$type"` value (`bad_type`) is
    /// not a nonempty string: captured entries, the tag, and the rest.
    pub(super) fn finish_tree<'de, A: MapAccess<'de>>(
        entries: Entries<'de>,
        bad_type: Value,
        access: &mut A,
        child: ValueVisitor,
    ) -> Result<Value, A::Error> {
        let mut map = entries_to_map(entries, child)?;
        map.insert("$type".to_owned(), bad_type);
        crate::value::finish_remaining_map(access, child, map)
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[derive(Debug, PartialEq)]
    struct StrictInputSample {
        note: Option<i64>,
        payload: Value,
    }

    impl FromValue for StrictInputSample {
        fn from_value(value: Value) -> Result<Self, DecodeError> {
            let mut reader = ObjectReader::new_strict(value)?;
            Ok(Self {
                note: reader.optional("note")?,
                payload: reader.required("payload")?,
            })
        }
    }

    impl<'de> serde::Deserialize<'de> for StrictInputSample {
        fn deserialize<D: serde::Deserializer<'de>>(deserializer: D) -> Result<Self, D::Error> {
            deserialize_strict(deserializer)
        }
    }

    #[test]
    fn lb06_deserialize_strict_rejects_floats_in_untyped_value_and_malformed_optionals() {
        let valid: StrictInputSample =
            serde_json::from_slice(br#"{"note":7,"payload":{"ok":true}}"#).unwrap();
        assert_eq!(valid.note, Some(7));

        // JSON float inside untyped Value position MUST be rejected via ValueVisitor::STRICT.
        assert!(serde_json::from_slice::<StrictInputSample>(br#"{"payload":{"x":1.5}}"#).is_err());
        // Malformed optional field and non-nullable null (LB-03) MUST be rejected.
        assert!(
            serde_json::from_slice::<StrictInputSample>(br#"{"note":"bad","payload":{}}"#).is_err()
        );
        assert!(
            serde_json::from_slice::<StrictInputSample>(br#"{"note":null,"payload":{}}"#).is_err()
        );
        // Value::from_value_strict also rejects pre-parsed Value::Float trees.
        let float_tree: Value = from_json(br#"{"nested":[2.5]}"#).unwrap();
        assert!(Value::from_value_strict(float_tree).is_err());
    }

    #[test]
    fn lb06_canonical_type_is_protected_on_read_and_write() {
        let spoofed: Value = from_json(br#"{"$type":"evil.spoof","n":1,"future":true}"#).unwrap();

        // Strict reader rejects conflicting $type.
        let mut strict_reader = ObjectReader::new_strict(spoofed.clone()).unwrap();
        let _: i64 = strict_reader.required("n").unwrap();
        assert!(matches!(
            strict_reader.finish_preserving_type_for("com.example.good"),
            Err(DecodeError::TypeIdMismatch { .. })
        ));

        // Lenient reader strips conflicting $type rather than preserving it in extra_data.
        let mut lenient_reader = ObjectReader::new(spoofed.clone()).unwrap();
        let _: i64 = lenient_reader.required("n").unwrap();
        let extra = lenient_reader
            .finish_preserving_type_for("com.example.good")
            .unwrap()
            .unwrap();
        assert!(!extra.contains_key("$type"));
        assert_eq!(extra.get("future"), Some(&Value::Bool(true)));

        // Matching canonical $type IS preserved.
        let canonical: Value = from_json(br#"{"$type":"com.example.good","n":1}"#).unwrap();
        let mut matching_reader = ObjectReader::new(canonical.clone()).unwrap();
        let _: i64 = matching_reader.required("n").unwrap();
        let matching_extra = matching_reader
            .finish_preserving_type_for("com.example.good")
            .unwrap();
        let mut writer = ObjectWriter::new();
        writer.field("n", &1_i64).unwrap();
        writer.extra_for_type(matching_extra.as_ref(), "com.example.good");
        assert_eq!(writer.finish(), canonical);

        // Manually injected conflicting $type in extra_data cannot override canonical $type
        // on either `with_type` or `extra_for_type`.
        let poisoned = BTreeMap::from([
            ("$type".to_owned(), Value::String("evil.spoof".to_owned())),
            ("future".to_owned(), Value::Integer(9)),
        ]);
        let mut record_writer = ObjectWriter::with_type("com.example.record");
        record_writer.extra(Some(&poisoned));
        let encoded_record = record_writer.finish();
        assert_eq!(
            encoded_record.as_object().unwrap().get("$type"),
            Some(&Value::String("com.example.record".to_owned()))
        );

        let mut obj_writer = ObjectWriter::new();
        obj_writer.extra_for_type(Some(&poisoned), "com.example.good");
        let encoded_obj = obj_writer.finish();
        assert!(!encoded_obj.as_object().unwrap().contains_key("$type"));
        assert_eq!(
            encoded_obj.as_object().unwrap().get("future"),
            Some(&Value::Integer(9))
        );
    }

    #[test]
    fn lb06_extra_unknown_only_and_clear_helpers_prevent_degraded_resurrection() {
        let degraded: Value = from_json(br#"{"note":"malformed","future":7}"#).unwrap();
        let mut reader = ObjectReader::new(degraded).unwrap();
        let note: Option<i64> = reader.optional("note").unwrap();
        assert_eq!(note, None);
        let mut extra = reader.finish();

        // `extra_unknown_only` skips declared optional fields even when they are `None`.
        let mut writer = ObjectWriter::new();
        writer.optional::<i64>("note", &None).unwrap();
        writer.extra_unknown_only(extra.as_ref());
        let written = writer.finish();
        assert!(!written.as_object().unwrap().contains_key("note"));
        assert_eq!(
            written.as_object().unwrap().get("future"),
            Some(&Value::Integer(7))
        );

        // `clear_extra_key` drops the degraded entry so subsequent `extra()` will not resurrect it.
        clear_extra_key(&mut extra, "note");
        let mut writer2 = ObjectWriter::new();
        writer2.optional::<i64>("note", &None).unwrap();
        writer2.extra(extra.as_ref());
        let written2 = writer2.finish();
        assert!(!written2.as_object().unwrap().contains_key("note"));
        assert_eq!(
            written2.as_object().unwrap().get("future"),
            Some(&Value::Integer(7))
        );

        // `strip_declared_extra_keys` drops all declared keys and collapses empty map to None.
        let mut only_degraded = Some(BTreeMap::from([(
            "note".to_owned(),
            Value::String("bad".to_owned()),
        )]));
        strip_declared_extra_keys(&mut only_degraded, &["note", "other"]);
        assert_eq!(only_degraded, None);
    }
}

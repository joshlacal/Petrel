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

use std::collections::{BTreeMap, BTreeSet};

use serde::de::Error as _;
use serde::ser::Error as _;

use crate::cid::Cid;
use crate::dagcbor;
use crate::error::{DecodeError, EncodeError};
use crate::value::{Nullable, Value, ValueVisitor};

/// A type that can be written to the data model.
pub trait ToValue {
    /// Builds the wire value.
    fn to_value(&self) -> Result<Value, EncodeError>;
}

/// A type that can be read from the data model.
pub trait FromValue: Sized {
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
    serde_json::to_vec(&value.to_value()?).map_err(|error| EncodeError::Custom(error.to_string()))
}

/// Decodes a typed value from JSON. Duplicate keys are refused. A number
/// with a fractional part is kept as [`Value::Float`] in an untyped position
/// and refused by every typed field; one that is an exact integer (`1.0`)
/// reads as an integer.
pub fn from_json<T: FromValue>(json: &[u8]) -> Result<T, DecodeError> {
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
    serde::Serialize::serialize(&value.to_value().map_err(S::Error::custom)?, serializer)
}

/// Body of a generated `impl serde::Deserialize`.
pub fn deserialize<'de, T, D>(deserializer: D) -> Result<T, D::Error>
where
    T: FromValue,
    D: serde::Deserializer<'de>,
{
    let value = <Value as serde::Deserialize>::deserialize(deserializer)?;
    T::from_value(value).map_err(D::Error::custom)
}

/// Body of a strict generated `impl serde::Deserialize` (XRPC inputs).
///
/// Parses the wire value with [`ValueVisitor::STRICT`] (rejecting JSON floats,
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
                for (key, item) in map.iter().rev() {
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
}

impl FromValue for Value {
    fn from_value(value: Value) -> Result<Self, DecodeError> {
        Ok(value)
    }

    fn from_value_strict(value: Value) -> Result<Self, DecodeError> {
        reject_floats(&value)?;
        Ok(value)
    }
}

impl ToValue for String {
    fn to_value(&self) -> Result<Value, EncodeError> {
        self.as_str().to_value()
    }
}

impl ToValue for str {
    fn to_value(&self) -> Result<Value, EncodeError> {
        Ok(Value::String(self.to_owned()))
    }
}

impl FromValue for String {
    fn from_value(value: Value) -> Result<Self, DecodeError> {
        match value {
            Value::String(text) => Ok(text),
            other => Err(mismatch("string", &other)),
        }
    }
}

impl ToValue for bool {
    fn to_value(&self) -> Result<Value, EncodeError> {
        Ok(Value::Bool(*self))
    }
}

impl FromValue for bool {
    fn from_value(value: Value) -> Result<Self, DecodeError> {
        match value {
            Value::Bool(flag) => Ok(flag),
            other => Err(mismatch("boolean", &other)),
        }
    }
}

impl ToValue for i64 {
    fn to_value(&self) -> Result<Value, EncodeError> {
        Ok(Value::Integer(*self))
    }
}

impl FromValue for i64 {
    fn from_value(value: Value) -> Result<Self, DecodeError> {
        match value {
            Value::Integer(number) => Ok(number),
            other => Err(mismatch("integer", &other)),
        }
    }
}

impl<T: ToValue> ToValue for Vec<T> {
    fn to_value(&self) -> Result<Value, EncodeError> {
        self.iter()
            .map(T::to_value)
            .collect::<Result<_, _>>()
            .map(Value::Array)
    }
}

impl<T: FromValue> FromValue for Vec<T> {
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
}

impl<T: ToValue + ?Sized> ToValue for Box<T> {
    fn to_value(&self) -> Result<Value, EncodeError> {
        (**self).to_value()
    }
}

impl<T: FromValue> FromValue for Box<T> {
    fn from_value(value: Value) -> Result<Self, DecodeError> {
        T::from_value(value).map(Box::new)
    }

    fn from_value_strict(value: Value) -> Result<Self, DecodeError> {
        T::from_value_strict(value).map(Box::new)
    }
}

impl<T: ToValue> ToValue for BTreeMap<String, T> {
    fn to_value(&self) -> Result<Value, EncodeError> {
        self.iter()
            .map(|(key, item)| Ok((key.clone(), item.to_value()?)))
            .collect::<Result<_, _>>()
            .map(Value::Object)
    }
}

impl<T: FromValue> FromValue for BTreeMap<String, T> {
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
}

/// Reads the fields of one object. See the [module docs](self) for the rules.
///
/// A reader is lenient ([`new`](Self::new)) or strict
/// ([`new_strict`](Self::new_strict)). The mode decides what an optional
/// field that does not decode becomes, and how nested values are decoded, so
/// the code that reads the fields is the same for both.
#[derive(Debug)]
pub struct ObjectReader {
    fields: BTreeMap<String, Value>,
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
            .remove(name)
            .ok_or_else(|| DecodeError::MissingField(name.to_owned()))?;
        self.decode(name, value)
    }

    /// An optional field: absent is `None`, and so is `null` in a lenient reader.
    /// A value that does not decode, `null` included, is an error in a strict reader. In a lenient one it is `None`,
    /// and its raw form is kept for [`finish`](Self::finish) to return, so a
    /// lenient reader never returns an error here.
    pub fn optional<T: FromValue>(&mut self, name: &str) -> Result<Option<T>, DecodeError> {
        match self.fields.remove(name) {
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
        match self.fields.remove(name) {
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
        match self.fields.remove(name) {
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
        if let Ok(typed) = T::from_value(value.clone()) {
            Some(typed)
        } else {
            self.degraded.insert(name.to_owned(), value);
            None
        }
    }

    /// Removes and returns the raw wire value for `name`, if present, without
    /// treating `null` as absent. Used by `x-security-strict-decode` optional
    /// references so explicit `null` is still rejected even when the enclosing
    /// reader is lenient.
    pub fn optional_raw(&mut self, name: &str) -> Option<Value> {
        self.fields.remove(name)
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
                self.fields.remove("$type");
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
        self.fields.remove("$type");
        Ok(())
    }

    /// Finishes a record (or anything else that writes its own `$type`):
    /// everything not read (minus `$type`) plus the raw form of every degraded
    /// field, or `None` when there is nothing. This is the type's
    /// `extra_data`.
    pub fn finish(mut self) -> Option<BTreeMap<String, Value>> {
        self.fields.remove("$type");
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
        self.fields.append(&mut self.degraded);
        Ok((!self.fields.is_empty()).then_some(self.fields))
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
            self.fields.remove("$type");
        }
        self.fields.append(&mut self.degraded);
        (!self.fields.is_empty()).then_some(self.fields)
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
        self.fields.append(&mut self.degraded);
        Ok((!self.fields.is_empty()).then_some(self.fields))
    }
}

/// Writes the fields of one object. See the [module docs](self) for the rules.
#[derive(Debug, Default)]
pub struct ObjectWriter {
    fields: BTreeMap<String, Value>,
    declared_fields: BTreeSet<String>,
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
        self.declared_fields.insert(name.to_owned());
        self.put(name, value)
    }

    /// An optional field: omitted when `None`.
    pub fn optional<T: ToValue>(
        &mut self,
        name: &str,
        value: &Option<T>,
    ) -> Result<(), EncodeError> {
        self.declared_fields.insert(name.to_owned());
        match value {
            Some(value) => self.put(name, value),
            None => Ok(()),
        }
    }

    /// A required, nullable field: always written, `null` when `None`.
    pub fn required_nullable<T: ToValue>(
        &mut self,
        name: &str,
        value: &Option<T>,
    ) -> Result<(), EncodeError> {
        self.declared_fields.insert(name.to_owned());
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
            if skip_declared && self.declared_fields.contains(key.as_str()) {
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
            self.fields
                .entry(key.clone())
                .or_insert_with(|| value.clone());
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

//! AT Protocol Lexicon document AST and JSON serialization.

use std::collections::BTreeMap;
use std::fmt;

use serde::{Deserialize, Deserializer, Serialize, Serializer};
use thiserror::Error;

use crate::format::LexStringFormat;
use crate::value::LexValue;

/// Maximum schema nesting depth accepted during Lexicon parsing and static schema validation.
pub const MAX_SCHEMA_DEPTH: usize = 64;

/// Errors returned when decoding or encoding a [`LexiconDoc`].
#[derive(Debug, Error)]
pub enum LexiconCodingError {
    /// Failed to decode Lexicon JSON.
    #[error("failed to decode lexicon JSON: {0}")]
    JsonDecode(#[from] serde_json::Error),
}

/// Top-level AT Protocol Lexicon document.
#[derive(Debug, Clone, PartialEq, Eq, Serialize)]
pub struct LexiconDoc {
    /// Lexicon specification version (always `1` in v1 schemas).
    pub lexicon: i64,
    /// Document NSID identifier (e.g. `"app.bsky.feed.post"`).
    pub id: String,
    /// Optional schema revision number.
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub revision: Option<i64>,
    /// Optional human-readable description.
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub description: Option<String>,
    /// Map of definition name (`"main"` or named fragment) to schema definition.
    pub defs: BTreeMap<String, LexiconDefinition>,
}

impl<'de> Deserialize<'de> for LexiconDoc {
    fn deserialize<D: Deserializer<'de>>(deserializer: D) -> Result<Self, D::Error> {
        let raw = serde_json::Value::deserialize(deserializer)?;
        parse_lexicon_doc(&raw).map_err(serde::de::Error::custom)
    }
}

impl LexiconDoc {
    /// Decode a [`LexiconDoc`] from UTF-8 JSON bytes.
    pub fn from_json_bytes(bytes: &[u8]) -> Result<Self, LexiconCodingError> {
        Ok(serde_json::from_slice(bytes)?)
    }

    /// Encode this [`LexiconDoc`] to compact JSON bytes.
    pub fn to_json_bytes(&self) -> Result<Vec<u8>, LexiconCodingError> {
        Ok(serde_json::to_vec(self)?)
    }
}

/// Record key allocation constraint for `"type": "record"` and `"type": "space"`.
#[derive(Debug, Clone, PartialEq, Eq)]
pub enum LexRecordKeyType {
    /// `"tid"`
    Tid,
    /// `"nsid"`
    Nsid,
    /// `"any"`
    Any,
    /// `"literal:<value>"`
    Literal(String),
    /// Any other/unrecognized key rule string.
    Custom(String),
}

impl LexRecordKeyType {
    /// Parse a wire record-key specification string.
    pub fn parse(raw: &str) -> Self {
        match raw {
            "tid" => Self::Tid,
            "nsid" => Self::Nsid,
            "any" => Self::Any,
            _ => raw.strip_prefix("literal:").map_or_else(
                || Self::Custom(raw.to_owned()),
                |lit| Self::Literal(lit.to_owned()),
            ),
        }
    }

    /// Return the wire representation of this record-key rule.
    pub fn as_str(&self) -> String {
        match self {
            Self::Tid => "tid".to_owned(),
            Self::Nsid => "nsid".to_owned(),
            Self::Any => "any".to_owned(),
            Self::Literal(lit) => format!("literal:{lit}"),
            Self::Custom(other) => other.clone(),
        }
    }

    /// Validate a candidate record key against this rule.
    pub fn is_valid_key(&self, key: &str) -> bool {
        if petrel_core::RecordKey::parse(key).is_err() {
            return false;
        }
        match self {
            Self::Tid => petrel_core::Tid::parse(key).is_ok(),
            Self::Nsid => petrel_core::Nsid::parse(key).is_ok(),
            Self::Any => true,
            Self::Literal(expected) => key == expected,
            Self::Custom(_) => false,
        }
    }
}

impl fmt::Display for LexRecordKeyType {
    fn fmt(&self, f: &mut fmt::Formatter<'_>) -> fmt::Result {
        f.write_str(&self.as_str())
    }
}

impl Serialize for LexRecordKeyType {
    fn serialize<S: Serializer>(&self, serializer: S) -> Result<S::Ok, S::Error> {
        serializer.serialize_str(&self.as_str())
    }
}

impl<'de> Deserialize<'de> for LexRecordKeyType {
    fn deserialize<D: Deserializer<'de>>(deserializer: D) -> Result<Self, D::Error> {
        let raw = String::deserialize(deserializer)?;
        Ok(Self::parse(&raw))
    }
}

/// Every schema definition / property type supported in Lexicon JSON.
#[derive(Debug, Clone, PartialEq, Eq)]
pub enum LexiconDefinition {
    /// `"record"` primary definition.
    Record(LexRecord),
    /// `"query"` XRPC GET definition.
    Query(LexXrpcQuery),
    /// `"procedure"` XRPC POST definition.
    Procedure(LexXrpcProcedure),
    /// `"subscription"` XRPC event-stream definition.
    Subscription(LexXrpcSubscription),
    /// `"permission-set"` OAuth permission bundle definition.
    PermissionSet(LexPermissionSet),
    /// `"space"` ATProto Spaces type declaration definition.
    Space(LexSpace),
    /// `"object"` schema.
    Object(LexObject),
    /// `"array"` schema.
    Array(LexArray),
    /// `"string"` schema.
    String(LexString),
    /// `"integer"` schema.
    Integer(LexInteger),
    /// `"boolean"` schema.
    Boolean(LexBoolean),
    /// `"bytes"` schema.
    Bytes(LexBytes),
    /// `"blob"` schema.
    Blob(LexBlob),
    /// `"cid-link"` schema.
    CidLink(LexCidLink),
    /// `"token"` nominal marker definition.
    Token(LexToken),
    /// `"unknown"` arbitrary data-model object schema.
    Unknown(LexUnknown),
    /// `"null"` schema.
    Null(LexNull),
    /// `"ref"` schema reference.
    Ref(LexRef),
    /// `"union"` open or closed schema union.
    Union(LexRefUnion),
    /// `"params"` query parameter schema.
    Params(LexXrpcParameters),
    /// Unrecognized `"type"` kept for lenient schema loading and error reporting.
    Unsupported {
        /// The raw `"type"` tag from the JSON document.
        kind: String,
    },
}

impl LexiconDefinition {
    /// Return the Lexicon wire `"type"` name for this definition.
    pub fn type_name(&self) -> &str {
        match self {
            Self::Record(_) => "record",
            Self::Query(_) => "query",
            Self::Procedure(_) => "procedure",
            Self::Subscription(_) => "subscription",
            Self::PermissionSet(_) => "permission-set",
            Self::Space(_) => "space",
            Self::Object(_) => "object",
            Self::Array(_) => "array",
            Self::String(_) => "string",
            Self::Integer(_) => "integer",
            Self::Boolean(_) => "boolean",
            Self::Bytes(_) => "bytes",
            Self::Blob(_) => "blob",
            Self::CidLink(_) => "cid-link",
            Self::Token(_) => "token",
            Self::Unknown(_) => "unknown",
            Self::Null(_) => "null",
            Self::Ref(_) => "ref",
            Self::Union(_) => "union",
            Self::Params(_) => "params",
            Self::Unsupported { kind } => kind.as_str(),
        }
    }

    /// Returns `true` if this is a primary RPC/record/token/permission-set definition.
    pub const fn is_primary_definition(&self) -> bool {
        matches!(
            self,
            Self::Record(_)
                | Self::Query(_)
                | Self::Procedure(_)
                | Self::Subscription(_)
                | Self::PermissionSet(_)
                | Self::Space(_)
        )
    }

    /// Returns `true` if this is an unrecognized definition type outside supported schemas.
    pub const fn is_experimental(&self) -> bool {
        matches!(self, Self::Unsupported { .. })
    }
}

#[derive(Serialize)]
#[serde(tag = "type")]
enum KnownLexiconDefinitionRef<'a> {
    #[serde(rename = "record")]
    Record(&'a LexRecord),
    #[serde(rename = "query")]
    Query(&'a LexXrpcQuery),
    #[serde(rename = "procedure")]
    Procedure(&'a LexXrpcProcedure),
    #[serde(rename = "subscription")]
    Subscription(&'a LexXrpcSubscription),
    #[serde(rename = "permission-set")]
    PermissionSet(&'a LexPermissionSet),
    #[serde(rename = "space")]
    Space(&'a LexSpace),
    #[serde(rename = "object")]
    Object(&'a LexObject),
    #[serde(rename = "array")]
    Array(&'a LexArray),
    #[serde(rename = "string")]
    String(&'a LexString),
    #[serde(rename = "integer")]
    Integer(&'a LexInteger),
    #[serde(rename = "boolean")]
    Boolean(&'a LexBoolean),
    #[serde(rename = "bytes")]
    Bytes(&'a LexBytes),
    #[serde(rename = "blob")]
    Blob(&'a LexBlob),
    #[serde(rename = "cid-link")]
    CidLink(&'a LexCidLink),
    #[serde(rename = "token")]
    Token(&'a LexToken),
    #[serde(rename = "unknown")]
    Unknown(&'a LexUnknown),
    #[serde(rename = "null")]
    Null(&'a LexNull),
    #[serde(rename = "ref")]
    Ref(&'a LexRef),
    #[serde(rename = "union")]
    Union(&'a LexRefUnion),
    #[serde(rename = "params")]
    Params(&'a LexXrpcParameters),
}

impl Serialize for LexiconDefinition {
    fn serialize<S: Serializer>(&self, serializer: S) -> Result<S::Ok, S::Error> {
        let tagged = match self {
            Self::Record(v) => KnownLexiconDefinitionRef::Record(v),
            Self::Query(v) => KnownLexiconDefinitionRef::Query(v),
            Self::Procedure(v) => KnownLexiconDefinitionRef::Procedure(v),
            Self::Subscription(v) => KnownLexiconDefinitionRef::Subscription(v),
            Self::PermissionSet(v) => KnownLexiconDefinitionRef::PermissionSet(v),
            Self::Space(v) => KnownLexiconDefinitionRef::Space(v),
            Self::Object(v) => KnownLexiconDefinitionRef::Object(v),
            Self::Array(v) => KnownLexiconDefinitionRef::Array(v),
            Self::String(v) => KnownLexiconDefinitionRef::String(v),
            Self::Integer(v) => KnownLexiconDefinitionRef::Integer(v),
            Self::Boolean(v) => KnownLexiconDefinitionRef::Boolean(v),
            Self::Bytes(v) => KnownLexiconDefinitionRef::Bytes(v),
            Self::Blob(v) => KnownLexiconDefinitionRef::Blob(v),
            Self::CidLink(v) => KnownLexiconDefinitionRef::CidLink(v),
            Self::Token(v) => KnownLexiconDefinitionRef::Token(v),
            Self::Unknown(v) => KnownLexiconDefinitionRef::Unknown(v),
            Self::Null(v) => KnownLexiconDefinitionRef::Null(v),
            Self::Ref(v) => KnownLexiconDefinitionRef::Ref(v),
            Self::Union(v) => KnownLexiconDefinitionRef::Union(v),
            Self::Params(v) => KnownLexiconDefinitionRef::Params(v),
            Self::Unsupported { kind } => {
                #[derive(Serialize)]
                struct UnsupportedTag<'a> {
                    #[serde(rename = "type")]
                    kind: &'a str,
                }
                return UnsupportedTag { kind }.serialize(serializer);
            }
        };
        tagged.serialize(serializer)
    }
}

impl<'de> Deserialize<'de> for LexiconDefinition {
    fn deserialize<D: Deserializer<'de>>(deserializer: D) -> Result<Self, D::Error> {
        let raw = serde_json::Value::deserialize(deserializer)?;
        parse_definition(&raw, 0).map_err(serde::de::Error::custom)
    }
}

fn check_schema_depth(depth: usize) -> Result<(), String> {
    if depth > MAX_SCHEMA_DEPTH {
        Err(format!(
            "lexicon schema nesting depth exceeds maximum of {MAX_SCHEMA_DEPTH}"
        ))
    } else {
        Ok(())
    }
}

fn expect_object<'a>(
    raw: &'a serde_json::Value,
    context: &str,
) -> Result<&'a serde_json::Map<String, serde_json::Value>, String> {
    raw.as_object()
        .ok_or_else(|| format!("expected JSON object for {context}"))
}

fn req_str(
    map: &serde_json::Map<String, serde_json::Value>,
    field: &str,
) -> Result<String, String> {
    match map.get(field) {
        Some(serde_json::Value::String(s)) => Ok(s.clone()),
        Some(_) => Err(format!("field `{field}` must be a string")),
        None => Err(format!("missing field `{field}`")),
    }
}

fn opt_str(
    map: &serde_json::Map<String, serde_json::Value>,
    field: &str,
) -> Result<Option<String>, String> {
    match map.get(field) {
        None | Some(serde_json::Value::Null) => Ok(None),
        Some(serde_json::Value::String(s)) => Ok(Some(s.clone())),
        Some(_) => Err(format!("field `{field}` must be a string")),
    }
}

fn req_i64(map: &serde_json::Map<String, serde_json::Value>, field: &str) -> Result<i64, String> {
    match map.get(field) {
        Some(v) => v
            .as_i64()
            .ok_or_else(|| format!("field `{field}` must be an integer")),
        None => Err(format!("missing field `{field}`")),
    }
}

fn opt_i64(
    map: &serde_json::Map<String, serde_json::Value>,
    field: &str,
) -> Result<Option<i64>, String> {
    match map.get(field) {
        None | Some(serde_json::Value::Null) => Ok(None),
        Some(v) => v
            .as_i64()
            .map(Some)
            .ok_or_else(|| format!("field `{field}` must be an integer")),
    }
}

fn opt_bool(
    map: &serde_json::Map<String, serde_json::Value>,
    field: &str,
) -> Result<Option<bool>, String> {
    match map.get(field) {
        None | Some(serde_json::Value::Null) => Ok(None),
        Some(serde_json::Value::Bool(b)) => Ok(Some(*b)),
        Some(_) => Err(format!("field `{field}` must be a boolean")),
    }
}

fn opt_string_vec(
    map: &serde_json::Map<String, serde_json::Value>,
    field: &str,
) -> Result<Option<Vec<String>>, String> {
    match map.get(field) {
        None | Some(serde_json::Value::Null) => Ok(None),
        Some(serde_json::Value::Array(items)) => {
            let mut out = Vec::with_capacity(items.len());
            for item in items {
                let s = item
                    .as_str()
                    .ok_or_else(|| format!("field `{field}` elements must be strings"))?;
                out.push(s.to_owned());
            }
            Ok(Some(out))
        }
        Some(_) => Err(format!("field `{field}` must be an array of strings")),
    }
}

fn opt_i64_vec(
    map: &serde_json::Map<String, serde_json::Value>,
    field: &str,
) -> Result<Option<Vec<i64>>, String> {
    match map.get(field) {
        None | Some(serde_json::Value::Null) => Ok(None),
        Some(serde_json::Value::Array(items)) => {
            let mut out = Vec::with_capacity(items.len());
            for item in items {
                let n = item
                    .as_i64()
                    .ok_or_else(|| format!("field `{field}` elements must be integers"))?;
                out.push(n);
            }
            Ok(Some(out))
        }
        Some(_) => Err(format!("field `{field}` must be an array of integers")),
    }
}

fn opt_string_map(
    map: &serde_json::Map<String, serde_json::Value>,
    field: &str,
) -> Result<Option<BTreeMap<String, String>>, String> {
    match map.get(field) {
        None | Some(serde_json::Value::Null) => Ok(None),
        Some(serde_json::Value::Object(entries)) => {
            let mut out = BTreeMap::new();
            for (k, v) in entries {
                let s = v
                    .as_str()
                    .ok_or_else(|| format!("field `{field}` values must be strings"))?;
                out.insert(k.clone(), s.to_owned());
            }
            Ok(Some(out))
        }
        Some(_) => Err(format!("field `{field}` must be a string map")),
    }
}

fn parse_lexicon_doc(raw: &serde_json::Value) -> Result<LexiconDoc, String> {
    let map = expect_object(raw, "LexiconDoc")?;
    let lexicon = req_i64(map, "lexicon")?;
    let id = req_str(map, "id")?;
    let revision = opt_i64(map, "revision")?;
    let description = opt_str(map, "description")?;
    let defs_raw = map
        .get("defs")
        .ok_or_else(|| "missing field `defs`".to_owned())?;
    let defs_map = expect_object(defs_raw, "defs")?;
    let mut defs = BTreeMap::new();
    for (name, def_val) in defs_map {
        defs.insert(name.clone(), parse_definition(def_val, 0)?);
    }
    Ok(LexiconDoc {
        lexicon,
        id,
        revision,
        description,
        defs,
    })
}

fn parse_definition(raw: &serde_json::Value, depth: usize) -> Result<LexiconDefinition, String> {
    check_schema_depth(depth)?;
    let map = expect_object(raw, "LexiconDefinition")?;
    let kind = req_str(map, "type")?;
    match kind.as_str() {
        "record" => Ok(LexiconDefinition::Record(parse_record(map, depth)?)),
        "query" => Ok(LexiconDefinition::Query(parse_query(map, depth)?)),
        "procedure" => Ok(LexiconDefinition::Procedure(parse_procedure(map, depth)?)),
        "subscription" => Ok(LexiconDefinition::Subscription(parse_subscription(
            map, depth,
        )?)),
        "permission-set" => Ok(LexiconDefinition::PermissionSet(parse_permission_set(map)?)),
        "space" => Ok(LexiconDefinition::Space(parse_space(map)?)),
        "object" => Ok(LexiconDefinition::Object(parse_object_map(map, depth)?)),
        "array" => Ok(LexiconDefinition::Array(parse_array(map, depth)?)),
        "string" => Ok(LexiconDefinition::String(parse_string(map)?)),
        "integer" => Ok(LexiconDefinition::Integer(parse_integer(map)?)),
        "boolean" => Ok(LexiconDefinition::Boolean(parse_boolean(map)?)),
        "bytes" => Ok(LexiconDefinition::Bytes(parse_bytes(map)?)),
        "blob" => Ok(LexiconDefinition::Blob(parse_blob(map)?)),
        "cid-link" => Ok(LexiconDefinition::CidLink(LexCidLink {
            description: opt_str(map, "description")?,
        })),
        "token" => Ok(LexiconDefinition::Token(LexToken {
            description: opt_str(map, "description")?,
        })),
        "unknown" => {
            let default = match map.get("default") {
                None | Some(serde_json::Value::Null) => None,
                Some(v) => Some(
                    serde_json::from_value::<LexValue>(v.clone())
                        .map_err(|err| format!("invalid `default` value: {err}"))?,
                ),
            };
            Ok(LexiconDefinition::Unknown(LexUnknown {
                description: opt_str(map, "description")?,
                default,
            }))
        }
        "null" => Ok(LexiconDefinition::Null(LexNull {
            description: opt_str(map, "description")?,
        })),
        "ref" => Ok(LexiconDefinition::Ref(LexRef {
            description: opt_str(map, "description")?,
            target: req_str(map, "ref")?,
        })),
        "union" => Ok(LexiconDefinition::Union(LexRefUnion {
            description: opt_str(map, "description")?,
            refs: opt_string_vec(map, "refs")?.unwrap_or_default(),
            closed: opt_bool(map, "closed")?,
        })),
        "params" => Ok(LexiconDefinition::Params(parse_params_map(map, depth)?)),
        _ => Ok(LexiconDefinition::Unsupported { kind }),
    }
}

fn parse_record(
    map: &serde_json::Map<String, serde_json::Value>,
    depth: usize,
) -> Result<LexRecord, String> {
    let record_raw = map
        .get("record")
        .ok_or_else(|| "missing field `record`".to_owned())?;
    let record_map = expect_object(record_raw, "record.record")?;
    Ok(LexRecord {
        description: opt_str(map, "description")?,
        key: opt_str(map, "key")?.map(|s| LexRecordKeyType::parse(&s)),
        record: parse_object_map(record_map, depth + 1)?,
    })
}

fn parse_space(map: &serde_json::Map<String, serde_json::Value>) -> Result<LexSpace, String> {
    Ok(LexSpace {
        description: opt_str(map, "description")?,
        key: opt_str(map, "key")?.map(|s| LexRecordKeyType::parse(&s)),
        title: opt_str(map, "title")?,
        title_lang: opt_string_map(map, "title:lang")?,
        collections: opt_string_vec(map, "collections")?,
    })
}

fn parse_query(
    map: &serde_json::Map<String, serde_json::Value>,
    depth: usize,
) -> Result<LexXrpcQuery, String> {
    Ok(LexXrpcQuery {
        description: opt_str(map, "description")?,
        parameters: parse_opt_params(map, depth + 1)?,
        output: parse_opt_xrpc_body(map, "output", depth + 1)?,
        errors: parse_opt_xrpc_errors(map)?,
    })
}

fn parse_procedure(
    map: &serde_json::Map<String, serde_json::Value>,
    depth: usize,
) -> Result<LexXrpcProcedure, String> {
    Ok(LexXrpcProcedure {
        description: opt_str(map, "description")?,
        parameters: parse_opt_params(map, depth + 1)?,
        input: parse_opt_xrpc_body(map, "input", depth + 1)?,
        output: parse_opt_xrpc_body(map, "output", depth + 1)?,
        errors: parse_opt_xrpc_errors(map)?,
    })
}

fn parse_subscription(
    map: &serde_json::Map<String, serde_json::Value>,
    depth: usize,
) -> Result<LexXrpcSubscription, String> {
    let message = match map.get("message") {
        None | Some(serde_json::Value::Null) => None,
        Some(v) => {
            let msg_map = expect_object(v, "message")?;
            let schema = match msg_map.get("schema") {
                None | Some(serde_json::Value::Null) => None,
                Some(schema_val) => Some(Box::new(parse_definition(schema_val, depth + 1)?)),
            };
            Some(LexXrpcSubscriptionMessage {
                description: opt_str(msg_map, "description")?,
                schema,
            })
        }
    };
    Ok(LexXrpcSubscription {
        description: opt_str(map, "description")?,
        parameters: parse_opt_params(map, depth + 1)?,
        message,
        errors: parse_opt_xrpc_errors(map)?,
    })
}

fn parse_opt_params(
    map: &serde_json::Map<String, serde_json::Value>,
    depth: usize,
) -> Result<Option<LexXrpcParameters>, String> {
    match map.get("parameters") {
        None | Some(serde_json::Value::Null) => Ok(None),
        Some(v) => {
            let params_map = expect_object(v, "parameters")?;
            Ok(Some(parse_params_map(params_map, depth)?))
        }
    }
}

fn parse_params_map(
    map: &serde_json::Map<String, serde_json::Value>,
    depth: usize,
) -> Result<LexXrpcParameters, String> {
    check_schema_depth(depth)?;
    let properties = parse_properties_map(map, depth + 1)?;
    Ok(LexXrpcParameters {
        kind: opt_str(map, "type")?,
        description: opt_str(map, "description")?,
        required: opt_string_vec(map, "required")?,
        properties,
    })
}

fn parse_opt_xrpc_body(
    map: &serde_json::Map<String, serde_json::Value>,
    field: &str,
    depth: usize,
) -> Result<Option<LexXrpcBody>, String> {
    match map.get(field) {
        None | Some(serde_json::Value::Null) => Ok(None),
        Some(v) => {
            let body_map = expect_object(v, field)?;
            let schema = match body_map.get("schema") {
                None | Some(serde_json::Value::Null) => None,
                Some(schema_val) => Some(Box::new(parse_definition(schema_val, depth)?)),
            };
            Ok(Some(LexXrpcBody {
                description: opt_str(body_map, "description")?,
                encoding: req_str(body_map, "encoding")?,
                schema,
            }))
        }
    }
}

fn parse_opt_xrpc_errors(
    map: &serde_json::Map<String, serde_json::Value>,
) -> Result<Option<Vec<LexXrpcError>>, String> {
    match map.get("errors") {
        None | Some(serde_json::Value::Null) => Ok(None),
        Some(serde_json::Value::Array(items)) => {
            let mut out = Vec::with_capacity(items.len());
            for item in items {
                let err_map = expect_object(item, "errors[]")?;
                out.push(LexXrpcError {
                    name: req_str(err_map, "name")?,
                    description: opt_str(err_map, "description")?,
                });
            }
            Ok(Some(out))
        }
        Some(_) => Err("field `errors` must be an array".to_owned()),
    }
}

fn parse_permission_set(
    map: &serde_json::Map<String, serde_json::Value>,
) -> Result<LexPermissionSet, String> {
    let permissions = match map.get("permissions") {
        None | Some(serde_json::Value::Null) => Vec::new(),
        Some(serde_json::Value::Array(items)) => {
            let mut out = Vec::with_capacity(items.len());
            for item in items {
                let pmap = expect_object(item, "permissions[]")?;
                out.push(LexPermission {
                    kind: opt_str(pmap, "type")?,
                    resource: req_str(pmap, "resource")?,
                    collection: opt_string_vec(pmap, "collection")?,
                    action: opt_string_vec(pmap, "action")?,
                    lxm: opt_string_vec(pmap, "lxm")?,
                    aud: opt_str(pmap, "aud")?,
                    inherit_aud: opt_bool(pmap, "inheritAud")?,
                    accept: opt_string_vec(pmap, "accept")?,
                    attr: opt_str(pmap, "attr")?,
                    space_type: opt_str(pmap, "spaceType")?,
                    authority: opt_str(pmap, "authority")?,
                    skey: opt_str(pmap, "skey")?,
                    manage: opt_string_vec(pmap, "manage")?,
                });
            }
            out
        }
        Some(_) => return Err("field `permissions` must be an array".to_owned()),
    };
    Ok(LexPermissionSet {
        description: opt_str(map, "description")?,
        title: opt_str(map, "title")?,
        title_lang: opt_string_map(map, "title:lang")?,
        detail: opt_str(map, "detail")?,
        detail_lang: opt_string_map(map, "detail:lang")?,
        permissions,
    })
}

fn parse_properties_map(
    map: &serde_json::Map<String, serde_json::Value>,
    child_depth: usize,
) -> Result<BTreeMap<String, LexiconDefinition>, String> {
    match map.get("properties") {
        None | Some(serde_json::Value::Null) => Ok(BTreeMap::new()),
        Some(serde_json::Value::Object(props)) => {
            let mut out = BTreeMap::new();
            for (k, v) in props {
                out.insert(k.clone(), parse_definition(v, child_depth)?);
            }
            Ok(out)
        }
        Some(_) => Err("field `properties` must be an object".to_owned()),
    }
}

fn parse_object_map(
    map: &serde_json::Map<String, serde_json::Value>,
    depth: usize,
) -> Result<LexObject, String> {
    check_schema_depth(depth)?;
    let properties = parse_properties_map(map, depth + 1)?;
    Ok(LexObject {
        kind: opt_str(map, "type")?,
        description: opt_str(map, "description")?,
        required: opt_string_vec(map, "required")?,
        nullable: opt_string_vec(map, "nullable")?,
        properties,
    })
}

fn parse_array(
    map: &serde_json::Map<String, serde_json::Value>,
    depth: usize,
) -> Result<LexArray, String> {
    let items_raw = map
        .get("items")
        .ok_or_else(|| "missing field `items`".to_owned())?;
    let items = Box::new(parse_definition(items_raw, depth + 1)?);
    Ok(LexArray {
        description: opt_str(map, "description")?,
        items,
        min_length: opt_i64(map, "minLength")?,
        max_length: opt_i64(map, "maxLength")?,
    })
}

fn parse_string(map: &serde_json::Map<String, serde_json::Value>) -> Result<LexString, String> {
    Ok(LexString {
        description: opt_str(map, "description")?,
        format: opt_str(map, "format")?.map(|s| LexStringFormat::parse(&s)),
        default: opt_str(map, "default")?,
        const_value: opt_str(map, "const")?,
        enum_values: opt_string_vec(map, "enum")?,
        known_values: opt_string_vec(map, "knownValues")?,
        min_length: opt_i64(map, "minLength")?,
        max_length: opt_i64(map, "maxLength")?,
        min_graphemes: opt_i64(map, "minGraphemes")?,
        max_graphemes: opt_i64(map, "maxGraphemes")?,
    })
}

fn parse_integer(map: &serde_json::Map<String, serde_json::Value>) -> Result<LexInteger, String> {
    Ok(LexInteger {
        description: opt_str(map, "description")?,
        default: opt_i64(map, "default")?,
        const_value: opt_i64(map, "const")?,
        enum_values: opt_i64_vec(map, "enum")?,
        minimum: opt_i64(map, "minimum")?,
        maximum: opt_i64(map, "maximum")?,
    })
}

fn parse_boolean(map: &serde_json::Map<String, serde_json::Value>) -> Result<LexBoolean, String> {
    Ok(LexBoolean {
        description: opt_str(map, "description")?,
        default: opt_bool(map, "default")?,
        const_value: opt_bool(map, "const")?,
    })
}

fn parse_bytes(map: &serde_json::Map<String, serde_json::Value>) -> Result<LexBytes, String> {
    Ok(LexBytes {
        description: opt_str(map, "description")?,
        min_length: opt_i64(map, "minLength")?,
        max_length: opt_i64(map, "maxLength")?,
    })
}

fn parse_blob(map: &serde_json::Map<String, serde_json::Value>) -> Result<LexBlob, String> {
    Ok(LexBlob {
        description: opt_str(map, "description")?,
        accept: opt_string_vec(map, "accept")?,
        max_size: opt_i64(map, "maxSize")?,
    })
}

/// `"record"` schema definition.
#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
pub struct LexRecord {
    /// Human-readable description.
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub description: Option<String>,
    /// Record key allocation rule (`"tid"`, `"nsid"`, `"any"`, `"literal:self"`).
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub key: Option<LexRecordKeyType>,
    /// Record body object schema.
    pub record: LexObject,
}

/// `"space"` ATProto Spaces type declaration schema definition.
#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
pub struct LexSpace {
    /// Human-readable description.
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub description: Option<String>,
    /// Space key allocation rule.
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub key: Option<LexRecordKeyType>,
    /// Optional display title.
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub title: Option<String>,
    /// Localized display titles keyed by BCP-47 language tag.
    #[serde(
        rename = "title:lang",
        default,
        skip_serializing_if = "Option::is_none"
    )]
    pub title_lang: Option<BTreeMap<String, String>>,
    /// Collection NSIDs hosted in this space.
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub collections: Option<Vec<String>>,
}

/// `"query"` XRPC schema definition.
#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
pub struct LexXrpcQuery {
    /// Human-readable description.
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub description: Option<String>,
    /// Query parameters schema.
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub parameters: Option<LexXrpcParameters>,
    /// Response body definition.
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub output: Option<LexXrpcBody>,
    /// Declared XRPC errors.
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub errors: Option<Vec<LexXrpcError>>,
}

/// `"procedure"` XRPC schema definition.
#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
pub struct LexXrpcProcedure {
    /// Human-readable description.
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub description: Option<String>,
    /// Query parameters schema.
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub parameters: Option<LexXrpcParameters>,
    /// Request body definition.
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub input: Option<LexXrpcBody>,
    /// Response body definition.
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub output: Option<LexXrpcBody>,
    /// Declared XRPC errors.
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub errors: Option<Vec<LexXrpcError>>,
}

/// `"subscription"` XRPC schema definition.
#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
pub struct LexXrpcSubscription {
    /// Human-readable description.
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub description: Option<String>,
    /// Query parameters schema.
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub parameters: Option<LexXrpcParameters>,
    /// Streamed message union/object payload.
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub message: Option<LexXrpcSubscriptionMessage>,
    /// Declared XRPC errors.
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub errors: Option<Vec<LexXrpcError>>,
}

/// `"params"` query parameter schema.
#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
pub struct LexXrpcParameters {
    /// Optional `"type": "params"` tag when serialized standalone.
    #[serde(rename = "type", default, skip_serializing_if = "Option::is_none")]
    pub kind: Option<String>,
    /// Human-readable description.
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub description: Option<String>,
    /// Required parameter names.
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub required: Option<Vec<String>>,
    /// Parameter property schemas.
    #[serde(default)]
    pub properties: BTreeMap<String, LexiconDefinition>,
}

/// Input or output body descriptor on an XRPC query or procedure.
#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
pub struct LexXrpcBody {
    /// Human-readable description.
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub description: Option<String>,
    /// MIME media type (e.g. `"application/json"` or `"*/*"`).
    pub encoding: String,
    /// Optional body JSON schema (`object`, `ref`, `union`, etc.).
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub schema: Option<Box<LexiconDefinition>>,
}

/// Event message payload descriptor on an XRPC subscription.
#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
pub struct LexXrpcSubscriptionMessage {
    /// Human-readable description.
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub description: Option<String>,
    /// Payload schema (usually a `union` or `object`).
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub schema: Option<Box<LexiconDefinition>>,
}

/// Declared XRPC error entry.
#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
pub struct LexXrpcError {
    /// Wire error identifier.
    pub name: String,
    /// Human-readable description.
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub description: Option<String>,
}

/// `"permission-set"` OAuth permission set definition.
#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
pub struct LexPermissionSet {
    /// Human-readable description.
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub description: Option<String>,
    /// Short display title.
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub title: Option<String>,
    /// Localized titles keyed by BCP-47 language tag.
    #[serde(
        rename = "title:lang",
        default,
        skip_serializing_if = "Option::is_none"
    )]
    pub title_lang: Option<BTreeMap<String, String>>,
    /// Extended description shown in consent prompts.
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub detail: Option<String>,
    /// Localized details keyed by BCP-47 language tag.
    #[serde(
        rename = "detail:lang",
        default,
        skip_serializing_if = "Option::is_none"
    )]
    pub detail_lang: Option<BTreeMap<String, String>>,
    /// Individual OAuth permissions granted by this set.
    #[serde(default)]
    pub permissions: Vec<LexPermission>,
}

/// Single permission entry inside a [`LexPermissionSet`].
#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
pub struct LexPermission {
    /// Discriminator (`"permission"`).
    #[serde(rename = "type", default, skip_serializing_if = "Option::is_none")]
    pub kind: Option<String>,
    /// Resource class (`"rpc"`, `"repo"`, `"blob"`, `"account"`, `"identity"`).
    pub resource: String,
    /// Target collection NSIDs (for `"repo"` permissions).
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub collection: Option<Vec<String>>,
    /// Allowed RPC actions (`"create"`, `"update"`, `"delete"`).
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub action: Option<Vec<String>>,
    /// Allowed LXMs (NSIDs) for `"rpc"` permissions.
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub lxm: Option<Vec<String>>,
    /// Audience (`"*"` or DID service ref).
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub aud: Option<String>,
    /// Whether audience inheritance is enabled.
    #[serde(
        rename = "inheritAud",
        default,
        skip_serializing_if = "Option::is_none"
    )]
    pub inherit_aud: Option<bool>,
    /// Allowed MIME types for `"blob"` permissions.
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub accept: Option<Vec<String>>,
    /// Account attribute (`"email"`, `"repo"`).
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub attr: Option<String>,
    /// Space type NSID (for `"space"` permissions).
    #[serde(rename = "spaceType", default, skip_serializing_if = "Option::is_none")]
    pub space_type: Option<String>,
    /// Space authority DID, `"self"`, or `"*"` (for `"space"` permissions).
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub authority: Option<String>,
    /// Space key or `"*"` (for `"space"` permissions).
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub skey: Option<String>,
    /// Space management verbs (`"create"`, `"update"`, `"delete"`).
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub manage: Option<Vec<String>>,
}

/// `"object"` schema.
#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
pub struct LexObject {
    /// Optional `"type": "object"` tag (present on `record.record` bodies).
    #[serde(rename = "type", default, skip_serializing_if = "Option::is_none")]
    pub kind: Option<String>,
    /// Human-readable description.
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub description: Option<String>,
    /// Required property names.
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub required: Option<Vec<String>>,
    /// Nullable property names.
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub nullable: Option<Vec<String>>,
    /// Object properties keyed by JSON wire field name.
    #[serde(default)]
    pub properties: BTreeMap<String, LexiconDefinition>,
}

/// `"array"` schema.
#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
pub struct LexArray {
    /// Human-readable description.
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub description: Option<String>,
    /// Schema for array elements.
    pub items: Box<LexiconDefinition>,
    /// Minimum item count.
    #[serde(rename = "minLength", default, skip_serializing_if = "Option::is_none")]
    pub min_length: Option<i64>,
    /// Maximum item count.
    #[serde(rename = "maxLength", default, skip_serializing_if = "Option::is_none")]
    pub max_length: Option<i64>,
}

/// `"string"` schema.
#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
pub struct LexString {
    /// Human-readable description.
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub description: Option<String>,
    /// Optional AT Protocol string format constraint.
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub format: Option<LexStringFormat>,
    /// Default string value.
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub default: Option<String>,
    /// Constant string value.
    #[serde(rename = "const", default, skip_serializing_if = "Option::is_none")]
    pub const_value: Option<String>,
    /// Closed enumeration of permitted string values.
    #[serde(rename = "enum", default, skip_serializing_if = "Option::is_none")]
    pub enum_values: Option<Vec<String>>,
    /// Open list of known/suggested string values.
    #[serde(
        rename = "knownValues",
        default,
        skip_serializing_if = "Option::is_none"
    )]
    pub known_values: Option<Vec<String>>,
    /// Minimum UTF-8 byte length.
    #[serde(rename = "minLength", default, skip_serializing_if = "Option::is_none")]
    pub min_length: Option<i64>,
    /// Maximum UTF-8 byte length.
    #[serde(rename = "maxLength", default, skip_serializing_if = "Option::is_none")]
    pub max_length: Option<i64>,
    /// Minimum Unicode extended grapheme cluster count.
    #[serde(
        rename = "minGraphemes",
        default,
        skip_serializing_if = "Option::is_none"
    )]
    pub min_graphemes: Option<i64>,
    /// Maximum Unicode extended grapheme cluster count.
    #[serde(
        rename = "maxGraphemes",
        default,
        skip_serializing_if = "Option::is_none"
    )]
    pub max_graphemes: Option<i64>,
}

/// `"integer"` schema.
#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
pub struct LexInteger {
    /// Human-readable description.
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub description: Option<String>,
    /// Default integer value.
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub default: Option<i64>,
    /// Constant integer value.
    #[serde(rename = "const", default, skip_serializing_if = "Option::is_none")]
    pub const_value: Option<i64>,
    /// Closed enumeration of permitted integer values.
    #[serde(rename = "enum", default, skip_serializing_if = "Option::is_none")]
    pub enum_values: Option<Vec<i64>>,
    /// Inclusive minimum bound.
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub minimum: Option<i64>,
    /// Inclusive maximum bound.
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub maximum: Option<i64>,
}

/// `"boolean"` schema.
#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
pub struct LexBoolean {
    /// Human-readable description.
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub description: Option<String>,
    /// Default boolean value.
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub default: Option<bool>,
    /// Constant boolean value.
    #[serde(rename = "const", default, skip_serializing_if = "Option::is_none")]
    pub const_value: Option<bool>,
}

/// `"bytes"` schema.
#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
pub struct LexBytes {
    /// Human-readable description.
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub description: Option<String>,
    /// Minimum byte length.
    #[serde(rename = "minLength", default, skip_serializing_if = "Option::is_none")]
    pub min_length: Option<i64>,
    /// Maximum byte length.
    #[serde(rename = "maxLength", default, skip_serializing_if = "Option::is_none")]
    pub max_length: Option<i64>,
}

/// `"blob"` schema.
#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
pub struct LexBlob {
    /// Human-readable description.
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub description: Option<String>,
    /// Allowed MIME patterns (e.g. `["image/*", "video/mp4"]`).
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub accept: Option<Vec<String>>,
    /// Maximum allowed blob byte size.
    #[serde(rename = "maxSize", default, skip_serializing_if = "Option::is_none")]
    pub max_size: Option<i64>,
}

/// `"cid-link"` schema.
#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
pub struct LexCidLink {
    /// Human-readable description.
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub description: Option<String>,
}

/// `"token"` nominal definition.
#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
pub struct LexToken {
    /// Human-readable description.
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub description: Option<String>,
}

/// `"unknown"` arbitrary ATProto object schema.
#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
pub struct LexUnknown {
    /// Human-readable description.
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub description: Option<String>,
    /// Unused extra default if any; preserved for round-trip fidelity.
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub default: Option<LexValue>,
}

/// `"null"` schema.
#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
pub struct LexNull {
    /// Human-readable description.
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub description: Option<String>,
}

/// `"ref"` schema reference (`#fragment` or `nsid#fragment`).
#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
pub struct LexRef {
    /// Human-readable description.
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub description: Option<String>,
    /// Reference string (`"#def"` or `"com.example.nsid#def"` or `"com.example.nsid"`).
    #[serde(rename = "ref")]
    pub target: String,
}

/// `"union"` open or closed schema union.
#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
pub struct LexRefUnion {
    /// Human-readable description.
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub description: Option<String>,
    /// Member schema references.
    #[serde(default)]
    pub refs: Vec<String>,
    /// When `true`, unknown `$type` values are rejected.
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub closed: Option<bool>,
}

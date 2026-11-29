use std::fmt;

use serde_json::Value as Json;

use crate::{
    audit_log::{PlcAuditLogVerifier, plc_timestamp_milliseconds},
    error::PlcError,
    operation::{PlcOperation, PlcOperationCodec},
    strict_json::PlcStrictJson,
};

/// Pagination cursor for `GET /export`.
#[derive(Debug, Clone, PartialEq, Eq)]
pub enum PlcExportCursor {
    /// Sequenced export cursor (`sequenced_op` format); `Sequence(0)` starts from the beginning.
    Sequence(u64),
    /// Legacy timestamp cursor (`YYYY-MM-DDTHH:mm:ss.sssZ`).
    Timestamp(String),
}

impl fmt::Display for PlcExportCursor {
    fn fmt(&self, f: &mut fmt::Formatter<'_>) -> fmt::Result {
        match self {
            Self::Sequence(seq) => write!(f, "{seq}"),
            Self::Timestamp(ts) => f.write_str(ts),
        }
    }
}

/// One line of a PLC directory export or `/export/stream`.
#[derive(Debug, Clone, PartialEq, Eq)]
pub struct PlcExportEntry {
    pub did: String,
    pub operation: PlcOperation,
    pub cid: String,
    pub created_at: String,
    pub sequence: Option<u64>,
    pub nullified: Option<bool>,
}

impl PlcExportEntry {
    /// Maximum encoded byte length of a single JSON-lines export record (64 KiB).
    pub const MAXIMUM_LINE_BYTES: usize = 64 * 1024;
    /// Default maximum number of entries decoded by [`Self::decode_json_lines`].
    pub const MAXIMUM_ENTRIES: usize = PlcAuditLogVerifier::MAXIMUM_ENTRIES;

    /// Cursor that continues an export immediately after this entry.
    pub fn cursor(&self) -> PlcExportCursor {
        match self.sequence {
            Some(seq) => PlcExportCursor::Sequence(seq),
            None => PlcExportCursor::Timestamp(self.created_at.clone()),
        }
    }

    /// Decodes one JSON line and verifies its timestamp, DID, and CID against its operation.
    pub fn from_json_line(data: &[u8]) -> Result<Self, PlcError> {
        if data.is_empty() || data.len() > Self::MAXIMUM_LINE_BYTES {
            return Err(PlcError::malformed("PLC export line exceeds its bound"));
        }
        PlcStrictJson::validate(data)?;

        let raw: Json = serde_json::from_slice(data)
            .map_err(|_| PlcError::malformed("PLC export entry is malformed"))?;
        let Some(obj) = raw.as_object() else {
            return Err(PlcError::malformed("PLC export entry is malformed"));
        };
        let Some(did) = obj.get("did").and_then(Json::as_str) else {
            return Err(PlcError::malformed("PLC export entry is malformed"));
        };
        let Some(cid) = obj.get("cid").and_then(Json::as_str) else {
            return Err(PlcError::malformed("PLC export entry is malformed"));
        };
        let Some(created_at) = obj.get("createdAt").and_then(Json::as_str) else {
            return Err(PlcError::malformed("PLC export entry is malformed"));
        };
        let Some(op_val) = obj.get("operation") else {
            return Err(PlcError::malformed("PLC export entry is malformed"));
        };
        let sequence = match obj.get("seq") {
            None | Some(Json::Null) => None,
            Some(val) => Some(
                val.as_u64()
                    .ok_or_else(|| PlcError::malformed("PLC export entry is malformed"))?,
            ),
        };
        let nullified = match obj.get("nullified") {
            None | Some(Json::Null) => None,
            Some(val) => Some(
                val.as_bool()
                    .ok_or_else(|| PlcError::malformed("PLC export entry is malformed"))?,
            ),
        };
        let kind = match obj.get("type") {
            None | Some(Json::Null) => None,
            Some(val) => Some(
                val.as_str()
                    .ok_or_else(|| PlcError::malformed("PLC export entry is malformed"))?,
            ),
        };

        PlcOperationCodec::validate_canonical_did(did)?;
        if plc_timestamp_milliseconds(created_at).is_none() {
            return Err(PlcError::malformed(
                "PLC export entry createdAt is malformed",
            ));
        }
        if kind.is_some_and(|kind| kind != "sequenced_op") {
            return Err(PlcError::malformed("PLC export entry type is unsupported"));
        }
        let operation = PlcOperationCodec::decode_signed_json_value(op_val)?;
        let computed = operation.cid_string()?;
        if computed != cid {
            return Err(PlcError::unauthorized(
                "PLC export operation CID is invalid",
            ));
        }

        Ok(Self {
            did: did.to_owned(),
            operation,
            cid: cid.to_owned(),
            created_at: created_at.to_owned(),
            sequence,
            nullified,
        })
    }

    /// Decodes a JSON-lines export payload, skipping blank lines, up to [`Self::MAXIMUM_ENTRIES`].
    pub fn decode_json_lines(data: &[u8]) -> Result<Vec<Self>, PlcError> {
        Self::decode_json_lines_bounded(data, Self::MAXIMUM_ENTRIES)
    }

    /// Decodes a JSON-lines export payload, skipping blank lines, enforcing an explicit entry cap.
    pub fn decode_json_lines_bounded(
        data: &[u8],
        max_entries: usize,
    ) -> Result<Vec<Self>, PlcError> {
        let mut entries = Vec::new();
        for line in data.split(|&b| b == b'\n') {
            if line.len() > Self::MAXIMUM_LINE_BYTES {
                return Err(PlcError::malformed("PLC export line exceeds its bound"));
            }
            let trimmed = trim_ascii_whitespace(line);
            if trimmed.is_empty() {
                continue;
            }
            if entries.len() >= max_entries {
                return Err(PlcError::malformed(
                    "PLC export response exceeded entry limit",
                ));
            }
            entries.push(Self::from_json_line(trimmed)?);
        }
        Ok(entries)
    }
}

fn trim_ascii_whitespace(mut bytes: &[u8]) -> &[u8] {
    while let Some((&first, rest)) = bytes.split_first() {
        if first.is_ascii_whitespace() {
            bytes = rest;
        } else {
            break;
        }
    }
    while let Some((&last, rest)) = bytes.split_last() {
        if last.is_ascii_whitespace() {
            bytes = rest;
        } else {
            break;
        }
    }
    bytes
}

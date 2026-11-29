//! Columnar Jetstream v2 segment blocks and `.jss0` archive segment reader.

#[cfg(not(target_arch = "wasm32"))]
use std::fs::File;
#[cfg(not(target_arch = "wasm32"))]
use std::io::{Read, Seek, SeekFrom};
#[cfg(not(target_arch = "wasm32"))]
use std::path::Path;

use petrel_api::generated::com::atproto::sync::subscribe_repos;
use petrel_core::{Value, dagcbor, to_json};
use petrel_firehose::RelayRepoAction;

use crate::event::{
    JetstreamAccountEvent, JetstreamCommitEvent, JetstreamEvent, JetstreamIdentityEvent,
    JetstreamSyncEvent,
};
#[cfg(not(target_arch = "wasm32"))]
use crate::http::DEFAULT_MAX_SEGMENT_BYTES;
use crate::zstd::{DEFAULT_MAX_STANDALONE_BYTES, JetstreamZstd, JetstreamZstdError};

const MAX_EVENT_COUNT: usize = 262_144;
const JSS_MAGIC: [u8; 4] = *b"jss0";
const JSS_HEADER_LEN: usize = 256;
/// Maximum allowed on-disk compressed byte length for one `.jss0` segment block
/// (16 MiB uncompressed ceiling + 64 KiB zstd framing overhead).
pub const MAX_COMPRESSED_BLOCK_BYTES: usize = DEFAULT_MAX_STANDALONE_BYTES + 64 * 1024;

/// One decoded columnar row from a Jetstream v2 segment block.
#[derive(Debug, Clone, PartialEq, Eq)]
pub struct SegmentEvent {
    pub seq: i64,
    pub witnessed_at_us: i64,
    pub indexed_at_us: i64,
    /// Kind byte `1..=7` (`1=Create`, `2=Update`, `3=Delete`, `4=Identity`, `5=Account`, `6=Sync`, `7=CreateResync`).
    pub kind: u8,
    pub collection: String,
    pub did: String,
    pub rkey: String,
    pub rev: String,
    /// Raw DAG-CBOR payload (empty when `event_len == 0`).
    pub payload: Vec<u8>,
}

impl SegmentEvent {
    /// Display timestamp in Unix microseconds (`indexed_at_us` if non-zero, else `witnessed_at_us`).
    pub const fn time_us(&self) -> i64 {
        if self.indexed_at_us != 0 {
            self.indexed_at_us
        } else {
            self.witnessed_at_us
        }
    }

    /// Converts this raw segment row into a [`JetstreamEvent`]. Returns `None` if `kind` is not `1..=7`.
    pub fn to_jetstream_event(&self) -> Option<JetstreamEvent> {
        let time_us = self.time_us();
        match self.kind {
            1 | 7 => Some(JetstreamEvent::Commit(JetstreamCommitEvent {
                seq: self.seq,
                did: self.did.clone(),
                time_us,
                rev: self.rev.clone(),
                operation: RelayRepoAction::Create,
                collection: self.collection.clone(),
                rkey: self.rkey.clone(),
                cid: None,
                record_json: decode_payload_json(&self.payload),
            })),
            2 => Some(JetstreamEvent::Commit(JetstreamCommitEvent {
                seq: self.seq,
                did: self.did.clone(),
                time_us,
                rev: self.rev.clone(),
                operation: RelayRepoAction::Update,
                collection: self.collection.clone(),
                rkey: self.rkey.clone(),
                cid: None,
                record_json: decode_payload_json(&self.payload),
            })),
            3 => Some(JetstreamEvent::Commit(JetstreamCommitEvent {
                seq: self.seq,
                did: self.did.clone(),
                time_us,
                rev: self.rev.clone(),
                operation: RelayRepoAction::Delete,
                collection: self.collection.clone(),
                rkey: self.rkey.clone(),
                cid: None,
                record_json: None,
            })),
            4 => Some(JetstreamEvent::Identity(JetstreamIdentityEvent {
                seq: self.seq,
                did: self.did.clone(),
                time_us,
                identity: decode_payload_detail::<subscribe_repos::Identity>(&self.payload),
            })),
            5 => Some(JetstreamEvent::Account(JetstreamAccountEvent {
                seq: self.seq,
                did: self.did.clone(),
                time_us,
                account: decode_payload_detail::<subscribe_repos::Account>(&self.payload),
            })),
            6 => Some(JetstreamEvent::Sync(JetstreamSyncEvent {
                seq: self.seq,
                did: self.did.clone(),
                time_us,
                sync: decode_payload_detail::<subscribe_repos::Sync>(&self.payload),
            })),
            _ => None,
        }
    }
}

fn decode_payload_json(data: &[u8]) -> Option<Vec<u8>> {
    if data.is_empty() {
        return None;
    }
    let value: Value = dagcbor::decode_with(data, dagcbor::Limits::REPOSITORY_BLOCK).ok()?;
    to_json(&value).ok()
}

fn decode_payload_detail<T: serde::de::DeserializeOwned>(data: &[u8]) -> Option<T> {
    let json = decode_payload_json(data)?;
    serde_json::from_slice(&json).ok()
}

/// Errors produced while decoding segment blocks or `.jss0` segment files.
#[derive(Debug, Clone, PartialEq, Eq, thiserror::Error)]
pub enum SegmentBlockError {
    #[error("segment data truncated")]
    Truncated,
    #[error("invalid segment header: {0}")]
    InvalidHeader(String),
    #[error("segment archive not sealed (zero checksum)")]
    NotSealed,
    #[error("unsupported segment version: {0}")]
    UnsupportedVersion(u16),
    #[error("bad segment magic bytes")]
    BadMagic,
    #[error("compressed segment block size {len} exceeds maximum {limit}")]
    BlockTooLarge { len: u64, limit: usize },
    #[error("segment checksum mismatch: expected {expected}, actual {actual}")]
    ChecksumMismatch { expected: String, actual: String },
    #[error(transparent)]
    Zstd(#[from] JetstreamZstdError),
    #[error("I/O error: {0}")]
    Io(String),
}

/// Decodes columnar Jetstream v2 segment blocks.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub struct SegmentBlockDecoder;

impl SegmentBlockDecoder {
    /// Decompresses one standalone zstd frame and decodes its columnar events.
    pub fn decode_frame(frame: &[u8]) -> Result<Vec<SegmentEvent>, SegmentBlockError> {
        let uncompressed = JetstreamZstd::decompress(frame)?;
        Self::decode_uncompressed(&uncompressed)
    }

    /// Decompresses one standalone zstd frame with an explicit decompressed byte limit and
    /// decodes its columnar events.
    pub fn decode_frame_with_limit(
        frame: &[u8],
        max_decompressed_bytes: usize,
    ) -> Result<Vec<SegmentEvent>, SegmentBlockError> {
        let uncompressed = JetstreamZstd::decompress_with_limit(frame, max_decompressed_bytes)?;
        Self::decode_uncompressed(&uncompressed)
    }

    /// Decodes uncompressed columnar block bytes.
    #[allow(clippy::too_many_lines)]
    pub fn decode_uncompressed(data: &[u8]) -> Result<Vec<SegmentEvent>, SegmentBlockError> {
        if data.len() < 4 {
            return Err(SegmentBlockError::Truncated);
        }
        let event_count = u32::from_le_bytes([data[0], data[1], data[2], data[3]]) as usize;
        if event_count > MAX_EVENT_COUNT {
            return Err(SegmentBlockError::InvalidHeader(format!(
                "event_count {event_count} exceeds maximum {MAX_EVENT_COUNT}"
            )));
        }
        if event_count == 0 {
            if data.len() != 4 {
                return Err(SegmentBlockError::InvalidHeader(
                    "trailing bytes after zero-event block".to_owned(),
                ));
            }
            return Ok(Vec::new());
        }

        let n = event_count;
        let fixed_total = 4 + 34 * n;
        if data.len() < fixed_total {
            return Err(SegmentBlockError::Truncated);
        }

        let seq_off = 4;
        let witnessed_off = seq_off + 8 * n;
        let indexed_off = witnessed_off + 8 * n;
        let kind_off = indexed_off + 8 * n;
        let col_len_off = kind_off + n;
        let did_len_off = col_len_off + n;
        let rkey_len_off = did_len_off + 2 * n;
        let rev_len_off = rkey_len_off + n;
        let event_len_off = rev_len_off + n;

        let mut total_col = 0usize;
        let mut total_did = 0usize;
        let mut total_rkey = 0usize;
        let mut total_rev = 0usize;
        let mut total_payload = 0usize;

        for i in 0..n {
            let kind = data[kind_off + i];
            if !(1..=7).contains(&kind) {
                return Err(SegmentBlockError::InvalidHeader(format!(
                    "invalid event kind: {kind}"
                )));
            }
            total_col = total_col
                .checked_add(usize::from(data[col_len_off + i]))
                .ok_or(SegmentBlockError::Truncated)?;
            total_did = total_did
                .checked_add(usize::from(u16::from_le_bytes([
                    data[did_len_off + 2 * i],
                    data[did_len_off + 2 * i + 1],
                ])))
                .ok_or(SegmentBlockError::Truncated)?;
            total_rkey = total_rkey
                .checked_add(usize::from(data[rkey_len_off + i]))
                .ok_or(SegmentBlockError::Truncated)?;
            total_rev = total_rev
                .checked_add(usize::from(data[rev_len_off + i]))
                .ok_or(SegmentBlockError::Truncated)?;
            let plen = usize::try_from(u32::from_le_bytes([
                data[event_len_off + 4 * i],
                data[event_len_off + 4 * i + 1],
                data[event_len_off + 4 * i + 2],
                data[event_len_off + 4 * i + 3],
            ]))
            .map_err(|_| SegmentBlockError::Truncated)?;
            total_payload = total_payload
                .checked_add(plen)
                .ok_or(SegmentBlockError::Truncated)?;
        }

        let expected_total = [total_col, total_did, total_rkey, total_rev, total_payload]
            .into_iter()
            .try_fold(fixed_total, usize::checked_add)
            .ok_or(SegmentBlockError::Truncated)?;
        if data.len() < expected_total {
            return Err(SegmentBlockError::Truncated);
        }
        if data.len() != expected_total {
            return Err(SegmentBlockError::InvalidHeader(format!(
                "trailing bytes after var region: expected {expected_total}, got {}",
                data.len()
            )));
        }

        let mut cur_col = fixed_total;
        let mut cur_did = cur_col + total_col;
        let mut cur_rkey = cur_did + total_did;
        let mut cur_rev = cur_rkey + total_rkey;
        let mut cur_payload = cur_rev + total_rev;

        let mut events = Vec::with_capacity(n);
        for i in 0..n {
            let seq = read_i64_le(data, seq_off + 8 * i);
            let witnessed_at_us = read_i64_le(data, witnessed_off + 8 * i);
            let indexed_at_us = read_i64_le(data, indexed_off + 8 * i);
            let kind = data[kind_off + i];

            let col_len = usize::from(data[col_len_off + i]);
            let did_len = usize::from(u16::from_le_bytes([
                data[did_len_off + 2 * i],
                data[did_len_off + 2 * i + 1],
            ]));
            let rkey_len = usize::from(data[rkey_len_off + i]);
            let rev_len = usize::from(data[rev_len_off + i]);
            let event_len = u32::from_le_bytes([
                data[event_len_off + 4 * i],
                data[event_len_off + 4 * i + 1],
                data[event_len_off + 4 * i + 2],
                data[event_len_off + 4 * i + 3],
            ]) as usize;

            let collection =
                String::from_utf8_lossy(&data[cur_col..cur_col + col_len]).into_owned();
            cur_col += col_len;

            let did = String::from_utf8_lossy(&data[cur_did..cur_did + did_len]).into_owned();
            cur_did += did_len;

            let rkey = String::from_utf8_lossy(&data[cur_rkey..cur_rkey + rkey_len]).into_owned();
            cur_rkey += rkey_len;

            let rev = String::from_utf8_lossy(&data[cur_rev..cur_rev + rev_len]).into_owned();
            cur_rev += rev_len;

            let payload = if event_len > 0 {
                let slice = data[cur_payload..cur_payload + event_len].to_vec();
                cur_payload += event_len;
                slice
            } else {
                Vec::new()
            };

            events.push(SegmentEvent {
                seq,
                witnessed_at_us,
                indexed_at_us,
                kind,
                collection,
                did,
                rkey,
                rev,
                payload,
            });
        }

        Ok(events)
    }
}

fn read_i64_le(data: &[u8], off: usize) -> i64 {
    i64::from_le_bytes([
        data[off],
        data[off + 1],
        data[off + 2],
        data[off + 3],
        data[off + 4],
        data[off + 5],
        data[off + 6],
        data[off + 7],
    ])
}

/// Computes the `.jss0` v1 XXH3-64 checksum (seed 0) over `header[12..256] || footer`.
pub fn compute_jss_checksum(header_tail: &[u8; JSS_HEADER_LEN - 12], footer: &[u8]) -> u64 {
    let mut hasher = Xxh3Long::new();
    hasher.update(header_tail);
    hasher.update(footer);
    hasher.finish()
}

fn verify_hex_checksum(actual: u64, expected: &str) -> Result<(), SegmentBlockError> {
    let actual_hex = format!("{actual:016x}");
    if expected.len() == 16 && expected.eq_ignore_ascii_case(&actual_hex) {
        Ok(())
    } else {
        Err(SegmentBlockError::ChecksumMismatch {
            expected: expected.to_owned(),
            actual: actual_hex,
        })
    }
}

fn parse_jss_header(header: &[u8]) -> Result<(u64, usize, usize), SegmentBlockError> {
    if header.len() != JSS_HEADER_LEN {
        return Err(SegmentBlockError::Truncated);
    }
    if header[0..4] != JSS_MAGIC {
        return Err(SegmentBlockError::BadMagic);
    }
    let checksum = u64::from_le_bytes(header[4..12].try_into().unwrap_or([0; 8]));
    if checksum == 0 {
        return Err(SegmentBlockError::NotSealed);
    }
    let version = u16::from_le_bytes([header[12], header[13]]);
    if version != 1 {
        return Err(SegmentBlockError::UnsupportedVersion(version));
    }
    let block_count = u32::from_le_bytes([header[14], header[15], header[16], header[17]]) as usize;
    let footer_offset = u64::from_le_bytes(header[58..66].try_into().unwrap_or([0; 8]));
    if footer_offset < JSS_HEADER_LEN as u64 {
        return Err(SegmentBlockError::InvalidHeader(format!(
            "footer_offset {footer_offset} < {JSS_HEADER_LEN}"
        )));
    }
    let footer_offset = usize::try_from(footer_offset).map_err(|_| SegmentBlockError::Truncated)?;
    Ok((checksum, block_count, footer_offset))
}

/// Sequential `.jss0` archive reader over an in-memory byte slice (native and `wasm32`).
#[derive(Debug, Clone)]
pub struct SegmentBytesReader<'a> {
    pub block_count: usize,
    /// Verified 64-bit XXH3 checksum from the `.jss0` header.
    pub checksum: u64,
    data: &'a [u8],
    footer_offset: usize,
    offset: usize,
}

impl<'a> SegmentBytesReader<'a> {
    /// Parses a `.jss0` segment header, verifies its XXH3-64 checksum over
    /// `header[12..256] || footer`, and prepares sequential block iteration.
    pub fn new(data: &'a [u8]) -> Result<Self, SegmentBlockError> {
        if data.len() < JSS_HEADER_LEN {
            return Err(SegmentBlockError::Truncated);
        }
        let (checksum, block_count, footer_offset) = parse_jss_header(&data[..JSS_HEADER_LEN])?;
        if footer_offset > data.len() {
            return Err(SegmentBlockError::Truncated);
        }
        let header_tail: &[u8; JSS_HEADER_LEN - 12] = data[12..JSS_HEADER_LEN]
            .try_into()
            .map_err(|_| SegmentBlockError::Truncated)?;
        let actual = compute_jss_checksum(header_tail, &data[footer_offset..]);
        if actual != checksum {
            return Err(SegmentBlockError::ChecksumMismatch {
                expected: format!("{checksum:016x}"),
                actual: format!("{actual:016x}"),
            });
        }
        Ok(Self {
            block_count,
            checksum,
            data,
            footer_offset,
            offset: JSS_HEADER_LEN,
        })
    }

    /// Lowercase 16-hex-character representation of the verified `.jss0` checksum.
    pub fn checksum_hex(&self) -> String {
        format!("{:016x}", self.checksum)
    }

    /// Verifies that this segment's verified header checksum matches an expected 16-char hex
    /// digest (such as [`crate::http::SnapshotPlanSegment::checksum`]).
    pub fn verify_checksum_hex(&self, expected: &str) -> Result<(), SegmentBlockError> {
        verify_hex_checksum(self.checksum, expected)
    }

    /// Reads and decodes the next zstd-compressed block (`None` at `footer_offset`).
    pub fn next_block(&mut self) -> Result<Option<Vec<SegmentEvent>>, SegmentBlockError> {
        if self.offset >= self.footer_offset {
            return Ok(None);
        }
        if self.offset + 8 > self.footer_offset {
            return Err(SegmentBlockError::Truncated);
        }
        let len_u64 = u64::from_le_bytes(
            self.data[self.offset..self.offset + 8]
                .try_into()
                .unwrap_or([0; 8]),
        );
        if len_u64 > MAX_COMPRESSED_BLOCK_BYTES as u64 {
            return Err(SegmentBlockError::BlockTooLarge {
                len: len_u64,
                limit: MAX_COMPRESSED_BLOCK_BYTES,
            });
        }
        let compressed_len = usize::try_from(len_u64).map_err(|_| SegmentBlockError::Truncated)?;
        let end = self
            .offset
            .checked_add(8)
            .and_then(|s| s.checked_add(compressed_len))
            .ok_or(SegmentBlockError::Truncated)?;
        if end > self.footer_offset {
            return Err(SegmentBlockError::Truncated);
        }
        let frame = &self.data[self.offset + 8..end];
        self.offset = end;
        SegmentBlockDecoder::decode_frame(frame).map(Some)
    }
}

/// Sequential `.jss0` archive segment file reader (native targets).
#[cfg(not(target_arch = "wasm32"))]
#[derive(Debug)]
pub struct SegmentFileReader {
    pub block_count: usize,
    /// Verified 64-bit XXH3 checksum from the `.jss0` header.
    pub checksum: u64,
    file: File,
    footer_offset: u64,
    offset: u64,
}

#[cfg(not(target_arch = "wasm32"))]
impl SegmentFileReader {
    /// Opens a `.jss0` file, validates its 256-byte header, and verifies its XXH3-64 checksum
    /// over `header[12..256] || footer`.
    pub fn open(path: impl AsRef<Path>) -> Result<Self, SegmentBlockError> {
        let mut file = File::open(path).map_err(|e| SegmentBlockError::Io(e.to_string()))?;
        let file_len = file
            .metadata()
            .map_err(|e| SegmentBlockError::Io(e.to_string()))?
            .len();
        let mut header = [0_u8; JSS_HEADER_LEN];
        file.read_exact(&mut header)
            .map_err(|_| SegmentBlockError::Truncated)?;
        let (checksum, block_count, footer_offset) = parse_jss_header(&header)?;
        let footer_offset_u64 = footer_offset as u64;
        if footer_offset_u64 > file_len {
            return Err(SegmentBlockError::Truncated);
        }
        let footer_len = file_len - footer_offset_u64;
        if footer_len > DEFAULT_MAX_SEGMENT_BYTES {
            return Err(SegmentBlockError::InvalidHeader(format!(
                "segment footer size {footer_len} exceeds limit {DEFAULT_MAX_SEGMENT_BYTES}"
            )));
        }

        let mut hasher = Xxh3Long::new();
        hasher.update(&header[12..JSS_HEADER_LEN]);
        file.seek(SeekFrom::Start(footer_offset_u64))
            .map_err(|e| SegmentBlockError::Io(e.to_string()))?;
        let mut footer_reader = file.by_ref().take(DEFAULT_MAX_SEGMENT_BYTES + 1);
        let mut buf = [0_u8; 16 * 1024];
        let mut total_footer_read = 0_u64;
        loop {
            let n = footer_reader
                .read(&mut buf)
                .map_err(|e| SegmentBlockError::Io(e.to_string()))?;
            if n == 0 {
                break;
            }
            total_footer_read = total_footer_read.saturating_add(n as u64);
            if total_footer_read > DEFAULT_MAX_SEGMENT_BYTES {
                return Err(SegmentBlockError::InvalidHeader(format!(
                    "segment footer exceeded limit {DEFAULT_MAX_SEGMENT_BYTES}"
                )));
            }
            hasher.update(&buf[..n]);
        }
        let actual = hasher.finish();
        if actual != checksum {
            return Err(SegmentBlockError::ChecksumMismatch {
                expected: format!("{checksum:016x}"),
                actual: format!("{actual:016x}"),
            });
        }

        Ok(Self {
            block_count,
            checksum,
            file,
            footer_offset: footer_offset_u64,
            offset: JSS_HEADER_LEN as u64,
        })
    }

    /// Lowercase 16-hex-character representation of the verified `.jss0` checksum.
    pub fn checksum_hex(&self) -> String {
        format!("{:016x}", self.checksum)
    }

    /// Verifies that this segment's verified header checksum matches an expected 16-char hex
    /// digest (such as [`crate::http::SnapshotPlanSegment::checksum`]).
    pub fn verify_checksum_hex(&self, expected: &str) -> Result<(), SegmentBlockError> {
        verify_hex_checksum(self.checksum, expected)
    }

    /// Reads and decodes the next zstd-compressed block (`None` at `footer_offset`).
    pub fn next_block(&mut self) -> Result<Option<Vec<SegmentEvent>>, SegmentBlockError> {
        if self.offset >= self.footer_offset {
            return Ok(None);
        }
        if self.offset + 8 > self.footer_offset {
            return Err(SegmentBlockError::Truncated);
        }
        let file_len = self
            .file
            .metadata()
            .map_err(|e| SegmentBlockError::Io(e.to_string()))?
            .len();
        self.file
            .seek(SeekFrom::Start(self.offset))
            .map_err(|e| SegmentBlockError::Io(e.to_string()))?;
        let mut len_buf = [0_u8; 8];
        self.file
            .read_exact(&mut len_buf)
            .map_err(|_| SegmentBlockError::Truncated)?;
        let compressed_len = u64::from_le_bytes(len_buf);
        if compressed_len > MAX_COMPRESSED_BLOCK_BYTES as u64 {
            return Err(SegmentBlockError::BlockTooLarge {
                len: compressed_len,
                limit: MAX_COMPRESSED_BLOCK_BYTES,
            });
        }
        let end = self
            .offset
            .checked_add(8)
            .and_then(|s| s.checked_add(compressed_len))
            .ok_or(SegmentBlockError::Truncated)?;
        if end > self.footer_offset || end > file_len {
            return Err(SegmentBlockError::Truncated);
        }
        let len_usize =
            usize::try_from(compressed_len).map_err(|_| SegmentBlockError::Truncated)?;
        let mut frame = Vec::with_capacity(len_usize.min(64 * 1024));
        let read_bytes = self
            .file
            .by_ref()
            .take(compressed_len)
            .read_to_end(&mut frame)
            .map_err(|_| SegmentBlockError::Truncated)?;
        if u64::try_from(read_bytes).ok() != Some(compressed_len) {
            return Err(SegmentBlockError::Truncated);
        }
        self.offset = end;
        SegmentBlockDecoder::decode_frame(&frame).map(Some)
    }
}

/// Safe, streaming XXH3-64 (seed 0) hasher for inputs of at least 241 bytes
/// (`.jss0` checksums always hash 244 header bytes plus the footer).
struct Xxh3Long {
    acc: [u64; 8],
    pending: [u8; 1024],
    pending_len: usize,
    prev_tail: [u8; 64],
    total_len: u64,
}

impl Xxh3Long {
    const PRIME32_1: u64 = 0x9E37_79B1;
    const PRIME32_2: u64 = 0x85EB_CA77;
    const PRIME32_3: u64 = 0xC2B2_AE3D;
    const PRIME64_1: u64 = 0x9E37_79B1_85EB_CA87;
    const PRIME64_2: u64 = 0xC2B2_AE3D_27D4_EB4F;
    const PRIME64_3: u64 = 0x1656_67B1_9E37_79F9;
    const PRIME64_4: u64 = 0x85EB_CA77_C2B2_AE63;
    const PRIME64_5: u64 = 0x27D4_EB2F_1656_67C5;
    const PRIME_MX1: u64 = 0x1656_6791_9E37_79F9;

    const DEFAULT_SECRET: [u8; 192] = [
        0xb8, 0xfe, 0x6c, 0x39, 0x23, 0xa4, 0x4b, 0xbe, 0x7c, 0x01, 0x81, 0x2c, 0xf7, 0x21, 0xad,
        0x1c, 0xde, 0xd4, 0x6d, 0xe9, 0x83, 0x90, 0x97, 0xdb, 0x72, 0x40, 0xa4, 0xa4, 0xb7, 0xb3,
        0x67, 0x1f, 0xcb, 0x79, 0xe6, 0x4e, 0xcc, 0xc0, 0xe5, 0x78, 0x82, 0x5a, 0xd0, 0x7d, 0xcc,
        0xff, 0x72, 0x21, 0xb8, 0x08, 0x46, 0x74, 0xf7, 0x43, 0x24, 0x8e, 0xe0, 0x35, 0x90, 0xe6,
        0x81, 0x3a, 0x26, 0x4c, 0x3c, 0x28, 0x52, 0xbb, 0x91, 0xc3, 0x00, 0xcb, 0x88, 0xd0, 0x65,
        0x8b, 0x1b, 0x53, 0x2e, 0xa3, 0x71, 0x64, 0x48, 0x97, 0xa2, 0x0d, 0xf9, 0x4e, 0x38, 0x19,
        0xef, 0x46, 0xa9, 0xde, 0xac, 0xd8, 0xa8, 0xfa, 0x76, 0x3f, 0xe3, 0x9c, 0x34, 0x3f, 0xf9,
        0xdc, 0xbb, 0xc7, 0xc7, 0x0b, 0x4f, 0x1d, 0x8a, 0x51, 0xe0, 0x4b, 0xcd, 0xb4, 0x59, 0x31,
        0xc8, 0x9f, 0x7e, 0xc9, 0xd9, 0x78, 0x73, 0x64, 0xea, 0xc5, 0xac, 0x83, 0x34, 0xd3, 0xeb,
        0xc3, 0xc5, 0x81, 0xa0, 0xff, 0xfa, 0x13, 0x63, 0xeb, 0x17, 0x0d, 0xdd, 0x51, 0xb7, 0xf0,
        0xda, 0x49, 0xd3, 0x16, 0x55, 0x26, 0x29, 0xd4, 0x68, 0x9e, 0x2b, 0x16, 0xbe, 0x58, 0x7d,
        0x47, 0xa1, 0xfc, 0x8f, 0xf8, 0xb8, 0xd1, 0x7a, 0xd0, 0x31, 0xce, 0x45, 0xcb, 0x3a, 0x8f,
        0x95, 0x16, 0x04, 0x28, 0xaf, 0xd7, 0xfb, 0xca, 0xbb, 0x4b, 0x40, 0x7e,
    ];

    fn new() -> Self {
        Self {
            acc: [
                Self::PRIME32_3,
                Self::PRIME64_1,
                Self::PRIME64_2,
                Self::PRIME64_3,
                Self::PRIME64_4,
                Self::PRIME32_2,
                Self::PRIME64_5,
                Self::PRIME32_1,
            ],
            pending: [0; 1024],
            pending_len: 0,
            prev_tail: [0; 64],
            total_len: 0,
        }
    }

    fn update(&mut self, mut chunk: &[u8]) {
        if chunk.is_empty() {
            return;
        }
        self.total_len = self.total_len.wrapping_add(chunk.len() as u64);
        if self.pending_len == 1024 {
            self.consume_full_block();
        }
        while !chunk.is_empty() {
            let take = chunk.len().min(1024 - self.pending_len);
            self.pending[self.pending_len..self.pending_len + take].copy_from_slice(&chunk[..take]);
            self.pending_len += take;
            chunk = &chunk[take..];
            if self.pending_len == 1024 && !chunk.is_empty() {
                self.consume_full_block();
            }
        }
    }

    fn consume_full_block(&mut self) {
        for stripe_idx in 0..16 {
            Self::accumulate_stripe(
                &mut self.acc,
                &self.pending[stripe_idx * 64..(stripe_idx + 1) * 64],
                &Self::DEFAULT_SECRET[stripe_idx * 8..stripe_idx * 8 + 64],
            );
        }
        Self::round_scramble(&mut self.acc, &Self::DEFAULT_SECRET[128..192]);
        self.prev_tail.copy_from_slice(&self.pending[960..1024]);
        self.pending_len = 0;
    }

    fn finish(mut self) -> u64 {
        debug_assert!(self.total_len >= 241 && self.pending_len >= 1);
        let full_stripes = (self.pending_len - 1) / 64;
        for stripe_idx in 0..full_stripes {
            Self::accumulate_stripe(
                &mut self.acc,
                &self.pending[stripe_idx * 64..(stripe_idx + 1) * 64],
                &Self::DEFAULT_SECRET[stripe_idx * 8..stripe_idx * 8 + 64],
            );
        }

        let mut last_stripe = [0_u8; 64];
        if self.pending_len >= 64 {
            last_stripe.copy_from_slice(&self.pending[self.pending_len - 64..self.pending_len]);
        } else {
            let from_prev = 64 - self.pending_len;
            last_stripe[..from_prev].copy_from_slice(&self.prev_tail[64 - from_prev..]);
            last_stripe[from_prev..].copy_from_slice(&self.pending[..self.pending_len]);
        }
        Self::accumulate_stripe(&mut self.acc, &last_stripe, &Self::DEFAULT_SECRET[121..185]);

        let mut result = self.total_len.wrapping_mul(Self::PRIME64_1);
        let final_secret = &Self::DEFAULT_SECRET[11..75];
        for i in 0..4 {
            let sa = Self::read_u64_le(final_secret, i * 16);
            let sb = Self::read_u64_le(final_secret, i * 16 + 8);
            let prod =
                u128::from(self.acc[i * 2] ^ sa).wrapping_mul(u128::from(self.acc[i * 2 + 1] ^ sb));
            let bytes = prod.to_le_bytes();
            let lo = u64::from_le_bytes([
                bytes[0], bytes[1], bytes[2], bytes[3], bytes[4], bytes[5], bytes[6], bytes[7],
            ]);
            let hi = u64::from_le_bytes([
                bytes[8], bytes[9], bytes[10], bytes[11], bytes[12], bytes[13], bytes[14],
                bytes[15],
            ]);
            result = result.wrapping_add(lo ^ hi);
        }
        Self::avalanche(result)
    }

    fn accumulate_stripe(acc: &mut [u64; 8], stripe: &[u8], secret: &[u8]) {
        for i in 0..8 {
            let data_val = Self::read_u64_le(stripe, i * 8);
            let secret_val = Self::read_u64_le(secret, i * 8);
            let data_key = data_val ^ secret_val;
            acc[i ^ 1] = acc[i ^ 1].wrapping_add(data_val);
            let lo = data_key & 0xffff_ffff;
            let hi = data_key >> 32;
            acc[i] = acc[i].wrapping_add(lo.wrapping_mul(hi));
        }
    }

    fn round_scramble(acc: &mut [u64; 8], secret_end: &[u8]) {
        for (i, slot) in acc.iter_mut().enumerate() {
            let s = Self::read_u64_le(secret_end, i * 8);
            *slot ^= *slot >> 47;
            *slot ^= s;
            *slot = slot.wrapping_mul(Self::PRIME32_1);
        }
    }

    fn avalanche(mut x: u64) -> u64 {
        x ^= x >> 37;
        x = x.wrapping_mul(Self::PRIME_MX1);
        x ^= x >> 32;
        x
    }

    fn read_u64_le(slice: &[u8], offset: usize) -> u64 {
        u64::from_le_bytes([
            slice[offset],
            slice[offset + 1],
            slice[offset + 2],
            slice[offset + 3],
            slice[offset + 4],
            slice[offset + 5],
            slice[offset + 6],
            slice[offset + 7],
        ])
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    fn gen_xxh3_bytes(len: usize) -> Vec<u8> {
        (0..len)
            .map(|i| u8::try_from(i % 251).unwrap_or(0))
            .collect()
    }

    #[test]
    fn xxh3_long_matches_official_reference_vectors_oneshot_and_streaming() {
        let cases: &[(usize, u64)] = &[
            (241, 0x02e8_cd95_421c_6d02),
            (242, 0xddcb_33c4_9405_1832),
            (243, 0x8835_f952_9193_e3dc),
            (244, 0xbc17_c91e_c3cf_8d7f),
            (1024, 0xe5d7_8baf_a45b_2aa5),
            (10240, 0xbcd6_3266_df6e_2244),
        ];

        for &(len, expected) in cases {
            let input = gen_xxh3_bytes(len);
            let mut oneshot = Xxh3Long::new();
            oneshot.update(&input);
            assert_eq!(oneshot.finish(), expected, "oneshot mismatch at len={len}");

            // Stream byte-by-byte and via arbitrary 37-byte chunks to verify boundary handling
            // (including exact 1024-byte block multiples and <64-byte final tails).
            let mut bytewise = Xxh3Long::new();
            for b in input.chunks(1) {
                bytewise.update(b);
            }
            assert_eq!(
                bytewise.finish(),
                expected,
                "bytewise mismatch at len={len}"
            );

            let mut chunked = Xxh3Long::new();
            for c in input.chunks(37) {
                chunked.update(c);
            }
            assert_eq!(chunked.finish(), expected, "chunked mismatch at len={len}");
        }
    }
}

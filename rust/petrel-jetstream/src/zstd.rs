//! Pure-Rust zstd compression/decompression via `ruzstd` (works identically on native and `wasm32`).

use std::io::Read;
use std::sync::{Arc, Mutex};

use ruzstd::decoding::{Dictionary, FrameDecoder};
use ruzstd::encoding::{CompressionLevel, FrameCompressor};

/// Little-endian zstd frame magic (`0xFD2FB528`).
pub(crate) const ZSTD_FRAME_MAGIC: [u8; 4] = [0x28, 0xB5, 0x2F, 0xFD];
/// Little-endian zstd dictionary magic (`0xEC30A437`).
const ZSTD_DICT_MAGIC: [u8; 4] = [0x37, 0xA4, 0x30, 0xEC];

/// Default maximum decompressed bytes for standalone zstd segment blocks (16 MiB).
pub const DEFAULT_MAX_STANDALONE_BYTES: usize = 16 * 1024 * 1024;
/// Default maximum decompressed bytes for dictionary-compressed WebSocket frames (8 MiB).
pub const DEFAULT_MAX_DICT_FRAME_BYTES: usize = 8 * 1024 * 1024;
/// Maximum allowed zstd dictionary blob size (4 MiB).
pub const DEFAULT_MAX_DICTIONARY_BYTES: usize = 4 * 1024 * 1024;

/// Errors produced by Jetstream zstd operations.
#[derive(Debug, Clone, PartialEq, Eq, thiserror::Error)]
pub enum JetstreamZstdError {
    #[error("zstd decompression failed: {0}")]
    DecompressionFailed(String),
    #[error("zstd compression failed: {0}")]
    CompressionFailed(String),
    #[error("invalid zstd frame")]
    InvalidFrame,
    #[error("zstd frame declared {declared} bytes, exceeding limit {limit}")]
    FrameTooLarge { declared: u64, limit: usize },
    #[error("failed to load zstd dictionary")]
    DictionaryLoadFailed,
}

/// Standalone zstd decompression and compression (no C dependencies, identical on native & `wasm32`).
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub struct JetstreamZstd;

impl JetstreamZstd {
    /// Decompresses one standalone zstd frame (bounded by `DEFAULT_MAX_STANDALONE_BYTES`).
    pub fn decompress(frame: &[u8]) -> Result<Vec<u8>, JetstreamZstdError> {
        Self::decompress_with_limit(frame, DEFAULT_MAX_STANDALONE_BYTES)
    }

    /// Decompresses one standalone zstd frame, bounding decompressed size to `max_decompressed_size`.
    pub fn decompress_with_limit(
        frame: &[u8],
        max_decompressed_size: usize,
    ) -> Result<Vec<u8>, JetstreamZstdError> {
        if frame.len() < 4 || frame[..4] != ZSTD_FRAME_MAGIC {
            return Err(JetstreamZstdError::InvalidFrame);
        }
        let declared_fcs = parse_frame_content_size(frame)?;
        if let Some(declared) = declared_fcs
            && declared > max_decompressed_size as u64
        {
            return Err(JetstreamZstdError::FrameTooLarge {
                declared,
                limit: max_decompressed_size,
            });
        }

        check_window_size(frame, max_decompressed_size)?;

        // Reuse one decoder (and its scratch/ring buffers) per thread for frames with a small
        // window; large-window frames get a fresh decoder so a 16 MiB segment block does not
        // pin a 16 MiB ring buffer on every thread that ever decoded one.
        if frame_window_size(frame, declared_fcs) <= REUSABLE_DECODER_MAX_WINDOW {
            STANDALONE_DECODER.with(|cell| {
                let mut decoder = cell.borrow_mut();
                decoder.set_max_window_size(max_decompressed_size as u64);
                let mut slice = frame;
                decoder
                    .reset(&mut slice)
                    .map_err(|e| JetstreamZstdError::DecompressionFailed(e.to_string()))?;
                drain_frame(&mut decoder, slice, declared_fcs, max_decompressed_size)
            })
        } else {
            let mut decoder = FrameDecoder::new();
            decoder.set_max_window_size(max_decompressed_size as u64);
            let mut slice = frame;
            decoder
                .init(&mut slice)
                .map_err(|e| JetstreamZstdError::DecompressionFailed(e.to_string()))?;
            drain_frame(&mut decoder, slice, declared_fcs, max_decompressed_size)
        }
    }

    /// Compresses `data` as a standalone zstd frame (used by tests/fixtures on both native & `wasm32`).
    pub fn compress(data: &[u8]) -> Result<Vec<u8>, JetstreamZstdError> {
        let mut out = Vec::new();
        let mut compressor = FrameCompressor::new(CompressionLevel::Fastest);
        compressor.set_source(data);
        compressor.set_drain(&mut out);
        compressor.compress();
        Ok(out)
    }

    /// Reads the little-endian dictionary ID embedded in a structured zstd dictionary blob (`None`
    /// for raw-content dictionaries or ID 0).
    pub fn dictionary_id(dictionary: &[u8]) -> Option<u32> {
        if dictionary.len() < 8 || dictionary[..4] != ZSTD_DICT_MAGIC {
            return None;
        }
        let id = u32::from_le_bytes([dictionary[4], dictionary[5], dictionary[6], dictionary[7]]);
        (id != 0).then_some(id)
    }
}

/// Parses a dictionary blob once (either structured zstd dictionary or raw-content dictionary)
/// and reuses a persistent `FrameDecoder` across frames.
pub struct JetstreamZstdDictionaryDecoder {
    dict_id: u32,
    decoder: Arc<Mutex<FrameDecoder>>,
    max_decompressed_size: usize,
}

impl Clone for JetstreamZstdDictionaryDecoder {
    fn clone(&self) -> Self {
        Self {
            dict_id: self.dict_id,
            decoder: Arc::clone(&self.decoder),
            max_decompressed_size: self.max_decompressed_size,
        }
    }
}

impl std::fmt::Debug for JetstreamZstdDictionaryDecoder {
    fn fmt(&self, f: &mut std::fmt::Formatter<'_>) -> std::fmt::Result {
        f.debug_struct("JetstreamZstdDictionaryDecoder")
            .field("dict_id", &self.dict_id)
            .field("max_decompressed_size", &self.max_decompressed_size)
            .finish_non_exhaustive()
    }
}

impl JetstreamZstdDictionaryDecoder {
    /// Builds a dictionary decoder from either a structured zstd dictionary (`0xEC30A437` header)
    /// or a raw-content byte slice.
    pub fn new(dictionary: &[u8]) -> Result<Self, JetstreamZstdError> {
        Self::with_max_size(dictionary, DEFAULT_MAX_DICT_FRAME_BYTES)
    }

    /// Builds a dictionary decoder with an explicit decompressed frame byte limit.
    pub fn with_max_size(
        dictionary: &[u8],
        max_decompressed_size: usize,
    ) -> Result<Self, JetstreamZstdError> {
        if dictionary.is_empty() || dictionary.len() > DEFAULT_MAX_DICTIONARY_BYTES {
            return Err(JetstreamZstdError::DictionaryLoadFailed);
        }

        let (parsed_dict, dict_id) = if dictionary.len() >= 4 && dictionary[..4] == ZSTD_DICT_MAGIC
        {
            let parsed = Dictionary::decode_dict(dictionary)
                .map_err(|_| JetstreamZstdError::DictionaryLoadFailed)?;
            let id = parsed.id;
            (parsed, id)
        } else {
            // Raw-content dictionary: wrap with minimal valid zstd dictionary header + content so
            // `ruzstd` loads `dict_content` cleanly on both native and wasm32.
            const RAW_FALLBACK_DICT_ID: u32 = 1;
            let mut wrapped = Vec::with_capacity(28 + dictionary.len());
            wrapped.extend_from_slice(&ZSTD_DICT_MAGIC);
            wrapped.extend_from_slice(&RAW_FALLBACK_DICT_ID.to_le_bytes());
            // Minimal valid 2-byte Huffman direct-weights table (2 symbols, weights [1, 1]):
            wrapped.extend_from_slice(&[128, 0x10]);
            // Minimal valid 2-byte FSE table (accuracy_log = 5, 1 symbol prob = 32) for OF, ML, LL:
            wrapped.extend_from_slice(&[0xf0, 0x03]);
            wrapped.extend_from_slice(&[0xf0, 0x03]);
            wrapped.extend_from_slice(&[0xf0, 0x03]);
            // Default zstd repeat offsets (1, 4, 8):
            wrapped.extend_from_slice(&1_u32.to_le_bytes());
            wrapped.extend_from_slice(&4_u32.to_le_bytes());
            wrapped.extend_from_slice(&8_u32.to_le_bytes());
            wrapped.extend_from_slice(dictionary);

            let parsed = Dictionary::decode_dict(&wrapped)
                .map_err(|_| JetstreamZstdError::DictionaryLoadFailed)?;
            (parsed, RAW_FALLBACK_DICT_ID)
        };

        let mut decoder = FrameDecoder::new();
        decoder.set_max_window_size(max_decompressed_size as u64);
        decoder
            .add_dict(parsed_dict)
            .map_err(|_| JetstreamZstdError::DictionaryLoadFailed)?;

        Ok(Self {
            dict_id,
            decoder: Arc::new(Mutex::new(decoder)),
            max_decompressed_size,
        })
    }

    /// Decompresses a single-shot zstd frame using this dictionary.
    pub fn decompress(&self, frame: &[u8]) -> Result<Vec<u8>, JetstreamZstdError> {
        if frame.len() < 5 || frame[..4] != ZSTD_FRAME_MAGIC {
            return Err(JetstreamZstdError::InvalidFrame);
        }
        let declared = parse_frame_content_size(frame)?.ok_or(JetstreamZstdError::InvalidFrame)?;
        if declared > self.max_decompressed_size as u64 {
            return Err(JetstreamZstdError::FrameTooLarge {
                declared,
                limit: self.max_decompressed_size,
            });
        }

        check_window_size(frame, self.max_decompressed_size)?;

        let mut decoder = self
            .decoder
            .lock()
            .unwrap_or_else(std::sync::PoisonError::into_inner);

        let mut slice = frame;
        decoder
            .reset(&mut slice)
            .map_err(|e| JetstreamZstdError::DecompressionFailed(e.to_string()))?;

        // Frames compressed with a raw-content dictionary omit Dictionary_ID_flag (`frame[4] & 3 == 0`).
        let dict_id_flag = frame[4] & 0x03;
        if dict_id_flag == 0 {
            decoder
                .force_dict(self.dict_id)
                .map_err(|e| JetstreamZstdError::DecompressionFailed(e.to_string()))?;
        }

        drain_frame(
            &mut decoder,
            slice,
            Some(declared),
            self.max_decompressed_size,
        )
    }
}

/// Largest frame window for which the per-thread standalone decoder is reused (1 MiB).
const REUSABLE_DECODER_MAX_WINDOW: u64 = 1024 * 1024;
/// Maximum bytes moved out of the decoder per read (matches the historical 16 KiB chunk, so
/// `FrameTooLarge::declared` reports the same values as before).
const DRAIN_CHUNK: usize = 16 * 1024;

std::thread_local! {
    static STANDALONE_DECODER: std::cell::RefCell<FrameDecoder> =
        std::cell::RefCell::new(FrameDecoder::new());
}

/// Decodes the rest of an initialized frame from `slice`, bounding output to `limit` and
/// verifying the content checksum when present.
fn drain_frame(
    decoder: &mut FrameDecoder,
    mut slice: &[u8],
    declared: Option<u64>,
    limit: usize,
) -> Result<Vec<u8>, JetstreamZstdError> {
    let initial_cap = declared
        .and_then(|n| usize::try_from(n).ok())
        .unwrap_or(0)
        .min(limit)
        .min(64 * 1024);
    let mut out = Vec::with_capacity(initial_cap);

    while !decoder.is_finished() {
        decoder
            .decode_blocks(
                &mut slice,
                ruzstd::decoding::BlockDecodingStrategy::UptoBytes(128 * 1024),
            )
            .map_err(|e| JetstreamZstdError::DecompressionFailed(e.to_string()))?;
        drain_available(decoder, &mut out, limit)?;
    }
    // Drain any remaining buffered bytes after `is_finished()` becomes true.
    drain_available(decoder, &mut out, limit)?;

    if let (Some(expected), Some(actual)) = (
        decoder.get_checksum_from_data(),
        decoder.get_calculated_checksum(),
    ) && expected != actual
    {
        return Err(JetstreamZstdError::DecompressionFailed(format!(
            "zstd frame checksum mismatch: expected {expected:#010x}, actual {actual:#010x}"
        )));
    }
    Ok(out)
}

/// Moves every collectable byte into `out` in `DRAIN_CHUNK` steps, reading straight into the
/// output vector instead of bouncing through a zeroed stack buffer.
fn drain_available(
    decoder: &mut FrameDecoder,
    out: &mut Vec<u8>,
    limit: usize,
) -> Result<(), JetstreamZstdError> {
    loop {
        let n = decoder.can_collect().min(DRAIN_CHUNK);
        if n == 0 {
            return Ok(());
        }
        if out.len().saturating_add(n) > limit {
            return Err(JetstreamZstdError::FrameTooLarge {
                declared: (out.len().saturating_add(n)) as u64,
                limit,
            });
        }
        let start = out.len();
        out.resize(start + n, 0);
        let read = decoder
            .read(&mut out[start..])
            .map_err(|e| JetstreamZstdError::DecompressionFailed(e.to_string()))?;
        out.truncate(start + read);
        if read == 0 {
            return Ok(());
        }
    }
}

/// Window the decoder must retain for `frame` (content size for single-segment frames).
fn frame_window_size(frame: &[u8], declared_fcs: Option<u64>) -> u64 {
    if frame[4] & 0x20 != 0 {
        return declared_fcs.unwrap_or(u64::MAX);
    }
    let descriptor = frame[5];
    let exponent = u32::from(descriptor >> 3);
    let base = 1_u64 << (10 + exponent);
    base + (base / 8) * u64::from(descriptor & 0x07)
}

/// Rejects frames whose `Window_Descriptor` declares a window larger than `limit`.
///
/// `ruzstd` only releases decoded bytes once its buffer exceeds the window, so a frame declaring
/// a huge window (up to `ruzstd`'s 128 MiB default) could buffer that much before the output
/// limit is ever checked. Back-references never reach past the frame's own output, so a window
/// larger than the maximum allowed output is never needed by a frame we would accept.
/// Single-segment frames have no descriptor (their window is the content size, checked
/// separately against the same limit).
fn check_window_size(frame: &[u8], limit: usize) -> Result<(), JetstreamZstdError> {
    if frame.len() < 6 || frame[..4] != ZSTD_FRAME_MAGIC {
        return Err(JetstreamZstdError::InvalidFrame);
    }
    if frame[4] & 0x20 != 0 {
        return Ok(());
    }
    let descriptor = frame[5];
    let exponent = u32::from(descriptor >> 3);
    let base = 1_u64 << (10 + exponent);
    let window = base + (base / 8) * u64::from(descriptor & 0x07);
    if window > limit as u64 {
        return Err(JetstreamZstdError::FrameTooLarge {
            declared: window,
            limit,
        });
    }
    Ok(())
}

/// Checks zstd frame header to extract `Frame_Content_Size` if present (`None` when unknown).
fn parse_frame_content_size(frame: &[u8]) -> Result<Option<u64>, JetstreamZstdError> {
    if frame.len() < 5 || frame[..4] != ZSTD_FRAME_MAGIC {
        return Err(JetstreamZstdError::InvalidFrame);
    }
    let fhd = frame[4];
    // Reserved bit (bit 3) must be 0 per RFC 8878.
    if (fhd & 0x08) != 0 {
        return Err(JetstreamZstdError::InvalidFrame);
    }
    let fcs_flag = fhd >> 6;
    let single_segment = (fhd & 0x20) != 0;
    let dict_id_flag = fhd & 0x03;

    let fcs_len = match fcs_flag {
        0 => usize::from(single_segment),
        1 => 2,
        2 => 4,
        3 => 8,
        _ => return Err(JetstreamZstdError::InvalidFrame),
    };
    let dict_id_len = match dict_id_flag {
        0 => 0,
        1 => 1,
        2 => 2,
        3 => 4,
        _ => return Err(JetstreamZstdError::InvalidFrame),
    };
    let window_len = usize::from(!single_segment);
    let offset = 5 + window_len + dict_id_len;
    if frame.len() < offset + fcs_len {
        return Err(JetstreamZstdError::InvalidFrame);
    }
    if fcs_len == 0 {
        return Ok(None);
    }
    let fcs_bytes = &frame[offset..offset + fcs_len];
    let mut val = 0_u64;
    for (i, &b) in fcs_bytes.iter().enumerate() {
        val |= u64::from(b) << (8 * i);
    }
    if fcs_len == 2 {
        val += 256;
    }
    Ok(Some(val))
}

#[cfg(test)]
mod differential_fixtures {
    //! Fixtures shared with `tests/zstd_and_wire_tests.rs` (frames from the reference C encoder).
    pub(super) const RAW_DICT_B64: &str = "YXBwLmJza3kuZmVlZC5wb3N0YXBwLmJza3kuZ3JhcGguZm9sbG93ZGlkOnBsYzp7IiR0eXBlIjoibWVzc2FnZSIsInBheWxvYWQiOnsiY29sbGVjdGlvbiI6ImFwcC5ic2t5LmZlZWQucG9zdCJ9fQ==";
    pub(super) const RAW_FRAME_B64: &str = "KLUv/ST8XQQAkggcHGCJdRCdDUmJwQpiEePiKNHoNlb8svc1gQIAOC7Pk9iFr/pttwwdb6G5niHHUvA55STLeruzfP2AIcdSyWgICRIqEiqYQurtK2NfD597uxKVa9Ju2Hl9RykbCJjNrBPYFxnOd5iGdMs9ewkLN4heJggAUcwFbYNbatxbFyNiRjbDjAVKBNEEILneKeg=";
    pub(super) const STRUCT_DICT_B64: &str = "N6Qw7IHCfhEWEBjdAQAAAAAAAPD8////qJJCSrgdCgMxGAwGg5ra06WZbRtEgAABggsJDlAMCAgICAgICDgoCAgICAgICAwICAgICAgIWgiEZ0IIIYQQIiIiDwQ4cxAEQRAEQRAEQRAEIYQQQgghhIiIyAMBAAAABAAAAAgAAABudHMjY29tbWl0Iiwic2VxIjo3LCJkaWQiOiJkaWQ6cGxjOnVzZXIwMDA3IiwidGltZWVudHMjY29tbWl0Iiwic2VxIjo3LCJkaWQiOiJkaWQ6cGxjOnVzZXIwMDAyIiwidGltZW50cyNjb21taXQiLCJzZXEiOjcsImRpZCI6ImRpZDpwbGM6dXNlcjAwMDYiLCJ0aW1lbnRzI2NvbW1pdCIsInNlcSI6NywiZGlkIjoiZGlkOnBsYzp1c2VyMDAxMSIsInRpbWVudHMjY29tbWl0Iiwic2VxIjo3LCJkaWQiOiJkaWQ6cGxjOnVzZXIwMDEzIiwidGltZW50cyNjb21taXQiLCJzZXEiOjcsImRpZCI6ImRpZDpwbGM6dXNlcjAwMDgiLCJ0aW1udHMjY29tbWl0Iiwic2VxIjo3LCJkaWQiOiJkaWQ6cGxjOnVzZXIwMDAzIiwidGltZW50cyNjb21taXQiLCJzZXEiOjcsImRpZCI6ImRpZDpwbGM6dXNlcjAwMDQiLCJ0aW1lbnRzI2NvbW1pdCIsInNlcSI6NywiZGlkIjoiZGlkOnBsYzp1c2VyMDAxNSIsInRpbWVudHMjY29tbWl0Iiwic2VxIjo3LCJkaWQiOiJkaWQ6cGxjOnVzZXIwMDEyIiwidGltZW50cyNjb21taXQiLCJzZXEiOjcsImRpZCI6ImRpZDpwbGM6dXNlcjAwMTYiLCJ0aW1lbnRzI2NvbW1pdCIsInNlcSI6NywiZGlkIjoiZGlkOnBsYzp1c2VyMDAwMCIsInRpbWVudHMjY29tbWl0Iiwic2VxIjo3LCJkaWQiOiJkaWQ6cGxjOnVzZXIwMDE4IiwidGltZWlvbiI6ImFwcC5ic2t5LmZlZWQucG9zdCIsInJrZXkiOiIzazd2MmFiYzIzNDU2In19Iiwic2VxIjo3LCJkaWQiOiJkaWQ6cGxjOnVzZXIwMDAxIiwidGltZSI6IjIwMjYtMDFjMjM0NTYiLCJvcGVyYXRpb24iOiJjcmVhdGUiLCJjb2xsZWN0aW9uIjoiYXBwLmJzay5ic2t5LmpldHN0cmVhbS5zdWJzY3JpYmVFdmVudHMjY29tbWl0Iiwic2VxIjo3LCJkdHlwZSI6Im1lc3NhZ2UiLCJwYXlsb2FkIjp7IiR0eXBlIjoibmV0d29yay5ic2t5LmoyMDI2LTAxLTAxVDAwOjAwOjAwLjEyMzQ1NloiLCJyZXYiOiIzazd2MmFiYzIzNDU2Ig==";
    pub(super) const STRUCT_FRAME_B64: &str =
        "KLUv/SeBwn4R/MUAABhhYmMI/PIFrvN6oGRa5APM0VFrswcyeLneKeg=";
}

#[cfg(test)]
mod differential_tests {
    //! Old (pre-reuse) decode loops kept verbatim as an oracle for the reusable-decoder path.
    use super::*;

    fn legacy_standalone(
        frame: &[u8],
        max_decompressed_size: usize,
    ) -> Result<Vec<u8>, JetstreamZstdError> {
        if frame.len() < 4 || frame[..4] != ZSTD_FRAME_MAGIC {
            return Err(JetstreamZstdError::InvalidFrame);
        }
        let declared_fcs = parse_frame_content_size(frame)?;
        if let Some(declared) = declared_fcs
            && declared > max_decompressed_size as u64
        {
            return Err(JetstreamZstdError::FrameTooLarge {
                declared,
                limit: max_decompressed_size,
            });
        }
        check_window_size(frame, max_decompressed_size)?;
        let mut decoder = FrameDecoder::new();
        decoder.set_max_window_size(max_decompressed_size as u64);
        let mut slice = frame;
        decoder
            .init(&mut slice)
            .map_err(|e| JetstreamZstdError::DecompressionFailed(e.to_string()))?;

        let initial_cap = declared_fcs
            .and_then(|n| usize::try_from(n).ok())
            .unwrap_or(0)
            .min(max_decompressed_size)
            .min(64 * 1024);
        let mut out = Vec::with_capacity(initial_cap);
        let mut chunk = [0_u8; 16 * 1024];

        while !decoder.is_finished() {
            decoder
                .decode_blocks(
                    &mut slice,
                    ruzstd::decoding::BlockDecodingStrategy::UptoBytes(128 * 1024),
                )
                .map_err(|e| JetstreamZstdError::DecompressionFailed(e.to_string()))?;
            loop {
                let n = decoder
                    .read(&mut chunk)
                    .map_err(|e| JetstreamZstdError::DecompressionFailed(e.to_string()))?;
                if n == 0 {
                    break;
                }
                if out.len().saturating_add(n) > max_decompressed_size {
                    return Err(JetstreamZstdError::FrameTooLarge {
                        declared: (out.len().saturating_add(n)) as u64,
                        limit: max_decompressed_size,
                    });
                }
                out.extend_from_slice(&chunk[..n]);
            }
        }
        // Drain any remaining buffered bytes after `is_finished()` becomes true.
        loop {
            let n = decoder
                .read(&mut chunk)
                .map_err(|e| JetstreamZstdError::DecompressionFailed(e.to_string()))?;
            if n == 0 {
                break;
            }
            if out.len().saturating_add(n) > max_decompressed_size {
                return Err(JetstreamZstdError::FrameTooLarge {
                    declared: (out.len().saturating_add(n)) as u64,
                    limit: max_decompressed_size,
                });
            }
            out.extend_from_slice(&chunk[..n]);
        }

        if let (Some(expected), Some(actual)) = (
            decoder.get_checksum_from_data(),
            decoder.get_calculated_checksum(),
        ) && expected != actual
        {
            return Err(JetstreamZstdError::DecompressionFailed(format!(
                "zstd frame checksum mismatch: expected {expected:#010x}, actual {actual:#010x}"
            )));
        }

        Ok(out)
    }

    fn legacy_dict(
        this: &JetstreamZstdDictionaryDecoder,
        frame: &[u8],
    ) -> Result<Vec<u8>, JetstreamZstdError> {
        if frame.len() < 5 || frame[..4] != ZSTD_FRAME_MAGIC {
            return Err(JetstreamZstdError::InvalidFrame);
        }
        let declared = parse_frame_content_size(frame)?.ok_or(JetstreamZstdError::InvalidFrame)?;
        if declared > this.max_decompressed_size as u64 {
            return Err(JetstreamZstdError::FrameTooLarge {
                declared,
                limit: this.max_decompressed_size,
            });
        }
        check_window_size(frame, this.max_decompressed_size)?;
        let mut decoder = this
            .decoder
            .lock()
            .unwrap_or_else(std::sync::PoisonError::into_inner);

        let mut slice = frame;
        decoder
            .reset(&mut slice)
            .map_err(|e| JetstreamZstdError::DecompressionFailed(e.to_string()))?;

        // Frames compressed with a raw-content dictionary omit Dictionary_ID_flag (`frame[4] & 3 == 0`).
        let dict_id_flag = frame[4] & 0x03;
        if dict_id_flag == 0 {
            decoder
                .force_dict(this.dict_id)
                .map_err(|e| JetstreamZstdError::DecompressionFailed(e.to_string()))?;
        }

        let cap = usize::try_from(declared)
            .unwrap_or(0)
            .min(this.max_decompressed_size)
            .min(64 * 1024);
        let mut out = Vec::with_capacity(cap);
        let mut chunk = [0_u8; 16 * 1024];

        while !decoder.is_finished() {
            decoder
                .decode_blocks(
                    &mut slice,
                    ruzstd::decoding::BlockDecodingStrategy::UptoBytes(128 * 1024),
                )
                .map_err(|e| JetstreamZstdError::DecompressionFailed(e.to_string()))?;
            loop {
                let n = decoder
                    .read(&mut chunk)
                    .map_err(|e| JetstreamZstdError::DecompressionFailed(e.to_string()))?;
                if n == 0 {
                    break;
                }
                if out.len().saturating_add(n) > this.max_decompressed_size {
                    return Err(JetstreamZstdError::FrameTooLarge {
                        declared: (out.len().saturating_add(n)) as u64,
                        limit: this.max_decompressed_size,
                    });
                }
                out.extend_from_slice(&chunk[..n]);
            }
        }
        loop {
            let n = decoder
                .read(&mut chunk)
                .map_err(|e| JetstreamZstdError::DecompressionFailed(e.to_string()))?;
            if n == 0 {
                break;
            }
            if out.len().saturating_add(n) > this.max_decompressed_size {
                return Err(JetstreamZstdError::FrameTooLarge {
                    declared: (out.len().saturating_add(n)) as u64,
                    limit: this.max_decompressed_size,
                });
            }
            out.extend_from_slice(&chunk[..n]);
        }

        if let (Some(expected), Some(actual)) = (
            decoder.get_checksum_from_data(),
            decoder.get_calculated_checksum(),
        ) && expected != actual
        {
            return Err(JetstreamZstdError::DecompressionFailed(format!(
                "zstd frame checksum mismatch: expected {expected:#010x}, actual {actual:#010x}"
            )));
        }

        Ok(out)
    }

    /// xorshift64* so the corpus is reproducible without a `rand` dependency.
    struct Rng(u64);
    impl Rng {
        fn next(&mut self) -> u64 {
            self.0 ^= self.0 >> 12;
            self.0 ^= self.0 << 25;
            self.0 ^= self.0 >> 27;
            self.0.wrapping_mul(0x2545_F491_4F6C_DD1D)
        }
        fn below(&mut self, n: usize) -> usize {
            usize::try_from(self.next() % (n as u64)).unwrap()
        }
    }

    fn mutate(rng: &mut Rng, frame: &[u8]) -> Vec<u8> {
        let mut f = frame.to_vec();
        match rng.below(5) {
            0 => {
                let i = rng.below(f.len());
                f[i] ^= 1 << rng.below(8);
            }
            1 => {
                let i = rng.below(f.len());
                f[i] = u8::try_from(rng.below(256)).unwrap();
            }
            2 => f.truncate(rng.below(f.len())),
            3 => {
                // Keep the magic, corrupt the block area.
                let i = 4 + rng.below(f.len().saturating_sub(4).max(1));
                if i < f.len() {
                    f[i] = f[i].wrapping_add(1);
                }
            }
            _ => f.extend_from_slice(&frame[..rng.below(frame.len())]),
        }
        f
    }

    fn event(i: usize) -> Vec<u8> {
        let body = "x".repeat(i % 300);
        format!(
            r#"{{"$type":"message","payload":{{"$type":"network.bsky.jetstream.subscribeEvents#commit","seq":{i},"did":"did:plc:u{i}","rev":"r{i}","operation":"create","collection":"app.bsky.feed.post","rkey":"k{i}","record":{{"text":"{body}"}}}}}}"#
        )
        .into_bytes()
    }

    #[test]
    fn standalone_reuse_matches_legacy_on_valid_and_mutated_frames() {
        let mut rng = Rng(0x5eed_1234_abcd_0001);
        let mut frames: Vec<Vec<u8>> = (0..64)
            .map(|i| JetstreamZstd::compress(&event(i)).unwrap())
            .collect();
        // A multi-block frame larger than DRAIN_CHUNK and the reuse window threshold path.
        let big: Vec<u8> = (0..300_000_u32)
            .flat_map(|i| (i % 251).to_le_bytes())
            .collect();
        frames.push(JetstreamZstd::compress(&big).unwrap());
        let mut cases = 0_usize;
        for round in 0..25_000 {
            let base = &frames[round % frames.len()];
            let input = if round % 4 == 0 {
                base.clone()
            } else {
                mutate(&mut rng, base)
            };
            for limit in [DEFAULT_MAX_STANDALONE_BYTES, 4096, 300] {
                assert_eq!(
                    JetstreamZstd::decompress_with_limit(&input, limit),
                    legacy_standalone(&input, limit),
                    "round {round} limit {limit}"
                );
                cases += 1;
            }
        }
        assert!(cases >= 20_000);
    }

    #[test]
    fn dictionary_decoder_matches_legacy_on_valid_and_mutated_frames() {
        use base64::Engine as _;
        let b64 = base64::engine::general_purpose::STANDARD;
        let fixtures = [
            (
                b64.decode(crate::zstd::differential_fixtures::RAW_DICT_B64)
                    .unwrap(),
                b64.decode(crate::zstd::differential_fixtures::RAW_FRAME_B64)
                    .unwrap(),
            ),
            (
                b64.decode(crate::zstd::differential_fixtures::STRUCT_DICT_B64)
                    .unwrap(),
                b64.decode(crate::zstd::differential_fixtures::STRUCT_FRAME_B64)
                    .unwrap(),
            ),
        ];
        let mut rng = Rng(0x5eed_1234_abcd_0002);
        let mut cases = 0_usize;
        for (dict, frame) in &fixtures {
            for limit in [DEFAULT_MAX_DICT_FRAME_BYTES, 200] {
                let new = JetstreamZstdDictionaryDecoder::with_max_size(dict, limit).unwrap();
                let old = JetstreamZstdDictionaryDecoder::with_max_size(dict, limit).unwrap();
                for round in 0..6_000 {
                    let input = if round % 4 == 0 {
                        frame.clone()
                    } else {
                        mutate(&mut rng, frame)
                    };
                    assert_eq!(
                        new.decompress(&input),
                        legacy_dict(&old, &input),
                        "round {round}"
                    );
                    cases += 1;
                }
            }
        }
        assert!(cases >= 20_000);
    }
}

use std::collections::{BTreeMap, HashMap, HashSet};
use std::fmt;
use std::sync::Arc;

use petrel::rt::{BoxFuture, MaybeSend, MaybeSync};
use petrel_core::cid::BlessedKind;
use petrel_core::{Cid, Value, dagcbor};
use sha2::{Digest as _, Sha256};

use crate::block_store::{BlockStore, InMemoryBlockStore, RepositoryBlock};
use crate::car::varint;
use crate::car::writer;
use crate::error::{CARError, CARReaderError, LimitError, LimitKind, MstError};
use crate::limits::RepositoryLimits;
use crate::mst::codec::{MstNodeView, decode_mst_node};
use crate::mst::tree::MstKeySyntax;
use crate::types::RepositoryReadPolicy;

const MAXIMUM_HEADER_BYTES: usize = 1024;
const STREAM_CHUNK_BYTES: usize = 64 * 1024;
const MAXIMUM_MST_TRAVERSAL_DEPTH: usize = 128;

/// Decoded CAR v1 header (`roots` + `version == 1`).
#[derive(Debug, Clone, PartialEq, Eq)]
pub struct CARHeader {
    pub version: i64,
    pub roots: Vec<Cid>,
}

/// Result of loading a CAR v1 archive into a [`BlockStore`].
#[derive(Debug, Clone, PartialEq, Eq)]
pub struct ParsedCAR {
    pub root_cid: Cid,
    pub roots: Vec<Cid>,
    pub block_count: usize,
    pub total_block_bytes: usize,
    pub archive_bytes: usize,
}

/// Streaming byte source for incremental CAR v1 parsing (`CARByteSource`).
pub trait CARByteSource: MaybeSend + MaybeSync + fmt::Debug {
    fn next_chunk(&mut self) -> BoxFuture<'_, Result<Option<Vec<u8>>, CARError>>;
}

/// Slice/vector-backed [`CARByteSource`] (`DataCARByteSource`).
#[derive(Debug, Clone)]
pub struct DataCARByteSource {
    data: Vec<u8>,
    offset: usize,
    chunk_size: usize,
}

impl DataCARByteSource {
    pub fn new(data: Vec<u8>) -> Self {
        Self {
            data,
            offset: 0,
            chunk_size: STREAM_CHUNK_BYTES,
        }
    }

    pub fn with_chunk_size(data: Vec<u8>, chunk_size: usize) -> Self {
        Self {
            data,
            offset: 0,
            chunk_size: chunk_size.max(1),
        }
    }
}

impl CARByteSource for DataCARByteSource {
    fn next_chunk(&mut self) -> BoxFuture<'_, Result<Option<Vec<u8>>, CARError>> {
        Box::pin(async move {
            if self.offset >= self.data.len() {
                return Ok(None);
            }
            let end = (self.offset + self.chunk_size).min(self.data.len());
            let chunk = self.data[self.offset..end].to_vec();
            self.offset = end;
            Ok(Some(chunk))
        })
    }
}

#[cfg(not(target_arch = "wasm32"))]
mod file_source {
    use std::fs::File;
    use std::io::Read;
    use std::path::Path;

    use petrel::rt::BoxFuture;

    use crate::error::CARError;

    use super::{CARByteSource, STREAM_CHUNK_BYTES};

    /// File-backed [`CARByteSource`] (`FileCARByteSource`).
    #[derive(Debug)]
    pub struct FileCARByteSource {
        file: File,
        buf: Vec<u8>,
    }

    impl FileCARByteSource {
        pub fn open(path: impl AsRef<Path>) -> Result<Self, CARError> {
            let file = File::open(path).map_err(|err| CARError::Io(err.to_string()))?;
            Ok(Self {
                file,
                buf: vec![0_u8; STREAM_CHUNK_BYTES],
            })
        }
    }

    impl CARByteSource for FileCARByteSource {
        fn next_chunk(&mut self) -> BoxFuture<'_, Result<Option<Vec<u8>>, CARError>> {
            Box::pin(async move {
                let n = self
                    .file
                    .read(&mut self.buf)
                    .map_err(|err| CARError::Io(err.to_string()))?;
                if n == 0 {
                    Ok(None)
                } else {
                    Ok(Some(self.buf[..n].to_vec()))
                }
            })
        }
    }
}

#[cfg(not(target_arch = "wasm32"))]
pub use file_source::FileCARByteSource;

/// Strict AT Protocol CAR v1 reader, writer, and exporter (`PublicRepositoryCAR`).
#[derive(Debug, Clone, Copy, Default)]
pub struct PublicRepositoryCAR;

impl PublicRepositoryCAR {
    /// Writes a canonical CAR v1 archive into bytes.
    pub fn write(roots: &[Cid], blocks: &[RepositoryBlock]) -> Result<Vec<u8>, CARError> {
        writer::write_car_to_vec(roots, blocks)
    }

    /// Streams a canonical CAR v1 archive into `sink`.
    pub async fn write_to_sink<S: writer::CARByteSink + ?Sized>(
        roots: &[Cid],
        blocks: &[RepositoryBlock],
        sink: &S,
    ) -> Result<(), CARError> {
        writer::write_car_to_sink(roots, blocks, sink).await
    }

    /// Loads an entire CAR byte buffer into `store` with `limits` and `policy`.
    pub async fn load<S: BlockStore + ?Sized>(
        bytes: &[u8],
        store: &S,
        limits: &RepositoryLimits,
        policy: &RepositoryReadPolicy,
    ) -> Result<ParsedCAR, CARError> {
        Self::load_from_slice(bytes, store, limits, *policy).await
    }

    /// Parses a CAR byte buffer into a fresh [`InMemoryBlockStore`].
    #[allow(clippy::unused_async, clippy::unused_async_trait_impl)]
    pub async fn import_bytes(
        bytes: &[u8],
        limits: &RepositoryLimits,
        policy: &RepositoryReadPolicy,
    ) -> Result<(ParsedCAR, InMemoryBlockStore), CARError> {
        let (parsed, blocks_map, total_block_bytes) =
            Self::import_bytes_raw(bytes, limits, *policy)?;
        let store = InMemoryBlockStore::from_verified_map(
            blocks_map,
            total_block_bytes,
            Some(limits.max_block_count),
            Some(limits.max_single_block_bytes),
        );
        Ok((parsed, store))
    }

    #[allow(clippy::type_complexity)]
    pub(crate) fn import_bytes_raw(
        bytes: &[u8],
        limits: &RepositoryLimits,
        policy: RepositoryReadPolicy,
    ) -> Result<(ParsedCAR, HashMap<Cid, Vec<u8>>, usize), CARError> {
        let mut frames = SliceCarFrames::new(bytes, limits, policy)?;
        let est_blocks = (bytes.len() / 512).clamp(16, 8192);
        let mut blocks_map: HashMap<Cid, Vec<u8>> =
            HashMap::with_capacity(est_blocks.min(limits.max_block_count));
        while let Some((cid, payload)) = frames.next_new_block(&blocks_map)? {
            blocks_map.insert(cid, payload.to_vec());
        }
        let parsed = frames.into_parsed();
        let total_block_bytes = parsed.total_block_bytes;
        Ok((parsed, blocks_map, total_block_bytes))
    }

    /// Iterates the unique blessed DAG-CBOR blocks of a CAR byte buffer
    /// without copying them.
    ///
    /// Validation is the same code path as [`Self::import_bytes`]: header
    /// rules, `limits`, `policy`, canonical varints, CID hash verification,
    /// foreign-block handling and duplicate checks. Each distinct block is
    /// yielded once, in archive order; an identical duplicate frame is
    /// skipped and a conflicting one is an error. Header errors are returned
    /// here; a frame error is yielded once, after which the iterator ends.
    pub fn blocks<'a>(
        bytes: &'a [u8],
        limits: &RepositoryLimits,
        policy: &RepositoryReadPolicy,
    ) -> Result<CARBlockIter<'a>, CARError> {
        let frames = SliceCarFrames::new(bytes, limits, *policy)?;
        let est_blocks = (bytes.len() / 512).clamp(16, 8192);
        Ok(CARBlockIter {
            seen: HashMap::with_capacity(est_blocks.min(limits.max_block_count)),
            frames,
            done: false,
            failure: None,
        })
    }

    /// Pre-iterator eager reader, kept for differential testing.
    #[cfg(test)]
    #[allow(clippy::too_many_lines, clippy::type_complexity)]
    pub(crate) fn import_bytes_raw_reference(
        bytes: &[u8],
        limits: &RepositoryLimits,
        policy: RepositoryReadPolicy,
    ) -> Result<(ParsedCAR, HashMap<Cid, Vec<u8>>, usize), CARError> {
        limits.validate()?;
        let mut cursor = 0_usize;
        let header = read_header_from_slice(bytes, &mut cursor, limits, policy)?;
        let root_cid = header
            .roots
            .first()
            .cloned()
            .ok_or(CARError::MissingRoots)?;

        let est_blocks = (bytes.len() / 512).clamp(16, 8192);
        let mut blocks_map: HashMap<Cid, Vec<u8>> =
            HashMap::with_capacity(est_blocks.min(limits.max_block_count));
        let mut seen_foreign: HashMap<Vec<u8>, [u8; 32]> = HashMap::new();
        let mut total_block_bytes = 0_usize;

        while let Some(frame_len_u64) =
            try_read_slice_varint(bytes, &mut cursor, limits.max_import_car_bytes)?
        {
            let frame_len = usize::try_from(frame_len_u64).map_err(|_| CARError::VarintOverflow)?;
            if frame_len == 0 {
                return Err(CARError::ZeroLengthBlock);
            }
            if frame_len > limits.max_single_block_bytes.saturating_add(1024) {
                return Err(CARError::BlockTooLarge {
                    len: frame_len,
                    limit: limits.max_single_block_bytes,
                });
            }
            let frame =
                read_slice_exact(bytes, &mut cursor, frame_len, limits.max_import_car_bytes)?;
            match parse_frame_cid(frame)? {
                FrameCid::V1 { cid, cid_len } => {
                    let payload = &frame[cid_len..];
                    if payload.len() > limits.max_single_block_bytes {
                        return Err(CARError::BlockTooLarge {
                            len: payload.len(),
                            limit: limits.max_single_block_bytes,
                        });
                    }
                    let is_blessed_dag_cbor = cid.blessed_kind() == Some(BlessedKind::DagCbor);
                    if !is_blessed_dag_cbor {
                        if policy.rejects_foreign_car_blocks {
                            return Err(CARError::ForeignBlockRejected(cid.to_string()));
                        }
                        if cid.hash_code() == 0x12 {
                            verify_v1_cid_hash(&cid, payload)?;
                        }
                        record_foreign_block(
                            &mut seen_foreign,
                            &frame[..cid_len],
                            payload,
                            blocks_map.len(),
                            limits.max_block_count,
                            &cid.to_string(),
                        )?;
                        continue;
                    }
                    verify_v1_cid_hash(&cid, payload)?;
                    if let Some(existing) = blocks_map.get(&cid) {
                        if existing.as_slice() != payload {
                            return Err(CARError::ConflictingDuplicateBlock(cid.to_string()));
                        }
                    } else {
                        let total_seen = blocks_map.len().saturating_add(seen_foreign.len());
                        if total_seen >= limits.max_block_count {
                            return Err(CARError::Limit(LimitError::Exceeded {
                                kind: LimitKind::BlockCount,
                                observed: total_seen + 1,
                                limit: limits.max_block_count,
                            }));
                        }
                        total_block_bytes = total_block_bytes.saturating_add(payload.len());
                        blocks_map.insert(cid, payload.to_vec());
                    }
                }
                FrameCid::V0 { raw_cid, cid_len } => {
                    let payload = &frame[cid_len..];
                    if payload.len() > limits.max_single_block_bytes {
                        return Err(CARError::BlockTooLarge {
                            len: payload.len(),
                            limit: limits.max_single_block_bytes,
                        });
                    }
                    if policy.rejects_foreign_car_blocks {
                        return Err(CARError::ForeignBlockRejected("CIDv0 dag-pb block".into()));
                    }
                    let digest: [u8; 32] = Sha256::digest(payload).into();
                    if digest.as_slice() != &raw_cid[2..34] {
                        return Err(CARError::HashMismatch("CIDv0".into()));
                    }
                    record_foreign_block(
                        &mut seen_foreign,
                        &raw_cid,
                        payload,
                        blocks_map.len(),
                        limits.max_block_count,
                        "CIDv0",
                    )?;
                }
                FrameCid::ForeignNonBlessed { cid_len } => {
                    let payload = &frame[cid_len..];
                    if payload.len() > limits.max_single_block_bytes {
                        return Err(CARError::BlockTooLarge {
                            len: payload.len(),
                            limit: limits.max_single_block_bytes,
                        });
                    }
                    if policy.rejects_foreign_car_blocks {
                        return Err(CARError::ForeignBlockRejected("foreign CIDv1 block".into()));
                    }
                    record_foreign_block(
                        &mut seen_foreign,
                        &frame[..cid_len],
                        payload,
                        blocks_map.len(),
                        limits.max_block_count,
                        "foreign CIDv1",
                    )?;
                }
            }
        }

        let block_count = blocks_map.len();
        Ok((
            ParsedCAR {
                root_cid,
                roots: header.roots,
                block_count,
                total_block_bytes,
                archive_bytes: cursor,
            },
            blocks_map,
            total_block_bytes,
        ))
    }

    #[allow(clippy::too_many_lines)]
    async fn load_from_slice<S: BlockStore + ?Sized>(
        bytes: &[u8],
        store: &S,
        limits: &RepositoryLimits,
        policy: RepositoryReadPolicy,
    ) -> Result<ParsedCAR, CARError> {
        limits.validate()?;
        let mut cursor = 0_usize;
        let header = read_header_from_slice(bytes, &mut cursor, limits, policy)?;
        let root_cid = header
            .roots
            .first()
            .cloned()
            .ok_or(CARError::MissingRoots)?;

        let mut seen_foreign: HashMap<Vec<u8>, [u8; 32]> = HashMap::new();
        let mut seen_cids: HashSet<Cid> = HashSet::new();
        let mut block_count: usize = 0;
        let mut total_block_bytes: usize = 0;

        while let Some(frame_len_u64) =
            try_read_slice_varint(bytes, &mut cursor, limits.max_import_car_bytes)?
        {
            let frame_len = usize::try_from(frame_len_u64).map_err(|_| CARError::VarintOverflow)?;
            if frame_len == 0 {
                return Err(CARError::ZeroLengthBlock);
            }
            if frame_len > limits.max_single_block_bytes.saturating_add(1024) {
                return Err(CARError::BlockTooLarge {
                    len: frame_len,
                    limit: limits.max_single_block_bytes,
                });
            }
            let frame =
                read_slice_exact(bytes, &mut cursor, frame_len, limits.max_import_car_bytes)?;
            match parse_frame_cid(frame)? {
                FrameCid::V1 { cid, cid_len } => {
                    let payload = &frame[cid_len..];
                    if payload.len() > limits.max_single_block_bytes {
                        return Err(CARError::BlockTooLarge {
                            len: payload.len(),
                            limit: limits.max_single_block_bytes,
                        });
                    }
                    let is_blessed_dag_cbor = cid.blessed_kind() == Some(BlessedKind::DagCbor);
                    if !is_blessed_dag_cbor {
                        if policy.rejects_foreign_car_blocks {
                            return Err(CARError::ForeignBlockRejected(cid.to_string()));
                        }
                        if cid.hash_code() == 0x12 {
                            verify_v1_cid_hash(&cid, payload)?;
                        }
                        record_foreign_block(
                            &mut seen_foreign,
                            &frame[..cid_len],
                            payload,
                            block_count,
                            limits.max_block_count,
                            &cid.to_string(),
                        )?;
                        continue;
                    }
                    verify_v1_cid_hash(&cid, payload)?;
                    if !seen_cids.contains(&cid) {
                        let total_seen = block_count.saturating_add(seen_foreign.len());
                        if total_seen >= limits.max_block_count {
                            return Err(CARError::Limit(LimitError::Exceeded {
                                kind: LimitKind::BlockCount,
                                observed: total_seen + 1,
                                limit: limits.max_block_count,
                            }));
                        }
                    }
                    if let Some(existing) = store.get_block(&cid).await? {
                        if existing.as_slice() != payload {
                            return Err(CARError::ConflictingDuplicateBlock(cid.to_string()));
                        }
                    } else {
                        store.put_block(&cid, payload).await?;
                    }
                    if seen_cids.insert(cid) {
                        block_count += 1;
                        total_block_bytes = total_block_bytes.saturating_add(payload.len());
                    }
                }
                FrameCid::V0 { raw_cid, cid_len } => {
                    let payload = &frame[cid_len..];
                    if payload.len() > limits.max_single_block_bytes {
                        return Err(CARError::BlockTooLarge {
                            len: payload.len(),
                            limit: limits.max_single_block_bytes,
                        });
                    }
                    if policy.rejects_foreign_car_blocks {
                        return Err(CARError::ForeignBlockRejected("CIDv0 dag-pb block".into()));
                    }
                    let digest: [u8; 32] = Sha256::digest(payload).into();
                    if digest.as_slice() != &raw_cid[2..34] {
                        return Err(CARError::HashMismatch("CIDv0".into()));
                    }
                    record_foreign_block(
                        &mut seen_foreign,
                        &raw_cid,
                        payload,
                        block_count,
                        limits.max_block_count,
                        "CIDv0",
                    )?;
                }
                FrameCid::ForeignNonBlessed { cid_len } => {
                    let payload = &frame[cid_len..];
                    if payload.len() > limits.max_single_block_bytes {
                        return Err(CARError::BlockTooLarge {
                            len: payload.len(),
                            limit: limits.max_single_block_bytes,
                        });
                    }
                    if policy.rejects_foreign_car_blocks {
                        return Err(CARError::ForeignBlockRejected("foreign CIDv1 block".into()));
                    }
                    record_foreign_block(
                        &mut seen_foreign,
                        &frame[..cid_len],
                        payload,
                        block_count,
                        limits.max_block_count,
                        "foreign CIDv1",
                    )?;
                }
            }
        }

        Ok(ParsedCAR {
            root_cid,
            roots: header.roots,
            block_count,
            total_block_bytes,
            archive_bytes: cursor,
        })
    }

    /// Parses a CAR archive incrementally from `source` into `store`,
    /// enforcing header limits, canonical varint encoding, CID content hashes,
    /// duplicate block consistency, and `limits` / `policy`.
    #[allow(clippy::too_many_lines)]
    pub async fn load_from_source<Src: CARByteSource + ?Sized, Store: BlockStore + ?Sized>(
        source: &mut Src,
        store: &Store,
        limits: &RepositoryLimits,
        policy: &RepositoryReadPolicy,
    ) -> Result<ParsedCAR, CARError> {
        limits.validate()?;
        let mut stream = StreamingReader::new(source, limits.max_import_car_bytes);

        let header = Self::read_header_from_stream(&mut stream, limits, policy).await?;
        let root_cid = header
            .roots
            .first()
            .cloned()
            .ok_or(CARError::MissingRoots)?;

        let mut seen_foreign: HashMap<Vec<u8>, [u8; 32]> = HashMap::new();
        let mut seen_cids: HashSet<Cid> = HashSet::new();
        let mut block_count: usize = 0;
        let mut total_block_bytes: usize = 0;

        while let Some(frame_len_u64) = stream.try_read_varint().await? {
            let frame_len = usize::try_from(frame_len_u64).map_err(|_| CARError::VarintOverflow)?;
            if frame_len == 0 {
                return Err(CARError::ZeroLengthBlock);
            }
            if frame_len > limits.max_single_block_bytes.saturating_add(1024) {
                return Err(CARError::BlockTooLarge {
                    len: frame_len,
                    limit: limits.max_single_block_bytes,
                });
            }

            let frame = stream.read_exact(frame_len).await?;
            match parse_frame_cid(&frame)? {
                FrameCid::V1 { cid, cid_len } => {
                    let payload = &frame[cid_len..];
                    if payload.len() > limits.max_single_block_bytes {
                        return Err(CARError::BlockTooLarge {
                            len: payload.len(),
                            limit: limits.max_single_block_bytes,
                        });
                    }
                    let is_blessed_dag_cbor =
                        cid.blessed_kind() == Some(petrel_core::cid::BlessedKind::DagCbor);
                    if !is_blessed_dag_cbor {
                        if policy.rejects_foreign_car_blocks {
                            return Err(CARError::ForeignBlockRejected(cid.to_string()));
                        }
                        if cid.hash_code() == 0x12 {
                            verify_v1_cid_hash(&cid, payload)?;
                        }
                        record_foreign_block(
                            &mut seen_foreign,
                            &frame[..cid_len],
                            payload,
                            block_count,
                            limits.max_block_count,
                            &cid.to_string(),
                        )?;
                        continue;
                    }
                    verify_v1_cid_hash(&cid, payload)?;
                    if !seen_cids.contains(&cid) {
                        let total_seen = block_count.saturating_add(seen_foreign.len());
                        if total_seen >= limits.max_block_count {
                            return Err(CARError::Limit(crate::error::LimitError::Exceeded {
                                kind: crate::error::LimitKind::BlockCount,
                                observed: total_seen + 1,
                                limit: limits.max_block_count,
                            }));
                        }
                    }
                    if let Some(existing) = store.get_block(&cid).await? {
                        if existing.as_slice() != payload {
                            return Err(CARError::ConflictingDuplicateBlock(cid.to_string()));
                        }
                    } else {
                        store.put_block(&cid, payload).await?;
                    }
                    if seen_cids.insert(cid) {
                        block_count += 1;
                        total_block_bytes = total_block_bytes.saturating_add(payload.len());
                    }
                }
                FrameCid::V0 { raw_cid, cid_len } => {
                    let payload = &frame[cid_len..];
                    if payload.len() > limits.max_single_block_bytes {
                        return Err(CARError::BlockTooLarge {
                            len: payload.len(),
                            limit: limits.max_single_block_bytes,
                        });
                    }
                    if policy.rejects_foreign_car_blocks {
                        return Err(CARError::ForeignBlockRejected("CIDv0 dag-pb block".into()));
                    }
                    let digest: [u8; 32] = Sha256::digest(payload).into();
                    if digest.as_slice() != &raw_cid[2..34] {
                        return Err(CARError::HashMismatch("CIDv0".into()));
                    }
                    record_foreign_block(
                        &mut seen_foreign,
                        &raw_cid,
                        payload,
                        block_count,
                        limits.max_block_count,
                        "CIDv0",
                    )?;
                }
                FrameCid::ForeignNonBlessed { cid_len } => {
                    let payload = &frame[cid_len..];
                    if payload.len() > limits.max_single_block_bytes {
                        return Err(CARError::BlockTooLarge {
                            len: payload.len(),
                            limit: limits.max_single_block_bytes,
                        });
                    }
                    if policy.rejects_foreign_car_blocks {
                        return Err(CARError::ForeignBlockRejected("foreign CIDv1 block".into()));
                    }
                    record_foreign_block(
                        &mut seen_foreign,
                        &frame[..cid_len],
                        payload,
                        block_count,
                        limits.max_block_count,
                        "foreign CIDv1",
                    )?;
                }
            }
        }

        Ok(ParsedCAR {
            root_cid,
            roots: header.roots,
            block_count,
            total_block_bytes,
            archive_bytes: stream.bytes_consumed(),
        })
    }

    async fn read_header_from_stream<Src: CARByteSource + ?Sized>(
        stream: &mut StreamingReader<'_, Src>,
        limits: &RepositoryLimits,
        policy: &RepositoryReadPolicy,
    ) -> Result<CARHeader, CARError> {
        let Some(header_len_u64) = stream.try_read_varint().await? else {
            return Err(CARError::Truncated);
        };
        let header_len = usize::try_from(header_len_u64).map_err(|_| CARError::VarintOverflow)?;
        if header_len == 0 {
            return Err(CARError::InvalidHeader("zero-length CAR header".into()));
        }
        if header_len > MAXIMUM_HEADER_BYTES {
            return Err(CARError::InvalidHeader(format!(
                "CAR header length {header_len} exceeds limit {MAXIMUM_HEADER_BYTES}"
            )));
        }
        let header_bytes = stream.read_exact(header_len).await?;
        parse_header_cbor(&header_bytes, limits, *policy)
    }
}

fn read_header_from_slice(
    bytes: &[u8],
    cursor: &mut usize,
    limits: &RepositoryLimits,
    policy: RepositoryReadPolicy,
) -> Result<CARHeader, CARError> {
    let Some(header_len_u64) = try_read_slice_varint(bytes, cursor, limits.max_import_car_bytes)?
    else {
        return Err(CARError::Truncated);
    };
    let header_len = usize::try_from(header_len_u64).map_err(|_| CARError::VarintOverflow)?;
    if header_len == 0 {
        return Err(CARError::InvalidHeader("zero-length CAR header".into()));
    }
    if header_len > MAXIMUM_HEADER_BYTES {
        return Err(CARError::InvalidHeader(format!(
            "CAR header length {header_len} exceeds limit {MAXIMUM_HEADER_BYTES}"
        )));
    }
    let header_bytes = read_slice_exact(bytes, cursor, header_len, limits.max_import_car_bytes)?;
    parse_header_cbor(header_bytes, limits, policy)
}

#[inline]
fn try_read_slice_varint(
    bytes: &[u8],
    cursor: &mut usize,
    max_total_bytes: usize,
) -> Result<Option<u64>, CARError> {
    if *cursor >= bytes.len() {
        return Ok(None);
    }
    let mut idx = 0_usize;
    loop {
        if idx >= 9 {
            return Err(CARError::VarintOverflow);
        }
        let pos = *cursor + idx;
        if pos >= max_total_bytes && bytes.len() > max_total_bytes {
            return Err(CARError::Limit(LimitError::Exceeded {
                kind: LimitKind::ImportCarBytes,
                observed: bytes.len(),
                limit: max_total_bytes,
            }));
        }
        let Some(&byte) = bytes.get(pos) else {
            return Err(CARError::Truncated);
        };
        if (byte & 0x80) == 0 {
            let (val, consumed) = varint::decode(&bytes[*cursor..=pos])?;
            *cursor += consumed;
            return Ok(Some(val));
        }
        idx += 1;
    }
}

#[inline]
fn read_slice_exact<'a>(
    bytes: &'a [u8],
    cursor: &mut usize,
    len: usize,
    max_total_bytes: usize,
) -> Result<&'a [u8], CARError> {
    let end = cursor.saturating_add(len);
    if end > max_total_bytes {
        return Err(CARError::Limit(LimitError::Exceeded {
            kind: LimitKind::ImportCarBytes,
            observed: end.max(bytes.len().min(max_total_bytes.saturating_add(1))),
            limit: max_total_bytes,
        }));
    }
    if end > bytes.len() {
        return Err(CARError::Truncated);
    }
    let slice = &bytes[*cursor..end];
    *cursor = end;
    Ok(slice)
}

pub(crate) fn parse_header_cbor(
    bytes: &[u8],
    limits: &RepositoryLimits,
    policy: RepositoryReadPolicy,
) -> Result<CARHeader, CARError> {
    let val = dagcbor::decode(bytes).map_err(|err| CARError::InvalidHeader(err.to_string()))?;
    let Value::Object(map) = val else {
        return Err(CARError::InvalidHeader(
            "CAR header must be a CBOR map".into(),
        ));
    };
    for (key, _) in map.sorted_entries() {
        if key != "version" && key != "roots" {
            return Err(CARError::InvalidHeader(format!(
                "unexpected key {key:?} in CAR header"
            )));
        }
    }
    let version = match map.get("version") {
        Some(Value::Integer(1)) => 1,
        Some(Value::Integer(other)) => return Err(CARError::UnsupportedVersion(*other)),
        _ => {
            return Err(CARError::InvalidHeader(
                "CAR header missing integer version".into(),
            ));
        }
    };
    let Some(Value::Array(roots_arr)) = map.get("roots") else {
        return Err(CARError::InvalidHeader(
            "CAR header missing roots array".into(),
        ));
    };
    if roots_arr.is_empty() {
        return Err(CARError::MissingRoots);
    }
    if policy.requires_single_car_root && roots_arr.len() > 1 {
        return Err(CARError::MultipleRoots {
            count: roots_arr.len(),
        });
    }
    if roots_arr.len() > limits.max_car_roots {
        return Err(CARError::TooManyRoots {
            count: roots_arr.len(),
            limit: limits.max_car_roots,
        });
    }
    let mut roots = Vec::with_capacity(roots_arr.len());
    for item in roots_arr {
        let Value::Link(cid) = item else {
            return Err(CARError::InvalidHeader(
                "CAR root entry must be a CID link".into(),
            ));
        };
        roots.push(cid.clone());
    }
    Ok(CARHeader { version, roots })
}

enum FrameCid {
    V1 { cid: Cid, cid_len: usize },
    V0 { raw_cid: Vec<u8>, cid_len: usize },
    ForeignNonBlessed { cid_len: usize },
}

pub(crate) fn cid_prefix_len(frame: &[u8]) -> Result<usize, CARError> {
    if frame.len() >= 34 && frame[0] == 0x12 && frame[1] == 0x20 {
        return Ok(34);
    }
    let mut off = 0;
    let (version, vlen) = varint::decode(&frame[off..])?;
    off += vlen;
    if version != 1 {
        return Err(CARError::InvalidCid(format!(
            "unsupported CID version {version}"
        )));
    }
    let (_codec, clen) = varint::decode(&frame[off..])?;
    off += clen;
    let (_hash_code, hlen) = varint::decode(&frame[off..])?;
    off += hlen;
    let (digest_len_u64, dlen) = varint::decode(&frame[off..])?;
    off += dlen;
    let digest_len = usize::try_from(digest_len_u64)
        .map_err(|_| CARError::InvalidCid("CID digest length overflow".into()))?;
    if digest_len == 0 || digest_len > 1024 {
        return Err(CARError::InvalidCid(format!(
            "CID digest length {digest_len} out of bounds"
        )));
    }
    let total = off.saturating_add(digest_len);
    if total > frame.len() {
        return Err(CARError::CidOverrunsBlock);
    }
    Ok(total)
}

fn parse_frame_cid(frame: &[u8]) -> Result<FrameCid, CARError> {
    if frame.len() >= 34 && frame[0] == 0x12 && frame[1] == 0x20 {
        return Ok(FrameCid::V0 {
            raw_cid: frame[..34].to_vec(),
            cid_len: 34,
        });
    }
    let cid_len = cid_prefix_len(frame)?;
    match Cid::from_bytes(&frame[..cid_len]) {
        Ok(cid) => Ok(FrameCid::V1 { cid, cid_len }),
        Err(_) => Ok(FrameCid::ForeignNonBlessed { cid_len }),
    }
}

fn verify_v1_cid_hash(cid: &Cid, payload: &[u8]) -> Result<(), CARError> {
    if cid.hash_code() != 0x12 {
        return Err(CARError::InvalidCid(format!(
            "unsupported multihash 0x{:x} in {cid}",
            cid.hash_code()
        )));
    }
    if !cid.matches_content(payload) {
        return Err(CARError::HashMismatch(cid.to_string()));
    }
    Ok(())
}

fn record_foreign_block(
    seen_foreign: &mut HashMap<Vec<u8>, [u8; 32]>,
    raw_cid: &[u8],
    payload: &[u8],
    block_count: usize,
    max_block_count: usize,
    label: &str,
) -> Result<(), CARError> {
    let digest: [u8; 32] = Sha256::digest(payload).into();
    if let Some(prev) = seen_foreign.get(raw_cid) {
        if prev != &digest {
            return Err(CARError::ConflictingDuplicateBlock(label.to_owned()));
        }
        return Ok(());
    }
    let total_seen = block_count.saturating_add(seen_foreign.len());
    if total_seen >= max_block_count {
        return Err(CARError::Limit(crate::error::LimitError::Exceeded {
            kind: crate::error::LimitKind::BlockCount,
            observed: total_seen + 1,
            limit: max_block_count,
        }));
    }
    seen_foreign.insert(raw_cid.to_vec(), digest);
    Ok(())
}

/// Already-accepted blessed blocks, consulted by [`SliceCarFrames`] for the
/// block-count limit and duplicate-consistency checks.
trait SeenBlocks {
    fn seen_count(&self) -> usize;
    fn seen_payload(&self, cid: &Cid) -> Option<&[u8]>;
}

impl SeenBlocks for HashMap<Cid, Vec<u8>> {
    #[inline]
    fn seen_count(&self) -> usize {
        self.len()
    }

    #[inline]
    fn seen_payload(&self, cid: &Cid) -> Option<&[u8]> {
        self.get(cid).map(Vec::as_slice)
    }
}

impl SeenBlocks for HashMap<Cid, &[u8]> {
    #[inline]
    fn seen_count(&self) -> usize {
        self.len()
    }

    #[inline]
    fn seen_payload(&self, cid: &Cid) -> Option<&[u8]> {
        self.get(cid).copied()
    }
}

/// Strict CAR v1 frame reader over a byte slice: the single validation path
/// behind [`PublicRepositoryCAR::import_bytes`] and
/// [`PublicRepositoryCAR::blocks`].
struct SliceCarFrames<'a> {
    bytes: &'a [u8],
    cursor: usize,
    limits: RepositoryLimits,
    policy: RepositoryReadPolicy,
    header: CARHeader,
    root_cid: Cid,
    seen_foreign: HashMap<Vec<u8>, [u8; 32]>,
    total_block_bytes: usize,
    block_count: usize,
}

impl<'a> SliceCarFrames<'a> {
    fn new(
        bytes: &'a [u8],
        limits: &RepositoryLimits,
        policy: RepositoryReadPolicy,
    ) -> Result<Self, CARError> {
        limits.validate()?;
        let mut cursor = 0_usize;
        let header = read_header_from_slice(bytes, &mut cursor, limits, policy)?;
        let root_cid = header
            .roots
            .first()
            .cloned()
            .ok_or(CARError::MissingRoots)?;
        Ok(Self {
            bytes,
            cursor,
            limits: *limits,
            policy,
            header,
            root_cid,
            seen_foreign: HashMap::new(),
            total_block_bytes: 0,
            block_count: 0,
        })
    }

    /// Reads frames until the next blessed block not yet in `seen`.
    ///
    /// Foreign blocks and identical duplicates are validated and consumed.
    /// The caller must record every returned block in `seen` before the next
    /// call, so duplicate detection and the block-count limit stay exact.
    #[allow(clippy::too_many_lines)]
    fn next_new_block<M: SeenBlocks>(
        &mut self,
        seen: &M,
    ) -> Result<Option<(Cid, &'a [u8])>, CARError> {
        let bytes = self.bytes;
        let limits = &self.limits;
        let policy = self.policy;
        while let Some(frame_len_u64) =
            try_read_slice_varint(bytes, &mut self.cursor, limits.max_import_car_bytes)?
        {
            let frame_len = usize::try_from(frame_len_u64).map_err(|_| CARError::VarintOverflow)?;
            if frame_len == 0 {
                return Err(CARError::ZeroLengthBlock);
            }
            if frame_len > limits.max_single_block_bytes.saturating_add(1024) {
                return Err(CARError::BlockTooLarge {
                    len: frame_len,
                    limit: limits.max_single_block_bytes,
                });
            }
            let frame = read_slice_exact(
                bytes,
                &mut self.cursor,
                frame_len,
                limits.max_import_car_bytes,
            )?;
            match parse_frame_cid(frame)? {
                FrameCid::V1 { cid, cid_len } => {
                    let payload = &frame[cid_len..];
                    if payload.len() > limits.max_single_block_bytes {
                        return Err(CARError::BlockTooLarge {
                            len: payload.len(),
                            limit: limits.max_single_block_bytes,
                        });
                    }
                    let is_blessed_dag_cbor = cid.blessed_kind() == Some(BlessedKind::DagCbor);
                    if !is_blessed_dag_cbor {
                        if policy.rejects_foreign_car_blocks {
                            return Err(CARError::ForeignBlockRejected(cid.to_string()));
                        }
                        if cid.hash_code() == 0x12 {
                            verify_v1_cid_hash(&cid, payload)?;
                        }
                        record_foreign_block(
                            &mut self.seen_foreign,
                            &frame[..cid_len],
                            payload,
                            seen.seen_count(),
                            limits.max_block_count,
                            &cid.to_string(),
                        )?;
                        continue;
                    }
                    verify_v1_cid_hash(&cid, payload)?;
                    if let Some(existing) = seen.seen_payload(&cid) {
                        if existing != payload {
                            return Err(CARError::ConflictingDuplicateBlock(cid.to_string()));
                        }
                        continue;
                    }
                    let total_seen = seen.seen_count().saturating_add(self.seen_foreign.len());
                    if total_seen >= limits.max_block_count {
                        return Err(CARError::Limit(LimitError::Exceeded {
                            kind: LimitKind::BlockCount,
                            observed: total_seen + 1,
                            limit: limits.max_block_count,
                        }));
                    }
                    self.total_block_bytes = self.total_block_bytes.saturating_add(payload.len());
                    self.block_count += 1;
                    return Ok(Some((cid, payload)));
                }
                FrameCid::V0 { raw_cid, cid_len } => {
                    let payload = &frame[cid_len..];
                    if payload.len() > limits.max_single_block_bytes {
                        return Err(CARError::BlockTooLarge {
                            len: payload.len(),
                            limit: limits.max_single_block_bytes,
                        });
                    }
                    if policy.rejects_foreign_car_blocks {
                        return Err(CARError::ForeignBlockRejected("CIDv0 dag-pb block".into()));
                    }
                    let digest: [u8; 32] = Sha256::digest(payload).into();
                    if digest.as_slice() != &raw_cid[2..34] {
                        return Err(CARError::HashMismatch("CIDv0".into()));
                    }
                    record_foreign_block(
                        &mut self.seen_foreign,
                        &raw_cid,
                        payload,
                        seen.seen_count(),
                        limits.max_block_count,
                        "CIDv0",
                    )?;
                }
                FrameCid::ForeignNonBlessed { cid_len } => {
                    let payload = &frame[cid_len..];
                    if payload.len() > limits.max_single_block_bytes {
                        return Err(CARError::BlockTooLarge {
                            len: payload.len(),
                            limit: limits.max_single_block_bytes,
                        });
                    }
                    if policy.rejects_foreign_car_blocks {
                        return Err(CARError::ForeignBlockRejected("foreign CIDv1 block".into()));
                    }
                    record_foreign_block(
                        &mut self.seen_foreign,
                        &frame[..cid_len],
                        payload,
                        seen.seen_count(),
                        limits.max_block_count,
                        "foreign CIDv1",
                    )?;
                }
            }
        }
        Ok(None)
    }

    /// Summary of the archive once every frame has been read.
    fn into_parsed(self) -> ParsedCAR {
        ParsedCAR {
            root_cid: self.root_cid,
            roots: self.header.roots,
            block_count: self.block_count,
            total_block_bytes: self.total_block_bytes,
            archive_bytes: self.cursor,
        }
    }
}

/// Zero-copy iterator over the unique blessed DAG-CBOR blocks of a CAR byte
/// buffer, created by [`PublicRepositoryCAR::blocks`].
///
/// Yields `(cid, payload)` with `payload` borrowed from the input buffer.
pub struct CARBlockIter<'a> {
    frames: SliceCarFrames<'a>,
    seen: HashMap<Cid, &'a [u8]>,
    done: bool,
    /// The frame error that ended iteration, kept so `finish` reports it.
    failure: Option<CARError>,
}

impl fmt::Debug for CARBlockIter<'_> {
    fn fmt(&self, f: &mut fmt::Formatter<'_>) -> fmt::Result {
        f.debug_struct("CARBlockIter")
            .field("root_cid", &self.frames.root_cid)
            .field("cursor", &self.frames.cursor)
            .field("block_count", &self.frames.block_count)
            .field("done", &self.done)
            .finish_non_exhaustive()
    }
}

impl<'a> CARBlockIter<'a> {
    /// The validated CAR header.
    pub fn header(&self) -> &CARHeader {
        &self.frames.header
    }

    /// The first header root.
    pub fn root_cid(&self) -> &Cid {
        &self.frames.root_cid
    }

    /// Payload of an already-yielded block, borrowed from the input buffer.
    pub fn get(&self, cid: &Cid) -> Option<&'a [u8]> {
        self.seen.get(cid).copied()
    }

    /// Reads any remaining frames and returns the same [`ParsedCAR`] summary
    /// [`PublicRepositoryCAR::import_bytes`] reports, or the first error.
    ///
    /// The error is returned even when [`Iterator::next`] already yielded it:
    /// an archive that failed part-way never finishes successfully.
    pub fn finish(mut self) -> Result<ParsedCAR, CARError> {
        for block in self.by_ref() {
            block?;
        }
        match self.failure {
            Some(err) => Err(err),
            None => Ok(self.frames.into_parsed()),
        }
    }
}

impl<'a> Iterator for CARBlockIter<'a> {
    type Item = Result<(Cid, &'a [u8]), CARError>;

    fn next(&mut self) -> Option<Self::Item> {
        if self.done {
            return None;
        }
        match self.frames.next_new_block(&self.seen) {
            Ok(Some((cid, payload))) => {
                self.seen.insert(cid.clone(), payload);
                Some(Ok((cid, payload)))
            }
            Ok(None) => {
                self.done = true;
                None
            }
            Err(err) => {
                self.done = true;
                self.failure = Some(err.clone());
                Some(Err(err))
            }
        }
    }
}

impl std::iter::FusedIterator for CARBlockIter<'_> {}

struct StreamingReader<'a, S: CARByteSource + ?Sized> {
    source: &'a mut S,
    buf: Vec<u8>,
    pos: usize,
    eof: bool,
    bytes_consumed: usize,
    max_total_bytes: usize,
}

impl<'a, S: CARByteSource + ?Sized> StreamingReader<'a, S> {
    fn new(source: &'a mut S, max_total_bytes: usize) -> Self {
        Self {
            source,
            buf: Vec::new(),
            pos: 0,
            eof: false,
            bytes_consumed: 0,
            max_total_bytes,
        }
    }

    fn bytes_consumed(&self) -> usize {
        self.bytes_consumed
    }

    fn available(&self) -> usize {
        self.buf.len().saturating_sub(self.pos)
    }

    async fn fill(&mut self) -> Result<bool, CARError> {
        if self.eof {
            return Ok(false);
        }
        if self.pos > 0 {
            self.buf.drain(..self.pos);
            self.pos = 0;
        }
        loop {
            match self.source.next_chunk().await? {
                Some(chunk) if chunk.is_empty() => {}
                Some(chunk) => {
                    let new_total = self
                        .bytes_consumed
                        .saturating_add(self.buf.len())
                        .saturating_add(chunk.len());
                    if new_total > self.max_total_bytes {
                        return Err(CARError::Limit(crate::error::LimitError::Exceeded {
                            kind: crate::error::LimitKind::ImportCarBytes,
                            observed: new_total,
                            limit: self.max_total_bytes,
                        }));
                    }
                    self.buf.extend_from_slice(&chunk);
                    return Ok(true);
                }
                None => {
                    self.eof = true;
                    return Ok(false);
                }
            }
        }
    }

    async fn ensure(&mut self, needed: usize) -> Result<bool, CARError> {
        while self.available() < needed {
            if !self.fill().await? {
                return Ok(false);
            }
        }
        Ok(true)
    }

    async fn try_read_varint(&mut self) -> Result<Option<u64>, CARError> {
        if !self.ensure(1).await? {
            return Ok(None);
        }
        let mut idx = 0;
        loop {
            if idx >= 9 {
                return Err(CARError::VarintOverflow);
            }
            if !self.ensure(idx + 1).await? {
                return Err(CARError::Truncated);
            }
            let byte = self.buf[self.pos + idx];
            if (byte & 0x80) == 0 {
                let (val, consumed) = varint::decode(&self.buf[self.pos..=self.pos + idx])?;
                self.pos += consumed;
                self.bytes_consumed = self.bytes_consumed.saturating_add(consumed);
                return Ok(Some(val));
            }
            idx += 1;
        }
    }

    async fn read_exact(&mut self, len: usize) -> Result<Vec<u8>, CARError> {
        if self.bytes_consumed.saturating_add(len) > self.max_total_bytes {
            return Err(CARError::Limit(crate::error::LimitError::Exceeded {
                kind: crate::error::LimitKind::ImportCarBytes,
                observed: self.bytes_consumed.saturating_add(len),
                limit: self.max_total_bytes,
            }));
        }
        if !self.ensure(len).await? {
            return Err(CARError::Truncated);
        }
        let slice = self.buf[self.pos..self.pos + len].to_vec();
        self.pos += len;
        self.bytes_consumed = self.bytes_consumed.saturating_add(len);
        Ok(slice)
    }
}

/// Low-level CAR v1 reader mirroring `Sources/PetrelCore/CARReader.swift`
/// (`CARReader` + `CARStrictnessTests`), supporting both CIDv0 and CIDv1 frames
/// with strict bounds, hash verification, and duplicate checking.
#[derive(Debug, Clone, PartialEq, Eq)]
pub struct CARReader {
    pub version: i64,
    pub roots: Vec<Cid>,
    pub raw_roots: Vec<Vec<u8>>,
    /// Blocks keyed by CIDv1 where representable.
    pub blocks: BTreeMap<Cid, Vec<u8>>,
    /// Raw block index keyed by exact raw CID bytes (supports both CIDv0 and CIDv1).
    pub raw_blocks: BTreeMap<Vec<u8>, Vec<u8>>,
}

impl CARReader {
    /// Parses a complete CAR v1 archive from bytes following `CARReader.swift`
    /// under [`RepositoryLimits::network_scale`].
    pub fn parse(data: &[u8]) -> Result<Self, CARReaderError> {
        Self::parse_with_limits(data, &RepositoryLimits::network_scale())
    }

    /// Parses a complete CAR v1 archive enforcing explicit [`RepositoryLimits`]
    /// (`max_import_car_bytes`, header cap, `max_single_block_bytes`, `max_block_count`).
    #[allow(clippy::too_many_lines)]
    pub fn parse_with_limits(
        data: &[u8],
        limits: &RepositoryLimits,
    ) -> Result<Self, CARReaderError> {
        parse_car_reader_internal(data, limits, true)
    }
}

#[allow(clippy::too_many_lines)]
fn parse_car_reader_internal(
    data: &[u8],
    limits: &RepositoryLimits,
    collect_raw_blocks: bool,
) -> Result<CARReader, CARReaderError> {
    limits
        .validate()
        .map_err(|err| CARReaderError::InvalidHeader(err.to_string()))?;
    if data.len() > limits.max_import_car_bytes {
        return Err(CARReaderError::Limit(LimitError::Exceeded {
            kind: LimitKind::ImportCarBytes,
            observed: data.len(),
            limit: limits.max_import_car_bytes,
        }));
    }

    let mut cursor: usize = 0;

    let header_len_u64 = read_car_reader_varint(data, &mut cursor)?;
    let header_len = usize::try_from(header_len_u64).map_err(|_| CARReaderError::InvalidVarint)?;
    if header_len > MAXIMUM_HEADER_BYTES {
        return Err(CARReaderError::InvalidHeader(format!(
            "CAR header size {header_len} exceeds limit {MAXIMUM_HEADER_BYTES}"
        )));
    }
    if header_len == 0 || cursor.saturating_add(header_len) > data.len() {
        return Err(CARReaderError::Truncated);
    }
    let header_bytes = &data[cursor..cursor + header_len];
    cursor += header_len;

    let header_val = dagcbor::decode(header_bytes)
        .map_err(|err| CARReaderError::InvalidHeader(err.to_string()))?;
    let Value::Object(map) = header_val else {
        return Err(CARReaderError::InvalidHeader(
            "header must be a CBOR map".into(),
        ));
    };
    for (key, _) in map.sorted_entries() {
        if key != "version" && key != "roots" {
            return Err(CARReaderError::InvalidHeader(format!(
                "unexpected key {key:?} in header"
            )));
        }
    }
    let version = match map.get("version") {
        Some(Value::Integer(1)) => 1,
        Some(Value::Integer(other)) => return Err(CARReaderError::UnsupportedVersion(*other)),
        _ => {
            return Err(CARReaderError::InvalidHeader(
                "missing integer version".into(),
            ));
        }
    };
    let Some(Value::Array(roots_arr)) = map.get("roots") else {
        return Err(CARReaderError::InvalidHeader("missing roots array".into()));
    };
    if roots_arr.is_empty() {
        return Err(CARReaderError::MissingRoots);
    }

    let mut roots = Vec::with_capacity(roots_arr.len());
    let mut raw_roots = Vec::with_capacity(if collect_raw_blocks {
        roots_arr.len()
    } else {
        0
    });
    for item in roots_arr {
        let Value::Link(cid) = item else {
            return Err(CARReaderError::InvalidHeader(
                "root entry must be a CID link".into(),
            ));
        };
        if collect_raw_blocks {
            raw_roots.push(cid.as_bytes().to_vec());
        }
        roots.push(cid.clone());
    }

    let mut blocks: BTreeMap<Cid, Vec<u8>> = BTreeMap::new();
    let mut raw_blocks: BTreeMap<Vec<u8>, Vec<u8>> = BTreeMap::new();
    let mut seen_v0_digests: HashMap<[u8; 34], [u8; 32]> = HashMap::new();

    while cursor < data.len() {
        let block_len_u64 = read_car_reader_varint(data, &mut cursor)?;
        let block_len =
            usize::try_from(block_len_u64).map_err(|_| CARReaderError::InvalidVarint)?;
        if block_len == 0 {
            return Err(CARReaderError::InvalidCid("zero-length block frame".into()));
        }
        if cursor.saturating_add(block_len) > data.len() {
            return Err(CARReaderError::Truncated);
        }
        let frame = &data[cursor..cursor + block_len];
        cursor += block_len;

        if frame.len() >= 34 && frame[0] == 0x12 && frame[1] == 0x20 {
            // CIDv0: sha2-256 multihash (34 bytes).
            let raw_cid: [u8; 34] = frame[..34].try_into().expect("slice len checked >= 34");
            let payload = &frame[34..];
            if payload.len() > limits.max_single_block_bytes {
                return Err(CARReaderError::Limit(LimitError::Exceeded {
                    kind: LimitKind::SingleBlockBytes,
                    observed: payload.len(),
                    limit: limits.max_single_block_bytes,
                }));
            }
            let digest: [u8; 32] = Sha256::digest(payload).into();
            if digest.as_slice() != &raw_cid[2..34] {
                return Err(CARReaderError::HashMismatch("CIDv0".into()));
            }
            if let Some(prev_digest) = seen_v0_digests.get(&raw_cid) {
                if prev_digest != &digest {
                    return Err(CARReaderError::ConflictingDuplicateBlock("CIDv0".into()));
                }
            } else {
                let total_seen = blocks.len().saturating_add(seen_v0_digests.len());
                if total_seen >= limits.max_block_count {
                    return Err(CARReaderError::Limit(LimitError::Exceeded {
                        kind: LimitKind::BlockCount,
                        observed: total_seen + 1,
                        limit: limits.max_block_count,
                    }));
                }
                seen_v0_digests.insert(raw_cid, digest);
                if collect_raw_blocks {
                    raw_blocks.insert(raw_cid.to_vec(), payload.to_vec());
                }
            }
            continue;
        }

        let (cid, cid_len) = parse_cid_for_car_reader(frame)?;
        if cid_len > frame.len() {
            return Err(CARReaderError::Truncated);
        }
        let payload = &frame[cid_len..];
        if payload.len() > limits.max_single_block_bytes {
            return Err(CARReaderError::Limit(LimitError::Exceeded {
                kind: LimitKind::SingleBlockBytes,
                observed: payload.len(),
                limit: limits.max_single_block_bytes,
            }));
        }
        if cid.hash_code() != 0x12 {
            return Err(CARReaderError::UnsupportedMultihash(cid.hash_code()));
        }
        if !cid.matches_content(payload) {
            return Err(CARReaderError::HashMismatch(cid.to_string()));
        }
        if let Some(existing) = blocks.get(&cid) {
            if existing.as_slice() != payload {
                return Err(CARReaderError::ConflictingDuplicateBlock(cid.to_string()));
            }
        } else {
            let total_seen = blocks.len().saturating_add(seen_v0_digests.len());
            if total_seen >= limits.max_block_count {
                return Err(CARReaderError::Limit(LimitError::Exceeded {
                    kind: LimitKind::BlockCount,
                    observed: total_seen + 1,
                    limit: limits.max_block_count,
                }));
            }
            if collect_raw_blocks {
                raw_blocks.insert(cid.as_bytes().to_vec(), payload.to_vec());
            }
            blocks.insert(cid, payload.to_vec());
        }
    }

    Ok(CARReader {
        version,
        roots,
        raw_roots,
        blocks,
        raw_blocks,
    })
}

fn read_car_reader_varint(data: &[u8], cursor: &mut usize) -> Result<u64, CARReaderError> {
    let slice = &data[*cursor..];
    match varint::decode(slice) {
        Ok((val, len)) => {
            *cursor += len;
            Ok(val)
        }
        Err(CARError::Truncated) => Err(CARReaderError::Truncated),
        Err(CARError::NonCanonicalVarint | CARError::VarintOverflow) => {
            Err(CARReaderError::InvalidVarint)
        }
        Err(other) => Err(CARReaderError::InvalidHeader(other.to_string())),
    }
}

fn parse_cid_for_car_reader(frame: &[u8]) -> Result<(Cid, usize), CARReaderError> {
    // Inspect varint fields and slice exact CID bytes (`&frame[..total]`) before
    // constructing `Cid`.
    let mut off = 0;
    let version = read_u64_varint_prefix(frame, &mut off)?;
    if version != 1 {
        return Err(CARReaderError::InvalidCid(format!(
            "unsupported CID version {version}"
        )));
    }
    let _codec = read_u64_varint_prefix(frame, &mut off)?;
    let hash_code = read_u64_varint_prefix(frame, &mut off)?;
    if hash_code != 0x12 {
        return Err(CARReaderError::UnsupportedMultihash(hash_code));
    }
    let digest_len_u64 = read_u64_varint_prefix(frame, &mut off)?;
    let digest_len = usize::try_from(digest_len_u64)
        .map_err(|_| CARReaderError::InvalidCid("digest length overflow".into()))?;
    let total = off.saturating_add(digest_len);
    if total > frame.len() {
        return Err(CARReaderError::Truncated);
    }
    let cid = Cid::from_bytes(&frame[..total])
        .map_err(|err| CARReaderError::InvalidCid(err.to_string()))?;
    Ok((cid, total))
}

fn read_u64_varint_prefix(data: &[u8], cursor: &mut usize) -> Result<u64, CARReaderError> {
    let (val, len) = varint::decode(&data[*cursor..]).map_err(|err| match err {
        CARError::Truncated => CARReaderError::Truncated,
        _ => CARReaderError::InvalidVarint,
    })?;
    *cursor += len;
    Ok(val)
}

/// Convenience parsed repository archive mirroring `Sources/Petrel/Core/CAR/CARRepository.swift`
/// and `MSTTraverser.swift` (cycle detection, max depth 128, key ordering).
#[derive(Debug, Clone, PartialEq, Eq)]
pub struct CARRepository {
    pub did: String,
    pub version: i64,
    pub rev: Option<String>,
    pub data_cid: Cid,
    pub prev_cid: Option<Cid>,
    pub sig: Option<Vec<u8>>,
    pub collections: BTreeMap<String, BTreeMap<String, Cid>>,
    pub records: BTreeMap<String, Arc<[u8]>>,
}

/// Alias preserving legacy naming in tests.
pub type CARArchive = CARRepository;

impl CARRepository {
    /// Parses a repository CAR v1 archive without cryptographic signature verification,
    /// validating commit structure and traversing the MST with cycle detection,
    /// max depth 128, prefix bounds, strictly increasing `collection/rkey` keys, and
    /// [`RepositoryLimits::network_scale`].
    pub fn parse(data: &[u8]) -> Result<Self, CARReaderError> {
        Self::parse_with_limits(data, &RepositoryLimits::network_scale())
    }

    /// Parses a repository CAR v1 archive enforcing explicit [`RepositoryLimits`].
    #[allow(clippy::too_many_lines)]
    pub fn parse_with_limits(
        data: &[u8],
        limits: &RepositoryLimits,
    ) -> Result<Self, CARReaderError> {
        // Blocks are borrowed from `data`; only reachable records are copied out.
        Self::parse_with_block_storage::<&[u8]>(data, limits)
    }

    /// [`Self::parse_with_limits`] over a block map whose values are `B`.
    fn parse_with_block_storage<'a, B: From<&'a [u8]> + AsRef<[u8]>>(
        data: &'a [u8],
        limits: &RepositoryLimits,
    ) -> Result<Self, CARReaderError> {
        let mut sink = RetainedRecordSink::default();
        let commit = walk_repository::<B, _>(data, limits, &mut sink)?;
        Ok(Self {
            did: commit.did,
            version: commit.version,
            rev: commit.rev,
            data_cid: commit.data_cid,
            prev_cid: commit.prev_cid,
            sig: commit.sig,
            collections: sink.collections,
            records: sink.records,
        })
    }

    /// Walks a repository CAR v1 archive with [`RepositoryLimits::network_scale`],
    /// calling `visitor` once per MST entry in key order. See
    /// [`Self::visit_records_with_limits`].
    ///
    /// # Errors
    ///
    /// Returns the same [`CARReaderError`] as [`Self::parse`] for the same input,
    /// converted into `E`, or the first error `visitor` returns.
    pub fn visit_records<E, F>(data: &[u8], visitor: F) -> Result<CARRepositoryCommit, E>
    where
        E: From<CARReaderError>,
        F: FnMut(CARRecordVisit<'_>) -> Result<(), E>,
    {
        Self::visit_records_with_limits(data, &RepositoryLimits::network_scale(), visitor)
    }

    /// Walks a repository CAR v1 archive with the same verification as
    /// [`Self::parse_with_limits`] (every block hash, commit structure, MST cycle,
    /// depth, prefix, key-order, CID and limit checks), calling `visitor` once per
    /// MST entry in strictly increasing key order.
    ///
    /// Record bytes are borrowed from `data`. No per-path or per-collection index
    /// is built and no record bytes are copied; callers that need those indexes
    /// use [`Self::parse_with_limits`].
    ///
    /// The walk is incremental: `visitor` may already have seen some entries
    /// when a later block fails verification. Discard anything collected from
    /// the visitor when this returns `Err`.
    ///
    /// # Errors
    ///
    /// Returns the same [`CARReaderError`] as [`Self::parse_with_limits`] for the
    /// same input and limits, converted into `E`, or the first error `visitor`
    /// returns, which stops the walk.
    pub fn visit_records_with_limits<E, F>(
        data: &[u8],
        limits: &RepositoryLimits,
        visitor: F,
    ) -> Result<CARRepositoryCommit, E>
    where
        E: From<CARReaderError>,
        F: FnMut(CARRecordVisit<'_>) -> Result<(), E>,
    {
        let mut sink = VisitorSink { visitor };
        walk_repository::<&[u8], _>(data, limits, &mut sink)
    }
}

/// Commit fields of a repository CAR, returned by
/// [`CARRepository::visit_records_with_limits`]. The signature is not verified.
#[derive(Debug, Clone, PartialEq, Eq)]
#[non_exhaustive]
pub struct CARRepositoryCommit {
    pub did: String,
    pub version: i64,
    pub rev: Option<String>,
    pub data_cid: Cid,
    pub prev_cid: Option<Cid>,
    pub sig: Option<Vec<u8>>,
}

/// One MST entry seen by [`CARRepository::visit_records_with_limits`].
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
#[non_exhaustive]
pub struct CARRecordVisit<'a> {
    /// Full MST key, `collection/rkey`.
    pub key: &'a str,
    /// Collection NSID part of `key`.
    pub collection: &'a str,
    /// Record key part of `key`.
    pub rkey: &'a str,
    /// Record CID the MST entry points at.
    pub cid: &'a Cid,
    /// Hash-verified record block borrowed from the archive, or `None` when the
    /// archive omits that block (a partial CAR).
    pub bytes: Option<&'a [u8]>,
}

/// Receives each MST entry after every check for that entry has passed.
trait MstEntrySink {
    type Error: From<CARReaderError>;

    fn entry(
        &mut self,
        key: &str,
        slash: usize,
        cid: Cid,
        bytes: Option<&[u8]>,
    ) -> Result<(), Self::Error>;
}

/// Builds the retained indexes of [`CARRepository`].
#[derive(Default)]
struct RetainedRecordSink {
    collections: BTreeMap<String, BTreeMap<String, Cid>>,
    records: BTreeMap<String, Arc<[u8]>>,
    /// One shared copy per record CID, so keys pointing at the same block share it.
    record_arcs: HashMap<Cid, Arc<[u8]>>,
}

impl MstEntrySink for RetainedRecordSink {
    type Error = CARReaderError;

    fn entry(
        &mut self,
        key: &str,
        slash: usize,
        cid: Cid,
        bytes: Option<&[u8]>,
    ) -> Result<(), CARReaderError> {
        if let Some(record_bytes) = bytes {
            let shared = Arc::clone(
                self.record_arcs
                    .entry(cid.clone())
                    .or_insert_with(|| Arc::from(record_bytes)),
            );
            self.records.insert(key.to_owned(), shared);
        }
        self.collections
            .entry(key[..slash].to_owned())
            .or_default()
            .insert(key[slash + 1..].to_owned(), cid);
        Ok(())
    }
}

struct VisitorSink<F> {
    visitor: F,
}

impl<E, F> MstEntrySink for VisitorSink<F>
where
    E: From<CARReaderError>,
    F: FnMut(CARRecordVisit<'_>) -> Result<(), E>,
{
    type Error = E;

    fn entry(&mut self, key: &str, slash: usize, cid: Cid, bytes: Option<&[u8]>) -> Result<(), E> {
        (self.visitor)(CARRecordVisit {
            key,
            collection: &key[..slash],
            rkey: &key[slash + 1..],
            cid: &cid,
            bytes,
        })
    }
}

/// Verifies every block of `data`, parses the commit, and walks the MST,
/// passing each entry to `sink`.
fn walk_repository<'a, B: From<&'a [u8]> + AsRef<[u8]>, S: MstEntrySink>(
    data: &'a [u8],
    limits: &RepositoryLimits,
    sink: &mut S,
) -> Result<CARRepositoryCommit, S::Error> {
    let (roots, blocks) = parse_car_blocks::<B>(data, limits)?;
    let commit = parse_repository_commit(&roots, &blocks, limits)?;

    let mut state = MstTraverseState {
        visited: HashSet::new(),
        mst_node_count: 0,
        visited_record_count: 0,
        materialized_record_bytes: 0,
        max_mst_depth: limits.max_mst_depth.min(MAXIMUM_MST_TRAVERSAL_DEPTH),
        max_mst_node_count: limits.max_mst_node_count,
        max_record_count: limits.max_record_count,
        max_materialized_record_bytes: limits.max_import_car_bytes,
        last_key: None,
    };

    traverse_mst_node(&commit.data_cid, &blocks, 0, &mut state, sink)?;
    Ok(commit)
}

#[allow(clippy::too_many_lines)]
fn parse_repository_commit<B: AsRef<[u8]>>(
    roots: &[Cid],
    blocks: &HashMap<Cid, B>,
    limits: &RepositoryLimits,
) -> Result<CARRepositoryCommit, CARReaderError> {
    if roots.len() > limits.max_car_roots {
        return Err(CARReaderError::InvalidHeader(format!(
            "CAR root count {} exceeds limit {}",
            roots.len(),
            limits.max_car_roots
        )));
    }
    let root = roots.first().ok_or(CARReaderError::MissingRoots)?.clone();
    if root.blessed_kind() != Some(BlessedKind::DagCbor) {
        return Err(CARReaderError::InvalidCid(format!(
            "commit root CID must be blessed dag-cbor: {root}"
        )));
    }
    let commit_bytes = blocks
        .get(&root)
        .ok_or_else(|| CARReaderError::MissingBlock(root.to_string()))?;
    let commit_val = dagcbor::decode_with(commit_bytes.as_ref(), dagcbor::Limits::REPOSITORY_BLOCK)
        .map_err(|err| CARReaderError::InvalidHeader(err.to_string()))?;
    let Value::Object(commit_map) = commit_val else {
        return Err(CARReaderError::InvalidHeader(
            "commit must be a CBOR map".into(),
        ));
    };
    let did = match commit_map.get("did") {
        Some(Value::String(s)) => s.clone(),
        _ => return Err(CARReaderError::InvalidHeader("commit missing did".into())),
    };
    let version = match commit_map.get("version") {
        Some(Value::Integer(v)) => *v,
        _ => {
            return Err(CARReaderError::InvalidHeader(
                "commit missing version".into(),
            ));
        }
    };
    let rev = match commit_map.get("rev") {
        Some(Value::String(s)) => Some(s.clone()),
        None => None,
        _ => {
            return Err(CARReaderError::InvalidHeader(
                "commit rev must be string".into(),
            ));
        }
    };
    let data_cid = match commit_map.get("data") {
        Some(Value::Link(cid)) => cid.clone(),
        _ => {
            return Err(CARReaderError::InvalidHeader(
                "commit missing data link".into(),
            ));
        }
    };
    if data_cid.blessed_kind() != Some(BlessedKind::DagCbor) {
        return Err(CARReaderError::InvalidCid(format!(
            "commit data CID must be blessed dag-cbor: {data_cid}"
        )));
    }
    let prev_cid = match commit_map.get("prev") {
        Some(Value::Link(cid)) => Some(cid.clone()),
        Some(Value::Null) | None => None,
        _ => {
            return Err(CARReaderError::InvalidHeader(
                "commit prev must be link or null".into(),
            ));
        }
    };
    if let Some(prev) = &prev_cid
        && prev.blessed_kind() != Some(BlessedKind::DagCbor)
    {
        return Err(CARReaderError::InvalidCid(format!(
            "commit prev CID must be blessed dag-cbor: {prev}"
        )));
    }
    let sig = match commit_map.get("sig") {
        Some(Value::Bytes(b)) => Some(b.clone()),
        None => None,
        _ => {
            return Err(CARReaderError::InvalidHeader(
                "commit sig must be bytes".into(),
            ));
        }
    };

    Ok(CARRepositoryCommit {
        did,
        version,
        rev,
        data_cid,
        prev_cid,
        sig,
    })
}

type ParsedCarBlocks<B> = (Vec<Cid>, HashMap<Cid, B>);

/// Reads and verifies every block of `data`, storing payloads as `B`
/// (`&[u8]` borrows from `data`; `Arc<[u8]>` copies).
#[allow(clippy::too_many_lines)]
fn parse_car_blocks<'a, B: From<&'a [u8]> + AsRef<[u8]>>(
    data: &'a [u8],
    limits: &RepositoryLimits,
) -> Result<ParsedCarBlocks<B>, CARReaderError> {
    limits
        .validate()
        .map_err(|err| CARReaderError::InvalidHeader(err.to_string()))?;
    if data.len() > limits.max_import_car_bytes {
        return Err(CARReaderError::Limit(LimitError::Exceeded {
            kind: LimitKind::ImportCarBytes,
            observed: data.len(),
            limit: limits.max_import_car_bytes,
        }));
    }

    let mut cursor: usize = 0;
    let header_len_u64 = read_car_reader_varint(data, &mut cursor)?;
    let header_len = usize::try_from(header_len_u64).map_err(|_| CARReaderError::InvalidVarint)?;
    if header_len > MAXIMUM_HEADER_BYTES {
        return Err(CARReaderError::InvalidHeader(format!(
            "CAR header size {header_len} exceeds limit {MAXIMUM_HEADER_BYTES}"
        )));
    }
    if header_len == 0 || cursor.saturating_add(header_len) > data.len() {
        return Err(CARReaderError::Truncated);
    }
    let header_bytes = &data[cursor..cursor + header_len];
    cursor += header_len;

    let header_val = dagcbor::decode(header_bytes)
        .map_err(|err| CARReaderError::InvalidHeader(err.to_string()))?;
    let Value::Object(map) = header_val else {
        return Err(CARReaderError::InvalidHeader(
            "header must be a CBOR map".into(),
        ));
    };
    for (key, _) in map.sorted_entries() {
        if key != "version" && key != "roots" {
            return Err(CARReaderError::InvalidHeader(format!(
                "unexpected key {key:?} in header"
            )));
        }
    }
    match map.get("version") {
        Some(Value::Integer(1)) => {}
        Some(Value::Integer(other)) => return Err(CARReaderError::UnsupportedVersion(*other)),
        _ => {
            return Err(CARReaderError::InvalidHeader(
                "missing integer version".into(),
            ));
        }
    }
    let Some(Value::Array(roots_arr)) = map.get("roots") else {
        return Err(CARReaderError::InvalidHeader("missing roots array".into()));
    };
    if roots_arr.is_empty() {
        return Err(CARReaderError::MissingRoots);
    }

    let mut roots = Vec::with_capacity(roots_arr.len());
    for item in roots_arr {
        let Value::Link(cid) = item else {
            return Err(CARReaderError::InvalidHeader(
                "root entry must be a CID link".into(),
            ));
        };
        roots.push(cid.clone());
    }

    let est_blocks = (data.len() / 512).clamp(16, 8192);
    let mut blocks: HashMap<Cid, B> =
        HashMap::with_capacity(est_blocks.min(limits.max_block_count));
    let mut seen_v0_digests: HashMap<[u8; 34], [u8; 32]> = HashMap::new();

    while cursor < data.len() {
        let block_len_u64 = read_car_reader_varint(data, &mut cursor)?;
        let block_len =
            usize::try_from(block_len_u64).map_err(|_| CARReaderError::InvalidVarint)?;
        if block_len == 0 {
            return Err(CARReaderError::InvalidCid("zero-length block frame".into()));
        }
        if cursor.saturating_add(block_len) > data.len() {
            return Err(CARReaderError::Truncated);
        }
        let frame = &data[cursor..cursor + block_len];
        cursor += block_len;

        if frame.len() >= 34 && frame[0] == 0x12 && frame[1] == 0x20 {
            let raw_cid: [u8; 34] = frame[..34].try_into().expect("slice len checked >= 34");
            let payload = &frame[34..];
            if payload.len() > limits.max_single_block_bytes {
                return Err(CARReaderError::Limit(LimitError::Exceeded {
                    kind: LimitKind::SingleBlockBytes,
                    observed: payload.len(),
                    limit: limits.max_single_block_bytes,
                }));
            }
            let digest: [u8; 32] = Sha256::digest(payload).into();
            if digest.as_slice() != &raw_cid[2..34] {
                return Err(CARReaderError::HashMismatch("CIDv0".into()));
            }
            if let Some(prev_digest) = seen_v0_digests.get(&raw_cid) {
                if prev_digest != &digest {
                    return Err(CARReaderError::ConflictingDuplicateBlock("CIDv0".into()));
                }
            } else {
                let total_seen = blocks.len().saturating_add(seen_v0_digests.len());
                if total_seen >= limits.max_block_count {
                    return Err(CARReaderError::Limit(LimitError::Exceeded {
                        kind: LimitKind::BlockCount,
                        observed: total_seen + 1,
                        limit: limits.max_block_count,
                    }));
                }
                seen_v0_digests.insert(raw_cid, digest);
            }
            continue;
        }

        let (cid, cid_len) = parse_cid_for_car_reader(frame)?;
        if cid_len > frame.len() {
            return Err(CARReaderError::Truncated);
        }
        let payload = &frame[cid_len..];
        if payload.len() > limits.max_single_block_bytes {
            return Err(CARReaderError::Limit(LimitError::Exceeded {
                kind: LimitKind::SingleBlockBytes,
                observed: payload.len(),
                limit: limits.max_single_block_bytes,
            }));
        }
        if cid.hash_code() != 0x12 {
            return Err(CARReaderError::UnsupportedMultihash(cid.hash_code()));
        }
        if !cid.matches_content(payload) {
            return Err(CARReaderError::HashMismatch(cid.to_string()));
        }
        if let Some(existing) = blocks.get(&cid) {
            if existing.as_ref() != payload {
                return Err(CARReaderError::ConflictingDuplicateBlock(cid.to_string()));
            }
        } else {
            let total_seen = blocks.len().saturating_add(seen_v0_digests.len());
            if total_seen >= limits.max_block_count {
                return Err(CARReaderError::Limit(LimitError::Exceeded {
                    kind: LimitKind::BlockCount,
                    observed: total_seen + 1,
                    limit: limits.max_block_count,
                }));
            }
            blocks.insert(cid, B::from(payload));
        }
    }

    Ok((roots, blocks))
}

struct MstTraverseState {
    visited: HashSet<Cid>,
    mst_node_count: usize,
    visited_record_count: usize,
    materialized_record_bytes: usize,
    max_mst_depth: usize,
    max_mst_node_count: usize,
    max_record_count: usize,
    max_materialized_record_bytes: usize,
    last_key: Option<String>,
}

/// Checks one MST node (CID kind, depth, cycle, node-count limit) and decodes it.
fn load_mst_node<B: AsRef<[u8]>>(
    node_cid: &Cid,
    blocks: &HashMap<Cid, B>,
    depth: usize,
    state: &mut MstTraverseState,
) -> Result<MstNodeView, CARReaderError> {
    if node_cid.blessed_kind() != Some(BlessedKind::DagCbor) {
        return Err(CARReaderError::InvalidCid(format!(
            "MST node CID must be blessed dag-cbor: {node_cid}"
        )));
    }
    if depth > state.max_mst_depth {
        return Err(CARReaderError::MstDepthLimitExceeded);
    }
    if !state.visited.insert(node_cid.clone()) {
        return Err(CARReaderError::MstCycle(node_cid.to_string()));
    }
    state.mst_node_count = state.mst_node_count.saturating_add(1);
    if state.mst_node_count > state.max_mst_node_count {
        return Err(CARReaderError::Limit(LimitError::Exceeded {
            kind: LimitKind::MstNodeCount,
            observed: state.mst_node_count,
            limit: state.max_mst_node_count,
        }));
    }
    let node_bytes = blocks
        .get(node_cid)
        .ok_or_else(|| CARReaderError::MissingBlock(node_cid.to_string()))?;
    decode_mst_node(
        node_bytes.as_ref(),
        MstKeySyntax::TwoSegment,
        &RepositoryReadPolicy::strict(),
        true,
    )
    .map_err(|err| match err {
        MstError::KeyOrderViolation { previous, next } => CARReaderError::InvalidMstOrder(format!(
            "{next:?} is not strictly greater than {previous:?}"
        )),
        MstError::UnblessedLink(cid) => {
            CARReaderError::InvalidCid(format!("unblessed non-dag-cbor CID link in MST: {cid}"))
        }
        other => CARReaderError::InvalidMstNode(other.to_string()),
    })
}

/// Checks one MST entry (global key order, `collection/rkey` shape, record-count
/// and materialized-bytes limits) and records it as the last key. Returns the
/// position of the `/` and the borrowed record block, if present.
fn check_mst_entry<'b, B: AsRef<[u8]>>(
    key: String,
    value: &Cid,
    blocks: &'b HashMap<Cid, B>,
    state: &mut MstTraverseState,
) -> Result<(usize, Option<&'b [u8]>), CARReaderError> {
    if let Some(prev) = state.last_key.as_ref()
        && &key <= prev
    {
        return Err(CARReaderError::InvalidMstOrder(format!(
            "{key:?} is not strictly greater than {prev:?}"
        )));
    }

    let slash = key.find('/').ok_or_else(|| {
        CARReaderError::InvalidMstNode(format!("key missing collection/rkey '/': {key}"))
    })?;
    if state.visited_record_count >= state.max_record_count {
        return Err(CARReaderError::Limit(LimitError::Exceeded {
            kind: LimitKind::RecordCount,
            observed: state.visited_record_count + 1,
            limit: state.max_record_count,
        }));
    }
    state.visited_record_count = state.visited_record_count.saturating_add(1);
    state.materialized_record_bytes = state
        .materialized_record_bytes
        .saturating_add(key.len().saturating_mul(2));
    if state.materialized_record_bytes > state.max_materialized_record_bytes {
        return Err(CARReaderError::Limit(LimitError::Exceeded {
            kind: LimitKind::ImportCarBytes,
            observed: state.materialized_record_bytes,
            limit: state.max_materialized_record_bytes,
        }));
    }
    let record_bytes = blocks.get(value).map(AsRef::as_ref);
    if let Some(record_bytes) = record_bytes {
        state.materialized_record_bytes = state
            .materialized_record_bytes
            .saturating_add(record_bytes.len());
        if state.materialized_record_bytes > state.max_materialized_record_bytes {
            return Err(CARReaderError::Limit(LimitError::Exceeded {
                kind: LimitKind::ImportCarBytes,
                observed: state.materialized_record_bytes,
                limit: state.max_materialized_record_bytes,
            }));
        }
    }
    state.last_key = Some(key);
    Ok((slash, record_bytes))
}

fn traverse_mst_node<B: AsRef<[u8]>, S: MstEntrySink>(
    node_cid: &Cid,
    blocks: &HashMap<Cid, B>,
    depth: usize,
    state: &mut MstTraverseState,
    sink: &mut S,
) -> Result<(), S::Error> {
    let view = load_mst_node(node_cid, blocks, depth, state)?;

    if let Some(left_cid) = view.left {
        traverse_mst_node(&left_cid, blocks, depth + 1, state, sink)?;
    }

    for entry in view.entries {
        let (slash, record_bytes) = check_mst_entry(entry.key, &entry.value, blocks, state)?;
        let key = state
            .last_key
            .as_deref()
            .expect("check_mst_entry stores the key it accepted");
        sink.entry(key, slash, entry.value, record_bytes)?;

        if let Some(right_cid) = entry.tree {
            traverse_mst_node(&right_cid, blocks, depth + 1, state, sink)?;
        }
    }

    Ok(())
}

#[cfg(test)]
mod tests {
    use super::*;

    /// Deterministic xorshift64* generator.
    struct Rng(u64);

    impl Rng {
        fn next_u64(&mut self) -> u64 {
            let mut x = self.0;
            x ^= x >> 12;
            x ^= x << 25;
            x ^= x >> 27;
            self.0 = x;
            x.wrapping_mul(0x2545_F491_4F6C_DD1D)
        }

        fn below(&mut self, n: usize) -> usize {
            usize::try_from(self.next_u64() % n as u64).unwrap()
        }

        fn byte(&mut self) -> u8 {
            self.next_u64().to_le_bytes()[0]
        }
    }

    fn frame(cid_bytes: &[u8], payload: &[u8]) -> Vec<u8> {
        let mut out = Vec::new();
        varint::push_varint((cid_bytes.len() + payload.len()) as u64, &mut out).unwrap();
        out.extend_from_slice(cid_bytes);
        out.extend_from_slice(payload);
        out
    }

    fn header(roots: &[Cid]) -> Vec<u8> {
        let mut map = BTreeMap::new();
        map.insert("version".to_owned(), Value::Integer(1));
        map.insert(
            "roots".to_owned(),
            Value::Array(roots.iter().cloned().map(Value::Link).collect()),
        );
        let bytes = dagcbor::encode(&Value::Object(map.into()));
        let mut out = Vec::new();
        varint::push_varint(bytes.len() as u64, &mut out).unwrap();
        out.extend_from_slice(&bytes);
        out
    }

    fn dag_cbor_payload(rng: &mut Rng) -> Vec<u8> {
        let len = rng.below(260);
        let text: String = (0..len)
            .map(|_| char::from(b'a' + u8::try_from(rng.below(26)).unwrap()))
            .collect();
        dagcbor::encode(&Value::String(text))
    }

    /// A random CAR mixing blessed blocks, identical/conflicting duplicates,
    /// raw (foreign CIDv1) blocks, CIDv0 blocks and an unparseable CIDv1.
    fn random_car(rng: &mut Rng) -> Vec<u8> {
        let mut blocks: Vec<Vec<u8>> = Vec::new();
        let mut cids: Vec<Cid> = Vec::new();
        let count = rng.below(12);
        for _ in 0..count {
            match rng.below(12) {
                0 if !blocks.is_empty() => {
                    // Identical duplicate of an earlier frame.
                    let i = rng.below(blocks.len());
                    blocks.push(blocks[i].clone());
                }
                1 if !cids.is_empty() => {
                    // Conflicting duplicate: reuse a CID with other bytes.
                    let cid = cids[rng.below(cids.len())].clone();
                    blocks.push(frame(cid.as_bytes(), &dag_cbor_payload(rng)));
                }
                2 => {
                    let payload: Vec<u8> = (0..rng.below(80)).map(|_| rng.byte()).collect();
                    blocks.push(frame(Cid::for_raw(&payload).as_bytes(), &payload));
                }
                3 => {
                    let payload: Vec<u8> = (0..=rng.below(80)).map(|_| rng.byte()).collect();
                    let mut raw = vec![0x12, 0x20];
                    raw.extend_from_slice(&Sha256::digest(&payload));
                    blocks.push(frame(&raw, &payload));
                }
                4 => {
                    // CIDv1 with an identity multihash: not parseable as a petrel Cid.
                    let payload = dag_cbor_payload(rng);
                    blocks.push(frame(&[0x01, 0x71, 0x00, 0x03, 1, 2, 3], &payload));
                }
                _ => {
                    let payload = dag_cbor_payload(rng);
                    let cid = Cid::for_dag_cbor(&payload);
                    blocks.push(frame(cid.as_bytes(), &payload));
                    cids.push(cid);
                }
            }
        }
        let root = cids
            .first()
            .cloned()
            .unwrap_or_else(|| Cid::for_dag_cbor(b"\xa0"));
        let mut roots = vec![root];
        if rng.below(10) == 0 {
            roots.push(Cid::for_dag_cbor(b"\xf6"));
        }
        let mut out = header(&roots);
        for block in blocks {
            out.extend_from_slice(&block);
        }
        out
    }

    fn mutate(rng: &mut Rng, car: &mut Vec<u8>) {
        for _ in 0..=rng.below(3) {
            if car.is_empty() {
                car.push(rng.byte());
                continue;
            }
            match rng.below(6) {
                0 => {
                    let i = rng.below(car.len());
                    car[i] ^= 1 << rng.below(8);
                }
                1 => {
                    let i = rng.below(car.len());
                    car[i] = rng.byte();
                }
                2 => car.truncate(rng.below(car.len())),
                3 => {
                    let i = rng.below(car.len() + 1);
                    car.insert(i, rng.byte());
                }
                4 => {
                    let i = rng.below(car.len());
                    car.remove(i);
                }
                _ => {
                    // Append a copy of a tail slice (often a duplicate frame).
                    let i = rng.below(car.len());
                    let tail = car[i..].to_vec();
                    car.extend_from_slice(&tail);
                }
            }
        }
    }

    type Outcome = Result<(ParsedCAR, Vec<(Cid, Vec<u8>)>), CARError>;

    fn sorted(map: HashMap<Cid, Vec<u8>>) -> Vec<(Cid, Vec<u8>)> {
        let mut out: Vec<_> = map.into_iter().collect();
        out.sort_by(|a, b| a.0.as_bytes().cmp(b.0.as_bytes()));
        out
    }

    fn via_reference(
        car: &[u8],
        limits: &RepositoryLimits,
        policy: RepositoryReadPolicy,
    ) -> Outcome {
        let (parsed, map, total) =
            PublicRepositoryCAR::import_bytes_raw_reference(car, limits, policy)?;
        assert_eq!(total, parsed.total_block_bytes);
        Ok((parsed, sorted(map)))
    }

    fn via_eager(car: &[u8], limits: &RepositoryLimits, policy: RepositoryReadPolicy) -> Outcome {
        let (parsed, map, total) = PublicRepositoryCAR::import_bytes_raw(car, limits, policy)?;
        assert_eq!(total, parsed.total_block_bytes);
        Ok((parsed, sorted(map)))
    }

    fn via_iter(car: &[u8], limits: &RepositoryLimits, policy: RepositoryReadPolicy) -> Outcome {
        let mut iter = PublicRepositoryCAR::blocks(car, limits, &policy)?;
        let mut yielded: Vec<(Cid, Vec<u8>)> = Vec::new();
        let mut first_error = None;
        while let Some(item) = iter.next() {
            match item {
                Ok((cid, bytes)) => {
                    assert!(
                        !yielded.iter().any(|(c, _)| *c == cid),
                        "iterator yielded {cid} twice"
                    );
                    assert_eq!(iter.get(&cid), Some(bytes));
                    yielded.push((cid, bytes.to_vec()));
                }
                Err(err) => {
                    first_error = Some(err);
                    break;
                }
            }
        }
        // Fused after an error or the end.
        assert!(iter.next().is_none());
        if let Some(err) = first_error {
            return Err(err);
        }
        let parsed = iter.finish()?;
        assert_eq!(parsed.block_count, yielded.len());
        Ok((parsed, sorted(yielded.into_iter().collect())))
    }

    fn tight_limits() -> RepositoryLimits {
        RepositoryLimits {
            max_block_count: 6,
            max_record_count: 6,
            max_mst_node_count: 6,
            max_single_block_bytes: 200,
            max_import_car_bytes: 2_000,
            ..RepositoryLimits::standard()
        }
    }

    /// Returns (ok, err) counts.
    fn check_all_configs(car: &[u8]) -> (usize, usize) {
        let configs = [
            (RepositoryLimits::standard(), RepositoryReadPolicy::strict()),
            (
                RepositoryLimits::standard(),
                RepositoryReadPolicy::data_model(),
            ),
            (tight_limits(), RepositoryReadPolicy::data_model()),
        ];
        let (mut ok, mut err) = (0, 0);
        for (limits, policy) in &configs {
            let reference = via_reference(car, limits, *policy);
            assert_eq!(via_eager(car, limits, *policy), reference);
            assert_eq!(via_iter(car, limits, *policy), reference);
            if reference.is_ok() {
                ok += 1;
            } else {
                err += 1;
            }
        }
        (ok, err)
    }

    /// A caller that sees a frame error from `next()` and then calls
    /// `finish()` must get that error again, not a summary of a partly read
    /// archive.
    #[test]
    fn finish_after_a_yielded_error_returns_that_error() {
        let car: &[u8] =
            include_bytes!("../../../../Tests/PetrelRepoTests/Vectors/real-repo/repo.car");
        let limits = RepositoryLimits::standard();
        let policy = RepositoryReadPolicy::data_model();
        let mut checked = 0;
        for cut in (car.len() / 4..car.len()).step_by(car.len() / 40 + 1) {
            let truncated = &car[..cut];
            let Err(expected) = PublicRepositoryCAR::import_bytes_raw(truncated, &limits, policy)
            else {
                continue;
            };
            let mut iter = PublicRepositoryCAR::blocks(truncated, &limits, &policy)
                .expect("the header is intact at these cut points");
            let mut yielded = 0;
            let seen = loop {
                match iter.next() {
                    Some(Ok(_)) => yielded += 1,
                    Some(Err(err)) => break err,
                    None => panic!("iterator ended without the error import_bytes reports"),
                }
            };
            assert_eq!(seen, expected);
            assert!(
                iter.next().is_none(),
                "the iterator is fused after an error"
            );
            assert_eq!(
                iter.finish().unwrap_err(),
                expected,
                "cut {cut}, {yielded} blocks"
            );
            checked += 1;
        }
        assert!(
            checked >= 10,
            "only {checked} truncations produced a frame error"
        );
    }

    #[test]
    fn block_iterator_and_eager_reader_match_reference_on_mutated_cars() {
        let mut rng = Rng(0x00ca_4b10_c4e5_0002);
        let (mut ok, mut err) = (0, 0);
        let cases = 24_000;
        for case in 0..cases {
            let mut car = random_car(&mut rng);
            if case % 4 != 0 {
                mutate(&mut rng, &mut car);
            }
            let (o, e) = check_all_configs(&car);
            ok += o;
            err += e;
        }
        // Both accepting and rejecting paths must be well covered.
        assert!(ok > cases / 4 && err > cases / 4, "ok={ok} err={err}");
    }

    #[test]
    fn car_repository_borrowed_blocks_match_owned_blocks() {
        let base: &[u8] =
            include_bytes!("../../../../Tests/PetrelRepoTests/Vectors/real-repo/repo.car");
        let limits = RepositoryLimits::network_scale();
        let parse_both = |car: &[u8]| {
            let borrowed = CARRepository::parse_with_limits(car, &limits);
            let owned = CARRepository::parse_with_block_storage::<Arc<[u8]>>(car, &limits);
            assert_eq!(borrowed, owned);
            borrowed.is_ok()
        };
        assert!(parse_both(base));
        let mut rng = Rng(0x00ca_4e90_0000_0003);
        let mut ok = 0;
        for _ in 0..120 {
            let mut car = base.to_vec();
            mutate(&mut rng, &mut car);
            ok += usize::from(parse_both(&car));
        }
        assert!(ok < 120, "mutations must reach the error paths");
    }

    #[test]
    fn block_iterator_matches_reference_on_fixture_cars() {
        let fixtures: [&[u8]; 3] = [
            include_bytes!("../../../../Tests/PetrelRepoTests/Vectors/real-repo/repo.car"),
            include_bytes!(
                "../../../../Tests/PetrelRepoTests/Vectors/real-repo/record-proof-present.car"
            ),
            include_bytes!(
                "../../../../Tests/PetrelRepoTests/Vectors/real-repo/record-proof-absent.car"
            ),
        ];
        for car in fixtures {
            let (ok, _) = check_all_configs(car);
            assert!(ok >= 2);
            // Truncation at ~48 offsets of each fixture (plus the header region).
            for cut in (0..64).chain((0..car.len()).step_by(car.len() / 48 + 1)) {
                check_all_configs(&car[..cut]);
            }
        }
    }
}

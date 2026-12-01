//! Native HTTP content decoding after the transport has bounded the wire body.

use std::io::{self, Read};

use bytes::Bytes;
use flate2::read::{DeflateDecoder, MultiGzDecoder, ZlibDecoder};
use http::{HeaderMap, header::CONTENT_ENCODING};
use thiserror::Error;

#[derive(Debug, Error)]
pub(super) enum DecodeError {
    #[error("unsupported HTTP content encoding")]
    Unsupported,
    #[error("HTTP content decoding failed")]
    Invalid(#[source] io::Error),
    #[error("decoded HTTP body exceeded the response limits")]
    TooLarge,
}

pub(super) fn decode(
    wire: Bytes,
    headers: &HeaderMap,
    decoded_limit: usize,
    max_expansion_ratio: usize,
) -> Result<Bytes, DecodeError> {
    let mut encodings = headers.get_all(CONTENT_ENCODING).iter();
    let Some(encoding) = encodings.next() else {
        return uncompressed(wire, decoded_limit);
    };
    if encodings.next().is_some() {
        return Err(DecodeError::Unsupported);
    }

    match encoding
        .to_str()
        .map_err(|_| DecodeError::Unsupported)?
        .trim()
        .to_ascii_lowercase()
        .as_str()
    {
        "identity" => uncompressed(wire, decoded_limit),
        encoding => {
            let limit = decoded_limit.min(wire.len().saturating_mul(max_expansion_ratio));
            match encoding {
                "gzip" => read_decoded(MultiGzDecoder::new(wire.as_ref()), limit),
                "deflate" if is_zlib(&wire) => read_decoded(ZlibDecoder::new(wire.as_ref()), limit),
                "deflate" => read_decoded(DeflateDecoder::new(wire.as_ref()), limit),
                "br" => read_decoded(brotli::Decompressor::new(wire.as_ref(), 4096), limit),
                _ => Err(DecodeError::Unsupported),
            }
        }
    }
}

/// Compressed bodies at or above this many wire bytes are inflated on the tokio blocking pool.
///
/// Measured (release, M-series): inflating JSON runs at roughly 1.5-2 GB/s, so a 64 KiB body
/// costs ~37 us but 1 MiB costs ~0.5 ms and 8 MiB ~5 ms of an async worker. JSON compresses
/// ~8-10x, so 16 KiB on the wire is ~150 KiB decoded (~80-100 us), about where a
/// `spawn_blocking` hop (~10-20 us) stops being the larger cost.
pub(super) const OFFLOAD_MIN_WIRE_BYTES: usize = 16 * 1024;

/// [`decode`], moving the inflate of large compressed bodies off the async worker.
///
/// Limits, errors and output are exactly those of [`decode`]: the same function runs, only on
/// a blocking-pool thread. Small or uncompressed bodies, and callers outside a tokio runtime,
/// decode inline as before. A panic inside the decoder is resumed on the caller.
pub(super) async fn decode_off_worker(
    wire: Bytes,
    headers: &HeaderMap,
    decoded_limit: usize,
    max_expansion_ratio: usize,
) -> Result<Bytes, DecodeError> {
    let compressed = headers.contains_key(CONTENT_ENCODING);
    let runtime = tokio::runtime::Handle::try_current();
    let (true, Ok(runtime)) = (compressed && wire.len() >= OFFLOAD_MIN_WIRE_BYTES, runtime) else {
        return decode(wire, headers, decoded_limit, max_expansion_ratio);
    };
    let mut encoding_only = HeaderMap::new();
    for value in headers.get_all(CONTENT_ENCODING) {
        encoding_only.append(CONTENT_ENCODING, value.clone());
    }
    match runtime
        .spawn_blocking(move || decode(wire, &encoding_only, decoded_limit, max_expansion_ratio))
        .await
    {
        Ok(result) => result,
        Err(error) if error.is_panic() => std::panic::resume_unwind(error.into_panic()),
        Err(error) => Err(DecodeError::Invalid(io::Error::other(error))),
    }
}

fn uncompressed(wire: Bytes, limit: usize) -> Result<Bytes, DecodeError> {
    if wire.len() > limit {
        Err(DecodeError::TooLarge)
    } else {
        Ok(wire)
    }
}

fn is_zlib(wire: &[u8]) -> bool {
    let [method, flags, ..] = wire else {
        return false;
    };
    method & 0x0f == 8 && u16::from_be_bytes([*method, *flags]) % 31 == 0
}

fn read_decoded(reader: impl Read, limit: usize) -> Result<Bytes, DecodeError> {
    let mut output = Vec::new();
    reader
        .take(u64::try_from(limit.saturating_add(1)).unwrap_or(u64::MAX))
        .read_to_end(&mut output)
        .map_err(DecodeError::Invalid)?;
    if output.len() > limit {
        return Err(DecodeError::TooLarge);
    }
    Ok(output.into())
}

#[cfg(test)]
mod tests {
    use std::io::Write;

    use flate2::{Compression, write::GzEncoder};
    use http::HeaderValue;

    use super::*;

    #[test]
    fn enforces_exact_decoded_length_and_expansion_limits() {
        let clear = vec![b'a'; 4096];
        let mut encoder = GzEncoder::new(Vec::new(), Compression::default());
        encoder.write_all(&clear).unwrap();
        let wire = Bytes::from(encoder.finish().unwrap());
        let mut headers = HeaderMap::new();
        headers.insert(CONTENT_ENCODING, HeaderValue::from_static("gzip"));

        assert!(matches!(
            decode(wire.clone(), &headers, 8192, 20),
            Err(DecodeError::TooLarge),
        ));
        assert!(matches!(
            decode(wire.clone(), &headers, 4095, 1000),
            Err(DecodeError::TooLarge),
        ));
        assert_eq!(decode(wire, &headers, 4096, 1000).unwrap(), clear);
    }

    fn gzip(clear: &[u8]) -> Bytes {
        let mut encoder = GzEncoder::new(Vec::new(), Compression::default());
        encoder.write_all(clear).unwrap();
        Bytes::from(encoder.finish().unwrap())
    }

    fn gzip_headers() -> HeaderMap {
        let mut headers = HeaderMap::new();
        headers.insert(CONTENT_ENCODING, HeaderValue::from_static("gzip"));
        headers
    }

    #[tokio::test(flavor = "multi_thread", worker_threads = 2)]
    async fn offloaded_decode_enforces_the_same_caps() {
        // 32 MiB of zeros: a ~32 KiB gzip bomb, above the offload threshold.
        let bomb = gzip(&vec![0_u8; 32 * 1024 * 1024]);
        assert!(bomb.len() >= OFFLOAD_MIN_WIRE_BYTES);
        let headers = gzip_headers();
        // Decoded-length cap.
        assert!(matches!(
            decode_off_worker(bomb.clone(), &headers, 1024 * 1024, 100_000).await,
            Err(DecodeError::TooLarge),
        ));
        assert!(matches!(
            decode(bomb.clone(), &headers, 1024 * 1024, 100_000),
            Err(DecodeError::TooLarge),
        ));
        // Expansion-ratio cap.
        assert!(matches!(
            decode_off_worker(bomb.clone(), &headers, 64 * 1024 * 1024, 20).await,
            Err(DecodeError::TooLarge),
        ));
        // Invalid streams fail the same way.
        let mut corrupt = bomb.to_vec();
        corrupt.truncate(corrupt.len() / 2);
        let corrupt = Bytes::from(corrupt);
        assert!(matches!(
            decode_off_worker(corrupt.clone(), &headers, 64 * 1024 * 1024, 100_000).await,
            Err(DecodeError::Invalid(_)),
        ));
        assert!(matches!(
            decode(corrupt, &headers, 64 * 1024 * 1024, 100_000),
            Err(DecodeError::Invalid(_)),
        ));
        // And an allowed body decodes to the same bytes.
        let clear: Vec<u8> = (0..400_000_u32)
            .flat_map(|i| (i % 7919).to_le_bytes())
            .collect();
        let wire = gzip(&clear);
        assert!(wire.len() >= OFFLOAD_MIN_WIRE_BYTES);
        assert_eq!(
            decode_off_worker(wire.clone(), &headers, 16 << 20, 1000)
                .await
                .unwrap(),
            decode(wire, &headers, 16 << 20, 1000).unwrap(),
        );
    }

    #[tokio::test(flavor = "current_thread")]
    async fn offloaded_decode_works_on_a_current_thread_runtime() {
        let bomb = gzip(&vec![0_u8; 32 * 1024 * 1024]);
        assert!(matches!(
            decode_off_worker(bomb, &gzip_headers(), 1024 * 1024, 100_000).await,
            Err(DecodeError::TooLarge),
        ));
    }

    #[test]
    fn rejects_unsupported_encoding_chains() {
        let mut headers = HeaderMap::new();
        headers.insert(CONTENT_ENCODING, HeaderValue::from_static("gzip, br"));
        assert!(matches!(
            decode(Bytes::new(), &headers, 64, 20),
            Err(DecodeError::Unsupported),
        ));
    }

    /// Times `decode` (the synchronous inflate the async transport runs after buffering).
    /// Run: `cargo test --release -p petrel-atproto --lib net::body::tests::bench_decode -- --ignored --nocapture`.
    #[test]
    #[ignore = "benchmark; run explicitly in release"]
    #[allow(clippy::cast_precision_loss)]
    fn bench_decode_inflate_stall() {
        use std::hint::black_box;
        use std::time::Instant;

        use flate2::write::{DeflateEncoder, ZlibEncoder};

        fn json_body(len: usize) -> Vec<u8> {
            let mut out = Vec::with_capacity(len + 256);
            out.extend_from_slice(b"{\"feed\":[");
            let mut i = 0_u64;
            while out.len() < len {
                out.extend_from_slice(
                    format!(
                        "{{\"uri\":\"at://did:plc:user{:08}/app.bsky.feed.post/3k{i:011}\",\"cid\":\"bafyrei{i:x}\",\"likeCount\":{},\"text\":\"post number {i} lorem ipsum\"}},",
                        i % 9973,
                        i % 311
                    )
                    .as_bytes(),
                );
                i += 1;
            }
            out.truncate(len - 2);
            out.extend_from_slice(b"]}");
            out
        }

        for &size in &[64 * 1024_usize, 1024 * 1024, 8 * 1024 * 1024] {
            let clear = json_body(size);
            for (name, wire) in [
                ("gzip", {
                    let mut e = GzEncoder::new(Vec::new(), Compression::default());
                    e.write_all(&clear).unwrap();
                    e.finish().unwrap()
                }),
                ("deflate-zlib", {
                    let mut e = ZlibEncoder::new(Vec::new(), Compression::default());
                    e.write_all(&clear).unwrap();
                    e.finish().unwrap()
                }),
                ("deflate-raw", {
                    let mut e = DeflateEncoder::new(Vec::new(), Compression::default());
                    e.write_all(&clear).unwrap();
                    e.finish().unwrap()
                }),
            ] {
                let encoding = if name == "gzip" { "gzip" } else { "deflate" };
                let mut headers = HeaderMap::new();
                headers.insert(CONTENT_ENCODING, HeaderValue::from_static(encoding));
                let wire = Bytes::from(wire);
                let iters = (64 * 1024 * 1024 / size).clamp(8, 2000);
                let mut samples: Vec<f64> = (0..8)
                    .map(|_| {
                        let start = Instant::now();
                        for _ in 0..iters {
                            let out =
                                decode(black_box(wire.clone()), &headers, 16 << 20, 1000).unwrap();
                            assert_eq!(out.len(), clear.len());
                            black_box(out);
                        }
                        start.elapsed().as_secs_f64() * 1e6 / iters as f64
                    })
                    .collect();
                samples.remove(0); // warm-up
                samples.sort_by(f64::total_cmp);
                let us = samples[samples.len() / 2];
                println!(
                    "BENCH body decode {name:<12} {:>8} KiB -> {us:>10.1} us/op {:>8.1} MB/s",
                    size / 1024,
                    size as f64 / us
                );
            }
        }
    }
}

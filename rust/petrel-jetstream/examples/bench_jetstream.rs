//! Jetstream decode-path micro-benchmarks (zstd frame decode + wire JSON parse).
//!
//! Run with `cargo run --release -p petrel-jetstream --example bench_jetstream`.
//! Each case runs a fixed number of iterations seven times and reports the median ns/op.
#![allow(
    clippy::cast_precision_loss,
    clippy::similar_names,
    clippy::too_many_lines,
    clippy::unreadable_literal,
    missing_docs
)]

use std::hint::black_box;
use std::time::Instant;

use base64::Engine as _;
use petrel_jetstream::{JetstreamWire, JetstreamZstd, JetstreamZstdDictionaryDecoder};

const N: usize = 20_000;
const RUNS: usize = 7;

// Same fixtures as `tests/zstd_and_wire_tests.rs` (frames produced by the reference C encoder).
const RAW_DICT_B64: &str = "YXBwLmJza3kuZmVlZC5wb3N0YXBwLmJza3kuZ3JhcGguZm9sbG93ZGlkOnBsYzp7IiR0eXBlIjoibWVzc2FnZSIsInBheWxvYWQiOnsiY29sbGVjdGlvbiI6ImFwcC5ic2t5LmZlZWQucG9zdCJ9fQ==";
const RAW_FRAME_B64: &str = "KLUv/ST8XQQAkggcHGCJdRCdDUmJwQpiEePiKNHoNlb8svc1gQIAOC7Pk9iFr/pttwwdb6G5niHHUvA55STLeruzfP2AIcdSyWgICRIqEiqYQurtK2NfD597uxKVa9Ju2Hl9RykbCJjNrBPYFxnOd5iGdMs9ewkLN4heJggAUcwFbYNbatxbFyNiRjbDjAVKBNEEILneKeg=";
const STRUCT_DICT_B64: &str = "N6Qw7IHCfhEWEBjdAQAAAAAAAPD8////qJJCSrgdCgMxGAwGg5ra06WZbRtEgAABggsJDlAMCAgICAgICDgoCAgICAgICAwICAgICAgIWgiEZ0IIIYQQIiIiDwQ4cxAEQRAEQRAEQRAEIYQQQgghhIiIyAMBAAAABAAAAAgAAABudHMjY29tbWl0Iiwic2VxIjo3LCJkaWQiOiJkaWQ6cGxjOnVzZXIwMDA3IiwidGltZWVudHMjY29tbWl0Iiwic2VxIjo3LCJkaWQiOiJkaWQ6cGxjOnVzZXIwMDAyIiwidGltZW50cyNjb21taXQiLCJzZXEiOjcsImRpZCI6ImRpZDpwbGM6dXNlcjAwMDYiLCJ0aW1lbnRzI2NvbW1pdCIsInNlcSI6NywiZGlkIjoiZGlkOnBsYzp1c2VyMDAxMSIsInRpbWVudHMjY29tbWl0Iiwic2VxIjo3LCJkaWQiOiJkaWQ6cGxjOnVzZXIwMDEzIiwidGltZW50cyNjb21taXQiLCJzZXEiOjcsImRpZCI6ImRpZDpwbGM6dXNlcjAwMDgiLCJ0aW1udHMjY29tbWl0Iiwic2VxIjo3LCJkaWQiOiJkaWQ6cGxjOnVzZXIwMDAzIiwidGltZW50cyNjb21taXQiLCJzZXEiOjcsImRpZCI6ImRpZDpwbGM6dXNlcjAwMDQiLCJ0aW1lbnRzI2NvbW1pdCIsInNlcSI6NywiZGlkIjoiZGlkOnBsYzp1c2VyMDAxNSIsInRpbWVudHMjY29tbWl0Iiwic2VxIjo3LCJkaWQiOiJkaWQ6cGxjOnVzZXIwMDEyIiwidGltZW50cyNjb21taXQiLCJzZXEiOjcsImRpZCI6ImRpZDpwbGM6dXNlcjAwMTYiLCJ0aW1lbnRzI2NvbW1pdCIsInNlcSI6NywiZGlkIjoiZGlkOnBsYzp1c2VyMDAwMCIsInRpbWVudHMjY29tbWl0Iiwic2VxIjo3LCJkaWQiOiJkaWQ6cGxjOnVzZXIwMDE4IiwidGltZWlvbiI6ImFwcC5ic2t5LmZlZWQucG9zdCIsInJrZXkiOiIzazd2MmFiYzIzNDU2In19Iiwic2VxIjo3LCJkaWQiOiJkaWQ6cGxjOnVzZXIwMDAxIiwidGltZSI6IjIwMjYtMDFjMjM0NTYiLCJvcGVyYXRpb24iOiJjcmVhdGUiLCJjb2xsZWN0aW9uIjoiYXBwLmJzay5ic2t5LmpldHN0cmVhbS5zdWJzY3JpYmVFdmVudHMjY29tbWl0Iiwic2VxIjo3LCJkdHlwZSI6Im1lc3NhZ2UiLCJwYXlsb2FkIjp7IiR0eXBlIjoibmV0d29yay5ic2t5LmoyMDI2LTAxLTAxVDAwOjAwOjAwLjEyMzQ1NloiLCJyZXYiOiIzazd2MmFiYzIzNDU2Ig==";
const STRUCT_FRAME_B64: &str = "KLUv/SeBwn4R/MUAABhhYmMI/PIFrvN6oGRa5APM0VFrswcyeLneKeg=";

/// Returns `(median, min)` ns/op over `RUNS` timed runs after one warm-up run.
fn median_ns_per_op(iters: usize, mut f: impl FnMut()) -> (f64, f64) {
    f(); // warm-up
    let mut samples: Vec<f64> = (0..RUNS)
        .map(|_| {
            let start = Instant::now();
            f();
            start.elapsed().as_nanos() as f64 / iters as f64
        })
        .collect();
    samples.sort_by(f64::total_cmp);
    (samples[RUNS / 2], samples[0])
}

fn report(case: &str, (ns, min): (f64, f64), bytes_per_op: usize) {
    let mbps = if bytes_per_op == 0 {
        String::new()
    } else {
        format!("  {:>9.1} MB/s", bytes_per_op as f64 / ns * 1e3)
    };
    println!("{case:<48} {ns:>12.1} ns/op (min {min:>10.1}){mbps}");
}

/// Jetstream-v2 style event mix: commit create/update/delete, identity, account, unknown kind.
fn v2_event(i: usize) -> String {
    let p = "network.bsky.jetstream.subscribeEvents#";
    let seq = 1_000_000 + i;
    let did = format!("did:plc:user{:020}", i % 997);
    let time = format!(
        "2026-01-01T00:{:02}:{:02}.{:06}Z",
        (i / 60) % 60,
        i % 60,
        i % 999_999
    );
    match i % 6 {
        0 => format!(
            r#"{{"$type":"message","payload":{{"$type":"{p}commit","seq":{seq},"did":"{did}","time":"{time}","rev":"3k7v2abc{i:05}","operation":"create","collection":"app.bsky.feed.post","rkey":"3k7v2abc{i:05}","cid":"bafyreib2rxk3rybk3aobmv5cjuql3bm2twh4jo5uxgf4aseyuoi6ze7xq{i}","record":{{"$type":"app.bsky.feed.post","text":"hello world number {i} with some longer text to look like a real post #jetstream","createdAt":"{time}","langs":["en"],"facets":[{{"index":{{"byteStart":0,"byteEnd":5}},"features":[{{"$type":"app.bsky.richtext.facet#tag","tag":"jetstream"}}]}}]}}}}}}"#
        ),
        1 => format!(
            r#"{{"$type":"message","payload":{{"$type":"{p}commit","seq":{seq},"did":"{did}","time":"{time}","rev":"3k7v2abc{i:05}","operation":"update","collection":"app.bsky.actor.profile","rkey":"self","cid":"bafyreib2rxk3rybk3aobmv5cjuql3bm2twh4jo5uxgf4aseyuoi6ze7xq{i}","record":{{"$type":"app.bsky.actor.profile","displayName":"User {i}","description":"bio"}}}}}}"#
        ),
        2 => format!(
            r#"{{"$type":"message","payload":{{"$type":"{p}commit","seq":{seq},"did":"{did}","time":"{time}","rev":"3k7v2abc{i:05}","operation":"delete","collection":"app.bsky.feed.like","rkey":"3k7v2abc{i:05}"}}}}"#
        ),
        3 => format!(
            r#"{{"$type":"message","payload":{{"$type":"{p}identity","seq":{seq},"did":"{did}","time":"{time}","identity":{{"did":"{did}","handle":"user{i}.bsky.social","seq":{seq},"time":"{time}"}}}}}}"#
        ),
        4 => format!(
            r#"{{"$type":"message","payload":{{"$type":"{p}account","seq":{seq},"did":"{did}","time":"{time}","account":{{"active":true,"did":"{did}","seq":{seq},"time":"{time}"}}}}}}"#
        ),
        _ => format!(
            r#"{{"$type":"message","payload":{{"$type":"{p}futureKind","seq":{seq},"did":"{did}","time":"{time}","extra":{{"a":[1,2,3]}}}}}}"#
        ),
    }
}

fn legacy_event(i: usize) -> String {
    let did = format!("did:plc:user{:020}", i % 997);
    let t = 1_700_000_000_000_000_u64 + i as u64;
    match i % 4 {
        0 => format!(
            r#"{{"did":"{did}","time_us":{t},"kind":"commit","commit":{{"rev":"3k7v2abc{i:05}","operation":"create","collection":"app.bsky.feed.post","rkey":"3k7v2abc{i:05}","record":{{"$type":"app.bsky.feed.post","text":"post {i}","createdAt":"2026-01-01T00:00:00Z"}},"cid":"bafyrei{i}"}}}}"#
        ),
        1 => format!(
            r#"{{"did":"{did}","time_us":{t},"kind":"identity","identity":{{"did":"{did}","handle":"u{i}.bsky.social","seq":{t},"time":"2026-01-01T00:00:00Z"}}}}"#
        ),
        2 => format!(
            r#"{{"did":"{did}","time_us":{t},"kind":"account","account":{{"active":true,"did":"{did}","seq":{t},"time":"2026-01-01T00:00:00Z"}}}}"#
        ),
        _ => format!(r#"{{"did":"{did}","time_us":{t},"kind":"mystery","mystery":{{}}}}"#),
    }
}

fn main() {
    let b64 = base64::engine::general_purpose::STANDARD;
    let raw_dict = b64.decode(RAW_DICT_B64).unwrap();
    let raw_frame = b64.decode(RAW_FRAME_B64).unwrap();
    let struct_dict = b64.decode(STRUCT_DICT_B64).unwrap();
    let struct_frame = b64.decode(STRUCT_FRAME_B64).unwrap();

    let v2: Vec<Vec<u8>> = (0..N).map(|i| v2_event(i).into_bytes()).collect();
    let v1: Vec<Vec<u8>> = (0..N).map(|i| legacy_event(i).into_bytes()).collect();
    let v2_bytes = v2.iter().map(Vec::len).sum::<usize>() / N;
    let v1_bytes = v1.iter().map(Vec::len).sum::<usize>() / N;
    let standalone: Vec<Vec<u8>> = v2
        .iter()
        .map(|e| JetstreamZstd::compress(e).unwrap())
        .collect();

    println!("petrel-jetstream decode benchmarks: N={N}, median of {RUNS}");

    let raw_dec = JetstreamZstdDictionaryDecoder::new(&raw_dict).unwrap();
    let raw_out = raw_dec.decompress(&raw_frame).unwrap().len();
    let ns = median_ns_per_op(N, || {
        for _ in 0..N {
            black_box(raw_dec.decompress(black_box(&raw_frame)).unwrap());
        }
    });
    report("zstd dict (raw-content dict) frame", ns, raw_out);

    let struct_dec = JetstreamZstdDictionaryDecoder::new(&struct_dict).unwrap();
    let struct_out = struct_dec.decompress(&struct_frame).unwrap().len();
    let ns = median_ns_per_op(N, || {
        for _ in 0..N {
            black_box(struct_dec.decompress(black_box(&struct_frame)).unwrap());
        }
    });
    report("zstd dict (structured dict) frame", ns, struct_out);

    let ns = median_ns_per_op(N, || {
        for f in &standalone {
            black_box(JetstreamZstd::decompress_with_limit(black_box(f), 8 * 1024 * 1024).unwrap());
        }
    });
    report("zstd standalone (no dict) event frame", ns, v2_bytes);

    let ns = median_ns_per_op(N, || {
        for e in &v2 {
            black_box(JetstreamWire::decode_frame(black_box(e)).unwrap());
        }
    });
    report("wire v2 decode_frame (6-kind mix)", ns, v2_bytes);

    let ns = median_ns_per_op(N, || {
        for e in &v1 {
            black_box(JetstreamWire::decode_legacy_frame(black_box(e)).unwrap());
        }
    });
    report("wire v1 decode_legacy_frame (4-kind mix)", ns, v1_bytes);
}

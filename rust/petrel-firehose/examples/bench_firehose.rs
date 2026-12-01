//! Firehose frame decode micro-benchmark.
//!
//! `cargo run --release -p petrel-firehose --example bench_firehose`
//!
//! Fixed iteration counts, `std::hint::black_box`, median of 7 runs. Frames are
//! synthesized deterministically (xorshift seed), so runs are comparable.

#![allow(
    clippy::cast_precision_loss,
    clippy::cast_possible_truncation,
    clippy::cast_possible_wrap
)]

use std::collections::BTreeMap;
use std::hint::black_box;
use std::time::Instant;

use petrel_api::generated::app::bsky::feed::post::Post;
use petrel_core::{Cid, Value, dagcbor};
use petrel_firehose::{RelayFrameDecoder, RelayFrameDecodingMode};

const RUNS: usize = 7;

struct Rng(u64);

impl Rng {
    fn next(&mut self) -> u64 {
        let mut x = self.0;
        x ^= x << 13;
        x ^= x >> 7;
        x ^= x << 17;
        self.0 = x;
        x
    }

    fn range(&mut self, lo: u64, hi: u64) -> u64 {
        lo + self.next() % (hi - lo + 1)
    }
}

fn median(mut f: impl FnMut() -> f64) -> f64 {
    f(); // warm-up, discarded
    let mut samples: Vec<f64> = (0..RUNS).map(|_| f()).collect();
    samples.sort_by(f64::total_cmp);
    samples[RUNS / 2]
}

/// Decodes every frame once per run; returns the median ns per frame.
fn bench_frames(frames: &[Vec<u8>], mut decode: impl FnMut(&[u8])) -> f64 {
    median(|| {
        let start = Instant::now();
        for frame in frames {
            decode(black_box(frame));
        }
        start.elapsed().as_nanos() as f64 / frames.len() as f64
    })
}

fn bench_one(iterations: usize, mut f: impl FnMut()) -> f64 {
    median(|| {
        let start = Instant::now();
        for _ in 0..iterations {
            f();
        }
        start.elapsed().as_nanos() as f64 / iterations as f64
    })
}

fn report(case: &str, ns: f64) {
    println!("{case:<48} {ns:>11.1} ns/op {:>12.0} ops/s", 1e9 / ns);
}

fn obj(entries: Vec<(&str, Value)>) -> Value {
    Value::Object(
        entries
            .into_iter()
            .map(|(k, v)| (k.to_owned(), v))
            .collect::<BTreeMap<_, _>>()
            .into(),
    )
}

fn s(text: &str) -> Value {
    Value::String(text.to_owned())
}

fn frame(header: &Value, body: &Value) -> Vec<u8> {
    let mut out = dagcbor::encode(header);
    out.extend_from_slice(&dagcbor::encode(body));
    out
}

fn header(t: &str) -> Value {
    obj(vec![("op", Value::Integer(1)), ("t", s(t))])
}

const TID_CHARS: &[u8] = b"234567abcdefghijklmnopqrstuvwxyz";

fn tid(rng: &mut Rng) -> String {
    let mut out = String::from("3");
    for _ in 0..12 {
        out.push(TID_CHARS[(rng.next() % 32) as usize] as char);
    }
    out
}

fn did(rng: &mut Rng) -> String {
    let mut out = String::from("did:plc:");
    for _ in 0..24 {
        out.push(TID_CHARS[(rng.next() % 32) as usize] as char);
    }
    out
}

fn commit_frame(rng: &mut Rng, seq: i64) -> Vec<u8> {
    let blocks_len = rng.range(2048, 8192) as usize;
    let blocks: Vec<u8> = (0..blocks_len).map(|_| rng.next() as u8).collect();
    let op_count = rng.range(1, 5);
    let mut ops = Vec::new();
    for i in 0..op_count {
        let cid = Cid::for_dag_cbor(&rng.next().to_be_bytes());
        let path = format!("app.bsky.feed.post/{}", tid(rng));
        let op = match i % 3 {
            0 => obj(vec![
                ("action", s("create")),
                ("path", s(&path)),
                ("cid", Value::Link(cid)),
            ]),
            1 => obj(vec![
                ("action", s("update")),
                ("path", s(&path)),
                ("cid", Value::Link(cid)),
                ("prev", Value::Link(Cid::for_dag_cbor(b"prev"))),
            ]),
            _ => obj(vec![
                ("action", s("delete")),
                ("path", s(&path)),
                ("cid", Value::Null),
                ("prev", Value::Link(Cid::for_dag_cbor(b"prev"))),
            ]),
        };
        ops.push(op);
    }
    let body = obj(vec![
        ("seq", Value::Integer(seq)),
        ("rebase", Value::Bool(false)),
        ("tooBig", Value::Bool(false)),
        ("repo", s(&did(rng))),
        (
            "commit",
            Value::Link(Cid::for_dag_cbor(&rng.next().to_be_bytes())),
        ),
        ("rev", s(&tid(rng))),
        ("since", s(&tid(rng))),
        ("blocks", Value::Bytes(blocks)),
        ("ops", Value::Array(ops)),
        ("blobs", Value::Array(Vec::new())),
        ("prevData", Value::Link(Cid::for_dag_cbor(b"prevData"))),
        ("time", s("2026-12-01T12:34:56.789Z")),
    ]);
    frame(&header("#commit"), &body)
}

fn identity_frame(rng: &mut Rng, seq: i64) -> Vec<u8> {
    let body = obj(vec![
        ("seq", Value::Integer(seq)),
        ("did", s(&did(rng))),
        ("time", s("2026-12-01T12:34:56.789Z")),
        ("handle", s("alice.example.com")),
    ]);
    frame(&header("#identity"), &body)
}

fn account_frame(rng: &mut Rng, seq: i64) -> Vec<u8> {
    let body = obj(vec![
        ("seq", Value::Integer(seq)),
        ("did", s(&did(rng))),
        ("time", s("2026-12-01T12:34:56.789Z")),
        ("active", Value::Bool(false)),
        ("status", s("deactivated")),
    ]);
    frame(&header("#account"), &body)
}

/// The same record shape as `petrel-core/examples/bench_dagcbor.rs`.
fn post_bytes() -> Vec<u8> {
    let cid = Cid::for_dag_cbor(b"bench");
    let strong_ref = |uri: &str| obj(vec![("uri", s(uri)), ("cid", s(&cid.to_string()))]);
    let facet = |start: i64, end: i64, kind: &str, key: &str, value: &str| {
        obj(vec![
            (
                "index",
                obj(vec![
                    ("byteStart", Value::Integer(start)),
                    ("byteEnd", Value::Integer(end)),
                ]),
            ),
            (
                "features",
                Value::Array(vec![obj(vec![("$type", s(kind)), (key, s(value))])]),
            ),
        ])
    };
    let post = obj(vec![
        ("$type", s("app.bsky.feed.post")),
        (
            "text",
            s("hello @alice.example.com, see https://example.com/some/long/path #petrel"),
        ),
        ("createdAt", s("2026-12-01T12:34:56.789Z")),
        ("langs", Value::Array(vec![s("en"), s("de")])),
        (
            "facets",
            Value::Array(vec![
                facet(
                    6,
                    24,
                    "app.bsky.richtext.facet#mention",
                    "did",
                    "did:plc:abcdefghijklmnopqrstuvwx",
                ),
                facet(
                    30,
                    61,
                    "app.bsky.richtext.facet#link",
                    "uri",
                    "https://example.com/some/long/path",
                ),
                facet(62, 69, "app.bsky.richtext.facet#tag", "tag", "petrel"),
            ]),
        ),
        (
            "reply",
            obj(vec![
                (
                    "root",
                    strong_ref(
                        "at://did:plc:abcdefghijklmnopqrstuvwx/app.bsky.feed.post/3k7v2abc23456",
                    ),
                ),
                (
                    "parent",
                    strong_ref(
                        "at://did:plc:bcdefghijklmnopqrstuvwxy/app.bsky.feed.post/3k7v2abc23457",
                    ),
                ),
            ]),
        ),
        (
            "embed",
            obj(vec![
                ("$type", s("app.bsky.embed.images")),
                (
                    "images",
                    Value::Array(vec![obj(vec![
                        ("alt", s("a petrel over the sea")),
                        (
                            "aspectRatio",
                            obj(vec![
                                ("width", Value::Integer(1200)),
                                ("height", Value::Integer(800)),
                            ]),
                        ),
                        (
                            "image",
                            obj(vec![
                                ("$type", s("blob")),
                                ("ref", Value::Link(Cid::for_raw(b"image"))),
                                ("mimeType", s("image/jpeg")),
                                ("size", Value::Integer(345_678)),
                            ]),
                        ),
                    ])]),
                ),
            ]),
        ),
    ]);
    dagcbor::encode(&post)
}

fn main() {
    let mut rng = Rng(0x9e37_79b9_7f4a_7c15);
    let commits: Vec<Vec<u8>> = (0..5_000)
        .map(|i| commit_frame(&mut rng, 1_000 + i))
        .collect();
    let identities: Vec<Vec<u8>> = (0..5_000)
        .map(|i| identity_frame(&mut rng, 1_000 + i))
        .collect();
    let accounts: Vec<Vec<u8>> = (0..5_000)
        .map(|i| account_frame(&mut rng, 1_000 + i))
        .collect();
    let total: usize = commits.iter().map(Vec::len).sum();
    println!("5k #commit frames, mean {} bytes", total / commits.len());

    for (name, frames) in [
        ("#commit", &commits),
        ("#identity", &identities),
        ("#account", &accounts),
    ] {
        report(
            &format!("{name}: RelayFrameDecoder::decode"),
            bench_frames(frames, |f| {
                black_box(RelayFrameDecoder::decode(f).unwrap());
            }),
        );
        report(
            &format!("{name}: decode_with_mode(Strict)"),
            bench_frames(frames, |f| {
                black_box(
                    RelayFrameDecoder::decode_with_mode(f, RelayFrameDecodingMode::Strict).unwrap(),
                );
            }),
        );
        report(
            &format!("{name}: parse + decode_parsed (generic)"),
            bench_frames(frames, |f| {
                let parsed = RelayFrameDecoder::parse(f).unwrap();
                black_box(
                    RelayFrameDecoder::decode_parsed(&parsed, RelayFrameDecodingMode::Lenient)
                        .unwrap(),
                );
            }),
        );
    }

    let post = post_bytes();
    report(
        "post: from_dag_cbor::<Post> (bytes->Value->typed)",
        bench_one(200_000, || {
            black_box(petrel_core::from_dag_cbor::<Post>(black_box(&post)).unwrap());
        }),
    );
    report(
        "post: dagcbor::from_slice::<Post> (streaming)",
        bench_one(200_000, || {
            black_box(dagcbor::from_slice::<Post>(black_box(&post)).unwrap());
        }),
    );
}

//! DAG-CBOR decode micro-benchmark.
//!
//! `cargo run --release -p petrel-core --example bench_dagcbor`
//!
//! Fixed iteration counts, `std::hint::black_box`, median of 7 runs.

#![allow(
    clippy::cast_precision_loss,
    clippy::cast_possible_truncation,
    clippy::cast_possible_wrap
)]

use std::collections::BTreeMap;
use std::hint::black_box;
use std::time::Instant;

use petrel_core::{Cid, Value, dagcbor};

const RUNS: usize = 7;

fn median_ns_per_op(iterations: usize, mut f: impl FnMut()) -> f64 {
    for _ in 0..iterations {
        f(); // warm-up, discarded
    }
    let mut samples = Vec::with_capacity(RUNS);
    for _ in 0..RUNS {
        let start = Instant::now();
        for _ in 0..iterations {
            f();
        }
        samples.push(start.elapsed().as_nanos() as f64 / iterations as f64);
    }
    samples.sort_by(f64::total_cmp);
    samples[RUNS / 2]
}

fn report(case: &str, ns: f64) {
    println!("{case:<44} {ns:>11.1} ns/op {:>12.0} ops/s", 1e9 / ns);
}

fn obj(entries: &[(&str, Value)]) -> Value {
    Value::Object(
        entries
            .iter()
            .map(|(k, v)| ((*k).to_owned(), v.clone()))
            .collect::<BTreeMap<_, _>>()
            .into(),
    )
}

fn s(text: &str) -> Value {
    Value::String(text.to_owned())
}

/// An `app.bsky.feed.post` record with facets, an image embed and a reply.
fn post_bytes() -> Vec<u8> {
    let cid = Cid::for_dag_cbor(b"bench");
    let blob_cid = Cid::for_raw(b"image");
    let strong_ref = |uri: &str| obj(&[("uri", s(uri)), ("cid", s(&cid.to_string()))]);
    let facet = |start: i64, end: i64, kind: &str, key: &str, value: &str| {
        obj(&[
            (
                "index",
                obj(&[
                    ("byteStart", Value::Integer(start)),
                    ("byteEnd", Value::Integer(end)),
                ]),
            ),
            (
                "features",
                Value::Array(vec![obj(&[("$type", s(kind)), (key, s(value))])]),
            ),
        ])
    };
    let post = obj(&[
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
            obj(&[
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
            obj(&[
                ("$type", s("app.bsky.embed.images")),
                (
                    "images",
                    Value::Array(vec![obj(&[
                        ("alt", s("a petrel over the sea")),
                        (
                            "aspectRatio",
                            obj(&[
                                ("width", Value::Integer(1200)),
                                ("height", Value::Integer(800)),
                            ]),
                        ),
                        (
                            "image",
                            obj(&[
                                ("$type", s("blob")),
                                ("ref", Value::Link(blob_cid)),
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
    let post = post_bytes();
    let iterations = 200_000;
    report(
        "post: dagcbor::decode -> Value",
        median_ns_per_op(iterations, || {
            black_box(dagcbor::decode(black_box(&post)).unwrap());
        }),
    );
    report(
        "post: serde_bridge::from_dag_cbor::<Value>",
        median_ns_per_op(iterations, || {
            black_box(petrel_core::from_dag_cbor::<Value>(black_box(&post)).unwrap());
        }),
    );
    report(
        "post: dagcbor::from_slice::<Value> (streaming)",
        median_ns_per_op(iterations, || {
            black_box(dagcbor::from_slice::<Value>(black_box(&post)).unwrap());
        }),
    );
}

//! Typed DAG-CBOR encode bench:
//! `cargo run --release -p petrel-bsky --example bench_cbor_encode`.
//!
//! Compares, interleaved sample by sample in one process, the `Value` path
//! (`try_encode(&value.to_value()?)`, what `to_dag_cbor` did before it
//! streamed) with `to_dag_cbor`, and the generic `Value` encode of the same
//! data as a floor. Median of 7 samples. Inputs are a synthetic profile and
//! post record; `BENCH_PROFILE_CBOR` / `BENCH_POST_CBOR` name a DAG-CBOR
//! record file to use instead.

#[path = "../tests/support/timeline_fixture.rs"]
mod fixture;

use std::hint::black_box;
use std::time::Instant;

use petrel_api::generated::app::bsky::actor::profile::Profile;
use petrel_api::generated::app::bsky::feed::post::Post;
use petrel_core::{FromValue, ToValue, Value, dagcbor, from_dag_cbor, from_json, to_dag_cbor};

const SAMPLES: usize = 7;
const ITERATIONS: usize = 200_000;

const PROFILE: &str = r#"{"$type":"app.bsky.actor.profile","displayName":"Petrel","description":"A profile with every field.","pronouns":"they/them","website":"https://example.com","avatar":{"$type":"blob","ref":{"$link":"bafkreiclp443lavogvhj3d2ob2cxbfuscni2k5jk7bebjzg7khl3esabwq"},"mimeType":"image/jpeg","size":345678},"banner":{"$type":"blob","ref":{"$link":"bafkreiclp443lavogvhj3d2ob2cxbfuscni2k5jk7bebjzg7khl3esabwq"},"mimeType":"image/png","size":12},"labels":{"$type":"com.atproto.label.defs#selfLabels","values":[{"val":"porn"}]},"pinnedPost":{"uri":"at://did:plc:abc/app.bsky.feed.post/3k2a","cid":"bafyreie5737gdxlw5i64vzichcalba3z2v5n6icifvx5xytvske7mr3hpm"},"createdAt":"2024-01-02T03:04:05.678Z"}"#;

fn load<T: FromValue>(env: &str, fallback: impl FnOnce() -> T) -> (T, &'static str) {
    match std::env::var(env) {
        Ok(path) => (
            from_dag_cbor(&std::fs::read(path).expect("read record file")).expect("decode record"),
            "file",
        ),
        Err(_) => (fallback(), "synthetic"),
    }
}

#[allow(clippy::cast_precision_loss)]
fn time(mut f: impl FnMut()) -> f64 {
    let start = Instant::now();
    for _ in 0..ITERATIONS {
        f();
    }
    start.elapsed().as_nanos() as f64 / ITERATIONS as f64
}

fn median(mut samples: Vec<f64>) -> f64 {
    samples.sort_by(f64::total_cmp);
    samples[SAMPLES / 2]
}

fn bench<T: ToValue>(name: &str, source: &str, record: &T) {
    let value: Value = record.to_value().unwrap();
    assert_eq!(
        to_dag_cbor(record).unwrap(),
        dagcbor::try_encode(&value).unwrap(),
        "paths disagree"
    );
    let value_path = || {
        black_box(dagcbor::try_encode(&black_box(record).to_value().unwrap())).unwrap();
    };
    let streamed = || {
        black_box(to_dag_cbor(black_box(record))).unwrap();
    };
    let floor = || {
        black_box(dagcbor::encode(black_box(&value)));
    };
    time(value_path);
    time(streamed);
    let (mut a, mut b, mut c) = (Vec::new(), Vec::new(), Vec::new());
    for _ in 0..SAMPLES {
        a.push(time(value_path));
        b.push(time(streamed));
        c.push(time(floor));
    }
    let (a, b, c) = (median(a), median(b), median(c));
    println!("{name} ({source}, {} bytes)", dagcbor::encode(&value).len());
    println!("  value path (to_value + try_encode) {a:>9.1} ns/op");
    println!(
        "  to_dag_cbor (streamed)             {b:>9.1} ns/op   {:.2}x",
        a / b
    );
    println!("  generic Value encode (floor)       {c:>9.1} ns/op");
}

fn main() {
    let (profile, source) = load::<Profile>("BENCH_PROFILE_CBOR", || {
        from_json(PROFILE.as_bytes()).unwrap()
    });
    bench("app.bsky.actor.profile", source, &profile);
    let (post, source) = load::<Post>("BENCH_POST_CBOR", || {
        let timeline = fixture::timeline_value(1);
        from_json(timeline["feed"][0]["post"]["record"].to_string().as_bytes()).unwrap()
    });
    bench("app.bsky.feed.post", source, &post);
}

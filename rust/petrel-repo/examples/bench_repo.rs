//! Repository hot-path micro-benchmarks: MST node encoding and CAR import/walk.
//!
//! Run with `cargo run --release -p petrel-repo --example bench_repo`.
//! Every case reports the median of 7 timed runs with a fixed iteration count.

use std::collections::BTreeMap;
use std::hint::black_box;
use std::pin::pin;
use std::task::{Context, Poll, Waker};
use std::time::{Duration, Instant};

use petrel_core::{Cid, Did, Value};
use petrel_repo::car::{CARReader, CARRepository, PublicRepositoryCAR};
use petrel_repo::crypto::K256Keypair;
use petrel_repo::error::CARReaderError;
use petrel_repo::limits::RepositoryLimits;
use petrel_repo::mst::{
    MstKeySyntax, MstNodeView, MstOptions, build_mst_from_entries, decode_mst_node, encode_mst_node,
};
use petrel_repo::repository::{OpenVerification, Repository, create_op};
use petrel_repo::types::{RepositoryReadPolicy, WriteBatch};

const RUNS: usize = 7;
const TID_ALPHABET: &[u8; 32] = b"234567abcdefghijklmnopqrstuvwxyz";
const COLLECTIONS: [&str; 4] = [
    "app.bsky.feed.post",
    "app.bsky.feed.like",
    "app.bsky.graph.follow",
    "app.bsky.feed.repost",
];

/// Drives a future to completion on the calling thread.
///
/// Everything benchmarked here reads from memory, so its futures never wait
/// on a reactor. Not using an async runtime also keeps this example building
/// on wasm32, where the workspace has none.
fn block_on<F: Future>(future: F) -> F::Output {
    let mut future = pin!(future);
    let mut context = Context::from_waker(Waker::noop());
    loop {
        if let Poll::Ready(output) = future.as_mut().poll(&mut context) {
            return output;
        }
        std::thread::yield_now();
    }
}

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

    fn below(&mut self, n: u64) -> u64 {
        self.next_u64() % n
    }
}

fn tid(micros: u64, clock: u64) -> String {
    let v = (micros << 10) | (clock & 0x3ff);
    (0..13)
        .rev()
        .map(|i| char::from(TID_ALPHABET[((v >> (i * 5)) & 0x1f) as usize]))
        .collect()
}

fn keys(n: usize) -> Vec<String> {
    let mut rng = Rng(0x5eed_1234_abcd_0001);
    let mut micros = 1_700_000_000_000_000_u64;
    (0..n)
        .map(|_| {
            micros += 1 + rng.below(5_000_000);
            let collection = COLLECTIONS[usize::try_from(rng.below(4)).unwrap()];
            format!("{collection}/{}", tid(micros, rng.below(1024)))
        })
        .collect()
}

fn median(mut samples: Vec<Duration>) -> Duration {
    samples.sort();
    samples[samples.len() / 2]
}

/// Times `f` `iters` times per run, `RUNS` runs; returns median per-iteration time.
fn bench<F: FnMut()>(iters: u32, mut f: F) -> Duration {
    f();
    let samples = (0..RUNS)
        .map(|_| {
            let start = Instant::now();
            for _ in 0..iters {
                f();
            }
            start.elapsed() / iters
        })
        .collect();
    median(samples)
}

fn report(case: &str, per_op: Duration, bytes: Option<usize>) {
    match bytes {
        Some(b) => {
            #[allow(clippy::cast_precision_loss)]
            let mbps = b as f64 / per_op.as_secs_f64() / 1_000_000.0;
            println!(
                "{case:<48} {:>12.3} ms/op {mbps:>9.1} MB/s",
                per_op.as_secs_f64() * 1e3
            );
        }
        None => println!("{case:<48} {:>12.3} ms/op", per_op.as_secs_f64() * 1e3),
    }
}

fn mst_options() -> MstOptions {
    MstOptions {
        key_syntax: MstKeySyntax::StrictAtProto,
        ..MstOptions::default()
    }
}

fn bench_mst(n: usize) {
    let value = Cid::for_dag_cbor(b"\xa1\x65$type\x72app.bsky.feed.post");
    let entries: Vec<(String, Cid)> = keys(n).into_iter().map(|k| (k, value.clone())).collect();
    let (_, blocks) = build_mst_from_entries(entries.clone(), mst_options()).unwrap();
    let views: Vec<MstNodeView> = blocks
        .iter()
        .map(|b| {
            decode_mst_node(
                &b.bytes,
                MstKeySyntax::StrictAtProto,
                &RepositoryReadPolicy::strict(),
                true,
            )
            .unwrap()
        })
        .collect();
    let node_bytes: usize = blocks.iter().map(|b| b.bytes.len()).sum();
    let iters = if n >= 100_000 { 3 } else { 20 };
    let t = bench(iters, || {
        for view in &views {
            black_box(encode_mst_node(black_box(view)).unwrap());
        }
    });
    report(
        &format!("mst encode all nodes ({n} keys, {} nodes)", views.len()),
        t,
        Some(node_bytes),
    );
    let t = bench(iters, || {
        black_box(build_mst_from_entries(entries.clone(), mst_options()).unwrap());
    });
    report(&format!("mst build_mst_from_entries ({n} keys)"), t, None);
    let t = bench(iters, || {
        for b in &blocks {
            black_box(
                decode_mst_node(
                    &b.bytes,
                    MstKeySyntax::StrictAtProto,
                    &RepositoryReadPolicy::strict(),
                    true,
                )
                .unwrap(),
            );
        }
    });
    report(
        &format!("mst decode all nodes ({n} keys)"),
        t,
        Some(node_bytes),
    );
}

fn record_value(rng: &mut Rng) -> Value {
    // Payload 200 B .. 4 KiB once CBOR-encoded.
    let len = 180 + usize::try_from(rng.below(3_900)).unwrap();
    let text: String = (0..len)
        .map(|_| char::from(b'a' + u8::try_from(rng.below(26)).unwrap()))
        .collect();
    let mut map = BTreeMap::new();
    map.insert(
        "$type".to_owned(),
        Value::String("app.bsky.feed.post".into()),
    );
    map.insert("text".to_owned(), Value::String(text));
    Value::Object(map.into())
}

struct SynthRepo {
    did: Did,
    signer: K256Keypair,
    car: Vec<u8>,
    proof_car: Vec<u8>,
    proof_rkey: String,
}

async fn synth_repo(target_bytes: usize) -> SynthRepo {
    let did = Did::parse("did:plc:benchbenchbenchbenchbenc").unwrap();
    let signer = K256Keypair::from_bytes(&[7_u8; 32]).unwrap();
    let mut repo = Repository::create(did.clone(), &signer).await.unwrap();
    let mut rng = Rng(0xcafe_f00d_0000_0042);
    let mut micros = 1_700_000_000_000_000_u64;
    let mut approx = 0_usize;
    let mut proof_rkey = String::new();
    while approx < target_bytes {
        let mut ops = Vec::with_capacity(200);
        for _ in 0..200 {
            micros += 1 + rng.below(5_000_000);
            let rkey = tid(micros, 0);
            let value = record_value(&mut rng);
            let op = create_op("app.bsky.feed.post", &rkey, &value).unwrap();
            if let petrel_repo::types::WriteOp::Create { record_cbor, .. } = &op {
                approx += record_cbor.len() + 40;
            }
            proof_rkey = rkey;
            ops.push(op);
        }
        repo = repo
            .commit_writes(WriteBatch::new(ops).unwrap(), &signer)
            .await
            .unwrap()
            .repository;
    }
    let car = repo.export_car().await.unwrap();
    let proof_car = repo
        .record_proof("app.bsky.feed.post", &proof_rkey)
        .await
        .unwrap()
        .car()
        .unwrap();
    SynthRepo {
        did,
        signer,
        car,
        proof_car,
        proof_rkey,
    }
}

fn bench_car(label: &str, car: &[u8], iters: u32) {
    let limits = RepositoryLimits::network_scale();
    let policy = RepositoryReadPolicy::strict();
    let t = bench(iters, || {
        black_box(block_on(PublicRepositoryCAR::import_bytes(car, &limits, &policy)).unwrap());
    });
    report(&format!("{label} import_bytes"), t, Some(car.len()));
    let t = bench(iters, || {
        let mut iter = PublicRepositoryCAR::blocks(black_box(car), &limits, &policy).unwrap();
        let mut sum = 0_usize;
        for block in iter.by_ref() {
            sum += block.unwrap().1.len();
        }
        black_box((sum, iter.finish().unwrap()));
    });
    report(
        &format!("{label} blocks() zero-copy walk"),
        t,
        Some(car.len()),
    );
    let t = bench(iters, || {
        black_box(CARReader::parse(black_box(car)).unwrap());
    });
    report(&format!("{label} CARReader::parse"), t, Some(car.len()));
    let t = bench(iters, || {
        black_box(CARRepository::parse(black_box(car)).unwrap());
    });
    report(&format!("{label} CARRepository::parse"), t, Some(car.len()));
    // bench:visit-begin
    let t = bench(iters, || {
        let mut records = 0_usize;
        let mut bytes = 0_usize;
        black_box(
            CARRepository::visit_records(black_box(car), |visit| {
                records += 1;
                bytes += visit.bytes.map_or(0, <[u8]>::len);
                Ok::<(), CARReaderError>(())
            })
            .unwrap(),
        );
        black_box((records, bytes));
    });
    report(
        &format!("{label} CARRepository::visit_records"),
        t,
        Some(car.len()),
    );
    // bench:visit-end
}

fn main() {
    println!("petrel-repo bench (median of {RUNS} runs)");
    // `PETREL_BENCH_REPO_CAR=<path>` benchmarks only that repository CAR.
    if let Some(path) = std::env::var_os("PETREL_BENCH_REPO_CAR") {
        let car = std::fs::read(&path).expect("read PETREL_BENCH_REPO_CAR");
        let iters = std::env::var("PETREL_BENCH_ITERS")
            .ok()
            .and_then(|value| value.parse().ok())
            .unwrap_or(20);
        println!("repo CAR: {} bytes", car.len());
        bench_car("env repo", &car, iters);
        return;
    }
    bench_mst(10_000);
    bench_mst(100_000);

    let synth = block_on(synth_repo(10 * 1024 * 1024));
    println!("synth repo CAR: {} bytes", synth.car.len());
    bench_car("synth10MB", &synth.car, 5);

    let key = synth.signer.public_key().clone();
    let t = bench(3, || {
        black_box(
            block_on(Repository::open_car(
                &synth.car,
                OpenVerification::SigningKey(key.clone()),
                Some(&synth.did),
            ))
            .unwrap(),
        );
    });
    report(
        "synth10MB Repository::open_car (verify tree)",
        t,
        Some(synth.car.len()),
    );
    let t = bench(2_000, || {
        black_box(
            block_on(Repository::verify_record_proof(
                &synth.proof_car,
                &synth.did,
                "app.bsky.feed.post",
                &synth.proof_rkey,
                OpenVerification::SigningKey(key.clone()),
            ))
            .unwrap(),
        );
    });
    report("synth verify_record_proof", t, Some(synth.proof_car.len()));

    let real = include_bytes!("../../../Tests/PetrelRepoTests/Vectors/real-repo/repo.car");
    bench_car("real-repo fixture", real, 50);
}

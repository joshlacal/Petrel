use petrel_api::generated::app::bsky::feed::get_timeline::Output as TimelineOutput;
use petrel_crypto::{Base58BTC, P256Keypair};
use serde::Serialize;
use std::env;
use std::fs;
use std::hint::black_box;
use std::path::PathBuf;
use std::time::{Duration, Instant};

// First published test vector in Tests/PetrelTests/Vectors/crypto/w3c_didkey_P256.json.
const VECTOR_SCALAR: &str = "9p4VRzdmhsnq869vQjVCTrRry7u4TtfRxhvBFJTGU2Cp";
const MESSAGE: &[u8; 76] =
    b"atproto cross-sdk benchmark payload for ECDSA low-S signing and verification";

#[derive(Serialize)]
struct Round {
    ops: u64,
    elapsed_ns: u64,
    ops_per_sec: f64,
    // Each sample times batch_size operations and is divided by that size.
    samples_ns_per_op: Vec<f64>,
}

#[derive(Serialize)]
struct Measurement {
    ops_per_sec: f64,
    ns_per_op: f64,
    min_ns_per_op: f64,
    p50_ns_per_op: f64,
    p95_ns_per_op: f64,
    max_ns_per_op: f64,
    warmup_ops: u64,
    warmup_elapsed_ns: u64,
    batch_size: usize,
    total_ops: u64,
    blackbox_checksum: String,
    rounds: Vec<Round>,
}

fn percentile(sorted: &[f64], p: f64) -> f64 {
    let rank = p * (sorted.len() - 1) as f64;
    let lo = rank.floor() as usize;
    let hi = rank.ceil() as usize;
    let fraction = rank - lo as f64;
    sorted[lo] * (1.0 - fraction) + sorted[hi] * fraction
}

fn checksum_step(acc: u64, value: u64) -> u64 {
    acc.wrapping_mul(6_364_136_223_846_793_005)
        .wrapping_add(value.wrapping_add(1))
}

fn measure(
    mut op: impl FnMut() -> u64,
    expected_value: u64,
    warmup: Duration,
    duration: Duration,
    round_count: usize,
) -> Measurement {
    let mut checksum = 0;
    let warmup_start = Instant::now();
    let mut warmup_ops = 0;
    while warmup_start.elapsed() < warmup || warmup_ops < 4 {
        checksum = checksum_step(checksum, black_box(op()));
        warmup_ops += 1;
    }
    let warmup_elapsed_ns = warmup_start.elapsed().as_nanos() as u64;
    let estimated_ns = (warmup_elapsed_ns as f64 / warmup_ops as f64).max(1.0);
    let batch_size = ((25_000.0 / estimated_ns).ceil() as usize).clamp(1, 4096);
    let mut round_results = Vec::with_capacity(round_count);
    let mut samples = Vec::with_capacity(16_384);
    let mut total_ops = 0;
    for _ in 0..round_count {
        let start = Instant::now();
        let mut ops = 0;
        while start.elapsed() < duration || ops == 0 {
            let sample_start = Instant::now();
            for _ in 0..batch_size {
                checksum = checksum_step(checksum, black_box(op()));
            }
            samples.push(sample_start.elapsed().as_nanos() as f64 / batch_size as f64);
            ops += batch_size as u64;
        }
        let elapsed = start.elapsed();
        total_ops += ops;
        round_results.push((ops, elapsed, samples.len()));
    }

    // Preserve the original timed loop. Build the per-round evidence afterwards.
    let mut rounds = Vec::with_capacity(round_count);
    let mut from = 0;
    let mut round_ns = Vec::new();
    let mut round_ops = Vec::new();
    for (ops, elapsed, until) in round_results {
        let ops_per_sec = ops as f64 / elapsed.as_secs_f64();
        round_ops.push(ops_per_sec);
        round_ns.push(elapsed.as_nanos() as f64 / ops as f64);
        rounds.push(Round {
            ops,
            elapsed_ns: elapsed.as_nanos() as u64,
            ops_per_sec,
            samples_ns_per_op: samples[from..until].to_vec(),
        });
        from = until;
    }
    samples.sort_by(f64::total_cmp);
    round_ops.sort_by(f64::total_cmp);
    round_ns.sort_by(f64::total_cmp);
    let expected_checksum =
        (0..(warmup_ops + total_ops)).fold(0, |sum, _| checksum_step(sum, expected_value));
    assert_eq!(checksum, expected_checksum, "workload result changed");
    Measurement {
        ops_per_sec: percentile(&round_ops, 0.50),
        ns_per_op: percentile(&round_ns, 0.50),
        min_ns_per_op: samples[0],
        p50_ns_per_op: percentile(&samples, 0.50),
        p95_ns_per_op: percentile(&samples, 0.95),
        max_ns_per_op: *samples.last().unwrap(),
        warmup_ops,
        warmup_elapsed_ns,
        batch_size,
        total_ops,
        blackbox_checksum: format!("0x{checksum:016x}"),
        rounds,
    }
}

fn main() -> Result<(), Box<dyn std::error::Error>> {
    let mut args = env::args_os().skip(1);
    let fixture = PathBuf::from(
        args.next()
            .ok_or("usage: bench-petrel FIXTURE OUTPUT [--smoke]")?,
    );
    let output = PathBuf::from(args.next().ok_or("missing OUTPUT")?);
    let smoke = match args.next() {
        None => false,
        Some(arg) if arg == "--smoke" && args.next().is_none() => true,
        _ => return Err("expected optional --smoke".into()),
    };
    let (warmup_ms, duration_ms, round_count) = if smoke { (60, 80, 2) } else { (550, 550, 5) };
    let warmup = Duration::from_millis(warmup_ms);
    let duration = Duration::from_millis(duration_ms);

    let timeline = fs::read(&fixture)?;
    let preflight: TimelineOutput = petrel_core::from_json(&timeline)?;
    assert_eq!(preflight.feed.len(), 50);
    let timing = measure(
        || {
            let response: TimelineOutput = petrel_core::from_json(black_box(&timeline)).unwrap();
            response.feed.len() as u64
        },
        50,
        warmup,
        duration,
        round_count,
    );

    let key = P256Keypair::from_raw(&Base58BTC::decode(VECTOR_SCALAR)?)?;
    let signature = key.sign_sync(MESSAGE)?;
    assert!(key.public_key().verify_strict(&signature, MESSAGE));
    assert!(
        !key.public_key()
            .verify_strict(&signature, b"other test message")
    );
    let verifying = measure(
        || {
            u64::from(
                key.public_key()
                    .verify_strict(black_box(&signature), black_box(MESSAGE)),
            )
        },
        1,
        warmup,
        duration,
        round_count,
    );

    let report = serde_json::json!({
        "sdk": "Petrel Rust", "smoke": smoke,
        "warmup_ms": warmup_ms, "round_duration_ms": duration_ms, "round_count": round_count,
        "timeline_bytes": timeline.len(), "verified_posts": preflight.feed.len(),
        "p256_message_bytes": MESSAGE.len(), "p256_public_did_key": key.did_key(),
        "workloads": {"W1a_timeline_decode_from_json": timing},
        "substep_diagnostics": {"W4a_sub_p256_verify_only": verifying},
    });
    fs::write(output, serde_json::to_vec_pretty(&report)?)?;
    Ok(())
}

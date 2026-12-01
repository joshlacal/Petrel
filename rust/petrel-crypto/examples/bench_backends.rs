//! Hash and signature backend micro-benchmarks for the crates as configured in the workspace.
//!
//! Run with `cargo run --release -p petrel-crypto --example bench_backends`.
//! Each case runs a fixed number of iterations seven times and reports the median.
#![allow(
    clippy::cast_precision_loss,
    clippy::similar_names,
    clippy::too_many_lines,
    clippy::unreadable_literal,
    missing_docs
)]

use std::hint::black_box;
use std::time::Instant;

use k256::ecdsa::signature::{Signer as _, Verifier as _};
use sha2::Digest as _;

const RUNS: usize = 7;

/// Returns `(median, min)` ns/op over `RUNS` timed runs after one warm-up run.
fn median_ns_per_op(iters: usize, mut f: impl FnMut()) -> (f64, f64) {
    f();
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

fn report(case: &str, (ns, min): (f64, f64), bytes: usize) {
    let rate = if bytes == 0 {
        String::new()
    } else {
        format!("  {:>9.1} MB/s", bytes as f64 / ns * 1e3)
    };
    println!("{case:<40} {ns:>12.1} ns/op (min {min:>10.1}){rate}");
}

fn main() {
    println!(
        "petrel-crypto backend benchmarks (CPU has SHA-256 instructions: {}), median of {RUNS}",
        detect::sha2()
    );
    for &size in &[256_usize, 4096, 1024 * 1024] {
        let data = vec![0xa5_u8; size];
        let iters = (64 * 1024 * 1024 / size).clamp(64, 200_000);
        let ns = median_ns_per_op(iters, || {
            for _ in 0..iters {
                black_box(sha2::Sha256::digest(black_box(&data)));
            }
        });
        report(&format!("sha256 {size} B"), ns, size);
        let ns = median_ns_per_op(iters, || {
            for _ in 0..iters {
                black_box(blake3::hash(black_box(&data)));
            }
        });
        report(&format!("blake3 {size} B"), ns, size);
    }

    let msg = [0x42_u8; 256];
    let iters = 2_000;
    let p_sk = p256::ecdsa::SigningKey::from_slice(&[7_u8; 32]).unwrap();
    let p_vk = *p_sk.verifying_key();
    let p_sig: p256::ecdsa::Signature = p_sk.sign(&msg);
    let ns = median_ns_per_op(iters, || {
        for _ in 0..iters {
            let s: p256::ecdsa::Signature = p_sk.sign(black_box(&msg));
            black_box(s);
        }
    });
    report("p256 ecdsa sign (256 B msg)", ns, 0);
    let ns = median_ns_per_op(iters, || {
        for _ in 0..iters {
            black_box(p_vk.verify(black_box(&msg), &p_sig).is_ok());
        }
    });
    report("p256 ecdsa verify (256 B msg)", ns, 0);

    let k_sk = k256::ecdsa::SigningKey::from_slice(&[7_u8; 32]).unwrap();
    let k_vk = *k_sk.verifying_key();
    let k_sig: k256::ecdsa::Signature = k_sk.sign(&msg);
    let ns = median_ns_per_op(iters, || {
        for _ in 0..iters {
            let s: k256::ecdsa::Signature = k_sk.sign(black_box(&msg));
            black_box(s);
        }
    });
    report("k256 ecdsa sign (256 B msg)", ns, 0);
    let ns = median_ns_per_op(iters, || {
        for _ in 0..iters {
            black_box(k_vk.verify(black_box(&msg), &k_sig).is_ok());
        }
    });
    report("k256 ecdsa verify (256 B msg)", ns, 0);
}

mod detect {
    #[cfg(target_arch = "aarch64")]
    pub(crate) fn sha2() -> bool {
        std::arch::is_aarch64_feature_detected!("sha2")
    }
    #[cfg(target_arch = "x86_64")]
    pub(crate) fn sha2() -> bool {
        std::arch::is_x86_feature_detected!("sha")
    }
    #[cfg(not(any(target_arch = "aarch64", target_arch = "x86_64")))]
    pub(crate) fn sha2() -> bool {
        false
    }
}

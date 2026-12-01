//! XRPC JSON decode bench: `cargo run --release -p petrel-bsky --example bench_json`.
//!
//! Median of 7 samples, each a fixed number of decodes, timed with
//! `std::time::Instant`. Cases: a 50-post `getTimeline` page decoded into the
//! generated output type with every `"$type"` first, in the middle, and last;
//! `getProfile`; and floors (`serde_json::Value`, `petrel_core::Value`) on the
//! same bytes.

#[path = "../tests/support/timeline_fixture.rs"]
mod fixture;

use std::hint::black_box;
use std::time::Instant;

use fixture::{TypeOrder, emit, profile_value, timeline_value};
use petrel_api::generated::app::bsky::actor::get_profile;
use petrel_api::generated::app::bsky::feed::get_timeline;

const SAMPLES: usize = 7;

#[allow(clippy::cast_precision_loss)]
fn median_us(iters: usize, mut f: impl FnMut()) -> f64 {
    for _ in 0..=iters / 4 {
        f();
    }
    let mut samples = Vec::with_capacity(SAMPLES);
    for _ in 0..SAMPLES {
        let start = Instant::now();
        for _ in 0..iters {
            f();
        }
        samples.push(start.elapsed().as_secs_f64() * 1e6 / iters as f64);
    }
    samples.sort_by(f64::total_cmp);
    samples[SAMPLES / 2]
}

#[allow(clippy::cast_precision_loss)]
fn report(name: &str, bytes: usize, us: f64, floor: f64) {
    let mbps = bytes as f64 / us; // bytes/µs == MB/s
    println!(
        "{name:<34} {us:>9.1} µs  {mbps:>7.1} MB/s  {:>5.2}x floor",
        us / floor
    );
}

fn main() {
    let iters: usize = std::env::var("BENCH_ITERS")
        .ok()
        .and_then(|v| v.parse().ok())
        .unwrap_or(200);
    let timeline = timeline_value(1);
    let first = emit(&timeline, TypeOrder::First);
    let middle = emit(&timeline, TypeOrder::Middle);
    let last = emit(&timeline, TypeOrder::Last);
    let profile = emit(&profile_value(7), TypeOrder::First);
    let profile_last = emit(&profile_value(7), TypeOrder::Last);

    // Sanity: every ordering decodes, to the same value, with no degraded union.
    let a: get_timeline::Output = petrel_core::from_json(first.as_bytes()).unwrap();
    for other in [&middle, &last] {
        let b: get_timeline::Output = petrel_core::from_json(other.as_bytes()).unwrap();
        assert_eq!(
            petrel_core::to_json(&a).unwrap(),
            petrel_core::to_json(&b).unwrap()
        );
    }
    assert_eq!(a.feed.len(), 50);
    let _: get_profile::Output = petrel_core::from_json(profile.as_bytes()).unwrap();

    if let Ok(case) = std::env::var("BENCH_ONLY") {
        run_only(
            &case,
            iters,
            [&first, &middle, &last, &profile, &profile_last],
        );
        return;
    }

    println!(
        "timeline page {} bytes; profile {} bytes; {iters} iters x {SAMPLES} samples (median)",
        first.len(),
        profile.len()
    );
    let floor = median_us(iters, || {
        black_box(
            serde_json::from_slice::<serde_json::Value>(black_box(first.as_bytes())).unwrap(),
        );
    });
    report(
        "timeline serde_json::Value (floor)",
        first.len(),
        floor,
        floor,
    );
    let pv = median_us(iters, || {
        black_box(
            petrel_core::from_json::<petrel_core::Value>(black_box(first.as_bytes())).unwrap(),
        );
    });
    report("timeline petrel_core::Value", first.len(), pv, floor);
    for (name, text) in [
        ("timeline typed $type first", &first),
        ("timeline typed $type middle", &middle),
        ("timeline typed $type last", &last),
    ] {
        let us = median_us(iters, || {
            black_box(
                petrel_core::from_json::<get_timeline::Output>(black_box(text.as_bytes())).unwrap(),
            );
        });
        report(name, text.len(), us, floor);
    }
    let pfloor = median_us(iters * 20, || {
        black_box(
            serde_json::from_slice::<serde_json::Value>(black_box(profile.as_bytes())).unwrap(),
        );
    });
    report(
        "profile serde_json::Value (floor)",
        profile.len(),
        pfloor,
        pfloor,
    );
    for (name, text) in [
        ("profile typed $type first", &profile),
        ("profile typed $type last", &profile_last),
    ] {
        let us = median_us(iters * 20, || {
            black_box(
                petrel_core::from_json::<get_profile::Output>(black_box(text.as_bytes())).unwrap(),
            );
        });
        report(name, text.len(), us, pfloor);
    }
}

/// Load-independent mode: run one case `iters` times, for `/usr/bin/time -l`
/// (instructions retired, cycles); `none` measures setup only.
fn run_only(case: &str, iters: usize, texts: [&String; 5]) {
    let [first, middle, last, profile, profile_last] = texts;
    for _ in 0..iters {
        match case {
            "none" => {}
            "floor" => drop(black_box(
                serde_json::from_slice::<serde_json::Value>(black_box(first.as_bytes())).unwrap(),
            )),
            "value" => drop(black_box(
                petrel_core::from_json::<petrel_core::Value>(black_box(first.as_bytes())).unwrap(),
            )),
            "first" | "middle" | "last" => {
                let text = match case {
                    "first" => first,
                    "middle" => middle,
                    _ => last,
                };
                drop(black_box(
                    petrel_core::from_json::<get_timeline::Output>(black_box(text.as_bytes()))
                        .unwrap(),
                ));
            }
            "profile" | "profile_last" => {
                let text = if case == "profile" {
                    profile
                } else {
                    profile_last
                };
                drop(black_box(
                    petrel_core::from_json::<get_profile::Output>(black_box(text.as_bytes()))
                        .unwrap(),
                ));
            }
            other => panic!("unknown BENCH_ONLY case {other}"),
        }
    }
}

# Petrel SDK performance evidence

These release benchmarks measure three public SDK operations at revision `2f56f96bf8e11eef5ef86f6ab5c6d86d026a02e8`. The [workflow](../../.github/workflows/sdk-performance-evidence.yml) checks the SDK source against that revision and runs each job on a separate standard GitHub-hosted machine. Swift runs on macOS 26 with Xcode 26.6. Rust runs on macOS 26 and Ubuntu 24.04 with Rust 1.100.0. Each build uses its recorded dependency lock.

Both timeline operations decode the complete checked-in 50-post, 120,630-byte fixture into the generated response model. Swift uses a shared Foundation JSONDecoder. Rust uses petrel_core::from_json. Each driver consumes the resulting feed length and validates the accumulated checksum. The P-256 operation verifies an existing signature on the same 76-byte message using the SDK’s strict verifier and a prepared key pair. The fixture signature is generated once before timing. Its unchanged message must verify and a changed message must fail.

| Operation | Warmup | Five timed rounds | Aggregate | Sample distribution |
| --- | --- | --- | --- | --- |
| Swift timeline | 550 ms | At least 520 ms each | Median round throughput and elapsed ns/op | Individual decode latency |
| Rust timeline and P-256 verification | At least 550 ms and four operations per workload | At least 550 ms each | Median round throughput and elapsed ns/op | Batch elapsed time divided by batch size. The calibrated batch size is recorded. |

Each hosted job runs a short smoke check after compilation, then starts a new process for the five-round measurement. The artifact contains `metrics.json` and `provenance.json` with per-round rates, latency distribution summaries, checksums, fixture digest, CPU, operating system, compiler and build settings. Latency and throughput targets use elapsed time. Virtualized runner results can vary by processor, operating system and compiler.

To reproduce the Rust run from the repository root:

```sh
export RUSTUP_TOOLCHAIN=1.100.0
export CARGO_TARGET_DIR="$(pwd)/Benchmarks/Hosted/Rust/target"
cargo build --release --locked --manifest-path Benchmarks/Hosted/Rust/Cargo.toml
python3 Benchmarks/Hosted/capture.py rust "$CARGO_TARGET_DIR/release/bench-petrel" /tmp/petrel-benchmark-rust
```

To reproduce the Swift run on macOS with Xcode 26.6:

```sh
export DEVELOPER_DIR=/Applications/Xcode_26.6.app/Contents/Developer
xcrun swift build --package-path Benchmarks/Hosted/Swift -c release --jobs 2 --only-use-versions-from-resolved-file
bin=$(xcrun swift build --package-path Benchmarks/Hosted/Swift -c release --show-bin-path)
python3 Benchmarks/Hosted/capture.py swift "$bin/HostedSwiftTimeline" /tmp/petrel-benchmark-swift
```

Append `--smoke` to either capture command for the short run.

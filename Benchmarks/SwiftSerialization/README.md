# Petrel Serialization & Protocol Benchmarks

Benchmark, allocation, and CPU profiling harness for Petrel's production Apple Silicon / Swift 6.4 serialization stack (`JSONCoders` backed by [`joshlacal/swift-serialization-simd`](https://github.com/joshlacal/swift-serialization-simd), pinned to `8cc12b47cf19719c823deefed9409f3bba0deace`), compared against Foundation `JSONDecoder` / `JSONEncoder` fallback across full generated Lexicons (~500 schemas), ATProto syntax validators, canonical DAG-CBOR, authenticated CAR repository import, and Swift macros.

## What Is Measured

| Suite | Scope | Production Path (`Petrel`) | Baseline / Reference |
|---|---|---|---|
| **W1a** | Full generated Lexicon models (`AppBskyFeedGetTimeline.Output`, `AppBskyFeedGetFeed.Output`, `AppBskyActorDefs.ProfileViewDetailed`) | `JSONCoders.decode` / `encode` (all ~500 registered Lexicon schemas, `NewCodable` backend) | Foundation `JSONDecoder` / `JSONEncoder` fallback on the exact same generated types |
| **W1b** | Explicit 3-tier timeline decode separation (`timeline-valid-50.json`, `timeline-real.json`) | Tier 1 eager typed vs Tier 2 `.lazy` capture vs Tier 3 UI hydration (first 10, all N, 2× repeated uncached access) | Tier 1 eager + O(1) `.decoded(AppBskyFeedPost.self)` |
| **W1c** | Controlled alternate & adversarial input shapes (`timeline-valid-50.json`, `timeline-real.json`) | `$type`-first, `$type`-last, reversed object keys, `+1 extraField` on every record, unknown `$type` records | `$type`-first compact shape |
| **W2** | All 8 ATProto syntax validators (`DID`, `Handle`, `NSID`, `TID`, `RecordKey`, `ATProtocolURI`, `ATProtocolDate`, `LanguageTag`) | 580-check valid + invalid batch | — |
| **W3** | Canonical DAG-CBOR (`50` decoded `AppBskyFeedPost` records) | `DAGCBOR.encodeValue` + `DAGCBOR.decodeCBORPreflight` | Pre-timing NC == Foundation byte equality |
| **W4** | Authenticated CAR import (`Tests/PetrelRepoTests/Vectors/real-repo/repo.car`) | `Repository.open(car:verification:.signingKey(key), expectedDID:)` (secp256k1 sig + all 2,388 block SHA-256 CIDs + CBOR preflight + MST walk across 1,868 records + DID match) | Oracle `expected.json` (`carstat.py`) |
| **W5** | Swift macros (freestanding `#did`..`#languageTag`, `@Parametrizable`, `@ATProtoRecord`, `@ATProtoObject`, `@ATProtoUnion`, `@PetrelWireCodable`) | Compile-time validated literals & macro `NewCodable` paths | Runtime parsing, Foundation fallback, and Wave 5E `@JSONCodable` reference |
| **Floor** | Untyped JSON tree parse (`timeline-real.json`) | `NewCodable.JSONPrimitive` | `Foundation.JSONSerialization` |
| **Prototype** *(optional, `--include-prototype`)* | Legacy ~40-model prototype in `Sources/PetrelNewCodableModels` | `NewJSONDecoder` / `NewJSONEncoder` on `NGetTimelineOutput` | Retained for continuity with earlier `0.0.1`/`e18222a` measurements; explicitly labeled `[prototype ~40 models]` |

### Pre-Timing Correctness Assertions

Every timed benchmark runs semantic equivalence checks **outside** the timed loop before measurement begins, and observably consumes every timed return value via `@inline(never) engineBlackHole(_:)`:

- `NewCodable` production decode == Foundation fallback decode (`Equatable` feed/profile equality + post summaries) and cross-encoder round-trips (`NC → NC`, `NC → Foundation`).
- `.lazy` hydrated posts (`record.decode(as: AppBskyFeedPost.self)`) == `.eager` decoded posts.
- Canonical DAG-CBOR bytes from `NewCodable`-decoded posts == bytes from Foundation-decoded posts, plus `DAGCBOR.decodeCBORPreflight`.
- `$type`-first == `$type`-last == reversed keys == `+1 extraField` (verifying `_benchExtra: "probe"` is preserved in `post.extraFields`); unknown `$type` records preserved losslessly as untyped `ATProtoData`.
- `repo.car` verified commit CID, MST root CID, DID, secp256k1 signature status, and exact 1,868 record count against `expected.json`.
- Macro models match Foundation decode/encode and runtime syntax initializers.

## Canonical Fixture Manifest (`Fixtures/MANIFEST.json`)

Exact byte sizes and full 64-hex SHA-256 digests are tracked in [`Sources/SerializationBench/Fixtures/MANIFEST.json`](Sources/SerializationBench/Fixtures/MANIFEST.json) and enforced in CI by [`Tests/PetrelTests/BenchmarkFixtureValidationTests.swift`](../../Tests/PetrelTests/BenchmarkFixtureValidationTests.swift), which parses every CID in all canonical and real fixtures through Petrel's strict binary `CID.parse(_:)` decoder (`isBlessed == true`).

| Fixture | Role | Bytes | CIDs (Strict Binary) | SHA-256 |
|---|---|---:|---|---|
| `timeline-valid-50.json` | Canonical valid-CID (pretty, 2-space indent) | 122,312 | 99 (`valid`) | `70c1a7e1b0ead0337aab837155e9bbd240f969c7b51496e6fca4396163207477` |
| `timeline-valid-50.min.json` | Canonical valid-CID (minified, for TS/Rust parity) | 84,042 | 99 (`valid`) | `acfb1b0605ae760bf3999eb5bc20ccc72856e19d6d6c713a71bcfb3c63b1f4de` |
| `timeline-real.json` | Real AppView `getTimeline` (29 items, `$type` last) | 90,955 | 116 (`valid`) | `7ca926c4e9ce1a09c291428748f9181e6a93c97dce3cc333ed25066d3a60ae65` |
| `timeline-real-type-first.json` | `timeline-real.json` with `$type` moved first | 90,955 | 116 (`valid`) | `f227c7492257ff7526176fb72764368a69e530f9a66ffc8d99ba6ddc21ead8f3` |
| `feed-discover-real.json` | Real AppView Discover `getFeed` (29 items) | 59,283 | 74 (`valid`) | `34d6e7ce187019fb4f0978063e7104f26ff5d0c7f0b3335d63a22fb202b9e200` |
| `profile-real.json` | Real AppView `getProfile` (`ProfileViewDetailed`) | 1,054 | 1 (`valid`) | `318d52814406e464976d740207f7ed509c1a917325035e2882ab344c9c10a3b7` |
| `timeline-synthetic-50.json` | **Placeholder-only** (`sample_timeline_50_posts.json`) | 120,630 | 99 (`invalid` placeholders) | `b1b7455e46ea2bc4bb3784061329c69b951e0d834a08b6be8844ac63eb0e37fe` |
| `Tests/PetrelRepoTests/Vectors/real-repo/repo.car` | Real PDS `getRepo` CAR (2,388 blocks, 1,868 records) | 860,266 | n/a (binary CAR) | `5e9dd87b6c418da73b877554b48be999d74505aaba071b6e08fb72fc5012a799` |

> **Why `timeline-synthetic-50.json` is kept separate from `timeline-valid-50.json`:**
> `timeline-synthetic-50.json` (an unmodified copy of `kotlin/src/benchmark/resources/sample_timeline_50_posts.json`) contains 99 non-base32 placeholder CID strings (e.g. `bafyreia0000testcidhash...`, `bafyreiroot0001hash`) that fail strict binary CID decoding. It is preserved untouched solely as a permissive-vs-strict validation test fixture. **All strict cross-SDK comparisons must use `timeline-valid-50.json` (pretty) and/or `timeline-valid-50.min.json` (minified)**, regenerated deterministically via `python3 Scripts/make_valid_cid_fixtures.py`.

## Running

### macOS CLI (with in-process Darwin allocation counts & bytes)

Requires Swift 6.4 on macOS 27+. `Sources/DarwinMallocCount` hooks `malloc_logger` in a separate post-timing pass (zero timing overhead) to measure heap allocations and allocated bytes per op.

```sh
cd Benchmarks/SwiftSerialization
swift run -c release SerializationBench                             # full 15-sample W1-W5 suite
swift run -c release SerializationBench --quick                     # 5-sample quick run
swift run -c release SerializationBench --filter W1b                # filter by suite/name
swift run -c release SerializationBench --json /tmp/petrel.json     # structured JSON report
swift run -c release SerializationBench --include-prototype         # also include ~40-model prototype
swift run -c release SerializationBench --profile-op prod-timeline-valid50-decode --profile-ms 4000
```

Available `--profile-op` targets: `prod-timeline-valid50-decode`, `prod-timeline-valid50-min-decode`, `prod-timeline-valid50-encode`, `prod-timeline-real-decode`, `prod-timeline-real-encode`, `prod-timeline-valid50-extra1-decode`, `prod-timeline-real-extra1-decode`, `prod-timeline-valid50-lazy-decode`, `prod-timeline-valid50-lazy-hydrate50`.

### Fallback-Compatible Apple Runner (iOS 18.0+ / macOS 15.0+ Host + Embedded OS-27 Engine)

`AppleRunner/AppleRunner.xcodeproj` (regenerated by `AppleRunner/generate_xcodeproj.py`) builds an iOS 18.0 / macOS 15.0 host binary linking only `Petrel` and loading `PetrelNewCodableEngine.framework` via `dlopen` exclusively inside `if #available(iOS 27, macOS 27, *)`:

```sh
cd Benchmarks/SwiftSerialization/AppleRunner
xcodebuild -project AppleRunner.xcodeproj -scheme SerializationBenchMacHost -configuration Release -destination 'platform=macOS,arch=arm64' -skipMacroValidation build
xcodebuild -project AppleRunner.xcodeproj -scheme SerializationBenchApp -configuration Release -destination 'generic/platform=iOS' -skipMacroValidation -allowProvisioningUpdates build
```

### Linux (Docker)

```sh
docker run --rm -v "$PWD/../..":/petrel -w /petrel/Benchmarks/SwiftSerialization swift:6.4-noble \
  bash -c 'apt-get update -qq && apt-get install -y -qq libsecret-1-dev clang >/dev/null && \
           swift build -c release && \
           clang -O2 -shared -fPIC -o .build/libmalloc_count.so Tools/malloc_count.c -ldl && \
           LD_PRELOAD=$PWD/.build/libmalloc_count.so .build/release/SerializationBench'
```

## Production Results: Apple M4 Max (`Petrel` `c4100724` + `swift-serialization-simd` `8cc12b47`)

Release (`-O`, whole-module optimization), Swift 6.4.2 / macOS 27.2.1 (`arm64`, 16 cores), 15 samples × ~120 ms/sample.

**Statistical pairing rule:** Every row reports `ops/s = 1e9 / meanNs` paired explicitly with `Mean µs = 1,000,000 / ops/s`, `p50 µs`, `p95 µs`, and `MB/s (mean)` — `ops/s` is never paired against an unlabeled `p50 µs`. *(Note: run recorded on a multi-agent host under moderate background compile load; `p50` vs `p95` spread is shown explicitly in every row.)*

### W1a: Primary Full-Model Leaderboard (Tier 1: Eager Full Typed Materialization)

| Payload | Coder | Op | Size | ops/s | Mean µs | p50 µs | p95 µs | MB/s (mean) | Allocs | Alloc Bytes | vs Foundation (mean) |
|---|---|---|---:|---:|---:|---:|---:|---:|---:|---:|---:|
| `timeline-valid-50` (pretty) | Foundation | decode | 119.4 KB | 550.2/s | 1817.6 µs | 1814.4 µs | 1845.9 µs | 67 MB/s | 7,792 | 1.34 MB | — |
| `timeline-valid-50` (pretty) | **Petrel `JSONCoders`** | decode | 119.4 KB | **4.44K/s** | **225.2 µs** | 219.9 µs | 263.0 µs | **543 MB/s** | **1,180** | **290.1 KB** | **8.07×** |
| `timeline-valid-50` (pretty) | Foundation | encode | 80.7 KB | 926.6/s | 1079.2 µs | 1077.2 µs | 1087.2 µs | 77 MB/s | 3,053 | 904.0 KB | — |
| `timeline-valid-50` (pretty) | **Petrel `JSONCoders`** | encode | 80.7 KB | **21.3K/s** | **46.88 µs** | 46.35 µs | 49.34 µs | **1763 MB/s** | **10** | **255.6 KB** | **23.02×** |
| `timeline-valid-50.min` (minified) | Foundation | decode | 82.1 KB | 518.4/s | 1929.2 µs | 1805.8 µs | 2095.1 µs | 44 MB/s | 7,792 | 1.34 MB | — |
| `timeline-valid-50.min` (minified) | **Petrel `JSONCoders`** | decode | 82.1 KB | **3.90K/s** | **256.7 µs** | 244.0 µs | 305.2 µs | **327 MB/s** | **1,180** | **290.1 KB** | **7.51×** *(quiet `--quick`: 204.3 µs / 8.93×)* |
| `timeline-valid-50.min` (minified) | Foundation | encode | 80.7 KB | 874.4/s | 1143.7 µs | 1134.1 µs | 1215.6 µs | 72 MB/s | 3,053 | 907.2 KB | — |
| `timeline-valid-50.min` (minified) | **Petrel `JSONCoders`** | encode | 80.7 KB | **21.5K/s** | **46.49 µs** | 46.42 µs | 47.15 µs | **1778 MB/s** | **10** | **255.6 KB** | **24.60×** |
| `timeline-real` (`$type` last) | Foundation | decode | 88.8 KB | 542.2/s | 1844.5 µs | 1843.3 µs | 1857.2 µs | 49 MB/s | 8,712 | 1.32 MB | — |
| `timeline-real` (`$type` last) | **Petrel `JSONCoders`** | decode | 88.8 KB | **4.66K/s** | **214.4 µs** | 214.1 µs | 218.6 µs | **424 MB/s** | **1,052** | **227.6 KB** | **8.60×** |
| `timeline-real` (`$type` last) | Foundation | encode | 90.2 KB | 806.1/s | 1240.5 µs | 1237.7 µs | 1255.6 µs | 74 MB/s | 3,905 | 1.14 MB | — |
| `timeline-real` (`$type` last) | **Petrel `JSONCoders`** | encode | 90.2 KB | **21.3K/s** | **46.95 µs** | 47.03 µs | 47.26 µs | **1967 MB/s** | **10** | **268.8 KB** | **26.42×** |
| `timeline-real-type-first` | Foundation | decode | 88.8 KB | 536.5/s | 1864.0 µs | 1857.9 µs | 1909.2 µs | 49 MB/s | 8,712 | 1.32 MB | — |
| `timeline-real-type-first` | **Petrel `JSONCoders`** | decode | 88.8 KB | **4.90K/s** | **203.9 µs** | 203.2 µs | 210.8 µs | **446 MB/s** | **1,052** | **227.6 KB** | **9.14×** |
| `discover feed` (real) | Foundation | decode | 57.9 KB | 876.1/s | 1141.4 µs | 1140.0 µs | 1169.3 µs | 52 MB/s | 5,709 | 838.2 KB | — |
| `discover feed` (real) | **Petrel `JSONCoders`** | decode | 57.9 KB | **8.04K/s** | **124.4 µs** | 123.8 µs | 127.1 µs | **476 MB/s** | **626** | **164.7 KB** | **9.17×** |
| `discover feed` (real) | Foundation | encode | 58.8 KB | 1.25K/s | 797.7 µs | 796.0 µs | 814.1 µs | 75 MB/s | 2,708 | 718.9 KB | — |
| `discover feed` (real) | **Petrel `JSONCoders`** | encode | 58.8 KB | **34.9K/s** | **28.68 µs** | 28.64 µs | 29.07 µs | **2099 MB/s** | **9** | **127.6 KB** | **27.81×** |
| `getProfile` (real) | Foundation | decode | 1.0 KB | 63.7K/s | 15.70 µs | 15.60 µs | 16.34 µs | 67 MB/s | 85 | 14.3 KB | — |
| `getProfile` (real) | **Petrel `JSONCoders`** | decode | 1.0 KB | **612.9K/s** | **1.631 µs** | 1.409 µs | 2.061 µs | **646 MB/s** | **7** | **1.0 KB** | **9.62×** |
| `getProfile` (real) | Foundation | encode | 1.0 KB | 80.8K/s | 12.37 µs | 11.42 µs | 14.23 µs | 87 MB/s | 45 | 13.5 KB | — |
| `getProfile` (real) | **Petrel `JSONCoders`** | encode | 1.0 KB | **2.03M/s** | **0.492 µs** | 0.491 µs | 0.502 µs | **2181 MB/s** | **4** | **3.6 KB** | **25.17×** |
| `timeline-synthetic-50` `[placeholder-only]` | **Petrel `JSONCoders`** | decode | 117.8 KB | 4.45K/s | 224.5 µs | 218.2 µs | 236.6 µs | 537 MB/s | 1,180 | 288.6 KB | 8.29× |

### W1b: Explicit 3-Tier Timeline Decode Separation

Never compare a lazy/deferred raw-slice capture against another SDK's eager full typed materialization. Petrel separates all three tiers explicitly:

| Payload | Tier | Scenario | ops/s | Mean µs | p50 µs | p95 µs | Allocs | Alloc Bytes | vs Tier 1 (mean) |
|---|---|---|---:|---:|---:|---:|---:|---:|---:|
| `timeline-valid-50` | **Tier 1 (Eager)** | Eager full typed decode + read all 50 posts | 4.65K/s | 215.0 µs | 214.7 µs | 218.3 µs | 1,180 | 290.1 KB | 1.00× |
| `timeline-valid-50` | **Tier 1 (Eager)** | Eager + 2× repeated read of all 50 (O(1) cast) | 4.63K/s | 215.9 µs | 215.7 µs | 217.9 µs | 1,180 | 290.1 KB | 1.00× |
| `timeline-valid-50` | **Tier 2 (Lazy)** | `.lazy` raw JSON slice capture only | 5.42K/s | 184.4 µs | 183.8 µs | 187.0 µs | 1,036 | 264.0 KB | 1.17× |
| `timeline-valid-50` | **Tier 3 (UI Hydrate)** | `.lazy` + hydrate first 10 visible posts | 5.24K/s | 190.8 µs | 189.8 µs | 191.6 µs | 1,056 | 270.7 KB | 1.13× |
| `timeline-valid-50` | **Tier 3 (UI Hydrate)** | `.lazy` + hydrate all 50 posts | 4.63K/s | 216.2 µs | 216.0 µs | 217.4 µs | 1,136 | 297.6 KB | 0.99× |
| `timeline-valid-50` | **Tier 3 (UI Hydrate)** | `.lazy` + 2× access all 50 (**uncached re-decode**) | 4.07K/s | 245.8 µs | 245.9 µs | 249.6 µs | 1,236 | 331.2 KB | **0.88×** *(vs Tier 1 2×)* |
| `timeline-real` | **Tier 1 (Eager)** | Eager full typed decode + read all 29 posts | 4.66K/s | 214.4 µs | 214.3 µs | 215.8 µs | 1,052 | 227.6 KB | 1.00× |
| `timeline-real` | **Tier 2 (Lazy)** | `.lazy` raw JSON slice capture only | 5.99K/s | 166.9 µs | 166.6 µs | 169.2 µs | 754 | 198.9 KB | 1.29× |
| `timeline-real` | **Tier 3 (UI Hydrate)** | `.lazy` + hydrate first 10 visible posts | 5.06K/s | 197.6 µs | 182.9 µs | 232.6 µs | 791 | 203.4 KB | 1.09× |
| `timeline-real` | **Tier 3 (UI Hydrate)** | `.lazy` + hydrate all 29 posts | 4.77K/s | 209.5 µs | 206.9 µs | 215.6 µs | 916 | 221.7 KB | 1.02× |
| `timeline-real` | **Tier 3 (UI Hydrate)** | `.lazy` + 2× access all 29 (**uncached re-decode**) | 4.22K/s | 236.7 µs | 236.6 µs | 240.6 µs | 1,078 | 244.5 KB | **0.95×** *(vs Tier 1 2×)* |

### W1c: Controlled Alternate & Adversarial Input Shapes

| Payload | Shape | Size | ops/s | Mean µs | p50 µs | p95 µs | Allocs | Alloc Bytes | vs `$type`-first |
|---|---|---:|---:|---:|---:|---:|---:|---:|---:|
| `timeline-valid-50` | `$type`-first (compact) | 83.6 KB | 4.58K/s | 218.2 µs | 218.2 µs | 219.6 µs | 1,180 | 290.1 KB | 1.00× |
| `timeline-valid-50` | `$type`-last (compact) | 83.6 KB | 4.10K/s | 244.0 µs | 234.5 µs | 270.2 µs | 1,180 | 290.1 KB | 0.89× |
| `timeline-valid-50` | Reversed object keys | 83.6 KB | 4.30K/s | 232.8 µs | 232.2 µs | 235.5 µs | 1,180 | 290.1 KB | 0.94× |
| `timeline-valid-50` | **`+1 extraField` (94 records)** | 85.7 KB | 2.23K/s | **448.5 µs** | 434.9 µs | 531.5 µs | **2,790** | **565.7 KB** | **0.49×** *(2.06× slower)* |
| `timeline-valid-50` | Unknown `$type` (94 records) | 84.8 KB | 3.33K/s | 300.5 µs | 300.5 µs | 303.7 µs | 1,750 | 338.0 KB | 0.73× |
| `timeline-real` | `$type`-first (compact) | 90.2 KB | 4.53K/s | 220.7 µs | 215.8 µs | 239.1 µs | 1,052 | 227.6 KB | 1.00× |
| `timeline-real` | `$type`-last (compact) | 90.2 KB | 4.12K/s | 242.6 µs | 240.9 µs | 248.8 µs | 1,052 | 227.6 KB | 0.91× |
| `timeline-real` | Reversed object keys | 90.2 KB | 4.41K/s | 226.6 µs | 225.4 µs | 228.5 µs | 1,052 | 227.6 KB | 0.97× |
| `timeline-real` | **`+1 extraField` (56 records)** | 91.4 KB | 1.78K/s | **560.7 µs** | 561.2 µs | 573.4 µs | **3,307** | **598.6 KB** | **0.39×** *(2.54× slower)* |
| `timeline-real` | Unknown `$type` (56 records) | 90.9 KB | 1.94K/s | 514.9 µs | 482.2 µs | 781.6 µs | 2,069 | 367.1 KB | 0.43× |

### W2–W5: Syntax, DAG-CBOR, Authenticated CAR, and Swift Macros

| Suite | Benchmark | Op | Size | ops/s | Mean µs | p50 µs | p95 µs | Allocs | Alloc Bytes | vs Base |
|---|---|---|---:|---:|---:|---:|---:|---:|---:|---:|
| **W2** | All-8 ATProto syntax validators (580 checks/op) | validate | — | 54.8K/s | 18.25 µs | 18.25 µs | 18.43 µs | 110 | 10.4 KB | — |
| **W3** | 50 `AppBskyFeedPost` canonical DAG-CBOR encode | encode | 9.8 KB | 14.3K/s | 69.82 µs | 68.42 µs | 71.09 µs | 300 | 58.2 KB | — |
| **W3** | 50 `AppBskyFeedPost` CBOR preflight | validate | 9.8 KB | 174.6K/s | 5.727 µs | 5.045 µs | 8.127 µs | 0 | 0 B | — |
| **W4** | `real-repo/repo.car` full verify (secp256k1 + SHA-256 + MST) | import | 840.1 KB | 463.3/s | 2158.6 µs | 1875.2 µs | 3082.3 µs | 40 | 295.1 KB | — |
| **W5** | Runtime parse 8 syntax types ×100 | construct | — | 17.3K/s | 57.70 µs | 57.69 µs | 58.33 µs | 300 | 18.9 KB | — |
| **W5** | Literal macros (`#did`..`#languageTag`) ×100 | construct | — | **257.8K/s** | **3.879 µs** | 3.871 µs | 3.971 µs | **0** | **0 B** | **14.87×** |
| **W5** | `@Parametrizable` `asQueryItems()` ×100 | encode | — | 48.2K/s | 20.76 µs | 20.56 µs | 21.75 µs | 300 | 68.8 KB | — |
| **W5** | `@ATProtoRecord` 50-batch `[Foundation]` | decode | 20.8 KB | 4.90K/s | 204.2 µs | 204.4 µs | 206.8 µs | 996 | 244.4 KB | — |
| **W5** | `@ATProtoRecord` 50-batch `[NewCodable]` | decode | 20.8 KB | 46.2K/s | 21.66 µs | 21.65 µs | 21.80 µs | 325 | 55.6 KB | 9.43× |
| **W5** | `@ATProtoRecord(preserveExtraFields: false)` 50 `[NC]` | decode | 20.8 KB | 50.2K/s | 19.93 µs | 19.87 µs | 20.31 µs | 325 | 51.8 KB | 10.25× |
| **W5** | `@PetrelWireCodable` 50-batch `[NC]` | decode | 20.8 KB | 51.1K/s | 19.57 µs | 19.48 µs | 20.16 µs | 325 | 51.8 KB | 10.44× |
| **W5** | Wave 5E `@JSONCodable` 50-batch `[reference]` | decode | 20.8 KB | 60.7K/s | 16.47 µs | 16.40 µs | 17.01 µs | 325 | 51.8 KB | 12.40× |
| **W5** | `@ATProtoRecord` + `@ATProtoUnion` 50 `[FD → NC]` | decode | 25.9 KB | 21.0K/s | 47.67 µs | 47.76 µs | 47.95 µs | 1,723 → 353 | 330 → 90 KB | 6.64× |
| **W5** | `@ATProtoRecord` 50-batch `[Foundation → NewCodable]` | encode | 20.8 KB | 213.4K/s | 4.687 µs | 4.668 µs | 4.793 µs | 371 → 8 | 185 → 64 KB | **31.90×** |
| **W5** | Wave 5E `@JSONCodable` 50-batch `[reference]` | encode | 20.8 KB | 243.1K/s | 4.114 µs | 4.104 µs | 4.148 µs | 8 | 63.6 KB | 36.34× |

## CPU Profile Breakdown (Live `sample`, 1 ms × 3 s per Op)

Captured directly against `--profile-op` on `Petrel` `c4100724` + `swift-serialization-simd` `8cc12b47` (mutually exclusive leaf CPU %):

| Profile Op | Samples | Alloc / ARC / `memcpy` | Generated Key/Field Dispatch & Union Glue | `+1 extraField` Rewind / `ATProtoData` / CBOR | `NewCodable` Parser / Writer Core | ATProto Syntax & Leaf Types | Swift Stdlib / Other |
|---|---:|---:|---:|---:|---:|---:|---:|
| `prod-timeline-valid50-decode` | 1,817 | **32.1%** | **22.0%** *(incl. `decodeEachField` 3.5%, `_NewCodableFields` 3.4%)* | 0.0% | 13.6% | **10.0%** *(26.3% incl.)* | 22.3% |
| `prod-timeline-real-decode` | 2,166 | **27.1%** | **30.9%** *(incl. `peekField`/`fastSkip` 7.4%, `decodeEachField` 5.6%)* | 0.1% | 12.4% | **8.7%** *(23.0% incl.)* | 20.9% |
| `prod-timeline-valid50-extra1-decode` | 2,064 | 17.3% | 13.0% | **42.2%** *(40.9% fallback: 20.3% CBOR diff + 16.8% raw re-parse)* | 6.9% | 5.3% | 15.1% |
| `prod-timeline-real-extra1-decode` | 2,074 | 12.4% | 13.2% | **54.4%** *(53.7% fallback: 25.2% raw re-parse + 21.8% CBOR diff)* | 6.7% | 4.5% | 8.9% |
| `prod-timeline-valid50-encode` | 2,171 | **29.8%** | **21.1%** | 0.0% | **35.1%** *(`_finishQuotedSlowPath` 13.6%)* | 4.9% | 8.9% |
| `prod-timeline-real-encode` | 2,185 | **28.4%** | **22.6%** | 0.0% | **37.4%** *(`_finishQuotedSlowPath` 12.2%)* | 6.0% | 5.6% |

**Key profiling takeaways:**
1. **Why `+1 extraField` costs 2.06×–2.54×**: On `c4100724`, any unknown field inside a registered `ATProtocolUnknown` record triggers `_PetrelPureDecodeScope.markImpure()`, which throws `__petrel_impure_rewind`, re-parses the entire record into `ATProtoData`, projects the typed record back through `toCBORValue()` → `fromCBORValue()`, runs `isSpecTolerantMatch`, and discards all three temporary trees — accounting for **42.2%–54.4% of total CPU** and **+1,610 to +2,255 extra heap allocations**.
2. **Where clean-feed decode spends CPU**: **27–32%** in ARC/malloc/`memcpy`, **22–31%** in generated key/field dispatch and `$type`-last lookahead, **23–26% inclusive** (`8.7–10.0%` self) in ATProto syntax validation (`ATProtocolURI`, `ATProtocolDate`, `DID`, `Handle`, `CIDString`), and **12–14%** in `NewCodable` parser scanning.
3. **Where encode spends CPU**: **35–37%** in `JSONWriter` (`_finishQuotedSlowPath` escaping `/` in `at://`/`https://` URIs = 12–14%), **28–30%** in ARC retaining/releasing `String` fields out of value-type structs, and **21–23%** in generated `_encodeNewCodable` field glue.

## Methodology, Attribution & Cross-SDK Verification Checklists

### Attributing Gains Fairly

- **Foundation replacement (`~8×–12×` decode, `~19×–28×` full-feed encode, up to `~32×–36×` on macro/encode paths vs R0 Foundation)** accounts for the majority of the headline speedup over Petrel's pre-`NewCodable` Foundation `JSONDecoder`/`JSONEncoder` baseline (eliminating `KeyedDecodingContainer` existential/dictionary materialization and per-object `JSONSerialization` passes).
- **Fork-specific wins in `swift-serialization-simd` (`8cc12b47`)** account for the incremental gains on top of upstream `swift-serialization` `0.0.1`: zero-allocation `peekField`/`fastSkipValue` for `$type`-last unions (cutting real-timeline allocations by ~90%), `@inlinable` cross-module specialization + concrete `JSONParserDecoder` entry points, SIMD/SWAR scanning, and Wave 5E macro encoder/decoder primitives.
- **Comparisons against fast peer SDKs (`Petrel Rust`, `jacquard`, `Petrel Kotlin`, `@atcute`, `indigo`)** typically involve **much narrower margins (`~10%–20%`)** than the `8×–36×` jump over Foundation `JSONDecoder`/`JSONEncoder`. Never extrapolate Foundation-vs-`NewCodable` multipliers into cross-SDK claims.

### Cross-SDK Verification Checklists (Required Before Publishing Comparative Numbers)

1. **Go `indigo` CAR Import (`W4`)**
   - Verify the Go benchmark performs the **same verification contract** as Petrel's `Repository.open(car:verification:.signingKey(key), expectedDID:)`:
     - `commit.VerifySignature(signingKey)` (secp256k1/P-256 signature verification against the external DID document key),
     - per-block SHA-256 CID verification across all 2,388 blocks,
     - strict DAG-CBOR validation,
     - full MST walk across all 1,868 records,
     - repository DID match against `expectedDID`.
   - Explicitly distinguish `legacyrepo.ReadRepoFromCar` vs `atproto/repo.LoadRepoFromCAR` and never pair an unverified block-streaming scan against a signature- and hash-verified import.

2. **Kotlin (`Petrel Kotlin` / `kotlinx.serialization`)**
   - Benchmark **full typed record decode** (materializing typed `AppBskyFeedPost` + validated ATProto syntax types) on the **canonical valid-CID fixtures** (`timeline-valid-50.json` / `timeline-valid-50.min.json`), **not** untyped `JsonElement` trees and **not** the legacy placeholder-CID `sample_timeline_50_posts.json`.
   - Report JVM warmup count, GC settings, and paired `ops/s` + `mean µs` + `p50 µs` + `p95 µs`.

3. **TypeScript (`@atcute`, `@atproto`) & Rust (`atrium`, `jacquard`, `petrel-bsky`)**
   - Run against the **exact same fixture bytes** verified by SHA-256 against `Fixtures/MANIFEST.json`. Because JS/Rust harnesses often benchmark minified JSON while Swift/Kotlin fixtures were historically pretty-printed, run **both** `timeline-valid-50.json` (122,312 B) and `timeline-valid-50.min.json` (84,042 B) and label which file produced each row.
   - Separate **Tier 1 (eager full typed materialization + validation)** from **Tier 2/3 (`v.unknown()` / unchecked pass-through / lazy raw-slice capture)** so deferred-decode shortcuts are never placed in the same leaderboard column as eager full-model decode.

### Specification, Interop & Safety Wording Standards

- **`$bytes` base64 padding:** The ATProto Data Model specification treats `=` base64 padding on JSON `$bytes` values as optional. Petrel emits unpadded base64 for Go `indigo` interoperability — **not** because padded producers are non-conformant. *(Current cross-language decode behavior in this repository: Swift and Kotlin accept both padded and unpadded `$bytes` on decode and emit unpadded; Rust strict modes reject padded on decode and emit unpadded.)*
- **`unsafe` block counts:** Counts of `unsafe` blocks (for example, `rust/petrel-win-acl`'s 48 `#[allow(unsafe_code)]` Win32 DACL FFI sites under `#![deny(unsafe_code)]` while non-Windows Rust crates enforce `#![forbid(unsafe_code)]`) measure **audit surface**, not vulnerability counts.
- **Official interop vector scores:** Scores such as `536/536` syntax vectors (or `3/3`, `12/12`, `6/6` data-model/MST/crypto suites) report **passing the official ATProto interoperability test suite** — they do not prove complete specification conformance.
- **Parser hardening fixes:** Describe hardening changes in `swift-serialization-simd` as **tested input-reachable traps replaced with thrown errors and verified by differential and guard-page tests**, not as proving the absence of all parser bugs.

---

## Historical Reference: Upstream `0.0.1` vs Earlier Fork (`e18222a`, Prototype ~40 Models)

Retained for historical comparison against the pre-integration prototype run (median per op, 15 samples × 150 ms/sample, `swift-serialization-simd` `e18222a` vs upstream `0.0.1`; iPhone Fork run was measured at `Thermal: fair` vs `Thermal: nominal` for `0.0.1`, and Linux Docker runs varied by up to ~30% on a shared 4-core VM):

| Payload | Op | Size | Mac M4 Max (Foundation → `0.0.1` → `e18222a` Proto) | iPhone 15 Pro Max (Foundation → `0.0.1` → `e18222a` Proto) | Allocs (Foundation → `0.0.1` → `e18222a`) |
|---|---|---:|---|---|---|
| `timeline-synthetic-50` `[placeholder-only]` | decode | 117 KB | 2.00 ms → 589 µs → 323 µs | 2.19 ms → 616 µs → 404 µs | 8,340 → 1,578 → 1,385 |
| `timeline-real` (`$type` last) | decode | 88 KB | 1.93 ms → 1.21 ms → 352 µs | 2.38 ms → 1.28 ms → 419 µs | 8,895 → 12,832 → 1,270 |
| `timeline-real-type-first` | decode | 88 KB | 1.92 ms → 585 µs → 290 µs | 2.51 ms → 624 µs → 409 µs | 8,895 → 1,412 → 1,270 |
| `discover feed` (real) | decode | 57 KB | 1.18 ms → 538 µs → 183 µs | 1.56 ms → 533 µs → 252 µs | 5,890 → 3,251 → 817 |
| `getProfile` (real) | decode | 1 KB | 15.9 µs → 5.7 µs → 3.2 µs | 20.8 µs → 6.0 µs → 3.5 µs | 84 → 13 → 13 |

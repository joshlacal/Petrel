# Petrel Serialization & Protocol Benchmarks

Benchmark, allocation, code-size, and CPU profiling harness for Petrel's production Apple Silicon / Swift 6.4 serialization stack (`JSONCoders` backed by [`joshlacal/swift-serialization-simd`](https://github.com/joshlacal/swift-serialization-simd)), compared against Foundation `JSONDecoder` / `JSONEncoder` fallback across full generated Lexicons (~500 schemas), ATProto syntax validators, canonical DAG-CBOR, authenticated CAR repository import, and Swift macros.

## What Is Measured

| Suite | Scope | Production Path (`Petrel`) | Baseline / Reference |
|---|---|---|---|
| **W1a** | Full generated Lexicon models (`AppBskyFeedGetTimeline.Output`, `AppBskyFeedGetFeed.Output`, `AppBskyActorDefs.ProfileViewDetailed`) | `JSONCoders.decode` / `encode` (all ~500 registered Lexicon schemas, `SIMDSerialization` backend) | Foundation `JSONDecoder` / `JSONEncoder` fallback on the exact same generated types |
| **W1b** | Explicit 3-tier timeline decode separation (`timeline-valid-50.json`, `timeline-real.json`) | Tier 1 eager typed vs Tier 2 `.lazy` capture vs Tier 3 UI hydration (first 10, all N, 2× repeated uncached access) | Tier 1 eager + O(1) `.decoded(AppBskyFeedPost.self)` |
| **W1c** | Controlled alternate & adversarial input shapes (`timeline-valid-50.json`, `timeline-real.json`) | `$type`-first, `$type`-last, reversed object keys, `+1 extraField` on every record, unknown `$type` records | `$type`-first compact shape |
| **W1d** | Generic (untyped) unknown slots (`timeline-valid-50.json`, `timeline-real.json`) and one post record as DAG-CBOR | `.lazy` + Foundation backend vs `ATProtoDecoding.withGenericUnknownDecoding`, decode and encode; post record `ATProtoData` vs `AppBskyFeedPost` | `.lazy` + Foundation; typed record |
| **W2** | All 8 ATProto syntax validators (`DID`, `Handle`, `NSID`, `TID`, `RecordKey`, `ATProtocolURI`, `ATProtocolDate`, `LanguageTag`) | 580-check valid + invalid batch | — |
| **W3** | Canonical DAG-CBOR (50 valid and 29 real timeline posts) | `PetrelDAGCBOR` typed encode/decode and canonical preflight | Legacy encoder bytes, CIDs and typed values |
| **W4** | Authenticated CAR import (`Tests/PetrelRepoTests/Vectors/real-repo/repo.car`) | `Repository.open(car:verification:.signingKey(key), expectedDID:)` (secp256k1 sig + all 2,388 block SHA-256 CIDs + CBOR preflight + MST walk across 1,868 records + DID match) | Oracle `expected.json` (`carstat.py`) |
| **W5** | Swift macros (freestanding `#did`..`#languageTag`, `@Parametrizable`, `@ATProtoRecord`, `@ATProtoObject`, `@ATProtoUnion`, `@PetrelWireCodable`) | Compile-time validated literals & macro `NewCodable` paths | Runtime parsing, Foundation fallback, and Wave 5E `@JSONCodable` reference |
| **W6** | 280 deterministic firehose frames carrying records from the authenticated CAR fixture | Direct binary subscription decode, relay decode and commit-record hydration | JSON bridge and exact payload comparisons |
| **Floor** | Untyped JSON tree parse (`timeline-real.json`) | `SIMDSerialization.JSONPrimitive` | `Foundation.JSONSerialization` |
| **Prototype** *(optional, `--include-prototype`)* | Legacy ~40-model prototype in `Sources/PetrelNewCodableModels` | `NewJSONDecoder` / `NewJSONEncoder` on `NGetTimelineOutput` | Retained for continuity with earlier `0.0.1`/`e18222a` measurements; explicitly labeled `[prototype ~40 models]` |

### Pre-Timing Correctness Assertions

Every timed benchmark runs semantic equivalence checks **outside** the timed loop before measurement begins, and observably consumes every timed return value via `@inline(never) engineBlackHole(_:)`:

- `NewCodable` production decode == Foundation fallback decode (`Equatable` feed/profile equality + post summaries) and cross-encoder round-trips (`NC → NC`, `NC → Foundation`).
- `.lazy` hydrated posts (`record.decode(as: AppBskyFeedPost.self)`) == `.eager` decoded posts.
- Canonical DAG-CBOR bytes from `NewCodable`-decoded posts == bytes from Foundation-decoded posts, plus `DAGCBOR.decodeCBORPreflight`.
- `$type`-first == `$type`-last == reversed keys == `+1 extraField` (verifying `_benchExtra: "probe"` is preserved in `post.extraFields`); unknown `$type` records preserved losslessly as untyped `ATProtoData`.
- `repo.car` verified commit CID, MST root CID, DID, secp256k1 signature status, and exact 1,868 record count against `expected.json`.
- Macro models match Foundation decode parity, runtime syntax initializers, and `@Parametrizable` query items in `SerializationBench` (and Foundation encode round-trip parity is verified in `Tests/PetrelAttachedMacrosTests/`).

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

Requires Swift 6.4 on macOS 26+. `Sources/DarwinMallocCount` hooks `malloc_logger` in a separate post-timing pass (zero timing overhead) to measure heap allocations and allocated bytes per op.

```sh
cd Benchmarks/SwiftSerialization
swift run -c release SerializationBench                             # full 15-sample W1–W6 suite
swift run -c release SerializationBench --quick                     # 5-sample quick run
swift run -c release SerializationBench --verify-binary             # check all binary fixtures without timing
swift run -c release SerializationBench --filter 'W3|W4|W6'         # binary workloads
swift run -c release SerializationBench --filter W1b                # filter by suite/name
swift run -c release SerializationBench --json /tmp/petrel.json     # structured JSON report
swift run -c release SerializationBench --include-prototype         # also include ~40-model prototype
swift run -c release SerializationBench --profile-op prod-timeline-valid50-decode --profile-ms 4000
```

Available `--profile-op` targets: `prod-timeline-valid50-decode`, `prod-timeline-valid50-min-decode`, `prod-timeline-valid50-encode`, `prod-timeline-real-decode`, `prod-timeline-real-encode`, `prod-timeline-valid50-extra1-decode`, `prod-timeline-real-extra1-decode`, `prod-timeline-valid50-lazy-decode`, `prod-timeline-valid50-lazy-hydrate50`. Binary targets include `w3-encode`, `w3-decode-typed`, `w3-decode-lazy`, `w3-preflight`, `w4-hydrate-eager`, `w4-hydrate-lazy`, `w4-open`, `w6-ws-typed`, `w6-relay` and `w6-relay-records`.

### Fallback-Compatible Apple Runner (iOS 18.0+ / macOS 15.0+ Host + Embedded OS-26 Engine)

`AppleRunner/AppleRunner.xcodeproj` (regenerated by `AppleRunner/generate_xcodeproj.py`) builds an iOS 18.0 / macOS 15.0 host binary linking only `Petrel` and loading `PetrelNewCodableEngine.framework` via `dlopen` exclusively inside `if #available(iOS 26, macOS 26, *)`:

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

## December 10 binary serialization candidate

Petrel revision `a2496871` uses `swift-serialization-simd` revision `01b6bb09` for the binary measurements below. The native path is available on macOS 26+, iOS 26+ and Linux. Older supported Apple OS versions use the compatibility implementation. These measurements cover only the M4 Max, macOS 27.2.1 (26B131), arm64 and Apple Swift 6.4.2. The harness used a release build with whole-module optimization, 15 samples targeting 120 ms each, and a separate allocation pass. The benchmark held the only occupied build slot at the start of the sweep on a shared host. [Complete 96-row report](Results/2026-12-10-m4-max.json)

The byte checks covered 79 posts and all 1,868 record blocks in the signed repository. Every direct re-encode reproduced the reference bytes and content identifier. The 280 firehose frames also passed direct-versus-JSON payload and wire-field comparisons, including the 480 record operations carried by 240 commits.

| Suite | Work per operation | Mean (µs) | p95 (µs) | Heap allocations |
|---|---|---:|---:|---:|
| W1a | 50-post JSON timeline, eager decode | 197.45 | 198.56 | 1,180 |
| W1a | 50-post JSON timeline, encode | 79.07 | 81.17 | 742 |
| W1b | 29-post real JSON timeline, lazy capture | 145.62 | 146.92 | 754 |
| W1c | 29-post real JSON timeline, reversed keys, eager decode | 196.51 | 199.38 | 1,052 |
| W2 | 580 syntax checks | 4.81 | 4.93 | 0 |
| W3 | 50 posts, direct binary encode | 5.02 | 5.05 | 100 |
| W3 | 50 posts, direct typed binary decode | 17.59 | 17.96 | 100 |
| W3 | 29 real posts, direct binary encode | 8.92 | 8.98 | 123 |
| W3 | 29 real posts, direct typed binary decode | 20.65 | 20.90 | 162 |
| W4 | Verify and open the signed repository | 1,541.24 | 1,580.61 | 40 |
| W4 | 1,868 records, CAR API eager decode | 12,224.83 | 12,438.88 | 94,881 |
| W4 | 1,868 records, CAR API lazy decode | 2,226.38 | 2,247.83 | 21,405 |
| W4 | 1,868 blocks, direct typed dispatch | 1,610.97 | 1,646.64 | 11,081 |
| W4 | 1,868 blocks, direct lazy capture | 449.35 | 454.59 | 3,736 |
| W4 | 1,868 blocks, preflight only | 354.06 | 358.89 | 0 |
| W4 | Verify, open and eagerly hydrate the repository | 17,271.94 | 17,678.80 | 113,959 |
| W5 | Eight literal macros × 100 | 3.88 | 4.01 | 0 |
| W5 | 50 macro-defined records, JSON decode | 16.92 | 17.07 | 325 |
| W6 | 280 frames, typed JSON bridge | 1,463.67 | 1,504.53 | 7,690 |
| W6 | 280 frames, direct typed binary decode | 292.77 | 294.85 | 3,690 |
| W6 | 280 frames, lenient relay decoder | 221.85 | 228.23 | 3,690 |
| W6 | 280 frames, strict relay decoder | 484.59 | 491.48 | 6,085 |
| W6 | 240 commit frames, decode and hydrate 480 operations | 1,376.04 | 1,423.69 | 10,783 |

For the same 50 typed posts, the compatibility encoder took 67.99 µs and the forced SwiftCBOR plus JSON fallback decoder took 460.14 µs. The direct encoder took 5.02 µs and the direct typed decoder took 17.59 µs. The JSON bridge and the direct binary subscription decoder returned the same typed messages in 5.23 and 1.05 µs per frame, respectively. The lower W4 direct-dispatch and lazy-capture numbers measure individual blocks. The CAR API additionally enforces its record compatibility rules. Archive opening and signature verification are timed in separate rows.

### Review fixes to the candidate

A review of the candidate above found two costs in Petrel and one in the serializer. JSON encoding built an error path for every date it wrote, which took a 50-post timeline from 10 heap allocations on `main` to 742. Dates and language tags stored `Foundation.Date` and `Locale.Language` inline; both are resilient types, so every generated record that held one lost its fixed layout and was copied through runtime calls. The serializer initialised a 3 KB scratch buffer for every value it skipped. The revision after the candidate fixes all three, built against `swift-serialization-simd` revision `8cb1e8cd`.

The table compares the candidate (`6578fff5` with serializer `01b6bb09`) with the fixed code on the same M4 Max. Each figure is the best median of three interleaved `--quick --filter 'W1a|W3'` runs. Other builds were running on the machine at the time, so read the ratios rather than the absolute times. All 16 parity checks passed in every run. The first round of each build is stored in `Results/2026-12-10-m4-max-review-fixes-candidate.json` and `Results/2026-12-10-m4-max-review-fixes.json`.

| Suite | Work per operation | Candidate p50 (µs) | Fixed p50 (µs) | Heap allocations |
|---|---|---:|---:|---:|
| W1a | 50-post JSON timeline, eager decode | 200.97 | 157.84 | 1,180 |
| W1a | 50-post JSON timeline, encode | 81.30 | 34.66 | 742 → 10 |
| W1a | 50-post minified JSON timeline, eager decode | 182.82 | 134.93 | 1,180 |
| W1a | 29-post real JSON timeline, eager decode | 185.53 | 149.01 | 1,052 |
| W1a | 29-post real JSON timeline, encode | 87.10 | 39.76 | 768 → 10 |
| W3 | 50 posts, direct binary encode | 5.40 | 5.58 | 100 |
| W3 | 50 posts, direct typed binary decode | 17.41 | 10.29 | 100 |
| W3 | 50 posts, preflight only | 5.77 | 3.98 | 0 |
| W3 | 29 real posts, direct binary encode | 9.26 | 9.60 | 123 |
| W3 | 29 real posts, direct typed binary decode | 20.89 | 17.25 | 162 |
| W3 | 29 real posts, preflight only | 6.97 | 5.85 | 0 |

Direct binary encode measured 3 to 4% slower than the candidate in these runs; the cause has not been isolated. W2 and W4 to W6 were not re-measured for this table.

### Archive optimization measurements

Three release executables ran the same 15-sample W4 hydration workload back-to-back. The CAR path reuses a validated root during record materialization. The final validator avoids per-record heap allocations while checking canonical bytes. Several correctness fixes landed between builds, so the table reports each full revision pair.

| Stage | Petrel / fork | CAR eager (ms) | CAR lazy (ms) | Preflight (µs) | Preflight allocations |
|---|---|---:|---:|---:|---:|
| Before scan reuse | `7f97a143` / `fc686a32` | 13.44 | 3.25 | 663.58 | 7,472 |
| CAR scan reuse | `3ee0bd50` / `8f12d3c0` | 12.57 | 2.54 | 654.02 | 7,472 |
| Final validator and limit checks | `a2496871` / `01b6bb09` | 12.47 | 2.27 | 348.68 | 0 |

Each of the ten binary profile operations ran for eight seconds, with macOS sampling the executable for three seconds at 1 ms intervals. The pre-optimization eager CAR profile reached the CBOR validator through both record preflight and raw-slice materialization. In the final profiles, canonical scanning remained visible in validation, typed decode and relay work. Signed archive open spent samples validating record maps, and direct typed WebSocket decode spent samples matching canonical CBOR keys.

The earlier SwiftCBOR-era scanner took 234.1 µs on this archive with zero allocations. The final native preflight also allocated nothing and took 354.06 µs in the full sweep. The older scanner remains faster on this workload. Verified open plus eager hydration improved from the historical 28.18 ms to 17.27 ms.

`xcrun size -m .build/release/Petrel.o` measured 31,370,160 bytes in the release object’s `__TEXT,__text` section. The earlier release object measured 21,316,448 bytes. Generated binary codec support and the accompanying SDK changes increased this section by 10,053,712 bytes (47.2%). Application download size depends on the final link.

## Production Results: Apple M4 Max (Combined Quiet 15-Sample Run)

Release (`-O`, whole-module optimization), Swift 6.4.2 / macOS 27.2.1 (`arm64`, 16 cores, idle host: 0 competing build slots, ending load 4.80), 15 samples × ~120 ms/sample, `swift-serialization-simd` `8cc12b47`.

**Revisions compared (Before → After):**
- **Before (`c4100724`)**: `Petrel` `main@origin` with `swift-serialization-simd` `8cc12b47`, prior to Petrel-side SIMD syntax, Wave 2M–5E concrete codegen/macros, and single-pass `+1 extraField`.
- **After (`55a268cd`)**: Combined Track A (`PetrelSyntaxCore` zero-alloc/SIMD16 validators & fast paths) + Track B (`PetrelMacrosPlugin` + `generator/` Wave 2M–5E concrete `JSONParserDecoder` & preformatted encoders, `-871 KB` `Petrel.o __text`) + single-pass `+1 extraField` purity fix (`ATProtoData._decodeExtraFieldValue`).

**Statistical pairing rule:** Every row reports `ops/s = 1e9 / meanNs` paired explicitly with `Mean µs = 1,000,000 / ops/s`, `p50 µs`, `p95 µs`, and `MB/s (mean)` — `ops/s` is never paired against an unlabeled `p50 µs`.

### W1a: Primary Full-Model Leaderboard (Tier 1: Eager Full Typed Materialization)

| Payload | Coder | Op | Size | Before (`c4100724`) Mean | After (`55a268cd`) ops/s | After Mean µs | p50 µs | p95 µs | MB/s (mean) | Allocs | Alloc Bytes | vs Foundation (mean) |
|---|---|---|---:|---:|---:|---:|---:|---:|---:|---:|---:|---:|
| `timeline-valid-50` (pretty) | Foundation | decode | 119.4 KB | 1817.6 µs | 564.9/s | 1770.3 µs | 1774.2 µs | 1784.2 µs | 69 MB/s | 7,792 | 1.34 MB | — |
| `timeline-valid-50` (pretty) | **Petrel `JSONCoders`** | decode | 119.4 KB | 225.2 µs | **5.20K/s** | **192.1 µs** | 192.3 µs | 194.9 µs | **637 MB/s** | **1,180** | **290.1 KB** | **9.21×** |
| `timeline-valid-50` (pretty) | Foundation | encode | 80.7 KB | 1079.2 µs | 1.01K/s | 988.4 µs | 986.8 µs | 993.9 µs | 84 MB/s | 3,053 | 916.8 KB | — |
| `timeline-valid-50` (pretty) | **Petrel `JSONCoders`** | encode | 80.7 KB | 46.88 µs | **23.1K/s** | **43.21 µs** | 43.28 µs | 43.56 µs | **1913 MB/s** | **10** | **255.6 KB** | **22.87×** |
| `timeline-valid-50.min` (minified) | Foundation | decode | 82.1 KB | 1929.2 µs | 568.7/s | 1758.5 µs | 1758.1 µs | 1788.3 µs | 48 MB/s | 7,792 | 1.34 MB | — |
| `timeline-valid-50.min` (minified) | **Petrel `JSONCoders`** | decode | 82.1 KB | 256.7 µs *(quiet 5s: 204.3)* | **5.59K/s** | **178.8 µs** | 179.5 µs | 181.5 µs | **470 MB/s** | **1,180** | **290.1 KB** | **9.83×** |
| `timeline-valid-50.min` (minified) | Foundation | encode | 80.7 KB | 1143.7 µs | 1.01K/s | 987.2 µs | 984.5 µs | 999.1 µs | 84 MB/s | 3,053 | 916.8 KB | — |
| `timeline-valid-50.min` (minified) | **Petrel `JSONCoders`** | encode | 80.7 KB | 46.49 µs | **22.4K/s** | **44.66 µs** | 44.57 µs | 45.12 µs | **1851 MB/s** | **10** | **255.6 KB** | **22.10×** |
| `timeline-real` (`$type` last) | Foundation | decode | 88.8 KB | 1844.5 µs | 553.2/s | 1807.5 µs | 1811.3 µs | 1826.0 µs | 50 MB/s | 8,712 | 1.32 MB | — |
| `timeline-real` (`$type` last) | **Petrel `JSONCoders`** | decode | 88.8 KB | 214.4 µs | **5.54K/s** | **180.4 µs** | 179.8 µs | 184.3 µs | **504 MB/s** | **1,052** | **227.6 KB** | **10.02×** |
| `timeline-real` (`$type` last) | Foundation | encode | 90.2 KB | 1240.5 µs | 856.5/s | 1167.5 µs | 1162.0 µs | 1190.1 µs | 79 MB/s | 3,905 | 1.16 MB | — |
| `timeline-real` (`$type` last) | **Petrel `JSONCoders`** | encode | 90.2 KB | 46.95 µs | **21.8K/s** | **45.80 µs** | 45.82 µs | 46.21 µs | **2016 MB/s** | **10** | **255.6 KB** | **25.49×** |
| `timeline-real-type-first` | Foundation | decode | 88.8 KB | 1864.0 µs | 549.9/s | 1818.5 µs | 1814.0 µs | 1847.0 µs | 50 MB/s | 8,712 | 1.32 MB | — |
| `timeline-real-type-first` | **Petrel `JSONCoders`** | decode | 88.8 KB | 203.9 µs | **6.09K/s** | **164.3 µs** | 164.3 µs | 165.3 µs | **554 MB/s** | **1,052** | **227.6 KB** | **11.07×** |
| `discover feed` (real) | Foundation | decode | 57.9 KB | 1141.4 µs | 886.4/s | 1128.2 µs | 1126.8 µs | 1142.0 µs | 53 MB/s | 5,709 | 838.2 KB | — |
| `discover feed` (real) | **Petrel `JSONCoders`** | decode | 57.9 KB | 124.4 µs | **9.46K/s** | **105.7 µs** | 105.6 µs | 107.2 µs | **561 MB/s** | **626** | **164.7 KB** | **10.67×** |
| `discover feed` (real) | Foundation | encode | 58.8 KB | 797.7 µs | 1.36K/s | 732.7 µs | 731.5 µs | 738.5 µs | 82 MB/s | 2,707 | 705.9 KB | — |
| `discover feed` (real) | **Petrel `JSONCoders`** | encode | 58.8 KB | 28.68 µs | **36.6K/s** | **27.35 µs** | 27.36 µs | 27.73 µs | **2201 MB/s** | **9** | **127.6 KB** | **26.79×** |
| `getProfile` (real) | Foundation | decode | 1.0 KB | 15.70 µs | 65.2K/s | 15.34 µs | 15.34 µs | 15.52 µs | 69 MB/s | 85 | 14.3 KB | — |
| `getProfile` (real) | **Petrel `JSONCoders`** | decode | 1.0 KB | 1.631 µs | **933.3K/s** | **1.071 µs** | 1.071 µs | 1.078 µs | **984 MB/s** | **7** | **1.0 KB** | **14.32×** |
| `getProfile` (real) | Foundation | encode | 1.0 KB | 12.37 µs | 89.2K/s | 11.21 µs | 11.21 µs | 11.40 µs | 96 MB/s | 45 | 13.0 KB | — |
| `getProfile` (real) | **Petrel `JSONCoders`** | encode | 1.0 KB | 0.492 µs | **2.16M/s** | **0.464 µs** | 0.465 µs | 0.470 µs | **2311 MB/s** | **4** | **3.6 KB** | **24.17×** |
| `timeline-synthetic-50` `[placeholder-only]` | **Petrel `JSONCoders`** | decode | 117.8 KB | 224.5 µs | 5.21K/s | 192.1 µs | 192.2 µs | 194.4 µs | 628 MB/s | 1,180 | 288.6 KB | 9.15× |

*(For reference, production `Petrel` across all ~500 Lexicon schemas now outperforms the legacy ~40-model prototype by 20%–25% on decode: `192.1 µs` vs `240.0 µs` on `timeline-valid-50`, and `180.4 µs` vs `217.1 µs` on `timeline-real`.)*

### W1b: Explicit 3-Tier Timeline Decode Separation

Never compare a lazy/deferred raw-slice capture against another SDK's eager full typed materialization. Petrel separates all three tiers explicitly:

| Payload | Tier | Scenario | ops/s | Mean µs | p50 µs | p95 µs | Allocs | Alloc Bytes | vs Tier 1 (mean) |
|---|---|---|---:|---:|---:|---:|---:|---:|---:|
| `timeline-valid-50` | **Tier 1 (Eager)** | Eager full typed decode + read all 50 posts | 5.12K/s | 195.4 µs | 195.4 µs | 196.7 µs | 1,180 | 290.1 KB | 1.00× |
| `timeline-valid-50` | **Tier 1 (Eager)** | Eager + 2× repeated read of all 50 (O(1) cast) | 5.05K/s | 197.8 µs | 197.7 µs | 199.6 µs | 1,180 | 290.1 KB | 0.99× |
| `timeline-valid-50` | **Tier 2 (Lazy)** | `.lazy` raw JSON slice capture only | 6.12K/s | 163.3 µs | 163.0 µs | 164.0 µs | 1,036 | 264.0 KB | 1.20× |
| `timeline-valid-50` | **Tier 3 (UI Hydrate)** | `.lazy` + hydrate first 10 visible posts | 5.99K/s | 166.9 µs | 166.9 µs | 168.9 µs | 1,056 | 270.7 KB | 1.17× |
| `timeline-valid-50` | **Tier 3 (UI Hydrate)** | `.lazy` + hydrate all 50 posts | 5.17K/s | 193.3 µs | 192.6 µs | 198.6 µs | 1,136 | 297.6 KB | 1.01× |
| `timeline-valid-50` | **Tier 3 (UI Hydrate)** | `.lazy` + 2× access all 50 (**uncached re-decode**) | 4.49K/s | 222.8 µs | 222.0 µs | 227.0 µs | 1,236 | 331.2 KB | **0.89×** *(vs Tier 1 2×)* |
| `timeline-real` | **Tier 1 (Eager)** | Eager full typed decode + read all 29 posts | 5.52K/s | 181.2 µs | 180.6 µs | 183.6 µs | 1,052 | 227.6 KB | 1.00× |
| `timeline-real` | **Tier 1 (Eager)** | Eager + 2× repeated read of all 29 (O(1) cast) | 5.53K/s | 180.9 µs | 180.7 µs | 183.2 µs | 1,052 | 227.6 KB | 1.00× |
| `timeline-real` | **Tier 2 (Lazy)** | `.lazy` raw JSON slice capture only | 6.96K/s | 143.6 µs | 143.1 µs | 145.8 µs | 754 | 198.9 KB | 1.26× |
| `timeline-real` | **Tier 3 (UI Hydrate)** | `.lazy` + hydrate first 10 visible posts | 6.62K/s | 151.0 µs | 151.1 µs | 153.0 µs | 791 | 203.4 KB | 1.20× |
| `timeline-real` | **Tier 3 (UI Hydrate)** | `.lazy` + hydrate all 29 posts | 5.75K/s | 174.1 µs | 174.0 µs | 176.5 µs | 916 | 221.7 KB | 1.04× |
| `timeline-real` | **Tier 3 (UI Hydrate)** | `.lazy` + 2× access all 29 (**uncached re-decode**) | 5.01K/s | 199.4 µs | 198.8 µs | 202.3 µs | 1,078 | 244.5 KB | **0.91×** *(vs Tier 1 2×)* |

### W1c: Controlled Alternate & Adversarial Input Shapes (Before → After Single-Pass `+1 extraField`)

| Payload | Shape | Size | Before (`c4100724`) Mean / Allocs | After (`55a268cd`) ops/s | After Mean µs | p50 µs | p95 µs | After Allocs | Alloc Bytes | After vs `$type`-first |
|---|---|---:|---|---:|---:|---:|---:|---:|---:|---:|
| `timeline-valid-50` | `$type`-first (compact) | 83.6 KB | 218.2 µs / 1,180 | 5.26K/s | 190.1 µs | 190.2 µs | 191.7 µs | 1,180 | 290.1 KB | 1.00× |
| `timeline-valid-50` | `$type`-last (compact) | 83.6 KB | 244.0 µs / 1,180 | 4.88K/s | 205.0 µs | 204.9 µs | 206.2 µs | 1,180 | 290.1 KB | 0.93× |
| `timeline-valid-50` | Reversed object keys | 83.6 KB | 232.8 µs / 1,180 | 4.83K/s | 206.8 µs | 206.5 µs | 209.2 µs | 1,180 | 290.1 KB | 0.92× |
| `timeline-valid-50` | **`+1 extraField` (94 recs)** | 85.7 KB | 448.5 µs / 2,790 | **4.34K/s** | **230.3 µs** *(1.95× faster)* | 230.3 µs | 233.8 µs | **1,650** *(-40.9%)* | **348.9 KB** | **0.83×** |
| `timeline-valid-50` | Unknown `$type` (94 recs) | 84.8 KB | 300.5 µs / 1,750 | 3.71K/s | 269.8 µs | 269.1 µs | 273.0 µs | 1,750 | 338.0 KB | 0.70× |
| `timeline-real` | `$type`-first (compact) | 90.2 KB | 220.7 µs / 1,052 | 5.60K/s | 178.5 µs | 178.2 µs | 180.7 µs | 1,052 | 227.6 KB | 1.00× |
| `timeline-real` | `$type`-last (compact) | 90.2 KB | 242.6 µs / 1,052 | 4.97K/s | 201.2 µs | 201.3 µs | 202.7 µs | 1,052 | 227.6 KB | 0.89× |
| `timeline-real` | Reversed object keys | 90.2 KB | 226.6 µs / 1,052 | 5.20K/s | 192.2 µs | 191.9 µs | 194.0 µs | 1,052 | 227.6 KB | 0.93× |
| `timeline-real` | **`+1 extraField` (56 recs)** | 91.4 KB | 560.7 µs / 3,307 | **4.53K/s** | **220.9 µs** *(2.54× faster)* | 219.6 µs | 225.3 µs | **1,336** *(-59.6%)* | **264.3 KB** | **0.81×** |
| `timeline-real` | Unknown `$type` (56 recs) | 90.9 KB | 514.9 µs / 2,069 | 3.22K/s | 310.8 µs | 310.5 µs | 317.9 µs | 2,069 | 367.1 KB | 0.57× |

### W2–W5: Syntax, DAG-CBOR, Authenticated CAR, and Swift Macros (Before → After)

| Suite | Benchmark | Op | Size | Before (`c4100724`) Mean | After (`55a268cd`) ops/s | After Mean µs | p50 µs | p95 µs | Allocs (Before → After) | Alloc Bytes | vs Base |
|---|---|---|---:|---:|---:|---:|---:|---:|---|---:|---:|
| **W2** | All-8 ATProto syntax validators (580 checks/op) | validate | — | 18.25 µs | **215.7K/s** | **4.635 µs** *(3.94×)* | 4.619 µs | 4.746 µs | **110 → 0** | **0 B** | — |
| **W3** | 50 `AppBskyFeedPost` canonical DAG-CBOR encode | encode | 9.8 KB | 69.82 µs | 15.0K/s | 66.68 µs | 66.83 µs | 67.53 µs | 300 → 300 | 58.2 KB | — |
| **W3** | 50 `AppBskyFeedPost` CBOR preflight | validate | 9.8 KB | 5.727 µs | 329.3K/s | 3.036 µs | 3.026 µs | 3.105 µs | 0 → 0 | 0 B | — |
| **W4** | `real-repo/repo.car` full verify (secp256k1 + SHA-256 + MST) | import | 840.1 KB | 2158.6 µs | **689.8/s** | **1449.8 µs** | 1448.9 µs | 1456.9 µs | 40 → 40 | 295.1 KB | — |
| **W5** | Runtime parse 8 syntax types ×100 | construct | — | 57.70 µs | **38.8K/s** | **25.79 µs** *(2.24×)* | 25.69 µs | 26.54 µs | **300 → 0** | **0 B** | — |
| **W5** | Literal macros (`#did`..`#languageTag`) ×100 | construct | — | 3.879 µs | **271.1K/s** | **3.688 µs** | 3.694 µs | 3.768 µs | 0 → 0 | 0 B | **6.99×** *(vs fast runtime)* |
| **W5** | `@Parametrizable` `asQueryItems()` ×100 | encode | — | 20.76 µs | 50.6K/s | 19.76 µs | 19.80 µs | 20.06 µs | 300 → 300 | 68.8 KB | — |
| **W5** | `@ATProtoRecord` 50-batch `[Foundation]` | decode | 20.8 KB | 204.2 µs | 4.97K/s | 201.4 µs | 200.8 µs | 203.8 µs | 996 → 996 | 244.4 KB | — |
| **W5** | `@ATProtoRecord` 50-batch `[NewCodable]` | decode | 20.8 KB | 21.66 µs | **60.2K/s** | **16.61 µs** *(1.30×)* | 16.58 µs | 16.78 µs | 325 → 325 | 55.6 KB | **12.12×** |
| **W5** | `@ATProtoRecord(preserveExtraFields: false)` 50 `[NC]` | decode | 20.8 KB | 19.93 µs | **60.0K/s** | **16.65 µs** *(1.20×)* | 16.59 µs | 16.91 µs | 325 → 325 | 51.8 KB | **12.09×** |
| **W5** | `@PetrelWireCodable` 50-batch `[NC]` | decode | 20.8 KB | 19.57 µs | **64.3K/s** | **15.56 µs** *(1.26×)* | 15.51 µs | 15.94 µs | 325 → 325 | 51.8 KB | **12.94×** |
| **W5** | Wave 5E `@JSONCodable` 50-batch `[reference]` | decode | 20.8 KB | 16.47 µs | 63.4K/s | 15.77 µs | 15.78 µs | 16.05 µs | 325 → 325 | 51.8 KB | 12.77× |
| **W5** | `@ATProtoRecord` + `@ATProtoUnion` 50 `[FD → NC]` | decode | 25.9 KB | 47.67 µs | **26.8K/s** | **37.26 µs** *(1.28×)* | 37.31 µs | 37.42 µs | 1,723 → 353 | 90.1 KB | **8.24×** |
| **W5** | `@ATProtoRecord` 50-batch `[Foundation → NewCodable]` | encode | 20.8 KB | 4.687 µs | **240.0K/s** | **4.167 µs** *(1.12×)* | 4.160 µs | 4.257 µs | 372 → 8 | 63.6 KB | **33.45×** |
| **W5** | Wave 5E `@JSONCodable` 50-batch `[reference]` | encode | 20.8 KB | 4.114 µs | 251.5K/s | 3.976 µs | 3.963 µs | 4.058 µs | 8 → 8 | 63.6 KB | 35.06× |

### Release `.o` Code Size (Before `c4100724` → After `55a268cd`)

| Artifact / Section | Before (`c4100724`) | After (`55a268cd`) | Delta |
|---|---:|---:|---:|
| `Petrel.o` `__TEXT,__text` | 22,188,068 B | **21,316,448 B** | **-871,620 B (-3.9%)** |
| `Petrel.o` `__LD,__compact_unwind` | 4,825,152 B | **4,748,640 B** | **-76,512 B (-1.6%)** |
| `Petrel.o` file size | 95,840,680 B | **93,859,632 B** | **-1,981,048 B (-2.1%)** |
| `PetrelSyntaxCore.o` `__TEXT,__text` | 97,288 B | **96,092 B** | **-1,196 B (-1.2%)** |
| `PetrelCore.o` `__TEXT,__text` | 182,344 B | **181,892 B** | **-452 B (-0.2%)** |
| `NewCodable.o` `__TEXT,__text` | 576,872 B | 576,872 B | +0 B (0.0%) |

## CPU Profile Breakdown (Live `sample`, Before `c4100724` → After `55a268cd`)

Captured directly against `--profile-op` via macOS `/usr/bin/sample` at 1 ms intervals (mutually exclusive leaf CPU %):

| Profile Op | Revision | Samples | Alloc / ARC / `memcpy` | Generated Key/Field Dispatch & Union Glue | `+1 extraField` / `ATProtoData` / CBOR *(fallback rewind incl.)* | `NewCodable` Parser / Writer Core | ATProto Syntax & Leaf Types | Swift Stdlib / Other |
|---|---|---:|---:|---:|---:|---:|---:|---:|
| `prod-timeline-valid50-decode` | Before `c4100724` | 1,817 | 32.1% | 22.0% | 0.0% *(0.0%)* | 13.6% | 10.0% | 22.3% |
| `prod-timeline-valid50-decode` | **After `55a268cd`** | 1,384 | 30.3% | **15.8%** | 0.0% *(0.0%)* | 25.7% | **8.4%** | 19.8% |
| `prod-timeline-real-decode` | Before `c4100724` | 2,166 | 27.1% | 30.9% | 0.1% *(0.0%)* | 12.4% | 8.7% | 20.9% |
| `prod-timeline-real-decode` | **After `55a268cd`** | 1,396 | 29.2% | **25.1%** | 0.0% *(0.0%)* | 20.6% | **5.5%** | 19.4% |
| `prod-timeline-valid50-extra1-decode` | Before `c4100724` | 2,064 | 17.3% | 13.0% | **42.2% *(40.9%)*** | 6.9% | 5.3% | 15.1% |
| `prod-timeline-valid50-extra1-decode` | **After `55a268cd`** | 1,368 | 32.9% | 14.0% | **2.3% *(0.0%)*** | 18.6% | 8.0% | 24.2% |
| `prod-timeline-real-extra1-decode` | Before `c4100724` | 2,074 | 12.4% | 13.2% | **54.4% *(53.7%)*** | 6.7% | 4.5% | 8.9% |
| `prod-timeline-real-extra1-decode` | **After `55a268cd`** | 1,394 | 27.0% | 20.8% | **1.6% *(0.0%)*** | 23.0% | 6.2% | 21.4% |
| `prod-timeline-valid50-encode` | Baseline `c4100724` | 2,171 | 29.8% | 21.1% | 0.0% *(0.0%)* | 35.1% *(`_finishQuotedSlowPath` 13.6%)* | 4.9% | 8.9% |
| `prod-timeline-real-encode` | Baseline `c4100724` | 2,185 | 28.4% | 22.6% | 0.0% *(0.0%)* | 37.4% *(`_finishQuotedSlowPath` 12.2%)* | 6.0% | 5.6% |

**Key profiling takeaways:**
1. **`+1 extraField` rewind eliminated (`40.9%–53.7%` → `0.0%`)**: On `c4100724`, any unknown field inside a registered `ATProtocolUnknown` record triggered `_PetrelPureDecodeScope.markImpure()`, throwing `__petrel_impure_rewind`, re-parsing the entire record into `ATProtoData`, projecting back through `toCBORValue()` → `fromCBORValue()`, and diffing with `isSpecTolerantMatch` (`42.2%–54.4%` of total CPU). Switching extra-field decoding to `ATProtoData._decodeExtraFieldValue(from:codingPathDepth:)` (which marks impure only on `.float`, duplicate unknown keys, or depth ≥ 64) reduced fallback rewinds to **0.0%** and accelerated `+1 extraField` timelines by **1.95×–2.54×** (`-40.9%` to `-59.6%` allocations).
2. **Clean-feed decode shift**: Concrete `JSONParserDecoder` + Wave 2M–5E key dispatch (Track B) cut generated dispatch/glue share (`22.0% → 15.8%` on `valid-50`, `30.9% → 25.1%` on `real`), while SIMD/zero-alloc syntax (Track A) cut syntax share (`10.0% → 8.4%` / `8.7% → 5.5%`), leaving ARC/malloc (`29–30%`) and `NewCodable` core scanning (`21–26%`) as the primary remaining runtime work.
3. **Encode profile**: `JSONWriter` (`_finishQuotedSlowPath` escaping `/` in `at://`/`https://` URIs = 12–14%) and ARC retain/release of `String` fields out of value-type structs (`28–30%`) dominate encode.

## Methodology, Attribution & Cross-SDK Verification Checklists

### Attributing Gains Fairly

- **Foundation replacement (`~9×–14×` full-feed decode, `~22×–27×` full-feed encode, up to `~33×–35×` on macro/encode paths vs R0 Foundation)** accounts for the majority of the headline speedup over Petrel's pre-`NewCodable` Foundation `JSONDecoder`/`JSONEncoder` baseline (eliminating `KeyedDecodingContainer` existential/dictionary materialization and per-object `JSONSerialization` passes).
- **Fork-specific wins in `swift-serialization-simd` (`8cc12b47`) + Petrel codegen/syntax optimizations (`55a268cd`)** account for the incremental gains on top of upstream `swift-serialization` `0.0.1`: zero-allocation `peekField`/`fastSkipValue` for `$type`-last unions (cutting real-timeline allocations by ~90%), `@inlinable` cross-module specialization + concrete `JSONParserDecoder` entry points, SIMD/SWAR scanning, single-pass `+1 extraField` preservation, and Wave 5E macro encoder/decoder primitives.
- **Comparisons against fast peer SDKs (`Petrel Rust`, `jacquard`, `Petrel Kotlin`, `@atcute`, `indigo`)** typically involve **much narrower margins (`~10%–20%`)** than the `9×–35×` jump over Foundation `JSONDecoder`/`JSONEncoder`. Never extrapolate Foundation-vs-`NewCodable` multipliers into cross-SDK claims.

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

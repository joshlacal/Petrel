# swift-serialization vs Petrel's Codable path

A benchmark of [swift-serialization](https://github.com/swiftlang/swift-serialization)
(module `NewCodable`, tag `0.0.1`) against the path Petrel uses in production:
Foundation `JSONDecoder()` / `JSONEncoder()` on Petrel's generated lexicon models.

It is a separate package so Petrel keeps its own Swift 6.1 / iOS 18 / macOS 15 floor.

## What is compared

| Side | Models | Coder |
|---|---|---|
| Petrel | `AppBskyFeedGetTimeline.Output`, `AppBskyActorDefs.ProfileViewDetailed` from `Sources/Petrel/Generated` | `JSONDecoder()` / `JSONEncoder()`, a fresh decoder per call like the generated client |
| NewCodable | ~40 prototype models in `Sources/PetrelNewCodableModels` | `NewJSONDecoder` / `NewJSONEncoder` |

The prototype models are emitted by `Scripts/emit_models.py`, a stand-in for the
work Petrel's generator would need. They keep Petrel's semantics where it costs
time:

- every object keeps unknown keys in `extraFields`;
- required fields are checked;
- unions dispatch on `$type`, with a fast path when `$type` is the first key, a
  buffered replay when it is not, and an `.unknown(type, JSONPrimitive)` case;
- AT-URIs, CIDs, DIDs, handles, URIs, datetimes and language tags are Petrel's own
  types, decoded through the same validating initializers Petrel uses
  (`LeafConformances.swift`).

What the prototype does less of than Petrel, so its numbers lean optimistic:

- Only `app.bsky.feed.post` is a typed record. Other records (threadgate,
  status, starter pack) and the generator, list and starter-pack views inside
  record embeds stay untyped `JSONPrimitive`; Petrel decodes them through its
  type registry. The harness prints how many values fell back per payload.
- No strict/lenient modes, no `ATProtocolValueContainer` memoization, no DAG-CBOR.

The harness checks, before timing, that both sides decode the same posts (URI,
author handle, like count, post text) and that each side reads back what the
other encoded.

## Fixtures

| File | Source |
|---|---|
| `timeline-synthetic-50.json` | `kotlin/src/benchmark/resources/sample_timeline_50_posts.json` (synthetic, `$type` always first) |
| `timeline-real.json`, `feed-discover-real.json`, `profile-real.json` | Catbird's preview fixtures, real AppView responses for its fixture accounts |
| `timeline-real-type-first.json` | `timeline-real.json` with `$type` moved first in every object (`Scripts/make_type_first_fixture.py`) |

## Running

Needs a Swift 6.4 toolchain. swift-serialization 0.0.1 declares macOS/iOS 27 as
its minimum, so on a Mac it builds and runs only on macOS 27.

```sh
cd Benchmarks/SwiftSerialization
swift run -c release SerializationBench            # ~1 minute
swift run -c release SerializationBench --quick    # fewer, shorter samples
```

On Linux (Petrel needs libsecret):

```sh
docker run --rm -v "$PWD/../..":/petrel -w /petrel/Benchmarks/SwiftSerialization swift:6.4-noble \
  bash -c 'apt-get update -qq && apt-get install -y -qq libsecret-1-dev clang >/dev/null && \
           swift build -c release && \
           clang -O2 -shared -fPIC -o .build/libmalloc_count.so Tools/malloc_count.c -ldl && \
           LD_PRELOAD=$PWD/.build/libmalloc_count.so .build/release/SerializationBench'
```

The `LD_PRELOAD` shim (Linux only) adds heap allocations per operation to the table.

To regenerate the models after editing the emitter:

```sh
python3 Scripts/emit_models.py > Sources/PetrelNewCodableModels/Models.swift
```

## Results: Linux x86_64

Swift 6.4.3 in Docker on a shared 4-core cloud VM. Median per operation over
15 samples. Runs on this machine varied by up to about 30%, so read speedups as
ranges. Expect different numbers on Apple silicon and iOS.

| Payload | Op | Petrel | NewCodable | Speedup | Allocations |
|---|---|---|---|---|---|
| getTimeline 50 posts, synthetic (117 KB) | decode | 3.87 ms | 1.20 ms | 3.1–3.2× | 8,621 → 1,578 |
| | encode | 2.00 ms | 168 µs | 12× | 3,645 → 22 |
| getTimeline 29 items, real (88 KB) | decode | 3.46 ms | 2.24 ms | 1.5–1.8× | 9,056 → 12,782 |
| | encode | 2.44 ms | 196 µs | 12–14× | 4,586 → 22 |
| same, `$type` moved first | decode | 3.64 ms | 1.24 ms | 2.7–2.9× | 9,055 → 1,412 |
| discover feed, real (57 KB) | decode | 2.98 ms | 1.03 ms | 1.6–2.9× | 5,983 → 3,223 |
| | encode | 1.55 ms | 120 µs | 8–13× | 3,060 → 15 |
| getProfile, real (1 KB) | decode | 26.0 µs | 7.7 µs | 3.2–5.3× | 84 → 13 |
| | encode | 17.4 µs | 1.9 µs | 7–9× | 51 → 13 |
| timeline real, untyped tree (`JSONSerialization` vs `JSONPrimitive`) | parse | 1.99 ms | 314 µs | 4.5–6.3× | 3,504 → 3,263 |

### Reading the numbers

- **Encoding** is about 12× faster with almost no allocations: NewCodable writes
  bytes directly instead of building Foundation containers.
- **Decoding** is about 3× faster when `$type` comes first in each union value.
- **Key order decides decode speed.** The AppView writes `$type` last on most
  view objects (61 of 182 in the real timeline). An internally tagged union
  then has to buffer the object as `JSONPrimitive` and replay it, which
  allocates more than Petrel does today (12,782 vs 9,056) and cuts the gain to
  about 1.5×. Moving `$type` first in the same payload brings it back to about
  2.8×. swift-serialization has no way yet to look ahead for a key without
  buffering; that is the main thing to raise upstream before adopting it.

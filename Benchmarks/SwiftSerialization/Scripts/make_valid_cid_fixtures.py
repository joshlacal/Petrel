#!/usr/bin/env python3
"""Generate canonical valid-CID 50-post timeline fixtures and MANIFEST.json.

Reads `timeline-synthetic-50.json` (kept untouched as a separate permissive-vs-strict
placeholder fixture) and replaces every non-base32 placeholder `cid`/`$link` value
with a deterministic blessed ATProto CIDv1 (`0x01 0x71 0x12 0x20 <sha256>`, multibase
`b` + lowercase RFC 4648 base32 without padding -> 59-char `bafyrei...`).

Writes:
  - Fixtures/timeline-valid-50.json      (pretty-printed, 2-space indent)
  - Fixtures/timeline-valid-50.min.json  (compact/minified, no insignificant whitespace)
  - Fixtures/MANIFEST.json               (exact byte sizes and SHA-256 hashes of all fixtures)

Usage:
  python3 Benchmarks/SwiftSerialization/Scripts/make_valid_cid_fixtures.py
"""
from __future__ import annotations

import base64
import hashlib
import json
import pathlib
import re

ROOT = pathlib.Path(__file__).resolve().parents[3]
FIXTURES_DIR = ROOT / "Benchmarks/SwiftSerialization/Sources/SerializationBench/Fixtures"
REPO_CAR = ROOT / "Tests/PetrelRepoTests/Vectors/real-repo/repo.car"

BASE32_CIDV1_RE = re.compile(r"^b[a-z2-7]+$")


def make_blessed_cidv1(label: str, codec: int = 0x71) -> str:
    """Return a deterministic blessed CIDv1 (dag-cbor 0x71 or raw 0x55, sha2-256)."""
    digest = hashlib.sha256(f"petrel-benchmark-cid-v1:{label}".encode("utf-8")).digest()
    raw = bytes([0x01, codec, 0x12, 0x20]) + digest
    return "b" + base64.b32encode(raw).decode("ascii").lower().rstrip("=")


def replace_placeholder_cids(obj, stats: dict):
    if isinstance(obj, dict):
        out = {}
        for k, v in obj.items():
            if k in ("cid", "$link") and isinstance(v, str):
                stats["total"] += 1
                if not BASE32_CIDV1_RE.match(v):
                    codec = 0x55 if k == "$link" else 0x71
                    out[k] = make_blessed_cidv1(v, codec=codec)
                    stats["replaced"] += 1
                else:
                    out[k] = v
            else:
                out[k] = replace_placeholder_cids(v, stats)
        return out
    if isinstance(obj, list):
        return [replace_placeholder_cids(item, stats) for item in obj]
    return obj


def count_cids(obj) -> tuple[int, int]:
    total = 0
    invalid_b32 = 0

    def walk(x):
        nonlocal total, invalid_b32
        if isinstance(x, dict):
            for k, v in x.items():
                if k in ("cid", "$link") and isinstance(v, str):
                    total += 1
                    if not BASE32_CIDV1_RE.match(v):
                        invalid_b32 += 1
                else:
                    walk(v)
        elif isinstance(x, list):
            for item in x:
                walk(item)

    walk(obj)
    return total, invalid_b32


def file_digest(path: pathlib.Path) -> tuple[int, str]:
    raw = path.read_bytes()
    return len(raw), hashlib.sha256(raw).hexdigest()


def main() -> None:
    src_path = FIXTURES_DIR / "timeline-synthetic-50.json"
    src_data = json.loads(src_path.read_text(encoding="utf-8"))

    stats = {"total": 0, "replaced": 0}
    valid_data = replace_placeholder_cids(src_data, stats)
    assert stats["total"] == 99 and stats["replaced"] == 99, f"unexpected CID counts: {stats}"

    pretty_path = FIXTURES_DIR / "timeline-valid-50.json"
    min_path = FIXTURES_DIR / "timeline-valid-50.min.json"

    pretty_text = json.dumps(valid_data, indent=2, ensure_ascii=False) + "\n"
    min_text = json.dumps(valid_data, separators=(",", ":"), ensure_ascii=False)

    pretty_path.write_text(pretty_text, encoding="utf-8")
    min_path.write_text(min_text, encoding="utf-8")

    # Build MANIFEST.json covering every benchmark fixture + real-repo/repo.car
    fixture_specs = [
        (
            "Benchmarks/SwiftSerialization/Sources/SerializationBench/Fixtures/timeline-valid-50.json",
            "canonical-valid-cid-pretty",
            "Canonical 50-post synthetic timeline with all 99 CIDs replaced by deterministic blessed CIDv1 (dag-cbor, sha2-256, RFC 4648 base32); pretty-printed (2-space indent).",
        ),
        (
            "Benchmarks/SwiftSerialization/Sources/SerializationBench/Fixtures/timeline-valid-50.min.json",
            "canonical-valid-cid-minified",
            "Canonical 50-post synthetic timeline with identical valid blessed CIDv1 values, compact/minified for apples-to-apples cross-SDK runs against minified TS/Rust harnesses.",
        ),
        (
            "Benchmarks/SwiftSerialization/Sources/SerializationBench/Fixtures/timeline-real.json",
            "real-appview-timeline",
            "Real Bluesky AppView getTimeline response (29 feed items, $type last in objects).",
        ),
        (
            "Benchmarks/SwiftSerialization/Sources/SerializationBench/Fixtures/timeline-real-type-first.json",
            "real-appview-timeline-type-first",
            "Exact semantic copy of timeline-real.json with $type moved to first key in every object.",
        ),
        (
            "Benchmarks/SwiftSerialization/Sources/SerializationBench/Fixtures/feed-discover-real.json",
            "real-appview-discover-feed",
            "Real Bluesky AppView Discover getFeed response.",
        ),
        (
            "Benchmarks/SwiftSerialization/Sources/SerializationBench/Fixtures/profile-real.json",
            "real-appview-profile",
            "Real Bluesky AppView getProfile (ProfileViewDetailed) response.",
        ),
        (
            "Benchmarks/SwiftSerialization/Sources/SerializationBench/Fixtures/timeline-synthetic-50.json",
            "placeholder-only",
            "Legacy synthetic 50-post timeline (copy of kotlin/src/benchmark/resources/sample_timeline_50_posts.json). Contains 99 non-base32 placeholder CIDs; kept untouched solely for permissive-vs-strict validation testing, NOT for strict cross-SDK leaderboards.",
        ),
        (
            "Tests/PetrelRepoTests/Vectors/real-repo/repo.car",
            "real-pds-car-export",
            "Unmodified com.atproto.sync.getRepo CAR export of did:plc:ewvi7nxzyoun6zhxrhs64oiz (2,388 blocks, 1,868 records, secp256k1-signed).",
        ),
    ]

    entries = []
    for rel_path, role, notes in fixture_specs:
        full_path = ROOT / rel_path
        size_bytes, sha256 = file_digest(full_path)
        entry = {
            "path": rel_path,
            "role": role,
            "bytes": size_bytes,
            "sha256": sha256,
            "notes": notes,
        }
        if full_path.suffix == ".json":
            parsed = json.loads(full_path.read_text(encoding="utf-8"))
            cid_count, bad_b32 = count_cids(parsed)
            entry["cidCount"] = cid_count
            entry["validBinaryCIDs"] = (bad_b32 == 0)
        entries.append(entry)

    manifest = {
        "schemaVersion": 1,
        "generator": "Benchmarks/SwiftSerialization/Scripts/make_valid_cid_fixtures.py",
        "fixtures": entries,
    }
    manifest_path = FIXTURES_DIR / "MANIFEST.json"
    manifest_path.write_text(json.dumps(manifest, indent=2, ensure_ascii=False) + "\n", encoding="utf-8")

    print(f"Replaced {stats['replaced']}/{stats['total']} placeholder CIDs.")
    for e in entries:
        extra = f", cids={e['cidCount']} valid={e['validBinaryCIDs']}" if "cidCount" in e else ""
        print(f"  {pathlib.Path(e['path']).name:<30} {e['bytes']:>8} B  {e['sha256']}  [{e['role']}{extra}]")


if __name__ == "__main__":
    main()

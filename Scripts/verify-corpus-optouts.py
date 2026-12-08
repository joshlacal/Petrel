#!/usr/bin/env python3
"""Live privacy & DID-resolution verifier for Tests/PetrelTests/Vectors/bsky-recorded.

Extracts EVERY ``did:plc:[a-z2-7]{24}`` and ``did:web:[a-zA-Z0-9._:%-]+`` substring
across all recorded fixture JSON files (raw UTF-8 text plus every parsed JSON key and
string value — covering profile objects, AT-URIs, replyRefs, mention facets, and
threadgate hiddenReplies), then queries ``https://public.api.bsky.app`` unauthenticated
in batches of 25 via ``app.bsky.actor.getProfiles``.

Exits non-zero if:
  - ANY fixture contains an inline ``!no-unauthenticated`` string or label,
  - ANY regex-extracted DID carries the ``!no-unauthenticated`` opt-out label live,
  - ANY regex-extracted DID fails to resolve live on ``public.api.bsky.app``, or
  - ``manifest.json``'s ``verifiedLiveDids`` does not match the corpus DID set
    (unless ``--skip-manifest-check`` is passed).

Uses Python 3 standard library only (zero external dependencies) and strictly
unauthenticated requests against ``https://public.api.bsky.app``.
"""

from __future__ import annotations

import argparse
from collections import defaultdict
from datetime import datetime, timezone
import json
from pathlib import Path
import re
import sys
import urllib.error
import urllib.parse
import urllib.request

PUBLIC_API_BASE = "https://public.api.bsky.app"
BATCH_SIZE = 25
USER_AGENT = "PetrelCorpusOptOutVerifier/1.0"

DID_PLC_RE = re.compile(r"did:plc:[a-z2-7]{24}")
DID_WEB_RE = re.compile(r"did:web:[a-zA-Z0-9._:%-]+")
DID_ANY_RE = re.compile(r"did:plc:[a-z2-7]{24}|did:web:[a-zA-Z0-9._:%-]+")


def default_corpus_dir() -> Path:
    return Path(__file__).resolve().parent.parent / "Tests" / "PetrelTests" / "Vectors" / "bsky-recorded"


def extract_dids_and_inline_optouts(
    fixture_files: list[Path],
) -> tuple[dict[str, list[tuple[str, str, str]]], list[tuple[str, str]]]:
    """Return (did -> [(file, json_path, snippet)], [(file, json_path) for inline !no-unauthenticated])."""
    occurrences: dict[str, list[tuple[str, str, str]]] = defaultdict(list)
    inline_optouts: list[tuple[str, str]] = []

    def walk(value: object, fname: str, path: str) -> None:
        if isinstance(value, dict):
            for key, child in value.items():
                child_path = f"{path}.{key}"
                for match in DID_ANY_RE.findall(key):
                    occurrences[match].append((fname, f"{child_path} [key]", key[:120]))
                walk(child, fname, child_path)
        elif isinstance(value, list):
            for idx, elem in enumerate(value):
                walk(elem, fname, f"{path}[{idx}]")
        elif isinstance(value, str):
            if "!no-unauthenticated" in value.lower():
                inline_optouts.append((fname, path))
            for match in DID_ANY_RE.findall(value):
                occurrences[match].append((fname, path, value[:120]))

    for path in fixture_files:
        raw = path.read_text(encoding="utf-8")
        if "!no-unauthenticated" in raw.lower():
            # Also captured with exact JSON path by walk(), but ensure raw text catches keys/anything else.
            pass
        parsed = json.loads(raw)
        walk(parsed, path.name, "$")

        # Belt-and-suspenders check on raw text (catches anything outside parsed strings if ever present).
        for match in DID_ANY_RE.findall(raw):
            if match not in occurrences:
                occurrences[match].append((path.name, "<raw>", match))
        if "!no-unauthenticated" in raw.lower() and not any(f == path.name for f, _ in inline_optouts):
            inline_optouts.append((path.name, "<raw>"))

    return occurrences, inline_optouts


def fetch_json(url: str, timeout: int = 30) -> dict:
    req = urllib.request.Request(
        url,
        headers={
            "Accept": "application/json",
            "User-Agent": USER_AGENT,
        },
    )
    with urllib.request.urlopen(req, timeout=timeout) as resp:
        return json.loads(resp.read().decode("utf-8"))


def probe_unresolved_did(did: str, timeout: int = 20) -> str:
    url = f"{PUBLIC_API_BASE}/xrpc/app.bsky.actor.getProfile?actor={urllib.parse.quote(did, safe='')}"
    req = urllib.request.Request(
        url,
        headers={"Accept": "application/json", "User-Agent": USER_AGENT},
    )
    try:
        with urllib.request.urlopen(req, timeout=timeout) as resp:
            return f"HTTP {resp.status}: {resp.read().decode('utf-8', errors='replace')[:160]}"
    except urllib.error.HTTPError as err:
        body = err.read().decode("utf-8", errors="replace")[:160]
        return f"HTTP {err.code}: {body}"
    except Exception as exc:  # noqa: BLE001
        return repr(exc)


def verify_dids_live(
    dids: list[str],
    timeout: int = 30,
) -> tuple[dict[str, dict], list[tuple[str, str, list[str]]], list[tuple[str, str]]]:
    """Query public.api.bsky.app getProfiles in batches of 25.

    Returns (profiles_by_did, opted_out [(did, handle, label_vals)], unresolved [(did, reason)]).
    """
    profiles_by_did: dict[str, dict] = {}
    for start in range(0, len(dids), BATCH_SIZE):
        batch = dids[start : start + BATCH_SIZE]
        qs = urllib.parse.urlencode([("actors", did) for did in batch])
        url = f"{PUBLIC_API_BASE}/xrpc/app.bsky.actor.getProfiles?{qs}"
        body = fetch_json(url, timeout=timeout)
        for profile in body.get("profiles", []):
            did = profile.get("did")
            if isinstance(did, str):
                profiles_by_did[did] = profile

    opted_out: list[tuple[str, str, list[str]]] = []
    unresolved: list[tuple[str, str]] = []

    for did in dids:
        profile = profiles_by_did.get(did)
        if profile is None:
            unresolved.append((did, probe_unresolved_did(did)))
            continue
        labels = profile.get("labels") or []
        vals = [
            str(label.get("val"))
            for label in labels
            if isinstance(label, dict) and label.get("val") is not None
        ]
        if any(val.lower() == "!no-unauthenticated" for val in vals):
            opted_out.append((did, str(profile.get("handle", "")), vals))

    return profiles_by_did, opted_out, unresolved


def extract_manifest_query_dids(manifest_path: Path) -> list[str]:
    manifest = json.loads(manifest_path.read_text(encoding="utf-8"))
    found: set[str] = set()
    for entry in manifest.get("fixtures", []):
        query = entry.get("query", "")
        if isinstance(query, str):
            unquoted = urllib.parse.unquote(query)
            found.update(DID_ANY_RE.findall(unquoted))
    return sorted(found)


def main(argv: list[str] | None = None) -> int:
    parser = argparse.ArgumentParser(
        description="Live-verify 100% of DIDs in Tests/PetrelTests/Vectors/bsky-recorded against public.api.bsky.app."
    )
    parser.add_argument(
        "--corpus-dir",
        type=Path,
        default=default_corpus_dir(),
        help="Path to recorded corpus directory (default: Tests/PetrelTests/Vectors/bsky-recorded).",
    )
    parser.add_argument(
        "--skip-manifest-check",
        action="store_true",
        help="Skip verifying manifest.json verifiedLiveDids parity.",
    )
    parser.add_argument(
        "--update-manifest",
        action="store_true",
        help="Update manifest.json verifiedLiveDids and liveVerifiedAt when live checks pass cleanly.",
    )
    parser.add_argument(
        "--timeout",
        type=int,
        default=30,
        help="Per-request HTTP timeout in seconds (default: 30).",
    )
    args = parser.parse_args(argv)

    corpus_dir: Path = args.corpus_dir.resolve()
    if not corpus_dir.is_dir():
        print(f"ERROR: corpus directory not found: {corpus_dir}", file=sys.stderr)
        return 2

    fixture_files = sorted(p for p in corpus_dir.glob("*.json") if p.name != "manifest.json")
    if not fixture_files:
        print(f"ERROR: no fixture .json files found in {corpus_dir}", file=sys.stderr)
        return 2

    occurrences, inline_optouts = extract_dids_and_inline_optouts(fixture_files)
    all_dids = sorted(occurrences.keys())
    plc_dids = [d for d in all_dids if DID_PLC_RE.fullmatch(d)]
    web_dids = [d for d in all_dids if DID_WEB_RE.fullmatch(d)]

    print(f"Corpus dir: {corpus_dir}")
    print(f"Fixtures scanned: {len(fixture_files)}")
    print(f"Unique DIDs extracted: {len(all_dids)} ({len(plc_dids)} did:plc, {len(web_dids)} did:web)")

    profiles_by_did, opted_out, unresolved = verify_dids_live(all_dids, timeout=args.timeout)
    verified_at = datetime.now(timezone.utc).strftime("%Y-%m-%dT%H:%M:%SZ")

    labelers = sorted(
        (did, str(profile.get("handle", "")))
        for did, profile in profiles_by_did.items()
        if isinstance(profile.get("associated"), dict) and profile["associated"].get("labeler") is True
    )
    print(f"Live API ({PUBLIC_API_BASE}, unauthenticated, verified {verified_at}):")
    print(f"  Resolved:   {len(profiles_by_did)} / {len(all_dids)}")
    print(f"  Opted-out:  {len(opted_out)}")
    print(f"  Unresolved: {len(unresolved)}")
    print(f"  Inline !no-unauthenticated hits: {len(inline_optouts)}")
    if labelers:
        labeler_summary = ", ".join(f"{did} (@{handle})" for did, handle in labelers)
        print(f"  Labeler services ({len(labelers)}): {labeler_summary}")
    if web_dids:
        print(f"  did:web services ({len(web_dids)}): {', '.join(web_dids)}")

    failed = False

    if inline_optouts:
        failed = True
        print("\nFAIL: inline !no-unauthenticated occurrences found:", file=sys.stderr)
        for fname, path in inline_optouts:
            print(f"  - {fname} {path}", file=sys.stderr)

    if opted_out:
        failed = True
        print("\nFAIL: opted-out (!no-unauthenticated) DIDs found:", file=sys.stderr)
        for did, handle, vals in opted_out:
            print(f"  - {did} (@{handle}) labels={vals}", file=sys.stderr)
            for fname, path, snippet in occurrences[did]:
                print(f"      {fname} {path}: {snippet!r}", file=sys.stderr)

    if unresolved:
        failed = True
        print("\nFAIL: unresolvable DIDs found:", file=sys.stderr)
        for did, reason in unresolved:
            print(f"  - {did} ({reason})", file=sys.stderr)
            for fname, path, snippet in occurrences[did]:
                print(f"      {fname} {path}: {snippet!r}", file=sys.stderr)

    manifest_path = corpus_dir / "manifest.json"
    if manifest_path.is_file():
        query_dids = extract_manifest_query_dids(manifest_path)
        extra_query_dids = [d for d in query_dids if d not in profiles_by_did]
        if extra_query_dids:
            q_profiles, q_opted_out, q_unresolved = verify_dids_live(extra_query_dids, timeout=args.timeout)
            profiles_by_did.update(q_profiles)
            if q_opted_out or q_unresolved:
                failed = True
                print(
                    f"\nFAIL: manifest.json query DIDs failed live check: opted_out={q_opted_out}, unresolved={q_unresolved}",
                    file=sys.stderr,
                )
        q_resolved = sum(1 for d in query_dids if d in profiles_by_did)
        print(f"  Manifest query DIDs verified live: {q_resolved} / {len(query_dids)}")

        if args.update_manifest and not failed:
            manifest = json.loads(manifest_path.read_text(encoding="utf-8"))
            manifest["liveVerifiedAt"] = verified_at
            manifest["verifiedLiveDids"] = all_dids
            if isinstance(manifest.get("sanitization"), dict):
                manifest["sanitization"]["totalVerifiedLiveDids"] = len(all_dids)
                manifest["sanitization"]["remainingOptedOutAccounts"] = 0
                manifest["sanitization"]["remainingUnresolvableDids"] = 0
            manifest_path.write_text(json.dumps(manifest, indent=2, ensure_ascii=False) + "\n", encoding="utf-8")
            print(f"Updated {manifest_path} with {len(all_dids)} verifiedLiveDids at {verified_at}.")
        elif not args.skip_manifest_check:
            manifest = json.loads(manifest_path.read_text(encoding="utf-8"))
            recorded_dids = manifest.get("verifiedLiveDids")
            if not isinstance(recorded_dids, list):
                failed = True
                print("\nFAIL: manifest.json is missing verifiedLiveDids array.", file=sys.stderr)
            else:
                recorded_set = set(recorded_dids)
                corpus_set = set(all_dids)
                missing_from_manifest = sorted(corpus_set - recorded_set)
                stale_in_manifest = sorted(recorded_set - corpus_set)
                if missing_from_manifest or stale_in_manifest or recorded_dids != sorted(recorded_set):
                    failed = True
                    print("\nFAIL: manifest.json verifiedLiveDids is out of sync with fixtures:", file=sys.stderr)
                    if missing_from_manifest:
                        print(f"  Missing from manifest ({len(missing_from_manifest)}): {missing_from_manifest}", file=sys.stderr)
                    if stale_in_manifest:
                        print(f"  Stale in manifest ({len(stale_in_manifest)}): {stale_in_manifest}", file=sys.stderr)
                    if recorded_dids != sorted(recorded_set):
                        print("  verifiedLiveDids is not strictly sorted/deduplicated.", file=sys.stderr)
                else:
                    print(f"  Manifest verifiedLiveDids sync: OK ({len(recorded_dids)} DIDs)")

    if failed:
        return 1

    print("\nPASS: 100% of corpus DIDs resolved live with 0 opted-out and 0 unresolvable.")
    return 0


if __name__ == "__main__":
    raise SystemExit(main())

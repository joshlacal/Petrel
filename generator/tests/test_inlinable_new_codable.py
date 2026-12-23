"""Unit and manifest tests for per-namespace `@inlinable` NewCodable generation."""

import asyncio
import json
import pathlib
import re
import sys
import tempfile
import unittest


GENERATOR_DIR = pathlib.Path(__file__).resolve().parents[1]
TESTS_DIR = pathlib.Path(__file__).resolve().parent
REPO_ROOT = GENERATOR_DIR.parent
sys.path.insert(0, str(GENERATOR_DIR))
sys.path.insert(0, str(TESTS_DIR))

from cycle_detector import CycleDetector  # noqa: E402
from main import (  # noqa: E402
    DEFAULT_INLINABLE_NEW_CODABLE_NAMESPACES,
    HOT_CORE_UNKNOWN_TYPES,
    InlinableNewCodablePolicy,
    generate_ATProtocolUnknownRegistry,
    normalize_inlinable_new_codable,
    run_manifest,
)
from swift_code_generator import SwiftCodeGenerator  # noqa: E402
from test_generated_safety import (  # noqa: E402
    collect_swift_tree_files,
    strip_swift_comments_and_strings,
)


_LEXICON_ID_RE = re.compile(r"// lexicon: \d+, id: (\S+)")
_FUNC_DECL_RE = re.compile(
    r"^\s*(?:@\w+(?:\([^)]*\))?\s+)*"
    r"(?:(?:public|internal|private|fileprivate|static|class|final|override|mutating|nonmutating)\s+)*"
    r"func\s+"
    r"(?P<name>_decodeNewCodable|_encodeNewCodable|_decodeDAGCBOR|_encodeDAGCBOR|decode|encode|decodeEventStreamPayload|_petrelFastDecodeJSON|_petrelFastEncodeJSON|_petrelFastDecodeDAGCBOR|_petrelFastEncodeDAGCBOR|field|visitUTF8Bytes)\b"
    r"(?P<rest>.*)$"
)
_AT_INLINABLE_RE = re.compile(r"@inlinable\b")
_AT_USABLE_FROM_INLINE_RE = re.compile(r"@usableFromInline\b")


def _declaration_has_inlinable(lines: list[str], decl_index: int) -> bool:
    """Return True if the declaration at `decl_index` carries `@inlinable` on itself or its attribute block."""
    if _AT_INLINABLE_RE.search(lines[decl_index]):
        return True
    idx = decl_index - 1
    paren_balance = 0
    while idx >= 0:
        stripped = lines[idx].strip()
        if not stripped:
            idx -= 1
            continue
        # Handle multi-line attributes such as `@available(\n    macOS 26, *\n)` scanning upward.
        if paren_balance > 0:
            paren_balance += stripped.count(")") - stripped.count("(")
            if _AT_INLINABLE_RE.search(stripped):
                return True
            if paren_balance <= 0 and not stripped.startswith("@"):
                break
            idx -= 1
            continue
        if stripped.startswith("@"):
            if _AT_INLINABLE_RE.search(stripped):
                return True
            idx -= 1
            continue
        if stripped.endswith(")"):
            balance = stripped.count(")") - stripped.count("(")
            if balance > 0:
                paren_balance = balance
                idx -= 1
                continue
        break
    return False


def audit_generated_lexicon_inlinable(
    text: str,
    *,
    expect_inlinable: bool,
    label: str = "<snippet>",
) -> tuple[list[str], dict[str, int]]:
    """Audit a generated Swift lexicon file against its `inlinable_new_codable` policy.

    Checks comment- and string-body-stripped Swift code so comments cannot satisfy or
    bypass any rule:
    * Zero `_petrelFastDecodeJSON` / `_petrelFastEncodeJSON` hooks may ever have `@inlinable`.
    * When `expect_inlinable` is True (hot tier), every generated NewCodable decode/encode
      and UTF-8 matcher method MUST carry `@inlinable`.
    * When `expect_inlinable` is False (cold tier / Ozone / Fixture), zero `@inlinable`
      and zero `@usableFromInline` attributes may appear anywhere in the file.
    """
    cleaned = strip_swift_comments_and_strings(text, strip_strings=True)
    lines = cleaned.splitlines()
    violations: list[str] = []
    counts = {
        "nc_decode_encode": 0,
        "nc_helpers": 0,
        "fast_hooks": 0,
        "inlinable": len(_AT_INLINABLE_RE.findall(cleaned)),
        "usable_from_inline": len(_AT_USABLE_FROM_INLINE_RE.findall(cleaned)),
    }

    if not expect_inlinable:
        for match in _AT_INLINABLE_RE.finditer(cleaned):
            line_no = cleaned.count("\n", 0, match.start()) + 1
            violations.append(f"{label}:{line_no}: unexpected @inlinable in cold/non-inlinable file")
        for match in _AT_USABLE_FROM_INLINE_RE.finditer(cleaned):
            line_no = cleaned.count("\n", 0, match.start()) + 1
            violations.append(f"{label}:{line_no}: unexpected @usableFromInline in cold/non-inlinable file")

    for i, line in enumerate(lines):
        match = _FUNC_DECL_RE.match(line)
        if not match:
            continue
        name = match.group("name")
        # Include the next few signature lines when SwiftFormat wraps parameter lists.
        sig_window = " ".join(l.strip() for l in lines[i : min(i + 5, len(lines))])

        if name in ("_petrelFastDecodeJSON", "_petrelFastEncodeJSON", "_petrelFastDecodeDAGCBOR", "_petrelFastEncodeDAGCBOR"):
            counts["fast_hooks"] += 1
            if _declaration_has_inlinable(lines, i):
                violations.append(f"{label}:{i + 1}: concrete hook {name} must never be @inlinable")
            continue

        is_nc_decode_encode = False
        is_nc_helper = False
        if name in ("_decodeNewCodable", "_encodeNewCodable", "_decodeDAGCBOR", "_encodeDAGCBOR", "decodeEventStreamPayload"):
            is_nc_decode_encode = True
        elif name == "decode" and ("JSONDecoderProtocol" in sig_window or "JSONParserDecoder" in sig_window or "CBORDecoderProtocol" in sig_window or "CBORParserDecoder" in sig_window):
            is_nc_decode_encode = True
        elif name == "encode" and ("JSONDirectEncoder" in sig_window or "JSONEncoderProtocol" in sig_window or "CBORDirectEncoder" in sig_window or "CBOREncoderProtocol" in sig_window):
            is_nc_decode_encode = True
        elif name in ("field", "visitUTF8Bytes") and "UTF8Span" in sig_window:
            is_nc_helper = True
        else:
            continue

        if is_nc_decode_encode:
            counts["nc_decode_encode"] += 1
        else:
            counts["nc_helpers"] += 1

        has_inlinable = _declaration_has_inlinable(lines, i)
        if expect_inlinable and not has_inlinable:
            violations.append(f"{label}:{i + 1}: hot-tier NewCodable method {name} is missing @inlinable")
        elif not expect_inlinable and has_inlinable:
            violations.append(f"{label}:{i + 1}: cold-tier NewCodable method {name} must not be @inlinable")

    return violations, counts


def audit_registry_inlinable(
    text: str,
    *,
    expect_inlinable: bool,
    expect_concrete: bool = True,
    label: str = "ATProtocolUnknownRegistry.swift",
) -> list[str]:
    """Verify `ATProtocolUnknownRegistry.swift` matches its expected `inlinable_registry` policy."""
    cleaned = strip_swift_comments_and_strings(text, strip_strings=True)
    lines = cleaned.splitlines()
    violations: list[str] = []

    has_cbor = "decodeCoreDAGCBOR" in cleaned
    expected_methods = {
        "matchCoreTypeID": re.compile(r"static\s+func\s+matchCoreTypeID\s*\(\s*_\s+span:\s*UTF8Span"),
        "isPureEligibleCoreType": re.compile(r"static\s+func\s+isPureEligibleCoreType\s*\("),
        "decodeCoreNewCodable": re.compile(r"static\s+func\s+decodeCoreNewCodable<"),
    }
    if has_cbor:
        expected_methods["decodeCoreDAGCBOR"] = re.compile(r"static\s+func\s+decodeCoreDAGCBOR<")
    found: dict[str, bool] = {name: False for name in expected_methods}

    for i, line in enumerate(lines):
        for name, rx in expected_methods.items():
            if rx.search(line):
                # Distinguish `decodeCoreNewCodable(_ id: CoreTypeID, ...)` / `decodeCoreDAGCBOR(_ id: CoreTypeID, ...)` from `_ type: String` overload.
                if name in ("decodeCoreNewCodable", "decodeCoreDAGCBOR"):
                    window = " ".join(l.strip() for l in lines[i : min(i + 4, len(lines))])
                    if "_ id: CoreTypeID" not in window:
                        continue
                found[name] = True
                has_inlinable = _declaration_has_inlinable(lines, i)
                if expect_inlinable and not has_inlinable:
                    violations.append(f"{label}:{i + 1}: registry method {name} missing @inlinable")
                elif not expect_inlinable and has_inlinable:
                    violations.append(f"{label}:{i + 1}: registry method {name} must not be @inlinable")

    for name, was_found in found.items():
        if not was_found:
            violations.append(f"{label}: expected registry method {name} not found")

    inlinable_count = len(_AT_INLINABLE_RE.findall(cleaned))
    usable_count = len(_AT_USABLE_FROM_INLINE_RE.findall(cleaned))
    expected_inlinable_count = (4 if has_cbor else 3) if expect_inlinable else 0
    if inlinable_count != expected_inlinable_count:
        violations.append(
            f"{label}: expected {expected_inlinable_count} @inlinable attributes, found {inlinable_count}"
        )
    if has_cbor:
        expected_usable_count = 8 if expect_concrete else 7
    else:
        expected_usable_count = 6 if expect_concrete else 5
    if usable_count != expected_usable_count:
        violations.append(
            f"{label}: expected {expected_usable_count} @usableFromInline attributes, found {usable_count}"
        )

    return violations


def _rich_lexicon(lexicon_id: str) -> dict:
    """Lexicon exercising object, record, union, union-array, closed enum, and knownValues."""
    return {
        "lexicon": 1,
        "id": lexicon_id,
        "defs": {
            "main": {
                "type": "record",
                "key": "tid",
                "record": {
                    "type": "object",
                    "required": ["text"],
                    "properties": {
                        "text": {"type": "string"},
                        "optionalTag": {"type": "string"},
                        "kind": {"type": "ref", "ref": "#status"},
                        "closedKind": {"type": "ref", "ref": "#closedStatus"},
                        "embed": {
                            "type": "union",
                            "refs": ["#childA", "#childB"],
                        },
                        "items": {"type": "ref", "ref": "#mixedItems"},
                    },
                },
            },
            "childA": {
                "type": "object",
                "required": ["label"],
                "properties": {
                    "label": {"type": "string"},
                    "note": {"type": "string"},
                },
            },
            "childB": {
                "type": "object",
                "required": ["count"],
                "properties": {
                    "count": {"type": "integer"},
                },
            },
            "status": {
                "type": "string",
                "knownValues": ["active", "archived"],
            },
            "closedStatus": {
                "type": "string",
                "enum": ["open", "closed"],
            },
            "mixedItems": {
                "type": "array",
                "items": {
                    "type": "union",
                    "refs": ["#childA", "#childB"],
                },
            },
        },
    }


def _binary_output_lexicon(lexicon_id: str) -> dict:
    return {
        "lexicon": 1,
        "id": lexicon_id,
        "defs": {
            "main": {
                "type": "query",
                "output": {
                    "encoding": "*/*",
                },
            }
        },
    }


def _subscription_lexicon(lexicon_id: str) -> dict:
    return {
        "lexicon": 1,
        "id": lexicon_id,
        "defs": {
            "main": {
                "type": "subscription",
                "message": {
                    "schema": {
                        "type": "union",
                        "refs": ["#evt"],
                    }
                },
            },
            "evt": {
                "type": "object",
                "required": ["seq"],
                "properties": {
                    "seq": {"type": "integer"},
                },
            },
        },
    }


class InlinablePolicyTests(unittest.TestCase):
    def test_all_none_and_booleans(self):
        for spec in ("all", True):
            policy = normalize_inlinable_new_codable(spec)
            self.assertEqual(policy.mode, "all")
            self.assertTrue(policy.matches("app.bsky.feed.post"))
            self.assertTrue(policy.matches("tools.ozone.moderation.defs"))
            self.assertTrue(policy.matches("com.example.anything"))

        for spec in ("none", False, []):
            policy = normalize_inlinable_new_codable(spec)
            self.assertEqual(policy.mode, "none")
            self.assertFalse(policy.matches("app.bsky.feed.post"))
            self.assertFalse(policy.matches("app.bsky.actor.defs"))
            self.assertFalse(policy.matches("tools.ozone.moderation.defs"))

    def test_tiered_defaults(self):
        policy = normalize_inlinable_new_codable("tiered")
        self.assertEqual(policy.mode, "tiered")

        for hot in (
            "app.bsky.feed.post",
            "app.bsky.feed.getTimeline",
            "app.bsky.actor.defs",
            "app.bsky.notification.listNotifications",
            "app.bsky.graph.defs",
            "app.bsky.embed.record",
            "app.bsky.richtext.facet",
            "app.bsky.labeler.getServices",
            "com.atproto.repo.strongRef",
            "com.atproto.label.defs",
        ):
            self.assertTrue(policy.matches(hot), f"expected hot: {hot}")

        for cold in (
            "app.bsky.unspecced.getPopularFeedGenerators",
            "app.bsky.draft.defs",
            "app.bsky.video.uploadVideo",
            "app.bsky.bookmark.getBookmarks",
            "chat.bsky.convo.defs",
            "chat.bsky.group.defs",
            "com.atproto.admin.defs",
            "com.atproto.sync.subscribeRepos",
            "com.atproto.temp.checkSignupQueue",
            "com.atproto.server.getSession",
            "com.atproto.space.defs",
            "network.bsky.jetstream.subscribeEvents",
            "site.standard.document",
            "tools.ozone.moderation.defs",
            "com.example.widget.defs",
        ):
            self.assertFalse(policy.matches(cold), f"expected cold: {cold}")

    def test_prefix_segment_boundary_exact_nsid_and_globs(self):
        policy = normalize_inlinable_new_codable([
            "app.bsky.feed",
            "app.bsky.actor.profile",
            "com.example.*.defs",
            "tools.ozone.team.*",
        ])
        self.assertTrue(policy.matches("app.bsky.feed.post"))
        self.assertTrue(policy.matches("app.bsky.feed"))
        self.assertFalse(policy.matches("app.bsky.feedback.submit"))

        self.assertTrue(policy.matches("app.bsky.actor.profile"))
        self.assertFalse(policy.matches("app.bsky.actor.defs"))

        self.assertTrue(policy.matches("com.example.alpha.defs"))
        self.assertFalse(policy.matches("com.example.alpha.record"))

        self.assertTrue(policy.matches("tools.ozone.team.defs"))
        self.assertFalse(policy.matches("tools.ozone.moderation.defs"))

    def test_structured_dict_include_and_exclude_precedence(self):
        policy = normalize_inlinable_new_codable({
            "mode": "tiered",
            "include": ["chat.bsky.convo"],
            "exclude": ["app.bsky.graph", "app.bsky.feed.postgate"],
        })
        self.assertTrue(policy.matches("app.bsky.feed.post"))
        self.assertFalse(policy.matches("app.bsky.feed.postgate"))
        self.assertFalse(policy.matches("app.bsky.graph.defs"))
        self.assertTrue(policy.matches("chat.bsky.convo.defs"))

        all_minus = normalize_inlinable_new_codable({
            "mode": "all",
            "exclude": ["app.bsky.unspecced", "chat.bsky.*"],
        })
        self.assertTrue(all_minus.matches("com.atproto.admin.defs"))
        self.assertFalse(all_minus.matches("app.bsky.unspecced.defs"))
        self.assertFalse(all_minus.matches("chat.bsky.convo.defs"))

    def test_invalid_specs_rejected(self):
        bad_specs = [
            None,
            42,
            "tierd",
            "",
            [""],
            [" app.bsky.feed"],
            ["app.bsky..feed"],
            [".app.bsky.feed"],
            ["app.bsky.feed."],
            ["app bsky"],
            {"mode": "invalid"},
            {"unknown_key": True},
            {"mode": "tiered", "include": "app.bsky.feed"},
            {"mode": "tiered", "exclude": [123]},
        ]
        for spec in bad_specs:
            with self.subTest(spec=spec):
                with self.assertRaises(ValueError):
                    normalize_inlinable_new_codable(spec)

    def test_swift_code_generator_rejects_non_bool(self):
        with self.assertRaises(TypeError):
            SwiftCodeGenerator(_rich_lexicon("com.example.test"), inlinable_new_codable="none")  # type: ignore[arg-type]

    def test_manifests_match_expected_policies(self):
        core = json.loads((GENERATOR_DIR / "manifests" / "petrel-core.json").read_text())
        self.assertEqual(core["swift"]["inlinable_new_codable"], "none")
        self.assertTrue(core["swift"].get("concrete_new_codable_decode", False))
        ozone = json.loads((GENERATOR_DIR / "manifests" / "petrel-ozone.json").read_text())
        self.assertEqual(ozone["swift"]["inlinable_new_codable"], "none")
        fixture = json.loads((REPO_ROOT / "Tests" / "LexiconFixture" / "lexgen.json").read_text())
        self.assertEqual(fixture["swift"]["inlinable_new_codable"], "none")


class InlinableEmissionTests(unittest.TestCase):
    def test_all_templates_respect_inlinable_flag(self):
        for lexicon in (
            _rich_lexicon("app.bsky.feed.sample"),
            _binary_output_lexicon("app.bsky.feed.getBlob"),
            _subscription_lexicon("app.bsky.feed.subscribe"),
        ):
            with self.subTest(lexicon_id=lexicon["id"]):
                on_code = SwiftCodeGenerator(lexicon, inlinable_new_codable=True).convert()
                off_code = SwiftCodeGenerator(lexicon, inlinable_new_codable=False).convert()

                on_violations, on_counts = audit_generated_lexicon_inlinable(
                    on_code,
                    expect_inlinable=True,
                    label=f"{lexicon['id']}[on]",
                )
                self.assertEqual(on_violations, [])
                self.assertGreaterEqual(on_counts["nc_decode_encode"], 2)
                self.assertGreaterEqual(on_counts["fast_hooks"], 2)
                self.assertGreater(on_counts["inlinable"], 0)

                off_violations, off_counts = audit_generated_lexicon_inlinable(
                    off_code,
                    expect_inlinable=False,
                    label=f"{lexicon['id']}[off]",
                )
                self.assertEqual(off_violations, [])
                self.assertEqual(off_counts["nc_decode_encode"], on_counts["nc_decode_encode"])
                self.assertEqual(off_counts["fast_hooks"], on_counts["fast_hooks"])
                self.assertEqual(off_counts["inlinable"], 0)
                self.assertEqual(off_counts["usable_from_inline"], 0)

    def test_cyclic_boxed_storage_respects_inlinable_flag(self):
        lex = {
            "lexicon": 1,
            "id": "com.example.cycle",
            "defs": {
                "main": {
                    "type": "object",
                    "properties": {
                        "next": {"type": "ref", "ref": "com.example.cycle"},
                    },
                }
            },
        }
        cd = CycleDetector()
        cd.add_type("com.example.cycle", "main", lex["defs"]["main"])
        cd.detect_cycles()
        self.assertTrue(
            cd.should_box_property("ComExampleCycle", "next"),
            "expected self-referential struct property to be boxed",
        )

        on_code = SwiftCodeGenerator(lex, cd, inlinable_new_codable=True).convert()
        off_code = SwiftCodeGenerator(lex, cd, inlinable_new_codable=False).convert()
        self.assertIn("@usableFromInline internal let _next: IndirectBox<ComExampleCycle>?", on_code)
        self.assertIn("internal let _next: IndirectBox<ComExampleCycle>?", off_code)
        self.assertNotIn("@usableFromInline", off_code)
        self.assertNotIn("@inlinable", off_code)

    def test_registry_inlinable_toggle(self):
        type_dict = {
            "app.bsky.feed.post": "AppBskyFeedPost",
            "app.bsky.unspecced.defs#foo": "AppBskyUnspeccedDefs.Foo",
        }
        on_reg = generate_ATProtocolUnknownRegistry(type_dict, inlinable_registry=True)
        off_reg = generate_ATProtocolUnknownRegistry(type_dict, inlinable_registry=False)

        self.assertEqual(audit_registry_inlinable(on_reg, expect_inlinable=True), [])
        self.assertEqual(audit_registry_inlinable(off_reg, expect_inlinable=False), [])

    def test_run_manifest_three_modes_end_to_end(self):
        with tempfile.TemporaryDirectory() as tmp:
            root = pathlib.Path(tmp)
            lex_dir = root / "lexicons"
            lex_dir.mkdir()
            (lex_dir / "post.json").write_text(json.dumps(_rich_lexicon("app.bsky.feed.post")))
            (lex_dir / "unspecced.json").write_text(json.dumps(_rich_lexicon("app.bsky.unspecced.item")))

            def run_mode(mode_name: str, spec):
                out_dir = root / f"out-{mode_name}"
                manifest_path = root / f"manifest-{mode_name}.json"
                swift_cfg = {"output": str(out_dir)}
                if spec is not None:
                    swift_cfg["inlinable_new_codable"] = spec
                manifest = {
                    "package": {"kind": "core", "name": "TestPkg"},
                    "lexicons": {"emit": [str(lex_dir)], "reference": [], "exclude_namespaces": []},
                    "swift": swift_cfg,
                }
                manifest_path.write_text(json.dumps(manifest))
                asyncio.run(run_manifest(str(manifest_path), language="swift"))
                post_src = (out_dir / "Lexicons" / "App" / "Bsky" / "AppBskyFeedPost.swift").read_text()
                cold_src = (out_dir / "Lexicons" / "App" / "Bsky" / "AppBskyUnspeccedItem.swift").read_text()
                reg_src = (out_dir / "Core" / "Types" / "ATProtocolUnknownRegistry.swift").read_text()
                return post_src, cold_src, reg_src

            post_all, cold_all, reg_all = run_mode("all", "all")
            self.assertEqual(audit_generated_lexicon_inlinable(post_all, expect_inlinable=True)[0], [])
            self.assertEqual(audit_generated_lexicon_inlinable(cold_all, expect_inlinable=True)[0], [])
            self.assertEqual(audit_registry_inlinable(reg_all, expect_inlinable=True), [])

            post_tiered, cold_tiered, reg_tiered = run_mode("tiered", "tiered")
            self.assertEqual(audit_generated_lexicon_inlinable(post_tiered, expect_inlinable=True)[0], [])
            self.assertEqual(audit_generated_lexicon_inlinable(cold_tiered, expect_inlinable=False)[0], [])
            self.assertEqual(audit_registry_inlinable(reg_tiered, expect_inlinable=True), [])

            # Omitting the key defaults to "tiered".
            post_default, cold_default, reg_default = run_mode("default", None)
            self.assertEqual(post_default, post_tiered)
            self.assertEqual(cold_default, cold_tiered)
            self.assertEqual(reg_default, reg_tiered)

            post_none, cold_none, reg_none = run_mode("none", "none")
            self.assertEqual(audit_generated_lexicon_inlinable(post_none, expect_inlinable=False)[0], [])
            self.assertEqual(audit_generated_lexicon_inlinable(cold_none, expect_inlinable=False)[0], [])
            self.assertEqual(audit_registry_inlinable(reg_none, expect_inlinable=False), [])

            # Explicit null in manifest fails validation rather than silently defaulting.
            bad_manifest = root / "manifest-null.json"
            bad_manifest.write_text(json.dumps({
                "package": {"kind": "core", "name": "TestPkg"},
                "lexicons": {"emit": [str(lex_dir)], "reference": [], "exclude_namespaces": []},
                "swift": {"output": str(root / "out-null"), "inlinable_new_codable": None},
            }))
            with self.assertRaises(ValueError):
                asyncio.run(run_manifest(str(bad_manifest), language="swift"))


class GeneratedTreeInlinableAuditTests(unittest.TestCase):
    def _audit_lexicon_tree(
        self,
        tree: pathlib.Path,
        policy: InlinableNewCodablePolicy,
        *,
        min_total_files: int,
        min_lexicon_files: int,
        expected_support_relpaths: set[str],
        registry_relpath: str | None = None,
        expect_concrete_registry: bool = False,
    ) -> dict[str, int]:
        all_files = collect_swift_tree_files(tree, min_total_files)
        lexicons_root = tree / "Lexicons"
        lexicon_files = collect_swift_tree_files(lexicons_root, min_lexicon_files)

        totals = {
            "total_files": len(all_files),
            "hot_files": 0,
            "hot_files_with_nc": 0,
            "cold_files": 0,
            "hot_nc_decode_encode": 0,
            "cold_nc_decode_encode": 0,
            "fast_hooks": 0,
        }
        violations: list[str] = []

        for path in lexicon_files:
            text = path.read_text()
            m = _LEXICON_ID_RE.search(text)
            self.assertIsNotNone(m, f"missing lexicon header comment: {path}")
            nsid = m.group(1)
            is_hot = policy.matches(nsid)
            file_violations, counts = audit_generated_lexicon_inlinable(
                text,
                expect_inlinable=is_hot,
                label=f"{path.relative_to(REPO_ROOT)} ({nsid})",
            )
            violations.extend(file_violations)
            totals["fast_hooks"] += counts["fast_hooks"]
            if is_hot:
                totals["hot_files"] += 1
                totals["hot_nc_decode_encode"] += counts["nc_decode_encode"]
                if counts["nc_decode_encode"] > 0:
                    totals["hot_files_with_nc"] += 1
            else:
                totals["cold_files"] += 1
                totals["cold_nc_decode_encode"] += counts["nc_decode_encode"]

        support_files = [p for p in all_files if not p.is_relative_to(lexicons_root)]
        support_relpaths = {p.relative_to(tree).as_posix() for p in support_files}
        self.assertEqual(
            support_relpaths,
            expected_support_relpaths,
            f"unexpected non-lexicon generated Swift files in {tree}",
        )

        for path in support_files:
            rel = path.relative_to(tree).as_posix()
            text = path.read_text()
            if registry_relpath is not None and rel == registry_relpath:
                expect_reg_inlinable = any(
                    policy.matches(type_key.split("#", 1)[0]) for type_key in HOT_CORE_UNKNOWN_TYPES
                )
                violations.extend(
                    audit_registry_inlinable(
                        text,
                        expect_inlinable=expect_reg_inlinable,
                        expect_concrete=expect_concrete_registry,
                        label=str(path.relative_to(REPO_ROOT)),
                    )
                )
            else:
                file_violations, _ = audit_generated_lexicon_inlinable(
                    text,
                    expect_inlinable=False,
                    label=str(path.relative_to(REPO_ROOT)),
                )
                violations.extend(file_violations)

        self.assertEqual(violations, [], "\n".join(violations[:20]))
        return totals

    def test_committed_generated_trees_match_manifest_inlinable_tiers(self):
        # 1. Core Petrel tree (`Sources/Petrel/Generated`).
        core_manifest = json.loads((GENERATOR_DIR / "manifests" / "petrel-core.json").read_text())
        core_policy = normalize_inlinable_new_codable(core_manifest["swift"]["inlinable_new_codable"])
        core_totals = self._audit_lexicon_tree(
            REPO_ROOT / "Sources" / "Petrel" / "Generated",
            core_policy,
            min_total_files=350,
            min_lexicon_files=350,
            expected_support_relpaths={
                "Client/ATProtoClient+Generated.swift",
                "Compatibility/Petrel020Compatibility.swift",
                "Core/Types/ATProtocolUnknownRegistry.swift",
            },
            registry_relpath="Core/Types/ATProtocolUnknownRegistry.swift",
            expect_concrete_registry=bool(core_manifest["swift"].get("concrete_new_codable_decode", False)),
        )
        self.assertEqual(core_totals["hot_files"], 0)
        self.assertEqual(core_totals["hot_files_with_nc"], 0)
        self.assertEqual(core_totals["hot_nc_decode_encode"], 0)
        self.assertGreater(core_totals["cold_files"], 350)
        self.assertGreater(core_totals["cold_nc_decode_encode"], 1200)
        self.assertGreater(core_totals["fast_hooks"], 1200)

        # 2. Bundled Lexicon documents tree (`Sources/PetrelLexicon/Generated`).
        lexicon_doc_files = collect_swift_tree_files(
            REPO_ROOT / "Sources" / "PetrelLexicon" / "Generated",
            min_files=1,
        )
        self.assertEqual([p.name for p in lexicon_doc_files], ["BundledLexiconDocuments.swift"])
        for path in lexicon_doc_files:
            violations, counts = audit_generated_lexicon_inlinable(
                path.read_text(),
                expect_inlinable=False,
                label=str(path.relative_to(REPO_ROOT)),
            )
            self.assertEqual(violations, [])
            self.assertEqual(counts["inlinable"], 0)
            self.assertEqual(counts["usable_from_inline"], 0)

        # 3. Ozone overlay tree (`Sources/PetrelOzone/Generated`).
        ozone_manifest = json.loads((GENERATOR_DIR / "manifests" / "petrel-ozone.json").read_text())
        ozone_policy = normalize_inlinable_new_codable(ozone_manifest["swift"]["inlinable_new_codable"])
        ozone_totals = self._audit_lexicon_tree(
            REPO_ROOT / "Sources" / "PetrelOzone" / "Generated",
            ozone_policy,
            min_total_files=90,
            min_lexicon_files=90,
            expected_support_relpaths={
                "Client/ATProtoClient+PetrelOzone.swift",
                "Client/PetrelOzoneLexicons.swift",
            },
        )
        self.assertEqual(ozone_totals["hot_files"], 0)
        self.assertGreater(ozone_totals["cold_files"], 90)
        self.assertGreater(ozone_totals["cold_nc_decode_encode"], 250)
        self.assertGreater(ozone_totals["fast_hooks"], 250)

        # 4. Third-party fixture tree (`Tests/LexiconFixture/Generated`).
        fixture_manifest = json.loads((REPO_ROOT / "Tests" / "LexiconFixture" / "lexgen.json").read_text())
        fixture_policy = normalize_inlinable_new_codable(fixture_manifest["swift"]["inlinable_new_codable"])
        fixture_totals = self._audit_lexicon_tree(
            REPO_ROOT / "Tests" / "LexiconFixture" / "Generated",
            fixture_policy,
            min_total_files=15,
            min_lexicon_files=15,
            expected_support_relpaths={
                "Client/ATProtoClient+LexiconFixture.swift",
                "Client/LexiconFixtureLexicons.swift",
            },
        )
        self.assertEqual(fixture_totals["hot_files"], 0)
        self.assertGreater(fixture_totals["cold_files"], 15)
        self.assertGreater(fixture_totals["cold_nc_decode_encode"], 40)
        self.assertGreater(fixture_totals["fast_hooks"], 40)

    def test_inlinable_audit_catches_misplaced_and_missing_annotations(self):
        hot_base = SwiftCodeGenerator(_rich_lexicon("app.bsky.feed.sample"), inlinable_new_codable=True).convert()
        cold_base = SwiftCodeGenerator(_rich_lexicon("app.bsky.unspecced.sample"), inlinable_new_codable=False).convert()

        # Baseline generated outputs must pass cleanly.
        self.assertEqual(audit_generated_lexicon_inlinable(hot_base, expect_inlinable=True)[0], [])
        self.assertEqual(audit_generated_lexicon_inlinable(cold_base, expect_inlinable=False)[0], [])

        # 1. Missing `@inlinable` on a hot-tier `_decodeNewCodable` must be caught.
        missing_decode = re.sub(
            r"@inlinable\n(\s*public static func _decodeNewCodable)",
            r"\1",
            hot_base,
            count=1,
        )
        self.assertNotEqual(missing_decode, hot_base)
        violations, _ = audit_generated_lexicon_inlinable(missing_decode, expect_inlinable=True)
        self.assertTrue(
            any("_decodeNewCodable" in v and "missing @inlinable" in v for v in violations),
            violations,
        )

        # 2. Missing `@inlinable` on a hot-tier `_encodeNewCodable` must be caught.
        missing_encode = re.sub(
            r"@inlinable\n(\s*public func _encodeNewCodable)",
            r"\1",
            hot_base,
            count=1,
        )
        self.assertNotEqual(missing_encode, hot_base)
        violations, _ = audit_generated_lexicon_inlinable(missing_encode, expect_inlinable=True)
        self.assertTrue(
            any("_encodeNewCodable" in v and "missing @inlinable" in v for v in violations),
            violations,
        )

        # 3. Missing `@inlinable` on a hot-tier union/enum `decode(from:` or `encode(to:` must be caught.
        missing_union_decode = re.sub(
            r"@inlinable\n(\s*public static func decode\(from decoder: inout some JSONDecoderProtocol)",
            r"\1",
            hot_base,
            count=1,
        )
        self.assertNotEqual(missing_union_decode, hot_base)
        violations, _ = audit_generated_lexicon_inlinable(missing_union_decode, expect_inlinable=True)
        self.assertTrue(
            any("method decode is missing @inlinable" in v for v in violations),
            violations,
        )

        missing_union_encode = re.sub(
            r"@inlinable\n(\s*public func encode\(to encoder: inout JSONDirectEncoder)",
            r"\1",
            hot_base,
            count=1,
        )
        self.assertNotEqual(missing_union_encode, hot_base)
        violations, _ = audit_generated_lexicon_inlinable(missing_union_encode, expect_inlinable=True)
        self.assertTrue(
            any("method encode is missing @inlinable" in v for v in violations),
            violations,
        )

        # 4. A comment mentioning `@inlinable` cannot satisfy a missing hot-tier annotation.
        comment_only_hot = re.sub(
            r"@inlinable\n(\s*public static func _decodeNewCodable)",
            r"// @inlinable\n\1",
            hot_base,
            count=1,
        )
        violations, _ = audit_generated_lexicon_inlinable(comment_only_hot, expect_inlinable=True)
        self.assertTrue(
            any("_decodeNewCodable" in v and "missing @inlinable" in v for v in violations),
            violations,
        )

        # 5. Cold-tier file with a stray `@inlinable` or `@usableFromInline` must be caught.
        stray_cold_inlinable = cold_base.replace(
            "public static func _decodeNewCodable",
            "@inlinable\npublic static func _decodeNewCodable",
            1,
        )
        violations, _ = audit_generated_lexicon_inlinable(stray_cold_inlinable, expect_inlinable=False)
        self.assertTrue(any("@inlinable" in v for v in violations), violations)

        stray_cold_usable = cold_base.replace(
            "internal enum _NewCodableFields",
            "@usableFromInline\ninternal enum _NewCodableFields",
            1,
        )
        violations, _ = audit_generated_lexicon_inlinable(stray_cold_usable, expect_inlinable=False)
        self.assertTrue(any("@usableFromInline" in v for v in violations), violations)

        # Comments mentioning `@inlinable` in a cold file do not trigger false positives.
        commented_cold = "// Intentionally no @inlinable or @usableFromInline here.\n" + cold_base
        self.assertEqual(audit_generated_lexicon_inlinable(commented_cold, expect_inlinable=False)[0], [])

        # 6. Misplaced `@inlinable` on `_petrelFastDecodeJSON` / `_petrelFastEncodeJSON`
        # must be caught whether adjacent, inline, or separated by another attribute.
        fast_hook_mutants = [
            (
                "_petrelFastDecodeJSON",
                hot_base.replace(
                    "public static func _petrelFastDecodeJSON",
                    "@inlinable\n    public static func _petrelFastDecodeJSON",
                    1,
                ),
            ),
            (
                "_petrelFastDecodeJSON",
                hot_base.replace(
                    "public static func _petrelFastDecodeJSON",
                    "@inlinable\n    @available(macOS 26, *)\n    public static func _petrelFastDecodeJSON",
                    1,
                ),
            ),
            (
                "_petrelFastDecodeJSON",
                hot_base.replace(
                    "public static func _petrelFastDecodeJSON",
                    "@inlinable public static func _petrelFastDecodeJSON",
                    1,
                ),
            ),
            (
                "_petrelFastEncodeJSON",
                hot_base.replace(
                    "public func _petrelFastEncodeJSON",
                    "@inlinable\n    @available(macOS 26, *)\n    public func _petrelFastEncodeJSON",
                    1,
                ),
            ),
            (
                "_petrelFastEncodeJSON",
                cold_base.replace(
                    "public func _petrelFastEncodeJSON",
                    "@inlinable public func _petrelFastEncodeJSON",
                    1,
                ),
            ),
        ]
        for hook_name, mutated in fast_hook_mutants:
            with self.subTest(hook=hook_name):
                expect_flag = mutated is not fast_hook_mutants[-1][1]
                violations, _ = audit_generated_lexicon_inlinable(mutated, expect_inlinable=expect_flag)
                self.assertTrue(
                    any(hook_name in v and "must never be @inlinable" in v for v in violations),
                    violations,
                )

        # 7. Registry audit catches a missing `@inlinable` when hot and a stray `@inlinable` when cold.
        type_dict = {"app.bsky.feed.post": "AppBskyFeedPost"}
        on_reg = generate_ATProtocolUnknownRegistry(type_dict, inlinable_registry=True)
        broken_reg = on_reg.replace("@inlinable", "@usableFromInline", 1)
        reg_violations = audit_registry_inlinable(broken_reg, expect_inlinable=True)
        self.assertTrue(any("missing @inlinable" in v for v in reg_violations), reg_violations)

        off_reg = generate_ATProtocolUnknownRegistry(type_dict, inlinable_registry=False)
        leaky_reg = off_reg.replace(
            "@usableFromInline\n    static func matchCoreTypeID(_ span: UTF8Span)",
            "@inlinable\n    static func matchCoreTypeID(_ span: UTF8Span)",
            1,
        )
        reg_violations = audit_registry_inlinable(leaky_reg, expect_inlinable=False)
        self.assertTrue(any("must not be @inlinable" in v for v in reg_violations), reg_violations)


if __name__ == "__main__":
    unittest.main()

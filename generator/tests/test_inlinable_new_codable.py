"""Unit and manifest tests for per-namespace `@inlinable` NewCodable generation."""

import asyncio
import json
import pathlib
import re
import sys
import tempfile
import unittest


GENERATOR_DIR = pathlib.Path(__file__).resolve().parents[1]
REPO_ROOT = GENERATOR_DIR.parent
sys.path.insert(0, str(GENERATOR_DIR))

from cycle_detector import CycleDetector  # noqa: E402
from main import (  # noqa: E402
    DEFAULT_INLINABLE_NEW_CODABLE_NAMESPACES,
    InlinableNewCodablePolicy,
    generate_ATProtocolUnknownRegistry,
    normalize_inlinable_new_codable,
    run_manifest,
)
from swift_code_generator import SwiftCodeGenerator  # noqa: E402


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
        self.assertEqual(
            tuple(core["swift"]["inlinable_new_codable"]),
            DEFAULT_INLINABLE_NEW_CODABLE_NAMESPACES,
        )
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

                self.assertIn("@inlinable", on_code)
                self.assertNotIn("@inlinable", off_code)
                self.assertNotIn("@usableFromInline", off_code)

                # Concrete _petrelFast* hooks are never @inlinable even when the lexicon is hot.
                for code in (on_code, off_code):
                    self.assertNotRegex(
                        code,
                        r"@inlinable\s+public static func _petrelFastDecodeJSON",
                    )
                    self.assertNotRegex(
                        code,
                        r"@inlinable\s+public func _petrelFastEncodeJSON",
                    )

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

        self.assertEqual(on_reg.count("@inlinable"), 3)
        self.assertEqual(on_reg.count("@usableFromInline"), 5)
        self.assertEqual(off_reg.count("@inlinable"), 0)
        # 5 anchors remain for hand-written @inlinable callers in ATProtocolUnknown+NewCodable.swift.
        self.assertEqual(off_reg.count("@usableFromInline"), 5)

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
            self.assertIn("@inlinable", post_all)
            self.assertIn("@inlinable", cold_all)
            self.assertEqual(reg_all.count("@inlinable"), 3)

            post_tiered, cold_tiered, reg_tiered = run_mode("tiered", "tiered")
            self.assertIn("@inlinable", post_tiered)
            self.assertNotIn("@inlinable", cold_tiered)
            self.assertNotIn("@usableFromInline", cold_tiered)
            self.assertEqual(reg_tiered.count("@inlinable"), 3)

            # Omitting the key defaults to "tiered".
            post_default, cold_default, reg_default = run_mode("default", None)
            self.assertEqual(post_default, post_tiered)
            self.assertEqual(cold_default, cold_tiered)
            self.assertEqual(reg_default, reg_tiered)

            post_none, cold_none, reg_none = run_mode("none", "none")
            self.assertNotIn("@inlinable", post_none)
            self.assertNotIn("@usableFromInline", post_none)
            self.assertNotIn("@inlinable", cold_none)
            self.assertNotIn("@usableFromInline", cold_none)
            self.assertEqual(reg_none.count("@inlinable"), 0)
            self.assertEqual(reg_none.count("@usableFromInline"), 5)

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
    def test_committed_generated_trees_match_manifest_inlinable_tiers(self):
        core_manifest = json.loads((GENERATOR_DIR / "manifests" / "petrel-core.json").read_text())
        core_policy = normalize_inlinable_new_codable(core_manifest["swift"]["inlinable_new_codable"])

        hot_files = 0
        cold_files = 0
        for path in sorted((REPO_ROOT / "Sources" / "Petrel" / "Generated" / "Lexicons").rglob("*.swift")):
            text = path.read_text()
            m = re.search(r"// lexicon: \d+, id: (\S+)", text)
            self.assertIsNotNone(m, str(path))
            nsid = m.group(1)
            self.assertNotRegex(text, r"@inlinable\s+public static func _petrelFastDecodeJSON", str(path))
            self.assertNotRegex(text, r"@inlinable\s+public func _petrelFastEncodeJSON", str(path))
            if core_policy.matches(nsid):
                hot_files += 1
            else:
                cold_files += 1
                self.assertNotIn("@inlinable", text, f"cold lexicon {nsid} should not emit @inlinable")
                self.assertNotIn("@usableFromInline", text, f"cold lexicon {nsid} should not emit @usableFromInline")

        self.assertGreater(hot_files, 100)
        self.assertGreater(cold_files, 250)

        for overlay_tree in (
            REPO_ROOT / "Sources" / "PetrelOzone" / "Generated",
            REPO_ROOT / "Tests" / "LexiconFixture" / "Generated",
        ):
            for path in sorted(overlay_tree.rglob("*.swift")):
                text = path.read_text()
                self.assertNotIn("@inlinable", text, str(path))
                self.assertNotIn("@usableFromInline", text, str(path))


if __name__ == "__main__":
    unittest.main()

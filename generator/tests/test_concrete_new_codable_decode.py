"""Unit and manifest tests for `swift.concrete_new_codable_decode` code generation."""

import asyncio
import json
import pathlib
import re
import subprocess
import sys
import tempfile
import unittest


GENERATOR_DIR = pathlib.Path(__file__).resolve().parents[1]
REPO_ROOT = GENERATOR_DIR.parent
sys.path.insert(0, str(GENERATOR_DIR))
sys.path.insert(0, str(GENERATOR_DIR / "tests"))

from main import (  # noqa: E402
    generate_ATProtocolUnknownRegistry,
    normalize_concrete_new_codable_decode,
    run_manifest,
)
from swift_code_generator import SwiftCodeGenerator  # noqa: E402
from swift_test_stubs import CONTAINER_STUB  # noqa: E402


def _rich_lexicon(lexicon_id: str) -> dict:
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
                        "kind": {"type": "ref", "ref": "#status"},
                        "closedKind": {"type": "ref", "ref": "#closedStatus"},
                        "embed": {"type": "union", "refs": ["#childA", "#childB"]},
                        "items": {"type": "ref", "ref": "#mixedItems"},
                    },
                },
            },
            "childA": {
                "type": "object",
                "required": ["label"],
                "properties": {"label": {"type": "string"}},
            },
            "childB": {
                "type": "object",
                "required": ["count"],
                "properties": {"count": {"type": "integer"}},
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
                "items": {"type": "union", "refs": ["#childA", "#childB"]},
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
                "output": {"encoding": "*/*"},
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
                "message": {"schema": {"type": "union", "refs": ["#evt"]}},
            },
            "evt": {
                "type": "object",
                "required": ["seq"],
                "properties": {"seq": {"type": "integer"}},
            },
        },
    }


class ConcreteNewCodableDecodeTests(unittest.TestCase):
    def test_normalization_accepts_only_bool(self):
        self.assertIs(normalize_concrete_new_codable_decode(False), False)
        self.assertIs(normalize_concrete_new_codable_decode(True), True)
        for bad in (None, "true", "false", 1, 0, [], {}):
            with self.subTest(bad=bad):
                with self.assertRaises(ValueError):
                    normalize_concrete_new_codable_decode(bad)

    def test_generator_rejects_non_bool_flag(self):
        lex = _rich_lexicon("com.example.concrete.bad")
        with self.assertRaises(TypeError):
            SwiftCodeGenerator(lex, concrete_new_codable_decode="true")  # type: ignore[arg-type]

    def test_default_on_emits_concrete_only_decoders(self):
        for lex in (
            _rich_lexicon("com.example.concrete.rich"),
            _binary_output_lexicon("com.example.concrete.bin"),
            _subscription_lexicon("com.example.concrete.sub"),
        ):
            default_code = SwiftCodeGenerator(lex, inlinable_new_codable=False).convert()
            on_code = SwiftCodeGenerator(
                lex, inlinable_new_codable=False, concrete_new_codable_decode=True
            ).convert()
            self.assertEqual(default_code, on_code)
            self.assertIn("inout JSONParserDecoder", default_code)
            self.assertNotIn("_decodeNewCodable<D", default_code)
            self.assertNotIn("_decodeDAGCBOR<D", default_code)

    def test_flag_on_emits_concrete_entries_across_all_shapes_without_inlinable(self):
        rich = _rich_lexicon("com.example.concrete.rich")
        code = SwiftCodeGenerator(
            rich, inlinable_new_codable=False, concrete_new_codable_decode=True
        ).convert()
        self.assertNotIn("@inlinable", code)
        self.assertNotIn("@usableFromInline", code)
        # Objects (record main + childA + childB) emit concrete _decodeNewCodable
        self.assertEqual(
            code.count("public static func _decodeNewCodable(\n            from decoder: inout JSONParserDecoder,"),
            3,
        )
        self.assertNotIn("_decodeNewCodable<D", code)
        self.assertNotIn("_decodeDAGCBOR<D", code)
        # Closed enum + knownValues + union enum + union array wrapper + union array enum = 5
        self.assertEqual(
            code.count("public static func decode(from decoder: inout JSONParserDecoder)"),
            5,
        )
        self.assertIn("d.decode(ATProtocolUnknown.self)", code)
        self.assertIn("_LexiconUnionNewCoding.decodeFromGeneric(Self.self, from: &decoder)", code)

        bin_code = SwiftCodeGenerator(
            _binary_output_lexicon("com.example.concrete.bin"),
            inlinable_new_codable=False,
            concrete_new_codable_decode=True,
        ).convert()
        self.assertIn(
            "public static func decode(from decoder: inout JSONParserDecoder) throws(CodingError.Decoding) -> Output",
            bin_code,
        )

        sub_code = SwiftCodeGenerator(
            _subscription_lexicon("com.example.concrete.sub"),
            inlinable_new_codable=False,
            concrete_new_codable_decode=True,
        ).convert()
        self.assertIn(
            "public static func decode(from decoder: inout JSONParserDecoder) throws(CodingError.Decoding) -> Message",
            sub_code,
        )
        self.assertIn("d.decode(Evt.self)", sub_code)

    def test_registry_concrete_overload(self):
        type_dict = {
            "app.bsky.feed.post": "AppBskyFeedPost",
            "com.example.other": "ComExampleOther",
        }
        reg_off = generate_ATProtocolUnknownRegistry(
            type_dict, inlinable_registry=False, concrete_registry=False
        )
        self.assertNotIn("inout JSONParserDecoder", reg_off)

        reg_on = generate_ATProtocolUnknownRegistry(
            type_dict, inlinable_registry=False, concrete_registry=True
        )
        self.assertIn("from decoder: inout JSONParserDecoder", reg_on)
        self.assertNotIn("@inlinable", reg_on)

    def test_manifest_end_to_end_flag_on_and_off_and_invalid(self):
        with tempfile.TemporaryDirectory() as tmp:
            root = pathlib.Path(tmp)
            lex_dir = root / "lexicons"
            lex_dir.mkdir()
            (lex_dir / "rich.json").write_text(json.dumps(_rich_lexicon("com.example.concrete.rich")))

            # Flag ON + inlinable none
            out_on = root / "out_on"
            manifest_on = root / "manifest_on.json"
            manifest_on.write_text(json.dumps({
                "package": {"name": "TestPkg", "kind": "core"},
                "lexicons": {"emit": [str(lex_dir)], "reference": [], "exclude_namespaces": []},
                "swift": {
                    "output": str(out_on),
                    "inlinable_new_codable": "none",
                    "concrete_new_codable_decode": True,
                },
            }))
            asyncio.run(run_manifest(str(manifest_on), language="swift"))
            generated_rich = (out_on / "Lexicons/Com/Example/ComExampleConcreteRich.swift").read_text()
            generated_reg = (out_on / "Core/Types/ATProtocolUnknownRegistry.swift").read_text()
            self.assertIn("inout JSONParserDecoder", generated_rich)
            self.assertIn("inout JSONParserDecoder", generated_reg)
            self.assertNotIn("@inlinable", generated_rich)
            self.assertNotIn("@inlinable", generated_reg)

            # Flag omitted (default ON)
            out_default = root / "out_default"
            manifest_default = root / "manifest_default.json"
            manifest_default.write_text(json.dumps({
                "package": {"name": "TestPkg", "kind": "core"},
                "lexicons": {"emit": [str(lex_dir)], "reference": [], "exclude_namespaces": []},
                "swift": {
                    "output": str(out_default),
                    "inlinable_new_codable": "none",
                },
            }))
            asyncio.run(run_manifest(str(manifest_default), language="swift"))
            generated_default = (out_default / "Lexicons/Com/Example/ComExampleConcreteRich.swift").read_text()
            self.assertIn("inout JSONParserDecoder", generated_default)
            self.assertNotIn("_decodeNewCodable<D", generated_default)

            # Invalid explicit null rejected
            manifest_bad = root / "manifest_bad.json"
            manifest_bad.write_text(json.dumps({
                "package": {"name": "TestPkg", "kind": "core"},
                "lexicons": {"emit": [str(lex_dir)], "reference": [], "exclude_namespaces": []},
                "swift": {
                    "output": str(root / "out_bad"),
                    "concrete_new_codable_decode": None,
                },
            }))
            with self.assertRaises(ValueError):
                asyncio.run(run_manifest(str(manifest_bad), language="swift"))

    def test_generated_concrete_code_typechecks_with_swiftc(self):
        with tempfile.TemporaryDirectory() as tmp:
            root = pathlib.Path(tmp)
            prelude = f"""
import Foundation

public protocol ATProtocolCodable: Codable {{}}
public protocol ATProtocolValue: Codable, Equatable, Hashable {{
    func isEqual(to other: any ATProtocolValue) -> Bool
    func toCBORValue() throws -> Any
}}
public protocol XRPCSubscriptionMessage {{}}
public struct LexiconRecordKeyType: Sendable {{
    public init(lexiconValue: String) {{}}
}}
public struct OrderedCBORMap {{
    public init() {{}}
    public func adding(key: String, value: Any) -> Self {{ self }}
}}
public enum LogManager {{
    public static func logError(_ message: String) {{}}
    public static func logWarning(_ message: String) {{}}
    public static func logDebug(_ message: String) {{}}
}}
{CONTAINER_STUB}
extension Array {{
    public func toCBORValue() throws -> Any {{ self }}
}}
extension Int {{
    public func toCBORValue() throws -> Any {{ self }}
}}
extension String {{
    public func toCBORValue() throws -> Any {{ self }}
}}
"""
            stubs = root / "Stubs.swift"
            stubs.write_text(prelude)
            gen_files = []
            for idx, lex in enumerate((
                _rich_lexicon("com.example.concrete.rich"),
                _binary_output_lexicon("com.example.concrete.bin"),
                _subscription_lexicon("com.example.concrete.sub"),
            )):
                src = SwiftCodeGenerator(
                    lex, inlinable_new_codable=False, concrete_new_codable_decode=True
                ).convert()
                src = re.sub(
                    r"extension ATProtoClient\.[^\n]+\{.*?\n\}\n",
                    "",
                    src,
                    flags=re.DOTALL,
                )
                src = (
                    src.replace("import NewCodable\n", "")
                    .replace("import SIMDSerialization\n", "")
                    .replace("import PetrelCore\n", "")
                )
                f = root / f"Gen{idx}.swift"
                f.write_text(src)
                gen_files.append(str(f))
            proc = subprocess.run(
                ["xcrun", "--toolchain", "XcodeDefault", "swiftc", "-typecheck", "-parse-as-library", str(stubs)] + gen_files,
                capture_output=True,
                text=True,
            )
            self.assertEqual(proc.returncode, 0, msg=f"swiftc -typecheck failed:\n{proc.stderr}")


if __name__ == "__main__":
    unittest.main()

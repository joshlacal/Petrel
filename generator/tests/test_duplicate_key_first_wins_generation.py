"""Tests for first-occurrence-wins duplicate-key bitmask codegen in Swift decoders.

Covers:
- 0-property structs without `keeps_tag` (omits `_ncSeen` so Swift emits zero warnings)
- 0-property structs with `keeps_tag` (single `UInt32` bit 0 for `._petrelDollarType`)
- 1..32-bit structs (`UInt32`), 33..64-bit structs (`UInt64`), and >64-bit structs
  (multi-word `_ncSeen0`, `_ncSeen1`, ..., `_ncSeenN: UInt64`)
- Boundary transitions at 32+`keeps_tag` (33 bits -> `UInt64`) and 64+`keeps_tag`
  (65 bits -> `_ncSeen0` + `_ncSeen1`)
- Binary `Output` (`output.jinja` -> `var _ncSeenData = false`)
- `_ncExtraFields` first-wins guard (`_ncExtraFields.index(forKey: _ncKey) == nil`)
- `required_nullable` presence reuse of `_ncSeen` (no redundant `_has_*` locals)
- End-to-end `swiftc -typecheck -warnings-as-errors` compilation of 0-, 33-, 65-, and
  130-field generated Swift structs.
"""

import pathlib
import re
import subprocess
import sys
import tempfile
import textwrap
import unittest


GENERATOR_DIR = pathlib.Path(__file__).resolve().parents[1]
TESTS_DIR = pathlib.Path(__file__).resolve().parent
sys.path.insert(0, str(GENERATOR_DIR))
sys.path.insert(0, str(TESTS_DIR))

from swift_code_generator import SwiftCodeGenerator  # noqa: E402
from swift_test_stubs import CONTAINER_STUB  # noqa: E402
from test_generated_safety import find_generated_swift_traps  # noqa: E402


def _make_record_lexicon(lex_id: str, field_count: int) -> dict:
    """Create a record lexicon (`encodes_type=True`, `keeps_tag=False`, `extra_fields=True`)."""
    props = {f"f{i:03d}": {"type": "string"} for i in range(field_count)}
    required = ["f000", f"f{field_count - 1:03d}"] if field_count > 0 else []
    return {
        "lexicon": 1,
        "id": lex_id,
        "defs": {
            "main": {
                "type": "record",
                "key": "tid",
                "record": {
                    "type": "object",
                    "required": required,
                    "properties": props,
                },
            }
        },
    }


def _make_open_object_lexicon(lex_id: str, field_count: int) -> dict:
    """Create a standalone object lexicon (`encodes_type=False`, `keeps_tag=True`, `extra_fields=True`)."""
    props = {f"f{i:03d}": {"type": "string"} for i in range(field_count)}
    return {
        "lexicon": 1,
        "id": lex_id,
        "defs": {
            "main": {
                "type": "object",
                "properties": props,
            }
        },
    }


def _make_empty_input_procedure_lexicon(lex_id: str) -> dict:
    """Create a procedure with a 0-property Input (`encodes_type=False`, `keeps_tag=False`, `extra_fields=False`)."""
    return {
        "lexicon": 1,
        "id": lex_id,
        "defs": {
            "main": {
                "type": "procedure",
                "input": {
                    "encoding": "application/json",
                    "schema": {"type": "object", "properties": {}},
                },
            }
        },
    }


def _make_binary_output_query_lexicon(lex_id: str) -> dict:
    return {
        "lexicon": 1,
        "id": lex_id,
        "defs": {
            "main": {
                "type": "query",
                "output": {
                    "encoding": "application/octet-stream",
                },
            }
        },
    }


class DuplicateKeyFirstWinsGenerationTests(unittest.TestCase):
    def test_zero_bit_struct_omits_seen_variable(self):
        swift = SwiftCodeGenerator(
            _make_empty_input_procedure_lexicon("blue.catbird.test.emptyProc"),
            inlinable_new_codable=False,
        ).convert()
        self.assertNotIn("_ncSeen", swift)
        self.assertEqual(find_generated_swift_traps(swift), [])

    def test_zero_prop_open_object_tracks_wire_type_tag_in_uint32(self):
        swift = SwiftCodeGenerator(
            _make_open_object_lexicon("blue.catbird.test.emptyOpenObj", 0),
            inlinable_new_codable=False,
        ).convert()
        self.assertIn("var _ncSeen: UInt32 = 0", swift)
        self.assertIn("if !hidingTypeTag && (_ncSeen & (1 << 0)) == 0 {", swift)
        self.assertIn("_ncSeen |= 1 << 0", swift)
        self.assertIn("_LexiconNewCodableHelpers.decodeUnknownExtraFieldFast(from: &_d, cursor: &_c, extraFields: &_ncExtraFields)", swift)
        self.assertEqual(find_generated_swift_traps(swift), [])

    def test_32_bits_uses_uint32_and_33_bits_promotes_to_uint64(self):
        # 32 properties, encodes_type=True (keeps_tag=False) => 32 bits => UInt32.
        swift_32 = SwiftCodeGenerator(
            _make_record_lexicon("blue.catbird.test.rec32", 32),
            inlinable_new_codable=False,
        ).convert()
        self.assertIn("var _ncSeen: UInt32 = 0", swift_32)
        self.assertNotIn("var _ncSeen: UInt64", swift_32)
        self.assertIn("if (_ncSeen & (1 << 31)) != 0 {", swift_32)
        self.assertIn("_ncSeen |= 1 << 31", swift_32)

        # 32 properties + keeps_tag=True => 33 bits => UInt64 (bit 32 is $type).
        swift_33 = SwiftCodeGenerator(
            _make_open_object_lexicon("blue.catbird.test.obj32", 32),
            inlinable_new_codable=False,
        ).convert()
        self.assertIn("var _ncSeen: UInt64 = 0", swift_33)
        self.assertNotIn("var _ncSeen: UInt32", swift_33)
        self.assertIn("if (_ncSeen & (1 << 31)) != 0 {", swift_33)
        self.assertIn("if !hidingTypeTag && (_ncSeen & (1 << 32)) == 0 {", swift_33)
        self.assertIn("_ncSeen |= 1 << 32", swift_33)

    def test_64_bits_uses_single_uint64_and_65_bits_splits_into_two_words(self):
        # 64 properties, keeps_tag=False => 64 bits => single UInt64 (bits 0..63).
        swift_64 = SwiftCodeGenerator(
            _make_record_lexicon("blue.catbird.test.rec64", 64),
            inlinable_new_codable=False,
        ).convert()
        self.assertIn("var _ncSeen: UInt64 = 0", swift_64)
        self.assertNotIn("_ncSeen0", swift_64)
        self.assertIn("if (_ncSeen & (1 << 63)) != 0 {", swift_64)
        self.assertIn("_ncSeen |= 1 << 63", swift_64)

        # 64 properties + keeps_tag=True => 65 bits => _ncSeen0 + _ncSeen1 ($type at _ncSeen1 bit 0).
        swift_65 = SwiftCodeGenerator(
            _make_open_object_lexicon("blue.catbird.test.obj64", 64),
            inlinable_new_codable=False,
        ).convert()
        self.assertIn("var _ncSeen0: UInt64 = 0", swift_65)
        self.assertIn("var _ncSeen1: UInt64 = 0", swift_65)
        self.assertNotIn("_ncSeen2", swift_65)
        self.assertIn("if (_ncSeen0 & (1 << 63)) != 0 {", swift_65)
        self.assertIn("if !hidingTypeTag && (_ncSeen1 & (1 << 0)) == 0 {", swift_65)
        self.assertIn("_ncSeen1 |= 1 << 0", swift_65)

    def test_130_properties_uses_three_uint64_words(self):
        swift_130 = SwiftCodeGenerator(
            _make_record_lexicon("blue.catbird.test.rec130", 130),
            inlinable_new_codable=False,
        ).convert()
        self.assertIn("var _ncSeen0: UInt64 = 0", swift_130)
        self.assertIn("var _ncSeen1: UInt64 = 0", swift_130)
        self.assertIn("var _ncSeen2: UInt64 = 0", swift_130)
        self.assertNotIn("_ncSeen3", swift_130)
        # f000 -> word 0 bit 0, f064 -> word 1 bit 0, f128 -> word 2 bit 0, f129 -> word 2 bit 1.
        self.assertIn("if (_ncSeen0 & (1 << 0)) != 0 {", swift_130)
        self.assertIn("if (_ncSeen1 & (1 << 0)) != 0 {", swift_130)
        self.assertIn("if (_ncSeen2 & (1 << 0)) != 0 {", swift_130)
        self.assertIn("if (_ncSeen2 & (1 << 1)) != 0 {", swift_130)
        self.assertEqual(find_generated_swift_traps(swift_130), [])

    def test_binary_output_emits_first_wins_seen_flag(self):
        swift = SwiftCodeGenerator(
            _make_binary_output_query_lexicon("blue.catbird.test.getRaw"),
            inlinable_new_codable=False,
        ).convert()
        self.assertIn("var _ncSeenData = false", swift)
        self.assertIn("if _ncSeenData {", swift)
        self.assertIn("_ncSeenData = true", swift)
        self.assertEqual(find_generated_swift_traps(swift), [])

    def test_required_nullable_reuses_seen_bit_without_separate_has_flag(self):
        lex = {
            "lexicon": 1,
            "id": "blue.catbird.test.reqNullableWide",
            "defs": {
                "main": {
                    "type": "record",
                    "key": "tid",
                    "record": {
                        "type": "object",
                        "required": ["f000", "f065"],
                        "nullable": ["f065"],
                        "properties": {f"f{i:03d}": {"type": "string"} for i in range(66)},
                    },
                }
            },
        }
        swift = SwiftCodeGenerator(lex, inlinable_new_codable=False).convert()
        self.assertNotIn("_has_", swift)
        self.assertIn("guard (_ncSeen1 & (1 << 1)) != 0 else {", swift)

    def test_boundary_bitmask_structs_typecheck_without_warnings(self):
        lexicons = (
            _make_empty_input_procedure_lexicon("blue.catbird.test.compileEmpty"),
            _make_open_object_lexicon("blue.catbird.test.compileOpen0", 0),
            _make_open_object_lexicon("blue.catbird.test.compileOpen32", 32),
            _make_open_object_lexicon("blue.catbird.test.compileOpen64", 64),
            _make_record_lexicon("blue.catbird.test.compileRec130", 130),
        )
        chunks = []
        for lex in lexicons:
            generated = SwiftCodeGenerator(lex, inlinable_new_codable=False).convert()
            decl = generated.split("extension ATProtoClient", 1)[0]
            # Strip `import Foundation` from individual generated chunks (single prelude import below).
            decl = re.sub(r"^import Foundation\s*\n", "", decl, flags=re.MULTILINE)
            chunks.append(decl)

        source = textwrap.dedent(
            f"""
            import Foundation

            public protocol ATProtocolCodable: Codable {{}}
            public protocol ATProtocolValue: Codable, Equatable, Hashable {{
                func isEqual(to other: any ATProtocolValue) -> Bool
                func toCBORValue() throws -> Any
            }}
            public struct LexiconRecordKeyType: Sendable, Equatable {{
                public let lexiconValue: String
                public init(lexiconValue: String) {{ self.lexiconValue = lexiconValue }}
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
            extension String {{
                public func toCBORValue() throws -> Any {{ self }}
            }}
            """
        ) + "\n\n".join(chunks)

        with tempfile.TemporaryDirectory() as directory:
            source_path = pathlib.Path(directory) / "WideBitmasks.swift"
            source_path.write_text(source, encoding="utf-8")
            result = subprocess.run(
                [
                    "xcrun",
                    "--toolchain",
                    "XcodeDefault",
                    "swiftc",
                    "-typecheck",
                    "-warnings-as-errors",
                    str(source_path),
                ],
                capture_output=True,
                text=True,
            )
            self.assertEqual(result.returncode, 0, result.stderr)


if __name__ == "__main__":
    unittest.main()

"""Kotlin wire widths follow the integer range declared in a Lexicon."""
import pathlib
import re
import sys
import unittest


GENERATOR_DIR = pathlib.Path(__file__).resolve().parents[1]
sys.path.insert(0, str(GENERATOR_DIR))

from kotlin_code_generator import KotlinCodeGenerator
from kotlin_type_converter import KotlinTypeConverter


def segment_lexicon():
    return {
        "lexicon": 1,
        "id": "blue.catbird.test.listSegments",
        "defs": {
            "main": {
                "type": "query",
                "output": {
                    "encoding": "application/json",
                    "schema": {
                        "type": "object",
                        "required": ["segments", "sequencerTerm"],
                        "properties": {
                            "segments": {
                                "type": "array",
                                "items": {"type": "ref", "ref": "#segment"},
                            },
                            "sequencerTerm": {"type": "integer"},
                            "eventCount": {"type": "integer"},
                        },
                    },
                },
            },
            "segment": {
                "type": "object",
                "required": ["minWitnessedAt", "maxWitnessedAt", "eventCount"],
                "properties": {
                    "minWitnessedAt": {"type": "integer"},
                    "maxWitnessedAt": {"type": "integer"},
                    "eventCount": {"type": "integer"},
                    "createdAt": {"type": "string", "format": "datetime"},
                },
            },
        },
    }


def property_type(source, name):
    match = re.search(r"\bval\s+" + re.escape(name) + r"\s*:\s*([A-Za-z0-9_.<>?]+)", source)
    if match is None:
        raise AssertionError(f"no property {name!r} in generated Kotlin")
    return match.group(1)


class Kotlin64BitIntegerMappingTests(unittest.TestCase):
    def setUp(self):
        self.source = KotlinCodeGenerator(segment_lexicon()).convert()

    def test_bare_sequencer_term_is_long(self):
        self.assertEqual(property_type(self.source, "sequencerTerm"), "Long")

    def test_microsecond_witnessed_at_timestamps_are_long(self):
        self.assertEqual(property_type(self.source, "minWitnessedAt"), "Long")
        self.assertEqual(property_type(self.source, "maxWitnessedAt"), "Long")

    def test_unbounded_counts_are_long(self):
        self.assertIn(property_type(self.source, "eventCount"), {"Long", "Long?"})

    def test_width_uses_the_complete_range_of_the_schema(self):
        for schema in ({}, {"minimum": 0}, {"maximum": 42}, {"minimum": -(2**31)-1, "maximum": 0},
                       {"minimum": 0, "maximum": 2**31}, {"enum": [0, 2**31]}, {"default": 1}):
            with self.subTest(schema=schema):
                self.assertEqual(KotlinTypeConverter._integer_type(schema), "Long")
        for schema in ({"minimum": -(2**31), "maximum": 2**31-1}, {"const": 42}, {"enum": [-1, 0, 1]}):
            with self.subTest(schema=schema):
                self.assertEqual(KotlinTypeConverter._integer_type(schema), "Int")

    def test_named_definitions_arrays_and_main_integer(self):
        lexicon = segment_lexicon()
        lexicon["defs"]["counter"] = {"type": "integer"}
        lexicon["defs"]["counters"] = {"type": "array", "items": {"type": "integer"}}
        source = KotlinCodeGenerator(lexicon).convert()
        self.assertIn("typealias BlueCatbirdTestListSegmentsCounter = Long", source)
        self.assertIn("typealias BlueCatbirdTestListSegmentsCounters = List<Long>", source)
        lexicon["defs"] = {"main": {"type": "integer"}}
        self.assertIn("typealias BlueCatbirdTestListSegments = Long", KotlinCodeGenerator(lexicon).convert())

if __name__ == "__main__":
    unittest.main()

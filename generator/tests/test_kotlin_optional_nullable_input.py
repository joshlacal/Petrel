"""Procedure input fields can be optional and explicitly nullable independently."""
import pathlib
import sys
import unittest

sys.path.insert(0, str(pathlib.Path(__file__).resolve().parents[1]))
from kotlin_code_generator import KotlinCodeGenerator


class OptionalNullableInputTests(unittest.TestCase):
    def test_only_optional_nullable_fields_get_presence_and_property_names_do_not_collide(self):
        schema = {
            "type": "object",
            "required": ["other"],
            "nullable": ["value", "other"],
            "properties": {
                "value": {"type": "string"},
                "other": {"type": "string"},
                "valueIsExplicitNull": {"type": "boolean"},
            },
        }
        generated = KotlinCodeGenerator({
            "lexicon": 1, "id": "com.example.write",
            "defs": {"main": {
                "type": "procedure", "input": {"encoding": "application/json", "schema": schema},
            }},
        }).convert()
        self.assertIn("val valueIsExplicitNull_: Boolean = false", generated)
        self.assertIn("val value: OptionalNullable<String>", generated)
        self.assertNotIn("otherIsExplicitNull", generated)

import pathlib
import sys
import unittest

sys.path.insert(0, str(pathlib.Path(__file__).resolve().parents[1]))
from kotlin_code_generator import KotlinCodeGenerator, record_value_refs


class KotlinRecordValueTests(unittest.TestCase):
    def test_nested_arrays_and_unions_follow_cross_document_and_relative_refs(self):
        registry = {
            'test.record': {'type': 'record', 'record': {'type': 'object', 'properties': {
                'a': {'type': 'array', 'items': {'type': 'ref', 'ref': 'test.shared#values'}}
            }}},
            'test.shared#values': {'type': 'union', 'refs': ['#value', 'test.child#main']},
            'test.shared#value': {'type': 'object', 'properties': {'cycle': {'type': 'ref', 'ref': '#values'}}},
            'test.child': {'type': 'object'},
            'test.read#response': {'type': 'object'},
        }
        self.assertEqual(record_value_refs(registry), set(registry) - {'test.read#response'})

    def test_extension_storage_avoids_conflicts_with_declared_wire_names(self):
        schema = {
            'lexicon': 1, 'id': 'test.example.record', 'defs': {
                'main': {'type': 'record', 'key': 'tid', 'record': {'type': 'object', 'properties': {
                    'extraFields': {'type': 'string'}
                }}},
            },
        }
        generated = KotlinCodeGenerator(schema).convert()
        self.assertIn('val extraFields: String?', generated)
        self.assertIn('@Transient val extraFields_: Map<String, JsonElement>', generated)

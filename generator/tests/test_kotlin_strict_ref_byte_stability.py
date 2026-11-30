import hashlib
import pathlib
import sys
import unittest


GENERATOR_DIR = pathlib.Path(__file__).resolve().parents[1]
sys.path.insert(0, str(GENERATOR_DIR))

from kotlin_code_generator import KotlinCodeGenerator
from swift_code_generator import SwiftCodeGenerator


def ordinary_lexicons():
    return (
        {
            "lexicon": 1,
            "id": "blue.catbird.test.ordinaryObject",
            "defs": {
                "main": {
                    "type": "object",
                    "description": "Main object.",
                    "required": ["name"],
                    "properties": {
                        "name": {"type": "string", "description": "Name."},
                        "child": {
                            "type": "ref",
                            "ref": "#child",
                            "description": "Child.",
                        },
                    },
                },
                "child": {
                    "type": "object",
                    "properties": {
                        "value": {"type": "string", "description": "Value."}
                    },
                },
            },
        },
        {
            "lexicon": 1,
            "id": "blue.catbird.test.ordinaryProcedure",
            "defs": {
                "main": {
                    "type": "procedure",
                    "parameters": {
                        "type": "params",
                        "required": ["q"],
                        "properties": {
                            "q": {"type": "string", "description": "Query."}
                        },
                    },
                    "input": {
                        "encoding": "application/json",
                        "schema": {
                            "type": "object",
                            "properties": {
                                "child": {
                                    "type": "ref",
                                    "ref": "#child",
                                    "description": "Input child.",
                                }
                            },
                        },
                    },
                    "output": {
                        "encoding": "application/json",
                        "schema": {
                            "type": "object",
                            "properties": {
                                "child": {
                                    "type": "ref",
                                    "ref": "#child",
                                    "description": "Output child.",
                                }
                            },
                        },
                    },
                },
                "child": {
                    "type": "object",
                    "properties": {"value": {"type": "string"}},
                },
            },
        },
        {
            "lexicon": 1,
            "id": "blue.catbird.test.ordinaryRecord",
            "defs": {
                "main": {
                    "type": "record",
                    "key": "tid",
                    "record": {
                        "type": "object",
                        "properties": {
                            "child": {
                                "type": "ref",
                                "ref": "#child",
                                "description": "Record child.",
                            }
                        },
                    },
                },
                "child": {
                    "type": "object",
                    "properties": {"value": {"type": "string"}},
                },
            },
        },
        {
            "lexicon": 1,
            "id": "blue.catbird.test.ordinarySubscription",
            "defs": {
                "main": {
                    "type": "subscription",
                    "message": {
                        "schema": {
                            "type": "object",
                            "properties": {
                                "child": {
                                    "type": "ref",
                                    "ref": "#child",
                                    "description": "Message child.",
                                }
                            },
                        }
                    },
                },
                "child": {
                    "type": "object",
                    "properties": {"value": {"type": "string"}},
                },
            },
        },
    )


class KotlinStrictRefByteStabilityTests(unittest.TestCase):
    def test_ordinary_shapes_remain_byte_identical_to_pre_strict_ref_output(self):
        # Kotlin 2.1 uses the Lexicon integer width and canonical namespaced
        # object identifiers. Pin the ordinary shapes after those wire changes.
        expected = {
            "blue.catbird.test.ordinaryObject": (
                "6bf6e818edb27f050143c584b17d808fd7b42cb9cf21ecb82619d14ef8898618"
            ),
            "blue.catbird.test.ordinaryProcedure": (
                "f9fe4e12c75b26355686422bd94a1d300f925de2dc1a27c0ebe62864362249f2"
            ),
            # Re-pinned for standalone record `$type` parity (ctl#113): `record.jinja`
            # populates `TYPE_IDENTIFIER = "<lexicon_id>"` and wraps `generatedSerializer()`
            # in `RecordTaggedSerializer` so JSON encode emits `"$type"` first.
            "blue.catbird.test.ordinaryRecord": (
                "6d72bb03bd7d44d719c11d631eb2db0137d94f8d7de737614fa99f6c2a858c5a"
            ),
            "blue.catbird.test.ordinarySubscription": (
                "ec5819ce1d0c376ebe4d248758dd0b5fab8f14bf46f0a700e04c5f08ddb8d1de"
            ),
        }
        for lexicon in ordinary_lexicons():
            with self.subTest(lexicon=lexicon["id"]):
                generated = KotlinCodeGenerator(lexicon).convert().encode()
                self.assertEqual(
                    hashlib.sha256(generated).hexdigest(), expected[lexicon["id"]]
                )

    def test_ordinary_swift_shapes_remain_byte_identical_to_pre_strict_ref_output(self):
        # Re-pinned for single-container `_LexiconObjectCodable` / `LexiconCodingKey`
        # decode & encode, nil-guarded optional encoding, and pre-sized `OrderedCBORMap`.
        expected = {
            "blue.catbird.test.ordinaryObject": (
                "29190ed607bf275816f291bc609ad6ae92f90a99fb840364ea297fbb4a2c494e"
            ),
            "blue.catbird.test.ordinaryProcedure": (
                "06fd95cc87a5b3959cedbe00ebd578233c1df9330f8683d379148f8d78a9fb08"
            ),
            "blue.catbird.test.ordinaryRecord": (
                "18daafaab736cbe4f11b3e35496e1d4c72aec34e31eeacf3e9d94561b7f36fc7"
            ),
            "blue.catbird.test.ordinarySubscription": (
                "dabaece29264aa9c4929fed6a1de90e70f30f0fc614c5fd431f3506472948b02"
            ),
        }
        for lexicon in ordinary_lexicons():
            with self.subTest(lexicon=lexicon["id"]):
                generated = SwiftCodeGenerator(lexicon).convert().encode()
                self.assertEqual(
                    hashlib.sha256(generated).hexdigest(), expected[lexicon["id"]]
                )


if __name__ == "__main__":
    unittest.main()

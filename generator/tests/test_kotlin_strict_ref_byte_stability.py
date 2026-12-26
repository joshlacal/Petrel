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
            # An endpoint without a description omits its empty KDoc paragraph.
            "blue.catbird.test.ordinaryProcedure": (
                "cd4f40638b8fb156dd72afb2232cb68c0e68e0fa686f0fc7dd2657c61424da6c"
            ),
            # Record and child retain forward fields through their generated serializers and data-class copies.
            "blue.catbird.test.ordinaryRecord": (
                "300ec45c1e14a485811cfc0254d59c0a503652e6e2e193a42904e079c0a9e312"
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
        # Re-pinned for SIMD NewCodable codegen hillclimb (`_PetrelFastJSONCodable`,
        # payload-free 1-byte `_NewCodableFields`, length-bucketed key dispatch, and
        # `_LexiconNewCodableHelpers`). Re-pinned again for trap-free generated code:
        # `_petrelUnknown` sentinel static string and the guarded unknown-key read.
        # Re-pinned for Wave 2 Stream J: concrete `_petrelFastDecodeJSON` /
        # `_petrelFastEncodeJSON` hooks are intentionally non-`@inlinable` so clients
        # calling `JSONCoders.decode` reuse `Petrel.o`'s WMO specialization without
        # duplicating decode graphs into every client `.o`.
        # Re-pinned for first-occurrence-wins duplicate-key bitmasks (`_ncSeen`) and
        # first-wins `_ncExtraFields` insertion in generated NewCodable decoders.
        # Re-pinned for static `Parameters.asQueryItems()`, `typeNSID`, and
        # `QueryParameterConvertible` conformance on generated closed string enums.
        # Re-pinned for Wave 2M-5E NewCodable codegen (`_JSONRawKeyDecodingField`,
        # `@_optimize(size)` `_decodeEachFieldCompact` without `_ColdState`,
        # packed raw-byte union/enum visitors, `withWrappingDecoderSkippingPeekedField`,
        # scalar-only `_encodePreformatted`, and `#113` single-pass `_decodeExtraFieldValue`).
        # Re-pinned for direct DAG-CBOR codegen (`_decodeDAGCBOR` / `_encodeDAGCBOR` with
        # canonical `(len, utf8)` key order, preframed CBOR keys, `_LexiconObjectCBORCodable`,
        # `_PetrelFastDAGCBORCodable`, and `decodeEventStreamPayload`).
        expected = {
            "blue.catbird.test.ordinaryObject": (
                "cc5c41875f29a064ded4cd3bc5383883b3fa11e6e5979f6bf099e8525c9fbe56"
            ),
            "blue.catbird.test.ordinaryProcedure": (
                "f525b77f1a5cfbb07666bbe88967e70119b7a92e773ba2a199d5589b9dbcd289"
            ),
            "blue.catbird.test.ordinaryRecord": (
                "88a7631ee4856d91740e1109e80c539e0c2fceb26119629d550cddc77b1c7ac5"
            ),
            "blue.catbird.test.ordinarySubscription": (
                "8b87a49bc560ff831131580f9bf6b1c88e2e62249e89f2c66e92187a84c4d949"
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

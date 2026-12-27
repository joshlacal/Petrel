import os
import pathlib
import subprocess
import sys
import tempfile
import textwrap
import unittest


GENERATOR_DIR = pathlib.Path(__file__).resolve().parents[1]
sys.path.insert(0, str(GENERATOR_DIR))

from kotlin_code_generator import KotlinCodeGenerator
from cycle_detector import CycleDetector


def _gradle_env():
    env = os.environ.copy()
    if sys.platform == "darwin":
        for version in ("21", "17"):
            try:
                res = subprocess.run(
                    ["/usr/libexec/java_home", "-v", version],
                    capture_output=True,
                    text=True,
                    check=False,
                )
                if res.returncode == 0 and res.stdout.strip():
                    env["JAVA_HOME"] = res.stdout.strip()
                    break
            except Exception:
                pass
    return env

class BoxedStrictRefCycleDetector:
    def should_box_property(self, type_name, property_name):
        return property_name in {"child", "optionalStrict"}

    def should_be_indirect(self, _type_name):
        return False


def strict_ref_lexicon():
    return {
        "lexicon": 1,
        "id": "blue.catbird.test.strictRefUnknownKeys",
        "defs": {
            "main": {
                "type": "procedure",
                "input": {
                    "encoding": "application/json",
                    "schema": {
                        "type": "object",
                        "required": ["requiredStrict"],
                        "properties": {
                            "requiredStrict": {
                                "type": "ref",
                                "ref": "#receipt",
                                "x-security-strict-decode": True,
                                "description": "Required strict receipt.",
                            },
                            "optionalStrict": {
                                "type": "ref",
                                "ref": "#receipt",
                                "x-security-strict-decode": True,
                                "description": "Optional strict receipt.",
                            },
                            "ordinary": {"type": "ref", "ref": "#receipt"},
                        },
                    },
                },
            },
            "receipt": {
                "type": "object",
                "required": ["sequence"],
                "properties": {
                    "sequence": {"type": "integer"},
                    "note": {"type": "string"},
                    "child": {"type": "ref", "ref": "#receipt"},
                },
            },
            "envelope": {
                "type": "object",
                "required": ["requiredStrict"],
                "properties": {
                    "requiredStrict": {
                        "type": "ref",
                        "ref": "#receipt",
                        "x-security-strict-decode": True,
                    },
                    "optionalStrict": {
                        "type": "ref",
                        "ref": "#receipt",
                        "x-security-strict-decode": True,
                    },
                    "ordinary": {"type": "ref", "ref": "#receipt"},
                },
            },
        },
    }


class StrictRefUnknownKeysTests(unittest.TestCase):
    def test_record_ref_discriminator_is_optional_but_exact_when_present(self):
        lexicon = {
            "lexicon": 1,
            "id": "blue.catbird.test.externalRecordStrictRef",
            "defs": {
                "main": {
                    "type": "procedure",
                    "input": {
                        "encoding": "application/json",
                        "schema": {
                            "type": "object",
                            "required": ["record"],
                            "properties": {
                                "record": {
                                    "type": "ref",
                                    "ref": "blue.catbird.test.record",
                                    "x-security-strict-decode": True,
                                }
                            },
                        },
                    },
                }
            },
        }
        registry = CycleDetector()
        registry.add_type(
            "blue.catbird.test.record",
            "main",
            {
                "type": "record",
                "key": "tid",
                "record": {
                    "type": "object",
                    "required": ["value"],
                    "properties": {"value": {"type": "string"}},
                },
            },
        )

        kotlin = KotlinCodeGenerator(lexicon, registry).convert()
        self.assertIn('allowedKeys: Set<String> = hashSetOf("value", "\\$type")', kotlin)
        self.assertIn(
            'expectedTypeIdentifier = "blue.catbird.test.record"', kotlin
        )
        self.assertIn('objectValue["\\$type"]?.let', kotlin)

    def test_external_strict_ref_uses_corpus_registry_and_unresolved_refs_fail(self):
        external = {
            "lexicon": 1,
            "id": "blue.catbird.test.externalStrictRef",
            "defs": {
                "main": {
                    "type": "procedure",
                    "input": {
                        "encoding": "application/json",
                        "schema": {
                            "type": "object",
                            "required": ["receipt"],
                            "properties": {
                                "receipt": {
                                    "type": "ref",
                                    "ref": "blue.catbird.test.receipt#main",
                                    "x-security-strict-decode": True,
                                }
                            },
                        },
                    },
                }
            },
        }
        registry = CycleDetector()
        registry.add_type(
            "blue.catbird.test.receipt",
            "main",
            {
                "type": "object",
                "properties": {
                    "sequence": {"type": "integer"},
                    "signature": {"type": "bytes"},
                },
            },
        )

        kotlin = KotlinCodeGenerator(external, registry).convert()
        self.assertIn('allowedKeys: Set<String> = hashSetOf("sequence", "signature", "\\$type")', kotlin)
        self.assertIn(
            'expectedTypeIdentifier = "blue.catbird.test.receipt"', kotlin
        )

        with self.assertRaisesRegex(ValueError, "cannot be resolved"):
            KotlinCodeGenerator(external).convert()

    def test_kotlin_strict_refs_reject_unknown_nested_keys_with_production_json(self):
        generated = KotlinCodeGenerator(strict_ref_lexicon()).convert()
        declarations = generated.split("/**", 1)[0]
        fixture = textwrap.dedent(
            f'''
            package blue.catbird.petrel.generated

            import kotlinx.serialization.SerializationException
            import kotlinx.serialization.decodeFromString
            import kotlinx.serialization.encodeToString
            import kotlinx.serialization.json.Json
            import kotlin.test.Test
            import kotlin.test.assertEquals
            import kotlin.test.assertFailsWith

            class StrictRefGeneratedFixtureTest {{
                private val json = Json {{ ignoreUnknownKeys = true }}

                @Test
                fun strictRefsRejectUnknownNestedKeysAndOrdinaryRefAccepts() {{
                    val receipt = BlueCatbirdTestStrictRefUnknownKeysReceipt(sequence = 1)
                    val strictRoundTrip = BlueCatbirdTestStrictRefUnknownKeysInput(
                        requiredStrict = receipt,
                        optionalStrict = receipt,
                    )
                    val strictRoundTripDecoded = json.decodeFromString<BlueCatbirdTestStrictRefUnknownKeysInput>(
                        json.encodeToString(strictRoundTrip)
                    )
                    assertEquals(1L, strictRoundTripDecoded.requiredStrict.sequence)
                    assertEquals(1L, strictRoundTripDecoded.optionalStrict?.sequence)

                    val boxedRoundTrip = BlueCatbirdTestStrictRefUnknownKeysEnvelope(
                        requiredStrict = receipt,
                        optionalStrict = receipt,
                    )
                    val boxedRoundTripDecoded = json.decodeFromString<BlueCatbirdTestStrictRefUnknownKeysEnvelope>(
                        json.encodeToString(boxedRoundTrip)
                    )
                    assertEquals(1L, boxedRoundTripDecoded.optionalStrict?.sequence)

                    val clean = json.decodeFromString<BlueCatbirdTestStrictRefUnknownKeysInput>(
                        """{{"requiredStrict":{{"sequence":1,"note":null}}}}"""
                    )
                    assertEquals(1L, clean.requiredStrict.sequence)

                    val exactDiscriminator = json.decodeFromString<BlueCatbirdTestStrictRefUnknownKeysInput>(
                        """{{"requiredStrict":{{"${{'$'}}type":"blue.catbird.test.strictRefUnknownKeys#receipt","sequence":1}}}}"""
                    )
                    assertEquals(1L, exactDiscriminator.requiredStrict.sequence)

                    assertFailsWith<SerializationException> {{
                        json.decodeFromString<BlueCatbirdTestStrictRefUnknownKeysInput>(
                            """{{"requiredStrict":{{"${{'$'}}type":"blue.catbird.test.attacker#receipt","sequence":1}}}}"""
                        )
                    }}
                    assertFailsWith<SerializationException> {{
                        json.decodeFromString<BlueCatbirdTestStrictRefUnknownKeysEnvelope>(
                            """{{"requiredStrict":{{"sequence":1}},"optionalStrict":{{"${{'$'}}type":"blue.catbird.test.attacker#receipt","sequence":2}}}}"""
                        )
                    }}
                    assertFailsWith<SerializationException> {{
                        json.decodeFromString<BlueCatbirdTestStrictRefUnknownKeysInput>(
                            """{{"requiredStrict":{{"${{'$'}}type":7,"sequence":1}}}}"""
                        )
                    }}

                    val ordinaryWrongDiscriminator = json.decodeFromString<BlueCatbirdTestStrictRefUnknownKeysInput>(
                        """{{"requiredStrict":{{"sequence":1}},"ordinary":{{"${{'$'}}type":"blue.catbird.test.attacker#receipt","sequence":3}}}}"""
                    )
                    assertEquals(3L, ordinaryWrongDiscriminator.ordinary?.sequence)

                    assertFailsWith<SerializationException> {{
                        json.decodeFromString<BlueCatbirdTestStrictRefUnknownKeysInput>(
                            """{{"requiredStrict":{{"sequence":1,"extension":"attacker"}}}}"""
                        )
                    }}
                    assertFailsWith<SerializationException> {{
                        json.decodeFromString<BlueCatbirdTestStrictRefUnknownKeysEnvelope>(
                            """{{"requiredStrict":{{"sequence":1}},"optionalStrict":{{"sequence":2,"extension":"attacker"}}}}"""
                        )
                    }}
                    assertFailsWith<SerializationException> {{
                        json.decodeFromString<BlueCatbirdTestStrictRefUnknownKeysInput>(
                            """{{"requiredStrict":{{"sequence":1,"_child":null}}}}"""
                        )
                    }}
                    assertFailsWith<SerializationException> {{
                        json.decodeFromString<BlueCatbirdTestStrictRefUnknownKeysInput>(
                            """{{"requiredStrict":{{"sequence":1}},"optionalStrict":{{"sequence":2,"extension":"attacker"}}}}"""
                        )
                    }}

                    val ordinary = json.decodeFromString<BlueCatbirdTestStrictRefUnknownKeysInput>(
                        """{{"requiredStrict":{{"sequence":1}},"ordinary":{{"sequence":3,"extension":"compatible"}}}}"""
                    )
                    assertEquals(3L, ordinary.ordinary?.sequence)

                    assertFailsWith<SerializationException> {{
                        json.decodeFromString<BlueCatbirdTestStrictRefUnknownKeysEnvelope>(
                            """{{"requiredStrict":{{"sequence":1,"extension":"attacker"}}}}"""
                        )
                    }}
                    val envelope = json.decodeFromString<BlueCatbirdTestStrictRefUnknownKeysEnvelope>(
                        """{{"requiredStrict":{{"sequence":1}},"ordinary":{{"sequence":3,"extension":"compatible"}}}}"""
                    )
                    assertEquals(3L, envelope.ordinary?.sequence)
                }}
            }}
            '''
        )

        with tempfile.TemporaryDirectory() as directory:
            fixture_dir = pathlib.Path(directory)
            (fixture_dir / "GeneratedStrictRef.kt").write_text(declarations)
            (fixture_dir / "StrictRefGeneratedFixtureTest.kt").write_text(fixture)
            init_script = fixture_dir / "fixture.init.gradle"
            init_script.write_text(
                """
                allprojects {
                    plugins.withId('org.jetbrains.kotlin.jvm') {
                        kotlin.sourceSets.test.kotlin.srcDir(System.getProperty('fixtureDir'))
                    }
                }
                """
            )
            result = subprocess.run(
                [
                    str(GENERATOR_DIR.parent / "kotlin" / "gradlew"),
                    "-I",
                    str(init_script),
                    f"-DfixtureDir={fixture_dir}",
                    "test",
                    "--rerun-tasks",
                    "--tests",
                    "blue.catbird.petrel.generated.StrictRefGeneratedFixtureTest",
                ],
                cwd=GENERATOR_DIR.parent / "kotlin",
                env=_gradle_env(),
                capture_output=True,
                text=True,
            )
            self.assertEqual(result.returncode, 0, result.stdout + result.stderr)


if __name__ == "__main__":
    unittest.main()

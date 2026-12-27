import json
import os
import pathlib
import re
import subprocess
import sys
import tempfile
import textwrap
import unittest


GENERATOR_DIR = pathlib.Path(__file__).resolve().parents[1]
sys.path.insert(0, str(GENERATOR_DIR))

from cycle_detector import CycleDetector
from kotlin_code_generator import KotlinCodeGenerator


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

CASES = ["prepare", "commit", "abort", "force-commit", "force_abort"]
ADVERSARIAL_CASES = [
    "a.b",
    "ab",
    "a-b",
    "a_b",
    "class",
    "1start",
    "雪",
    'say"hi',
    "path\\tail",
    "cash$money",
]


def procedure_lexicon():
    return {
        "lexicon": 1,
        "id": "blue.catbird.mls.finalizeGroupChange",
        "defs": {
            "main": {
                "type": "procedure",
                "input": {
                    "encoding": "application/json",
                    "schema": {
                        "type": "object",
                        "required": ["action", "receipt"],
                        "properties": {
                            "action": {"type": "string", "enum": CASES},
                            "receipt": {
                                "type": "ref",
                                "ref": "#receipt",
                                "x-security-strict-decode": True,
                            },
                            "optionalStrict": {
                                "type": "ref",
                                "ref": "#receipt",
                                "x-security-strict-decode": True,
                            },
                            "optionalOrdinary": {"type": "ref", "ref": "#receipt"},
                        },
                    },
                },
            },
            "receipt": {
                "type": "object",
                "required": ["sequence"],
                "properties": {"sequence": {"type": "integer"}},
            },
        },
    }


def definitions_lexicon(enum_key="enum"):
    return {
        "lexicon": 1,
        "id": "blue.catbird.mls.defs",
        "defs": {
            "mode": {"type": "string", enum_key: CASES},
            "envelope": {
                "type": "object",
                "required": ["mode", "inlineMode"],
                "properties": {
                    "mode": {"type": "ref", "ref": "#mode"},
                    "inlineMode": {"type": "string", "enum": CASES},
                },
            },
        },
    }


def known_values_golden_lexicon():
    return {
        "lexicon": 1,
        "id": "blue.catbird.golden.defs",
        "defs": {
            "mode": {
                "type": "string",
                "knownValues": ["alpha", "beta-value", "app.bsky.test#token"],
            }
        },
    }


def conflicting_context_lexicon():
    return {
        "lexicon": 1,
        "id": "blue.catbird.mls.conflict",
        "defs": {
            "main": {
                "type": "procedure",
                "input": {
                    "encoding": "application/json",
                    "schema": {
                        "type": "object",
                        "required": ["action", "namedAction"],
                        "properties": {
                            "action": {"type": "string", "enum": ["inline-only"]},
                            "namedAction": {"type": "ref", "ref": "#inputAction"},
                        },
                    },
                },
            },
            "inputAction": {"type": "string", "enum": ["named-only"]},
        },
    }


def rendered_name_collision_lexicon():
    lexicon = conflicting_context_lexicon()
    lexicon["defs"]["input"] = {
        "type": "object",
        "required": ["action"],
        "properties": {"action": {"type": "string", "enum": ["other-context"]}},
    }
    return lexicon


def named_ref_procedure_lexicon(input_ref="#mode", output_ref="blue.catbird.test.named#mode"):
    return {
        "lexicon": 1,
        "id": "blue.catbird.test.named",
        "defs": {
            "main": {
                "type": "procedure",
                "input": {
                    "encoding": "application/json",
                    "schema": {"type": "ref", "ref": input_ref},
                },
                "output": {
                    "encoding": "application/json",
                    "schema": {"type": "ref", "ref": output_ref},
                },
            },
            "mode": {"type": "string", "enum": ["on", "off"]},
            "envelope": {
                "type": "object",
                "required": ["local", "qualified"],
                "properties": {
                    "local": {"type": "ref", "ref": "#mode"},
                    "qualified": {
                        "type": "ref",
                        "ref": "blue.catbird.test.named#mode",
                    },
                },
            },
        },
    }


class ClosedStringEnumGenerationTests(unittest.TestCase):
    @staticmethod
    def _kotlin_literal(value):
        return json.dumps(value, ensure_ascii=True).replace("$", "\\$")

    def _run_kotlin_enum_fixture(self, enum_source, enum_name, wire_values):
        literals = ", ".join(self._kotlin_literal(value) for value in wire_values)
        fixture = textwrap.dedent(
            f"""
            package blue.catbird.petrel.generated.fixture

            import kotlinx.serialization.*
            import kotlinx.serialization.json.Json
            import kotlin.test.Test
            import kotlin.test.assertEquals
            import kotlin.test.assertFalse
            import kotlin.test.assertTrue

            {enum_source}

            class ClosedEnumGeneratedFixtureTest {{
                @Test
                fun roundTripsKnownValuesAndKeepsUnknown() {{
                    val json = Json
                    for (wireValue in listOf({literals})) {{
                        val encodedWire = json.encodeToString(wireValue)
                        val decoded = json.decodeFromString<{enum_name}>(encodedWire)
                        assertFalse(decoded is {enum_name}.Unknown, wireValue)
                        assertEquals(encodedWire, json.encodeToString(decoded))
                        // Equality is by wire string: Unknown holding a known value
                        // equals that value's case.
                        assertEquals<Any>(decoded, {enum_name}.Unknown(wireValue))
                        assertEquals(decoded.hashCode(), {enum_name}.Unknown(wireValue).hashCode())
                    }}
                    val unknown = json.decodeFromString<{enum_name}>("\\\"unknown\\\"")
                    assertTrue(unknown is {enum_name}.Unknown)
                    assertEquals("unknown", unknown.value)
                    assertEquals("\\\"unknown\\\"", json.encodeToString<{enum_name}>(unknown))
                }}
            }}
            """
        )
        with tempfile.TemporaryDirectory() as directory:
            fixture_dir = pathlib.Path(directory)
            (fixture_dir / "ClosedEnumGeneratedFixtureTest.kt").write_text(fixture)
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
                    "--tests",
                    "blue.catbird.petrel.generated.fixture.ClosedEnumGeneratedFixtureTest",
                ],
                cwd=GENERATOR_DIR.parent / "kotlin",
                env=_gradle_env(),
                capture_output=True,
                text=True,
            )
            self.assertEqual(result.returncode, 0, result.stdout + result.stderr)

    def _run_kotlin_named_ref_fixture(self, generated):
        declarations = generated.split("suspend fun ATProtoClient", 1)[0].rsplit("/**", 1)[0]
        fixture = textwrap.dedent(
            """
            package blue.catbird.petrel.generated

            import kotlinx.serialization.encodeToString
            import kotlinx.serialization.json.Json
            import kotlin.test.Test
            import kotlin.test.assertEquals

            class NamedRefGeneratedFixtureTest {
                @Test
                fun namedRefsCompileAndRoundTrip() {
                    val envelope = BlueCatbirdTestNamedEnvelope(
                        local = BlueCatbirdTestNamedDefsMode.value_on,
                        qualified = BlueCatbirdTestNamedDefsMode.value_off,
                    )
                    val decodedEnvelope = Json.decodeFromString<BlueCatbirdTestNamedEnvelope>(
                        Json.encodeToString(envelope)
                    )
                    assertEquals(envelope, decodedEnvelope)

                    val input = BlueCatbirdTestNamedInput(BlueCatbirdTestNamedDefsMode.value_on)
                    assertEquals(input, Json.decodeFromString(Json.encodeToString(input)))

                    val output: BlueCatbirdTestNamedOutput = BlueCatbirdTestNamedDefsMode.value_off
                    assertEquals(output, Json.decodeFromString(Json.encodeToString(output)))
                }
            }
            """
        )
        with tempfile.TemporaryDirectory() as directory:
            fixture_dir = pathlib.Path(directory)
            (fixture_dir / "GeneratedNamedRef.kt").write_text(declarations)
            (fixture_dir / "NamedRefGeneratedFixtureTest.kt").write_text(fixture)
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
                    "--tests",
                    "blue.catbird.petrel.generated.NamedRefGeneratedFixtureTest",
                ],
                cwd=GENERATOR_DIR.parent / "kotlin",
                env=_gradle_env(),
                capture_output=True,
                text=True,
            )
            self.assertEqual(result.returncode, 0, result.stdout + result.stderr)

    def test_inline_closed_enum_is_typed_in_kotlin(self):
        kotlin = KotlinCodeGenerator(procedure_lexicon()).convert()

        self.assertIn("val action: BlueCatbirdMlsFinalizeGroupChangeInputAction", kotlin)
        self.assertIn("sealed class BlueCatbirdMlsFinalizeGroupChangeInputAction", kotlin)
        self.assertNotIn("val action: String", kotlin)

    def test_open_enum_declares_exact_wire_cases_and_keeps_unknown(self):
        kotlin = KotlinCodeGenerator(procedure_lexicon()).convert()

        # Each wire value maps to exactly one case, in both directions.
        for value in CASES:
            self.assertEqual(kotlin.count(f'InputAction("{value}")'), 1)
            self.assertEqual(kotlin.count(f'"{value}" -> '), 1)
        self.assertIn("class Unknown(value: String) : BlueCatbirdMlsFinalizeGroupChangeInputAction(value)", kotlin)
        self.assertIn("else -> Unknown(value)", kotlin)
        self.assertNotIn("Unexpected", kotlin)

    def test_inline_enums_work_in_output_and_array_contexts(self):
        lexicon = {
            "lexicon": 1,
            "id": "blue.catbird.mls.contexts",
            "defs": {
                "main": {
                    "type": "query",
                    "output": {
                        "encoding": "application/json",
                        "schema": {
                            "type": "object",
                            "required": ["action", "history"],
                            "properties": {
                                "action": {"type": "string", "enum": CASES},
                                "history": {
                                    "type": "array",
                                    "items": {"type": "string", "enum": CASES},
                                },
                            },
                        },
                    },
                }
            },
        }
        kotlin = KotlinCodeGenerator(lexicon).convert()

        self.assertIn("val action: BlueCatbirdMlsContextsOutputAction", kotlin)
        self.assertIn("val history: List<BlueCatbirdMlsContextsOutputHistory>", kotlin)
        self.assertEqual(kotlin.count("sealed class BlueCatbirdMlsContextsOutputAction("), 1)
        self.assertEqual(kotlin.count("sealed class BlueCatbirdMlsContextsOutputHistory("), 1)

    def test_named_and_inline_enums_are_context_qualified_and_emitted_once(self):
        kotlin = KotlinCodeGenerator(definitions_lexicon()).convert()

        self.assertEqual(kotlin.count("sealed class BlueCatbirdMlsDefsDefsMode("), 1)
        self.assertEqual(kotlin.count("sealed class BlueCatbirdMlsDefsEnvelopeInlineMode("), 1)
        self.assertIn("val mode: BlueCatbirdMlsDefsDefsMode", kotlin)
        self.assertIn("val inlineMode: BlueCatbirdMlsDefsEnvelopeInlineMode", kotlin)

    def test_named_closed_enum_refs_compile_for_local_and_qualified_property_input_output_paths(self):
        ref_pairs = [
            ("#mode", "blue.catbird.test.named#mode"),
            ("blue.catbird.test.named#mode", "#mode"),
        ]
        for input_ref, output_ref in ref_pairs:
            with self.subTest(language="kotlin", input_ref=input_ref, output_ref=output_ref):
                generated = KotlinCodeGenerator(
                    named_ref_procedure_lexicon(input_ref, output_ref)
                ).convert()
                enum_name = "BlueCatbirdTestNamedDefsMode"
                self.assertIn(f"val local: {enum_name}", generated)
                self.assertIn(f"val qualified: {enum_name}", generated)
                self.assertIn(f"val `data`: {enum_name}", generated)
                self.assertIn(f"typealias BlueCatbirdTestNamedOutput = {enum_name}", generated)
                self._run_kotlin_named_ref_fixture(generated)

    def test_known_values_output_is_byte_identical_to_existing_path(self):
        fixtures = pathlib.Path(__file__).parent / "fixtures"
        kotlin = KotlinCodeGenerator(known_values_golden_lexicon()).convert()

        self.assertEqual(kotlin, (fixtures / "known_values_base.kt.golden").read_text())

    def test_cross_lexicon_named_closed_enum_resolves_to_module_path_without_typealiases(self):
        defs_lexicon = {
            "lexicon": 1,
            "id": "blue.catbird.test.defs",
            "defs": {
                "accessState": {
                    "type": "string",
                    "enum": ["active", "expired", "removed"]
                }
            }
        }
        consumer_lexicon = {
            "lexicon": 1,
            "id": "blue.catbird.test.consumer",
            "defs": {
                "main": {
                    "type": "procedure",
                    "input": {
                        "encoding": "application/json",
                        "schema": {
                            "type": "object",
                            "required": ["state"],
                            "properties": {
                                "state": {
                                    "type": "ref",
                                    "ref": "blue.catbird.test.defs#accessState"
                                }
                            }
                        }
                    }
                }
            }
        }
        detector = CycleDetector()
        detector.add_type("blue.catbird.test.defs", "accessState", defs_lexicon["defs"]["accessState"])

        kotlin_defs = KotlinCodeGenerator(defs_lexicon, detector).convert()
        self.assertNotIn("typealias BlueCatbirdTestDefsAccessState", kotlin_defs)

        kotlin_consumer = KotlinCodeGenerator(consumer_lexicon, detector).convert()
        self.assertIn("val state: BlueCatbirdTestDefsDefsAccessState", kotlin_consumer)

    def test_inline_and_named_conflicting_vocabularies_have_distinct_types_and_refs(self):
        kotlin = KotlinCodeGenerator(conflicting_context_lexicon()).convert()

        prefix = "BlueCatbirdMlsConflict"
        self.assertIn(f"val action: {prefix}InputAction", kotlin)
        self.assertIn(f"val namedAction: {prefix}DefsInputAction", kotlin)
        self.assertEqual(kotlin.count(f"sealed class {prefix}InputAction("), 1)
        self.assertEqual(kotlin.count(f"sealed class {prefix}DefsInputAction("), 1)
        self.assertIn('"inline-only" -> ', kotlin)
        self.assertIn('"named-only" -> ', kotlin)

    def test_distinct_contexts_that_render_the_same_type_name_fail_explicitly(self):
        with self.assertRaisesRegex(ValueError, "closed enum type name collision"):
            KotlinCodeGenerator(rendered_name_collision_lexicon()).convert()

    def test_duplicate_or_non_string_wire_values_fail_explicitly(self):
        for invalid_values in (["same", "same"], ["valid", 7]):
            lexicon = procedure_lexicon()
            lexicon["defs"]["main"]["input"]["schema"]["properties"]["action"]["enum"] = invalid_values
            with self.assertRaisesRegex(ValueError, "duplicate wire values|list of strings"):
                KotlinCodeGenerator(lexicon).convert()

    def test_adversarial_cases_are_injective_escaped_and_compile_in_kotlin(self):
        lexicon = procedure_lexicon()
        lexicon["defs"]["main"]["input"]["schema"]["properties"]["action"]["enum"] = ADVERSARIAL_CASES

        kotlin_generator = KotlinCodeGenerator(lexicon)
        kotlin_generator.convert()
        enum_name = "BlueCatbirdMlsFinalizeGroupChangeInputAction"
        self._run_kotlin_enum_fixture(kotlin_generator.enum_classes, enum_name, ADVERSARIAL_CASES)

    def test_invalid_strict_annotation_propagates_in_kotlin_generator(self):
        lexicon = procedure_lexicon()
        annotation = lexicon["defs"]["main"]["input"]["schema"]["properties"]["action"]
        annotation["x-security-strict-decode"] = True

        with self.assertRaisesRegex(ValueError, "only on ref properties"):
            KotlinCodeGenerator(lexicon).convert()


if __name__ == "__main__":
    unittest.main()

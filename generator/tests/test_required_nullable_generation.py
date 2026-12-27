import json
import pathlib
import sys
import unittest


GENERATOR_DIR = pathlib.Path(__file__).resolve().parents[1]
FIXTURE_DIR = pathlib.Path(__file__).resolve().parent / "fixtures"
sys.path.insert(0, str(GENERATOR_DIR))

from kotlin_code_generator import KotlinCodeGenerator


def required_nullable_lexicon():
    return json.loads((FIXTURE_DIR / "required_nullable.json").read_text())


class RequiredNullableGenerationTests(unittest.TestCase):
    def test_kotlin_snapshot_distinguishes_required_nullable_from_optional(self):
        generated = KotlinCodeGenerator(required_nullable_lexicon()).convert()

        for fragment in (
            "val nullableScalar: String?",
            "val nullableCID: CID?",
            "val requiredCount: Long",
            "val optionalNote: String? = null",
        ):
            with self.subTest(fragment=fragment):
                self.assertIn(fragment, generated)

        self.assertNotIn("val nullableScalar: String? = null", generated)
        self.assertNotIn("val nullableCID: CID? = null", generated)


if __name__ == "__main__":
    unittest.main()

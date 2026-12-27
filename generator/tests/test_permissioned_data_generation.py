import pathlib
import sys
import unittest

GENERATOR_DIR = pathlib.Path(__file__).resolve().parents[1]
sys.path.insert(0, str(GENERATOR_DIR))

from kotlin_code_generator import KotlinCodeGenerator

SPACE_LEXICON = {
    "lexicon": 1,
    "id": "com.atproto.simplespace.space",
    "defs": {
        "main": {
            "type": "space",
            "key": "tid",
            "title": "Simple Space",
            "title:lang": {"es": "Espacio sencillo", "ja": "シンプルスペース"},
            "collections": ["app.bsky.feed.post", "app.bsky.graph.list"],
        }
    },
}


class PermissionedDataGenerationTests(unittest.TestCase):
    def test_kotlin_space_primary_type_emits_descriptor(self):
        generated = KotlinCodeGenerator(SPACE_LEXICON).convert()
        self.assertIn("object ComAtprotoSimplespaceSpaceDefs {", generated)
        self.assertIn("val title: String?", generated)
        self.assertIn('nsid = "com.atproto.simplespace.space"', generated)
        self.assertIn('title = "Simple Space"', generated)
        self.assertIn(
            'titleLang = mapOf("es" to "Espacio sencillo", "ja" to "\\u30b7\\u30f3\\u30d7\\u30eb\\u30b9\\u30da\\u30fc\\u30b9")',
            generated,
        )

    def test_space_descriptor_handles_optional_title_and_empty_localizations(self):
        title_only = {
            "lexicon": 1,
            "id": "com.example.titled.space",
            "defs": {
                "main": {
                    "type": "space",
                    "key": "any",
                    "title": "Titled Space",
                    "collections": [],
                }
            },
        }
        untitled = {
            "lexicon": 1,
            "id": "com.example.untitled.space",
            "defs": {
                "main": {
                    "type": "space",
                    "key": "any",
                    "collections": [],
                }
            },
        }

        titled_kotlin = KotlinCodeGenerator(title_only).convert()
        self.assertIn('title = "Titled Space", titleLang = mapOf()', titled_kotlin)
        untitled_kotlin = KotlinCodeGenerator(untitled).convert()
        self.assertIn('title = null, titleLang = mapOf()', untitled_kotlin)


if __name__ == "__main__":
    unittest.main()

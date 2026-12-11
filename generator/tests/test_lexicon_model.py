"""load_lexicons reads the Swift generator's shared lexicon model when one is set."""

import asyncio
import json
import os
import pathlib
import sys
import tempfile
import unittest
from unittest import mock

GENERATOR_DIR = pathlib.Path(__file__).resolve().parents[1]
sys.path.insert(0, str(GENERATOR_DIR))

import lexicon_model  # noqa: E402
import main  # noqa: E402
from cycle_detector import CycleDetector  # noqa: E402


def lexicon(nsid, description):
    return {
        "lexicon": 1,
        "id": nsid,
        "defs": {"main": {"type": "object", "description": description, "properties": {}}},
    }


class LexiconModelTests(unittest.TestCase):
    def setUp(self):
        self.temp = tempfile.TemporaryDirectory()
        self.addCleanup(self.temp.cleanup)
        root = pathlib.Path(self.temp.name)
        self.lexicons = root / "lexicons"
        (self.lexicons / "com" / "example").mkdir(parents=True)
        for name in ("alpha", "beta"):
            (self.lexicons / "com" / "example" / f"{name}.json").write_text(
                json.dumps(lexicon(f"com.example.{name}", "from disk"))
            )
        lexicon_model._cache.clear()
        self.addCleanup(lexicon_model._cache.clear)

    def write_model(self, documents, directory=None):
        path = pathlib.Path(self.temp.name) / "model.json"
        path.write_text(json.dumps({
            "format": "petrel-lexicon-model",
            "version": 1,
            "directories": [{
                "directory": str(directory or self.lexicons),
                "documents": [
                    {"path": f"{self.lexicons}/{nsid}.json", "lexicon": lexicon(nsid, text)}
                    for nsid, text in documents
                ],
            }],
            "emit": [],
            "reference": [],
        }))
        return str(path)

    def load(self, exclude=()):
        return asyncio.run(main.load_lexicons([str(self.lexicons)], exclude, CycleDetector()))

    def test_without_model_reads_disk(self):
        with mock.patch.dict(os.environ, {}, clear=False):
            os.environ.pop(lexicon_model.MODEL_ENV, None)
            loaded = self.load()
        self.assertEqual([lex["id"] for _, lex in loaded], ["com.example.alpha", "com.example.beta"])
        self.assertEqual(loaded[0][1]["defs"]["main"]["description"], "from disk")

    def test_model_replaces_disk_and_keeps_its_order_and_filters(self):
        model = self.write_model([
            ("com.example.beta", "from model"),
            ("com.example.alpha", "from model"),
            ("org.skip.gamma", "excluded"),
        ])
        with mock.patch.dict(os.environ, {lexicon_model.MODEL_ENV: model}):
            loaded = self.load(exclude=("org.skip",))
        self.assertEqual([lex["id"] for _, lex in loaded], ["com.example.beta", "com.example.alpha"])
        self.assertTrue(all(lex["defs"]["main"]["description"] == "from model" for _, lex in loaded))

    def test_each_load_gets_its_own_copy(self):
        model = self.write_model([("com.example.alpha", "from model")])
        with mock.patch.dict(os.environ, {lexicon_model.MODEL_ENV: model}):
            first = self.load()
            first[0][1]["defs"]["main"]["description"] = "changed"
            second = self.load()
        self.assertEqual(second[0][1]["defs"]["main"]["description"], "from model")

    def test_model_without_the_directory_is_refused(self):
        model = self.write_model([("com.example.alpha", "x")], directory=pathlib.Path(self.temp.name) / "other")
        with mock.patch.dict(os.environ, {lexicon_model.MODEL_ENV: model}):
            with self.assertRaisesRegex(ValueError, "has no lexicon directory"):
                self.load()

    def test_wrong_format_is_refused(self):
        path = pathlib.Path(self.temp.name) / "bad.json"
        path.write_text(json.dumps({"format": "something-else"}))
        with mock.patch.dict(os.environ, {lexicon_model.MODEL_ENV: str(path)}):
            with self.assertRaisesRegex(ValueError, "not a Petrel lexicon model"):
                self.load()


if __name__ == "__main__":
    unittest.main()

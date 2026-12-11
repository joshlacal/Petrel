import pathlib
import sys
import unittest

GENERATOR_DIR = pathlib.Path(__file__).resolve().parents[1]
sys.path.insert(0, str(GENERATOR_DIR))

import json_io


class JsonIOTests(unittest.TestCase):
    def test_dumps_compact_matches_minified_lexicon_text(self):
        lexicon = {
            "lexicon": 1,
            "id": "com.example.note",
            "defs": {"main": {"type": "string", "description": "café   <tag> & \"q\" \x01"}},
        }
        self.assertEqual(
            json_io.dumps_compact(lexicon),
            '{"lexicon":1,"id":"com.example.note","defs":{"main":{"type":"string",'
            '"description":"café   <tag> & \\"q\\" \\u0001"}}}',
        )

    def test_loads_accepts_bytes_and_str(self):
        self.assertEqual(json_io.loads(b'{"a":[1,2.5,"\xc3\xa9"]}'), {"a": [1, 2.5, "é"]})
        self.assertEqual(json_io.loads('{"a":true}'), {"a": True})

    def test_loads_keeps_last_duplicate_key(self):
        self.assertEqual(json_io.loads(b'{"a":1,"a":2}'), {"a": 2})

    def test_loads_rejects_input_orjson_rejected(self):
        for payload in (
            b"\xef\xbb\xbf{}",
            b'"\xff"',
            b"NaN",
            b"[Infinity]",
            b"[-Infinity]",
            b"[1e400]",
        ):
            with self.subTest(payload=payload):
                with self.assertRaises(ValueError):
                    json_io.loads(payload)

    def test_dumps_compact_rejects_non_finite_numbers(self):
        with self.assertRaises(ValueError):
            json_io.dumps_compact({"x": float("nan")})

    def test_every_bundled_lexicon_round_trips(self):
        lexicon_dir = GENERATOR_DIR / "lexicons"
        paths = sorted(lexicon_dir.rglob("*.json"))
        self.assertTrue(paths)
        for path in paths:
            with self.subTest(path=str(path.relative_to(lexicon_dir))):
                value = json_io.loads(path.read_bytes())
                self.assertEqual(json_io.loads(json_io.dumps_compact(value)), value)


if __name__ == "__main__":
    unittest.main()

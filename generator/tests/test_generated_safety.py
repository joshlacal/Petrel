"""Determinism of IndirectBox/indirect placement and absence of reachable traps.

* `CycleDetector` must pick the same boxed properties and indirect enums whatever
  `PYTHONHASHSEED` is: set iteration order is hash-seeded, and DFS visit order decides
  which edge of a cycle gets boxed.
* Generated Swift must contain no `fatalError` and no force-unwrapped unknown-key read.
  The `_NewCodableFields._petrelUnknown` case has a sentinel static string instead of a
  trap; that is only sound while no generated encoder encodes that case, which is
  asserted here.
"""

import json
import os
import pathlib
import re
import subprocess
import sys
import textwrap
import unittest


GENERATOR_DIR = pathlib.Path(__file__).resolve().parents[1]
REPO_ROOT = GENERATOR_DIR.parent
TEMPLATES_DIR = GENERATOR_DIR / "templates"
GENERATED_SWIFT = REPO_ROOT / "Sources" / "Petrel" / "Generated"
GENERATED_SWIFT_TREES = (
    REPO_ROOT / "Sources" / "Petrel" / "Generated",
    REPO_ROOT / "Sources" / "PetrelLexicon" / "Generated",
    REPO_ROOT / "Sources" / "PetrelOzone" / "Generated",
    REPO_ROOT / "Tests" / "LexiconFixture" / "Generated",
)
sys.path.insert(0, str(GENERATOR_DIR))

from cycle_detector import CycleDetector  # noqa: E402


_DUMP_SCRIPT = textwrap.dedent(
    """
    import asyncio, json, sys
    sys.path.insert(0, {generator_dir!r})
    from cycle_detector import CycleDetector
    from main import load_lexicons

    cd = CycleDetector()
    asyncio.run(load_lexicons([{lexicons!r}], ["tools.ozone", "internal.bsky"], cd))
    cd.detect_cycles()
    print(json.dumps({{
        "circular": sorted(map(list, cd.circular_properties)),
        "size_boxed": sorted(map(list, cd.size_boxed_properties)),
        "indirect": sorted(cd.indirect_enums),
        "size_indirect": sorted(cd.size_indirect_enums),
    }}))
    """
)


def _cyclic_detector() -> CycleDetector:
    """Several independent struct-only cycles plus union cycles.

    Each struct cycle `A -> B -> ... -> A` can be broken at any member, so the chosen
    edge depends on which node the DFS enters first.
    """
    cd = CycleDetector()
    for i in range(12):
        names = [f"lex.cycle{i}.n{j}" for j in range(4)]
        for j, lex_id in enumerate(names):
            # Each node points at two others, so which neighbour the DFS visits first
            # (set order) decides which cycle edge is reported and boxed.
            cd.add_type(lex_id, "main", {
                "type": "object",
                "properties": {
                    "next": {"type": "ref", "ref": names[(j + 1) % len(names)]},
                    "skip": {"type": "ref", "ref": names[(j + 2) % len(names)]},
                },
            })
        cd.add_type(f"lex.union{i}", "main", {
            "type": "object",
            "properties": {
                "child": {"type": "union", "refs": [f"lex.union{i}", names[0]]},
            },
        })
    return cd


class CycleDetectorDeterminismTests(unittest.TestCase):
    def _run_seed(self, seed: str, script: str) -> str:
        env = os.environ.copy()
        env["PYTHONHASHSEED"] = seed
        proc = subprocess.run(
            [sys.executable, "-c", script],
            cwd=str(REPO_ROOT),
            env=env,
            capture_output=True,
            text=True,
            check=True,
        )
        # load_lexicons prints progress; the JSON dump is the last line.
        return proc.stdout.strip().splitlines()[-1]

    def test_real_lexicons_box_selection_is_seed_independent(self):
        script = _DUMP_SCRIPT.format(
            generator_dir=str(GENERATOR_DIR), lexicons=str(GENERATOR_DIR / "lexicons")
        )
        outputs = {seed: self._run_seed(seed, script) for seed in ("0", "1", "2", "12345")}
        self.assertEqual(len(set(outputs.values())), 1, outputs)
        dump = json.loads(outputs["0"])
        self.assertTrue(dump["indirect"] or dump["circular"], "expected the real corpus to have cycles")

    def test_synthetic_cycles_box_selection_is_seed_independent(self):
        script = textwrap.dedent(
            f"""
            import json, sys
            sys.path.insert(0, {str(GENERATOR_DIR)!r})
            sys.path.insert(0, {str(pathlib.Path(__file__).resolve().parent)!r})
            from test_generated_safety import _cyclic_detector
            cd = _cyclic_detector()
            cd.detect_cycles()
            print(json.dumps([sorted(map(list, cd.circular_properties)), sorted(cd.indirect_enums)]))
            """
        )
        outputs = {seed: self._run_seed(seed, script) for seed in ("0", "1", "2", "3", "4", "5")}
        self.assertEqual(len(set(outputs.values())), 1, outputs)
        circular, indirect = json.loads(outputs["0"])
        # At least one boxed edge per struct cycle; every self-recursive union is indirect.
        self.assertGreaterEqual(len(circular), 12)
        self.assertEqual(len(indirect), 12)

    def test_in_process_result_matches_sorted_traversal(self):
        a = _cyclic_detector()
        a.detect_cycles()
        b = _cyclic_detector()
        # Reverse registration order: the chosen edges must not depend on it either.
        b.type_properties = dict(reversed(list(b.type_properties.items())))
        b.union_variants = dict(reversed(list(b.union_variants.items())))
        b.detect_cycles()
        self.assertEqual(a.circular_properties, b.circular_properties)
        self.assertEqual(a.indirect_enums, b.indirect_enums)


class GeneratedSwiftSafetyTests(unittest.TestCase):
    def _swift_files(self, tree: pathlib.Path = GENERATED_SWIFT):
        return sorted(tree.rglob("*.swift"))

    def test_templates_have_no_fatal_error_or_unknown_key_unwrap(self):
        for path in sorted(TEMPLATES_DIR.glob("*.jinja")):
            text = path.read_text()
            self.assertNotIn("fatalError(", text, path.name)
            self.assertNotIn("_ncUnknownKey!", text, path.name)
            self.assertNotIn("_field!", text, path.name)

    def test_no_reachable_fatal_errors(self):
        encode_unknown = re.compile(r"encode\(field:\s*_NewCodableFields\._petrelUnknown")
        for tree in GENERATED_SWIFT_TREES:
            files = self._swift_files(tree)
            self.assertTrue(files, f"generated Swift tree missing: {tree}")
            for path in files:
                text = path.read_text()
                self.assertFalse("fatalError(" in text, str(path))
                self.assertFalse("_ncUnknownKey!" in text, str(path))
                self.assertFalse("_field!" in text, str(path))
                # The `_petrelUnknown` sentinel static string is safe only while no encoder
                # writes that field.
                self.assertIsNone(encode_unknown.search(text), str(path))


if __name__ == "__main__":
    unittest.main()

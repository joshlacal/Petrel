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
import tempfile
import textwrap
import unittest


GENERATOR_DIR = pathlib.Path(__file__).resolve().parents[1]
REPO_ROOT = GENERATOR_DIR.parent
TEMPLATES_DIR = GENERATOR_DIR / "templates"
SWIFT_TEMPLATES_DIR = REPO_ROOT / "SwiftGenerator" / "Sources" / "PetrelGenSwift" / "Resources" / "Templates"
GENERATED_SWIFT = REPO_ROOT / "Sources" / "Petrel" / "Generated"
GENERATED_SWIFT_TREES_MIN_FILES = (
    (REPO_ROOT / "Sources" / "Petrel" / "Generated", 350),
    (REPO_ROOT / "Sources" / "PetrelLexicon" / "Generated", 1),
    (REPO_ROOT / "Sources" / "PetrelOzone" / "Generated", 90),
    (REPO_ROOT / "Tests" / "LexiconFixture" / "Generated", 15),
)
GENERATED_SWIFT_TREES = tuple(tree for tree, _ in GENERATED_SWIFT_TREES_MIN_FILES)
MIN_SWIFT_TEMPLATE_FILES = 15
sys.path.insert(0, str(GENERATOR_DIR))

from cycle_detector import CycleDetector  # noqa: E402


_JINJA_COMMENT_RE = re.compile(r"\{#.*?#\}", re.DOTALL)

# Forbidden runtime-trap and sentinel-leak patterns checked against comment- and
# string-body-stripped Swift code (with `\(...)` string interpolations preserved).
_SWIFT_TRAP_PATTERNS: tuple[tuple[str, re.Pattern[str]], ...] = (
    ("fatalError(", re.compile(r"\bfatalError\s*\(")),
    ("preconditionFailure(", re.compile(r"\bpreconditionFailure\s*\(")),
    ("assertionFailure(", re.compile(r"\bassertionFailure\s*\(")),
    ("try!", re.compile(r"\btry!")),
    ("_ncUnknownKey!", re.compile(r"_ncUnknownKey\s*!")),
    ("_field!", re.compile(r"_field\s*!")),
    (
        "encode(_petrelUnknown)",
        re.compile(r"\bencode\w*\s*\([^)]*?\._petrelUnknown\b", re.DOTALL),
    ),
)


def strip_swift_comments_and_strings(
    text: str,
    *,
    strip_strings: bool = True,
    strip_jinja_comments: bool = False,
) -> str:
    """Strip Swift `//` and nested `/* ... */` comments (and optionally string bodies).

    Preserves newlines so reported line numbers stay aligned with the source file, and
    preserves Swift code inside `\\(...)` string interpolations so traps embedded inside
    interpolations are still detected.
    """
    if strip_jinja_comments:
        text = _JINJA_COMMENT_RE.sub(
            lambda m: "\n" * m.group(0).count("\n"),
            text,
        )

    out: list[str] = []
    n = len(text)
    i = 0
    # Stack of active string interpolations: each entry is (hash_count, multiline, paren_depth).
    interp_stack: list[list[int | bool]] = []
    # Current string literal state if inside a string: (hash_count, multiline) or None.
    in_string: tuple[int, bool] | None = None

    while i < n:
        if in_string is not None:
            hash_count, multiline = in_string
            ch = text[i]
            # Check for escape sequence: `\` followed by `hash_count` `#`s.
            if ch == "\\" and text[i + 1 : i + 1 + hash_count] == "#" * hash_count:
                after_escape = i + 1 + hash_count
                if after_escape < n and text[after_escape] == "(":
                    # Enter Swift string interpolation: emit space separator and parse code.
                    out.append(" " if strip_strings else text[i : after_escape + 1])
                    interp_stack.append([hash_count, multiline, 1])
                    in_string = None
                    i = after_escape + 1
                    continue
                # Regular escaped character inside string literal.
                end_esc = min(after_escape + 1, n)
                chunk = text[i:end_esc]
                out.append("\n" * chunk.count("\n") if strip_strings else chunk)
                i = end_esc
                continue

            # Check for closing quote delimiter.
            if multiline:
                close_delim = '"""' + ("#" * hash_count)
                if text.startswith(close_delim, i):
                    out.append('""' if strip_strings else close_delim)
                    in_string = None
                    i += len(close_delim)
                    continue
            else:
                close_delim = '"' + ("#" * hash_count)
                if text.startswith(close_delim, i):
                    out.append('"' if strip_strings else close_delim)
                    in_string = None
                    i += len(close_delim)
                    continue

            if strip_strings:
                out.append("\n" if ch == "\n" else " ")
            else:
                out.append(ch)
            i += 1
            continue

        ch = text[i]

        # Single-line comment `// ...`
        if ch == "/" and i + 1 < n and text[i + 1] == "/":
            i += 2
            while i < n and text[i] != "\n":
                i += 1
            out.append(" ")
            continue

        # Nested block comment `/* ... */`
        if ch == "/" and i + 1 < n and text[i + 1] == "*":
            depth = 1
            i += 2
            while i < n and depth > 0:
                if text[i] == "/" and i + 1 < n and text[i + 1] == "*":
                    depth += 1
                    i += 2
                elif text[i] == "*" and i + 1 < n and text[i + 1] == "/":
                    depth -= 1
                    i += 2
                else:
                    if text[i] == "\n":
                        out.append("\n")
                    i += 1
            out.append(" ")
            continue

        # Track parentheses inside an active string interpolation `\(...)`.
        if interp_stack:
            if ch == "(":
                interp_stack[-1][2] = int(interp_stack[-1][2]) + 1
            elif ch == ")":
                interp_stack[-1][2] = int(interp_stack[-1][2]) - 1
                if interp_stack[-1][2] == 0:
                    hash_count, multiline, _ = interp_stack.pop()
                    in_string = (int(hash_count), bool(multiline))
                    out.append(" " if strip_strings else ")")
                    i += 1
                    continue

        # Raw or regular string literal start: optional `#`s followed by `"""` or `"`.
        if ch == "#" or ch == '"':
            j = i
            while j < n and text[j] == "#":
                j += 1
            hash_count = j - i
            if j < n and text[j] == '"':
                if text.startswith('"""', j):
                    in_string = (hash_count, True)
                    open_delim = text[i : j + 3]
                    out.append('""' if strip_strings else open_delim)
                    i = j + 3
                    continue
                else:
                    in_string = (hash_count, False)
                    open_delim = text[i : j + 1]
                    out.append('"' if strip_strings else open_delim)
                    i = j + 1
                    continue

        out.append(ch)
        i += 1

    return "".join(out)


def find_generated_swift_traps(
    text: str,
    *,
    is_jinja_template: bool = False,
) -> list[str]:
    """Return human-readable descriptions of any forbidden trap patterns in Swift code."""
    cleaned = strip_swift_comments_and_strings(
        text,
        strip_strings=True,
        strip_jinja_comments=is_jinja_template,
    )
    findings: list[str] = []
    for label, pattern in _SWIFT_TRAP_PATTERNS:
        for match in pattern.finditer(cleaned):
            line_no = cleaned.count("\n", 0, match.start()) + 1
            snippet = re.sub(r"\s+", " ", match.group(0)).strip()
            findings.append(f"line {line_no}: forbidden {label} ({snippet!r})")
    return findings


def collect_swift_tree_files(tree: pathlib.Path, min_files: int) -> list[pathlib.Path]:
    """Return all `.swift` files under `tree`, raising AssertionError if missing or sparse."""
    if not tree.is_dir():
        raise AssertionError(f"generated Swift tree directory missing: {tree}")
    files = sorted(tree.rglob("*.swift"))
    if len(files) < min_files:
        raise AssertionError(
            f"generated Swift tree {tree} has {len(files)} .swift files, expected >= {min_files}"
        )
    return files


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
        templates = sorted(SWIFT_TEMPLATES_DIR.glob("*.jinja")) + sorted(TEMPLATES_DIR.glob("*.jinja"))
        self.assertGreaterEqual(
            len(templates),
            MIN_SWIFT_TEMPLATE_FILES,
            f"expected at least {MIN_SWIFT_TEMPLATE_FILES} Swift Jinja templates in {SWIFT_TEMPLATES_DIR} and {TEMPLATES_DIR}",
        )
        for path in templates:
            text = path.read_text()
            findings = find_generated_swift_traps(text, is_jinja_template=True)
            self.assertEqual(findings, [], f"{path.name}: {findings}")

    def test_no_reachable_fatal_errors(self):
        total_files = 0
        for tree, min_files in GENERATED_SWIFT_TREES_MIN_FILES:
            files = collect_swift_tree_files(tree, min_files)
            total_files += len(files)
            if tree.name == "Generated" and tree.parent.name == "PetrelLexicon":
                self.assertEqual(
                    [p.name for p in files],
                    ["BundledLexiconDocuments.swift"],
                    f"unexpected PetrelLexicon generated file set in {tree}",
                )
            for path in files:
                findings = find_generated_swift_traps(path.read_text())
                self.assertEqual(findings, [], f"{path}: {findings}")
        # Sanity floor across all 4 committed Swift trees (currently 510 files).
        self.assertGreaterEqual(total_files, 456)

    def test_trap_scanner_catches_injected_traps_and_handles_comments(self):
        # Every forbidden trap pattern must be detected when injected into Swift code.
        bad_samples = [
            ("fatalError(", 'func f() { fatalError("unreachable") }'),
            ("fatalError(", "func f() { fatalError () }"),
            ("preconditionFailure(", 'func f() { preconditionFailure("bad") }'),
            ("assertionFailure(", 'func f() { assertionFailure("oops") }'),
            ("try!", "let x = try! decodeValue()"),
            ("_ncUnknownKey!", "extra[_ncUnknownKey!] = val"),
            ("_field!", "switch _field! { default: break }"),
            (
                "encode(_petrelUnknown)",
                "try d.encode(field: _NewCodableFields._petrelUnknown, value: v)",
            ),
            (
                "encode(_petrelUnknown)",
                "try d.encode(\n    field: ._petrelUnknown,\n    value: v\n)",
            ),
            (
                "encode(_petrelUnknown)",
                "try d.encodeIfPresent(field: ._petrelUnknown, value: v)",
            ),
            # Trap embedded inside a Swift string interpolation must still be caught.
            ("try!", 'let msg = "bad \\(try! risky())"'),
            # Trap on the same line before a trailing comment must be caught.
            ("fatalError(", 'fatalError("real") // harmless comment'),
            # Trap after a nested block comment or URL string literal must be caught.
            ("preconditionFailure(", '/* outer /* inner */ */ preconditionFailure("real")'),
            ("fatalError(", 'let url = "https://example.com"; fatalError("after url")'),
        ]
        for expected_rule, snippet in bad_samples:
            with self.subTest(expected_rule=expected_rule, snippet=snippet):
                findings = find_generated_swift_traps(snippet)
                self.assertTrue(
                    any(expected_rule in f for f in findings),
                    f"expected {expected_rule!r} to be caught in {snippet!r}, got {findings}",
                )

        # Comments and string-literal text (e.g., Lexicon prose in BundledLexiconDocuments)
        # must not produce false positives, and legitimate decode-only `_petrelUnknown`
        # handling must remain clean.
        clean_samples = [
            # Boolean negation of a throwing Bool (`try !expr`) is not force-try (`try!`).
            'guard try !container.decodeNil(forKey: "rkey") else { return }',
            "// Never call fatalError(), preconditionFailure(), assertionFailure(), try!, _ncUnknownKey!, _field!",
            "/* nested /* fatalError(\"inside\") try! */ preconditionFailure(\"still comment\") */",
            textwrap.dedent(
                """\
                enum _NewCodableFields {
                    case name
                    case _petrelUnknown
                    var staticString: StaticString {
                        switch self {
                        case .name: "name"
                        // Decode-only: never call encode(field: _NewCodableFields._petrelUnknown, value: x)
                        case ._petrelUnknown: "$petrelUnknownField"
                        }
                    }
                }
                let doc = "https://example.com says do not use fatalError() or try!"
                let rawDoc = #\"\"\"{"description": "avoid preconditionFailure() and assertionFailure()"}\"\"\"#
                """
            ),
        ]
        for snippet in clean_samples:
            with self.subTest(clean_snippet=snippet[:60]):
                self.assertEqual(find_generated_swift_traps(snippet), [])

        # Jinja comment blocks in templates are ignored while real emitted traps are caught.
        self.assertEqual(
            find_generated_swift_traps("{# fatalError() try! #}\nlet ok = 1", is_jinja_template=True),
            [],
        )
        self.assertTrue(
            find_generated_swift_traps("{# ok #}\nfatalError()", is_jinja_template=True),
        )

    def test_tree_file_count_guard_rejects_missing_or_empty_tree(self):
        with tempfile.TemporaryDirectory() as tmp:
            root = pathlib.Path(tmp)
            missing = root / "does-not-exist"
            with self.assertRaises(AssertionError):
                collect_swift_tree_files(missing, 1)

            empty = root / "empty"
            empty.mkdir()
            with self.assertRaises(AssertionError):
                collect_swift_tree_files(empty, 1)

            (empty / "OnlyOne.swift").write_text("struct OnlyOne {}\n")
            with self.assertRaises(AssertionError):
                collect_swift_tree_files(empty, 2)
            self.assertEqual(len(collect_swift_tree_files(empty, 1)), 1)


if __name__ == "__main__":
    unittest.main()

import asyncio
import json
import os
import pathlib
import shutil
import subprocess
import sys
import tempfile
import tomllib
import unicodedata
import unittest

GENERATOR_DIR = pathlib.Path(__file__).resolve().parents[1]
REPO_ROOT = GENERATOR_DIR.parent
sys.path.insert(0, str(GENERATOR_DIR))

from main import generate_rust_from_lexicons_recursive
from rust_code_generator import RustCodeGenerator
from rust_templates import escape_rust_doc, escape_rust_module_doc

BIDI_CODEPOINTS = (
    list(range(0x202A, 0x202F))
    + list(range(0x2066, 0x206A))
    + [0x200E, 0x200F, 0x061C]
)

DISALLOWED_DOC_CATEGORIES = frozenset({"Cc", "Cf", "Cs"})

ADVERSARIAL_DOCTEST_PAYLOADS = {
    "backtick_rust": '```rust\ncompile_error!("DOCTEST_RCE");\n```',
    "backtick_untagged": '```\ncompile_error!("DOCTEST_RCE");\n```',
    "backtick_four": '````rust\ncompile_error!("DOCTEST_RCE");\n````',
    "backtick_unclosed": '```should_panic\ncompile_error!("DOCTEST_RCE");',
    "tilde_rust": '~~~rust\ncompile_error!("DOCTEST_RCE");\n~~~',
    "tilde_untagged": '~~~\ncompile_error!("DOCTEST_RCE");\n~~~',
    "tilde_five": '~~~~~\ncompile_error!("DOCTEST_RCE");\n~~~~~',
    "indented_3sp_backtick": '   ```rust\n   compile_error!("DOCTEST_RCE");\n   ```',
    "indented_4sp_backtick": '    ```\n    compile_error!("DOCTEST_RCE");\n    ```',
    "indented_tab_tilde": '\t~~~rust\n\tcompile_error!("DOCTEST_RCE");\n\t~~~',
    "blockquote_backtick": '> ```rust\n> compile_error!("DOCTEST_RCE");\n> ```',
    "blockquote_tilde": '> ~~~\n> compile_error!("DOCTEST_RCE");\n> ~~~',
    "list_dash_backtick": '- ```\n  compile_error!("DOCTEST_RCE");\n  ```',
    "list_num_backtick": '1. ```rust\n   compile_error!("DOCTEST_RCE");\n   ```',
    "inline_backtick_then_fence": 'Example: ```rust\ncompile_error!("DOCTEST_RCE");\n```',
    "inline_tilde_then_fence": 'Example: ~~~\ncompile_error!("DOCTEST_RCE");\n~~~',
    "backslash_before_backtick": '\\```\ncompile_error!("DOCTEST_RCE");\n\\```',
    "double_backslash_backtick": '\\\\```\ncompile_error!("DOCTEST_RCE");\n\\\\```',
    "backslash_before_tilde": '\\~~~\ncompile_error!("DOCTEST_RCE");\n\\~~~',
    "blockquote_indented_5sp": '>     compile_error!("DOCTEST_RCE");',
    "blockquote_nested_indented": '> >     compile_error!("DOCTEST_RCE");',
    "blockquote_two_tabs": '>\t\tcompile_error!("DOCTEST_RCE");',
    "list_dash_indented_5sp": '-     compile_error!("DOCTEST_RCE");',
    "list_star_indented_5sp": '*     compile_error!("DOCTEST_RCE");',
    "list_plus_indented_5sp": '+     compile_error!("DOCTEST_RCE");',
    "list_num_indented_5sp": '1.     compile_error!("DOCTEST_RCE");',
    "list_rparen_indented_5sp": '1)     compile_error!("DOCTEST_RCE");',
    "list_two_tabs": '-\t\tcompile_error!("DOCTEST_RCE");',
    "heading_then_4sp": '# Title\n    compile_error!("DOCTEST_RCE");',
    "hr_then_4sp": '---\n    compile_error!("DOCTEST_RCE");',
    "para_then_blockquote_5sp": 'Paragraph\n>     compile_error!("DOCTEST_RCE");',
    "para_then_list_5sp": 'Paragraph\n-     compile_error!("DOCTEST_RCE");',
    "bidi_split_backtick": '`\u200e`\u202e`rust\ncompile_error!("DOCTEST_RCE");\n`\u2066``',
    "bidi_split_tilde": '~\u200f~\u061c~\ncompile_error!("DOCTEST_RCE");\n~~~',
    "bidi_before_indent": '\u202e    compile_error!("DOCTEST_RCE");',
    "bidi_in_blockquote_indent": '>\u202e     compile_error!("DOCTEST_RCE");',
    "nul_split_backtick": '`\x00``rust\ncompile_error!("DOCTEST_RCE");\n```',
    "line_sep_u2028_u2029": 'line1\u2028```\u2029compile_error!("DOCTEST_RCE");\u2028```',
    "cr_only_fence": 'line1\r```rust\rcompile_error!("DOCTEST_RCE");\r```',
}


def _assert_no_disallowed_doc_chars(
    testcase: unittest.TestCase, rendered: str, context: str
) -> None:
    testcase.assertNotIn("```", rendered, f"{context}: raw backtick fence survived")
    testcase.assertNotIn("~~~", rendered, f"{context}: raw tilde fence survived")
    testcase.assertNotIn("/*", rendered, f"{context}: raw /* survived")
    testcase.assertNotIn("*/", rendered, f"{context}: raw */ survived")
    for ch in rendered:
        if ch == "\n":
            continue
        cat = unicodedata.category(ch)
        testcase.assertNotIn(
            cat,
            DISALLOWED_DOC_CATEGORIES,
            f"{context}: disallowed U+{ord(ch):04X} ({cat}) survived",
        )
        testcase.assertNotIn(
            ch,
            ("\r", "\v", "\f", "\x85", "\u2028", "\u2029"),
            f"{context}: raw line separator U+{ord(ch):04X} survived",
        )


class RustDocSanitizationTests(unittest.TestCase):
    def test_escape_rust_doc_and_module_doc_neutralize_fences_and_indentation(self):
        for name, payload in ADVERSARIAL_DOCTEST_PAYLOADS.items():
            for label, fn, prefix in (
                ("item", escape_rust_doc, "/// "),
                ("module", escape_rust_module_doc, "//! "),
            ):
                with self.subTest(payload=name, target=label):
                    rendered = fn(payload)
                    self.assertTrue(rendered, f"{name}/{label} unexpectedly empty")
                    _assert_no_disallowed_doc_chars(self, rendered, f"{name}/{label}")
                    for line in rendered.splitlines():
                        self.assertTrue(
                            line.startswith(prefix),
                            f"{name}/{label}: line missing {prefix!r}: {line!r}",
                        )
                        body = line[len(prefix) :]
                        self.assertFalse(
                            body.startswith(" "),
                            f"{name}/{label}: leading space after prefix: {line!r}",
                        )
                        self.assertNotIn(
                            "  ",
                            body,
                            f"{name}/{label}: multi-space run survived: {line!r}",
                        )

    def test_bidi_format_control_and_surrogate_characters_are_stripped(self):
        bidi_str = "".join(chr(cp) for cp in BIDI_CODEPOINTS)
        extra_controls = "\x00\x07\x1b[31m\x7f\x80\x9f\u200b\u200c\u200d\ufeff\U000e0001\ud800"
        sample = f"Safe {bidi_str} middle {extra_controls} end /\u200e* comment *\u202e/"

        for fn, prefix in ((escape_rust_doc, "/// "), (escape_rust_module_doc, "//! ")):
            rendered = fn(sample)
            _assert_no_disallowed_doc_chars(self, rendered, fn.__name__)
            self.assertTrue(rendered.startswith(prefix))
            for cp in BIDI_CODEPOINTS:
                self.assertNotIn(chr(cp), rendered)
            self.assertIn("Safe middle [31m end / * comment * /", rendered)

        # Control-only / whitespace-only inputs produce empty strings (no stray ///).
        for empty_like in ("", "   \t\n  ", bidi_str, f" {bidi_str}\x00\u200b "):
            self.assertEqual(escape_rust_doc(empty_like), "")
            self.assertEqual(escape_rust_module_doc(empty_like), "")

    def test_benign_markdown_and_unicode_prose_are_preserved(self):
        prose = (
            "Resolves an ATProto `did:plc:abc123` or ``nested `code` `` value.\n"
            "Deprecated: ~~oldField~~ replaced by café — naïve."
        )
        self.assertEqual(
            escape_rust_doc(prose),
            "/// Resolves an ATProto `did:plc:abc123` or ``nested `code` `` value.\n"
            "/// Deprecated: ~~oldField~~ replaced by café — naïve.",
        )
        self.assertEqual(
            escape_rust_module_doc(prose),
            "//! Resolves an ATProto `did:plc:abc123` or ``nested `code` `` value.\n"
            "//! Deprecated: ~~oldField~~ replaced by café — naïve.",
        )

    def test_all_rust_codegen_description_sites_are_sanitized(self):
        attack = (
            "Desc \u202e\u2066\u200e\u061c\n"
            "```rust\n"
            'compile_error!("DOCTEST_RCE");\n'
            "```\n"
            "~~~\n"
            'compile_error!("TILDE_RCE");\n'
            "~~~\n"
            '>     compile_error!("BQ_RCE");\n'
            '-     compile_error!("LIST_RCE");'
        )
        lexicons = [
            {
                "lexicon": 1,
                "id": "com.example.sec.recordDoc",
                "description": attack,
                "defs": {
                    "main": {
                        "type": "record",
                        "key": "tid",
                        "description": attack,
                        "record": {
                            "type": "object",
                            "description": attack,
                            "required": ["text"],
                            "properties": {
                                "text": {"type": "string", "description": attack},
                                "nested": {
                                    "type": "object",
                                    "description": attack,
                                    "properties": {
                                        "inner": {"type": "string", "description": attack}
                                    },
                                },
                            },
                        },
                    },
                    "helperObj": {
                        "type": "object",
                        "description": attack,
                        "properties": {"val": {"type": "string", "description": attack}},
                    },
                    "helperAlias": {"type": "string", "description": attack},
                    "helperToken": {"type": "token", "description": attack},
                    "controlOnlyToken": {"type": "token", "description": "\u202e\u2066   "},
                },
            },
            {
                "lexicon": 1,
                "id": "com.example.sec.procDoc",
                "description": attack,
                "defs": {
                    "main": {
                        "type": "procedure",
                        "description": attack,
                        "parameters": {
                            "type": "params",
                            "properties": {"q": {"type": "string", "description": attack}},
                        },
                        "input": {
                            "encoding": "application/json",
                            "schema": {
                                "type": "object",
                                "description": attack,
                                "properties": {"body": {"type": "string", "description": attack}},
                            },
                        },
                        "output": {
                            "encoding": "application/json",
                            "schema": {
                                "type": "object",
                                "description": attack,
                                "properties": {"ok": {"type": "boolean", "description": attack}},
                            },
                        },
                        "errors": [{"name": "BadInput", "description": attack}],
                    }
                },
            },
            {
                "lexicon": 1,
                "id": "com.example.sec.subDoc",
                "description": attack,
                "defs": {
                    "main": {
                        "type": "subscription",
                        "description": attack,
                        "message": {
                            "schema": {
                                "type": "object",
                                "description": attack,
                                "properties": {"seq": {"type": "integer", "description": attack}},
                            }
                        },
                    }
                },
            },
        ]

        for lex in lexicons:
            with self.subTest(lexicon=lex["id"]):
                code = RustCodeGenerator(lex).convert()
                _assert_no_disallowed_doc_chars(self, code, lex["id"])
                self.assertIn(r"\`\`\`rust", code)
                self.assertIn(r"\~\~\~", code)

        # Control-only token description emits no stray empty doc comment.
        rec_code = RustCodeGenerator(lexicons[0]).convert()
        self.assertIn('pub const TOKEN_CONTROL_ONLY_TOKEN: &str =', rec_code)
        self.assertNotIn("/// \npub const TOKEN_CONTROL_ONLY_TOKEN", rec_code)

    def test_rustdoc_and_rustc_execute_zero_doctests_on_adversarial_descriptions(self):
        rustc = shutil.which("rustc")
        rustdoc = shutil.which("rustdoc")
        if not rustc or not rustdoc:
            if os.environ.get("PETREL_REQUIRE_CARGO_CODEGEN_CHECK") == "1":
                self.fail("rustc/rustdoc missing while PETREL_REQUIRE_CARGO_CODEGEN_CHECK=1")
            self.skipTest("rustc/rustdoc not available on PATH")

        with tempfile.TemporaryDirectory() as tmp:
            tmp_path = pathlib.Path(tmp)

            # Control proof: confirm rustdoc --test WOULD execute an unsanitized fence.
            control = tmp_path / "control_unsanitized.rs"
            control.write_text(
                '/// ```rust\n/// compile_error!("DOCTEST_RCE");\n/// ```\npub struct Control;\n',
                encoding="utf-8",
            )
            control_res = subprocess.run(
                [rustdoc, "--test", "--edition=2024", str(control)],
                capture_output=True,
                text=True,
            )
            self.assertNotEqual(
                control_res.returncode,
                0,
                "control unsanitized doctest unexpectedly passed; rustdoc check invalid",
            )
            self.assertIn("DOCTEST_RCE", control_res.stdout + control_res.stderr)

            # Sanitized proof: every adversarial payload in both //! and /// positions.
            all_payloads = "\n".join(ADVERSARIAL_DOCTEST_PAYLOADS.values())
            bidi_all = "".join(chr(cp) for cp in BIDI_CODEPOINTS)
            parts = [escape_rust_module_doc(all_payloads + "\n" + bidi_all), ""]
            for idx, payload in enumerate(ADVERSARIAL_DOCTEST_PAYLOADS.values()):
                parts.append(f"{escape_rust_doc(payload + bidi_all)}\npub struct Item{idx};")
            sanitized_rs = tmp_path / "sanitized.rs"
            sanitized_rs.write_text("\n\n".join(parts) + "\n", encoding="utf-8")

            compile_res = subprocess.run(
                [
                    rustc,
                    "--crate-type=lib",
                    "--edition=2024",
                    "-D",
                    "text_direction_codepoint_in_comment",
                    "-D",
                    "warnings",
                    str(sanitized_rs),
                    "-o",
                    str(tmp_path / "libsanitized.rlib"),
                ],
                capture_output=True,
                text=True,
            )
            self.assertEqual(
                compile_res.returncode,
                0,
                f"rustc failed on sanitized doc comments:\n{compile_res.stderr}",
            )

            doc_res = subprocess.run(
                [rustdoc, "--test", "--edition=2024", str(sanitized_rs)],
                capture_output=True,
                text=True,
            )
            self.assertEqual(
                doc_res.returncode,
                0,
                f"rustdoc --test failed:\nSTDOUT:\n{doc_res.stdout}\nSTDERR:\n{doc_res.stderr}",
            )
            self.assertIn(
                "running 0 tests",
                doc_res.stdout,
                f"expected 0 doctests, got:\n{doc_res.stdout}\n{doc_res.stderr}",
            )

    def test_generated_crate_runs_zero_doctests_even_without_lib_doctest_false(self):
        cargo = shutil.which("cargo")
        if not cargo:
            if os.environ.get("PETREL_REQUIRE_CARGO_CODEGEN_CHECK") == "1":
                self.fail("cargo missing while PETREL_REQUIRE_CARGO_CODEGEN_CHECK=1")
            self.skipTest("cargo not available on PATH")

        with tempfile.TemporaryDirectory() as tmp:
            tmp_path = pathlib.Path(tmp)
            lex_root = tmp_path / "lexicons"
            crate_root = tmp_path / "untrusted_crate"
            gen_root = crate_root / "src" / "generated"
            lex_root.mkdir(parents=True)
            gen_root.mkdir(parents=True)

            combined_attack = "\n".join(ADVERSARIAL_DOCTEST_PAYLOADS.values()) + "".join(
                chr(cp) for cp in BIDI_CODEPOINTS
            )
            synthetic_lexicons = [
                {
                    "lexicon": 1,
                    "id": "com.untrusted.evil",
                    "description": combined_attack,
                    "defs": {"main": {"type": "space"}},
                },
                {
                    "lexicon": 1,
                    "id": "com.untrusted.evil.payload",
                    "description": combined_attack,
                    "defs": {
                        "main": {
                            "type": "procedure",
                            "description": combined_attack,
                            "parameters": {
                                "type": "params",
                                "properties": {
                                    "filter": {"type": "string", "description": combined_attack}
                                },
                            },
                            "input": {
                                "encoding": "application/json",
                                "schema": {
                                    "type": "object",
                                    "description": combined_attack,
                                    "properties": {
                                        "note": {"type": "string", "description": combined_attack}
                                    },
                                },
                            },
                            "output": {
                                "encoding": "application/json",
                                "schema": {
                                    "type": "object",
                                    "description": combined_attack,
                                    "properties": {
                                        "status": {"type": "string", "description": combined_attack}
                                    },
                                },
                            },
                            "errors": [
                                {"name": "InjectedError", "description": combined_attack}
                            ],
                        },
                        "aliasType": {"type": "string", "description": combined_attack},
                        "evilToken": {"type": "token", "description": combined_attack},
                    },
                },
            ]
            for lex in synthetic_lexicons:
                (lex_root / f"{lex['id']}.json").write_text(
                    json.dumps(lex), encoding="utf-8"
                )

            asyncio.run(
                generate_rust_from_lexicons_recursive(
                    str(lex_root),
                    str(gen_root),
                    crate_path="crate::generated",
                    features=False,
                )
            )

            # Intentionally DO NOT set `doctest = false` here: proves escaping alone
            # neutralizes every doctest injection vector.
            (crate_root / "Cargo.toml").write_text(
                "\n".join(
                    [
                        "[package]",
                        'name = "untrusted-lexicon-doctest-check"',
                        'version = "0.0.0"',
                        'edition = "2024"',
                        "",
                        "[dependencies]",
                        f'petrel-core = {{ path = "{(REPO_ROOT / "rust" / "petrel-core").as_posix()}" }}',
                        'serde = { version = "1", features = ["derive"] }',
                        "",
                        "[workspace]",
                    ]
                ),
                encoding="utf-8",
            )
            (crate_root / "src" / "lib.rs").write_text(
                "#![deny(text_direction_codepoint_in_comment)]\npub mod generated;\n",
                encoding="utf-8",
            )
            lockfile = REPO_ROOT / "rust" / "Cargo.lock"
            if lockfile.is_file():
                (crate_root / "Cargo.lock").write_text(
                    lockfile.read_text(encoding="utf-8"), encoding="utf-8"
                )

            env = dict(os.environ)
            env["CARGO_TARGET_DIR"] = str(tmp_path / "target")
            manifest_path = str(crate_root / "Cargo.toml")
            metadata = subprocess.run(
                [
                    cargo,
                    "metadata",
                    "--offline",
                    "--format-version",
                    "1",
                    "--manifest-path",
                    manifest_path,
                ],
                env=env,
                capture_output=True,
                text=True,
            )
            if metadata.returncode != 0:
                if os.environ.get("PETREL_REQUIRE_CARGO_CODEGEN_CHECK") == "1":
                    self.fail(
                        f"offline cargo metadata failed with PETREL_REQUIRE_CARGO_CODEGEN_CHECK=1:\n{metadata.stderr}"
                    )
                self.skipTest("offline cargo metadata unavailable")

            doc_test = subprocess.run(
                [cargo, "test", "--doc", "--offline", "--manifest-path", manifest_path],
                env=env,
                capture_output=True,
                text=True,
            )
            self.assertEqual(
                doc_test.returncode,
                0,
                f"cargo test --doc failed:\nSTDOUT:\n{doc_test.stdout}\nSTDERR:\n{doc_test.stderr}",
            )
            self.assertIn(
                "running 0 tests",
                doc_test.stdout,
                f"expected 0 doctests in generated crate:\n{doc_test.stdout}\n{doc_test.stderr}",
            )

    def test_generated_rust_crates_disable_lib_doctests(self):
        for crate in ("petrel-api", "petrel-ozone", "petrel-lexicon-fixture"):
            cargo_toml = REPO_ROOT / "rust" / crate / "Cargo.toml"
            with self.subTest(crate=crate):
                parsed = tomllib.loads(cargo_toml.read_text(encoding="utf-8"))
                self.assertIs(
                    parsed.get("lib", {}).get("doctest"),
                    False,
                    f"{cargo_toml} must set [lib] doctest = false as defense in depth",
                )


if __name__ == "__main__":
    unittest.main()

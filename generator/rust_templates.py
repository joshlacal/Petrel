"""
Rust template manager - loads and manages Jinja2 templates for Rust code generation.
"""
from __future__ import annotations

import os
import re
import unicodedata
from jinja2 import Environment, FileSystemLoader

from rust_enum_generator import rust_string_literal
from rust_type_converter import rust_pascal_case, rust_snake_case, sanitize_rust_ident

# Unicode control (Cc), format (Cf — includes BiDi overrides/isolates/marks
# U+202A..U+202E, U+2066..U+2069, U+200E, U+200F, U+061C, zero-width/BOM/tag
# controls), and lone surrogate (Cs) categories are stripped from doc comments.
_DISALLOWED_DOC_CATEGORIES = frozenset({"Cc", "Cf", "Cs"})
_BACKTICK_FENCE_RE = re.compile(r"`{3,}")
_TILDE_FENCE_RE = re.compile(r"~{3,}")
_MULTI_SPACE_RE = re.compile(r" {2,}")


def _sanitize_rust_doc_lines(text: str) -> list[str]:
    """Sanitize untrusted Lexicon description text into safe Rust doc lines.

    Neutralizes every CommonMark construct that `rustdoc --test` extracts as an
    executable doctest:
    - Fenced code blocks: runs of 3+ backticks (`` ``` ``) or 3+ tildes (`` ~~~ ``)
      anywhere on a line (line-start, indented, inside blockquotes/lists, or inline).
    - Indented code blocks: tabs become spaces, leading/trailing whitespace is
      stripped, and consecutive ASCII spaces are collapsed to a single space so
      neither root lines nor blockquote/list items (e.g. ``>     code``,
      ``-     code``, ``1.     code``) can introduce 4-space indentation.
    - Unicode control/format/BiDi/surrogate characters (Cc/Cf/Cs) are stripped
      before delimiter escaping so invisible codepoints cannot split `` ``` ``,
      `` ~~~ ``, `` /* ``, `` */ ``, or smuggle Trojan Source overrides.
    """
    if not text:
        return []
    sanitized: list[str] = []
    for raw_line in text.splitlines():
        line = raw_line.replace("\t", " ")
        line = "".join(
            ch for ch in line if unicodedata.category(ch) not in _DISALLOWED_DOC_CATEGORIES
        )
        line = line.replace("*/", "* /").replace("/*", "/ *")
        line = _MULTI_SPACE_RE.sub(" ", line).strip()
        if not line:
            continue
        line = _BACKTICK_FENCE_RE.sub(lambda m: r"\`" * len(m.group(0)), line)
        line = _TILDE_FENCE_RE.sub(lambda m: r"\~" * len(m.group(0)), line)
        sanitized.append(line)
    return sanitized


def escape_rust_doc(text: str) -> str:
    """Format arbitrary text as Rust `///` doc-comment lines."""
    lines = _sanitize_rust_doc_lines(text)
    return "\n".join(f"/// {line}" for line in lines)


def escape_rust_module_doc(text: str) -> str:
    """Format arbitrary text as Rust `//!` inner module doc-comment lines."""
    lines = _sanitize_rust_doc_lines(text)
    return "\n".join(f"//! {line}" for line in lines)


def escape_rust_str_literal(value: str) -> str:
    """Escape text as a Rust double-quoted string literal."""
    return rust_string_literal(value)


class RustTemplateManager:
    """Manages Jinja2 templates for deterministic Rust code generation."""

    def __init__(self) -> None:
        template_dir = os.path.join(os.path.dirname(__file__), "templates", "rust")
        self.env = Environment(
            loader=FileSystemLoader(template_dir),
            autoescape=False,
            trim_blocks=True,
            lstrip_blocks=True,
        )
        self.env.filters["snake_case"] = rust_snake_case
        self.env.filters["pascal_case"] = rust_pascal_case
        self.env.filters["rust_ident"] = sanitize_rust_ident
        self.env.filters["escape_doc"] = escape_rust_doc
        self.env.filters["escape_module_doc"] = escape_rust_module_doc
        self.env.filters["escape_str_literal"] = escape_rust_str_literal

        self.module_template = self.env.get_template("module.rs.jinja")
        self.struct_template = self.env.get_template("struct.rs.jinja")
        self.parameters_template = self.env.get_template("parameters.rs.jinja")
        self.errors_template = self.env.get_template("errors.rs.jinja")
        self.endpoint_template = self.env.get_template("endpoint.rs.jinja")
        self.subscription_template = self.env.get_template("subscription.rs.jinja")
        self.space_template = self.env.get_template("space.rs.jinja")
        self.type_alias_template = self.env.get_template("type_alias.rs.jinja")
        self.strict_input_wrapper_template = self.env.get_template(
            "strict_input_wrapper.rs.jinja"
        )
        self.strict_ref_helper_template = self.env.get_template("strict_ref_helper.rs.jinja")

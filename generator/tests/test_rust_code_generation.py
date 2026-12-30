import hashlib
import json
import os
import re
import pathlib
import shutil
import sys
import tomllib
import unittest

GENERATOR_DIR = pathlib.Path(__file__).resolve().parents[1]
FIXTURE_DIR = pathlib.Path(__file__).resolve().parent / "fixtures"
REPO_ROOT = GENERATOR_DIR.parent
sys.path.insert(0, str(GENERATOR_DIR))

from cycle_detector import CycleDetector
from main import compute_rust_namespace_features
from rust_code_generator import RustCodeGenerator


class RustCodeGenerationTests(unittest.TestCase):
    def test_record_query_procedure_and_xrpc_traits(self):
        record_lex = {
            "lexicon": 1,
            "id": "app.bsky.feed.post",
            "defs": {
                "main": {
                    "type": "record",
                    "key": "tid",
                    "record": {
                        "type": "object",
                        "required": ["text", "createdAt"],
                        "properties": {
                            "text": {"type": "string"},
                            "createdAt": {"type": "string", "format": "datetime"},
                            "reply": {"type": "ref", "ref": "#replyRef"},
                        },
                    },
                },
                "replyRef": {
                    "type": "object",
                    "required": ["root"],
                    "properties": {
                        "root": {"type": "string", "format": "cid"},
                    },
                },
            },
        }
        code = RustCodeGenerator(record_lex).convert()
        self.assertIn("pub struct Post {", code)
        self.assertIn("impl petrel_core::Collection for Post", code)
        self.assertIn('const KEY: petrel_core::RecordKeyType = petrel_core::RecordKeyType::Tid;', code)
        self.assertIn('petrel_core::ObjectWriter::with_type("app.bsky.feed.post")', code)
        self.assertIn("pub extra_data: Option<std::collections::BTreeMap<String, petrel_core::Value>>,", code)
        self.assertIn("pub struct ReplyRef {", code)
        self.assertIn("petrel_core::ObjectWriter::new()", code)
        self.assertNotIn("#[derive(Serialize", code)
        self.assertNotIn("serde(flatten)", code)

    def test_query_defaults_errors_and_binary_or_schemaless_bodies(self):
        query_lex = {
            "lexicon": 1,
            "id": "com.example.getFeed",
            "defs": {
                "main": {
                    "type": "query",
                    "parameters": {
                        "type": "params",
                        "required": ["actor"],
                        "properties": {
                            "actor": {"type": "string", "format": "at-identifier"},
                            "limit": {"type": "integer", "default": 50},
                            "cursor": {"type": "string"},
                        },
                    },
                    "output": {
                        "encoding": "application/json",
                        "schema": {
                            "type": "object",
                            "required": ["items"],
                            "properties": {
                                "items": {"type": "array", "items": {"type": "string"}},
                                "cursor": {"type": "string"},
                            },
                        },
                    },
                    "errors": [{"name": "NotFound"}, {"name": "BlockedActor"}],
                }
            },
        }
        code = RustCodeGenerator(query_lex).convert()
        self.assertIn("impl petrel_core::XrpcRequest for GetFeed", code)
        self.assertIn("pub limit: i64,", code)
        self.assertIn("limit: 50,", code)
        self.assertIn("pub fn new(actor: petrel_core::AtIdentifier) -> Self", code)
        self.assertIn('petrel_core::xrpc::push_param(out, "limit", &self.limit);', code)
        self.assertIn("impl petrel_core::DeclaredXrpcError for Error", code)
        self.assertIn("petrel_core::DeclaredXrpcError::wire_name(self)", code)
        self.assertIn("impl std::error::Error for Error {}", code)
        # XRPC Output must NOT have extra_data
        output_section = code[code.index("pub struct Output"):code.index("pub enum Error")]
        self.assertNotIn("extra_data", output_section)

        # Schemaless JSON output (labyrinthRelay) -> petrel_core::Bytes
        relay_lex = {
            "lexicon": 1,
            "id": "blue.catbird.labyrinth.labyrinthRelay",
            "defs": {
                "main": {
                    "type": "procedure",
                    "input": {"encoding": "application/json"},
                    "output": {"encoding": "application/json"},
                }
            },
        }
        relay_code = RustCodeGenerator(relay_lex).convert()
        self.assertIn("type Input = petrel_core::Bytes;", relay_code)
        self.assertIn("type Output = petrel_core::Bytes;", relay_code)

    def test_input_is_strict_and_required_nullable_uses_required_nullable_methods(self):
        lex = json.loads((FIXTURE_DIR / "required_nullable.json").read_text(encoding="utf-8"))
        code = RustCodeGenerator(lex).convert()
        self.assertIn("pub nullable_scalar: Option<String>,", code)
        self.assertIn('writer.required_nullable("nullableScalar", &self.nullable_scalar)?;', code)
        self.assertIn('nullable_scalar: reader.required_nullable("nullableScalar")?,', code)

        proc = {
            "lexicon": 1,
            "id": "com.example.submit",
            "defs": {
                "main": {
                    "type": "procedure",
                    "input": {
                        "encoding": "application/json",
                        "schema": {
                            "type": "object",
                            "properties": {"note": {"type": "string"}},
                        },
                    },
                }
            },
        }
        proc_code = RustCodeGenerator(proc).convert()
        # The input reads its fields with a strict reader, and has no lenient
        # entry point at all.
        self.assertIn('note: reader.optional("note")?,', proc_code)
        self.assertEqual(
            self._from_value_readers(proc_code, "Input"),
            {"from_value": "new_strict"},
        )

    def test_strict_input_rejects_a_malformed_optional_nullable_field(self):
        # A compare-and-swap field such as putRecord's swapRecord is optional
        # and nullable. Reading it leniently would turn a malformed value into
        # "absent" and skip the check the caller asked for.
        proc = {
            "lexicon": 1,
            "id": "com.example.put",
            "defs": {
                "main": {
                    "type": "procedure",
                    "input": {
                        "encoding": "application/json",
                        "schema": {
                            "type": "object",
                            "nullable": ["swap"],
                            "properties": {"swap": {"type": "string", "format": "cid"}},
                        },
                    },
                }
            },
        }
        code = RustCodeGenerator(proc).convert()
        self.assertIn('swap: reader.optional_nullable("swap")?,', code)
        self.assertEqual(
            self._from_value_readers(code, "Input"),
            {"from_value": "new_strict"},
        )

    @staticmethod
    def _from_value_readers(code, type_name):
        """Maps each `FromValue` method of a struct to the reader it opens."""
        impl = re.search(
            rf"impl petrel_core::FromValue for {type_name} \{{\n(.*?)\n\}}\n",
            code,
            re.S,
        )
        assert impl, f"no FromValue impl for {type_name}"
        return dict(
            re.findall(
                r"fn (from_value\w*)\(.*?ObjectReader::(\w+)\(value\)",
                impl.group(1),
                re.S,
            )
        )

    def test_objects_nested_in_an_input_decode_strictly(self):
        # A def that an input refers to is also used by records and outputs,
        # so it carries both entry points over one field-reading body. The
        # strict one is what a strict reader calls for a nested value, which
        # is how an input stays strict all the way down.
        lex = {
            "lexicon": 1,
            "id": "com.example.nested",
            "defs": {
                "main": {
                    "type": "procedure",
                    "input": {
                        "encoding": "application/json",
                        "schema": {
                            "type": "object",
                            "required": ["status"],
                            "properties": {
                                "status": {"type": "ref", "ref": "#statusAttr"},
                                "inline": {
                                    "type": "object",
                                    "properties": {"note": {"type": "string"}},
                                },
                            },
                        },
                    },
                    "output": {
                        "encoding": "application/json",
                        "schema": {
                            "type": "object",
                            "properties": {"note": {"type": "string"}},
                        },
                    },
                },
                "statusAttr": {
                    "type": "object",
                    "required": ["applied"],
                    "nullable": ["swap"],
                    "properties": {
                        "applied": {"type": "boolean"},
                        "ref": {"type": "string"},
                        "swap": {"type": "string"},
                    },
                },
            },
        }
        code = RustCodeGenerator(lex).convert()

        both = {"from_value": "new", "from_value_strict": "new_strict"}
        self.assertEqual(self._from_value_readers(code, "StatusAttr"), both)
        self.assertEqual(self._from_value_readers(code, "Output"), both)
        inline = re.search(r"pub inline: Option<(\w+)>,", code).group(1)
        self.assertEqual(self._from_value_readers(code, inline), both)

        # One body serves both modes: the reader decides what a malformed
        # optional field becomes.
        self.assertEqual(code.count('r#ref: reader.optional("ref")?,'), 1)
        self.assertEqual(code.count('swap: reader.optional_nullable("swap")?,'), 1)
        for retired in ("optional_strict", "optional_nullable_strict"):
            self.assertNotIn(retired, code)

    def test_a_union_input_is_strict_however_it_is_reached(self):
        proc = {
            "lexicon": 1,
            "id": "com.example.unionBody",
            "defs": {
                "main": {
                    "type": "procedure",
                    "input": {
                        "encoding": "application/json",
                        "schema": {"type": "union", "refs": ["#a"]},
                    },
                    "output": {
                        "encoding": "application/json",
                        "schema": {"type": "union", "refs": ["#a"]},
                    },
                },
                "a": {"type": "object", "properties": {"note": {"type": "string"}}},
            },
        }
        code = RustCodeGenerator(proc).convert()
        input_start = code.index("impl petrel_core::FromValue for InputUnion")
        input_impl = code[input_start : code.index("fn from_value_strict", input_start)]
        self.assertIn("Self::decode_member(value, true)", input_impl)
        input_de_start = code.index("impl<'de> serde::Deserialize<'de> for InputUnion")
        input_de = code[input_de_start : code.index("}", input_de_start + 120) + 1]
        self.assertIn("petrel_core::serde_bridge::deserialize_strict(deserializer)", input_de)
        output_start = code.index("impl petrel_core::FromValue for OutputUnion")
        output_impl = code[output_start : code.index("fn from_value_strict", output_start)]
        self.assertIn("Self::decode_member(value, false)", output_impl)

    def test_lb06_ref_and_object_xrpc_inputs_use_strict_wrapper_and_deserialize_strict(self):
        proc = {
            "lexicon": 1,
            "id": "com.example.refInput",
            "defs": {
                "main": {
                    "type": "procedure",
                    "input": {
                        "encoding": "application/json",
                        "schema": {"type": "ref", "ref": "#payload"},
                    },
                },
                "payload": {
                    "type": "object",
                    "required": ["name"],
                    "properties": {
                        "name": {"type": "string"},
                        "count": {"type": "integer"},
                    },
                },
            },
        }
        code = RustCodeGenerator(proc).convert()
        self.assertIn("pub struct Input(pub Payload);", code)
        self.assertIn("<Payload as petrel_core::FromValue>::from_value_strict(value).map(Self)", code)
        self.assertIn("petrel_core::serde_bridge::deserialize_strict(deserializer)", code)
        # Payload itself retains extra_data clearing helpers and canonical $type checks.
        self.assertIn("pub fn strip_degraded_fields(&mut self)", code)
        self.assertIn("pub fn clear_count(&mut self)", code)
        self.assertIn("reader.finish_preserving_type_for(Self::TYPE_IDENTIFIER)?", code)
        self.assertIn("writer.extra_for_type(self.extra_data.as_ref(), Self::TYPE_IDENTIFIER);", code)

    def test_lb02_rejects_trailing_newlines_and_manifest_code_injection(self):
        from base_code_generator import (
            DEF_NAME_PATTERN,
            ERROR_NAME_PATTERN,
            NSID_PATTERN,
            PROPERTY_NAME_PATTERN,
            REF_PATTERN,
            validate_lexicon_schema,
        )
        from rust_type_converter import (
            validate_rust_path,
            validate_rust_property_type_overrides,
            validate_rust_type,
        )

        # All 5 regexes reject trailing newlines (no `$` bypass).
        self.assertIsNone(NSID_PATTERN.match("com.example.foo\n"))
        self.assertIsNone(DEF_NAME_PATTERN.match("main\n"))
        self.assertIsNone(PROPERTY_NAME_PATTERN.match("field\n"))
        self.assertIsNone(ERROR_NAME_PATTERN.match("BadReq\n"))
        self.assertIsNone(REF_PATTERN.match("#main\n"))
        self.assertIsNone(REF_PATTERN.match("com.example.foo#bar\n"))

        with self.assertRaises(ValueError):
            validate_lexicon_schema({
                "lexicon": 1,
                "id": "com.example.foo\n",
                "defs": {"main": {"type": "object", "properties": {}}},
            })

        # Valid Rust paths & generic types are accepted.
        self.assertEqual(validate_rust_path("crate::generated"), "crate::generated")
        self.assertEqual(validate_rust_path("petrel_api::generated"), "petrel_api::generated")
        self.assertEqual(
            validate_rust_type("std::collections::BTreeMap<String, petrel_core::Value>"),
            "std::collections::BTreeMap<String, petrel_core::Value>",
        )

        # Malicious code-injection strings are rejected in crate_path, reference_crate, overrides.
        for bad_path in (
            "crate::generated; fn evil() {}",
            "crate::generated\nuse evil::*;",
            "crate::unsafe",
            "crate::",
            "",
            "::crate::foo",
        ):
            with self.assertRaises(ValueError, msg=bad_path):
                validate_rust_path(bad_path)

        for bad_type in (
            "String; pub evil: ()",
            "String\n/* comment */",
            "Box<dyn Fn()>",
            "Vec<String>>",
            "Vec<>",
            "String /* comment */",
            "",
        ):
            with self.assertRaises(ValueError, msg=bad_type):
                validate_rust_type(bad_type)

        with self.assertRaises(ValueError):
            validate_rust_property_type_overrides(
                {"com.example.foo": {"Output.bad": "String; fn pwn() {}"}},
                lexicon_scoped=True,
            )

        sample_lex = {
            "lexicon": 1,
            "id": "com.example.simple",
            "defs": {"main": {"type": "object", "properties": {"x": {"type": "string"}}}},
        }
        with self.assertRaises(ValueError):
            RustCodeGenerator(sample_lex, crate_path="crate; fn pwn() {}").convert()
        with self.assertRaises(ValueError):
            RustCodeGenerator(sample_lex, reference_crate="petrel_api\n//").convert()
        with self.assertRaises(ValueError):
            RustCodeGenerator(
                sample_lex,
                property_type_overrides={"Simple.x": "String; fn pwn() {}"},
            ).convert()

    def test_petrel_api_cargo_features_match_computed_namespace_graph(self):
        manifest = json.loads((GENERATOR_DIR / "manifests" / "petrel-core.json").read_text(encoding="utf-8"))
        excl = tuple(manifest["lexicons"]["exclude_namespaces"])
        lex_dir = GENERATOR_DIR / "lexicons"
        cd = CycleDetector()
        lexicons = []
        for p in sorted(lex_dir.rglob("*.json")):
            d = json.loads(p.read_text(encoding="utf-8"))
            lid = d.get("id", "")
            if any(lid == ns or lid.startswith(ns + ".") for ns in excl):
                continue
            lexicons.append((str(p), d))
            for dn, ds in d.get("defs", {}).items():
                cd.add_type(lid, dn, ds)
        features = compute_rust_namespace_features(lexicons, cd.schemas_by_ref)
        cargo_toml = (REPO_ROOT / "rust" / "petrel-api" / "Cargo.toml").read_text(encoding="utf-8")
        manifest_features = tomllib.loads(cargo_toml)["features"]
        for feat, deps in features.items():
            # Cargo's dep: entries enable runtime crates, not other namespaces.
            namespace_edges = [edge for edge in manifest_features[feat] if not edge.startswith("dep:")]
            self.assertEqual(namespace_edges, deps)

    def test_ordinary_shapes_sha256_pins_are_deterministic(self):
        # Also verify knownValues golden behavior
        kv_lex = {
            "lexicon": 1,
            "id": "blue.catbird.golden.defs",
            "defs": {
                "mode": {
                    "type": "string",
                    "knownValues": ["alpha", "beta-value", "app.bsky.test#token"],
                }
            },
        }
        kv_code = RustCodeGenerator(kv_lex).convert()
        self.assertIn("pub enum Mode {", kv_code)
        self.assertIn("Other(String),", kv_code)
        self.assertEqual(
            hashlib.sha256(kv_code.encode("utf-8")).hexdigest(),
            hashlib.sha256(RustCodeGenerator(kv_lex).convert().encode("utf-8")).hexdigest(),
        )

    def test_prefix_module_inner_doc_precedes_pub_mod_in_mod_rs(self):
        import asyncio
        import tempfile
        from main import generate_rust_from_lexicons_recursive

        with tempfile.TemporaryDirectory() as tmp:
            lex_root = pathlib.Path(tmp) / "lexicons"
            out_root = pathlib.Path(tmp) / "generated"
            lex_root.mkdir()
            (lex_root / "blue.catbird.circle.json").write_text(
                json.dumps({
                    "lexicon": 1,
                    "id": "blue.catbird.circle",
                    "description": "A circle space\nwith multiple lines.",
                    "defs": {"main": {"type": "space"}},
                }),
                encoding="utf-8",
            )
            (lex_root / "blue.catbird.circle.get.json").write_text(
                json.dumps({
                    "lexicon": 1,
                    "id": "blue.catbird.circle.get",
                    "defs": {"main": {"type": "query"}},
                }),
                encoding="utf-8",
            )
            asyncio.run(
                generate_rust_from_lexicons_recursive(
                    str(lex_root), str(out_root), features=True
                )
            )
            mod_rs = (out_root / "blue" / "catbird" / "circle" / "mod.rs").read_text(encoding="utf-8")
            doc_pos = mod_rs.index("//! A circle space")
            pub_mod_pos = mod_rs.index("pub mod get;")
            nsid_pos = mod_rs.index('pub const NSID: &str = "blue.catbird.circle";')
            self.assertLess(doc_pos, pub_mod_pos)
            self.assertLess(pub_mod_pos, nsid_pos)
            # No inner doc comment appears after pub mod
            self.assertNotIn("//!", mod_rs[pub_mod_pos:])

    def test_cursor_params_and_cursor_output_emitted_only_for_string_cursors(self):
        paginated_query = {
            "lexicon": 1,
            "id": "com.example.listItems",
            "defs": {
                "main": {
                    "type": "query",
                    "parameters": {
                        "type": "params",
                        "properties": {
                            "limit": {"type": "integer"},
                            "cursor": {"type": "string"},
                        },
                    },
                    "output": {
                        "encoding": "application/json",
                        "schema": {
                            "type": "object",
                            "required": ["items"],
                            "properties": {
                                "cursor": {"type": "string"},
                                "items": {"type": "array", "items": {"type": "string"}},
                            },
                        },
                    },
                }
            },
        }
        code = RustCodeGenerator(paginated_query).convert()
        self.assertIn("impl petrel_core::xrpc::CursorParams for Parameters", code)
        self.assertIn("impl petrel_core::xrpc::CursorOutput for Output", code)

        int_cursor_sub = {
            "lexicon": 1,
            "id": "com.example.subscribeEvents",
            "defs": {
                "main": {
                    "type": "subscription",
                    "parameters": {
                        "type": "params",
                        "properties": {"cursor": {"type": "integer"}},
                    },
                }
            },
        }
        sub_code = RustCodeGenerator(int_cursor_sub).convert()
        self.assertNotIn("CursorParams", sub_code)
        self.assertIn("pub const SUBPROTOCOL: Option<&'static str> = None;", sub_code)

        json_sub = {
            "lexicon": 1,
            "id": "com.example.subscribeJsonEvents",
            "defs": {
                "main": {
                    "type": "subscription",
                    "subprotocol": "xrpc.v1.json",
                }
            },
        }
        json_sub_code = RustCodeGenerator(json_sub).convert()
        self.assertIn(
            'pub const SUBPROTOCOL: Option<&\'static str> = Some("xrpc.v1.json");',
            json_sub_code,
        )
        self.assertIn(
            "const SUBPROTOCOL: Option<&'static str> = Self::SUBPROTOCOL;",
            json_sub_code,
        )

    def test_keyword_namespace_segments_and_cross_module_def_collisions_compile(self):
        import asyncio
        import subprocess
        import tempfile
        from main import generate_rust_from_lexicons_recursive

        with tempfile.TemporaryDirectory() as tmp:
            tmp_path = pathlib.Path(tmp)
            lex_root = tmp_path / "lexicons"
            crate_root = tmp_path / "synthetic_crate"
            gen_root = crate_root / "src" / "generated"
            lex_root.mkdir(parents=True)
            gen_root.mkdir(parents=True)

            # Synthetic lexicons covering Rust keywords as NSID segments
            # (`match`, `type`, `gen`, `self`, `super`, `crate`, `async`, `try`)
            # AND cross-module `Def` suffix collisions (`item` vs `itemDef`).
            synthetic_lexicons = [
                {
                    "lexicon": 1,
                    "id": "com.example.item",
                    "defs": {
                        "main": {
                            "type": "object",
                            "required": ["label"],
                            "properties": {"label": {"type": "string"}},
                        },
                        "item": {
                            "type": "object",
                            "required": ["kind"],
                            "properties": {"kind": {"type": "string"}},
                        },
                        "itemDef": {
                            "type": "object",
                            "required": ["code"],
                            "properties": {"code": {"type": "integer"}},
                        },
                    },
                },
                {
                    "lexicon": 1,
                    "id": "com.example.match.type",
                    "defs": {
                        "main": {
                            "type": "object",
                            "required": ["itemRef", "itemDefRef"],
                            "properties": {
                                "itemRef": {"type": "ref", "ref": "com.example.item#item"},
                                "itemDefRef": {"type": "ref", "ref": "com.example.item#itemDef"},
                            },
                        }
                    },
                },
                {
                    "lexicon": 1,
                    "id": "com.example.gen.self",
                    "defs": {
                        "main": {
                            "type": "query",
                            "parameters": {
                                "type": "params",
                                "properties": {"type": {"type": "string"}},
                            },
                            "output": {
                                "encoding": "application/json",
                                "schema": {"type": "ref", "ref": "com.example.match.type"},
                            },
                        }
                    },
                },
                {
                    "lexicon": 1,
                    "id": "com.example.super.crate.async.try",
                    "defs": {
                        "main": {
                            "type": "procedure",
                            "input": {
                                "encoding": "application/json",
                                "schema": {
                                    "type": "object",
                                    "required": ["colliding", "def", "kw"],
                                    "properties": {
                                        "colliding": {"type": "ref", "ref": "com.example.item#item"},
                                        "def": {"type": "ref", "ref": "com.example.item#itemDef"},
                                        "kw": {"type": "ref", "ref": "com.example.match.type"},
                                    },
                                },
                            },
                        }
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

            # Verify keyword files were written with raw stems (not `r#...`) and
            # `mod.rs` declares escaped `r#...` / `_` identifiers.
            self.assertTrue((gen_root / "com" / "example" / "match" / "type.rs").is_file())
            self.assertTrue((gen_root / "com" / "example" / "gen" / "self_.rs").is_file())
            self.assertTrue(
                (gen_root / "com" / "example" / "super_" / "crate_" / "async" / "try.rs").is_file()
            )
            example_mod = (gen_root / "com" / "example" / "mod.rs").read_text(encoding="utf-8")
            self.assertIn("pub mod r#match;", example_mod)
            self.assertIn("pub mod r#gen;", example_mod)
            self.assertIn("pub mod super_;", example_mod)

            # Verify same-module and cross-module callers agree on `ItemDef` vs `ItemDef2`.
            item_rs = (gen_root / "com" / "example" / "item.rs").read_text(encoding="utf-8")
            self.assertIn("pub struct Item {", item_rs)
            self.assertIn("pub struct ItemDef {", item_rs)
            self.assertIn("pub struct ItemDef2 {", item_rs)
            match_type_rs = (gen_root / "com" / "example" / "match" / "type.rs").read_text(
                encoding="utf-8"
            )
            self.assertIn(
                "pub item_ref: crate::generated::com::example::item::ItemDef2,",
                match_type_rs,
            )
            self.assertIn(
                "pub item_def_ref: crate::generated::com::example::item::ItemDef,",
                match_type_rs,
            )

            (crate_root / "Cargo.toml").write_text(
                "\n".join([
                    "[package]",
                    'name = "synthetic-lexicon-check"',
                    'version = "0.0.0"',
                    'edition = "2024"',
                    "",
                    "[dependencies]",
                    f'petrel-core = {{ path = "{(REPO_ROOT / "rust" / "petrel-core").as_posix()}" }}',
                    'serde = { version = "1", features = ["derive"] }',
                    "",
                    "[workspace]",
                ]),
                encoding="utf-8",
            )
            (crate_root / "src" / "lib.rs").write_text(
                "pub mod generated;\n", encoding="utf-8"
            )
            lockfile = REPO_ROOT / "rust" / "Cargo.lock"
            if lockfile.is_file():
                (crate_root / "Cargo.lock").write_text(
                    lockfile.read_text(encoding="utf-8"), encoding="utf-8"
                )

            cargo = shutil.which("cargo")
            if not cargo:
                if os.environ.get("PETREL_REQUIRE_CARGO_CODEGEN_CHECK") == "1":
                    self.fail("cargo missing while PETREL_REQUIRE_CARGO_CODEGEN_CHECK=1")
                return

            env = dict(os.environ)
            env["CARGO_TARGET_DIR"] = str(tmp_path / "target")
            manifest_path = str(crate_root / "Cargo.toml")
            metadata = subprocess.run(
                [cargo, "metadata", "--offline", "--format-version", "1", "--manifest-path", manifest_path],
                env=env,
                capture_output=True,
                text=True,
            )
            if metadata.returncode != 0:
                if os.environ.get("PETREL_REQUIRE_CARGO_CODEGEN_CHECK") == "1":
                    self.fail(
                        f"offline cargo metadata failed with PETREL_REQUIRE_CARGO_CODEGEN_CHECK=1:\n{metadata.stderr}"
                    )
                return

            result = subprocess.run(
                [cargo, "check", "--offline", "--manifest-path", manifest_path],
                env=env,
                capture_output=True,
                text=True,
            )
            self.assertEqual(
                result.returncode,
                0,
                f"cargo check failed:\nSTDOUT:\n{result.stdout}\nSTDERR:\n{result.stderr}",
            )


if __name__ == "__main__":
    unittest.main()

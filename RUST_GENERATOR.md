# Rust code generator

The Petrel generator includes a Rust code generation backend that emits owned, deterministic Rust models, open/closed unions, string enums, XRPC endpoint descriptors (`petrel_core::XrpcRequest`, `XrpcSubscription`, `Collection`), bundled runtime schema catalogs, and module trees from AT Protocol Lexicon definitions. All generated crates compile cleanly under workspace-level `unsafe_code = "forbid"` on native targets and `wasm32-unknown-unknown`.

## Generator architecture

```
generator/
├── main.py                              # CLI entrypoint (`run.py`), manifest runner, Rust module tree + feature graph
├── json_io.py                           # Strict stdlib JSON reader/writer (replaces orjson; rejects BOM, NaN/Inf, bad UTF-8)
├── base_code_generator.py               # Abstract base generator class & Lexicon schema validation
├── rust_code_generator.py               # Rust code generator (structs, endpoints, streaming serde traits)
├── rust_type_converter.py               # Lexicon to Rust type mapping, naming, and SCC cycle boxing
├── rust_enum_generator.py               # Open/closed unions, named knownValues enums, and forward-compatible string enums
├── rust_templates.py                    # Jinja2 template manager and doc-comment sanitizer for Rust
├── manifests/
│   ├── petrel-core.json                 # Core ATProto + Bluesky Rust output (`rust/petrel-api` + `rust/petrel-lexicon`)
│   └── petrel-ozone.json                # Ozone moderation overlay (`rust/petrel-ozone`)
└── templates/rust/                      # Jinja2 templates
    ├── module.rs.jinja
    ├── struct.rs.jinja
    ├── parameters.rs.jinja
    ├── errors.rs.jinja
    ├── endpoint.rs.jinja
    ├── subscription.rs.jinja
    ├── space.rs.jinja
    ├── type_alias.rs.jinja
    ├── strict_input_wrapper.rs.jinja
    └── strict_ref_helper.rs.jinja
```

## Type mappings

| Lexicon type | Rust type | Notes |
|---|---|---|
| `string` | `String` | Plain string or inline `knownValues` |
| `string` (`did`, `handle`, `at-identifier`, `nsid`, `at-uri`, `space-ref`, `uri`, `tid`, `record-key`, `datetime`, `language`, `cid`) | `petrel_core::{Did, Handle, AtIdentifier, Nsid, AtUri, SpaceRef, Uri, Tid, RecordKey, Datetime, Language, CidString}` | Owned validated newtypes preserving original wire string (`AtUri` accepts `at:space/` by default; `Tid` requires leading char in `234567ab` per `draft-holmgren-at-repository-04`) |
| `string` (`enum`) | `enum` | Known values as variants plus `Unknown(String)`, keeping values added by newer peers verbatim |
| `string` (`knownValues`, named def) | `enum` with `Other(String)` | Open enum implementing `Display`, `FromStr`, `ToValue`, `FromValue`, `QueryValue`, `Serialize`, `Deserialize` |
| `integer` | `i64` | Always 64-bit signed integer |
| `boolean` | `bool` | Primitive boolean |
| `bytes` | `petrel_core::Bytes` | JSON `{"$bytes": ...}` (unpadded base64 on encode; accepts padded/unpadded on decode) / CBOR byte string |
| `cid-link` | `petrel_core::CidLink` | JSON `{"$link": ...}` / CBOR tag 42 (`CidString` encodes as CBOR major type 3 text string) |
| `blob` | `petrel_core::Blob` | Modern typed blob and legacy `{cid, mimeType}` (writes reject `size: 0` or extra fields per `draft-holmgren-at-repository-04`) |
| `unknown` | `petrel_core::Value` | Data-model value (floats rejected across all event-stream frames, strict XRPC inputs, and DAG-CBOR paths) |
| `array` | `Vec<T>` | Heap-allocated sequence |
| `union` | `enum` with `Box<T>` arms | Open unions include `Unknown(petrel_core::Value)`; closed unions reject unknown `$type` |
| `object` (no `properties`) | `std::collections::BTreeMap<String, petrel_core::Value>` | Untyped map |
| `number` / unknown type | Generator `ValueError` | Rejected at generation time |

A named or inline object def does not write `$type` itself, but one it was decoded with is kept in `extra_data` and written back (`ObjectReader::finish_preserving_type_for`), so decode then encode never changes a record's DAG-CBOR bytes or CID; an absent `$type` is never added. A union strips `$type` before decoding its member and writes the canonical variant tag itself.

### Nullability, optionality, and streaming JSON & DAG-CBOR

- Required, non-nullable: `T` (`ObjectReader::required`, `ObjectWriter::field`)
- Optional, non-nullable: `Option<T>` (`ObjectReader::optional` on objects/records/outputs; `ObjectReader::new_strict` on XRPC inputs rejects `null` and malformed optionals)
- Required, nullable: `Option<T>` (`ObjectReader::required_nullable`, `ObjectWriter::required_nullable`; key must be present on wire)
- Optional, nullable (tri-state): `Option<petrel_core::Nullable<T>>` (`ObjectReader::optional_nullable`, `ObjectWriter::optional_nullable`)
- Direct streaming JSON decode/encode: generated lenient structs and unions implement `StreamLenientMap` / `StreamLenientUnion` alongside `ToValue` / `FromValue`, streaming fields and leading `$type` union tags directly from `serde::Deserializer` without intermediate `BTreeMap` allocations while preserving degraded optional recovery, duplicate-key rejection, `$link`/`$bytes` wrapper recognition, and the 64-level JSON depth cap.
- Streaming canonical DAG-CBOR encode: `petrel_core::to_dag_cbor` writes deterministic DAG-CBOR straight from `ToValue::serialize_value` without materializing an intermediate `Value` tree (falling back to `Value` only when an input lacks a length hint, repeats a key, or carries an invalid float so exact error diagnostics are preserved).

## Run the generator

From the repository root, generate all three Rust Lexicon targets (plus bundled schema documents in `rust/petrel-lexicon/src/generated`) via `run.py`:

```bash
python3 run.py --manifest generator/manifests/petrel-core.json --language rust
python3 run.py --manifest generator/manifests/petrel-ozone.json --language rust
python3 run.py --manifest Tests/LexiconFixture/lexgen.json --language rust
```

To verify zero drift without writing files (as `release.yml` enforces):

```bash
PYTHONPATH=generator python3 -m cli generate --manifest generator/manifests/petrel-core.json --language rust --check
PYTHONPATH=generator python3 -m cli generate --manifest generator/manifests/petrel-ozone.json --language rust --check
PYTHONPATH=generator python3 -m cli generate --manifest Tests/LexiconFixture/lexgen.json --language rust --check
```

### Formatting behavior

Like Kotlin, generated Rust output has **no post-format step** (`#[rustfmt::skip] pub mod generated;` in `rust/petrel-api/src/lib.rs`, `rust/petrel-ozone/src/lib.rs`, `rust/petrel-lexicon/src/lib.rs`, and `rust/petrel-lexicon-fixture/src/lib.rs`). Templates emit final deterministic bytes, verified by CI `--check` drift gates and SHA-256 stability tests (`generator/tests/test_rust_*.py`).

## Crate structure and features

Generated code for `petrel-api` is written under `rust/petrel-api/src/generated/`, mirroring each Lexicon NSID as a snake_case module path (for example `app::bsky::feed::post::Post`). Cross-namespace references in `rust/petrel-api/Cargo.toml` are gated by top-level 2-segment features (`app_bsky`, `chat_bsky`, `com_atproto`, `com_germnetwork`, `network_bsky`, `site_standard`) with computed implication edges, plus `wasm` forwarding to `petrel-core/wasm`.

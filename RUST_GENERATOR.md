# Rust code generator

The Petrel generator includes a Rust code generation backend that emits owned, deterministic Rust models, open/closed unions, string enums, XRPC endpoint descriptors (`petrel_core::XrpcRequest`, `XrpcSubscription`, `Collection`), and module trees from AT Protocol Lexicon definitions.

## Generator architecture

```
generator/
├── main.py                              # CLI entrypoint, manifest runner, Rust module tree + feature graph
├── base_code_generator.py               # Abstract base generator class & Lexicon schema validation
├── rust_code_generator.py               # Rust code generator (structs, endpoints, streaming serde traits)
├── rust_type_converter.py               # Lexicon to Rust type mapping, naming, and SCC cycle boxing
├── rust_enum_generator.py               # Open/closed unions, named knownValues enums, and closed string enums
├── rust_templates.py                    # Jinja2 template manager and doc-comment sanitizer for Rust
├── manifests/
│   ├── petrel-core.json                 # Core ATProto + Bluesky Rust output (`rust/petrel-api`)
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
| `string` (`did`, `handle`, `at-identifier`, `nsid`, `at-uri`, `space-ref`, `uri`, `tid`, `record-key`, `datetime`, `language`, `cid`) | `petrel_core::{Did, Handle, AtIdentifier, Nsid, AtUri, SpaceRef, Uri, Tid, RecordKey, Datetime, Language, CidString}` | Owned validated newtypes preserving original wire string |
| `string` (`enum`) | `enum` | Known values as variants plus `Unknown(String)`, keeping values added by newer peers verbatim |
| `string` (`knownValues`, named def) | `enum` with `Other(String)` | Open enum implementing `Display`, `FromStr`, `ToValue`, `FromValue`, `QueryValue`, `Serialize`, `Deserialize` |
| `integer` | `i64` | Always 64-bit signed integer |
| `boolean` | `bool` | Primitive boolean |
| `bytes` | `petrel_core::Bytes` | JSON `{"$bytes": ...}` / CBOR byte string |
| `cid-link` | `petrel_core::CidLink` | JSON `{"$link": ...}` / CBOR tag 42 |
| `blob` | `petrel_core::Blob` | Modern typed blob and legacy `{cid, mimeType}` |
| `unknown` | `petrel_core::Value` | Data-model value (floats rejected in strict/CBOR paths) |
| `array` | `Vec<T>` | Heap-allocated sequence |
| `union` | `enum` with `Box<T>` arms | Open unions include `Unknown(petrel_core::Value)`; closed unions reject unknown `$type` |
| `object` (no `properties`) | `std::collections::BTreeMap<String, petrel_core::Value>` | Untyped map |
| `number` / unknown type | Generator `ValueError` | Rejected at generation time |

A named or inline object def does not write `$type` itself, but one it was decoded with is kept in `extra_data` and written back (`ObjectReader::finish_preserving_type_for`), so decode then encode never changes a record's DAG-CBOR bytes or CID; an absent `$type` is never added. A union strips `$type` before decoding its member and writes the canonical variant tag itself.

### Nullability, optionality, and streaming serde

- Required, non-nullable: `T` (`ObjectReader::required`, `ObjectWriter::field`)
- Optional, non-nullable: `Option<T>` (`ObjectReader::optional` on objects/records/outputs; `ObjectReader::new_strict` on XRPC inputs rejects `null` and malformed optionals)
- Required, nullable: `Option<T>` (`ObjectReader::required_nullable`, `ObjectWriter::required_nullable`; key must be present on wire)
- Optional, nullable (tri-state): `Option<petrel_core::Nullable<T>>` (`ObjectReader::optional_nullable`, `ObjectWriter::optional_nullable`)
- Direct streaming JSON decode/encode: generated lenient structs and unions implement `StreamLenientMap` / `StreamLenientUnion` alongside `ToValue` / `FromValue`, streaming fields and leading `$type` union tags directly from `serde::Deserializer` without intermediate `BTreeMap` allocations while preserving degraded optional recovery, duplicate-key rejection, `$link`/`$bytes` wrapper recognition, and the 64-level JSON depth cap.

## Run the generator

To generate all three Rust Lexicon targets:

```bash
PYTHONPATH=generator python3 -m cli generate --manifest generator/manifests/petrel-core.json --language rust
PYTHONPATH=generator python3 -m cli generate --manifest generator/manifests/petrel-ozone.json --language rust
PYTHONPATH=generator python3 -m cli generate --manifest Tests/LexiconFixture/lexgen.json --language rust
```

To verify zero drift without writing:

```bash
PYTHONPATH=generator python3 -m cli generate --manifest generator/manifests/petrel-core.json --language rust --check
```

### Formatting behavior

Like Kotlin, generated Rust output has **no post-format step** (`#[rustfmt::skip] pub mod generated;` in `rust/petrel-api/src/lib.rs` and `rust/petrel-ozone/src/lib.rs`). Templates emit final deterministic bytes, verified by CI `--check` drift gates and SHA-256 stability tests (`generator/tests/test_rust_*.py`).

## Crate structure and features

Generated code for `petrel-api` is written under `rust/petrel-api/src/generated/`, mirroring each Lexicon NSID as a snake_case module path (for example `app::bsky::feed::post::Post`). Cross-namespace references in `rust/petrel-api/Cargo.toml` are gated by top-level 2-segment features (`app_bsky`, `chat_bsky`, `com_atproto`, `com_germnetwork`, `network_bsky`, `site_standard`) with computed implication edges.

# Lexicon code generation (`petrel-gen-swift` & `petrel-gen`)

Petrel compiles AT Protocol Lexicon JSON schemas into Swift, Kotlin and Rust code:

- **Swift**: `petrel-gen-swift` (`SwiftGenerator/`), also exposed to overlay packages via the
  `PetrelLexgen` SwiftPM command plugin (`petrel-lexgen`).
- **Kotlin, Rust, App Intents & scaffolding**: `petrel-gen` (`generator/`).

Petrel uses these generators for its own generated API, and you can use them to build an overlay
package: a separate module that adds types and client methods for your own namespace (for example
`xyz.statusphere.*`) on top of `Petrel`. You do not need a checkout of the Petrel repository;
the core Lexicons are bundled with the tools.

## Install

Requires Python 3.10 or later (uses Python's standard-library JSON parser via `generator/json_io.py` plus `jinja2` and `aiofiles` — no native C extensions such as `orjson` are required).

```bash
uv tool install "git+https://github.com/joshlacal/Petrel.git@4.0.0"
# or
pipx install "git+https://github.com/joshlacal/Petrel.git@4.0.0"

petrel-gen --version
petrel-gen info
```

## Quick start

```bash
mkdir PetrelStatusphere && cd PetrelStatusphere
petrel-gen init --namespace xyz.statusphere --name PetrelStatusphere --petrel-version 4.0.0
petrel-gen inspect lexicons/xyz/statusphere/status.json

# Generate Swift via the PetrelLexgen SwiftPM plugin
swift package --allow-writing-to-package-directory --allow-network-connections all:443 \
    petrel-lexgen --manifest petrel-manifest.json
swiftformat Sources/PetrelStatusphere/Generated

# Generate Kotlin (and/or Rust if configured) via petrel-gen
petrel-gen generate --manifest petrel-manifest.json --language kotlin
```

`init` creates `Package.swift`, `petrel-manifest.json`, a `Makefile`, a starter schema at
`lexicons/xyz/statusphere/status.json`, a hand-written module file under
`Sources/PetrelStatusphere/` (never overwritten), and a Kotlin Gradle project under `kotlin/`.
Add a `"rust"` block to `petrel-manifest.json` if your overlay also publishes a Rust crate, add
more schemas under `lexicons/`, and regenerate.

`petrel-lexgen` (`petrel-gen-swift`) writes Swift to `Sources/PetrelStatusphere/Generated/` (one
file per Lexicon, an `ATProtoClient` extension that adds `client.xyz.statusphere`, and a
`PetrelStatusphereLexicons.register()` function). `petrel-gen generate --language kotlin|rust`
writes Kotlin and Rust modules to their configured outputs.

## Using an overlay

Call `register()` once at startup so records returned inside `ATProtocolUnknown`
(for example from `com.atproto.repo.getRecord`) decode to your types:

```swift
import Petrel
import PetrelStatusphere

PetrelStatusphereLexicons.register()

func readStatus(client: ATProtoClient, userDID: DID, rkey: RecordKey) async throws {
    let (_, output) = try await client.com.atproto.repo.getRecord(
        input: .init(
            repo: .did(userDID),
            collection: try NSID(nsidString: XyzStatusphereStatus.typeIdentifier),
            rkey: rkey
        )
    )
    // A registered overlay record arrives as `.knownType`; cast it to the generated type.
    // `output?.value.decoded(XyzStatusphereStatus.self)` is shorthand for these two lines.
    if case .knownType(let value) = output?.value,
       let status = value as? XyzStatusphereStatus {
        print(status.status)
    }
}
```

Queries and procedures in your namespace appear on the client, for example
`client.xyz.statusphere.getStatuses(input:)`. The
[StatusphereOverlay](Examples/StatusphereOverlay/README.md) example is a complete package.

## CLI reference

### `petrel-gen init`

Scaffolds an overlay package.

| Option | Default | Description |
| :-- | :-- | :-- |
| `--namespace <prefix>` | required | NSID prefix, at least two segments (`xyz.statusphere`). |
| `--name <Name>` | derived from `--namespace` | Swift module name and registration prefix. |
| `--dir <path>` | `.` | Directory to scaffold into. |
| `--sample-record <leaf>` | `status` | Leaf name of the starter record schema. |
| `--no-sample` | | Create an empty `lexicons/` directory. |
| `--petrel-version <ver>` | `3.0.0` | Version used in `.upToNextMinor(from:)` (pass `4.0.0` for the current release line). |
| `--petrel-path <path>` | | Depend on a local Petrel checkout with `.package(path:)`. |
| `--force` | | Overwrite existing scaffold files. |

### `petrel-gen generate`

Generates Kotlin, Rust, or App Intents code for every schema in the manifest's `lexicons.emit`.
For Swift outputs, use `petrel-lexgen` or `petrel-gen-swift` (passing `--language swift`,
`--language both`, or default `--language all` on a manifest with a `swift` section fails closed
with migration instructions).

| Option | Default | Description |
| :-- | :-- | :-- |
| `--manifest <file>` | `petrel-manifest.json` | Manifest path. |
| `--language {kotlin,rust,all}` | `all` | Languages to emit (`kotlin`, `rust`, or `all` for manifests without a `swift` section; `app-intents` manifests remain supported). |
| `--stdout` | | Print generated files instead of writing them. |
| `--check` | | Exit non-zero if files on disk differ from what would be generated. Does not write. |
| `--no-format` | | Skip formatting Swift output with the pinned SwiftFormat. |

`--stdout` and `--check` are mutually exclusive.

### `petrel-gen inspect <file>`

Validates one Lexicon file (`-` reads stdin) and previews the result.

| Option | Description |
| :-- | :-- |
| `--language {summary,swift,kotlin,rust,both,all}` | Output mode. Default: summary. |
| `--stdout` | Print generated code (Swift and Kotlin unless `--language` is set). |
| `--overlay` | Render code as an overlay would (`import Petrel`). |
| `--json` | Print inspection metadata as JSON. |
| `--no-core-refs` | Do not load the bundled core Lexicons for `ref` resolution. |

### `petrel-gen info`

Prints the version, the path to the bundled core Lexicons and the core namespace roots.
`--json` prints the same as JSON.

Inside a Petrel repository checkout, manifest-based generation runs via `petrel-gen-swift` for Swift and `run.py` for Kotlin/Rust (or `Scripts/regenerate-generated.sh` for all manifests):

```bash
swift run --package-path SwiftGenerator petrel-gen-swift --manifest generator/manifests/petrel-core.json
swift run --package-path SwiftGenerator petrel-gen-swift --manifest generator/manifests/petrel-ozone.json
python3 run.py --manifest generator/manifests/petrel-core.json --language kotlin
python3 run.py --manifest generator/manifests/petrel-core.json --language rust
```

## SwiftPM plugins

- `PetrelLexgen` (verb `petrel-lexgen`) is the Swift code generator plugin. It reads `lexgen.json`
  by default, builds `petrel-gen-swift` from `SwiftGenerator/` into the plugin work directory on
  first run (so it needs network access once to resolve `SwiftGenerator`'s SwiftPM dependencies;
  set `PETREL_GEN_SWIFT` to point at a prebuilt binary), and emits Swift directly without Python.
  Options: `--manifest <path>`, `--verbose`.
- `PetrelCodegenPlugin` (verb `petrel-codegen`) runs `petrel-gen` with `petrel-manifest.json` for
  Kotlin, Rust, or App Intents generation. It looks for the generator in this order: the
  `PETREL_GEN` environment variable, `petrel-gen` on `PATH`, then `PETREL_PYTHON` or `python3`
  running the generator in the Petrel package checkout (needs `jinja2` and `aiofiles`). Arguments
  after `--` are passed to `petrel-gen generate` (e.g. `-- --language kotlin --check`).

```bash
swift package --allow-writing-to-package-directory --allow-network-connections all:443 \
    petrel-lexgen --manifest petrel-manifest.json

swift package plugin --allow-writing-to-package-directory petrel-codegen -- --language kotlin
swift package plugin --allow-writing-to-package-directory petrel-codegen -- --language kotlin --check
```

In Xcode, right-click the package in the Project Navigator and choose the plugin.

The scaffolded `Makefile` has `generate`, `generate-swift`, `generate-kotlin`, `format-swift` and `check` targets.

## Manifest reference

Overlay manifest written by `init` (shown with an optional `rust` projection block):

```json
{
  "package": {
    "kind": "overlay",
    "name": "PetrelStatusphere",
    "core_namespace_roots": ["blue"]
  },
  "lexicons": {
    "emit": ["lexicons"],
    "reference": ["@petrel/core-lexicons"],
    "exclude_namespaces": ["tools.ozone"]
  },
  "swift": {
    "output": "Sources/PetrelStatusphere/Generated",
    "emit_server_contracts": false,
    "emit_xrpc_error_parsing": false
  },
  "kotlin": {
    "output": "kotlin/src/main/kotlin/blue/catbird/petrel/generated"
  },
  "rust": {
    "output": "rust/petrel-statusphere/src/generated",
    "crate": "petrel_statusphere",
    "reference_crate": "petrel_api::generated",
    "crate_path": "crate::generated"
  }
}
```

Petrel's own manifests are `generator/manifests/petrel-core.json` (`kind: "core"`) and `generator/manifests/petrel-ozone.json` (`kind: "overlay"`).

| Field | Type | Description |
| :-- | :-- | :-- |
| `package.kind` | `"core"`, `"overlay"`, `"app-intents"` | `core` emits the root client and value container. `overlay` emits a module that imports `Petrel`, extends existing namespaces and generates `<Name>Lexicons.register()`. `app-intents` runs the Swift-only App Intents generator. |
| `package.name` | string | Module name; used in generated file names and the registration type. |
| `package.core_namespace_roots` | string[] | Single-segment roots that `Petrel` owns even without emitting Lexicons under them, so overlays extend them instead of redeclaring them. Overlays inherit the bundled roots when omitted. |
| `lexicons.emit` | string[] | Directories scanned for schemas to generate. |
| `lexicons.reference` | string[] | Schemas loaded for `ref` resolution only. Required for overlays. `@petrel/core-lexicons` (also `petrel:core-lexicons`, `@bundled`) means the bundled core set. `emit` wins over `reference` for the same ID. |
| `lexicons.exclude_namespaces` | string[] | NSID prefixes to skip. |
| `lexicons.include_ids` | string[] | Specific NSIDs exempted from `exclude_namespaces`. |
| `lexicons.exclude_emit_ids` | string[] | Specific NSIDs kept as reference-only (resolved for refs, not emitted). |
| `swift.output` | string | Swift output directory. Stale files with the generated header are removed; other files are left alone. |
| `swift.extra_imports` | string[] | Extra Swift module names imported into generated overlay files (e.g. `["PetrelGroups"]`). |
| `swift.emit_server_contracts` | bool or string[] | Emit server handler protocols and strict input decoding, for all endpoints or those under the listed prefixes. Default `false`. |
| `swift.emit_xrpc_error_parsing` | bool or string[] | Parse generic XRPC error bodies into thrown errors for endpoints that declare no `errors`. Endpoints that declare `errors` always get a typed error enum. Default `false`. |
| `swift.lexicon_documents` | object | Optional `{"output": "...", "type": "...", "access": "public"}` bundle of raw Lexicon JSON schemas for `PetrelLexicon` runtime validation. |
| `kotlin.output` | string | Kotlin output directory. |
| `rust.output` | string | Rust output directory (`mod.rs` + `.rs` modules). |
| `rust.crate` | string | Crate name for this package (e.g. `petrel_api`, `petrel_ozone`). |
| `rust.crate_path` | string | Root path prefix for same-crate refs (default `crate`, or `crate::generated`). |
| `rust.reference_crate` | string | External crate path prefix for overlay reference-set refs (default `petrel_api`). |
| `rust.features` | bool | Emit `#[cfg(feature = "...")]` namespace gates in depth-1 `mod.rs` files. |
| `rust.property_type_overrides` | object | Optional `{nsid: {"Struct.prop": "RustType"}}` overrides; unused entries raise. |
| `rust.lexicon_documents` | object | Optional `{"output": "...", "module": "..."}` raw Lexicon schema bundle for `petrel-lexicon`. |

Omit `swift`, `kotlin`, or `rust` to skip generating that language.

## Formatting

Generation is deterministic: regenerating unchanged schemas and formatting must produce no
diff. Petrel core CI pins SwiftFormat `0.61.1`; other versions can wrap differently.

- Petrel core & Ozone: `swiftformat Sources/Petrel/Generated Sources/PetrelLexicon/Generated Sources/PetrelOzone/Generated Tests/LexiconFixture/Generated`, picking up Petrel's `.swiftformat`.
- Overlays: run `swiftformat Sources/<Name>/Generated` from the overlay root so SwiftFormat picks up the overlay's `.swiftformat`.
- Kotlin: do not reformat. The generator's output is final.
- Rust: do not reformat. The generator's output is final (`#[rustfmt::skip] pub mod generated;` in `lib.rs`).

## Versioning

For a 4.0.x overlay, depend on Petrel with `.upToNextMinor(from: "4.0.0")`. Pass `--petrel-version 4.0.0` when scaffolding it because `init` defaults to `3.0.0`. Every Lexicon regeneration is a minor
release, because added optional fields change generated initializers, and tightened formats
or `required` lists change property types and optionality. Patch releases contain no public
declaration changes.

When releasing across Petrel, overlays and an app: tag the new Petrel minor release, bump
each overlay's `.upToNextMinor(from:)`, regenerate, format and tag it, then update the app's
`Package.resolved` so everything resolves to the same Petrel minor line.

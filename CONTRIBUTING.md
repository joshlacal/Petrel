# Contributing to Petrel

Petrel provides Swift, Kotlin and Rust SDKs for the AT Protocol. This guide covers the Swift package and the shared Lexicon generator. For language-specific builds and tests, see the [Kotlin guide](kotlin/README.md) and [Rust guide](rust/README.md).

## Prerequisites

- **Swift**: Swift 6.4 toolchain or later (Xcode 27; macOS 15+, iOS 18+, or Linux). Linux CI uses Swift 6.4.2 on Ubuntu 22.04; on Linux also install `libsecret-1-dev libglib2.0-dev pkg-config` (see [LINUX_SUPPORT.md](LINUX_SUPPORT.md)).
- **Python**: Python 3 with `jinja2` and `aiofiles`, for the Kotlin, Rust, and App Intents generators (Swift codegen runs via `SwiftGenerator/` and needs only Swift).
- **SwiftFormat**: pinned to **0.61.1**. CI runs
  `nicklockwood/SwiftFormat@0.61.1` (see `.github/workflows/lint.yml` and
  `Scripts/bootstrap-release-tools.sh`), and the generated tree is committed as
  that version formats it. A different SwiftFormat version reformats generated
  sources and fails the regenerate-and-format round-trip gate, which looks like
  a generator bug and is not one.

## Local lint & hooks

Install `lefthook` and `mint` once to run Petrel's CI SwiftLint (`Scripts/run-swiftlint.sh`), pinned SwiftFormat `0.61.1`, hygiene (`print()`/`fputs()` and `Scripts/tests/check-app-specific-names.sh`), and Rust (`cargo fmt --check` on `pre-commit`, `cargo clippy -D warnings` on `pre-push`) gates locally:

```bash
brew install lefthook mint
mint bootstrap
lefthook install
```

Jujutsu (`jj`) does not invoke native git hooks automatically. Run the hooks manually before pushing:

```bash
lefthook run pre-commit
lefthook run pre-push
```

## Building and testing

To build the library and executables:

```bash
swift build
```

To run the test suite:

```bash
swift test
```

To run a specific test suite or test case:

```bash
swift test --filter ATProtoClientSimpleTests
```

## Documentation site

DocC is Petrel's API reference. To check that your doc comments build:

```bash
swift package generate-documentation
```

Every Swift example in the documentation is compiled in CI
(`Scripts/validate-documentation.sh`), so an example that stops matching the API fails the
build:

- In a guide or a DocC article, put `<!-- compile-example: some-name -->` on the line before
  the Swift fence. The example is compiled as a file of its own, so it needs its imports and
  has to be complete.
- In a `///` comment, a Swift fence is a fragment and may use values the prose introduces
  (`client`, `post`). If it does, say what they are in
  `Scripts/doc-comment-examples/contexts.json`: the key is the file and the position of the
  fence among that file's documentation comments (`Sources/Petrel/X.swift#2` is the second),
  `starts` is the example's first line, `parameters` declares the values, and `setup` holds
  any lines to run first. An application type the example refers to goes in `Support.swift`
  beside it. A fence that uses nothing from outside needs no entry.

To build the full static site, which is what the hosted documentation serves:

```bash
Scripts/publish-documentation.sh
```

That writes the site into `docs/` and prints a command for previewing it
locally. The generated output under `docs/` is not tracked, so building it does
not show up as a change. Hand-authored files in `docs/` — currently
`docs/cab-backend-contract.md` and `docs/releases/` — are tracked and are left
alone by the installer.

The site is published as a single commit on the `docs-site` branch, which shares
no ancestry with `main`:

```bash
Scripts/publish-documentation.sh --publish
jj git push --bookmark docs-site --allow-new
```

`--base-path` must match the URL the host serves the site from, because DocC
bakes that prefix into every asset reference. It defaults to `Petrel`, which
suits a project site served at `https://<host>/Petrel/`. Pass `--base-path ""`
for a site served at a domain root.

Generated documentation is deliberately kept off `main`. Tracking it once put
roughly 30,000 files and 160 MB into this repository's history, and a bulk
overwrite of `docs/` deleted a hand-written contract document as collateral.

## Generated code and architecture boundary

Petrel separates hand-written runtime architecture from schema-generated models and client endpoints.

- **Hand-written sources** live in `Sources/Petrel/` outside `Generated/` (such as `Auth/`, `Core/`, `Storage/`, and `Types/`). These files contain the networking transport, authentication state machines, token lifecycle, DPoP key management, and secure storage adapters.
- **Generated sources** live in `Sources/Petrel/Generated/`. These files are generated from AT Protocol Lexicon JSON definitions.

**Never edit files in `Sources/Petrel/Generated/` directly.** Hand-written edits to generated files will be overwritten on subsequent generator runs and will cause schema desynchronization. If a generated type or method needs changes:

1. Update the Lexicon JSON schema in `generator/lexicons/`, or
2. Update the Swift generator in `SwiftGenerator/` (for Swift) or the templates and Python modules in `generator/` (for Kotlin, Rust, or App Intents).

## Code generation workflow

Petrel uses manifest-driven generators: `petrel-gen-swift` (`SwiftGenerator/`) emits Swift bindings, and `generator/` (`run.py` / `petrel-gen`) emits Kotlin, Rust, and App Intents bindings. The canonical manifest is `generator/manifests/petrel-core.json`.

### Setting up the Python generator environment (Kotlin & Rust)

Set up a Python virtual environment with development dependencies:

```bash
python3 -m venv .build/generator-dev
.build/generator-dev/bin/pip install -r generator/requirements.txt
```

To run the generator test suites:

```bash
swift test --package-path SwiftGenerator
.build/generator-dev/bin/python -m unittest discover -s generator/tests -v
```

### Regenerating Swift, Kotlin, and Rust sources

To regenerate Swift sources from the manifest:

```bash
swift run --package-path SwiftGenerator petrel-gen-swift \
    --manifest generator/manifests/petrel-core.json
```

To regenerate Kotlin or Rust sources:

```bash
.build/generator-dev/bin/python run.py \
    --manifest generator/manifests/petrel-core.json \
    --language kotlin
.build/generator-dev/bin/python run.py \
    --manifest generator/manifests/petrel-core.json \
    --language rust
```

### Formatting generated code

After Swift code generation, you must run SwiftFormat over the generated sources:

```bash
swiftformat Sources/Petrel/Generated Sources/PetrelLexicon/Generated
```

To regenerate and format every manifest across Swift, Kotlin, and Rust in one step, run `Scripts/regenerate-generated.sh`.

## Adding or updating a lexicon

To add a new lexicon or update an existing lexicon:

1. Place or update the Lexicon JSON definition under `generator/lexicons/` in a directory hierarchy matching its NSID (for example, `generator/lexicons/app/bsky/feed/getPostThread.json`).
2. Verify that the namespace is not excluded in `generator/manifests/petrel-core.json`.
3. Regenerate Swift, Kotlin, and Rust projections:
   ```bash
   swift run --package-path SwiftGenerator petrel-gen-swift --manifest generator/manifests/petrel-core.json
   .build/generator-dev/bin/python run.py --manifest generator/manifests/petrel-core.json --language kotlin
   .build/generator-dev/bin/python run.py --manifest generator/manifests/petrel-core.json --language rust
   ```
   (Or run `Scripts/regenerate-generated.sh` to update all manifests and format Swift.)
4. Run `swiftformat Sources/Petrel/Generated Sources/PetrelLexicon/Generated` with the pinned formatter.
5. Run the tests for each affected SDK and inspect the generated diff.
6. Include the schema and its generated changes in your review.

## Code style

Petrel uses SwiftFormat with the settings defined in `.swiftformat`:

- **Indentation**: 4 spaces (`--indent 4`, `--tabwidth 4`).
- **Argument wrapping**: Wrap arguments before the first argument (`--wraparguments before-first`).
- **Collection wrapping**: Wrap collections before the first element (`--wrapcollections before-first`).
- **Unused arguments**: Strip unused closure argument names (`--stripunusedargs closure-only`).

General Swift guidelines:

- Write Swift 6 compliant code with complete concurrency safety.
- Model types using `Sendable`, actors, and immutable value semantics where appropriate.
- Use explicit types for domain primitives: `ATIdentifier`, `DID`, `Handle`, `CID`, `URI`, `ATProtocolURI`, `ATProtocolDate`, and `NSID`.
- Throw typed errors (for example `NetworkError`, `IdentityError`) rather than generic error wrappers, and never rewrite invalid input into a placeholder value.

## Writing tests

Each product has its own test target, `Tests/<Product>Tests/` (for example `Tests/PetrelTests/`, `Tests/PetrelCryptoTests/`). Official atproto interop vectors are vendored under `Tests/<Target>/Vectors/` and loaded with `Bundle.module`; tests iterate every valid and invalid file rather than copying values by hand. Petrel supports both Swift Testing (`import Testing`) and XCTest (`import XCTest`).

When writing tests:

- Use `@Suite` and `@Test` for new Swift Testing suites.
- Test async methods using `async throws` test functions.
- Verify both success paths and expected error throws using `#expect(throws:)`.

Example test structure using Swift Testing:

```swift
import Foundation
@testable import Petrel
import Testing

@Suite("Profile Retrieval Tests")
struct ProfileRetrievalTests {
    @Test("Unauthenticated client fetches public profile")
    func fetchPublicProfile() async throws {
        // The public AppView; a PDS such as bsky.social answers app.bsky.* only for signed-in users.
        let client = await ATProtoClient(baseURL: URL(string: "https://public.api.bsky.app")!)
        let actor = try ATIdentifier(string: "atproto.com")
        let (responseCode, profile) = try await client.app.bsky.actor.getProfile(
            input: AppBskyActorGetProfile.Parameters(actor: actor)
        )

        #expect(responseCode == 200)
        #expect(profile?.handle.description == "atproto.com")
    }

    @Test("Authenticated client initializes with OAuth config")
    func clientInitialization() async throws {
        let oauthConfig = OAuthConfig(
            clientId: "https://example.com/client-metadata.json",
            redirectUri: "https://example.com/callback",
            scope: "atproto transition:generic"
        )
        let client = try await ATProtoClient(
            oauthConfig: oauthConfig,
            namespace: "test-namespace"
        )

        let app = await client.app
        let com = await client.com
        let chat = await client.chat
        _ = (app, com, chat)
    }
}
```

## Submitting changes

Before opening a pull request:

1. Ensure all tests pass: `swift test` and `swift test --package-path SwiftGenerator`.
2. Ensure Python generator unit tests pass: `python3 -m unittest discover -s generator/tests -v`.
3. If you modified lexicons or generator code/templates, ensure the generated code is regenerated and formatted:
   ```bash
   Scripts/regenerate-generated.sh
   ```
4. Confirm that `git diff` shows no unintended formatting changes or stray files.
5. Provide a clear PR description explaining the motivation, changes made, and test commands executed.

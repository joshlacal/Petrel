#!/usr/bin/env bash

set -euo pipefail

ROOT=$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)
cd "$ROOT"

require_executable() {
  local name=$1
  local value=${!name:-}
  [[ -n $value && $value == /* && -x $value ]] || {
    echo "$name must name an absolute executable from the activated release toolchain" >&2
    exit 1
  }
}

require_executable RELEASE_SWIFT
require_executable PETREL_PYTHON

"$RELEASE_SWIFT" test --package-path SwiftGenerator
"$PETREL_PYTHON" -m unittest discover -s generator/tests -v
"$PETREL_PYTHON" -m compileall -q generator

Scripts/regenerate-generated.sh
Scripts/regenerate-generated.sh
git diff --exit-code -- Sources/Petrel/Generated Sources/PetrelLexicon/Generated Sources/PetrelOzone/Generated Sources/PetrelGroups/Generated Sources/PetrelGroupsInternal/Generated Tests/LexiconFixture/Generated
test -z "$(git status --porcelain --untracked-files=all -- Sources/Petrel/Generated Sources/PetrelLexicon/Generated Sources/PetrelOzone/Generated Sources/PetrelGroups/Generated Sources/PetrelGroupsInternal/Generated Tests/LexiconFixture/Generated)"

models_dir="$(mktemp -d)"
trap 'rm -rf "$models_dir"' EXIT

./SwiftGenerator/.build/release/petrel-gen-swift --manifest generator/manifests/petrel-core.json --model-only --model-out "$models_dir/core.json"
./SwiftGenerator/.build/release/petrel-gen-swift --manifest generator/manifests/petrel-ozone.json --model-only --model-out "$models_dir/ozone.json"
./SwiftGenerator/.build/release/petrel-gen-swift --manifest generator/manifests/petrel-groups.json --model-only --model-out "$models_dir/groups.json"
./SwiftGenerator/.build/release/petrel-gen-swift --manifest generator/manifests/petrel-groups-internal.json --model-only --model-out "$models_dir/groups-internal.json"
./SwiftGenerator/.build/release/petrel-gen-swift --manifest Tests/LexiconFixture/lexgen.json --model-only --model-out "$models_dir/fixture.json"

PETREL_LEXICON_MODEL="$models_dir/core.json" PYTHONPATH=generator "$PETREL_PYTHON" -m cli generate --manifest generator/manifests/petrel-core.json --language kotlin --check
PETREL_LEXICON_MODEL="$models_dir/ozone.json" PYTHONPATH=generator "$PETREL_PYTHON" -m cli generate --manifest generator/manifests/petrel-ozone.json --language kotlin --check
PETREL_LEXICON_MODEL="$models_dir/groups.json" PYTHONPATH=generator "$PETREL_PYTHON" -m cli generate --manifest generator/manifests/petrel-groups.json --language kotlin --check
PETREL_LEXICON_MODEL="$models_dir/groups-internal.json" PYTHONPATH=generator "$PETREL_PYTHON" -m cli generate --manifest generator/manifests/petrel-groups-internal.json --language kotlin --check

PETREL_LEXICON_MODEL="$models_dir/core.json" "$PETREL_PYTHON" run.py --manifest generator/manifests/petrel-core.json --language rust
PETREL_LEXICON_MODEL="$models_dir/core.json" "$PETREL_PYTHON" run.py --manifest generator/manifests/petrel-core.json --language rust
PETREL_LEXICON_MODEL="$models_dir/fixture.json" "$PETREL_PYTHON" run.py --manifest Tests/LexiconFixture/lexgen.json --language rust
PETREL_LEXICON_MODEL="$models_dir/fixture.json" "$PETREL_PYTHON" run.py --manifest Tests/LexiconFixture/lexgen.json --language rust
PETREL_LEXICON_MODEL="$models_dir/ozone.json" "$PETREL_PYTHON" run.py --manifest generator/manifests/petrel-ozone.json --language rust
PETREL_LEXICON_MODEL="$models_dir/ozone.json" "$PETREL_PYTHON" run.py --manifest generator/manifests/petrel-ozone.json --language rust
PETREL_LEXICON_MODEL="$models_dir/groups.json" "$PETREL_PYTHON" run.py --manifest generator/manifests/petrel-groups.json --language rust
PETREL_LEXICON_MODEL="$models_dir/groups.json" "$PETREL_PYTHON" run.py --manifest generator/manifests/petrel-groups.json --language rust

PETREL_LEXICON_MODEL="$models_dir/core.json" PYTHONPATH=generator "$PETREL_PYTHON" -m cli generate --manifest generator/manifests/petrel-core.json --language rust --check
PETREL_LEXICON_MODEL="$models_dir/fixture.json" PYTHONPATH=generator "$PETREL_PYTHON" -m cli generate --manifest Tests/LexiconFixture/lexgen.json --language rust --check
PETREL_LEXICON_MODEL="$models_dir/ozone.json" PYTHONPATH=generator "$PETREL_PYTHON" -m cli generate --manifest generator/manifests/petrel-ozone.json --language rust --check
PETREL_LEXICON_MODEL="$models_dir/groups.json" PYTHONPATH=generator "$PETREL_PYTHON" -m cli generate --manifest generator/manifests/petrel-groups.json --language rust --check

git diff --exit-code -- rust/petrel-api/src/generated rust/petrel-lexicon/src/generated rust/petrel-ozone/src/generated rust/petrel-groups/src/generated rust/petrel-lexicon-fixture/src/generated
test -z "$(git status --porcelain --untracked-files=all -- rust/petrel-api/src/generated rust/petrel-lexicon/src/generated rust/petrel-ozone/src/generated rust/petrel-groups/src/generated rust/petrel-lexicon-fixture/src/generated)"

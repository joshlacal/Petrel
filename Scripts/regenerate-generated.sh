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

require_absolute_path() {
  local name=$1
  local value=${!name:-}
  [[ -n $value && $value == /* ]] || {
    echo "$name must be an absolute path from the activated release toolchain" >&2
    exit 1
  }
}

require_executable PETREL_PYTHON
require_executable RELEASE_SWIFT

if [[ -n ${SWIFTFORMAT_BIN:-} ]]; then
  require_executable SWIFTFORMAT_BIN
else
  require_executable RELEASE_MINT
  require_executable RELEASE_XCODEBUILD
  require_executable RELEASE_XCRUN
  require_absolute_path DEVELOPER_DIR
  require_absolute_path MINT_PATH
  require_absolute_path MINT_LINK_PATH
fi

[[ $(command -v swift) == "$RELEASE_SWIFT" ]] || {
  echo "activated RELEASE_SWIFT is not first on PATH" >&2
  exit 1
}

if [[ -e $ROOT/.jj ]]; then
  if ! checkout_summary=$(jj diff --summary); then
    echo "unable to verify the local jj checkout" >&2
    exit 1
  fi
  test -z "$checkout_summary"
elif [[ -e $ROOT/.git ]]; then
  if ! checkout_summary=$(git status --porcelain --untracked-files=all); then
    echo "unable to verify the ephemeral Git-only checkout" >&2
    exit 1
  fi
  test -z "$checkout_summary"
else
  echo "regeneration requires a local jj checkout or ephemeral Git-only checkout" >&2
  exit 1
fi

# The core package (which also writes the Lexicon documents bundled into PetrelLexicon),
# the tools.ozone and org.atgrp overlay products, and the third-party fixture module that
# proves overlay output compiles. Every tree is committed post-format and must be a fixed
# point of this script.
"$RELEASE_SWIFT" build --package-path SwiftGenerator -c release
./SwiftGenerator/.build/release/petrel-gen-swift \
  --manifest generator/manifests/petrel-core.json
./SwiftGenerator/.build/release/petrel-gen-swift \
  --manifest generator/manifests/petrel-ozone.json
./SwiftGenerator/.build/release/petrel-gen-swift \
  --manifest generator/manifests/petrel-groups.json
./SwiftGenerator/.build/release/petrel-gen-swift \
  --manifest generator/manifests/petrel-groups-internal.json
./SwiftGenerator/.build/release/petrel-gen-swift \
  --manifest Tests/LexiconFixture/lexgen.json
if [[ -n ${SWIFTFORMAT_BIN:-} ]]; then
  "$SWIFTFORMAT_BIN" \
    Sources/Petrel/Generated Sources/PetrelLexicon/Generated Sources/PetrelOzone/Generated Sources/PetrelGroups/Generated Sources/PetrelGroupsInternal/Generated Tests/LexiconFixture/Generated
else
  "$RELEASE_MINT" run --executable swiftformat nicklockwood/SwiftFormat@0.61.1 \
    Sources/Petrel/Generated Sources/PetrelLexicon/Generated Sources/PetrelOzone/Generated Sources/PetrelGroups/Generated Sources/PetrelGroupsInternal/Generated Tests/LexiconFixture/Generated
fi

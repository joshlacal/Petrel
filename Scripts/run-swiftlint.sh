#!/usr/bin/env bash

set -euo pipefail

ROOT=$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)
TOOLS_ROOT="$ROOT/.build/release-tools"
DOWNLOAD_ROOT="$TOOLS_ROOT/downloads"
SWIFTLINT_VERSION=0.65.1
SWIFTLINT_ARCHIVE="$DOWNLOAD_ROOT/swiftlint-${SWIFTLINT_VERSION}.zip"
SWIFTLINT_URL="https://github.com/realm/SwiftLint/releases/download/${SWIFTLINT_VERSION}/portable_swiftlint.zip"
SWIFTLINT_SHA256=c1e429b0599cf1b516f369a2d9ec04eaf0e436f3c12b637df8851fa52ff694d0
SWIFTLINT_REPOSITORY=https://github.com/realm/SwiftLint.git
SWIFTLINT_TAG="refs/tags/${SWIFTLINT_VERSION}"
SWIFTLINT_COMMIT=488642e6fc30e5ffc2b5eb24707bf1c7801f3f19
SWIFTLINT_DIR="$TOOLS_ROOT/swiftlint-${SWIFTLINT_VERSION}"
SWIFTLINT_BIN="$SWIFTLINT_DIR/swiftlint"

resolve_tag() {
  local repository=$1
  local tag=$2
  local expected=$3
  local output actual resolved_ref line_count
  output=$(/usr/bin/git ls-remote "$repository" "$tag")
  line_count=$(printf '%s\n' "$output" | /usr/bin/awk 'NF { count += 1 } END { print count + 0 }')
  [[ $line_count == 1 ]] || {
    echo "expected exactly one resolution for $repository $tag" >&2
    return 1
  }
  read -r actual resolved_ref <<<"$output"
  [[ $resolved_ref == "$tag" && $actual == "$expected" ]] || {
    echo "tag provenance mismatch for $repository $tag" >&2
    return 1
  }
}

if [[ ! -x $SWIFTLINT_BIN ]]; then
  resolve_tag "$SWIFTLINT_REPOSITORY" "$SWIFTLINT_TAG" "$SWIFTLINT_COMMIT"
  mkdir -p "$DOWNLOAD_ROOT" "$SWIFTLINT_DIR"
  if [[ -e $SWIFTLINT_ARCHIVE ]]; then
    [[ -f $SWIFTLINT_ARCHIVE ]] || {
      echo "SwiftLint archive path is not a regular file: $SWIFTLINT_ARCHIVE" >&2
      exit 1
    }
  else
    download="$SWIFTLINT_ARCHIVE.download.$$.${RANDOM}"
    /usr/bin/curl -fL --proto '=https' --tlsv1.2 --retry 3 --retry-all-errors \
      --retry-max-time 60 -o "$download" "$SWIFTLINT_URL"
    actual_download_sha=$(/usr/bin/shasum -a 256 "$download" | /usr/bin/awk '{print $1}')
    [[ $actual_download_sha == "$SWIFTLINT_SHA256" ]] || {
      mv "$download" "$download.bad-sha256"
      echo "SwiftLint archive SHA-256 mismatch" >&2
      exit 1
    }
    mv "$download" "$SWIFTLINT_ARCHIVE"
  fi
  actual_archive_sha=$(/usr/bin/shasum -a 256 "$SWIFTLINT_ARCHIVE" | /usr/bin/awk '{print $1}')
  [[ $actual_archive_sha == "$SWIFTLINT_SHA256" ]] || {
    echo "cached SwiftLint archive SHA-256 mismatch" >&2
    exit 1
  }
  extraction="$TOOLS_ROOT/swiftlint-extraction.$$.${RANDOM}"
  mkdir -p "$extraction"
  /usr/bin/unzip -qq "$SWIFTLINT_ARCHIVE" -d "$extraction"
  [[ -f $extraction/swiftlint ]] || {
    echo "official SwiftLint archive did not contain the swiftlint binary" >&2
    exit 1
  }
  chmod 0755 "$extraction/swiftlint"
  mv "$extraction/swiftlint" "$SWIFTLINT_BIN"
  mv "$extraction" "${TMPDIR:-/tmp}/petrel-swiftlint-extraction.$$.${RANDOM}"
fi

[[ $("$SWIFTLINT_BIN" version | /usr/bin/tr -d '\r\n') == "$SWIFTLINT_VERSION" ]] || {
  echo "release SwiftLint is not exactly $SWIFTLINT_VERSION" >&2
  exit 1
}

cd "$ROOT"
REPORT_FILE="$(mktemp)"
trap 'rm -f "$REPORT_FILE"' EXIT

PYTHON_BIN="${PETREL_PYTHON:-python3}"
SWIFTLINT_RC=0
if [[ $# -gt 0 ]]; then
  "$SWIFTLINT_BIN" lint --reporter json --quiet --force-exclude -- "$@" > "$REPORT_FILE" || SWIFTLINT_RC=$?
  if [[ "$SWIFTLINT_RC" -ne 0 ]] && [[ "$SWIFTLINT_RC" -ne 2 ]]; then
    echo "ERROR: swiftlint exited unexpectedly with status ${SWIFTLINT_RC}." >&2
    exit "$SWIFTLINT_RC"
  fi
  "$PYTHON_BIN" "$ROOT/Scripts/check-swiftlint-baseline.py" \
    --check \
    --budget .swiftlint-budget.json \
    --report "$REPORT_FILE" \
    --files "$@"
else
  "$SWIFTLINT_BIN" lint --reporter json --quiet > "$REPORT_FILE" || SWIFTLINT_RC=$?
  if [[ "$SWIFTLINT_RC" -ne 0 ]] && [[ "$SWIFTLINT_RC" -ne 2 ]]; then
    echo "ERROR: swiftlint exited unexpectedly with status ${SWIFTLINT_RC}." >&2
    exit "$SWIFTLINT_RC"
  fi
  "$PYTHON_BIN" "$ROOT/Scripts/check-swiftlint-baseline.py" \
    --check \
    --budget .swiftlint-budget.json \
    --report "$REPORT_FILE"
fi

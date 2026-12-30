#!/usr/bin/env bash
# Shared SwiftFormat runner for both lefthook and GitHub Actions CI.
#
# Resolves the checksum-pinned SwiftFormat 0.61.1 binary via
# Scripts/install-swiftformat.sh (cached under .build/release-tools locally or
# $RUNNER_TEMP in CI) and runs either full-repo lint (no file args) or
# file-scoped lint (staged/explicit paths). Pass --fix as the first argument
# to format files in place using the pinned binary.
#
# Usage:
#   Scripts/run-swiftformat.sh                  # full-repo --lint (CI)
#   Scripts/run-swiftformat.sh <file1> [...]    # file-scoped --lint (pre-commit)
#   Scripts/run-swiftformat.sh --fix [files...] # format in place

set -euo pipefail

FIX_MODE=0
if [[ $# -gt 0 && "$1" == "--fix" ]]; then
  FIX_MODE=1
  shift
fi

ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
SWIFTFORMAT_DIR="$("$ROOT/Scripts/install-swiftformat.sh" --print-dir)"
SWIFTFORMAT_BIN="$SWIFTFORMAT_DIR/swiftformat"

cd "$ROOT"

if [[ "$FIX_MODE" -eq 1 ]]; then
  if [[ $# -eq 0 ]]; then
    exec "$SWIFTFORMAT_BIN" Sources Tests
  else
    exec "$SWIFTFORMAT_BIN" "$@"
  fi
else
  if [[ $# -eq 0 ]]; then
    exec "$SWIFTFORMAT_BIN" Sources Tests --lint
  else
    exec "$SWIFTFORMAT_BIN" --lint "$@"
  fi
fi

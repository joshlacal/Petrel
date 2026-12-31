#!/usr/bin/env bash
# Shared 40-character commit SHA pin check for GitHub Actions workflows and composite actions.
#
# Used by both `.github/workflows/supply-chain-guardrails.yml` and `lefthook.yml`.
#
# Usage:
#   Scripts/check-workflow-sha-pins.sh [file1 ...]

set -euo pipefail

shopt -s nullglob

if [[ $# -gt 0 ]]; then
  files=("$@")
else
  ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
  cd "$ROOT"
  files=(.github/workflows/*.yml .github/actions/*/action.yml)
fi

if [[ ${#files[@]} -eq 0 ]]; then
  echo "No workflow or composite action YAML files found." >&2
  exit 1
fi

unpinned="$(grep -nE '^[[:space:]]*(-[[:space:]]*)?uses:[[:space:]]*[^.[:space:]][^@[:space:]]*@' "${files[@]}" \
  | grep -vE 'uses:[[:space:]]*[^@[:space:]]+@[0-9a-f]{40}([[:space:]]|$)' || true)"
if [[ -n "$unpinned" ]]; then
  echo "Pin these actions to a full commit SHA (add the version as a comment):" >&2
  echo "$unpinned" >&2
  exit 1
fi

echo "Every action is pinned to a commit SHA"

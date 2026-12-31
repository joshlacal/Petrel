#!/usr/bin/env bash
# Install and verify the checksum-pinned SwiftFormat binary.
#
# Verifies the upstream git tag commit SHA, verifies the platform-specific
# SwiftFormat archive SHA-256 digest, extracts the binary, and checks
# `swiftformat --version` before returning.
#
# Usage:
#   Scripts/install-swiftformat.sh [--print-dir]

set -euo pipefail

PRINT_DIR=0
while [[ $# -gt 0 ]]; do
  case "$1" in
    --print-dir)
      PRINT_DIR=1
      shift
      ;;
    *)
      echo "Unknown argument: $1" >&2
      exit 2
      ;;
  esac
done

ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
TOOLS_ROOT="${SWIFTFORMAT_TOOLS_ROOT:-${RUNNER_TEMP:-$ROOT/.build/release-tools}}"
DOWNLOAD_ROOT="$TOOLS_ROOT/downloads"
SWIFTFORMAT_VERSION="0.61.1"
SWIFTFORMAT_REPOSITORY="https://github.com/nicklockwood/SwiftFormat.git"
SWIFTFORMAT_TAG="refs/tags/${SWIFTFORMAT_VERSION}"
SWIFTFORMAT_COMMIT="a5fa7a6a57abeb834df1b3fa43ea9133137d5ade"

OS_NAME="$(uname -s)"
ARCH_NAME="$(uname -m)"
case "$OS_NAME:$ARCH_NAME" in
  Darwin:*)
    SWIFTFORMAT_PLATFORM="macos"
    SWIFTFORMAT_ASSET="swiftformat.zip"
    SWIFTFORMAT_EXTRACTED_BIN="swiftformat"
    SWIFTFORMAT_SHA256="b990400779aceb7d7020796eb9ba814d4480543f671d38fc0ff48cb72f04c584"
    ;;
  Linux:x86_64 | Linux:amd64)
    SWIFTFORMAT_PLATFORM="linux-amd64"
    SWIFTFORMAT_ASSET="swiftformat_linux.zip"
    SWIFTFORMAT_EXTRACTED_BIN="swiftformat_linux"
    SWIFTFORMAT_SHA256="7bc8706e3fd51963f1f29eb99098ebdf482f3497fa527c68e6cf75cbee29c77a"
    ;;
  *)
    echo "Unsupported platform for SwiftFormat: $OS_NAME/$ARCH_NAME" >&2
    exit 1
    ;;
esac

SWIFTFORMAT_ARCHIVE="$DOWNLOAD_ROOT/swiftformat-${SWIFTFORMAT_VERSION}-${SWIFTFORMAT_PLATFORM}.zip"
SWIFTFORMAT_URL="https://github.com/nicklockwood/SwiftFormat/releases/download/${SWIFTFORMAT_VERSION}/${SWIFTFORMAT_ASSET}"
SWIFTFORMAT_DIR="$TOOLS_ROOT/swiftformat-${SWIFTFORMAT_VERSION}-${SWIFTFORMAT_PLATFORM}"
SWIFTFORMAT_BIN="$SWIFTFORMAT_DIR/swiftformat"

sha256_file() {
  if command -v sha256sum >/dev/null 2>&1; then
    sha256sum "$1" | awk '{print $1}'
  else
    shasum -a 256 "$1" | awk '{print $1}'
  fi
}

resolve_tag() {
  local repository="$1"
  local tag="$2"
  local expected="$3"
  local output actual resolved_ref line_count
  output="$(git ls-remote "$repository" "$tag")"
  line_count="$(printf '%s\n' "$output" | awk 'NF { count += 1 } END { print count + 0 }')"
  if [[ "$line_count" != "1" ]]; then
    echo "expected exactly one resolution for $repository $tag" >&2
    return 1
  fi
  read -r actual resolved_ref <<<"$output"
  if [[ "$resolved_ref" != "$tag" || "$actual" != "$expected" ]]; then
    echo "tag provenance mismatch for $repository $tag (got ${actual:-empty}, expected $expected)" >&2
    return 1
  fi
}

if [[ ! -x "$SWIFTFORMAT_BIN" ]]; then
  resolve_tag "$SWIFTFORMAT_REPOSITORY" "$SWIFTFORMAT_TAG" "$SWIFTFORMAT_COMMIT"
  mkdir -p "$DOWNLOAD_ROOT" "$SWIFTFORMAT_DIR"
  if [[ -e "$SWIFTFORMAT_ARCHIVE" ]]; then
    if [[ ! -f "$SWIFTFORMAT_ARCHIVE" ]]; then
      echo "SwiftFormat archive path is not a regular file: $SWIFTFORMAT_ARCHIVE" >&2
      exit 1
    fi
  else
    download="$SWIFTFORMAT_ARCHIVE.download.$$.${RANDOM}"
    curl -fsSL --proto '=https' --tlsv1.2 --retry 3 --retry-all-errors \
      --retry-max-time 60 -o "$download" "$SWIFTFORMAT_URL"
    actual_download_sha="$(sha256_file "$download")"
    if [[ "$actual_download_sha" != "$SWIFTFORMAT_SHA256" ]]; then
      rm -f "$download"
      echo "SwiftFormat archive SHA-256 mismatch (got $actual_download_sha, expected $SWIFTFORMAT_SHA256)" >&2
      exit 1
    fi
    mv "$download" "$SWIFTFORMAT_ARCHIVE"
  fi
  actual_archive_sha="$(sha256_file "$SWIFTFORMAT_ARCHIVE")"
  if [[ "$actual_archive_sha" != "$SWIFTFORMAT_SHA256" ]]; then
    echo "cached SwiftFormat archive SHA-256 mismatch (got $actual_archive_sha, expected $SWIFTFORMAT_SHA256)" >&2
    exit 1
  fi
  extraction="$TOOLS_ROOT/swiftformat-extraction.$$.${RANDOM}"
  trap 'rm -rf "$extraction"' EXIT
  mkdir -p "$extraction"
  unzip -qq "$SWIFTFORMAT_ARCHIVE" -d "$extraction"
  if [[ ! -f "$extraction/$SWIFTFORMAT_EXTRACTED_BIN" ]]; then
    echo "official SwiftFormat archive did not contain the $SWIFTFORMAT_EXTRACTED_BIN binary" >&2
    exit 1
  fi
  chmod 0755 "$extraction/$SWIFTFORMAT_EXTRACTED_BIN"
  mv "$extraction/$SWIFTFORMAT_EXTRACTED_BIN" "$SWIFTFORMAT_BIN"
  rm -rf "$extraction"
  trap - EXIT
fi

actual_version="$("$SWIFTFORMAT_BIN" --version | tr -d '\r\n')"
if [[ "$actual_version" != "$SWIFTFORMAT_VERSION" ]]; then
  echo "installed SwiftFormat version mismatch (got $actual_version, expected $SWIFTFORMAT_VERSION)" >&2
  exit 1
fi

if [[ "$PRINT_DIR" -eq 1 ]]; then
  echo "Verified SwiftFormat $actual_version at $SWIFTFORMAT_BIN" >&2
  printf '%s\n' "$SWIFTFORMAT_DIR"
else
  echo "Verified SwiftFormat $actual_version at $SWIFTFORMAT_BIN"
fi

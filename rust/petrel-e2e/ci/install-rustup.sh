#!/usr/bin/env bash
set -euo pipefail

# x86_64-unknown-linux-gnu, on both the Ubuntu runner and the Swift container.
rustup_version=1.29.2
rustup_sha256=5be191e8c70a5007074254cb74d78dbfdd25cd5a61c27de7b8e5410122ec24f4
rust_dir=$(cd "$(dirname "${BASH_SOURCE[0]}")/../.." && pwd)
install_dir="${RUNNER_TEMP}/petrel-rustup"
mkdir -p "$install_dir"
installer="${install_dir}/rustup-init"
curl --proto '=https' --tlsv1.2 --fail --silent --show-error --location --retry 3 \
  --output "$installer" \
  "https://static.rust-lang.org/rustup/archive/${rustup_version}/x86_64-unknown-linux-gnu/rustup-init"
printf '%s  %s\n' "$rustup_sha256" "$installer" | sha256sum --check
chmod +x "$installer"

# Isolate this install from any Rust preinstalled on the runner, then install
# and set the toolchain pinned in rust/rust-toolchain.toml as the default so
# tools invoked from the repository root (such as Swatinem/rust-cache running
# `rustc -vV`) resolve the pinned compiler.
export CARGO_HOME="${install_dir}/cargo"
export RUSTUP_HOME="${install_dir}/toolchains"
RUSTUP_INIT_SKIP_PATH_CHECK=yes "$installer" -y --no-modify-path \
  --profile minimal --default-toolchain none
export PATH="${CARGO_HOME}/bin:${PATH}"

(cd "$rust_dir" && "${CARGO_HOME}/bin/rustup" install --no-self-update)
active_toolchain=$(cd "$rust_dir" && "${CARGO_HOME}/bin/rustup" show active-toolchain | awk 'NR == 1 { print $1 }')
if [[ -z "$active_toolchain" ]]; then
  echo "Failed to resolve active toolchain from ${rust_dir}/rust-toolchain.toml" >&2
  exit 1
fi
"${CARGO_HOME}/bin/rustup" default "$active_toolchain"

{
  printf 'CARGO_HOME=%s\n' "$CARGO_HOME"
  printf 'RUSTUP_HOME=%s\n' "$RUSTUP_HOME"
} >> "$GITHUB_ENV"
printf '%s\n' "${CARGO_HOME}/bin" >> "$GITHUB_PATH"

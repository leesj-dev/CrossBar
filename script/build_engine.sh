#!/usr/bin/env bash
# Builds the usage engine and prints the path of the binary. Needs rustup; rust-toolchain.toml picks the
# toolchain. With ENGINE_TARGETS (Rust target triples, space separated) it builds each one and joins them
# into one universal binary.
set -euo pipefail
cd "$(dirname "$0")/../engine"
# Homebrew's rustup is keg-only.
command -v cargo >/dev/null || PATH="/opt/homebrew/opt/rustup/bin:/usr/local/opt/rustup/bin:$HOME/.cargo/bin:$PATH"
command -v cargo >/dev/null || { echo "build_engine: install rustup first (brew install rustup)" >&2; exit 1; }
if [ -z "${ENGINE_TARGETS:-}" ]; then
  cargo build --release --locked >&2
  echo "$PWD/target/release/crossbar-engine"
  exit 0
fi
parts=()
for target in $ENGINE_TARGETS; do
  rustup target add "$target" >&2
  cargo build --release --locked --target "$target" >&2
  parts+=("$PWD/target/$target/release/crossbar-engine")
done
mkdir -p target/universal-apple-darwin/release
lipo -create "${parts[@]}" -output target/universal-apple-darwin/release/crossbar-engine
echo "$PWD/target/universal-apple-darwin/release/crossbar-engine"

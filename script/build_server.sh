#!/usr/bin/env bash
# Builds the phone page and the server that contains it, and prints the path of the binary. Needs rustup and
# Node.js. With ENGINE_TARGETS (Rust target triples, space separated) it builds each one and joins them into
# one universal binary.
set -euo pipefail
cd "$(dirname "$0")/../web"
if ! command -v npm >/dev/null; then
  # Only prereleases have a hyphen in their version.
  newest="$( (cd "$HOME/.nvm/versions/node" && ls) 2>/dev/null | grep -v '[-]' | sort -V | tail -1 || true)"
  for folder in /opt/homebrew/bin /usr/local/bin "$HOME/.nvm/versions/node/$newest/bin"; do
    if [ -x "$folder/npm" ]; then PATH="$folder:$PATH"; break; fi
  done
fi
command -v npm >/dev/null || { echo "build_server: install Node.js first (brew install node)" >&2; exit 1; }
npm ci --ignore-scripts --no-audit --no-fund >&2
npm run build >&2

cd ../server
# Homebrew's rustup is keg-only.
command -v cargo >/dev/null || PATH="/opt/homebrew/opt/rustup/bin:/usr/local/opt/rustup/bin:$HOME/.cargo/bin:$PATH"
command -v cargo >/dev/null || { echo "build_server: install rustup first (brew install rustup)" >&2; exit 1; }
if [ -z "${ENGINE_TARGETS:-}" ]; then
  cargo build --release --locked >&2
  echo "$PWD/target/release/crossbar-server"
  exit 0
fi
parts=()
for target in $ENGINE_TARGETS; do
  rustup target add "$target" >&2
  cargo build --release --locked --target "$target" >&2
  parts+=("$PWD/target/$target/release/crossbar-server")
done
mkdir -p target/universal-apple-darwin/release
lipo -create "${parts[@]}" -output target/universal-apple-darwin/release/crossbar-server
echo "$PWD/target/universal-apple-darwin/release/crossbar-server"

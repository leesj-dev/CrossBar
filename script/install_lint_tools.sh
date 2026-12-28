#!/usr/bin/env bash
# Installs the pinned SwiftFormat and SwiftLint into .build/lint-tools/bin.
# Does nothing when the pinned versions are already there.
#
# Usage: script/install_lint_tools.sh
set -euo pipefail

SWIFTFORMAT_VERSION="0.63.1"
SWIFTFORMAT_SHA256="385ef1a263ba28685157b98c5536b9c9105e124518f28b7ef8a2bee4b167eaeb"
SWIFTLINT_VERSION="0.65.1"
SWIFTLINT_SHA256="c1e429b0599cf1b516f369a2d9ec04eaf0e436f3c12b637df8851fa52ff694d0"

ROOT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
BIN_DIR="$ROOT_DIR/.build/lint-tools/bin"
mkdir -p "$BIN_DIR"

WORK_DIR="$(mktemp -d)"
trap 'rm -rf "$WORK_DIR"' EXIT

# install NAME VERSION SHA256 URL
install_tool() {
  local name="$1" version="$2" sha256="$3" url="$4"
  local tool="$BIN_DIR/$name-$version"
  if [[ ! -x "$tool" ]]; then
    echo "==> $name $version" >&2
    curl -fsSL --retry 3 -o "$WORK_DIR/$name.zip" "$url"
    if ! echo "$sha256  $WORK_DIR/$name.zip" | shasum -a 256 -c - >/dev/null; then
      echo "install_lint_tools: the checksum of $name $version doesn't match" >&2
      exit 1
    fi
    unzip -q "$WORK_DIR/$name.zip" "$name" -d "$WORK_DIR"
    chmod +x "$WORK_DIR/$name"
    mv "$WORK_DIR/$name" "$tool"
  fi
  ln -sf "$name-$version" "$BIN_DIR/$name"
}

install_tool swiftformat "$SWIFTFORMAT_VERSION" "$SWIFTFORMAT_SHA256" \
  "https://github.com/nicklockwood/SwiftFormat/releases/download/$SWIFTFORMAT_VERSION/swiftformat.zip"
install_tool swiftlint "$SWIFTLINT_VERSION" "$SWIFTLINT_SHA256" \
  "https://github.com/realm/SwiftLint/releases/download/$SWIFTLINT_VERSION/portable_swiftlint.zip"

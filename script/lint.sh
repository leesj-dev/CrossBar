#!/usr/bin/env bash
# Checks the format and the code of the app (SwiftFormat, SwiftLint) and of the page (oxfmt, oxlint,
# svelte-check). Runs every check even when one fails, and fails at the end if any did.
#
# Usage: script/lint.sh           check everything, change nothing
#        script/lint.sh swift     only the app
#        script/lint.sh web       only the page; needs Node.js
#        script/lint.sh format    rewrite the Swift and page sources in the format
set -uo pipefail
cd "$(dirname "$0")/.."

BIN_DIR=".build/lint-tools/bin"
failed=()

check() {
  local name="$1"
  shift
  echo "==> $name"
  "$@" || failed+=("$name")
}

prepare_swift() {
  script/install_lint_tools.sh || exit 1
}

prepare_web() {
  command -v npm >/dev/null || { echo "lint: install Node.js first (brew install node)" >&2; exit 1; }
  if [ ! -x web/node_modules/.bin/oxlint ] || [ ! -x web/node_modules/.bin/oxfmt ]; then
    (cd web && npm ci --ignore-scripts --no-audit --no-fund) || exit 1
  fi
}

lint_swift() {
  prepare_swift
  check SwiftFormat "$BIN_DIR/swiftformat" Package.swift Sources Tests --lint
  check SwiftLint "$BIN_DIR/swiftlint" lint --strict --quiet
}

lint_web() {
  prepare_web
  check oxfmt npm --prefix web run --silent format:check
  check oxlint npm --prefix web run --silent lint
  check svelte-check npm --prefix web run --silent check
}

case "${1:-all}" in
  all) lint_swift; lint_web ;;
  swift) lint_swift ;;
  web) lint_web ;;
  format)
    prepare_swift
    prepare_web
    check SwiftFormat "$BIN_DIR/swiftformat" Package.swift Sources Tests
    check oxfmt npm --prefix web run --silent format
    ;;
  *) echo "usage: script/lint.sh [swift|web|format]" >&2; exit 2 ;;
esac

if [ ${#failed[@]} -gt 0 ]; then
  echo "lint: failed: ${failed[*]}" >&2
  exit 1
fi
echo "lint: OK"

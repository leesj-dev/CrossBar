#!/usr/bin/env bash
# Runs every check and reports the failures together.
set -uo pipefail
cd "$(dirname "$0")/.." || exit 1
failed=()

check() {
  local name="$1"
  shift
  echo "==> $name"
  "$@" || failed+=("$name")
}

engine_tests() {
  (cd engine && cargo test --locked)
}

page_tests() {
  (cd web && npm test)
}

# Homebrew's rustup is keg-only.
command -v cargo >/dev/null || PATH="/opt/homebrew/opt/rustup/bin:/usr/local/opt/rustup/bin:$HOME/.cargo/bin:$PATH"
# Left over in the shell, these would take the keyboard, rewrite the expected files or build the engine elsewhere.
unset CROSSBAR_FOCUS_TESTS UPDATE_FIXTURES CARGO_TARGET_DIR
check "engine build" env ENGINE_TARGETS= script/build_engine.sh
check "Swift imports" script/check_imports.py
check "Swift tests" env CROSSBAR_REQUIRE_ENGINE=1 script/test_quiet.sh
check "engine tests" engine_tests
# Lint installs the page dependencies on a fresh checkout.
check lint script/lint.sh
check "page tests" page_tests

echo "check: focus tests (CROSSBAR_FOCUS_TESTS=1) were not run"
if [ ${#failed[@]} -gt 0 ]; then
  echo "check: failed: ${failed[*]}" >&2
  exit 1
fi
echo "check: OK"

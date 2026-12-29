#!/usr/bin/env bash
# Runs the test suite without letting it take the keyboard. The tests host real windows in the
# xctest process on this Mac while its owner works in another app; this script watches the frontmost
# app throughout the run and fails when a test process ever came to the front. It also notes when the
# frontmost app at the end is not the one at the start, which is the owner switching apps as often as
# not, so that alone fails nothing. It is the only way to run tests on a Mac someone is using.
# Arguments go to `swift test` (for example --filter DashboardSectionTests).
#
# Usage: script/test_quiet.sh [swift test arguments]
set -uo pipefail

if [ "${CI:-}" = true ]; then
  echo "test_quiet: CI=true, running without watching the front app"
  exec nice -n 19 swift test -j 2 "$@"
fi

front_app() {
  # macOS 27 returns a full app record even for -only name.
  lsappinfo info -only name "$(lsappinfo front)" | sed -nE \
    -e 's/^"LSDisplayName"="(.*)"$/\1/p' \
    -e 's/^"(.*)" ASN:[^ ]+: \(in front\).*$/\1/p'
}

before="$(front_app)"
[ -n "$before" ] || { echo "test_quiet: could not read the front app" >&2; exit 1; }
seen="$(mktemp -t test_quiet)" || exit 1
is_test_process() {
  case "$1" in
    xctest|swiftpm-testing-helper|swift-*) return 0 ;;
    *) return 1 ;;
  esac
}
(
  trap 'kill $! 2>/dev/null; exit 0' TERM
  while true; do
    app="$(front_app)"
    is_test_process "$app" && echo "$app" >> "$seen"
    sleep 0.2 & wait $!
  done
) 2>/dev/null &
watcher=$!
disown "$watcher"
trap 'kill "$watcher" 2>/dev/null; rm -f "$seen"' EXIT

nice -n 19 swift test -j 2 "$@"
status=$?

after="$(front_app)"
is_test_process "$after" && echo "$after" >> "$seen"
if [ -s "$seen" ]; then
  echo "test_quiet: the suite took the keyboard: $(sort -u "$seen" | tr '\n' ' ')came to the front (suite exit $status)" >&2
  [ "$status" -eq 0 ] || exit "$status"
  exit 2
fi
if [ "$before" != "$after" ]; then
  echo "test_quiet: the frontmost app changed from '$before' to '$after' during the run, with no test process in front"
else
  echo "test_quiet: the frontmost app stayed '$before'"
fi
exit $status

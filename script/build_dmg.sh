#!/usr/bin/env bash
# Builds the release of the version in VERSION into dist/release/: CrossBar.app (universal, signed with
# "CrossBar Self-Signed"), CrossBar-<version>.dmg, and appcast.xml for Sparkle. Upload the .dmg and
# appcast.xml to the GitHub release tagged v<version>; the app reads the appcast of the latest release.
# The appcast carries docs/releases/<version>.md, which the update window shows.
#
# Needs, once per Mac: script/make_signing_identity.sh, and the Sparkle key in the login keychain under
# the account "crossbar" (.build/artifacts/sparkle/Sparkle/bin/generate_keys --account crossbar). The
# key's public half is script/sparkle_public_key.txt; a release signed with another key cannot update
# the copies already installed.
#
# With --local, it builds a copy for this Mac only: signed with this Mac's own "CrossBar Self-Signed"
# identity, without the appcast, so it never checks for updates and needs no Sparkle key.
#
# Usage: script/build_dmg.sh [--local]
set -euo pipefail
ROOT="$(cd "$(dirname "$0")/.." && pwd)"
VERSION="$(tr -d '[:space:]' < "$ROOT/VERSION")"
OUT="$ROOT/dist/release"
REPO_URL="https://github.com/leesj-dev/CrossBar"
SPARKLE_BIN="$ROOT/.build/artifacts/sparkle/Sparkle/bin"

LOCAL=""
case "${1:-}" in
  "") ;;
  --local) LOCAL=1 ;;
  *) echo "usage: script/build_dmg.sh [--local]" >&2; exit 2 ;;
esac

NOTES="$ROOT/docs/releases/$VERSION.md"
if [ -z "$LOCAL" ] && [ ! -s "$NOTES" ]; then
  echo "error: write the release notes in docs/releases/$VERSION.md first" >&2
  exit 1
fi

rm -rf "$OUT"
mkdir -p "$OUT"
RELEASE_VERSION="$VERSION" BUNDLE_ID="io.github.leesj-dev.crossbar" DIST_DIR="$OUT" NO_UPDATES="$LOCAL" \
  "$ROOT/script/build_and_run.sh" build

if [ -z "$LOCAL" ]; then
  EXPECTED_KEY="$(cat "$ROOT/script/sparkle_public_key.txt")"
  if [ "$("$SPARKLE_BIN/generate_keys" --account crossbar -p 2>/dev/null)" != "$EXPECTED_KEY" ]; then
    echo "error: the Sparkle key in the keychain does not match script/sparkle_public_key.txt" >&2
    echo "       (to build a copy for this Mac only, run script/build_dmg.sh --local)" >&2
    exit 1
  fi
fi

echo "==> packing CrossBar-$VERSION.dmg"
DMG="$OUT/CrossBar-$VERSION.dmg"
STAGE="$(mktemp -d)"
trap 'rm -rf "$STAGE"' EXIT
ditto "$OUT/CrossBar.app" "$STAGE/CrossBar.app"
ln -s /Applications "$STAGE/Applications"
hdiutil create -volname "CrossBar $VERSION" -srcfolder "$STAGE" -fs HFS+ -format UDZO -quiet "$DMG"
/usr/bin/codesign --force --sign "CrossBar Self-Signed" "$DMG"
echo "$DMG"
[ -n "$LOCAL" ] && exit 0

echo "==> writing appcast.xml"
# generate_appcast reads every archive in a folder; this one holds only the new release.
UPDATES="$STAGE/updates"
mkdir "$UPDATES"
cp "$DMG" "$UPDATES/"
# Notes with the archive's name are the ones of that release.
cp "$NOTES" "$UPDATES/CrossBar-$VERSION.md"
"$SPARKLE_BIN/generate_appcast" --account crossbar --maximum-deltas 0 --link "$REPO_URL" --embed-release-notes \
  --download-url-prefix "$REPO_URL/releases/download/v$VERSION/" -o "$OUT/appcast.xml" "$UPDATES"

echo "$OUT/appcast.xml"

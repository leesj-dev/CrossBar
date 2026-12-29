#!/usr/bin/env bash
set -euo pipefail

# Builds CrossBar, stages a signed .app bundle under dist/, and launches it in place — no install
# to /Applications. The dev build:
#   - is signed with a stable Apple Development identity, so keychain/permission grants stick across
#     rebuilds (macOS keys those to the signing identity + bundle id, not the install location);
#   - uses its own bundle id (io.github.leesj-dev.crossbar.dev), so it never touches the real installed
#     app's settings or keychain. To run against the real app's data instead, set BUNDLE_ID to
#     io.github.leesj-dev.crossbar below;
#   - has no appcast, so it never checks for updates.
#
# A release build (RELEASE_VERSION set; script/build_dmg.sh sets it) is universal, carries Sparkle's
# appcast URL and public key, and is signed with the self-signed "CrossBar Self-Signed" identity
# (script/make_signing_identity.sh) without the debugging entitlement. NO_UPDATES=1 leaves out the
# appcast, for a copy someone builds and signs on their own Mac.
#
# Usage: script/build_and_run.sh [run|build|logs|verify]
# Env:   CODESIGN_IDENTITY  override signing identity (exact name or hash)
#        CONFIG             "release" (default) or "debug"
#        BUNDLE_ID          defaults to io.github.leesj-dev.crossbar.dev
#        DIST_DIR           where the app is staged (default dist/)
#        RELEASE_VERSION    build a release with this version, for example 0.1.0
#        NO_UPDATES         set to 1 to build a release that never checks for updates

MODE="${1:-run}"
CONFIG="${CONFIG:-release}"

TARGET_NAME="CrossBar"                 # SwiftPM target / binary name
APP_DISPLAY="CrossBar"                 # user-facing app name
BUNDLE_ID="${BUNDLE_ID:-io.github.leesj-dev.crossbar.dev}"
MIN_SYSTEM_VERSION="15.0"
FEED_URL="https://github.com/leesj-dev/CrossBar/releases/latest/download/appcast.xml"
RELEASE_IDENTITY="CrossBar Self-Signed"

ROOT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
RELEASE_VERSION="${RELEASE_VERSION:-}"
if [ -n "$RELEASE_VERSION" ]; then
  # Sparkle compares CFBundleVersion, so a release uses its version for both.
  APP_VERSION="$RELEASE_VERSION"
  APP_BUILD="$RELEASE_VERSION"
else
  # The dev build is labelled by its commit ("dev (abc1234)" in the footer and About panel), so it never
  # carries a stale release number. A copy without Git history builds as "dev (unknown)".
  APP_VERSION="dev ($(git -C "$ROOT_DIR" rev-parse --short HEAD 2>/dev/null || echo unknown))"
  APP_BUILD="$(git -C "$ROOT_DIR" rev-list --count HEAD 2>/dev/null || echo 1)"
fi
DIST_DIR="${DIST_DIR:-$ROOT_DIR/dist}"
APP_BUNDLE="$DIST_DIR/$APP_DISPLAY.app"
APP_CONTENTS="$APP_BUNDLE/Contents"
APP_MACOS="$APP_CONTENTS/MacOS"
APP_HELPERS="$APP_CONTENTS/Helpers"
APP_RESOURCES="$APP_CONTENTS/Resources"
APP_FRAMEWORKS="$APP_CONTENTS/Frameworks"
APP_BINARY="$APP_MACOS/$TARGET_NAME"
CLI_BINARY="$APP_HELPERS/crossbar"
ENGINE_BINARY="$APP_HELPERS/crossbar-engine"
INFO_PLIST="$APP_CONTENTS/Info.plist"
SIGN_ENTITLEMENTS="$ROOT_DIR/script/CrossBar.local.entitlements.plist"

# SwiftPM's own build system generates a `Bundle.module` that looks for a package's resources only in the app's
# root and in this checkout's .build folder, so an app copied to another Mac crashes when KeyboardShortcuts loads
# its strings (Settings). The one from Xcode's build system also looks in Contents/Resources. `--arch` twice, as
# in a release, picks it anyway.
BUILD_ARGS=(-c "$CONFIG" --build-system xcode)
if [ -n "$RELEASE_VERSION" ]; then
  # One app for Apple silicon and Intel Macs.
  BUILD_ARGS+=(--arch arm64 --arch x86_64)
  export ENGINE_TARGETS="aarch64-apple-darwin x86_64-apple-darwin"
fi

echo "==> building the usage engine"
BUILT_ENGINE="$("$ROOT_DIR/script/build_engine.sh")"

echo "==> building the web dashboard"
BUILT_PAGE="$("$ROOT_DIR/script/build_page.sh")"

echo "==> swift build ($CONFIG${RELEASE_VERSION:+, universal})"
swift build "${BUILD_ARGS[@]}"
BUILD_DIR="$(swift build "${BUILD_ARGS[@]}" --show-bin-path)"
BUILD_BINARY="$BUILD_DIR/$TARGET_NAME"
BUILD_CLI_BINARY="$BUILD_DIR/crossbar-cli"

if [ ! -x "$BUILD_BINARY" ]; then
  echo "missing built binary: $BUILD_BINARY" >&2
  exit 1
fi
if [ ! -x "$BUILD_CLI_BINARY" ]; then
  echo "missing built CLI: $BUILD_CLI_BINARY" >&2
  exit 1
fi

if grep -aq "could not load resource bundle: from" "$BUILD_BINARY"; then
  echo "error: $BUILD_BINARY looks for its resources in this checkout and would crash on another Mac" >&2
  exit 1
fi

echo "==> staging $APP_BUNDLE"
# Stop only the dev builds staged here, never an installed CrossBar with the same executable name. Only now, so
# that a failed build leaves the running app alone.
pkill -f "^$APP_BINARY" >/dev/null 2>&1 || true
rm -rf "$APP_BUNDLE"
mkdir -p "$APP_MACOS" "$APP_HELPERS" "$APP_RESOURCES" "$APP_FRAMEWORKS"
cp "$BUILD_BINARY" "$APP_BINARY"
cp "$BUILD_CLI_BINARY" "$CLI_BINARY"
chmod +x "$APP_BINARY"
chmod +x "$CLI_BINARY"
cp "$BUILT_ENGINE" "$ENGINE_BINARY"
cp -R "$BUILT_PAGE" "$APP_RESOURCES/Page"
# The licenses ask that their texts come with the copies handed out.
cp "$ROOT_DIR/LICENSE" "$ROOT_DIR/THIRD_PARTY_NOTICES.md" "$APP_RESOURCES/"
# Sparkle is linked by the app only; ditto keeps the framework's symlinks.
ditto "$BUILD_DIR/Sparkle.framework" "$APP_FRAMEWORKS/Sparkle.framework"
install_name_tool -add_rpath "@executable_path/../Frameworks" "$APP_BINARY"
install_name_tool -add_rpath "@executable_path/../Frameworks" "$CLI_BINARY"
# SwiftNIO and Swift Collections use Span, which macOS has only since 26. Without this library the app would run on
# macOS 15 only where Xcode is installed.
SPAN_LIBRARY="$APP_FRAMEWORKS/libswiftCompatibilitySpan.dylib"
cp "$(dirname "$(xcrun --find swift)")/../lib/swift-6.2/macosx/libswiftCompatibilitySpan.dylib" "$SPAN_LIBRARY"

# SwiftPM stamps LC_BUILD_VERSION's `sdk` field with the deployment target (macOS 15), not the real
# SDK it compiled against. macOS gates the modern Liquid Glass control appearance (pop-up buttons,
# pickers, etc.) on the linked SDK — a "15.0" stamp makes AppKit fall back to legacy Aqua controls.
# Restamp the sdk to 26.0 (Tahoe, where Liquid Glass landed) while keeping minos at MIN_SYSTEM_VERSION
# so the app still runs on macOS 15 but gets the modern controls. Re-signed below.
echo "==> stamping linked SDK 26.0 for Liquid Glass controls (minos stays $MIN_SYSTEM_VERSION)"
vtool -set-build-version macos "$MIN_SYSTEM_VERSION" 26.0 -replace -output "$APP_BINARY.tmp" "$APP_BINARY"
mv "$APP_BINARY.tmp" "$APP_BINARY"
chmod +x "$APP_BINARY"
# Stage every SwiftPM resource bundle produced by the build (the app's own
# CrossBar_CrossBarKit.bundle, which carries the provider SVGs)
# into Contents/Resources, the standard app layout. Bundle.crossBarResources
# (see Support/ResourceBundle.swift) loads it from there.
shopt -s nullglob
for bundle in "$BUILD_DIR"/*.bundle; do
  # A test target's resources (fixtures) are in the build folder after the tests ran; they don't ship.
  case "$(basename "$bundle")" in *Tests.bundle) continue ;; esac
  cp -R "$bundle" "$APP_RESOURCES/$(basename "$bundle")"
done
shopt -u nullglob

# Compile the Icon Composer document (assets/AppIcon.icon) into Assets.car, which macOS 26 renders
# with Liquid Glass, plus AppIcon.icns, the flat fallback for macOS 15. Needs Xcode 26's actool.
echo "==> compiling app icon (assets/AppIcon.icon)"
ICON_PARTIAL_PLIST="$(mktemp -t crossbar-icon).plist"
xcrun actool "$ROOT_DIR/assets/AppIcon.icon" --compile "$APP_RESOURCES" --app-icon AppIcon \
  --enable-on-demand-resources NO --development-region en --target-device mac --platform macosx \
  --minimum-deployment-target "$MIN_SYSTEM_VERSION" --output-partial-info-plist "$ICON_PARTIAL_PLIST" \
  --output-format human-readable-text >/dev/null 2>&1
rm -f "$ICON_PARTIAL_PLIST"
for compiled in Assets.car AppIcon.icns; do
  [ -f "$APP_RESOURCES/$compiled" ] || { echo "actool did not produce $compiled (Xcode 26 required)" >&2; exit 1; }
done

UPDATE_KEYS=""
if [ -n "$RELEASE_VERSION" ] && [ -z "${NO_UPDATES:-}" ]; then
  UPDATE_KEYS="  <key>SUFeedURL</key>
  <string>$FEED_URL</string>
  <key>SUPublicEDKey</key>
  <string>$(cat "$ROOT_DIR/script/sparkle_public_key.txt")</string>
  <key>SUEnableAutomaticChecks</key>
  <true/>"
fi

cat >"$INFO_PLIST" <<PLIST
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0">
<dict>
  <key>CFBundleExecutable</key>
  <string>$TARGET_NAME</string>
  <key>CFBundleIdentifier</key>
  <string>$BUNDLE_ID</string>
  <key>CFBundleName</key>
  <string>$APP_DISPLAY</string>
  <key>CFBundleDisplayName</key>
  <string>$APP_DISPLAY</string>
  <key>CFBundlePackageType</key>
  <string>APPL</string>
  <key>CFBundleShortVersionString</key>
  <string>$APP_VERSION</string>
  <key>CFBundleVersion</key>
  <string>$APP_BUILD</string>
  <key>LSMinimumSystemVersion</key>
  <string>$MIN_SYSTEM_VERSION</string>
  <key>CFBundleIconFile</key>
  <string>AppIcon</string>
  <key>CFBundleIconName</key>
  <string>AppIcon</string>
  <key>LSUIElement</key>
  <true/>
  <key>NSPrincipalClass</key>
  <string>NSApplication</string>
  <key>NSHighResolutionCapable</key>
  <true/>
$UPDATE_KEYS
</dict>
</plist>
PLIST

CODESIGN_IDENTITY="${CODESIGN_IDENTITY:-}"
if [ -n "$RELEASE_VERSION" ]; then
  # Always the same identity, so macOS keeps Keychain access and permissions across updates.
  CODESIGN_IDENTITY="${CODESIGN_IDENTITY:-$RELEASE_IDENTITY}"
  if ! /usr/bin/security find-certificate -c "$CODESIGN_IDENTITY" >/dev/null 2>&1; then
    echo "error: no \"$CODESIGN_IDENTITY\" identity; run script/make_signing_identity.sh first" >&2
    exit 1
  fi
  # Without a Team ID the hardened runtime's library validation would refuse Sparkle, and a release is not
  # notarized, so it is signed without the runtime option or entitlements.
  SIGN=(/usr/bin/codesign --force --sign "$CODESIGN_IDENTITY")
  APP_SIGN=("${SIGN[@]}")
else
  # Pick a stable Apple Development identity so ad-hoc cdhash churn doesn't re-trigger
  # permission prompts on every rebuild. Fall back to ad-hoc only if none is found.
  if [ -z "$CODESIGN_IDENTITY" ]; then
    CODESIGN_IDENTITY=$(/usr/bin/security find-identity -p codesigning -v 2>/dev/null \
      | /usr/bin/awk -F\" '/Apple Development:/ { print $2; exit }')
  fi
  if [ -n "$CODESIGN_IDENTITY" ]; then
    SIGN=(/usr/bin/codesign --force --options runtime --sign "$CODESIGN_IDENTITY")
  else
    SIGN=(/usr/bin/codesign --force --sign -)
    echo "WARNING: no Apple Development identity found; ad-hoc signed." >&2
  fi
  APP_SIGN=("${SIGN[@]}" --entitlements "$SIGN_ENTITLEMENTS")
fi

# Sparkle's parts are signed inside out, as its documentation lists them.
SPARKLE="$APP_FRAMEWORKS/Sparkle.framework/Versions/B"
"${SIGN[@]}" "$SPARKLE/XPCServices/Installer.xpc" >/dev/null
"${SIGN[@]}" --preserve-metadata=entitlements "$SPARKLE/XPCServices/Downloader.xpc" >/dev/null
"${SIGN[@]}" "$SPARKLE/Autoupdate" >/dev/null
"${SIGN[@]}" "$SPARKLE/Updater.app" >/dev/null
"${SIGN[@]}" "$APP_FRAMEWORKS/Sparkle.framework" >/dev/null
"${SIGN[@]}" "$SPAN_LIBRARY" >/dev/null
"${SIGN[@]}" "$ENGINE_BINARY" >/dev/null
"${SIGN[@]}" "$CLI_BINARY" >/dev/null
"${APP_SIGN[@]}" "$APP_BUNDLE" >/dev/null
/usr/bin/codesign --verify --strict --deep "$APP_BUNDLE"
echo "==> signed with: ${CODESIGN_IDENTITY:-ad hoc}"

launch_app() {
  /usr/bin/open -n "$APP_BUNDLE"
}

# Every build with this bundle id shares one single-instance lock, so the copy launched here hands off
# to one already running from another folder and quits.
confirm_launch() {
  sleep 1
  pgrep -f "^$APP_BINARY" >/dev/null && return
  for pid in $(pgrep -x "$TARGET_NAME"); do
    running="$(ps -o comm= -p "$pid")"
    running="${running%/Contents/MacOS/$TARGET_NAME}"
    if [ "$(/usr/libexec/PlistBuddy -c "Print :CFBundleIdentifier" "$running/Contents/Info.plist" 2>/dev/null)" = "$BUNDLE_ID" ]; then
      echo "error: $APP_BUNDLE quit because another $BUNDLE_ID build is running: $running" >&2
      exit 1
    fi
  done
  echo "error: $APP_BUNDLE is not running" >&2
  exit 1
}

case "$MODE" in
  run|verify)
    launch_app
    confirm_launch
    echo "==> launched $APP_DISPLAY ($APP_BUNDLE)"
    ;;
  build)
    : # build + stage + sign only
    ;;
  logs)
    launch_app
    /usr/bin/log stream --info --style compact --predicate "process == \"$TARGET_NAME\""
    ;;
  *)
    echo "usage: $0 [run|build|logs|verify]" >&2
    exit 2
    ;;
esac

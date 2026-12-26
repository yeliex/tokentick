#!/usr/bin/env bash
set -euo pipefail

if [ "$#" -ne 0 ] && { [ "$#" -ne 2 ] || [[ ! "$1" =~ ^[0-9]+\.[0-9]+\.[0-9]+$ ]] || [[ ! "$2" =~ ^[1-9][0-9]*$ ]]; }; then
  echo "Usage: $0 [version increasing-build-number] (Developer ID signing)" >&2
  exit 2
fi
SIGNING_IDENTITY="Developer ID Application: Yexin Wang (47YTFN9LPP)"
BUILD_SETTINGS=("CODE_SIGN_IDENTITY=$SIGNING_IDENTITY" "CODE_SIGN_STYLE=Manual" "DEVELOPMENT_TEAM=47YTFN9LPP" "OTHER_CODE_SIGN_FLAGS=--timestamp")
if ! security find-identity -p codesigning -v | grep -Fq "\"$SIGNING_IDENTITY\""; then
  echo "Developer ID signing identity not found: $SIGNING_IDENTITY" >&2
  exit 1
fi
if [ "${CI:-}" = "true" ] && [ -z "${TOKENTICK_NOTARY_PROFILE:-}" ]; then
  echo "CI releases require TOKENTICK_NOTARY_PROFILE." >&2
  exit 1
fi
if [ "$#" -eq 2 ]; then
  BUILD_SETTINGS+=("MARKETING_VERSION=$1" "CURRENT_PROJECT_VERSION=$2")
fi

source "$(dirname "${BASH_SOURCE[0]}")/release_paths.sh"
LOG_DIR="$XCODE_DATA/Logs/TokenTickRelease"
mkdir -p "$LOG_DIR"
if [ -n "${GITHUB_OUTPUT:-}" ]; then
  echo "log_directory=$LOG_DIR" >>"$GITHUB_OUTPUT"
fi

for SCHEME in TokenTick TokenTickCLI; do
  BUILD_LOG="$LOG_DIR/release-$SCHEME-target-build.log"
  if xcodebuild -project "$PROJECT_ROOT/TokenTick.xcodeproj" -scheme "$SCHEME" \
    -configuration Release -destination 'generic/platform=macOS' ARCHS=arm64 \
    "${BUILD_SETTINGS[@]}" -showBuildTimingSummary build >"$BUILD_LOG" 2>&1; then
    echo "$SCHEME Release build succeeded."
  else
    awk '/error:|BUILD FAILED|failed:/ && count++ < 30 { print substr($0, 1, 1000) }' "$BUILD_LOG" >&2
    tail -n 60 "$BUILD_LOG" >&2
    echo "Full build log: $BUILD_LOG" >&2
    exit 1
  fi
done

VERSION="$(/usr/libexec/PlistBuddy -c 'Print :CFBundleShortVersionString' "$PRODUCTS/TokenTick.app/Contents/Info.plist")"
SOURCE_REVISION="$(git -C "$PROJECT_ROOT" rev-parse --short=12 HEAD)"
# Use a fresh directory so a failed build cannot overwrite previously verified artifacts.
STAGING="$(mktemp -d "$PRODUCTS/TokenTick-release-XXXXXX")"
PACKAGE_NAME="TokenTick-$VERSION-local-$SOURCE_REVISION"
PACKAGE_DIR="$STAGING/$PACKAGE_NAME"
mkdir -p "$PACKAGE_DIR/bin" "$PACKAGE_DIR/Licenses"
/usr/bin/ditto "$PRODUCTS/TokenTick.app" "$PACKAGE_DIR/TokenTick.app"
/usr/bin/ditto "$PRODUCTS/tokentick" "$PACKAGE_DIR/bin/tokentick"
/usr/bin/ditto "$PRODUCTS/TokenTick_TokenTickCore.bundle" "$PACKAGE_DIR/bin/TokenTick_TokenTickCore.bundle"
# Extract the self-contained installation section from README to avoid duplicating instructions.
awk '/^## Installation$/ { active=1; print "# TokenTick installation"; next } active && /^## / { exit } active { print }' \
  "$PROJECT_ROOT/README.md" >"$PACKAGE_DIR/README.md"
cp "$SOURCE_PACKAGES/checkouts/GRDB.swift/LICENSE" "$PACKAGE_DIR/Licenses/GRDB.txt"
cp "$SOURCE_PACKAGES/checkouts/zstd/LICENSE" "$PACKAGE_DIR/Licenses/Zstandard.txt"
cp "$SOURCE_PACKAGES/checkouts/Sparkle/LICENSE" "$PACKAGE_DIR/Licenses/Sparkle.txt"
cp "$SOURCE_PACKAGES/checkouts/sentry-cocoa/LICENSE.md" "$PACKAGE_DIR/Licenses/Sentry.txt"

APP_EXECUTABLE="$PACKAGE_DIR/TokenTick.app/Contents/MacOS/TokenTick"
CLI_EXECUTABLE="$PACKAGE_DIR/bin/tokentick"
# The CLI build may update shared resource signatures; seal app resources after final assembly.
/usr/bin/codesign --force --sign "$SIGNING_IDENTITY" --timestamp "$PACKAGE_DIR/TokenTick.app/Contents/Resources/GRDB_GRDB.bundle"
SPARKLE="$PACKAGE_DIR/TokenTick.app/Contents/Frameworks/Sparkle.framework"
for COMPONENT in "$SPARKLE/Versions/B/XPCServices/Downloader.xpc" \
  "$SPARKLE/Versions/B/XPCServices/Installer.xpc" "$SPARKLE/Versions/B/Updater.app" \
  "$SPARKLE/Versions/B/Autoupdate" "$SPARKLE"; do
  /usr/bin/codesign --force --sign "$SIGNING_IDENTITY" --timestamp --options runtime \
    --preserve-metadata=identifier,entitlements "$COMPONENT"
done
/usr/bin/codesign --force --sign "$SIGNING_IDENTITY" --timestamp --options runtime "$PACKAGE_DIR/TokenTick.app/Contents/Helpers/tokentick"
/usr/bin/codesign --force --sign "$SIGNING_IDENTITY" --timestamp --options runtime \
  --entitlements "$PROJECT_ROOT/TokenTick/Resources/TokenTick.entitlements" "$PACKAGE_DIR/TokenTick.app"
/usr/bin/codesign --force --sign "$SIGNING_IDENTITY" --timestamp --options runtime "$CLI_EXECUTABLE"
/usr/bin/codesign --verify --deep --strict "$PACKAGE_DIR/TokenTick.app"
/usr/bin/codesign --verify --strict "$CLI_EXECUTABLE"
/usr/bin/codesign -dvvv "$PACKAGE_DIR/TokenTick.app" >"$PACKAGE_DIR/App-signature.txt" 2>&1
/usr/bin/codesign -dvvv "$CLI_EXECUTABLE" >"$PACKAGE_DIR/CLI-signature.txt" 2>&1
for EXECUTABLE in "$APP_EXECUTABLE" "$CLI_EXECUTABLE"; do
  [ "$(/usr/bin/lipo -archs "$EXECUTABLE")" = "arm64" ] || { echo "Artifacts must contain only arm64." >&2; exit 1; }
done
"$CLI_EXECUTABLE" --help >"$LOG_DIR/release-cli-help.log"
"$PACKAGE_DIR/TokenTick.app/Contents/Helpers/tokentick" --help >"$LOG_DIR/release-embedded-cli-help.log"
for CLI in "$CLI_EXECUTABLE" "$PACKAGE_DIR/TokenTick.app/Contents/Helpers/tokentick"; do
  CLI_VERSION="$("$CLI" --version)"
  if [ "$CLI_VERSION" != "TokenTick $VERSION" ]; then
    echo "$CLI reported '$CLI_VERSION', expected 'TokenTick $VERSION'." >&2
    exit 1
  fi
done

NOTARIZED=false
if [ -n "${TOKENTICK_NOTARY_PROFILE:-}" ]; then
  NOTARY_ARCHIVE="$STAGING/notarization.zip"
  /usr/bin/ditto -c -k --sequesterRsrc --keepParent "$PACKAGE_DIR" "$NOTARY_ARCHIVE"
  xcrun notarytool submit "$NOTARY_ARCHIVE" --keychain-profile "$TOKENTICK_NOTARY_PROFILE" --wait
  xcrun stapler staple "$PACKAGE_DIR/TokenTick.app"
  xcrun stapler validate "$PACKAGE_DIR/TokenTick.app"
  /usr/sbin/spctl --assess --type execute --verbose "$PACKAGE_DIR/TokenTick.app"
  rm "$NOTARY_ARCHIVE"
  NOTARIZED=true
fi

{
  echo "configuration=Release"
  echo "signing=Developer ID"
  echo "notarized=$NOTARIZED"
  echo "source_commit=$(git -C "$PROJECT_ROOT" rev-parse HEAD)"
  if [ -n "$(git -C "$PROJECT_ROOT" status --porcelain)" ]; then
    echo "source_dirty=true"
  else
    echo "source_dirty=false"
  fi
  echo "minimum_macos=$(/usr/libexec/PlistBuddy -c 'Print :LSMinimumSystemVersion' "$PACKAGE_DIR/TokenTick.app/Contents/Info.plist")"
  echo "app_architectures=$(/usr/bin/lipo -archs "$APP_EXECUTABLE")"
  echo "cli_architectures=$(/usr/bin/lipo -archs "$CLI_EXECUTABLE")"
  /usr/bin/xcodebuild -version
} >"$PACKAGE_DIR/BUILD.txt"

ARCHIVE="$STAGING/$PACKAGE_NAME.zip"
/usr/bin/ditto -c -k --sequesterRsrc --keepParent "$PACKAGE_DIR" "$ARCHIVE"
(cd "$STAGING" && /usr/bin/shasum -a 256 "$PACKAGE_NAME.zip" >"$PACKAGE_NAME.zip.sha256")
echo "Release distribution: $ARCHIVE"
echo "Checksum file: $ARCHIVE.sha256"
# The update archive contains only the app; Sparkle does not replace a separately installed CLI.
UPDATE_ARCHIVE="$STAGING/TokenTick-$VERSION.zip"
/usr/bin/ditto -c -k --sequesterRsrc --keepParent "$PACKAGE_DIR/TokenTick.app" "$UPDATE_ARCHIVE"
(cd "$STAGING" && /usr/bin/shasum -a 256 "TokenTick-$VERSION.zip" >"$UPDATE_ARCHIVE.sha256")
if [ -n "${GITHUB_OUTPUT:-}" ]; then
  echo "debug_symbols=$PRODUCTS/TokenTick.app.dSYM" >>"$GITHUB_OUTPUT"
  echo "release_directory=$STAGING" >>"$GITHUB_OUTPUT"
  echo "update_archive=$UPDATE_ARCHIVE" >>"$GITHUB_OUTPUT"
fi
echo "App update archive: $UPDATE_ARCHIVE"
echo "Signing: Developer ID; notarized=$NOTARIZED. Requires macOS 26 and Apple Silicon."

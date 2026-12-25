#!/usr/bin/env bash
# Read Xcode's paths without overriding the build location.
PROJECT_ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
PRODUCTS="$(xcodebuild -project "$PROJECT_ROOT/TokenTick.xcodeproj" \
  -scheme TokenTick -configuration Release -destination 'generic/platform=macOS' \
  -showBuildSettings -json -quiet | /usr/bin/plutil -extract 0.buildSettings.BUILT_PRODUCTS_DIR raw -o - -)"
XCODE_DATA="${PRODUCTS%/Build/Products/Release}"
SOURCE_PACKAGES="$XCODE_DATA/SourcePackages"

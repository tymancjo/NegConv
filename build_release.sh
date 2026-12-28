#!/bin/zsh
# Build a Release copy of NegConv (Apple Silicon only since 1.6) and zip it into dist/.
# Usage: ./build_release.sh
set -euo pipefail
cd "$(dirname "$0")"

rm -rf build
xcodebuild -project NegConv.xcodeproj -target NegConv -configuration Release \
  ONLY_ACTIVE_ARCH=NO ARCHS="arm64" \
  CODE_SIGN_IDENTITY=- SYMROOT="$PWD/build" \
  build | grep -E "error:|warning:|BUILD" || true

APP="build/Release/NegConv.app"
[[ -d "$APP" ]] || { echo "Build failed — no $APP"; exit 1; }

VER=$(/usr/libexec/PlistBuddy -c "Print CFBundleShortVersionString" "$APP/Contents/Info.plist")
BUILD=$(/usr/libexec/PlistBuddy -c "Print CFBundleVersion" "$APP/Contents/Info.plist")
mkdir -p dist
ZIP="dist/NegConv-$VER-$BUILD.zip"
rm -f "$ZIP"
# The license texts go next to the app (they are also inside it, in Contents/Resources).
STAGE="build/stage"
mkdir -p "$STAGE"
ditto "$APP" "$STAGE/NegConv.app"
cp LICENSE "$STAGE/LICENSE.txt"
cp THIRD_PARTY_NOTICES.md "$STAGE/"
ditto -c -k "$STAGE" "$ZIP"

echo "Built: $ZIP ($(du -h "$ZIP" | cut -f1))"
lipo -archs "$APP/Contents/MacOS/NegConv" | sed 's/^/Architectures: /'

#!/bin/bash
set -euo pipefail

ROOT=$(cd "$(dirname "$0")/.." && pwd -P)
CONFIGURATION=release
OUTPUT="$ROOT/dist/AI Barrier.app"
VERSION=${AI_BARRIER_VERSION:-$("$(dirname "$0")/barrier-version.sh")}
BUILD_NUMBER=${AI_BARRIER_BUILD_NUMBER:-$(git -C "$ROOT" rev-list --count HEAD 2>/dev/null || echo 1)}

while [ "$#" -gt 0 ]; do
  case "$1" in
    --configuration) CONFIGURATION=$2; shift 2 ;;
    --output) OUTPUT=$2; shift 2 ;;
    --version) VERSION=$2; shift 2 ;;
    --help)
      echo "usage: scripts/build-app.sh [--configuration debug|release] [--output <AI Barrier.app>] [--version <version>]"
      exit 0 ;;
    *) echo "unknown option: $1" >&2; exit 2 ;;
  esac
done

case "$OUTPUT" in
  ""|"/"|"$HOME"|"$ROOT") echo "refusing unsafe app output: $OUTPUT" >&2; exit 2 ;;
  *.app) ;;
  *) echo "--output must end in .app" >&2; exit 2 ;;
esac
if [ -e "$OUTPUT" ]; then
  echo "output already exists: $OUTPUT" >&2
  exit 2
fi
if ! [[ "$VERSION" =~ ^[0-9]+(\.[0-9]+){0,2}$ ]]; then
  echo "version must be one to three dot-separated integers: $VERSION" >&2
  exit 2
fi
"$ROOT/scripts/barrier-version.sh" "$VERSION"
if ! [[ "$BUILD_NUMBER" =~ ^[0-9]+$ ]]; then
  echo "AI_BARRIER_BUILD_NUMBER must be an integer: $BUILD_NUMBER" >&2
  exit 2
fi

swift build --package-path "$ROOT" --configuration "$CONFIGURATION" --product AIBarrierApp
swift build --package-path "$ROOT" --configuration "$CONFIGURATION" --product ai-barrier
swift build --package-path "$ROOT" --configuration "$CONFIGURATION" --product ai-barrier-launcher
BIN_DIR=$(swift build --package-path "$ROOT" --configuration "$CONFIGURATION" --show-bin-path)
# The test-harness seams (`--prove-vault`, the file keychain, the system-root layout) are compiled
# only into debug builds. Every other bundle is one that could ship, so refuse it if any seam's
# code reached any of its three binaries (FINDINGS §21.2).
if [ "$CONFIGURATION" != debug ]; then
  "$ROOT/scripts/check-proof-hooks.sh" --absent "$BIN_DIR/AIBarrierApp" "$BIN_DIR/ai-barrier" "$BIN_DIR/ai-barrier-launcher"
fi

mkdir -p "$(dirname "$OUTPUT")" "$OUTPUT/Contents/MacOS" "$OUTPUT/Contents/Resources"
install -m 755 "$BIN_DIR/AIBarrierApp" "$OUTPUT/Contents/MacOS/AI Barrier"
install -m 755 "$BIN_DIR/ai-barrier" "$OUTPUT/Contents/MacOS/ai-barrier"
install -m 755 "$BIN_DIR/ai-barrier-launcher" "$OUTPUT/Contents/MacOS/ai-barrier-launcher"

# The app's design assets (the mark, the menu-bar templates) travel in SwiftPM's resource
# bundle, which the app looks up beside its Resources; without it the mark is drawn from
# geometry instead, so a missing bundle degrades rather than crashes.
RESOURCE_BUNDLE="$BIN_DIR/ai-barrier_AIBarrierApp.bundle"
if [ -d "$RESOURCE_BUNDLE" ]; then
  cp -R "$RESOURCE_BUNDLE" "$OUTPUT/Contents/Resources/"
fi
ICONSET="$ROOT/Sources/AIBarrierApp/Assets/AppIcon.iconset"
ICON_KEY=""
if [ -d "$ICONSET" ] && command -v iconutil >/dev/null 2>&1; then
  iconutil -c icns "$ICONSET" -o "$OUTPUT/Contents/Resources/AppIcon.icns"
  ICON_KEY="  <key>CFBundleIconFile</key><string>AppIcon</string>"
fi

cat > "$OUTPUT/Contents/Info.plist" <<PLIST
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "https://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0">
<dict>
  <key>CFBundleDevelopmentRegion</key><string>en</string>
  <key>CFBundleDisplayName</key><string>AI Barrier</string>
  <key>CFBundleExecutable</key><string>AI Barrier</string>
$ICON_KEY
  <key>CFBundleIdentifier</key><string>dev.ai-barrier.app</string>
  <key>CFBundleInfoDictionaryVersion</key><string>6.0</string>
  <key>CFBundleName</key><string>AI Barrier</string>
  <key>CFBundlePackageType</key><string>APPL</string>
  <key>CFBundleShortVersionString</key><string>$VERSION</string>
  <key>CFBundleVersion</key><string>$BUILD_NUMBER</string>
  <key>LSMinimumSystemVersion</key><string>13.0</string>
  <key>LSMultipleInstancesProhibited</key><true/>
  <key>NSHighResolutionCapable</key><true/>
  <key>NSPrincipalClass</key><string>NSApplication</string>
</dict>
</plist>
PLIST

plutil -lint "$OUTPUT/Contents/Info.plist" >/dev/null
codesign --force --deep --sign - --timestamp=none "$OUTPUT"
codesign --verify --deep --strict "$OUTPUT"
echo "$OUTPUT"

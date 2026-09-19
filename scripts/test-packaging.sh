#!/bin/bash
set -euo pipefail

ROOT=$(cd "$(dirname "$0")/.." && pwd -P)
# The packaging scripts refuse any version but the one the binaries report, so derive it here
# instead of pinning a literal that the next release bump would break.
VERSION=$("$ROOT/scripts/barrier-version.sh")
TEST_ROOT=$(mktemp -d "${TMPDIR:-/tmp}/ai-barrier-packaging.XXXXXX")
cleanup() {
  chmod -R u+w "$TEST_ROOT" 2>/dev/null || true
  rm -r "$TEST_ROOT"
}
trap cleanup EXIT

# The design system's textual rules on the app sources; the behavioural half is in swift test.
"$ROOT/scripts/lint-design.sh"

APP="$TEST_ROOT/AI Barrier.app"
if "$ROOT/scripts/build-app.sh" --configuration debug --output "$TEST_ROOT/Invalid.app" --version "$VERSION-test" >/dev/null 2>&1; then
  echo "build-app accepted an invalid CFBundleShortVersionString" >&2
  exit 1
fi
"$ROOT/scripts/build-app.sh" --configuration debug --output "$APP"
test -x "$APP/Contents/MacOS/AI Barrier"
test -x "$APP/Contents/MacOS/ai-barrier"
test -x "$APP/Contents/MacOS/ai-barrier-launcher"
# The mark's menu-bar templates and the icon must ship; build-app.sh only degrades when they are
# missing and DesignAssets falls back to drawn geometry at runtime, which would hide the loss.
test -f "$APP/Contents/Resources/ai-barrier_AIBarrierApp.bundle/Assets/Logo/menubar/StatusSealedTemplate.png"
test -f "$APP/Contents/Resources/ai-barrier_AIBarrierApp.bundle/Assets/Logo/menubar/StatusOpenTemplate.png"
test -f "$APP/Contents/Resources/AppIcon.icns"
/usr/bin/plutil -lint "$APP/Contents/Info.plist"
test "$(/usr/libexec/PlistBuddy -c 'Print :CFBundleIconFile' "$APP/Contents/Info.plist")" = "AppIcon"
test "$(/usr/libexec/PlistBuddy -c 'Print :CFBundleIdentifier' "$APP/Contents/Info.plist")" = "dev.ai-barrier.app"
test "$(/usr/libexec/PlistBuddy -c 'Print :LSMinimumSystemVersion' "$APP/Contents/Info.plist")" = "13.0"
/usr/bin/codesign --verify --deep --strict "$APP"

DIST="$TEST_ROOT/dist"
"$ROOT/scripts/package-release.sh" --version "$VERSION" --configuration debug --output "$DIST"
ARCH=$(uname -m)
CLI_ARCHIVE="$DIST/ai-barrier-$VERSION-darwin-$ARCH.tar.gz"
APP_ARCHIVE="$DIST/ai-barrier-app-$VERSION-darwin-$ARCH.tar.gz"
test -f "$CLI_ARCHIVE"
test -f "$APP_ARCHIVE"
test -f "$DIST/checksums.txt"
(cd "$DIST" && /usr/bin/shasum -a 256 -c checksums.txt)

PREFIX="$TEST_ROOT/prefix"
AI_BARRIER_ARCHIVE_URL="file://$CLI_ARCHIVE" AI_BARRIER_CHECKSUM_URL="file://$DIST/checksums.txt" AI_BARRIER_PREFIX="$PREFIX" \
  /bin/sh "$ROOT/scripts/install.sh" --version "$VERSION"
test -x "$PREFIX/bin/ai-barrier"
test -x "$PREFIX/bin/ai-barrier-launcher"
"$PREFIX/bin/ai-barrier" help >/dev/null

printf '%064d  %s\n' 0 "$(basename "$CLI_ARCHIVE")" > "$TEST_ROOT/bad-checksums.txt"
if AI_BARRIER_ARCHIVE_URL="file://$CLI_ARCHIVE" AI_BARRIER_CHECKSUM_URL="file://$TEST_ROOT/bad-checksums.txt" \
     AI_BARRIER_PREFIX="$TEST_ROOT/bad-prefix" /bin/sh "$ROOT/scripts/install.sh" --version "$VERSION" >/dev/null 2>&1; then
  echo "installer accepted an invalid checksum" >&2
  exit 1
fi

# The app's vault path end to end (LiveVaultStore over the Kit's store) on a scratch store with
# real images, from the bundle that was just built: the owner key, move in/out, open/seal, the
# idle reseal and a time-lock. Needs hdiutil (~1 min); AIB_SKIP_M8_APP_PROOF=1 skips it.
if [ "${AIB_SKIP_M8_APP_PROOF:-0}" != 1 ]; then
  "$ROOT/scripts/acceptance-m8-app.sh" --app "$APP/Contents/MacOS/AI Barrier" --cli "$APP/Contents/MacOS/ai-barrier"
fi

/usr/bin/ruby -c "$ROOT/Formula/ai-barrier.rb.in"
/usr/bin/ruby -c "$ROOT/Casks/ai-barrier.rb.in"

# Rendering is deterministic once both architecture artifacts have landed in the
# release directory. Reuse the local artifact under the other architecture name
# so this headless check can exercise the renderer on either kind of Mac.
OTHER_ARCH=x86_64
if [ "$ARCH" = x86_64 ]; then OTHER_ARCH=arm64; fi
cp "$APP_ARCHIVE" "$DIST/ai-barrier-app-$VERSION-darwin-$OTHER_ARCH.tar.gz"
TAP="$TEST_ROOT/tap"
"$ROOT/scripts/render-homebrew.sh" --version "$VERSION" --dist "$DIST" --output "$TAP"
test -f "$TAP/Formula/ai-barrier.rb"
test -f "$TAP/Casks/ai-barrier.rb"
! grep -q '__[A-Z0-9_]*__' "$TAP/Formula/ai-barrier.rb" "$TAP/Casks/ai-barrier.rb"
/usr/bin/ruby -c "$TAP/Formula/ai-barrier.rb"
/usr/bin/ruby -c "$TAP/Casks/ai-barrier.rb"

echo "packaging checks passed"

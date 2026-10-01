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

# Two scopes, kept apart so a pass of one is never read as the other:
#   RELEASE — the configuration that ships. The bundle, archives, installer and tap below are all
#             built in release, and every shipped binary (app, CLI, launcher; in the bundle and in
#             both archives) is inspected for the test-harness seams — `--prove-vault`, the
#             `AI_BARRIER_VAULT_KEYCHAIN_FILE` file keychain, `AI_BARRIER_SYSTEM_ROOT` and the
#             CLI's `--system-root` — which must be compiled out of them (build-app.sh refuses
#             otherwise; this gate checks again, explicitly).
#   DEBUG   — the behavioural vault proof. `acceptance-m8-app.sh` drives the app through
#             `--prove-vault` and keeps the store secret out of the login keychain through the file
#             keychain, both of which exist only in debug builds, so that half runs a debug app
#             binary AND a debug CLI: it proves the vault logic, NOT the shipped binaries.
echo "== RELEASE configuration: the bundle and archives that ship =="
APP="$TEST_ROOT/AI Barrier.app"
if "$ROOT/scripts/build-app.sh" --configuration debug --output "$TEST_ROOT/Invalid.app" --version "$VERSION-test" >/dev/null 2>&1; then
  echo "build-app accepted an invalid CFBundleShortVersionString" >&2
  exit 1
fi
"$ROOT/scripts/build-app.sh" --configuration release --output "$APP"
"$ROOT/scripts/check-proof-hooks.sh" --absent "$APP/Contents/MacOS/AI Barrier" "$APP/Contents/MacOS/ai-barrier" "$APP/Contents/MacOS/ai-barrier-launcher"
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
"$ROOT/scripts/package-release.sh" --version "$VERSION" --configuration release --output "$DIST"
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

# The shipped archives themselves, not just the bundle build-app.sh produced on the way to them:
# the app archive (cask) and the CLI archive (formula, install.sh) each carry their own copies.
mkdir "$TEST_ROOT/shipped-app" "$TEST_ROOT/shipped-cli"
tar -xzf "$APP_ARCHIVE" -C "$TEST_ROOT/shipped-app"
tar -xzf "$CLI_ARCHIVE" -C "$TEST_ROOT/shipped-cli"
SHIPPED="$TEST_ROOT/shipped-app/AI Barrier.app/Contents/MacOS"
"$ROOT/scripts/check-proof-hooks.sh" --absent "$SHIPPED/AI Barrier" "$SHIPPED/ai-barrier" "$SHIPPED/ai-barrier-launcher" \
  "$TEST_ROOT/shipped-cli/ai-barrier/bin/ai-barrier" "$TEST_ROOT/shipped-cli/ai-barrier/bin/ai-barrier-launcher"

echo "== DEBUG configuration: the vault behaviour proof (not the shipped binaries) =="
DEBUG_APP="$TEST_ROOT/debug/AI Barrier.app"
"$ROOT/scripts/build-app.sh" --configuration debug --output "$DEBUG_APP"
# The control for the release check above: the same probe must see every seam in the debug build
# of each binary that links it, or "absent" would only mean the probe is blind.
"$ROOT/scripts/check-proof-hooks.sh" --present "$DEBUG_APP/Contents/MacOS/AI Barrier" prove-vault keychain-file system-root
"$ROOT/scripts/check-proof-hooks.sh" --present "$DEBUG_APP/Contents/MacOS/ai-barrier" keychain-file system-root system-root-flag
"$ROOT/scripts/check-proof-hooks.sh" --present "$DEBUG_APP/Contents/MacOS/ai-barrier-launcher" keychain-file system-root
# The app's vault path end to end (LiveVaultStore over the Kit's store) on a scratch store with
# real images: the owner key, move in/out, open/seal, the idle reseal and a time-lock. Both
# binaries are the debug ones: the harness and the file keychain that keeps the scratch store's
# secret out of the login keychain are not in release. Needs hdiutil (~1 min);
# AIB_SKIP_M8_APP_PROOF=1 skips it.
BEHAVIOUR="vault behaviour proven on a debug app binary and a debug CLI"
if [ "${AIB_SKIP_M8_APP_PROOF:-0}" != 1 ]; then
  "$ROOT/scripts/acceptance-m8-app.sh" --app "$DEBUG_APP/Contents/MacOS/AI Barrier" --cli "$DEBUG_APP/Contents/MacOS/ai-barrier"
else
  BEHAVIOUR="vault behaviour proof SKIPPED (AIB_SKIP_M8_APP_PROOF=1)"
  echo "SKIPPED: acceptance-m8-app.sh — $BEHAVIOUR"
fi

echo "packaging checks passed: release bundle, archives, installer and tap built in release with every test-harness seam absent from the app, CLI and launcher; $BEHAVIOUR"

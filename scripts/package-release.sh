#!/bin/bash
set -euo pipefail

ROOT=$(cd "$(dirname "$0")/.." && pwd -P)
VERSION=""
CONFIGURATION=release
OUTPUT="$ROOT/dist"

while [ "$#" -gt 0 ]; do
  case "$1" in
    --version) VERSION=${2#v}; shift 2 ;;
    --configuration) CONFIGURATION=$2; shift 2 ;;
    --output) OUTPUT=$2; shift 2 ;;
    --help)
      echo "usage: scripts/package-release.sh --version <version> [--configuration debug|release] [--output <dir>]"
      exit 0 ;;
    *) echo "unknown option: $1" >&2; exit 2 ;;
  esac
done

if [ -z "$VERSION" ]; then echo "--version is required" >&2; exit 2; fi
"$ROOT/scripts/barrier-version.sh" "$VERSION"
case "$OUTPUT" in ""|"/"|"$HOME"|"$ROOT") echo "refusing unsafe output: $OUTPUT" >&2; exit 2;; esac
if [ -e "$OUTPUT" ] && [ "$(find "$OUTPUT" -mindepth 1 -maxdepth 1 -print -quit 2>/dev/null)" ]; then
  echo "output directory is not empty: $OUTPUT" >&2
  exit 2
fi
mkdir -p "$OUTPUT"

WORK=$(mktemp -d "${TMPDIR:-/tmp}/ai-barrier-release.XXXXXX")
cleanup() { chmod -R u+w "$WORK" 2>/dev/null || true; rm -r "$WORK"; }
trap cleanup EXIT

APP="$WORK/AI Barrier.app"
AI_BARRIER_VERSION="$VERSION" "$ROOT/scripts/build-app.sh" --configuration "$CONFIGURATION" --output "$APP" --version "$VERSION" >/dev/null
BIN_DIR=$(swift build --package-path "$ROOT" --configuration "$CONFIGURATION" --show-bin-path)
ARCH=$(uname -m)

CLI_ROOT="$WORK/ai-barrier"
mkdir -p "$CLI_ROOT/bin"
install -m 755 "$BIN_DIR/ai-barrier" "$CLI_ROOT/bin/ai-barrier"
install -m 755 "$BIN_DIR/ai-barrier-launcher" "$CLI_ROOT/bin/ai-barrier-launcher"
codesign --force --sign - --timestamp=none "$CLI_ROOT/bin/ai-barrier"
codesign --force --sign - --timestamp=none "$CLI_ROOT/bin/ai-barrier-launcher"

CLI_NAME="ai-barrier-$VERSION-darwin-$ARCH.tar.gz"
APP_NAME="ai-barrier-app-$VERSION-darwin-$ARCH.tar.gz"
SOURCE_NAME="ai-barrier-$VERSION-source.tar.gz"
tar -czf "$OUTPUT/$CLI_NAME" -C "$WORK" ai-barrier
tar -czf "$OUTPUT/$APP_NAME" -C "$WORK" "AI Barrier.app"
git -C "$ROOT" archive --format=tar.gz --prefix="ai-barrier-$VERSION/" HEAD -o "$OUTPUT/$SOURCE_NAME"

(
  cd "$OUTPUT"
  shasum -a 256 "$CLI_NAME" "$APP_NAME" "$SOURCE_NAME" > checksums.txt
)

echo "$OUTPUT"

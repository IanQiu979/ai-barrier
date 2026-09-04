#!/bin/bash
set -euo pipefail

ROOT=$(cd "$(dirname "$0")/.." && pwd -P)
VERSION=""
DIST="$ROOT/dist"
OUTPUT="$ROOT/dist/homebrew"

while [ "$#" -gt 0 ]; do
  case "$1" in
    --version) VERSION=${2#v}; shift 2 ;;
    --dist) DIST=$2; shift 2 ;;
    --output) OUTPUT=$2; shift 2 ;;
    --help)
      echo "usage: scripts/render-homebrew.sh --version <version> --dist <release-dir> [--output <tap-dir>]"
      exit 0 ;;
    *) echo "unknown option: $1" >&2; exit 2 ;;
  esac
done

if [ -z "$VERSION" ]; then echo "--version is required" >&2; exit 2; fi
case "$OUTPUT" in ""|"/"|"$HOME"|"$ROOT") echo "refusing unsafe output: $OUTPUT" >&2; exit 2;; esac

SOURCE="$DIST/ai-barrier-$VERSION-source.tar.gz"
ARM_APP="$DIST/ai-barrier-app-$VERSION-darwin-arm64.tar.gz"
INTEL_APP="$DIST/ai-barrier-app-$VERSION-darwin-x86_64.tar.gz"
for artifact in "$SOURCE" "$ARM_APP" "$INTEL_APP"; do
  test -f "$artifact" || { echo "missing release artifact: $artifact" >&2; exit 1; }
done

SOURCE_SHA=$(/usr/bin/shasum -a 256 "$SOURCE" | awk '{print $1}')
ARM_SHA=$(/usr/bin/shasum -a 256 "$ARM_APP" | awk '{print $1}')
INTEL_SHA=$(/usr/bin/shasum -a 256 "$INTEL_APP" | awk '{print $1}')

mkdir -p "$OUTPUT/Formula" "$OUTPUT/Casks"
sed \
  -e "s/__VERSION__/$VERSION/g" \
  -e "s/__SOURCE_SHA256__/$SOURCE_SHA/g" \
  "$ROOT/Formula/ai-barrier.rb.in" > "$OUTPUT/Formula/ai-barrier.rb"
sed \
  -e "s/__VERSION__/$VERSION/g" \
  -e "s/__ARM64_SHA256__/$ARM_SHA/g" \
  -e "s/__X86_64_SHA256__/$INTEL_SHA/g" \
  "$ROOT/Casks/ai-barrier.rb.in" > "$OUTPUT/Casks/ai-barrier.rb"

/usr/bin/ruby -c "$OUTPUT/Formula/ai-barrier.rb" >/dev/null
/usr/bin/ruby -c "$OUTPUT/Casks/ai-barrier.rb" >/dev/null
echo "$OUTPUT"

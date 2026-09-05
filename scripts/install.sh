#!/bin/sh
set -eu

VERSION=""
while [ "$#" -gt 0 ]; do
  case "$1" in
    --version) VERSION=${2#v}; shift 2 ;;
    --help) echo "usage: curl -fsSL https://raw.githubusercontent.com/IanQiu979/ai-barrier/main/scripts/install.sh | sh -s -- [--version <version>]"; exit 0 ;;
    *) echo "unknown option: $1" >&2; exit 2 ;;
  esac
done

case "$(uname -m)" in
  arm64|aarch64) ARCH=arm64 ;;
  x86_64|amd64) ARCH=x86_64 ;;
  *) echo "unsupported architecture: $(uname -m)" >&2; exit 1 ;;
esac

if [ -z "$VERSION" ]; then
  LATEST=$(curl -fsSLI -o /dev/null -w '%{url_effective}' "https://github.com/IanQiu979/ai-barrier/releases/latest")
  VERSION=${LATEST##*/tag/v}
fi
PREFIX=${AI_BARRIER_PREFIX:-"$HOME/.local"}
ARCHIVE_NAME="ai-barrier-$VERSION-darwin-$ARCH.tar.gz"
RELEASE_ROOT="https://github.com/IanQiu979/ai-barrier/releases/download/v$VERSION"
URL=${AI_BARRIER_ARCHIVE_URL:-"$RELEASE_ROOT/$ARCHIVE_NAME"}
CHECKSUM_URL=${AI_BARRIER_CHECKSUM_URL:-"$RELEASE_ROOT/checksums.txt"}

TMP=$(mktemp -d "${TMPDIR:-/tmp}/ai-barrier-install.XXXXXX")
cleanup() { chmod -R u+w "$TMP" 2>/dev/null || true; rm -r "$TMP"; }
trap cleanup EXIT HUP INT TERM

curl -fsSL "$URL" -o "$TMP/ai-barrier.tar.gz"
curl -fsSL "$CHECKSUM_URL" -o "$TMP/checksums.txt"
EXPECTED=$(awk -v name="$ARCHIVE_NAME" '$2 == name || $2 == "./" name { print $1; exit }' "$TMP/checksums.txt")
test -n "$EXPECTED" || { echo "checksums.txt has no entry for $ARCHIVE_NAME" >&2; exit 1; }
ACTUAL=$(/usr/bin/shasum -a 256 "$TMP/ai-barrier.tar.gz" | awk '{print $1}')
test "$ACTUAL" = "$EXPECTED" || { echo "checksum verification failed for $ARCHIVE_NAME" >&2; exit 1; }
tar -xzf "$TMP/ai-barrier.tar.gz" -C "$TMP"
test -x "$TMP/ai-barrier/bin/ai-barrier" || { echo "archive does not contain ai-barrier/bin/ai-barrier" >&2; exit 1; }
test -x "$TMP/ai-barrier/bin/ai-barrier-launcher" || { echo "archive does not contain ai-barrier/bin/ai-barrier-launcher" >&2; exit 1; }
mkdir -p "$PREFIX/bin"
install -m 755 "$TMP/ai-barrier/bin/ai-barrier" "$PREFIX/bin/ai-barrier"
install -m 755 "$TMP/ai-barrier/bin/ai-barrier-launcher" "$PREFIX/bin/ai-barrier-launcher"

echo "Installed AI Barrier $VERSION at $PREFIX/bin/ai-barrier"
case ":${PATH:-}:" in
  *":$PREFIX/bin:"*) ;;
  *) echo "Add $PREFIX/bin to PATH, then run: ai-barrier init --folder ~/Documents/Private" ;;
esac

#!/bin/sh
set -eu

if [ "$(uname -s)" != Linux ]; then echo "SKIP: Linux packaging test"; exit 77; fi
ROOT=$(CDPATH= cd -- "$(dirname "$0")/../.." && pwd)
VERSION=$($ROOT/scripts/barrier-version.sh)
TMP=$(mktemp -d)
trap 'rm -rf "$TMP"' EXIT

"$ROOT/scripts/package-linux.sh"
test "$("$ROOT/build/ai-barrier" version)" = "$VERSION"
file "$ROOT/build/ai-barrier" | grep -q 'statically linked'
if ldd "$ROOT/build/ai-barrier" >/dev/null 2>&1; then echo "FAIL: binary is dynamically linked" >&2; exit 1; fi

DEB=$(find "$ROOT/dist" -maxdepth 1 -name "ai-barrier_${VERSION}_*.deb" -print -quit)
TAR=$(find "$ROOT/dist" -maxdepth 1 -name "ai-barrier-linux-*-${VERSION}.tar.gz" -print -quit)
test -n "$DEB"; test -n "$TAR"
test "$(dpkg-deb -f "$DEB" Package)" = ai-barrier
test "$(dpkg-deb -f "$DEB" Version)" = "$VERSION"
dpkg-deb --info "$DEB" >/dev/null
mkdir -p "$TMP/root" "$TMP/dpkg/updates"
: > "$TMP/dpkg/status"
dpkg --admindir="$TMP/dpkg" --instdir="$TMP/root" --force-not-root --force-bad-path \
    --unpack "$DEB" >/dev/null
test "$(stat -c %a "$TMP/root/usr/bin/ai-barrier")" = 755
test "$("$TMP/root/usr/bin/ai-barrier" version)" = "$VERSION"
test -f "$TMP/root/usr/lib/systemd/system/ai-barrier.service"
tar -tzf "$TAR" | grep -qx 'ai-barrier'
tar -xzf "$TAR" -C "$TMP"
test "$("$TMP/ai-barrier" version)" = "$VERSION"
sh -n "$ROOT/packaging/linux/postinst"
sh -n "$ROOT/packaging/linux/prerm"

echo "PASS: static executable, tarball, and Debian package are consumable and version-aligned"

#!/bin/sh
set -eu

ROOT=$(CDPATH= cd -- "$(dirname "$0")/.." && pwd)
VERSION=$($ROOT/scripts/barrier-version.sh)
case "$(uname -m)" in
    x86_64) ARCH=x86_64; DEB_ARCH=amd64 ;;
    aarch64|arm64) ARCH=arm64; DEB_ARCH=arm64 ;;
    *) echo "unsupported Linux architecture: $(uname -m)" >&2; exit 1 ;;
esac
if [ "$(uname -s)" != Linux ]; then echo "package-linux.sh must run on Linux" >&2; exit 1; fi

make -C "$ROOT" linux-static
test "$("$ROOT/build/ai-barrier" version)" = "$VERSION"
mkdir -p "$ROOT/dist" "$ROOT/build"
STAGE=$(mktemp -d "$ROOT/build/package-linux.XXXXXX")
trap 'rm -rf "$STAGE"' EXIT INT TERM

install -D -m 0755 "$ROOT/build/ai-barrier" "$STAGE/root/usr/bin/ai-barrier"
install -D -m 0644 "$ROOT/packaging/linux/ai-barrier.service" "$STAGE/root/usr/lib/systemd/system/ai-barrier.service"
install -D -m 0644 "$ROOT/README.md" "$STAGE/root/usr/share/doc/ai-barrier/README.md"
install -D -m 0644 "$ROOT/docs/FINDINGS.md" "$STAGE/root/usr/share/doc/ai-barrier/FINDINGS.md"
install -d -m 0755 "$STAGE/root/DEBIAN"
SIZE=$(du -sk "$STAGE/root/usr" | awk '{print $1}')
cat > "$STAGE/root/DEBIAN/control" <<EOF
Package: ai-barrier
Version: $VERSION
Section: utils
Priority: optional
Architecture: $DEB_ARCH
Installed-Size: $SIZE
Depends: acl, sudo
Maintainer: AI Barrier <noreply@ai-barrier.dev>
Description: Kernel-enforced folder barrier for local AI tools
 Landlock protects barrier-launched processes, while the optional root service
 uses fanotify permission events to deny protected opens on every launch path.
EOF
install -m 0755 "$ROOT/packaging/linux/postinst" "$STAGE/root/DEBIAN/postinst"
install -m 0755 "$ROOT/packaging/linux/prerm" "$STAGE/root/DEBIAN/prerm"

DEB="$ROOT/dist/ai-barrier_${VERSION}_${DEB_ARCH}.deb"
dpkg-deb --build --root-owner-group "$STAGE/root" "$DEB" >/dev/null

TAR="$ROOT/dist/ai-barrier-linux-${ARCH}-${VERSION}.tar.gz"
tar --sort=name --owner=0 --group=0 --numeric-owner --mtime="@${SOURCE_DATE_EPOCH:-0}" \
    -C "$ROOT/build" -cf - ai-barrier | gzip -n > "$TAR"
printf '%s\n%s\n' "$TAR" "$DEB"


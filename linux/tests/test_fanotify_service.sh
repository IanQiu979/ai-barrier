#!/bin/sh
# The shipped systemd unit's hardening must still leave the daemon able to attribute and deny: run the
# fanotify fixture with the daemon wrapped in exactly the capability bounding set the unit declares,
# parsed from packaging/linux/ai-barrier.service so the test and the unit cannot drift apart.
set -eu

if [ "$(uname -s)" != Linux ]; then echo "SKIP: systemd unit test requires Linux"; exit 77; fi
if [ "$(id -u)" -ne 0 ]; then echo "SKIP: systemd unit test requires root"; exit 0; fi
command -v setpriv >/dev/null || { echo "SKIP: setpriv (util-linux) is not installed"; exit 0; }
ROOT=$(CDPATH= cd -- "$(dirname "$0")/../.." && pwd)
UNIT="$ROOT/packaging/linux/ai-barrier.service"
CAPS=$(sed -n 's/^CapabilityBoundingSet=//p' "$UNIT" | tr 'A-Z' 'a-z' | sed 's/cap_/+/g; s/ /,/g')
test -n "$CAPS"
grep -q '^NoNewPrivileges=true' "$UNIT"
# As root, the permitted/effective set after exec is the bounding set, so this is the unit's world.
export AIB_FANOTIFY_LAUNCH="setpriv --bounding-set=-all,${CAPS} --no-new-privs --"
echo "daemon launched under the unit's bounding set: $CAPS"
sh "$ROOT/linux/tests/test_fanotify.sh" "$@"

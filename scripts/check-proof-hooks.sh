#!/bin/bash
# Is the `--prove-vault` test harness (and its `--clock-offset`) compiled into an app binary?
#
#   scripts/check-proof-hooks.sh --absent  <AIBarrierApp binary>   # a release binary: must hold none of it
#   scripts/check-proof-hooks.sh --present <AIBarrierApp binary>   # a debug binary: must hold all of it
#
# VaultProof.swift is compiled only under `DEBUG`, so a release binary does not recognise the flag
# at all: it has no handler to refuse with. This inspects the binary itself rather than trusting
# the build configuration. It looks for the harness's Swift type names (a nominal type's name is
# always emitted for the runtime, stripped or not), its long string literals (every refusal
# message names `--prove-vault` or `--clock-offset`) and, when the binary still has a symbol
# table, its symbols. `--present` is the control: the same probes must find every marker in a
# debug build, or a pass of `--absent` would mean nothing.
#
# Limit: Swift stores a literal of 15 bytes or fewer ("--prove-vault" itself) inside instructions,
# not as bytes in the file, so a bare `args.contains("--prove-vault")` added elsewhere without any
# of the harness's types or messages would not be seen here. The harness cannot run without its
# types, which is what this pins.
set -euo pipefail

usage() { echo "usage: scripts/check-proof-hooks.sh --absent|--present <AIBarrierApp binary>" >&2; exit 2; }
[ "$#" -eq 2 ] || usage
MODE=$1; BIN=$2
case "$MODE" in --absent|--present) ;; *) usage ;; esac
[ -f "$BIN" ] || { echo "no binary at $BIN" >&2; exit 2; }
command -v strings >/dev/null 2>&1 || { echo "strings(1) not found; install the Xcode command line tools" >&2; exit 2; }

# One marker per line: the two harness types and the two flag names as they appear in its messages.
MARKERS="VaultProof
LiveRenderer
prove-vault
clock-offset"

TEXT=$(mktemp "${TMPDIR:-/tmp}/aib-proof-hooks.XXXXXX")
trap 'rm -f "$TEXT"' EXIT
strings -a "$BIN" > "$TEXT"
nm "$BIN" 2>/dev/null >> "$TEXT" || true
if [ "$(wc -l < "$TEXT")" -lt 100 ]; then
  echo "could not read $BIN as a binary (only $(wc -l < "$TEXT" | tr -d ' ') lines of strings/symbols)" >&2
  exit 2
fi

found=""; missing=""
while IFS= read -r marker; do
  if /usr/bin/grep -qF -- "$marker" "$TEXT"; then found="$found $marker"; else missing="$missing $marker"; fi
done <<< "$MARKERS"

if [ "$MODE" = --absent ]; then
  if [ -n "$found" ]; then
    echo "FAIL: $BIN carries the --prove-vault test harness (found:$found); release builds must compile it out" >&2
    exit 1
  fi
  echo "proof hooks absent: $BIN (no VaultProof/LiveRenderer types, no prove-vault/clock-offset strings or symbols)"
else
  if [ -n "$missing" ]; then
    echo "FAIL: $BIN is missing proof-hook markers (missing:$missing); either this is not a debug build or the probe is blind" >&2
    exit 1
  fi
  echo "proof hooks present: $BIN (found:$found)"
fi

#!/bin/bash
# Are the test-harness seams compiled into a binary? A release binary must hold none of them.
#
#   scripts/check-proof-hooks.sh --absent  <binary>...            # release: no marker of any seam in any binary
#   scripts/check-proof-hooks.sh --present <binary> <seam>...     # debug control: every marker of each named
#                                                                 # seam is found
#
# The seams, each compiled only under `DEBUG` (FINDINGS §21.2), and the binaries that link them:
#   prove-vault       the app's `--prove-vault` harness and its `--clock-offset` (VaultProof.swift)   app
#   keychain-file     `AI_BARRIER_VAULT_KEYCHAIN_FILE`: `FileKeychain` stands in for the login        app, CLI, launcher
#                     keychain's store secret (VaultStore.swift)
#   system-root       `AI_BARRIER_SYSTEM_ROOT`: the root-mode harness layout (SystemInstall.swift)    app, CLI, launcher
#   system-root-flag  the CLI's `--system-root`, which sets that variable (ai-barrier/main.swift)     CLI
#
# A release binary does not refuse these; it does not know them. This inspects the binary itself
# rather than trusting the build configuration. It looks for Swift type names (a nominal type's
# name is always emitted for the runtime, stripped or not), long string literals (the variable
# names; every `--prove-vault` refusal message names its flags; the CLI's valued-flag table) and,
# when the binary still has a symbol table, symbols. `--present` is the control: the same probes
# must find every marker of a seam in a debug build that links it, or a pass of `--absent` would
# mean nothing.
#
# Limit: Swift stores a literal of 15 bytes or fewer inside instructions, not as bytes in the file,
# so a short literal compared in code (a bare `args.contains("--prove-vault")`) is only seen here
# when it also sits in a static table, as the valued-flag list does. Each seam's long literal or
# type is what it cannot run without, and that is what this pins.
set -euo pipefail

usage() {
  echo "usage: scripts/check-proof-hooks.sh --absent <binary>... | --present <binary> <prove-vault|keychain-file|system-root|system-root-flag>..." >&2
  exit 2
}
SEAMS="prove-vault keychain-file system-root system-root-flag"
# One seam's markers, one per line.
markers() {
  case "$1" in
    prove-vault)      printf '%s\n' VaultProof LiveRenderer prove-vault clock-offset ;;
    keychain-file)    printf '%s\n' FileKeychain AI_BARRIER_VAULT_KEYCHAIN_FILE ;;
    system-root)      printf '%s\n' AI_BARRIER_SYSTEM_ROOT ;;
    system-root-flag) printf '%s\n' system-root ;;
    *) echo "unknown seam: $1 (known: $SEAMS)" >&2; exit 2 ;;
  esac
}

[ "$#" -ge 2 ] || usage
MODE=$1; shift
case "$MODE" in
  --absent) BINS=("$@"); WANT=$SEAMS ;;
  --present) [ "$#" -ge 2 ] || usage; BINS=("$1"); shift; WANT=$* ;;
  *) usage ;;
esac
for seam in $WANT; do markers "$seam" >/dev/null; done
command -v strings >/dev/null 2>&1 || { echo "strings(1) not found; install the Xcode command line tools" >&2; exit 2; }

TEXT=$(mktemp "${TMPDIR:-/tmp}/aib-proof-hooks.XXXXXX")
trap 'rm -f "$TEXT"' EXIT
status=0
for BIN in "${BINS[@]}"; do
  [ -f "$BIN" ] || { echo "no binary at $BIN" >&2; exit 2; }
  strings -a "$BIN" > "$TEXT"
  nm "$BIN" 2>/dev/null >> "$TEXT" || true
  if [ "$(wc -l < "$TEXT")" -lt 100 ]; then
    echo "could not read $BIN as a binary (only $(wc -l < "$TEXT" | tr -d ' ') lines of strings/symbols)" >&2
    exit 2
  fi

  found=""; missing=""
  for seam in $WANT; do
    while IFS= read -r marker; do
      if /usr/bin/grep -qF -- "$marker" "$TEXT"; then found="$found $seam:$marker"; else missing="$missing $seam:$marker"; fi
    done < <(markers "$seam")
  done

  if [ "$MODE" = --absent ]; then
    if [ -n "$found" ]; then
      echo "FAIL: $BIN carries test-harness seams (found:$found); release builds must compile them out" >&2
      status=1
    else
      echo "test-harness seams absent: $BIN (none of: $WANT)"
    fi
  elif [ -n "$missing" ]; then
    echo "FAIL: $BIN is missing test-harness markers (missing:$missing); either this is not a debug build, the binary does not link that seam, or the probe is blind" >&2
    status=1
  else
    echo "test-harness seams present: $BIN (found:$found)"
  fi
done
exit $status

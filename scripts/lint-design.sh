#!/bin/bash
# The design system's textual rules, enforced on Sources/AIBarrierApp: every colour is a token in
# Theme.swift, nothing is green, no biometric appears outside the copy that rejects it, only three
# type weights exist, and Brand.name is the one product-name literal. Prints file:line for every
# violation and exits 1 when there is any. `//` comments are ignored, so prose cannot trip it.
set -uo pipefail

ROOT=$(cd "$(dirname "$0")/.." && pwd -P)
SRC="$ROOT/Sources/AIBarrierApp"
status=0

fail() { printf '%s\n' "$1" >&2; status=1; }

# Strip `//` comments line by line; lines keep their numbers.
code() { sed -E 's#//.*$##' "$1"; }

# check <file> <label> <perl regex> [<perl regex to blank out first>]
check() {
  local file=$1 label=$2 pattern=$3 allow=${4:-}
  local hits
  hits=$(code "$file" | perl -ne "s/$allow//g if length '$allow'; print \"\$.:\$_\" if /$pattern/" 2>/dev/null)
  [ -z "$hits" ] && return
  while IFS= read -r hit; do
    fail "$file:${hit%%:*}: $label"
  done <<<"$hits"
}

files=$(find "$SRC" -maxdepth 1 -name '*.swift' | sort)
count=$(printf '%s\n' "$files" | grep -c .)
if [ "$count" -le 8 ]; then
  echo "expected the app's Swift sources at $SRC (found $count)" >&2
  exit 1
fi

colour_literals='Color\.(white|black|red|green|blue|gray|yellow|orange|purple|pink|accentColor|primary|secondary)\b|NSColor[(.]|\.foregroundStyle\(\.(red|white|secondary|primary)\b|\.tint\('
biometric_allow='Touch ID is not used\. A key is something you hold; a fingerprint is something on this Mac\.|no fingerprint stands in for it|Touch-ID-era|\.biometryOrPassword|fingerprint is ever required'

for file in $files; do
  name=$(basename "$file")
  if [ "$name" != "Theme.swift" ]; then
    check "$file" "constructs a Color; add a token to Theme.swift instead" '(?<![A-Za-z])Color\('
    check "$file" "spells a colour; add a token to Theme.swift instead" "$colour_literals"
    check "$file" "mentions green; success is the return to Ice" '(?i)green'
    check "$file" "spells the product name; use Brand.name" '"AI Barrier"'
  fi
  check "$file" "references a biometric; the owner key replaces biometrics" '(?i)touch id|biometr|fingerprint|LAContext|touchid|faceid' "$biometric_allow"
  check "$file" "uses a weight other than regular, medium or semibold" 'weight: \.(bold|heavy|black|light|thin|ultraLight)\b'
done

if [ "$status" -eq 0 ]; then
  echo "design lint passed ($count files)"
fi
exit "$status"

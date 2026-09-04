#!/bin/bash
# The version the binaries report is the version we package. With no argument, print
# BarrierVersion.current; with one, fail unless it matches, so a tag or --version that drifts from
# the constant can never produce archives whose `ai-barrier version` disagrees with their name.
set -euo pipefail
ROOT=$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)
SOURCE="$ROOT/Sources/AIBarrierKit/BarrierAction.swift"

CURRENT=$(sed -n 's/^ *public static let current = "\(.*\)"$/\1/p' "$SOURCE" | head -1)
if [[ -z "$CURRENT" ]]; then
  echo "cannot read BarrierVersion.current from $SOURCE" >&2
  exit 1
fi

if [[ $# -eq 0 ]]; then
  echo "$CURRENT"
  exit 0
fi

if [[ "$1" != "$CURRENT" ]]; then
  echo "version mismatch: asked for '$1' but BarrierVersion.current is '$CURRENT'." >&2
  echo "Bump BarrierVersion.current in Sources/AIBarrierKit/BarrierAction.swift, or tag the version the code reports." >&2
  exit 1
fi

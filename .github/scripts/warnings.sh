#!/bin/bash
# Fail when a compiler log holds a warning in Quilla's own Mac sources (Sources/quill).
# Warnings from package dependencies, Xcode itself, tests and one-off check programs are not counted.
#   .github/scripts/warnings.sh <log>...
set -euo pipefail
[[ $# -gt 0 ]] || { echo "Expected at least one compiler log." >&2; exit 64; }
for log in "$@"; do
  [[ -f $log ]] || { echo "Missing compiler log: $log" >&2; exit 66; }
done
found=$(grep -hoE 'Sources/quill/[^: ]+\.swift:[0-9]+:[0-9]+: warning: .*' "$@" | sort -u || true)
if [[ -n $found ]]; then
  count=$(wc -l <<<"$found" | tr -d ' ')
  echo "::error::$count compiler warning(s) in Quilla's Mac sources. Fix them; do not silence them."
  echo "$found"
  exit 1
fi
echo "No compiler warnings in Quilla's Mac sources."

#!/usr/bin/env bash
# check-adr-numbers.sh — fail when two ADRs share a number (ADR-0024).
#
# Usage: check-adr-numbers.sh [adr-dir]
#   adr-dir defaults to docs/adr of the repository holding this script.
#   Only regular files named NNNN-*.md (four digits) are considered.
#
# Output: nothing when every number is unique. Otherwise, on stderr, one
#   line per file holding a duplicated number:
#   "duplicate ADR number NNNN: <file>"
#
# Exit codes:
#   0  every ADR number is unique (an empty directory included)
#   1  at least one number is used by more than one ADR
#   2  adr-dir is not a directory
set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
ADR_DIR="${1:-${SCRIPT_DIR}/../../docs/adr}"

if [[ ! -d "$ADR_DIR" ]]; then
  echo "check-adr-numbers.sh: not a directory: ${ADR_DIR}" >&2
  exit 2
fi

# "NNNN<TAB>file" per ADR, sorted so equal numbers are adjacent.
listing=$(
  for path in "$ADR_DIR"/[0-9][0-9][0-9][0-9]-*.md; do
    [[ -f "$path" ]] || continue
    file="${path##*/}"
    printf '%s\t%s\n' "${file%%-*}" "$file"
  done | sort
)

dups=$(printf '%s\n' "$listing" | cut -f1 | sort | uniq -d)
[[ -z "$dups" ]] && exit 0

printf '%s\n' "$listing" | while IFS=$'\t' read -r num file; do
  if printf '%s\n' "$dups" | grep -qxF "$num"; then
    echo "duplicate ADR number ${num}: ${file}" >&2
  fi
done
echo "Renumber all but the earliest-merged ADR to the next free number." >&2
exit 1

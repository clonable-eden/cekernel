#!/usr/bin/env bash
# check.sh — run TLC on every config in a manifest and compare each result
# with the recorded expectation (ADR-0022).
#
# Usage: check.sh --jar <tla2tools.jar> [manifest]
#   manifest defaults to manifest.txt next to this script. TLC runs from
#   the manifest's directory, so modules and configs resolve there.
#
# Manifest lines (whitespace-separated; '#' comments and blank lines ignored):
#   holds     <module> <config> 0 -
#   witness   <module> <config> 12 <invariant>
#   witness   <module> <config> 13 <action-property>|-
#   unguarded <module> <property>
#
#   exit 12: TLC reports "Invariant <name> is violated."
#   exit 13: TLC reports "Action property <name> is violated." for an action
#            property; a liveness violation is unnamed, so use "-".
#   unguarded: a design property with no same-module witness yet; reported,
#            never checked.
#
# Output: one line per entry on stdout — "ok <config> ...",
#   "FAIL <config>: <reason>" or "unguarded <module> <property>".
#   On FAIL the tail of TLC's output goes to stderr.
#
# Exit codes:
#   0  every config matched its expectation
#   1  at least one config did not match
#   2  usage error, missing jar, malformed / empty manifest, or a manifest
#      that disagrees with the configs on disk (a *.cfg next to the
#      manifest that it does not list, or a listed config that is missing)
set -euo pipefail
# Manifest lines are split into words; never expand globs in them.
set -f

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"

usage() {
  echo "Usage: check.sh --jar <tla2tools.jar> [manifest]" >&2
  exit 2
}

JAR=""
while [[ $# -gt 0 ]]; do
  case "$1" in
    --jar) [[ $# -ge 2 ]] || usage; JAR="$2"; shift 2 ;;
    -h|--help) usage ;;
    *) break ;;
  esac
done
MANIFEST="${1:-${SCRIPT_DIR}/manifest.txt}"

[[ -n "$JAR" ]] || usage
if [[ ! -f "$JAR" ]]; then
  echo "check.sh: jar not found: ${JAR}" >&2
  exit 2
fi
if [[ ! -f "$MANIFEST" ]]; then
  echo "check.sh: manifest not found: ${MANIFEST}" >&2
  exit 2
fi
JAR="$(cd "$(dirname "$JAR")" && pwd)/$(basename "$JAR")"
SPEC_DIR="$(cd "$(dirname "$MANIFEST")" && pwd)"

malformed() {
  echo "check.sh: ${MANIFEST}:$1: $2" >&2
  exit 2
}

# Validate the whole manifest before running TLC, so a typo fails fast.
listed="$(mktemp "${TMPDIR:-/tmp}/cekernel-tlc-listed.XXXXXX")"
trap 'rm -f "$listed"' EXIT
lineno=0
checks=0
while IFS= read -r line || [[ -n "$line" ]]; do
  lineno=$((lineno + 1))
  line="${line%%#*}"
  # shellcheck disable=SC2086
  set -- $line
  [[ $# -eq 0 ]] && continue
  case "$1" in
    holds)
      [[ $# -eq 5 ]] || malformed "$lineno" "holds needs: holds <module> <config> 0 -"
      [[ "$4" == "0" && "$5" == "-" ]] || malformed "$lineno" "holds expects exit 0 and property -"
      ;;
    witness)
      [[ $# -eq 5 ]] || malformed "$lineno" "witness needs: witness <module> <config> <12|13> <property|->"
      case "$4" in
        12) [[ "$5" != "-" ]] || malformed "$lineno" "exit 12 must name the invariant" ;;
        13) ;;
        *) malformed "$lineno" "witness expects exit 12 or 13, got $4" ;;
      esac
      ;;
    unguarded)
      [[ $# -eq 3 ]] || malformed "$lineno" "unguarded needs: unguarded <module> <property>"
      continue
      ;;
    *) malformed "$lineno" "unknown kind: $1" ;;
  esac
  [[ -f "${SPEC_DIR}/$3" ]] || malformed "$lineno" "config not found: $3"
  echo "$3" >> "$listed"
  checks=$((checks + 1))
done < "$MANIFEST"
[[ "$checks" -gt 0 ]] || malformed "$lineno" "no holds or witness entries"

# Every config next to the manifest must be listed: an unlisted config
# would never be checked, and CI would stay green (ADR-0022).
unlisted=0
set +f
cfgs=("$SPEC_DIR"/*.cfg)
set -f
for cfg in "${cfgs[@]}"; do
  [[ -e "$cfg" ]] || continue
  name="$(basename "$cfg")"
  if ! grep -qxF "$name" "$listed"; then
    echo "check.sh: ${name} is not listed in ${MANIFEST}" >&2
    unlisted=$((unlisted + 1))
  fi
done
[[ "$unlisted" -eq 0 ]] || exit 2

WORK_DIR="$(mktemp -d "${TMPDIR:-/tmp}/cekernel-tlc.XXXXXX")"
trap 'rm -rf "$WORK_DIR" "$listed"' EXIT

failed=0
while IFS= read -r line || [[ -n "$line" ]]; do
  line="${line%%#*}"
  # shellcheck disable=SC2086
  set -- $line
  [[ $# -eq 0 ]] && continue
  if [[ "$1" == "unguarded" ]]; then
    echo "unguarded $2 $3"
    continue
  fi
  module="$2" config="$3" want="$4" prop="$5"
  out="${WORK_DIR}/${config}.out"

  rc=0
  (cd "$SPEC_DIR" && java -XX:+UseParallelGC -cp "$JAR" tlc2.TLC \
    -workers 1 -metadir "${WORK_DIR}/${config}.states" \
    -config "$config" "$module") > "$out" 2>&1 < /dev/null || rc=$?

  reason=""
  if [[ "$rc" != "$want" ]]; then
    reason="expected exit ${want}, got ${rc}"
  elif [[ "$prop" != "-" ]]; then
    if [[ "$want" == "12" ]]; then
      expected_msg="Invariant ${prop} is violated."
    else
      expected_msg="Action property ${prop} is violated."
    fi
    grep -qF "$expected_msg" "$out" || reason="exit ${rc} but TLC did not report: ${expected_msg}"
  fi

  if [[ -z "$reason" ]]; then
    if [[ "$prop" == "-" ]]; then
      echo "ok ${config} (exit ${rc})"
    else
      echo "ok ${config} (exit ${rc} ${prop})"
    fi
  else
    echo "FAIL ${config}: ${reason}"
    echo "--- TLC output (tail) for ${config} ---" >&2
    tail -n 20 "$out" >&2
    failed=$((failed + 1))
  fi
done < "$MANIFEST"

[[ "$failed" -eq 0 ]]

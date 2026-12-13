#!/usr/bin/env bash
# wait-ci.sh — Foreground blocking CI wait primitive for Workers
#
# Usage: wait-ci.sh <pr-number>
#
# Runs `gh pr checks <pr> --watch` in the foreground with chunk timeout
# control to avoid the Bash tool's 600s hard limit (#650). Follows the
# same chunk pattern as watch.sh (#630).
#
# Right after `gh pr create`, the PR may have no checks registered yet:
# `gh pr checks --watch` then exits non-zero at once with "no checks
# reported". That is not a failure (#768). wait-ci.sh retries every few
# seconds until checks appear or CEKERNEL_CI_REGISTER_GRACE runs out.
#
# Environment:
#   CEKERNEL_CI_CHUNK_TIMEOUT — Max seconds per invocation before
#     returning a "watching" sentinel (default: 540). Must be shorter
#     than the Bash tool's 600s hard limit to avoid SIGTERM.
#     The Worker re-calls wait-ci.sh on a "watching" result.
#   CEKERNEL_CI_REGISTER_GRACE — Seconds to wait for the first check to
#     register before giving up with "no-checks" (default: 120, lowered
#     to half the chunk when the chunk is shorter than 240). Counted
#     within one invocation, and checked every second between gh calls,
#     but a gh call already running finishes first. It must therefore be
#     a non-negative integer of at most half the chunk, else exit 1:
#     otherwise the chunk could expire before the grace on every call,
#     returning "watching" forever.
#
# Output (JSON to stdout):
#   {"result":"passed","pr":<N>}     — All CI checks passed
#   {"result":"failed","pr":<N>}     — One or more CI checks failed
#   {"result":"watching","pr":<N>}   — Chunk timeout; re-invoke needed
#   {"result":"no-checks","pr":<N>}  — No check registered within the
#     grace period: the repository runs no CI for this PR, or CI is not
#     triggered. Nothing was verified; the caller decides what to do.
#
# Exit codes:
#   0 — Always (caller inspects JSON result)
#   1 — Usage error (missing argument, invalid CEKERNEL_CI_CHUNK_TIMEOUT
#       or CEKERNEL_CI_REGISTER_GRACE)
set -euo pipefail

PR_NUMBER="${1:?Usage: wait-ci.sh <pr-number>}"
CHUNK_TIMEOUT="${CEKERNEL_CI_CHUNK_TIMEOUT:-540}"
REGISTER_POLL=3

if [[ ! "$CHUNK_TIMEOUT" =~ ^[1-9][0-9]*$ ]]; then
  echo "Error: CEKERNEL_CI_CHUNK_TIMEOUT must be a positive integer (got '${CHUNK_TIMEOUT}')" >&2
  exit 1
fi
MAX_GRACE=$((CHUNK_TIMEOUT / 2))

if [[ -n "${CEKERNEL_CI_REGISTER_GRACE:-}" ]]; then
  REGISTER_GRACE="$CEKERNEL_CI_REGISTER_GRACE"
  if [[ ! "$REGISTER_GRACE" =~ ^[0-9]+$ ]]; then
    echo "Error: CEKERNEL_CI_REGISTER_GRACE must be a non-negative integer (got '${REGISTER_GRACE}')" >&2
    exit 1
  fi
  if [[ "$REGISTER_GRACE" -gt "$MAX_GRACE" ]]; then
    echo "Error: CEKERNEL_CI_REGISTER_GRACE (${REGISTER_GRACE}) must be at most half of CEKERNEL_CI_CHUNK_TIMEOUT (${CHUNK_TIMEOUT})" >&2
    exit 1
  fi
else
  REGISTER_GRACE=120
  if [[ "$REGISTER_GRACE" -gt "$MAX_GRACE" ]]; then
    REGISTER_GRACE="$MAX_GRACE"
  fi
fi

result() {
  echo "{\"result\":\"$1\",\"pr\":${PR_NUMBER}}"
  exit 0
}

ERR_FILE=$(mktemp "${TMPDIR:-/tmp}/cekernel-wait-ci.XXXXXX")
trap 'rm -f "$ERR_FILE"' EXIT

# Sleep one second, returning "watching" once the chunk is used up.
# Between gh calls (no GH_PID), return "no-checks" once the grace is up.
ELAPSED=0
tick() {
  if [[ -z "${GH_PID:-}" && $ELAPSED -ge $REGISTER_GRACE ]]; then
    result no-checks
  fi
  if [[ $ELAPSED -ge $CHUNK_TIMEOUT ]]; then
    if [[ -n "${GH_PID:-}" ]]; then
      kill "$GH_PID" 2>/dev/null || true
      wait "$GH_PID" 2>/dev/null || true
      cat "$ERR_FILE" >&2
    fi
    result watching
  fi
  sleep 1
  ELAPSED=$((ELAPSED + 1))
}

while :; do
  # Run gh pr checks --watch in background so we can enforce chunk timeout
  gh pr checks "$PR_NUMBER" --watch 2>"$ERR_FILE" &
  GH_PID=$!

  while kill -0 "$GH_PID" 2>/dev/null; do
    tick
  done

  # gh finished — check its exit code
  GH_EXIT=0
  wait "$GH_PID" || GH_EXIT=$?
  GH_PID=""
  cat "$ERR_FILE" >&2

  [[ $GH_EXIT -eq 0 ]] && result passed
  grep -q "no checks reported" "$ERR_FILE" || result failed

  # No checks registered yet: retry until the grace period runs out
  # (tick returns no-checks once it has)
  for _ in $(seq "$REGISTER_POLL"); do
    tick
  done
done

#!/usr/bin/env bash
# cleanup-worktree.sh — Remove worktree + branch + kill Worker
#
# Usage: cleanup-worktree.sh [--force] <issue-number>
#
# Kills the Worker via backend (kills all panes in window for terminal backends,
# or kills process group for headless backend).
#
# CEKERNEL_KEEP_WORKTREE=true preserves the worktree and local branch while
# still killing the Worker and cleaning IPC resources (state files).
# Concurrency slots are freed by deleting the state file (ADR-0020 Phase 1).
# --force always removes the worktree, ignoring CEKERNEL_KEEP_WORKTREE
# (zombie recovery must free the worktree).
# ADR-0020: non-TERMINATED state is logged (REAP_EXIT) before deletion;
# lifecycle logs are retained (gc handles orphan log cleanup).
# worker-<issue>.blocked-cause (the full text of what a blocked Worker
# waited on, written by watch.sh) lives as long as the worktree: kept
# with it, removed with it (#792).
set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
source "${SCRIPT_DIR}/../shared/load-env.sh"
source "${SCRIPT_DIR}/../shared/session-id.sh"
source "${SCRIPT_DIR}/../shared/claude-json-helper.sh"
source "${SCRIPT_DIR}/../shared/backend-adapter.sh"
source "${SCRIPT_DIR}/../shared/resolve-repo-root.sh"

# ── Option parse ──
FORCE=0
while [[ $# -gt 0 ]]; do
  case "$1" in
    --force) FORCE=1; shift ;;
    *) break ;;
  esac
done

# --force always removes the worktree regardless of CEKERNEL_KEEP_WORKTREE
KEEP_WORKTREE="${CEKERNEL_KEEP_WORKTREE:-false}"
[[ "$FORCE" == "1" ]] && KEEP_WORKTREE=false

ISSUE_NUMBER="${1:?Usage: cleanup-worktree.sh [--force] <issue-number>}"
REPO_ROOT="$(resolve_repo_root)"
WORKTREE_DIR="${REPO_ROOT}/.worktrees"

# ── Stop all sessions via backend (Worker + Reviewer) and confirm ──
# Deleting the state file below frees the slot (ADR-0020), so a session
# that verifiably survives the stop must not be reaped — even with
# --force: it could re-create its state file next to a new Worker (#703).
# Fail noisily and leave everything in place (Rule of Repair). An
# unverifiable verdict (query failure) warns and proceeds: cleanup is a
# deliberate Orchestrator decision and the stop itself was issued.
if backend_available; then
  for _handle_file in "${CEKERNEL_IPC_DIR}"/handle-"${ISSUE_NUMBER}".*; do
    [[ -f "$_handle_file" ]] || continue
    _handle_type="${_handle_file##*.}"
    _stop_result=$(backend_stop_confirm "$ISSUE_NUMBER" "$_handle_type")
    case "$_stop_result" in
      survived)
        echo "Error: issue #${ISSUE_NUMBER} ${_handle_type} session is still running after stop — not reaping (state file and worktree kept)." >&2
        exit 1
        ;;
      unverified)
        echo "Warning: issue #${ISSUE_NUMBER} ${_handle_type} session stop could not be verified — proceeding." >&2
        ;;
    esac
  done
  # Visualization / any remaining handles (terminal backends kill panes here)
  backend_kill_worker "$ISSUE_NUMBER" 2>/dev/null || true
fi
rm -f "${CEKERNEL_IPC_DIR}"/handle-"${ISSUE_NUMBER}".*

# Find worktree matching issue number
WORKTREE=$(git worktree list --porcelain \
  | grep -A2 "^worktree " \
  | grep "issue/${ISSUE_NUMBER}-" \
  | head -1 \
  | sed 's/^worktree //')

if [[ -z "$WORKTREE" ]]; then
  # Fallback: search directories directly
  WORKTREE=$(find "$WORKTREE_DIR" -maxdepth 2 -type d -name "issue" -exec find {} -maxdepth 1 -name "${ISSUE_NUMBER}-*" \; 2>/dev/null | head -1)
  [[ -n "$WORKTREE" ]] || { echo "No worktree found for issue #${ISSUE_NUMBER}" >&2; exit 1; }
fi

# Get branch name
BRANCH=$(git -C "$WORKTREE" rev-parse --abbrev-ref HEAD 2>/dev/null || true)

if [[ "$KEEP_WORKTREE" == "true" ]]; then
  echo "Keeping worktree (CEKERNEL_KEEP_WORKTREE=true): $WORKTREE" >&2
else
  # ── Unregister trust (before worktree removal, since path is needed) ──
  unregister_trust "$WORKTREE"

  echo "Removing worktree: $WORKTREE" >&2
  git worktree remove --force "$WORKTREE"

  # Delete local branch (remote already deleted by gh pr merge --delete-branch)
  if [[ -n "$BRANCH" && "$BRANCH" != "main" ]]; then
    git branch -D "$BRANCH" >/dev/null 2>&1 && echo "Deleted branch: $BRANCH" >&2 || true
  fi
fi

# ADR-0020 Phase 1: reaper semantics — if state is non-TERMINATED,
# append the exit event to the lifecycle log before deleting the state
# file (so the record survives to gc's orphan sweep).
# TERMINATED entries need no exit record (the Worker already wrote it).
_REAP_STATE="TERMINATED"
_REAP_STATE_FILE="${CEKERNEL_IPC_DIR}/worker-${ISSUE_NUMBER}.state"
if [[ -f "$_REAP_STATE_FILE" ]]; then
  _REAP_LINE=$(cat "$_REAP_STATE_FILE")
  _REAP_STATE="${_REAP_LINE%%:*}"
fi
if [[ "$_REAP_STATE" != "TERMINATED" ]]; then
  _REAP_LOG="${CEKERNEL_IPC_DIR}/logs/worker-${ISSUE_NUMBER}.log"
  if [[ -d "${CEKERNEL_IPC_DIR}/logs" ]]; then
    echo "[$(date -u +%Y-%m-%dT%H:%M:%SZ)] REAP_EXIT issue=#${ISSUE_NUMBER} state=${_REAP_STATE}" >> "$_REAP_LOG"
  fi
fi

# State file cleanup
rm -f "${CEKERNEL_IPC_DIR}/worker-${ISSUE_NUMBER}.state"
# Type file cleanup
rm -f "${CEKERNEL_IPC_DIR}/worker-${ISSUE_NUMBER}.type"
# Signal file cleanup
rm -f "${CEKERNEL_IPC_DIR}/worker-${ISSUE_NUMBER}.signal"
# Handle file cleanup (in case not already removed)
rm -f "${CEKERNEL_IPC_DIR}"/handle-"${ISSUE_NUMBER}".*
# Pane file cleanup (terminal backends: attach-pane bookkeeping; normally
# removed by backend_kill_worker, kept here for when the backend is unavailable)
rm -f "${CEKERNEL_IPC_DIR}"/pane-"${ISSUE_NUMBER}".*
# Backend file cleanup
rm -f "${CEKERNEL_IPC_DIR}/worker-${ISSUE_NUMBER}.backend"
# Priority file cleanup
rm -f "${CEKERNEL_IPC_DIR}/worker-${ISSUE_NUMBER}.priority"
# Payload file cleanup (wezterm backend: avoids send-text 1024-byte limit)
rm -f "${CEKERNEL_IPC_DIR}/payload-${ISSUE_NUMBER}.b64"
# Blocked-cause cleanup: only together with the worktree (#792)
if [[ "$KEEP_WORKTREE" != "true" ]]; then
  rm -f "${CEKERNEL_IPC_DIR}/worker-${ISSUE_NUMBER}.blocked-cause"
fi

# ADR-0020 Phase 1: lifecycle log is RETAINED (no longer deleted).
# The record survives to gc's orphan sweep and post-mortem analysis.
# gc removes orphan logs whose Worker is no longer active.
# Remove empty logs directory only (safe: won't remove if log files remain)
rmdir "${CEKERNEL_IPC_DIR}/logs" 2>/dev/null || true

# A session gc reaped keeps orchestrator.reaped only while it holds
# records (#737, #792): the side that removes the last record removes it
# too.
if [[ -f "${CEKERNEL_IPC_DIR}/orchestrator.reaped" ]]; then
  _HELD_RECORD=0
  for _held_file in "${CEKERNEL_IPC_DIR}"/worker-*.state \
    "${CEKERNEL_IPC_DIR}"/worker-*.blocked-cause; do
    [[ -f "$_held_file" ]] && { _HELD_RECORD=1; break; }
  done
  [[ "$_HELD_RECORD" -eq 0 ]] && rm -f "${CEKERNEL_IPC_DIR}/orchestrator.reaped"
fi

# Remove empty session directory
rmdir "$CEKERNEL_IPC_DIR" 2>/dev/null || true

echo "Cleanup complete for issue #${ISSUE_NUMBER}" >&2

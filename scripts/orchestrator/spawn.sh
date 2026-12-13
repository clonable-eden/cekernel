#!/usr/bin/env bash
# spawn.sh — Create worktree + launch process via backend (common spawning logic)
#
# Usage: spawn.sh --agent <type> [--resume] [--priority <priority>] [--repo <owner/repo>] [--fallback-model <model>] <issue-number> [base-branch]
#   type:     Process type (e.g., worker)
#   priority: critical|high|normal|low or numeric 0-19 (default: normal)
# Options:
#   --agent           Process type to spawn (required)
#   --resume          Resume a suspended process (reuse existing worktree)
#   --priority        Set process priority (nice value)
#   --repo            Issue repository (owner/repo) for cross-repo issues (#440).
#                     The issue is fetched from this repository, while the
#                     worktree/branch/PR stay in the current repository.
#                     Defaults to the current repository when omitted
#   --fallback-model  Forward --fallback-model <model> to claude (#529).
#                     Overrides CEKERNEL_FALLBACK_MODEL (env/profile default)
# Exit codes:
#   0 — Process spawned successfully
#   1 — General error
#   2 — Max concurrent processes reached (CEKERNEL_MAX_ORCH_CHILDREN),
#       or the issue is held by a live process — wait and retry
#   3 — Fresh spawn refused: a preserved worktree (or branch) holds work (#706) —
#       needs a human (resume or explicit cleanup); retrying never helps
set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
source "${SCRIPT_DIR}/../shared/load-env.sh"
source "${SCRIPT_DIR}/../shared/session-id.sh"
source "${SCRIPT_DIR}/../shared/claude-json-helper.sh"
source "${SCRIPT_DIR}/../shared/backend-adapter.sh"
source "${SCRIPT_DIR}/../shared/worker-state.sh"
source "${SCRIPT_DIR}/../shared/worker-priority.sh"
source "${SCRIPT_DIR}/../shared/task-file.sh"
source "${SCRIPT_DIR}/../shared/checkpoint-file.sh"
source "${SCRIPT_DIR}/../shared/issue-lock.sh"
source "${SCRIPT_DIR}/../shared/resolve-repo-root.sh"

# ── Flag parsing ──
AGENT_TYPE=""
RESUME=0
PRIORITY="normal"
CUSTOM_PROMPT=""
ISSUE_REPO=""
while [[ $# -gt 0 ]]; do
  case "$1" in
    --agent) AGENT_TYPE="${2:?--agent requires a value}"; shift 2 ;;
    --resume) RESUME=1; shift ;;
    --priority) PRIORITY="${2:?--priority requires a value}"; shift 2 ;;
    --prompt) CUSTOM_PROMPT="${2:?--prompt requires a value}"; shift 2 ;;
    --repo) ISSUE_REPO="${2:?--repo requires a value}"; shift 2 ;;
    --fallback-model) export CEKERNEL_FALLBACK_MODEL="${2:?--fallback-model requires a value}"; shift 2 ;;
    *) break ;;
  esac
done

# Validate --agent is provided
if [[ -z "$AGENT_TYPE" ]]; then
  echo "Error: --agent <type> is required" >&2
  echo "Usage: spawn.sh --agent <type> [--resume] [--priority <priority>] [--repo <owner/repo>] [--fallback-model <model>] <issue-number> [base-branch]" >&2
  exit 1
fi

ISSUE_NUMBER="${1:?Usage: spawn.sh --agent <type> [--resume] [--priority <priority>] [--repo <owner/repo>] [--fallback-model <model>] <issue-number> [base-branch]}"
BASE_BRANCH="${2:-main}"
REPO_ROOT="$(resolve_repo_root)"

# ── Resolve agent name from environment variable ──
# For type "worker", reads CEKERNEL_AGENT_WORKER (default: "worker")
AGENT_VAR="CEKERNEL_AGENT_$(echo "$AGENT_TYPE" | tr '[:lower:]' '[:upper:]')"
AGENT_NAME="${!AGENT_VAR:-$AGENT_TYPE}"

# ── Concurrency Guard ──
MAX_ORCH_CHILDREN="${CEKERNEL_MAX_ORCH_CHILDREN:-5}"

active_worker_count() {
  # ADR-0020 Phase 1: count non-TERMINATED state files (not pipes).
  # A Worker holds a slot while its state is not TERMINATED.
  local count=0
  for sf in "$CEKERNEL_IPC_DIR"/worker-*.state; do
    [[ -f "$sf" ]] || continue
    local line
    line=$(cat "$sf")
    local state="${line%%:*}"
    if [[ "$state" != "TERMINATED" ]]; then
      count=$((count + 1))
    fi
  done
  echo "$count"
}

mkdir -p "$CEKERNEL_IPC_DIR"
ACTIVE=$(active_worker_count)
if [[ "$ACTIVE" -ge "$MAX_ORCH_CHILDREN" ]]; then
  echo "Error: max children ($MAX_ORCH_CHILDREN) reached (active: $ACTIVE). Waiting..." >&2
  exit 2
fi

# ── Issue Lock (duplicate process prevention) ──
# Resume acquires too: the lock may be gone (SUSPEND ends with `cancelled`,
# which releases it — #700) or still held by the exited previous Worker
# (changes-requested), which issue_lock_acquire reclaims as stale. A live
# holder means another process owns the issue — refuse.
if ! issue_lock_acquire "$REPO_ROOT" "$ISSUE_NUMBER"; then
  echo "Error: issue #${ISSUE_NUMBER} is already being processed by another process." >&2
  exit 2
fi

# ── Fetch issue info ──
# --repo targets a cross-repo issue (#440); default is the current repository.
# ISSUE_REF is the human-readable issue reference used in prompts/errors.
if [[ -n "$ISSUE_REPO" ]]; then
  ISSUE_REF="${ISSUE_REPO}#${ISSUE_NUMBER}"
  ISSUE_TITLE=$(gh issue view "$ISSUE_NUMBER" --repo "$ISSUE_REPO" --json title -q '.title')
else
  ISSUE_REF="#${ISSUE_NUMBER}"
  ISSUE_TITLE=$(gh issue view "$ISSUE_NUMBER" --json title -q '.title')
fi
[[ -n "$ISSUE_TITLE" ]] || { echo "Error: issue ${ISSUE_REF} not found" >&2; exit 1; }

# ── Branch name / path generation ──
# Default naming convention. If the target repository has its own convention,
# the process may rename the branch (cekernel does not enforce branch names).
SLUG=$(echo "$ISSUE_TITLE" \
  | sed 's/[^a-zA-Z0-9]/-/g' \
  | tr '[:upper:]' '[:lower:]' \
  | sed 's/--*/-/g; s/^-//; s/-$//' \
  | cut -c1-40)
BRANCH="issue/${ISSUE_NUMBER}-${SLUG}"
WORKTREE_DIR="${REPO_ROOT}/.worktrees"
WORKTREE="${WORKTREE_DIR}/${BRANCH}"

# ── Preserved-worktree guard (#706) ──
# A lock held across ci-passed / escalation (or released by a SUSPEND)
# names a Worker that has already exited, so another Orchestrator can
# reclaim it as stale and reach this fresh spawn. The stale-worktree
# cleanup below exists for leftovers of a failed spawn, which hold no
# work. Refuse to delete a worktree that does: commits ahead of the base,
# a checkpoint, or uncommitted changes to tracked files (untracked files
# are out of scope: the runtime files are untracked too).
worktree_holds_work() {
  local worktree="$1" branch="$2" base="$3"
  if [[ -d "$worktree" ]]; then
    checkpoint_file_exists "$worktree" && return 0
  fi
  # Only a real checkout has its own .git; in an orphaned directory git
  # would walk up and report the main working tree's changes.
  if [[ -e "${worktree}/.git" ]]; then
    if [[ -n "$(git -C "$worktree" status --porcelain --untracked-files=no 2>/dev/null)" ]]; then
      return 0
    fi
  fi
  if git rev-parse --verify --quiet "$branch" >/dev/null; then
    local base_ref="origin/${base}"
    git rev-parse --verify --quiet "$base_ref" >/dev/null || base_ref="$base"
    if git rev-parse --verify --quiet "$base_ref" >/dev/null; then
      [[ "$(git rev-list --count "${base_ref}..${branch}")" -gt 0 ]] && return 0
    fi
  fi
  return 1
}

if [[ "$RESUME" -eq 0 ]]; then
  # Fetch first so commits already merged upstream are not counted as work
  if ! git fetch origin "${BASE_BRANCH}" --quiet; then
    echo "Error: git fetch origin ${BASE_BRANCH} failed" >&2
    issue_lock_release "$REPO_ROOT" "$ISSUE_NUMBER"
    exit 1
  fi
  if worktree_holds_work "$WORKTREE" "$BRANCH" "$BASE_BRANCH"; then
    _resume_args="--resume"
    [[ -n "$ISSUE_REPO" ]] && _resume_args="${_resume_args} --repo ${ISSUE_REPO}"
    if [[ -d "$WORKTREE" ]]; then
      echo "Error: issue ${ISSUE_REF} has a preserved worktree with work in it: ${WORKTREE}" >&2
      echo "Resume it (spawn-worker.sh ${_resume_args} ${ISSUE_NUMBER} ${BASE_BRANCH}) or clean it up explicitly (cleanup-worktree.sh ${ISSUE_NUMBER})." >&2
    else
      # Only the branch is left (worktree removed by hand): neither resume
      # nor cleanup-worktree.sh can act on it.
      echo "Error: issue ${ISSUE_REF} has unmerged commits on branch ${BRANCH} but no worktree." >&2
      echo "Restore it (git worktree add ${WORKTREE} ${BRANCH}) and resume (spawn-worker.sh ${_resume_args} ${ISSUE_NUMBER} ${BASE_BRANCH}), or discard it (git branch -D ${BRANCH})." >&2
    fi
    issue_lock_release "$REPO_ROOT" "$ISSUE_NUMBER"
    exit 3
  fi
fi

# ── Rollback: clean up resources on failure ──
rollback() {
  echo "Error: spawn.sh failed. Rolling back..." >&2
  # Kill process via backend (handle file managed internally)
  backend_kill_worker "$ISSUE_NUMBER" "$AGENT_TYPE" 2>/dev/null || true
  rm -f "${CEKERNEL_IPC_DIR}/handle-${ISSUE_NUMBER}.${AGENT_TYPE}"
  # In resume mode, do not destroy the existing worktree/branch
  if [[ "${RESUME:-0}" -eq 0 ]]; then
    # Unregister trust
    if [[ -n "${WORKTREE:-}" && -d "${WORKTREE:-}" ]]; then
      unregister_trust "$WORKTREE" 2>/dev/null || true
    fi
    # Remove worktree
    if [[ -n "${WORKTREE:-}" ]]; then
      git worktree remove --force "$WORKTREE" 2>/dev/null || true
    fi
    # Delete branch
    if [[ -n "${BRANCH:-}" ]]; then
      git branch -D "$BRANCH" 2>/dev/null || true
    fi
  fi
  # Delete payload file (wezterm backend: avoids send-text 1024-byte limit)
  rm -f "${CEKERNEL_IPC_DIR}/payload-${ISSUE_NUMBER}.b64"
  # Delete pane file (terminal backends: attach-pane bookkeeping, ADR-0016 Phase 5)
  rm -f "${CEKERNEL_IPC_DIR}/pane-${ISSUE_NUMBER}.${AGENT_TYPE}"
  # Delete log file
  rm -f "${LOG_FILE:-}"
  rmdir "${LOG_DIR:-}" 2>/dev/null || true
  # Delete state file, priority file, type file, and backend file
  rm -f "${CEKERNEL_IPC_DIR}/worker-${ISSUE_NUMBER}.state"
  rm -f "${CEKERNEL_IPC_DIR}/worker-${ISSUE_NUMBER}.priority"
  rm -f "${CEKERNEL_IPC_DIR}/worker-${ISSUE_NUMBER}.type"
  rm -f "${CEKERNEL_IPC_DIR}/worker-${ISSUE_NUMBER}.backend"
  # Release issue lock only for fresh spawn. A failed resume keeps it: the
  # holder is this exited spawn.sh ($$), so a later spawn reclaims it as
  # stale, and releasing would not protect the kept worktree any better.
  if [[ "${RESUME:-0}" -eq 0 && -n "${REPO_ROOT:-}" ]]; then
    issue_lock_release "$REPO_ROOT" "$ISSUE_NUMBER"
  fi
}
trap rollback ERR

# ── State: NEW (Process spawned, worktree being created) ──
mkdir -p "$CEKERNEL_IPC_DIR"
worker_state_write "$ISSUE_NUMBER" NEW "spawning"

# ── Priority: Set process nice value ──
worker_priority_write "$ISSUE_NUMBER" "$PRIORITY"

# ── Record process type ──
echo "$AGENT_TYPE" > "${CEKERNEL_IPC_DIR}/worker-${ISSUE_NUMBER}.type"

# ── Record backend name ──
echo "$CEKERNEL_ACTIVE_BACKEND" > "${CEKERNEL_IPC_DIR}/worker-${ISSUE_NUMBER}.backend"

# ── Create log file ──
LOG_DIR="${CEKERNEL_IPC_DIR}/logs"
mkdir -p "$LOG_DIR"
LOG_FILE="${LOG_DIR}/worker-${ISSUE_NUMBER}.log"

# ── Stale worktree/branch cleanup (retry safety) ──
# If a previous spawn failure + incomplete rollback left stale worktree or branch,
# clean them up before creating new ones.
cleanup_stale_worktree() {
  local worktree="$1" branch="$2"
  # Registered as git worktree (.git file holds worktree reference)
  if [[ -f "${worktree}/.git" ]]; then
    echo "Warning: stale worktree found at ${worktree}, removing..." >&2
    git worktree remove --force "$worktree" 2>/dev/null || true
  fi
  # Not registered in git worktree list, but directory still exists
  if [[ -d "$worktree" ]]; then
    echo "Warning: orphaned worktree directory found at ${worktree}, removing..." >&2
    rm -rf "$worktree"
    git worktree prune 2>/dev/null || true
  fi
  # Delete stale branch
  if git rev-parse --verify "$branch" >/dev/null 2>&1; then
    echo "Warning: stale branch found: ${branch}, deleting..." >&2
    git branch -D "$branch" 2>/dev/null || true
  fi
}

# ── Create or reuse worktree ──
if [[ "$RESUME" -eq 1 ]]; then
  # Resume mode: reuse existing worktree (must already exist)
  if [[ ! -d "$WORKTREE" ]]; then
    echo "Error: worktree not found for resume: ${WORKTREE}" >&2
    echo "Cannot resume without an existing worktree." >&2
    exit 1
  fi
  echo "resume: reusing worktree $WORKTREE" >&2

  # Re-register trust (may have been cleaned up)
  register_trust "$WORKTREE"

  # NOTE: Resume markers (## Resume Reason: ...) are NOT cleared here.
  # The Worker reads the marker to determine its startup mode, then clears
  # it as self-cleanup. Clearing here would race with the Orchestrator's
  # marker write and prevent the Worker from entering the correct mode.

  # Verify checkpoint exists for resume (Worker only)
  # Checkpoints are written only on SUSPEND signal, which is a Worker-only concept.
  # Reviewer resumes always lack a checkpoint — this is expected, not a warning.
  if [[ "$AGENT_TYPE" == "worker" ]]; then
    if checkpoint_file_exists "$WORKTREE"; then
      echo "checkpoint: $(checkpoint_file_path "$WORKTREE")" >&2
    else
      # No SUSPEND checkpoint (e.g. a Worker stopped mid-phase with its worktree kept):
      # the Worker resumes from the worktree itself (interrupted resume, #712).
      echo "Note: no checkpoint file found; the Worker determines its startup mode from the worktree state (commits, uncommitted changes, an existing PR)." >&2
    fi
  fi
else
  # Normal mode: create new worktree
  mkdir -p "$WORKTREE_DIR"
  cleanup_stale_worktree "$WORKTREE" "$BRANCH"
  git worktree add -b "$BRANCH" "$WORKTREE" "origin/${BASE_BRANCH}"

  # Register trust (so process can start without trust prompt)
  register_trust "$WORKTREE"

  # Extract issue data into worktree (session memory: page cache)
  # Processes read .cekernel-task.md locally instead of calling gh issue view,
  # reducing GitHub API calls and context window consumption.
  # Record the base branch so the Worker targets it with `gh pr create --base` (#562)
  create_task_file "$WORKTREE" "$ISSUE_NUMBER" "$ISSUE_REPO" "$BASE_BRANCH"
  echo "task file: $(task_file_path "$WORKTREE")" >&2
fi

echo "worktree: $WORKTREE" >&2
echo "branch:   $BRANCH" >&2

# ── Permission preflight (ADR-0012 Amendment 4, layer 1) ──
# Coarse check only: warn when the target repo checkout lacks a
# .claude/settings.json with a non-empty permissions.allow, because the
# spawned process may then stall silently on a permission prompt
# ("blocked"). Full resolution (settings hierarchy, Bash(cmd) globs, the
# safety classifier) is an explicit Non-Goal — there is no platform query
# API, and reimplementing the engine would fail worse than the gap it
# closes. Per-tool permit/deny is caught at layer 3 via bg_is_blocked
# (ADR-0018). The preflight warns noisily and never aborts the spawn.
permission_preflight() {
  local settings="${1}/.claude/settings.json"
  local gap=""
  if [[ ! -f "$settings" ]]; then
    gap="no .claude/settings.json in the target repo"
  elif ! jq -e '.permissions.allow | length > 0' "$settings" >/dev/null 2>&1; then
    gap="permissions.allow in .claude/settings.json is empty, missing, or unparsable"
  fi
  [[ -n "$gap" ]] || return 0
  cat >&2 <<EOF
Warning: permission preflight: ${gap}.
  The spawned process may stall silently (blocked) waiting for tool
  permission. To avoid this, either:
    - add an allowlist to the target repo's .claude/settings.json, e.g.
        {"permissions": {"allow": ["Bash", "Edit", "Write", "Read"]}}
    - or launch with an explicit --permission-mode acceptEdits.
  Proceeding anyway (coarse check only — ADR-0012 Amendment 4).
EOF
}
permission_preflight "$WORKTREE"

# ── Compute cekernel script paths for process PATH ──
CEKERNEL_WORKER_SCRIPTS="$(cd "${SCRIPT_DIR}/../process" && pwd)"
CEKERNEL_SHARED_SCRIPTS="$(cd "${SCRIPT_DIR}/../shared" && pwd)"

# ── Write .cekernel-env to worktree ──
# Instead of embedding a 200+ char export string in the prompt (which LLMs
# can truncate, losing :$PATH and breaking basic commands like wc/grep),
# write env vars to a file and use a short "source .cekernel-env" prefix.
cat > "${WORKTREE}/.cekernel-env" <<EOF
export CEKERNEL_SESSION_ID=${CEKERNEL_SESSION_ID}
export CEKERNEL_IPC_DIR=${CEKERNEL_IPC_DIR}
export CEKERNEL_ENV=${CEKERNEL_ENV}
export PATH=${CEKERNEL_WORKER_SCRIPTS}:${CEKERNEL_SHARED_SCRIPTS}:\$PATH
EOF

# ── Launch process via backend ──
# If --prompt was provided, use it. Otherwise, use the default Worker prompt.
# PATH and env vars are propagated via .cekernel-env sourced by the spawn path (bg-session.sh).
# Cross-repo issues (#440): the prompt references the issue as owner/repo#N
# and tells the process to target issue-related gh commands at that repo.
CROSS_REPO_NOTE=""
if [[ -n "$ISSUE_REPO" ]]; then
  CROSS_REPO_NOTE=" The issue lives in ${ISSUE_REPO} (see the repo: field in .cekernel-task.md); pass --repo ${ISSUE_REPO} to issue-related gh commands."
fi

if [[ -n "$CUSTOM_PROMPT" ]]; then
  PROMPT="${CUSTOM_PROMPT}"
elif [[ "$RESUME" -eq 1 ]]; then
  PROMPT="Resume issue ${ISSUE_REF}. Determine the startup mode per the Worker Protocol (changes-requested marker, then .cekernel-checkpoint.md, then the worktree state: commits ahead of the base, uncommitted changes, an existing PR for the branch), then continue from where the previous Worker left off.${CROSS_REPO_NOTE} First read the target repository's CLAUDE.md and fully follow its conventions. Follow only the kernel Worker Protocol for lifecycle: implement → create PR → verify CI. When done, run notify-complete.sh ${ISSUE_NUMBER} ci-passed <pr-number>."
else
  PROMPT="Resolve issue ${ISSUE_REF}.${CROSS_REPO_NOTE} First read the target repository's CLAUDE.md and fully follow its conventions. Follow only the kernel Worker Protocol for lifecycle: implement → create PR → verify CI. When done, run notify-complete.sh ${ISSUE_NUMBER} ci-passed <pr-number>."
fi

# Backend handles workspace resolution, window spawning, and handle file management internally.
# Callers pass (issue, type, worktree, prompt, agent-name) — the backend decides how to launch.
backend_spawn_worker "$ISSUE_NUMBER" "$AGENT_TYPE" "$WORKTREE" "$PROMPT" "$AGENT_NAME"

# ── Update lock holder with the worker token ──
# spawn.sh ($$) is short-lived and exits after launching the process.
# Without this update, stale detection would always see a dead holder,
# causing false stale-lock recovery and potential duplicate spawns.
# All backends return an opaque session token verified via the
# claude-bg session verdict (ADR-0005 Amendment 1, ADR-0016 Phase 5, ADR-0018);
# issue-lock also still handles numeric PIDs (kill -0).
BACKEND_HANDLE=$(backend_get_handle "$ISSUE_NUMBER" "$AGENT_TYPE" 2>/dev/null) || true
if [[ -n "$BACKEND_HANDLE" && "$BACKEND_HANDLE" != "null" ]]; then
  issue_lock_update_pid "$REPO_ROOT" "$ISSUE_NUMBER" "$BACKEND_HANDLE"
fi

# ── State: READY (Worktree ready, Claude agent starting) ──
worker_state_write "$ISSUE_NUMBER" READY "agent-starting"

# ── Record spawn marker (.spawned file) ──
# Persists across cleanup for post-mortem transcript discovery.
# transcript-locator.sh scans these to reverse-lookup which session handled an issue.
# Also stores the epoch timestamp used for uptime calculation.
date +%s > "${CEKERNEL_IPC_DIR}/${AGENT_TYPE}-${ISSUE_NUMBER}.spawned"

# ── Record lifecycle event in log ──
if [[ "$RESUME" -eq 1 ]]; then
  echo "[$(date -u +%Y-%m-%dT%H:%M:%SZ)] RESUME issue=#${ISSUE_NUMBER} branch=${BRANCH} priority=${PRIORITY} type=${AGENT_TYPE}" >> "$LOG_FILE"
  echo "session: $CEKERNEL_SESSION_ID" >&2
  echo "${AGENT_TYPE} resumed: issue #${ISSUE_NUMBER}" >&2
else
  echo "[$(date -u +%Y-%m-%dT%H:%M:%SZ)] SPAWN issue=#${ISSUE_NUMBER} branch=${BRANCH} priority=${PRIORITY} type=${AGENT_TYPE}" >> "$LOG_FILE"
  echo "session: $CEKERNEL_SESSION_ID" >&2
  echo "${AGENT_TYPE} spawned: issue #${ISSUE_NUMBER}" >&2
fi

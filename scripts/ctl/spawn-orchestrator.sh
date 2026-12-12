#!/usr/bin/env bash
# spawn-orchestrator.sh — Spawn Orchestrator as a `claude --bg` background session
#
# Usage: spawn-orchestrator.sh <prompt>
#
# Launches the Orchestrator agent as a `claude --bg` background agent
# session in the current repository's main working tree (ADR-0016 Phase 2).
# The on-demand daemon owns and supervises the process; cekernel captures
# the daemon-assigned session ID and persists it deterministically to
# ${CEKERNEL_IPC_DIR}/orchestrator.claude-session-id at spawn time — this
# replaces both orchestrator.pid liveness management and the post-startup
# discovery heuristic that mis-attributed concurrent sessions (#571).
#
# Unlike Workers, the Orchestrator does not need its own worktree or
# state management — it is the managing process, not a managed one.
#
# Environment:
#   CEKERNEL_SESSION_ID — Session identifier (required, set by skill)
#   CEKERNEL_ENV — Environment profile (default: default)
#   CEKERNEL_AGENT_ORCHESTRATOR — Agent name (default: orchestrator)
#
# Output: captured Claude Code session token (stdout) — the full session
#   UUID, or the short ID (first 8 hex chars) as a degraded fallback
# Exit codes:
#   0 — Orchestrator spawned successfully
#   1 — General error (spawn or session-ID capture failed)
set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]:-${(%):-%x}}")" && pwd)"
source "${SCRIPT_DIR}/../shared/load-env.sh"
source "${SCRIPT_DIR}/../shared/session-id.sh"
source "${SCRIPT_DIR}/../shared/resolve-repo-root.sh"
source "${SCRIPT_DIR}/../shared/bare-mode.sh"
source "${SCRIPT_DIR}/../shared/claude-bg.sh"
source "${SCRIPT_DIR}/../shared/claude-session-id.sh"

PROMPT="${1:?Usage: spawn-orchestrator.sh <prompt>}"
REPO_ROOT="$(resolve_repo_root)"

# --bare is conditional on auth availability (ADR-0016 Amendment 1):
# bare_mode_prepare drops --bare (OAuth/keychain auth) with a stderr notice
# when no bare-compatible auth path exists — interactive spawn paths branch
# instead of hard-failing.
bare_mode_prepare "$REPO_ROOT"

# ── Session settings: disable background tasks (#558, #702) ──
# A --bg session inherits the DAEMON's env, not this process's: an export
# here never reaches the session when the daemon is already running
# (verified v2.1.346, #702). The env therefore travels in the session's
# settings (`env` key), which the session applies itself. A second
# --settings replaces the first entirely (verified with claude -p, v2.1.346), so the
# user's CEKERNEL_CLAUDE_SETTINGS (e.g. apiKeyHelper for scheduled runs)
# is merged into ONE file that replaces bare_mode_prepare's --settings.
SETTINGS_SRC="${CEKERNEL_CLAUDE_SETTINGS:-}"
SETTINGS_FILE="${CEKERNEL_IPC_DIR}/orchestrator.settings.json"
if [[ -n "$SETTINGS_SRC" ]]; then
  if ! jq -e 'type == "object"' "$SETTINGS_SRC" >/dev/null 2>&1; then
    echo "Error: CEKERNEL_CLAUDE_SETTINGS must be a path to a readable JSON object file: ${SETTINGS_SRC}" >&2
    exit 1
  fi
else
  SETTINGS_SRC=/dev/null
fi
# Owner-only: the merged copy may carry secrets from the user's env.
# Remove first so an earlier, wider-mode file is not reused.
rm -f "$SETTINGS_FILE"
( umask 077
  jq -n --slurpfile src "$SETTINGS_SRC" \
    '($src[0] // {}) | .env = ((.env // {}) + {"CLAUDE_CODE_DISABLE_BACKGROUND_TASKS": "1"})' \
    > "$SETTINGS_FILE" )

SPAWN_FLAGS=()
_skip_next=0
for _flag in "${CEKERNEL_BARE_FLAGS[@]}"; do
  if [[ "$_skip_next" -eq 1 ]]; then _skip_next=0; continue; fi
  if [[ "$_flag" == "--settings" ]]; then _skip_next=1; continue; fi
  SPAWN_FLAGS+=("$_flag")
done
SPAWN_FLAGS+=(--settings "$SETTINGS_FILE")

# ── Resolve agent name ──
AGENT_NAME="${CEKERNEL_AGENT_ORCHESTRATOR:-orchestrator}"

# ── Compute cekernel script paths for Orchestrator PATH ──
CEKERNEL_ORCHESTRATOR_SCRIPTS="$(cd "${SCRIPT_DIR}/../orchestrator" && pwd)"
CEKERNEL_PROCESS_SCRIPTS="$(cd "${SCRIPT_DIR}/../process" && pwd)"
CEKERNEL_SHARED_SCRIPTS="$(cd "${SCRIPT_DIR}/../shared" && pwd)"

# ── Generate env.sh for Orchestrator env delivery (#652) ──
# env.sh is the SOLE delivery channel for CEKERNEL_* — the Orchestrator
# sources it on every Bash call. claude_bg_spawn scrubs CEKERNEL_* from
# the spawn env (#688), so no daemon (auto-started or pre-existing) ever
# carries a session's CEKERNEL_* (ADR-0018 Decision 3, #589).
{
  # Required variables — always include (some may not be exported, e.g.
  # CEKERNEL_ENV is set but not exported by load-env.sh)
  printf 'export CEKERNEL_SESSION_ID="%s"\n' "$CEKERNEL_SESSION_ID"
  printf 'export CEKERNEL_IPC_DIR="%s"\n' "$CEKERNEL_IPC_DIR"
  printf 'export CEKERNEL_ENV="%s"\n' "${CEKERNEL_ENV:-default}"
  # Additional CEKERNEL_* variables from the exported environment
  # (agent names, auto-merge, etc. — set by the invoking skill)
  while IFS='=' read -r _key _val; do
    case "$_key" in
      CEKERNEL_SESSION_ID|CEKERNEL_IPC_DIR|CEKERNEL_ENV) continue ;;
      CEKERNEL_*) printf 'export %s="%s"\n' "$_key" "$_val" ;;
    esac
  done < <(env | sort)
  # PATH with cekernel script directories
  printf 'export PATH="%s:%s:%s:$PATH"\n' \
    "$CEKERNEL_ORCHESTRATOR_SCRIPTS" \
    "$CEKERNEL_PROCESS_SCRIPTS" \
    "$CEKERNEL_SHARED_SCRIPTS"
} > "${CEKERNEL_IPC_DIR}/env.sh"

# ── Launch Orchestrator as a background agent session ──
# Subshell exports are best-effort (reach auto-started daemons only).
# The reliable env channel is env.sh above — the Orchestrator sources it.
# CEKERNEL_* is NOT exported here: claude_bg_spawn scrubs it (#688), so
# such exports are unreachable by design — env.sh is the sole channel.
# Background tasks stay disabled via the settings file above: under --bg
# an auto-detached Bash call no longer kills the process (#558), but
# whether a background-task completion re-invokes a `done` session is
# unverified — without re-invocation the Orchestrator would stall silently.
# stderr discarded — analysis uses transcripts.
SHORT_ID=$(
  export PATH="${CEKERNEL_ORCHESTRATOR_SCRIPTS}:${CEKERNEL_PROCESS_SCRIPTS}:${CEKERNEL_SHARED_SCRIPTS}:${PATH}" && \
  claude_bg_spawn "$REPO_ROOT" "${SPAWN_FLAGS[@]}" --agent "$AGENT_NAME" "$PROMPT" 2>/dev/null
) || {
  echo "Error: claude --bg spawn failed for Orchestrator" >&2
  exit 1
}

# ── Capture the daemon-assigned session ID (ADR-0016 normative order) ──
# Primary: short ID from the spawn line, prefix-matched against the
# roster. Fallback: newest background session at the repo-root cwd (kind
# filter excludes interactive sessions — #571).

# agents --json reports realpath'd cwd (e.g. /tmp → /private/tmp)
CWD_REAL=$(cd "$REPO_ROOT" && pwd -P)

if ! CLAUDE_SESSION_ID=$(claude_bg_capture_session_id "$SHORT_ID" "$CWD_REAL"); then
  if [[ -n "$SHORT_ID" ]]; then
    # Degraded: the short ID is a usable prefix token (liveness/stop work),
    # but transcript direct lookup needs the full UUID — warn, don't fail.
    echo "Warning: could not resolve full session UUID for Orchestrator;" \
      "using short ID ${SHORT_ID}" >&2
    CLAUDE_SESSION_ID="$SHORT_ID"
  else
    echo "Error: session-ID capture failed for Orchestrator" \
      "(no short ID in spawn output, no matching background session)" >&2
    exit 1
  fi
fi

# Persist the captured token for orchctl count/ps/gc liveness and
# post-mortem transcript discovery (deterministic — #571).
claude_session_id_persist "$CLAUDE_SESSION_ID"

# Record spawn marker for elapsed display and post-mortem transcript
# discovery (transcript-locator.sh checks orchestrator.spawned to decide
# whether to use agentSetting-based scan).
date +%s > "${CEKERNEL_IPC_DIR}/orchestrator.spawned"

echo "Orchestrator spawned: claude-session=${CLAUDE_SESSION_ID}, agent=${AGENT_NAME}, session=${CEKERNEL_SESSION_ID}" >&2
echo "$CLAUDE_SESSION_ID"

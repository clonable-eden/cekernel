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

# ── Failure cleanup (#744) ──
# Until claude --bg succeeds no Orchestrator can exist, so a failure
# removes the files this script writes (the settings file may carry
# secrets). After --bg succeeds the session may be running and sources
# env.sh on every Bash call: a later failure keeps the files and names the
# dir for a human. The session dir and its `repo` file belong to the
# launching skill and are never touched here.
OWN_METADATA=(
  "${CEKERNEL_IPC_DIR}/orchestrator.settings.json"
  "${CEKERNEL_IPC_DIR}/env.sh"
  "${CEKERNEL_IPC_DIR}/orchestrator.repo-root"
)

# A session dir that already holds launch metadata belongs to an earlier
# launch that may still be running (#749): writing env.sh would change
# its environment, and the cleanup above would delete its files. Refuse
# before the trap is armed, touching nothing, and say that the earlier
# Orchestrator may still be running so the caller does not relaunch.
for _existing in "${OWN_METADATA[@]}" "${CEKERNEL_IPC_DIR}/orchestrator.claude-session-id"; do
  if [[ -e "$_existing" ]]; then
    echo "Error: ${CEKERNEL_IPC_DIR} already holds orchestrator metadata" \
      "($(basename "$_existing")) from an earlier launch, whose Orchestrator" \
      "may still be running. Check 'claude agents' before launching again." >&2
    exit 1
  fi
done

SESSION_MAY_EXIST=0
SPAWN_ERR=""
# After --bg succeeded, every failure says "may still be running":
# orchestrator-launch.md routes on that phrase to report instead of
# relaunching a second Orchestrator (#750).
_spawn_orchestrator_on_exit() {
  local rc=$?
  [[ -z "$SPAWN_ERR" ]] || rm -f "$SPAWN_ERR"
  [[ "$rc" -ne 0 ]] || return 0
  if [[ "$SESSION_MAY_EXIST" -eq 0 ]]; then
    rm -f "${OWN_METADATA[@]}"
  else
    echo "The Orchestrator may still be running, so its metadata is kept in" \
      "${CEKERNEL_IPC_DIR}. Check 'claude agents'; once no session for this" \
      "launch is running, remove that directory by hand." >&2
  fi
}
trap _spawn_orchestrator_on_exit EXIT

# --bare is conditional on auth availability (ADR-0016 Amendment 1):
# bare_mode_prepare drops --bare (OAuth/keychain auth) with a stderr notice
# when no bare-compatible auth path exists — interactive spawn paths branch
# instead of hard-failing.
bare_mode_prepare "$REPO_ROOT"

# ── Session settings: disable background tasks (#558, #702) ──
# Session env must travel in settings, not the spawn env (the session
# inherits the claude daemon's env); bare_mode_add_env merges it with
# CEKERNEL_CLAUDE_SETTINGS into one owner-only --settings file (#729).
bare_mode_add_env "${CEKERNEL_IPC_DIR}/orchestrator.settings.json" \
  CLAUDE_CODE_DISABLE_BACKGROUND_TASKS=1 || exit 1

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

# NOTE: every file this script writes into ${CEKERNEL_IPC_DIR} must also
# be listed in the dead-orchestrator metadata sweep of `orchctl gc`
# (step 3), or the session dir can never be removed (#742).

# ── Record the session's repo root (#737) ──
# orchctl gc copies it into orchestrator.reaped so that suspended/crashed
# records are released only by a gc running in the same repo. Written
# before the spawn so that a session whose token capture fails still
# names its repo.
printf '%s\n' "$REPO_ROOT" > "${CEKERNEL_IPC_DIR}/orchestrator.repo-root"

# ── Launch Orchestrator as a background agent session ──
# Subshell exports are best-effort (reach auto-started daemons only).
# The reliable env channel is env.sh above — the Orchestrator sources it.
# CEKERNEL_* is NOT exported here: claude_bg_spawn scrubs it (#688), so
# such exports are unreachable by design — env.sh is the sole channel.
# Background tasks stay disabled via the settings file above: under --bg
# an auto-detached Bash call no longer kills the process (#558), but
# whether a background-task completion re-invokes a `done` session is
# unverified — without re-invocation the Orchestrator would stall silently.
# claude's stderr is held back and shown only when the spawn fails, so
# that its reason (e.g. an untrusted workspace) reaches the user (#750).
SPAWN_ERR=$(mktemp "${TMPDIR:-/tmp}/cekernel-spawn-err.XXXXXX")
SHORT_ID=$(
  export PATH="${CEKERNEL_ORCHESTRATOR_SCRIPTS}:${CEKERNEL_PROCESS_SCRIPTS}:${CEKERNEL_SHARED_SCRIPTS}:${PATH}" && \
  claude_bg_spawn "$REPO_ROOT" "${CEKERNEL_BARE_FLAGS[@]}" --agent "$AGENT_NAME" "$PROMPT" 2>"$SPAWN_ERR"
) || {
  echo "Error: claude --bg spawn failed for Orchestrator (no session created)" >&2
  sed 's/^/  claude: /' "$SPAWN_ERR" >&2
  exit 1
}
SESSION_MAY_EXIST=1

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

#!/usr/bin/env bash
# backend-adapter.sh — Abstraction layer for Worker process backends
#
# Usage: source backend-adapter.sh
#
# Dispatches to the appropriate backend based on CEKERNEL_BACKEND env var.
# Supported backends: headless (default), wezterm, tmux
#
# Environment:
#   CEKERNEL_BACKEND — Backend to use (default: headless)
#
# External API (7 functions, provided by backends — ADR-0005 Amendment 1,
# ADR-0016 Phase 5):
#   backend_available       — Check if backend is usable
#   backend_spawn_worker    — Start a Worker process (issue, type, worktree, prompt, agent-name)
#   backend_get_handle      — Get the opaque worker token (issue): the
#                             `claude --bg` session token on all backends
#   backend_worker_alive    — Check if Worker is alive (issue): exit 0 on
#                             an alive/blocked/stale-blocked verdict
#                             (ADR-0018 + Amendment 1)
#   backend_worker_status   — Echo the ADR-0018 verdict vocabulary
#                             (alive|blocked|stale-blocked|done|stopped|
#                             not-listed|query-failed|unknown-value|
#                             missing)
#   backend_worker_blocked_cause — Echo, as one JSON line, what a
#                             blocked Worker is waiting for (issue):
#                             waitingFor / tool / program / needs (see
#                             claude_bg_blocked_cause). `needs` is the
#                             full text of an unapproved command — the
#                             caller decides what to publish (#785).
#                             Exit 1 with no output when unknown.
#                             Readable only before the session is
#                             stopped (#776)
#   backend_kill_worker     — Terminate a Worker (issue): session stop +
#                             visualization cleanup on terminal backends
#
# All backends spawn through the shared --bg session core (bg-session.sh).
# Terminal backends (wezterm/tmux) add an attach-only visualization pane
# (`claude attach <token>`); pane close = detach, never worker death
# (ADR-0001 Amendment 1).
#
# Handle files are managed internally by each backend.
# Callers pass only the issue number — never raw pane IDs or session tokens.

# Resolve the directory where this script lives
_BACKEND_ADAPTER_DIR="$(cd "$(dirname "${BASH_SOURCE[0]:-${(%):-%x}}")" && pwd)"

# Select backend (default: headless)
CEKERNEL_ACTIVE_BACKEND="${CEKERNEL_BACKEND:-headless}"

_BACKEND_FILE="${_BACKEND_ADAPTER_DIR}/backends/${CEKERNEL_ACTIVE_BACKEND}.sh"

if [[ ! -f "$_BACKEND_FILE" ]]; then
  echo "Error: unknown backend '${CEKERNEL_ACTIVE_BACKEND}'" >&2
  echo "Supported backends: wezterm, tmux, headless" >&2
  return 1 2>/dev/null || exit 1
fi

source "$_BACKEND_FILE"

# ── Adapter helper (built on the backend API, not provided by backends) ──

# backend_stop_confirm <issue> <type>
# Stop the session for <issue>/<type>, then confirm it ended. Echoes:
#   stopped    — verdict done|stopped|not-listed|missing after the stop
#   survived   — verifiably still alive|blocked|stale-blocked after retries
#   unverified — any other report after retries (query-failed,
#                unknown-value, or no output at all)
# Always exits 0. The degradation policy is the caller's (ADR-0018): a
# slot must not be freed while the session survives (#703).
backend_stop_confirm() {
  local issue="$1" type="$2"
  backend_kill_worker "$issue" "$type" 2>/dev/null || true

  local verdict="" try
  for try in 1 2 3; do
    verdict=$(backend_worker_status "$issue" "$type" 2>/dev/null) || true
    case "$verdict" in
      done|stopped|not-listed|missing) echo "stopped"; return 0 ;;
    esac
    [[ "$try" -lt 3 ]] && sleep 1
  done
  case "$verdict" in
    alive|blocked|stale-blocked) echo "survived" ;;
    *) echo "unverified" ;;
  esac
  return 0
}

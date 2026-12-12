#!/usr/bin/env bash
# issue-lock.sh — Repo × issue granularity lockfile for duplicate Worker prevention
#
# Usage: source issue-lock.sh
#
# Functions:
#   issue_lock_acquire <repo-path> <issue-number>  — Acquire lock ($$ as holder; reclaims a dead holder's lock)
#   issue_lock_release <repo-path> <issue-number>  — Release lock
#   issue_lock_check <repo-path> <issue-number>    — Check lock state (0=locked, 1=unlocked or stale)
#   issue_lock_exists <repo-path> <issue-number>   — 0 if a lock exists, whatever its holder's liveness
#   issue_lock_holder <repo-path> <issue-number>   — Echo the current holder (exit 1 if no lock)
#   issue_lock_release_stale <repo-path> <issue-number> — Release regardless of liveness, guarded
#                                                    against an in-flight reclaim (gc sweep)
#   issue_lock_update_pid <repo-path> <issue-number> <new-pid> — Hand an existing lock to a new holder
#   issue_lock_repo_hash <repo-path>               — Return short hash for repo path
#
# Lock path: ${CEKERNEL_VAR_DIR}/locks/<repo-hash>/<issue-number>.holder
#   A symlink whose target is the holder (PID or session token), so the
#   lock and its holder are published atomically (ADR-0005 Amendment 2).
#   <issue-number>.holder.reap.<holder>/ — short-lived stale-reclaim guard.
#   <issue-number>.lock/pid — legacy directory lock, honored while its
#   holder is alive (transitional; removed in the next major release).
#
# Environment variables (overridable for testing):
#   CEKERNEL_VAR_DIR — Base directory (default: $HOME/.local/var/cekernel)

_ISSUE_LOCK_DIR="$(cd "$(dirname "${BASH_SOURCE[0]:-${(%):-%x}}")" && pwd)"
# Fallback: when BASH_SOURCE[0] does not resolve correctly (e.g., plugin mode
# zsh eval context), use CEKERNEL_SCRIPTS if available.
if [[ ! -f "${_ISSUE_LOCK_DIR}/load-env.sh" && -n "${CEKERNEL_SCRIPTS:-}" ]]; then
  _ISSUE_LOCK_DIR="${CEKERNEL_SCRIPTS}/shared"
fi
source "${_ISSUE_LOCK_DIR}/load-env.sh"
source "${_ISSUE_LOCK_DIR}/claude-bg.sh"

CEKERNEL_VAR_DIR="${CEKERNEL_VAR_DIR:-$HOME/.local/var/cekernel}"

issue_lock_repo_hash() {
  local repo_path="${1:?Usage: issue_lock_repo_hash <repo-path>}"
  if command -v sha256sum >/dev/null 2>&1; then
    echo -n "$repo_path" | sha256sum | cut -c1-12
  else
    echo -n "$repo_path" | shasum -a 256 | cut -c1-12
  fi
}

# _issue_lock_holder_alive <holder>
# exit 0 when the lock holder is alive, exit 1 when it is verifiably dead.
# Numeric holders are PIDs (kill -0). Non-numeric holders are opaque
# session tokens (ADR-0005 Amendment 1) resolved via the claude-bg.sh
# verdict predicate (ADR-0018 — this module never parses agents --json).
#
# Degradation policy (ADR-0018 — the consumer decides): query-failed and
# unknown-value both count as ALIVE. Never steal a lock on doubt —
# duplicate Workers are worse than a lock held until explicit release,
# and schema drift (unknown-value) is not evidence of death.
# stale-blocked (phantom blocked, ADR-0018 Amendment 1) also counts as
# ALIVE: it is an occupied session for every predicate consumer — only
# the orchctl gc triple-guard path may treat it as reapable.
_issue_lock_holder_alive() {
  local holder="$1"

  # Empty holder = corrupt/partial write of a legacy pid file (a symlink
  # holder is never empty). Guard it here: an empty token would fall into
  # the session path below where a prefix match on "" matches EVERY
  # session (#573).
  if [[ -z "$holder" ]]; then
    return 1
  fi

  if [[ "$holder" =~ ^[0-9]+$ ]]; then
    kill -0 "$holder" 2>/dev/null
    return $?
  fi

  local verdict
  verdict=$(claude_bg_token_verdict "$holder" 2>/dev/null) || true
  case "$verdict" in
    alive|blocked|stale-blocked|query-failed|unknown-value) return 0 ;;
    *) return 1 ;;  # done | stopped | not-listed — verifiably dead
  esac
}

# _issue_lock_base <repo-path> <issue-number>
# Echo the lock path prefix: ${CEKERNEL_VAR_DIR}/locks/<hash>/<issue>.
# The lock is "<base>.holder"; a legacy (pre-Amendment 2) lock is the
# directory "<base>.lock/" with a "pid" file.
_issue_lock_base() {
  local hash
  hash=$(issue_lock_repo_hash "$1")
  echo "${CEKERNEL_VAR_DIR}/locks/${hash}/${2}"
}

# _issue_lock_legacy_alive <base>
# exit 0 when a legacy directory lock exists and its holder is alive.
# Transitional (ADR-0005 Amendment 2): honors locks taken by a process
# still running the old version. Removed in the next major release.
_issue_lock_legacy_alive() {
  local legacy="${1}.lock"
  [[ -d "$legacy" ]] || return 1
  local holder
  holder=$(cat "${legacy}/pid" 2>/dev/null) || return 1
  _issue_lock_holder_alive "$holder"
}

# _issue_lock_reap <lock> <holder> [<new-holder>]
# Remove a lock whose holder <holder> was judged dead and, given
# <new-holder>, re-create it held by <new-holder>. exit 0 on success.
# Guarded per holder value: while the lock still names <holder> and we hold
# "<lock>.reap.<holder>", nobody else can change it (ADR-0005 Amendment 2).
# Used by issue_lock_acquire (with $$) and by orchctl gc (remove only).
_issue_lock_reap() {
  local lock="$1" holder="$2" new_holder="${3:-}"
  local guard="${lock}.reap.${holder}"
  mkdir "$guard" 2>/dev/null || return 1  # another reclaimer is active
  local rc=1
  if [[ "$(readlink "$lock" 2>/dev/null)" == "$holder" ]]; then
    rm -f "$lock"
    if [[ -z "$new_holder" ]]; then
      rc=0
    elif ln -sn "$new_holder" "$lock" 2>/dev/null; then
      rc=0
    fi
  fi
  rmdir "$guard" 2>/dev/null || true
  return "$rc"
}

issue_lock_acquire() {
  local repo_path="${1:?Usage: issue_lock_acquire <repo-path> <issue-number>}"
  local issue_number="${2:?Usage: issue_lock_acquire <repo-path> <issue-number>}"

  local base
  base=$(_issue_lock_base "$repo_path" "$issue_number")
  local lock="${base}.holder"
  mkdir -p "$(dirname "$lock")"

  if ! _issue_lock_legacy_alive "$base"; then
    # symlink(2) publishes the lock and its holder atomically. If the lock
    # vanishes between `ln` and `readlink`, retry once more.
    local attempt holder
    for attempt in 1 2 3; do
      if ln -sn "$$" "$lock" 2>/dev/null; then
        return 0
      fi
      holder=$(readlink "$lock" 2>/dev/null) || continue
      if _issue_lock_holder_alive "$holder"; then
        break
      fi
      if _issue_lock_reap "$lock" "$holder" "$$"; then
        return 0
      fi
      break
    done
  fi

  echo "Error: issue #${issue_number} is already locked (repo: ${repo_path})" >&2
  return 1
}

issue_lock_release() {
  local repo_path="${1:?Usage: issue_lock_release <repo-path> <issue-number>}"
  local issue_number="${2:?Usage: issue_lock_release <repo-path> <issue-number>}"

  local base
  base=$(_issue_lock_base "$repo_path" "$issue_number")
  rm -f "${base}.holder"
  # Legacy directory lock (transitional)
  rm -f "${base}.lock/pid"
  rmdir "${base}.lock" 2>/dev/null || true
}

issue_lock_update_pid() {
  local repo_path="${1:?Usage: issue_lock_update_pid <repo-path> <issue-number> <new-pid>}"
  local issue_number="${2:?Usage: issue_lock_update_pid <repo-path> <issue-number> <new-pid>}"
  local new_pid="${3:?Usage: issue_lock_update_pid <repo-path> <issue-number> <new-pid>}"

  local base
  base=$(_issue_lock_base "$repo_path" "$issue_number")
  local lock="${base}.holder"

  if [[ ! -L "$lock" ]]; then
    echo "Error: no lock exists for issue #${issue_number} (repo: ${repo_path})" >&2
    return 1
  fi

  # Publish the new holder atomically: rename(2) replaces the symlink.
  local tmp="${lock}.tmp.$$"
  rm -f "$tmp"
  ln -sn "$new_pid" "$tmp" && mv -f "$tmp" "$lock"
}

# issue_lock_exists <repo-path> <issue-number>
# exit 0 when a lock (current or legacy) exists, regardless of holder
# liveness. For sweeps that release locks under their own conditions.
issue_lock_exists() {
  local repo_path="${1:?Usage: issue_lock_exists <repo-path> <issue-number>}"
  local issue_number="${2:?Usage: issue_lock_exists <repo-path> <issue-number>}"

  local base
  base=$(_issue_lock_base "$repo_path" "$issue_number")
  [[ -L "${base}.holder" || -d "${base}.lock" ]]
}

# issue_lock_holder <repo-path> <issue-number>
# Echo the holder of the current (symlink) lock; exit 1 when there is none.
issue_lock_holder() {
  local repo_path="${1:?Usage: issue_lock_holder <repo-path> <issue-number>}"
  local issue_number="${2:?Usage: issue_lock_holder <repo-path> <issue-number>}"

  local base
  base=$(_issue_lock_base "$repo_path" "$issue_number")
  readlink "${base}.holder" 2>/dev/null
}

# issue_lock_release_stale <repo-path> <issue-number>
# Release a lock on behalf of someone other than its owner (orchctl gc's
# PR-state sweep), whatever the holder's liveness. Uses the guarded
# compare-and-delete: if another process is reclaiming the lock right now
# (its reap guard exists), leave it — exit 1. Legacy locks are released
# directly (transitional).
issue_lock_release_stale() {
  local repo_path="${1:?Usage: issue_lock_release_stale <repo-path> <issue-number>}"
  local issue_number="${2:?Usage: issue_lock_release_stale <repo-path> <issue-number>}"

  local base
  base=$(_issue_lock_base "$repo_path" "$issue_number")
  rm -f "${base}.lock/pid"
  rmdir "${base}.lock" 2>/dev/null || true

  local holder
  holder=$(readlink "${base}.holder" 2>/dev/null) || return 0
  _issue_lock_reap "${base}.holder" "$holder"
}

issue_lock_check() {
  local repo_path="${1:?Usage: issue_lock_check <repo-path> <issue-number>}"
  local issue_number="${2:?Usage: issue_lock_check <repo-path> <issue-number>}"

  local base
  base=$(_issue_lock_base "$repo_path" "$issue_number")

  if _issue_lock_legacy_alive "$base"; then
    return 0  # locked (legacy)
  fi

  local holder
  holder=$(readlink "${base}.holder" 2>/dev/null) || return 1  # unlocked
  if _issue_lock_holder_alive "$holder"; then
    return 0  # locked
  fi
  return 1  # stale
}

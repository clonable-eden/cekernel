#!/usr/bin/env bats
# issue-lock.bats — bats-core tests for scripts/shared/issue-lock.sh
#
# Consolidates (ADR-0017 Decision 4, #552):
#   - test-issue-lock.sh                   (lock lifecycle behavior)
#   - test-issue-lock-load-env-fallback.sh (CEKERNEL_SCRIPTS path fallback)
# zsh-compat coverage lives in tests/shared/zsh-compat.bats.
#
# Also covers session-token lock holders (ADR-0005 Amendment 1, ADR-0016
# Phase 1, #546): under --bg delegation the lock holder is an opaque
# session token, not a PID. Staleness maps to `claude agents --json`
# state: busy|blocked = alive (locked), done|stopped|missing = stale,
# query failure = conservatively alive (never steal a lock on doubt).

load '../helpers/assertions'
load '../helpers/mock-bin'
load '../helpers/mock-claude'

setup() {
  CEKERNEL_DIR="$(cd "${BATS_TEST_DIRNAME}/../.." && pwd)"
  LOCK_SCRIPT="${CEKERNEL_DIR}/scripts/shared/issue-lock.sh"

  # Per-test isolated lock root; neutral profile dirs keep load-env.sh
  # (sourced by issue-lock.sh) from reading real user/project profiles.
  export CEKERNEL_VAR_DIR="${BATS_TEST_TMPDIR}/var"
  mkdir -p "${CEKERNEL_VAR_DIR}/locks" "${BATS_TEST_TMPDIR}/neutral"
  export _CEKERNEL_PLUGIN_ENVS_DIR="${BATS_TEST_TMPDIR}/neutral"
  export _CEKERNEL_PROJECT_ENVS_DIR="${BATS_TEST_TMPDIR}/neutral"
  export _CEKERNEL_USER_ENVS_DIR="${BATS_TEST_TMPDIR}/neutral"

  REPO_A="/tmp/test-repo-alpha"
  REPO_B="/tmp/test-repo-beta"
  ISSUE=42

  source "$LOCK_SCRIPT"
}

# legacy_lock_dir_for <repo> <issue> — pre-Amendment 2 directory lock path.
# Only migration tests plant this format; all others go through the API.
legacy_lock_dir_for() {
  local repo="$1" issue="$2"
  echo "${CEKERNEL_VAR_DIR}/locks/$(issue_lock_repo_hash "$repo")/${issue}.lock"
}

# lock_held_by <holder> — take the lock for REPO_A/ISSUE via the public
# API and hand it to <holder> (as spawn.sh does with the worker token).
lock_held_by() {
  issue_lock_acquire "$REPO_A" "$ISSUE"
  issue_lock_update_pid "$REPO_A" "$ISSUE" "$1"
}

# ── Lock lifecycle ──

@test "issue_lock_acquire takes the lock for the current process" {
  issue_lock_acquire "$REPO_A" "$ISSUE"
  run issue_lock_check "$REPO_A" "$ISSUE"
  assert_eq "check reports locked (holder is this live process)" "0" "$status"
  run issue_lock_exists "$REPO_A" "$ISSUE"
  assert_eq "lock exists" "0" "$status"
}

@test "duplicate acquire fails" {
  issue_lock_acquire "$REPO_A" "$ISSUE"
  run issue_lock_acquire "$REPO_A" "$ISSUE"
  assert_eq "Duplicate acquire fails" "1" "$status"
}

@test "issue_lock_release removes lock" {
  issue_lock_acquire "$REPO_A" "$ISSUE"
  issue_lock_release "$REPO_A" "$ISSUE"
  run issue_lock_exists "$REPO_A" "$ISSUE"
  assert_eq "lock gone after release" "1" "$status"
}

@test "re-acquire after release succeeds" {
  issue_lock_acquire "$REPO_A" "$ISSUE"
  issue_lock_release "$REPO_A" "$ISSUE"
  run issue_lock_acquire "$REPO_A" "$ISSUE"
  assert_eq "Re-acquire after release succeeds" "0" "$status"
}

@test "stale lock (dead PID) is recovered on acquire" {
  lock_held_by 99999
  run issue_lock_acquire "$REPO_A" "$ISSUE"
  assert_eq "Stale lock recovered and acquired" "0" "$status"
}

@test "issue_lock_check returns 0 when locked, 1 when unlocked" {
  issue_lock_acquire "$REPO_A" "$ISSUE"
  run issue_lock_check "$REPO_A" "$ISSUE"
  assert_eq "lock_check returns 0 when locked" "0" "$status"
  issue_lock_release "$REPO_A" "$ISSUE"
  run issue_lock_check "$REPO_A" "$ISSUE"
  assert_eq "lock_check returns 1 when unlocked" "1" "$status"
}

@test "different repos produce different hashes" {
  local hash_a hash_b
  hash_a=$(issue_lock_repo_hash "$REPO_A")
  hash_b=$(issue_lock_repo_hash "$REPO_B")
  assert_eq "Different repos have different hashes" "1" \
    "$([[ "$hash_a" != "$hash_b" ]] && echo 1 || echo 0)"
}

@test "same repo, different issues have independent locks" {
  issue_lock_acquire "$REPO_A" 10
  issue_lock_acquire "$REPO_A" 20
  run issue_lock_check "$REPO_A" 10
  assert_eq "Issue 10 is locked" "0" "$status"
  run issue_lock_check "$REPO_A" 20
  assert_eq "Issue 20 is locked" "0" "$status"

  issue_lock_release "$REPO_A" 10
  run issue_lock_check "$REPO_A" 10
  assert_eq "Issue 10 unlocked after release" "1" "$status"
  run issue_lock_check "$REPO_A" 20
  assert_eq "Issue 20 still locked" "0" "$status"
}

# ── PID update ──

@test "issue_lock_update_pid hands the lock to the new holder" {
  issue_lock_acquire "$REPO_A" "$ISSUE"
  run issue_lock_acquire "$REPO_A" "$ISSUE"
  assert_eq "held by this live process: acquire fails" "1" "$status"
  issue_lock_update_pid "$REPO_A" "$ISSUE" "99999"
  run issue_lock_acquire "$REPO_A" "$ISSUE"
  assert_eq "held by dead 99999: acquire reclaims" "0" "$status"
}

@test "issue_lock_update_pid fails when no lock exists" {
  run issue_lock_update_pid "$REPO_A" 99999 "12345"
  assert_eq "update_pid fails without lock" "1" "$status"
}

@test "issue_lock_check follows updated PID liveness" {
  issue_lock_acquire "$REPO_A" "$ISSUE"
  # Update PID to current process (known alive)
  issue_lock_update_pid "$REPO_A" "$ISSUE" "$$"
  run issue_lock_check "$REPO_A" "$ISSUE"
  assert_eq "lock_check sees updated live PID as locked" "0" "$status"
  # Update PID to a dead process
  issue_lock_update_pid "$REPO_A" "$ISSUE" "99999"
  run issue_lock_check "$REPO_A" "$ISSUE"
  assert_eq "lock_check sees updated dead PID as stale" "1" "$status"
}

# ── load-env.sh path resolution fallback (plugin mode zsh eval context) ──
# issue-lock.sh must find load-env.sh via CEKERNEL_SCRIPTS when BASH_SOURCE[0]
# does not resolve to the real scripts/shared directory.

@test "CEKERNEL_SCRIPTS fallback resolves load-env.sh" {
  # Copy issue-lock.sh to a dir without load-env.sh so BASH_SOURCE resolution
  # fails and the CEKERNEL_SCRIPTS fallback must kick in.
  local fake_dir="${BATS_TEST_TMPDIR}/fake"
  mkdir -p "$fake_dir"
  cp "$LOCK_SCRIPT" "${fake_dir}/issue-lock.sh"
  run bash -c "export CEKERNEL_SCRIPTS='${CEKERNEL_DIR}/scripts'; \
    source '${fake_dir}/issue-lock.sh'; \
    issue_lock_repo_hash '/tmp/test-repo' >/dev/null"
  assert_eq "CEKERNEL_SCRIPTS fallback resolves load-env.sh" "0" "$status"
}

@test "normal BASH_SOURCE resolution works without CEKERNEL_SCRIPTS" {
  run env -u CEKERNEL_SCRIPTS bash -c "source '${LOCK_SCRIPT}'; \
    issue_lock_repo_hash '/tmp/test-repo' >/dev/null"
  assert_eq "Normal BASH_SOURCE resolution works without CEKERNEL_SCRIPTS" \
    "0" "$status"
}

@test "lock functions work via CEKERNEL_SCRIPTS fallback" {
  local fake_dir="${BATS_TEST_TMPDIR}/fake"
  mkdir -p "$fake_dir"
  cp "$LOCK_SCRIPT" "${fake_dir}/issue-lock.sh"
  run bash -c "export CEKERNEL_SCRIPTS='${CEKERNEL_DIR}/scripts'; \
    source '${fake_dir}/issue-lock.sh'; \
    issue_lock_acquire '/tmp/test-fallback-repo' 999 && \
    issue_lock_check '/tmp/test-fallback-repo' 999 && \
    issue_lock_release '/tmp/test-fallback-repo' 999"
  assert_eq "Lock functions work via CEKERNEL_SCRIPTS fallback" "0" "$status"
}

# ── Session-token lock holders (ADR-0005 Amendment 1, #546) ──

TOKEN="aaaa1111-2222-4333-8444-555566667777"

# Create a lock held by an opaque session token
lock_with_token() {
  lock_held_by "${1:-$TOKEN}"
}

@test "acquire fails while the token holder session is busy" {
  mock_claude
  lock_with_token
  mock_claude_enqueue_agents \
    "[$(mock_claude_agent_record "$TOKEN" background /tmp/wt 1700000000000 busy)]"
  run issue_lock_acquire "$REPO_A" "$ISSUE"
  assert_eq "acquire fails (locked)" "1" "$status"
}

@test "acquire fails while the token holder session is blocked" {
  mock_claude
  lock_with_token
  mock_claude_enqueue_agents \
    "[$(mock_claude_agent_record "$TOKEN" background /tmp/wt 1700000000000 blocked)]"
  run issue_lock_acquire "$REPO_A" "$ISSUE"
  assert_eq "acquire fails (locked)" "1" "$status"
}

@test "acquire fails while the token holder session is stale-blocked (occupied, ADR-0018 A1)" {
  # A phantom-blocked holder is still an occupied session — only the gc
  # triple-guard path may treat stale-blocked as reapable. Never steal
  # a lock on a phantom.
  mock_claude
  lock_with_token
  mock_claude_enqueue_agents \
    "[$(mock_claude_agent_record "$TOKEN" background /tmp/wt 1700000000000 stale-blocked)]"
  run issue_lock_acquire "$REPO_A" "$ISSUE"
  assert_eq "acquire fails (locked)" "1" "$status"
}

@test "acquire steals the lock when the token holder session is done" {
  mock_claude
  lock_with_token
  mock_claude_enqueue_agents \
    "[$(mock_claude_agent_record "$TOKEN" background /tmp/wt 1700000000000 done)]"
  run issue_lock_acquire "$REPO_A" "$ISSUE"
  assert_eq "acquire succeeds (stale)" "0" "$status"
}

@test "acquire steals the lock when the token holder session is not listed" {
  mock_claude
  lock_with_token
  # empty agents queue → []
  run issue_lock_acquire "$REPO_A" "$ISSUE"
  assert_eq "acquire succeeds (stale)" "0" "$status"
}

@test "acquire fails when the agents query errors (conservative)" {
  lock_with_token
  mock_bin claude 'exit 1'
  run issue_lock_acquire "$REPO_A" "$ISSUE"
  assert_eq "acquire fails (cannot verify → assume alive)" "1" "$status"
}

@test "acquire fails on an unknown (status, state) pair (conservative)" {
  # ADR-0018 degradation policy: unknown-value is schema drift, not
  # evidence of death — never steal a lock on doubt.
  mock_claude
  lock_with_token
  mock_claude_enqueue_agents \
    "[$(mock_claude_agent_record_pair "$TOKEN" background /tmp/wt 1700000000000 running active)]"
  run issue_lock_acquire "$REPO_A" "$ISSUE"
  assert_eq "acquire fails (unknown-value → assume alive)" "1" "$status"
}

@test "check reports locked while the token holder session is busy" {
  mock_claude
  lock_with_token
  mock_claude_enqueue_agents \
    "[$(mock_claude_agent_record "$TOKEN" background /tmp/wt 1700000000000 busy)]"
  run issue_lock_check "$REPO_A" "$ISSUE"
  assert_eq "check reports locked" "0" "$status"
}

@test "check reports stale when the token holder session is stopped" {
  mock_claude
  lock_with_token
  mock_claude_enqueue_agents \
    "[$(mock_claude_agent_record "$TOKEN" background /tmp/wt 1700000000000 stopped)]"
  run issue_lock_check "$REPO_A" "$ISSUE"
  assert_eq "check reports unlocked (stale)" "1" "$status"
}

@test "acquire ignores a legacy lock whose holder file is empty (corrupt write)" {
  # An empty holder falls into the non-numeric token path where
  # startswith("") matches EVERY session — an unrelated busy session
  # must not keep a corrupt lock alive (PR #572 follow-up, #573).
  mock_claude
  local lock_dir
  lock_dir=$(legacy_lock_dir_for "$REPO_A" "$ISSUE")
  mkdir -p "$lock_dir"
  : > "${lock_dir}/pid"   # empty pid file
  mock_claude_enqueue_agents \
    "[$(mock_claude_agent_record "$TOKEN" background /tmp/wt 1700000000000 busy)]"
  run issue_lock_acquire "$REPO_A" "$ISSUE"
  assert_eq "acquire succeeds (empty holder is stale)" "0" "$status"
}

@test "prefix-matches a short-ID token holder (degraded capture)" {
  mock_claude
  lock_with_token "aaaa1111"
  mock_claude_enqueue_agents \
    "[$(mock_claude_agent_record "$TOKEN" background /tmp/wt 1700000000000 busy)]"
  run issue_lock_acquire "$REPO_A" "$ISSUE"
  assert_eq "acquire fails (short-ID holder alive)" "1" "$status"
}

# ── Holder read API ──

@test "issue_lock_holder echoes the current holder" {
  issue_lock_acquire "$REPO_A" "$ISSUE"
  assert_eq "holder is this process" "$$" "$(issue_lock_holder "$REPO_A" "$ISSUE")"
  issue_lock_update_pid "$REPO_A" "$ISSUE" "$TOKEN"
  assert_eq "holder is the handed-over token" "$TOKEN" "$(issue_lock_holder "$REPO_A" "$ISSUE")"
}

@test "issue_lock_holder fails when no lock exists" {
  run issue_lock_holder "$REPO_A" "$ISSUE"
  assert_eq "exit 1 without a lock" "1" "$status"
}

# ── Legacy directory locks (ADR-0005 Amendment 2, transitional) ──
# A process still running the pre-symlink version holds <issue>.lock/pid.

plant_legacy_lock() {
  local lock_dir
  lock_dir=$(legacy_lock_dir_for "$REPO_A" "$ISSUE")
  mkdir -p "$lock_dir"
  echo "$1" > "${lock_dir}/pid"
}

@test "acquire refuses while a legacy lock has a live holder" {
  plant_legacy_lock "$$"
  run issue_lock_acquire "$REPO_A" "$ISSUE"
  assert_eq "acquire fails" "1" "$status"
  run issue_lock_check "$REPO_A" "$ISSUE"
  assert_eq "check reports locked" "0" "$status"
}

@test "acquire ignores a legacy lock with a dead holder" {
  plant_legacy_lock 99999
  run issue_lock_acquire "$REPO_A" "$ISSUE"
  assert_eq "acquire succeeds" "0" "$status"
}

@test "release removes a legacy lock" {
  plant_legacy_lock "$$"
  run issue_lock_exists "$REPO_A" "$ISSUE"
  assert_eq "legacy lock exists" "0" "$status"
  issue_lock_release "$REPO_A" "$ISSUE"
  run issue_lock_exists "$REPO_A" "$ISSUE"
  assert_eq "legacy lock gone" "1" "$status"
}

@test "issue_lock_exists reports a stale lock as existing" {
  lock_held_by 99999
  run issue_lock_check "$REPO_A" "$ISSUE"
  assert_eq "check reports stale" "1" "$status"
  run issue_lock_exists "$REPO_A" "$ISSUE"
  assert_eq "exists regardless of holder liveness" "0" "$status"
}

# ── Concurrent stale reclaim (#701, ADR-0005 Amendment 2) ──
# Two acquirers race on a lock whose holder is a dead session token.
# The `claude agents --json` shim delays the liveness verdict: the first
# caller gets it after 0.5s, the second after 1.5s. Both read the stale
# holder at t≈0, so the slower one decides on a stale observation after
# the faster one has already reclaimed the lock (path 1 in #701).

# race_acquirer <out-file> — run issue_lock_acquire in a separate process
# (distinct $$). A winner records OK and stays alive for 3s, as spawn.sh
# does until issue_lock_update_pid, so its PID holder is verifiably live.
race_acquirer() {
  local out="$1"
  bash -c "source '${LOCK_SCRIPT}'
    if issue_lock_acquire '${REPO_A}' '${ISSUE}' 2>/dev/null; then
      echo OK > '${out}'; sleep 3
    else
      echo FAIL > '${out}'
    fi" &
}

@test "concurrent reclaim of a stale lock admits exactly one acquirer" {
  local gate="${BATS_TEST_TMPDIR}/verdict-gate"
  mkdir -p "$gate"
  # Dead holder: `agents --json` lists no sessions (not-listed = dead).
  mock_bin claude "if mkdir '${gate}/first' 2>/dev/null; then sleep 0.5; else sleep 1.5; fi
echo '[]'"
  issue_lock_acquire "$REPO_A" "$ISSUE"
  issue_lock_update_pid "$REPO_A" "$ISSUE" "dead0000-1111-4222-8333-444455556666"

  race_acquirer "${BATS_TEST_TMPDIR}/a.out"
  race_acquirer "${BATS_TEST_TMPDIR}/b.out"
  sleep 2.5   # both verdicts returned; any winner is still alive

  local winners
  winners=$(cat "${BATS_TEST_TMPDIR}"/[ab].out 2>/dev/null | grep -c '^OK$' || true)
  run issue_lock_check "$REPO_A" "$ISSUE"
  local check_status="$status"
  wait

  assert_eq "exactly one acquirer wins" "1" "$winners"
  # The winner must actually be published as the holder (path 4 in #701:
  # an acquirer that returns 0 without a lock on disk).
  assert_eq "lock is held by the live winner" "0" "$check_status"
}

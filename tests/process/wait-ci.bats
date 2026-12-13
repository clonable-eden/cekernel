#!/usr/bin/env bats
# wait-ci.bats — Tests for scripts/process/wait-ci.sh
#
# wait-ci.sh is a foreground blocking CI wait primitive for Workers.
# It wraps `gh pr checks --watch` with chunk timeout control to avoid
# Bash tool's 600s hard limit, following watch.sh's chunk pattern (#630).
#
# Contract:
#   - Runs `gh pr checks <pr> --watch` in foreground
#   - Self-limits to CEKERNEL_CI_CHUNK_TIMEOUT (default: 540s)
#   - Waits up to CEKERNEL_CI_REGISTER_GRACE for checks to register (#768)
#   - Returns JSON: {"result":"passed|failed|watching|no-checks", ...}
#   - Exit 0 for all results (caller inspects JSON)

load '../helpers/assertions'
load '../helpers/session'
load '../helpers/mock-bin'

setup() {
  CEKERNEL_DIR="$(cd "${BATS_TEST_DIRNAME}/../.." && pwd)"
  WAIT_CI_SCRIPT="${CEKERNEL_DIR}/scripts/process/wait-ci.sh"

  set_test_session_id
  source "${CEKERNEL_DIR}/scripts/shared/session-id.sh"
  rm -rf "$CEKERNEL_IPC_DIR"
  mkdir -p "$CEKERNEL_IPC_DIR"

  export CEKERNEL_CI_CHUNK_TIMEOUT=5
}

teardown() {
  rm -rf "$CEKERNEL_IPC_DIR"
}

# ── Usage error ──

@test "wait-ci exits 1 without arguments" {
  run bash "$WAIT_CI_SCRIPT"
  assert_eq "exits 1" "1" "$status"
}

# ── All checks passed ──

@test "wait-ci reports passed when gh pr checks --watch exits 0" {
  mock_bin gh 'echo "All checks were successful"; exit 0'

  run bash "$WAIT_CI_SCRIPT" 123
  assert_eq "exits 0" "0" "$status"
  assert_match "result is passed" '"result":"passed"' "$output"
  assert_match "pr number" '"pr":123' "$output"
}

# ── Checks failed ──

@test "wait-ci reports failed when gh pr checks --watch exits non-zero" {
  mock_bin gh 'echo "Some checks were not successful"; exit 1'

  run bash "$WAIT_CI_SCRIPT" 456
  assert_eq "exits 0" "0" "$status"
  assert_match "result is failed" '"result":"failed"' "$output"
  assert_match "pr number" '"pr":456' "$output"
}

# ── Chunk timeout (watching sentinel) ──

@test "wait-ci returns watching when chunk timeout expires" {
  # gh pr checks --watch that never exits (simulated with sleep)
  mock_bin gh 'sleep 60'
  export CEKERNEL_CI_CHUNK_TIMEOUT=2

  run bash "$WAIT_CI_SCRIPT" 789
  assert_eq "exits 0" "0" "$status"
  assert_match "result is watching" '"result":"watching"' "$output"
  assert_match "pr number" '"pr":789' "$output"
}

# ── gh receives correct arguments ──

@test "wait-ci passes correct arguments to gh pr checks" {
  mock_bin gh '
    echo "$@" > "${BATS_TEST_TMPDIR}/gh-args.log"
    echo "All checks were successful"
    exit 0
  '

  run bash "$WAIT_CI_SCRIPT" 42
  local args
  args=$(cat "${BATS_TEST_TMPDIR}/gh-args.log")
  assert_match "pr checks with --watch" "pr checks 42 --watch" "$args"
}

# ── Checks not registered yet (#768) ──
# `gh pr checks --watch` exits non-zero with "no checks reported" when the
# PR has no checks yet (right after `gh pr create`). That is not a failure.

@test "wait-ci waits for checks to register instead of reporting failed" {
  mock_bin gh '
    n=$(cat "${BATS_TEST_TMPDIR}/gh-calls" 2>/dev/null || echo 0)
    n=$((n + 1)); echo "$n" > "${BATS_TEST_TMPDIR}/gh-calls"
    if [[ "$n" -eq 1 ]]; then
      echo "no checks reported on the '"'"'issue/1-x'"'"' branch" >&2
      exit 1
    fi
    echo "All checks were successful"
    exit 0
  '
  export CEKERNEL_CI_REGISTER_GRACE=4
  export CEKERNEL_CI_CHUNK_TIMEOUT=8

  run bash "$WAIT_CI_SCRIPT" 223
  assert_eq "exits 0" "0" "$status"
  assert_match "result is passed" '"result":"passed"' "$output"
  assert_eq "gh called twice" "2" "$(cat "${BATS_TEST_TMPDIR}/gh-calls")"
}

@test "wait-ci reports no-checks when none register within the grace period" {
  mock_bin gh 'echo "no checks reported on the '"'"'issue/1-x'"'"' branch" >&2; exit 1'
  export CEKERNEL_CI_REGISTER_GRACE=0

  run bash "$WAIT_CI_SCRIPT" 227
  assert_eq "exits 0" "0" "$status"
  assert_match "result is no-checks" '"result":"no-checks"' "$output"
  assert_match "pr number" '"pr":227' "$output"
  assert_not_match "not failed" '"result":"failed"' "$output"
}

@test "wait-ci returns watching when the chunk expires after checks register" {
  # First call: no checks yet. Second call: checks pending, --watch blocks.
  mock_bin gh '
    n=$(cat "${BATS_TEST_TMPDIR}/gh-calls" 2>/dev/null || echo 0)
    n=$((n + 1)); echo "$n" > "${BATS_TEST_TMPDIR}/gh-calls"
    if [[ "$n" -eq 1 ]]; then
      echo "no checks reported on the '"'"'issue/1-x'"'"' branch" >&2
      exit 1
    fi
    exec sleep 60
  '
  export CEKERNEL_CI_REGISTER_GRACE=4
  export CEKERNEL_CI_CHUNK_TIMEOUT=8

  run bash "$WAIT_CI_SCRIPT" 228
  assert_eq "exits 0" "0" "$status"
  assert_match "result is watching" '"result":"watching"' "$output"
}

@test "wait-ci exits 1 on a non-integer CEKERNEL_CI_REGISTER_GRACE" {
  mock_bin gh 'echo "All checks were successful"; exit 0'
  export CEKERNEL_CI_REGISTER_GRACE=abc

  run bash "$WAIT_CI_SCRIPT" 1
  assert_eq "exits 1" "1" "$status"
}

@test "wait-ci exits 1 when CEKERNEL_CI_REGISTER_GRACE is not shorter than the chunk" {
  # Elapsed time restarts at 0 on every call, so a grace >= chunk would
  # return watching forever and never reach no-checks.
  mock_bin gh 'echo "All checks were successful"; exit 0'
  export CEKERNEL_CI_CHUNK_TIMEOUT=5
  export CEKERNEL_CI_REGISTER_GRACE=5

  run bash "$WAIT_CI_SCRIPT" 1
  assert_eq "exits 1" "1" "$status"
}

@test "wait-ci exits 1 when CEKERNEL_CI_REGISTER_GRACE leaves no room for a gh call in the chunk" {
  # The grace is checked only between gh calls; a grace close to the chunk
  # lets the chunk expire first on every call (watching forever).
  mock_bin gh 'echo "no checks reported on the '"'"'issue/1-x'"'"' branch" >&2; exit 1'
  export CEKERNEL_CI_CHUNK_TIMEOUT=11
  export CEKERNEL_CI_REGISTER_GRACE=10

  run bash "$WAIT_CI_SCRIPT" 1
  assert_eq "exits 1" "1" "$status"
}

@test "wait-ci reaches no-checks before the chunk with the default grace and a slow gh" {
  mock_bin gh 'sleep 1.5; echo "no checks reported on the '"'"'issue/1-x'"'"' branch" >&2; exit 1'
  export CEKERNEL_CI_CHUNK_TIMEOUT=20
  unset CEKERNEL_CI_REGISTER_GRACE

  run bash "$WAIT_CI_SCRIPT" 1
  assert_eq "exits 0" "0" "$status"
  assert_match "result is no-checks" '"result":"no-checks"' "$output"
}

@test "wait-ci blames CEKERNEL_CI_CHUNK_TIMEOUT for an invalid chunk" {
  mock_bin gh 'echo "All checks were successful"; exit 0'
  export CEKERNEL_CI_CHUNK_TIMEOUT=0
  unset CEKERNEL_CI_REGISTER_GRACE

  run bash "$WAIT_CI_SCRIPT" 1
  assert_eq "exits 1" "1" "$status"
  assert_match "names the chunk variable" "CEKERNEL_CI_CHUNK_TIMEOUT" "$output"
  assert_not_match "does not blame the unset grace" "CEKERNEL_CI_REGISTER_GRACE" "$output"
}

@test "wait-ci prints gh stderr when the chunk expires" {
  mock_bin gh 'echo "gh-progress-marker" >&2; exec sleep 60'
  export CEKERNEL_CI_CHUNK_TIMEOUT=2

  run bash "$WAIT_CI_SCRIPT" 1
  assert_match "result is watching" '"result":"watching"' "$output"
  assert_match "gh stderr shown" "gh-progress-marker" "$output"
}

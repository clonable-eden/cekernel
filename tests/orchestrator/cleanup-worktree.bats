#!/usr/bin/env bats
# cleanup-worktree.bats — bats-core tests for scripts/orchestrator/cleanup-worktree.sh
#
# CEKERNEL_KEEP_WORKTREE=true preserves the worktree and local branch while
# still cleaning up IPC resources (state files are removed so concurrency
# slots do not leak). --force always removes the worktree regardless of
# CEKERNEL_KEEP_WORKTREE (zombie recovery must free the worktree).
#
# WezTerm backend behavior (migrated from test-cleanup-pane.sh):
#   - Session stopped via `claude stop`
#   - Pane killed via `wezterm cli kill-pane`
#   - All panes in same window killed (multi-pane cleanup)
#   - Fallback: only main pane killed when `cli list` returns empty

load '../helpers/assertions'
load '../helpers/mock-bin'
load '../helpers/mock-claude'

setup() {
  CEKERNEL_DIR="$(cd "${BATS_TEST_DIRNAME}/../.." && pwd)"
  CLEANUP_SCRIPT="${CEKERNEL_DIR}/scripts/orchestrator/cleanup-worktree.sh"

  # Test session (isolated IPC dir)
  export CEKERNEL_SESSION_ID="test-cleanup-worktree-00000001"
  source "${CEKERNEL_DIR}/scripts/shared/session-id.sh"
  rm -rf "$CEKERNEL_IPC_DIR"

  TEST_TMP="$(mktemp -d)"

  # Temporary Git repository for testing
  FAKE_REPO="${TEST_TMP}/repo"
  mkdir -p "$FAKE_REPO"
  git -C "$FAKE_REPO" init --quiet
  git -C "$FAKE_REPO" -c user.name="test" -c user.email="test@test" \
    commit --allow-empty -m "initial" --quiet

  # Temporary ~/.claude.json for testing
  export CLAUDE_JSON="${TEST_TMP}/claude.json"
  export LOCK_DIR="${CLAUDE_JSON}.lock"

  # wezterm mock (no-op)
  MOCK_BIN="${TEST_TMP}/mock-bin"
  mkdir -p "$MOCK_BIN"
  printf '#!/usr/bin/env bash\nexit 0\n' > "${MOCK_BIN}/wezterm"
  chmod +x "${MOCK_BIN}/wezterm"
  export PATH="${MOCK_BIN}:${PATH}"
  export CEKERNEL_BACKEND=wezterm

  cd "$FAKE_REPO"
}

teardown() {
  cd /
  rm -rf "$TEST_TMP" "$CEKERNEL_IPC_DIR"
}

# Create a worktree for the given issue number; echoes the worktree path.
setup_worktree() {
  local issue="$1"
  local branch="issue/${issue}-keep-test"
  local worktree="${FAKE_REPO}/.worktrees/${branch}"

  mkdir -p "${FAKE_REPO}/.worktrees"
  git -C "$FAKE_REPO" worktree add -b "$branch" "$worktree" HEAD --quiet
  echo "$worktree"
}

# Create session-scoped IPC resources (state file) for the issue.
setup_ipc() {
  local issue="$1"
  mkdir -p "$CEKERNEL_IPC_DIR"
  echo "RUNNING:2026-07-09T00:00:00Z:phase1:implement" > "${CEKERNEL_IPC_DIR}/worker-${issue}.state"
}

@test "CEKERNEL_KEEP_WORKTREE=true preserves worktree and branch, cleans IPC" {
  local issue="300"
  local worktree
  worktree=$(setup_worktree "$issue")
  setup_ipc "$issue"

  export CEKERNEL_KEEP_WORKTREE=true
  run bash "$CLEANUP_SCRIPT" "$issue"

  assert_eq "keep=true: cleanup exits 0" "0" "$status"
  assert_dir_exists "keep=true: worktree preserved" "$worktree"

  run git -C "$FAKE_REPO" rev-parse --verify --quiet "issue/${issue}-keep-test"
  assert_eq "keep=true: local branch preserved" "0" "$status"

  assert_not_exists "keep=true: state file removed" "${CEKERNEL_IPC_DIR}/worker-${issue}.state"
}

@test "default (unset) removes worktree and branch (regression)" {
  local issue="301"
  local worktree
  worktree=$(setup_worktree "$issue")
  setup_ipc "$issue"

  run bash "$CLEANUP_SCRIPT" "$issue"

  assert_eq "default: cleanup exits 0" "0" "$status"
  assert_not_exists "default: worktree removed" "$worktree"

  run git -C "$FAKE_REPO" rev-parse --verify --quiet "issue/${issue}-keep-test"
  assert_eq "default: local branch deleted" "1" "$status"
}

@test "keep=true + --force removes worktree (force overrides keep)" {
  local issue="302"
  local worktree
  worktree=$(setup_worktree "$issue")
  setup_ipc "$issue"

  export CEKERNEL_KEEP_WORKTREE=true
  run bash "$CLEANUP_SCRIPT" --force "$issue"

  assert_eq "keep=true + --force: cleanup exits 0" "0" "$status"
  assert_not_exists "keep=true + --force: worktree removed" "$worktree"
}

# ── ADR-0020 Phase 1: reaper log retention + exit event on non-TERMINATED reap ──

@test "cleanup retains the lifecycle log (no longer deletes it)" {
  local issue="303"
  local worktree
  worktree=$(setup_worktree "$issue")
  setup_ipc "$issue"

  # Create log file
  mkdir -p "${CEKERNEL_IPC_DIR}/logs"
  echo "[2026-07-09T00:00:00Z] SPAWN issue=#${issue}" > "${CEKERNEL_IPC_DIR}/logs/worker-${issue}.log"

  run bash "$CLEANUP_SCRIPT" "$issue"
  assert_eq "cleanup exits 0" "0" "$status"

  # ADR-0020: log is RETAINED (no longer deleted)
  assert_file_exists "log file retained" "${CEKERNEL_IPC_DIR}/logs/worker-${issue}.log"
}

@test "cleanup appends exit event to log when reaping non-TERMINATED state" {
  local issue="304"
  local worktree
  worktree=$(setup_worktree "$issue")
  setup_ipc "$issue"

  # Create log file
  mkdir -p "${CEKERNEL_IPC_DIR}/logs"
  echo "[2026-07-09T00:00:00Z] SPAWN issue=#${issue}" > "${CEKERNEL_IPC_DIR}/logs/worker-${issue}.log"

  run bash "$CLEANUP_SCRIPT" "$issue"
  assert_eq "cleanup exits 0" "0" "$status"

  # ADR-0020: exit event appended for non-TERMINATED reap
  assert_file_exists "log file retained" "${CEKERNEL_IPC_DIR}/logs/worker-${issue}.log"
  assert_match "exit event logged" "REAP_EXIT" "$(cat "${CEKERNEL_IPC_DIR}/logs/worker-${issue}.log")"
}

@test "cleanup does NOT append exit event when reaping TERMINATED state" {
  local issue="305"
  local worktree
  worktree=$(setup_worktree "$issue")
  setup_ipc "$issue"

  # Set state to TERMINATED (already completed)
  echo "TERMINATED:2026-07-09T00:00:00Z:ci-passed:55" > "${CEKERNEL_IPC_DIR}/worker-${issue}.state"

  # Create log file
  mkdir -p "${CEKERNEL_IPC_DIR}/logs"
  echo "[2026-07-09T00:00:00Z] SPAWN issue=#${issue}" > "${CEKERNEL_IPC_DIR}/logs/worker-${issue}.log"

  run bash "$CLEANUP_SCRIPT" "$issue"
  assert_eq "cleanup exits 0" "0" "$status"

  # No REAP_EXIT event for TERMINATED
  if grep -q "REAP_EXIT" "${CEKERNEL_IPC_DIR}/logs/worker-${issue}.log" 2>/dev/null; then
    echo "FAIL: REAP_EXIT must not be logged for TERMINATED state" >&2
    return 1
  fi
}

# ── WezTerm backend behavior (migrated from test-cleanup-pane.sh) ──

# Override the wezterm mock for tests that need call recording.
# setup() installs a no-op mock; mock_bin (from mock-bin helper) prepends
# a new MOCK_BIN_DIR that takes precedence in PATH.

@test "cleanup stops session via claude stop and kills the pane" {
  local issue="400"
  local worktree
  worktree=$(setup_worktree "$issue")
  setup_ipc "$issue"

  local token="aaaa1111-2222-4333-8444-555566667777"
  echo "$token" > "${CEKERNEL_IPC_DIR}/handle-${issue}.worker"
  echo "42" > "${CEKERNEL_IPC_DIR}/pane-${issue}.worker"

  # Recording mocks
  local wezterm_log="${BATS_TEST_TMPDIR}/wezterm-calls.log"
  local claude_log="${BATS_TEST_TMPDIR}/claude-calls.log"
  mock_bin wezterm "echo \"wezterm \$*\" >> '${wezterm_log}'"
  mock_bin claude "echo \"claude \$*\" >> '${claude_log}'"

  run bash "$CLEANUP_SCRIPT" "$issue"
  assert_eq "cleanup exits 0" "0" "$status"

  # Session stopped via claude stop (truncated to 8-char job ID)
  assert_file_exists "claude was called" "$claude_log"
  assert_match "session stopped" "stop ${token:0:8}" "$(cat "$claude_log")"

  # Pane killed
  assert_file_exists "wezterm was called" "$wezterm_log"
  assert_match "pane killed" "kill-pane.*42" "$(cat "$wezterm_log")"

  # Handle and pane files removed
  assert_not_exists "handle file removed" "${CEKERNEL_IPC_DIR}/handle-${issue}.worker"
  assert_not_exists "pane file removed" "${CEKERNEL_IPC_DIR}/pane-${issue}.worker"
}

@test "cleanup without handle or pane files succeeds without error" {
  local issue="401"
  local worktree
  worktree=$(setup_worktree "$issue")
  setup_ipc "$issue"
  # No handle or pane files created

  local wezterm_log="${BATS_TEST_TMPDIR}/wezterm-calls.log"
  mock_bin wezterm "echo \"wezterm \$*\" >> '${wezterm_log}'"

  run bash "$CLEANUP_SCRIPT" "$issue"
  assert_eq "cleanup exits 0" "0" "$status"

  # No kill-pane call expected
  if [[ -f "$wezterm_log" ]] && grep -q "kill-pane" "$wezterm_log" 2>/dev/null; then
    echo "FAIL: kill-pane called despite no pane file" >&2
    return 1
  fi
}

@test "cleanup kills all panes in the same WezTerm window" {
  local issue="402"
  local worktree
  worktree=$(setup_worktree "$issue")
  setup_ipc "$issue"

  local token="aaaa1111-2222-4333-8444-555566667777"
  echo "$token" > "${CEKERNEL_IPC_DIR}/handle-${issue}.worker"
  echo "42" > "${CEKERNEL_IPC_DIR}/pane-${issue}.worker"

  # wezterm mock: cli list returns multi-pane window JSON
  local wezterm_log="${BATS_TEST_TMPDIR}/wezterm-calls.log"
  mock_bin wezterm "echo \"wezterm \$*\" >> '${wezterm_log}'
if [[ \"\${1:-}\" == \"cli\" && \"\${2:-}\" == \"list\" ]]; then
  cat <<'PJSON'
[
  {\"window_id\": 5, \"tab_id\": 10, \"pane_id\": 42, \"workspace\": \"default\", \"title\": \"claude\", \"cwd\": \"/tmp\"},
  {\"window_id\": 5, \"tab_id\": 10, \"pane_id\": 43, \"workspace\": \"default\", \"title\": \"terminal\", \"cwd\": \"/tmp\"},
  {\"window_id\": 5, \"tab_id\": 10, \"pane_id\": 44, \"workspace\": \"default\", \"title\": \"watch\", \"cwd\": \"/tmp\"},
  {\"window_id\": 99, \"tab_id\": 20, \"pane_id\": 100, \"workspace\": \"other\", \"title\": \"other\", \"cwd\": \"/tmp\"}
]
PJSON
fi"
  mock_bin claude "echo \"claude \$*\" >> '${BATS_TEST_TMPDIR}/claude-calls.log'"

  run bash "$CLEANUP_SCRIPT" "$issue"
  assert_eq "cleanup exits 0" "0" "$status"

  # All panes in same window (42, 43, 44) should be killed
  local wezterm_calls
  wezterm_calls="$(cat "$wezterm_log")"
  assert_match "pane 42 killed" "kill-pane.*--pane-id 42" "$wezterm_calls"
  assert_match "pane 43 killed" "kill-pane.*--pane-id 43" "$wezterm_calls"
  assert_match "pane 44 killed" "kill-pane.*--pane-id 44" "$wezterm_calls"

  # Pane 100 from different window should NOT be killed
  if echo "$wezterm_calls" | grep -q "kill-pane.*--pane-id 100"; then
    echo "FAIL: pane 100 from different window should not be killed" >&2
    return 1
  fi
}

@test "cleanup kills only main pane when cli list returns empty (fallback)" {
  local issue="403"
  local worktree
  worktree=$(setup_worktree "$issue")
  setup_ipc "$issue"

  local token="aaaa1111-2222-4333-8444-555566667777"
  echo "$token" > "${CEKERNEL_IPC_DIR}/handle-${issue}.worker"
  echo "55" > "${CEKERNEL_IPC_DIR}/pane-${issue}.worker"

  # wezterm mock: cli list returns empty array
  local wezterm_log="${BATS_TEST_TMPDIR}/wezterm-calls.log"
  mock_bin wezterm "echo \"wezterm \$*\" >> '${wezterm_log}'
if [[ \"\${1:-}\" == \"cli\" && \"\${2:-}\" == \"list\" ]]; then
  echo '[]'
fi"
  mock_bin claude "echo \"claude \$*\" >> '${BATS_TEST_TMPDIR}/claude-calls.log'"

  run bash "$CLEANUP_SCRIPT" "$issue"
  assert_eq "cleanup exits 0" "0" "$status"

  # Main pane should be killed
  assert_match "main pane killed" "kill-pane.*--pane-id 55" "$(cat "$wezterm_log")"

  # Only 1 kill-pane call
  local kill_count
  kill_count=$(grep -c "kill-pane" "$wezterm_log" 2>/dev/null || echo "0")
  assert_eq "only 1 kill-pane call" "1" "$kill_count"
}

# ── stop must be confirmed before reaping (#703) ──
# Deleting the state file frees the slot (ADR-0020). If the session is
# verifiably still alive after `claude stop`, cleanup must fail noisily
# and leave the state file and worktree in place — otherwise a surviving
# Worker can re-create its state file next to a newly spawned one.

@test "cleanup refuses to reap a session that survives claude stop" {
  export CEKERNEL_BACKEND=headless
  local issue="500"
  local worktree
  worktree=$(setup_worktree "$issue")
  setup_ipc "$issue"
  local token="aaaa1111-2222-4333-8444-555566667777"
  echo "$token" > "${CEKERNEL_IPC_DIR}/handle-${issue}.worker"
  mock_claude
  mock_claude_enqueue_agents \
    "[$(mock_claude_agent_record "$token" background /tmp/wt 1700000000000 busy)]"

  run bash "$CLEANUP_SCRIPT" --force "$issue"
  assert_eq "cleanup fails" "1" "$status"
  assert_file_exists "state file kept (slot still held)" \
    "${CEKERNEL_IPC_DIR}/worker-${issue}.state"
  assert_dir_exists "worktree kept" "$worktree"
}

@test "cleanup reaps once claude stop is confirmed" {
  export CEKERNEL_BACKEND=headless
  local issue="501"
  local worktree
  worktree=$(setup_worktree "$issue")
  setup_ipc "$issue"
  local token="aaaa1111-2222-4333-8444-555566667777"
  echo "$token" > "${CEKERNEL_IPC_DIR}/handle-${issue}.worker"
  mock_claude
  mock_claude_enqueue_agents \
    "[$(mock_claude_agent_record "$token" background /tmp/wt 1700000000000 stopped)]"

  run bash "$CLEANUP_SCRIPT" --force "$issue"
  assert_eq "cleanup exits 0" "0" "$status"
  assert_not_exists "state file removed" "${CEKERNEL_IPC_DIR}/worker-${issue}.state"
  assert_not_exists "worktree removed" "$worktree"
}

@test "cleanup proceeds with a warning when the stop cannot be verified" {
  export CEKERNEL_BACKEND=headless
  local issue="502"
  local worktree
  worktree=$(setup_worktree "$issue")
  setup_ipc "$issue"
  local token="aaaa1111-2222-4333-8444-555566667777"
  echo "$token" > "${CEKERNEL_IPC_DIR}/handle-${issue}.worker"
  mock_claude
  mock_claude_fail_agents   # every status query fails: query-failed

  run bash "$CLEANUP_SCRIPT" --force "$issue"
  assert_eq "cleanup exits 0" "0" "$status"
  assert_file_exists "claude stop was still issued" "${MOCK_CLAUDE_STATE_DIR}/stop.log"
  assert_not_exists "state file removed" "${CEKERNEL_IPC_DIR}/worker-${issue}.state"
  assert_not_exists "worktree removed" "$worktree"
}

# ── reaped-session marker (#737) ──
# orchctl gc leaves orchestrator.reaped in a dead orchestrator's session
# while it keeps resume records; the side that removes the last record
# removes the marker too, so the session dir can be reclaimed.

@test "cleanup of the last kept record removes the reaped marker and the session dir" {
  local issue="310"
  setup_worktree "$issue" >/dev/null
  mkdir -p "$CEKERNEL_IPC_DIR"
  echo "TERMINATED:2026-12-01T10:00:00Z:cancelled:SUSPEND signal received" \
    > "${CEKERNEL_IPC_DIR}/worker-${issue}.state"
  printf 'verdict=done\nrepo_root=/x\n' > "${CEKERNEL_IPC_DIR}/orchestrator.reaped"

  run bash "$CLEANUP_SCRIPT" "$issue"
  assert_eq "cleanup exits 0" "0" "$status"
  assert_not_exists "session dir removed with its marker" "$CEKERNEL_IPC_DIR"
}

@test "cleanup keeps the reaped marker while another kept record remains" {
  local issue="311"
  setup_worktree "$issue" >/dev/null
  mkdir -p "$CEKERNEL_IPC_DIR"
  echo "TERMINATED:2026-12-01T10:00:00Z:cancelled:SUSPEND signal received" \
    > "${CEKERNEL_IPC_DIR}/worker-${issue}.state"
  echo "TERMINATED:2026-12-01T10:00:00Z:crashed:detected-by-gc" \
    > "${CEKERNEL_IPC_DIR}/worker-312.state"
  printf 'verdict=done\nrepo_root=/x\n' > "${CEKERNEL_IPC_DIR}/orchestrator.reaped"

  run bash "$CLEANUP_SCRIPT" "$issue"
  assert_eq "cleanup exits 0" "0" "$status"
  assert_file_exists "marker kept for the remaining record" \
    "${CEKERNEL_IPC_DIR}/orchestrator.reaped"
}

# ── full text of a blocked cause (#792) ──
# watch.sh keeps the command a blocked Worker was waiting on in
# worker-<issue>.blocked-cause. The human who resumes the Worker reads
# it, so it lives exactly as long as the worktree.

setup_blocked_cause() {
  local issue="$1"
  mkdir -p "$CEKERNEL_IPC_DIR"
  echo "needs: approve Bash: make deploy" > "${CEKERNEL_IPC_DIR}/worker-${issue}.blocked-cause"
}

@test "keep=true keeps the blocked cause with the worktree" {
  local issue="320"
  setup_worktree "$issue" >/dev/null
  setup_ipc "$issue"
  setup_blocked_cause "$issue"

  export CEKERNEL_KEEP_WORKTREE=true
  run bash "$CLEANUP_SCRIPT" "$issue"

  assert_eq "cleanup exits 0" "0" "$status"
  assert_not_exists "state file removed" "${CEKERNEL_IPC_DIR}/worker-${issue}.state"
  assert_eq "blocked cause kept" "needs: approve Bash: make deploy" \
    "$(cat "${CEKERNEL_IPC_DIR}/worker-${issue}.blocked-cause")"
}

@test "default removes the blocked cause with the worktree" {
  local issue="321"
  setup_worktree "$issue" >/dev/null
  setup_ipc "$issue"
  setup_blocked_cause "$issue"

  run bash "$CLEANUP_SCRIPT" "$issue"

  assert_eq "cleanup exits 0" "0" "$status"
  assert_not_exists "session dir removed with the blocked cause" "$CEKERNEL_IPC_DIR"
}

@test "keep=true + --force removes the blocked cause with the worktree" {
  local issue="322"
  setup_worktree "$issue" >/dev/null
  setup_ipc "$issue"
  setup_blocked_cause "$issue"

  export CEKERNEL_KEEP_WORKTREE=true
  run bash "$CLEANUP_SCRIPT" --force "$issue"

  assert_eq "cleanup exits 0" "0" "$status"
  assert_not_exists "blocked cause removed" "${CEKERNEL_IPC_DIR}/worker-${issue}.blocked-cause"
}

@test "cleanup leaves the blocked cause of another issue in place" {
  local issue="323"
  setup_worktree "$issue" >/dev/null
  setup_ipc "$issue"
  setup_blocked_cause "$issue"
  setup_blocked_cause 324

  run bash "$CLEANUP_SCRIPT" "$issue"

  assert_eq "cleanup exits 0" "0" "$status"
  assert_not_exists "own blocked cause removed" "${CEKERNEL_IPC_DIR}/worker-${issue}.blocked-cause"
  assert_file_exists "the other blocked cause kept" "${CEKERNEL_IPC_DIR}/worker-324.blocked-cause"
}

@test "cleanup keeps the reaped marker while a blocked cause remains" {
  local issue="325"
  setup_worktree "$issue" >/dev/null
  setup_ipc "$issue"
  setup_blocked_cause "$issue"
  printf 'verdict=done\nrepo_root=/x\n' > "${CEKERNEL_IPC_DIR}/orchestrator.reaped"

  export CEKERNEL_KEEP_WORKTREE=true
  run bash "$CLEANUP_SCRIPT" "$issue"

  assert_eq "cleanup exits 0" "0" "$status"
  assert_file_exists "marker kept for the blocked cause" \
    "${CEKERNEL_IPC_DIR}/orchestrator.reaped"
}

@test "cleanup that removes the last blocked cause removes the reaped marker and the session dir" {
  local issue="326"
  setup_worktree "$issue" >/dev/null
  setup_blocked_cause "$issue"
  printf 'verdict=done\nrepo_root=/x\n' > "${CEKERNEL_IPC_DIR}/orchestrator.reaped"

  run bash "$CLEANUP_SCRIPT" "$issue"

  assert_eq "cleanup exits 0" "0" "$status"
  assert_not_exists "session dir removed with its marker" "$CEKERNEL_IPC_DIR"
}

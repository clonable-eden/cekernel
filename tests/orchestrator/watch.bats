#!/usr/bin/env bats
bats_require_minimum_version 1.5.0
# watch.bats — v2 contract tests for scripts/orchestrator/watch.sh
#
# Under --bg delegation (ADR-0016 Phase 1) watch.sh supervises headless
# Workers via dual-path detection (ADR-0020 Phase 3+4):
#   - State file polling (primary completion path)
#   - Backend verdict (`claude agents --json` state):
#     session gone / terminal state without TERMINATED → crashed
#     blocked (permission-dialog stall) → surfaced as a distinct result
#     busy → keep waiting (no false crash)

load '../helpers/assertions'
load '../helpers/session'
load '../helpers/mock-bin'
load '../helpers/mock-claude'

TOKEN="aaaa1111-2222-4333-8444-555566667777"

setup() {
  CEKERNEL_DIR="$(cd "${BATS_TEST_DIRNAME}/../.." && pwd)"
  WATCH_SCRIPT="${CEKERNEL_DIR}/scripts/orchestrator/watch.sh"

  set_test_session_id
  source "${CEKERNEL_DIR}/scripts/shared/session-id.sh"
  source "${CEKERNEL_DIR}/scripts/shared/worker-state.sh"
  rm -rf "$CEKERNEL_IPC_DIR"
  mkdir -p "${CEKERNEL_IPC_DIR}/logs"

  mock_claude
  export CEKERNEL_BACKEND=headless
  export CEKERNEL_POLL_INTERVAL=1
  export CEKERNEL_WORKER_TIMEOUT=10

  # watch.sh looks the worktree of a blocked issue up with `git worktree
  # list`: run outside any repository unless a test builds its own.
  cd "$BATS_TEST_TMPDIR"
}

teardown() {
  rm -rf "$CEKERNEL_IPC_DIR"
}

@test "watch reports crashed when the session is no longer listed" {
  worker_state_write 40 RUNNING "phase1:implement"
  echo "$TOKEN" > "${CEKERNEL_IPC_DIR}/handle-40.worker"
  # empty agents queue → [] → session missing

  run bash "$WATCH_SCRIPT" 40
  assert_eq "watch exits non-zero" "1" "$status"
  assert_match "result is crashed" '"result":"crashed"' "$output"
  assert_match "WORKER_CRASH logged" "WORKER_CRASH" \
    "$(cat "${CEKERNEL_IPC_DIR}/logs/worker-40.log")"
}

@test "watch reports crashed when the session is done without TERMINATED state" {
  worker_state_write 41 RUNNING "phase1:implement"
  echo "$TOKEN" > "${CEKERNEL_IPC_DIR}/handle-41.worker"
  mock_claude_enqueue_agents \
    "[$(mock_claude_agent_record "$TOKEN" background /tmp/wt 1700000000000 done)]"

  run bash "$WATCH_SCRIPT" 41
  assert_eq "watch exits non-zero" "1" "$status"
  assert_match "result is crashed" '"result":"crashed"' "$output"
}

@test "watch surfaces a blocked session as a distinct result" {
  worker_state_write 42 RUNNING "phase1:implement"
  echo "$TOKEN" > "${CEKERNEL_IPC_DIR}/handle-42.worker"
  mock_claude_enqueue_agents \
    "[$(mock_claude_agent_record "$TOKEN" background /tmp/wt 1700000000000 blocked)]"
  # The blocked session is stopped before it is recorded (#703)
  mock_claude_enqueue_agents \
    "[$(mock_claude_agent_record "$TOKEN" background /tmp/wt 1700000000000 stopped)]"

  run bash "$WATCH_SCRIPT" 42
  assert_eq "watch exits non-zero" "1" "$status"
  assert_match "result is blocked" '"result":"blocked"' "$output"
  assert_match "WORKER_BLOCKED logged" "WORKER_BLOCKED" \
    "$(cat "${CEKERNEL_IPC_DIR}/logs/worker-42.log")"
}

@test "watch does not false-crash a busy session (state fallback completes)" {
  worker_state_write 182 RUNNING "phase1:implement"
  echo "$TOKEN" > "${CEKERNEL_IPC_DIR}/handle-182.worker"
  mock_claude_enqueue_agents \
    "[$(mock_claude_agent_record "$TOKEN" background /tmp/wt 1700000000000 busy)]"

  local out="${BATS_TEST_TMPDIR}/watch-out.json"
  bash "$WATCH_SCRIPT" 182 > "$out" 2>/dev/null &
  local watch_pid=$!
  sleep 2
  worker_state_write 182 TERMINATED "merged:99"
  wait "$watch_pid"

  local result_json
  result_json=$(cat "$out")
  assert_match "result is merged" '"result":"merged"' "$result_json"
  assert_match "detail is 99" '"detail":"99"' "$result_json"
}

# ── ADR-0020 Phase 1a: build_result_from_state splits result and detail ──

@test "state fallback splits result and detail from state payload" {
  worker_state_write 620 RUNNING "phase1:implement"
  echo "$TOKEN" > "${CEKERNEL_IPC_DIR}/handle-620.worker"
  mock_claude_enqueue_agents \
    "[$(mock_claude_agent_record "$TOKEN" background /tmp/wt 1700000000000 busy)]"

  local out="${BATS_TEST_TMPDIR}/watch-out.json"
  bash "$WATCH_SCRIPT" 620 > "$out" 2>/dev/null &
  local watch_pid=$!
  sleep 2
  worker_state_write 620 TERMINATED "ci-passed:42"
  wait "$watch_pid"

  local result_json
  result_json=$(cat "$out")
  assert_match "result is ci-passed" '"result":"ci-passed"' "$result_json"
  assert_match "detail is PR number" '"detail":"42"' "$result_json"
}

@test "state fallback handles detail with colons (backward compat)" {
  worker_state_write 621 RUNNING "phase1:implement"
  echo "$TOKEN" > "${CEKERNEL_IPC_DIR}/handle-621.worker"
  mock_claude_enqueue_agents \
    "[$(mock_claude_agent_record "$TOKEN" background /tmp/wt 1700000000000 busy)]"

  local out="${BATS_TEST_TMPDIR}/watch-out.json"
  bash "$WATCH_SCRIPT" 621 > "$out" 2>/dev/null &
  local watch_pid=$!
  sleep 2
  worker_state_write 621 TERMINATED "failed:CI failed: 3 times"
  wait "$watch_pid"

  local result_json
  result_json=$(cat "$out")
  assert_match "result is failed" '"result":"failed"' "$result_json"
  assert_match "detail preserves colons" '"detail":"CI failed: 3 times"' "$result_json"
}

@test "state fallback handles old format without detail (backward compat)" {
  worker_state_write 622 RUNNING "phase1:implement"
  echo "$TOKEN" > "${CEKERNEL_IPC_DIR}/handle-622.worker"
  mock_claude_enqueue_agents \
    "[$(mock_claude_agent_record "$TOKEN" background /tmp/wt 1700000000000 busy)]"

  local out="${BATS_TEST_TMPDIR}/watch-out.json"
  bash "$WATCH_SCRIPT" 622 > "$out" 2>/dev/null &
  local watch_pid=$!
  sleep 2
  # Old format: detail is just the result, no colon separator
  worker_state_write 622 TERMINATED "ci-passed"
  wait "$watch_pid"

  local result_json
  result_json=$(cat "$out")
  assert_match "result is ci-passed" '"result":"ci-passed"' "$result_json"
  assert_match "detail is empty for old format" '"detail":""' "$result_json"
}

@test "watch does not false-crash on a transient agents query failure" {
  # `claude agents --json` failing (daemon restarting) is NOT evidence
  # the session died — watch must keep polling instead of reporting a
  # crash (PR #572 follow-up, #573). Completion then arrives via the
  # state-file fallback.
  worker_state_write 573 RUNNING "phase1:implement"
  echo "$TOKEN" > "${CEKERNEL_IPC_DIR}/handle-573.worker"
  mock_bin claude 'exit 1'

  local out="${BATS_TEST_TMPDIR}/watch-out.json"
  bash "$WATCH_SCRIPT" 573 > "$out" 2>/dev/null &
  local watch_pid=$!
  sleep 2
  worker_state_write 573 TERMINATED "merged:#999"
  wait "$watch_pid"

  local result_json
  result_json=$(cat "$out")
  assert_match "result is merged" '"result":"merged"' "$result_json"
  assert_match "detail is #999" '"detail":"#999"' "$result_json"
}

@test "watch escalates after repeated consecutive agents query failures (ADR-0018)" {
  # Degradation policy: query-failed is retried, but a PERSISTENT failure
  # must escalate to the caller instead of silently polling to the
  # generic timeout — the detail warns the worker may still be running.
  worker_state_write 593 RUNNING "phase1:implement"
  echo "$TOKEN" > "${CEKERNEL_IPC_DIR}/handle-593.worker"
  mock_bin claude 'exit 1'
  export CEKERNEL_WATCH_QUERY_RETRY_MAX=2

  run bash "$WATCH_SCRIPT" 593
  assert_eq "watch exits non-zero" "1" "$status"
  assert_match "result is error" '"result":"error"' "$output"
  assert_match "detail names the query failure" "query" "$output"
  assert_match "detail warns the worker may still be running" \
    "may still be running" "$output"
}

@test "watch retries an unknown (status, state) pair instead of crash-flagging (ADR-0018)" {
  # Schema drift (unknown-value) is not evidence of death — watch keeps
  # polling and completion arrives via the state-file fallback.
  worker_state_write 594 RUNNING "phase1:implement"
  echo "$TOKEN" > "${CEKERNEL_IPC_DIR}/handle-594.worker"
  mock_claude_enqueue_agents \
    "[$(mock_claude_agent_record_pair "$TOKEN" background /tmp/wt 1700000000000 running active)]"
  export CEKERNEL_WATCH_QUERY_RETRY_MAX=10

  local out="${BATS_TEST_TMPDIR}/watch-out.json"
  bash "$WATCH_SCRIPT" 594 > "$out" 2>/dev/null &
  local watch_pid=$!
  sleep 2
  worker_state_write 594 TERMINATED "merged:#999"
  wait "$watch_pid"

  local result_json
  result_json=$(cat "$out")
  assert_match "result is merged" '"result":"merged"' "$result_json"
  assert_match "detail is #999" '"detail":"#999"' "$result_json"
}

# ── ADR-0020 Phase 1: watch.sh terminal-state writes ──

@test "watch writes TERMINATED:crashed state when backend reports crashed" {
  worker_state_write 700 RUNNING "phase1:implement"
  echo "$TOKEN" > "${CEKERNEL_IPC_DIR}/handle-700.worker"
  # empty agents queue → [] → session missing → crashed

  run bash "$WATCH_SCRIPT" 700
  assert_eq "watch exits non-zero" "1" "$status"
  assert_match "result is crashed" '"result":"crashed"' "$output"
  # ADR-0020: watch.sh writes TERMINATED state for crashed exit
  local state_line
  state_line=$(cat "${CEKERNEL_IPC_DIR}/worker-700.state")
  assert_match "state is TERMINATED" "^TERMINATED:" "$state_line"
  assert_match "detail is crashed" "crashed:" "$state_line"
}

@test "watch writes TERMINATED:blocked state when backend reports blocked" {
  worker_state_write 701 RUNNING "phase1:implement"
  echo "$TOKEN" > "${CEKERNEL_IPC_DIR}/handle-701.worker"
  mock_claude_enqueue_agents \
    "[$(mock_claude_agent_record "$TOKEN" background /tmp/wt 1700000000000 blocked)]"
  # The blocked session is stopped before it is recorded (#703)
  mock_claude_enqueue_agents \
    "[$(mock_claude_agent_record "$TOKEN" background /tmp/wt 1700000000000 stopped)]"

  run bash "$WATCH_SCRIPT" 701
  assert_eq "watch exits non-zero" "1" "$status"
  assert_match "result is blocked" '"result":"blocked"' "$output"
  # ADR-0020: watch.sh writes TERMINATED state for blocked exit
  local state_line
  state_line=$(cat "${CEKERNEL_IPC_DIR}/worker-701.state")
  assert_match "state is TERMINATED" "^TERMINATED:" "$state_line"
  assert_match "detail is blocked" "blocked:" "$state_line"
}

@test "watch defers stale-blocked to the worker state file — no TERMINATED:blocked fabrication (ADR-0018 A1)" {
  # Phantom blocked (state:blocked, no waitingFor): the CLI presents no
  # evidence of a stall, so the Worker's own state file stays the source
  # of truth — watch keeps polling and must never fabricate a
  # TERMINATED:blocked record. Genuine blocked keeps the current
  # pipeline (test above) unchanged.
  worker_state_write 703 RUNNING "phase3:ci-waiting"
  echo "$TOKEN" > "${CEKERNEL_IPC_DIR}/handle-703.worker"
  mock_claude_enqueue_agents \
    "[$(mock_claude_agent_record "$TOKEN" background /tmp/wt 1700000000000 stale-blocked)]"

  local out="${BATS_TEST_TMPDIR}/watch-out.json"
  # 1s state poll so several backend verdict checks (1s cadence) run
  # against the phantom BEFORE the worker completes at ~3s
  CEKERNEL_STATE_POLL_INTERVAL=1 bash "$WATCH_SCRIPT" 703 > "$out" 2>/dev/null &
  local watch_pid=$!
  sleep 3
  # The state file must still be the Worker's own record at this point
  assert_match "no TERMINATED:blocked fabricated while polling" "^RUNNING:" \
    "$(cat "${CEKERNEL_IPC_DIR}/worker-703.state")"
  worker_state_write 703 TERMINATED "ci-passed:99"
  wait "$watch_pid"

  local result_json
  result_json=$(cat "$out")
  assert_match "completion arrives via the state file" '"result":"ci-passed"' "$result_json"
  assert_match "detail is 99" '"detail":"99"' "$result_json"
}

@test "watch does NOT write TERMINATED for timeout (slot held)" {
  worker_state_write 702 RUNNING "phase1:implement"
  echo "$TOKEN" > "${CEKERNEL_IPC_DIR}/handle-702.worker"
  mock_claude_enqueue_agents \
    "[$(mock_claude_agent_record "$TOKEN" background /tmp/wt 1700000000000 busy)]"
  export CEKERNEL_WORKER_TIMEOUT=2

  run bash "$WATCH_SCRIPT" 702
  # timeout exits non-zero
  assert_eq "watch exits non-zero" "1" "$status"
  assert_match "result is timeout" '"result":"timeout"' "$output"
  # ADR-0020: timeout does NOT write TERMINATED — slot held
  local state_line
  state_line=$(cat "${CEKERNEL_IPC_DIR}/worker-702.state")
  assert_match "state is NOT TERMINATED" "^RUNNING:" "$state_line"
}

@test "watch does NOT write TERMINATED for query-escalated (slot held)" {
  worker_state_write 703 RUNNING "phase1:implement"
  echo "$TOKEN" > "${CEKERNEL_IPC_DIR}/handle-703.worker"
  mock_bin claude 'exit 1'
  export CEKERNEL_WATCH_QUERY_RETRY_MAX=2

  run bash "$WATCH_SCRIPT" 703
  assert_eq "watch exits non-zero" "1" "$status"
  assert_match "result is error" '"result":"error"' "$output"
  # ADR-0020: query-escalated does NOT write TERMINATED — slot held
  local state_line
  state_line=$(cat "${CEKERNEL_IPC_DIR}/worker-703.state")
  assert_match "state is NOT TERMINATED" "^RUNNING:" "$state_line"
}

# ── ADR-0020 Phase 1: write-once race (dead verdict + prior TERMINATED record) ──

@test "watch consumes existing TERMINATED record instead of writing crashed" {
  # Simulate: Worker writes TERMINATED just before backend reports dead
  worker_state_write 704 RUNNING "phase1:implement"
  echo "$TOKEN" > "${CEKERNEL_IPC_DIR}/handle-704.worker"

  # Start watch in background
  local out="${BATS_TEST_TMPDIR}/watch-out-704.json"
  bash "$WATCH_SCRIPT" 704 > "$out" 2>/dev/null &
  local watch_pid=$!
  sleep 1

  # Worker writes TERMINATED (simulating notify-complete before backend finishes)
  worker_state_write 704 TERMINATED "ci-passed:55"
  wait "$watch_pid" || true

  local result_json
  result_json=$(cat "$out")
  # write-once: watch should report ci-passed (from state), NOT crashed
  assert_match "result is ci-passed (write-once)" '"result":"ci-passed"' "$result_json"
  assert_match "detail is 55" '"detail":"55"' "$result_json"

  # State file must still say TERMINATED with ci-passed (not overwritten with crashed)
  local state_line
  state_line=$(cat "${CEKERNEL_IPC_DIR}/worker-704.state")
  assert_match "state preserved as ci-passed" "ci-passed:55" "$state_line"
}

# ── ADR-0020 Phase 1: polling split (state 5s, backend 30s) ──

@test "watch polls state at STATE_POLL_INTERVAL, not POLL_INTERVAL" {
  worker_state_write 705 RUNNING "phase1:implement"
  echo "$TOKEN" > "${CEKERNEL_IPC_DIR}/handle-705.worker"
  mock_claude_enqueue_agents \
    "[$(mock_claude_agent_record "$TOKEN" background /tmp/wt 1700000000000 busy)]"

  # Set state poll to 1s and backend poll to 30s
  # If state poll works at 1s, completion via state should be detected quickly
  export CEKERNEL_STATE_POLL_INTERVAL=1
  export CEKERNEL_POLL_INTERVAL=30
  export CEKERNEL_WORKER_TIMEOUT=10

  local out="${BATS_TEST_TMPDIR}/watch-out-705.json"
  bash "$WATCH_SCRIPT" 705 > "$out" 2>/dev/null &
  local watch_pid=$!

  # Write TERMINATED after 2s — should be detected within ~3s (1s poll + margin)
  sleep 2
  worker_state_write 705 TERMINATED "ci-passed:66"

  # Wait for watch to finish (with a timeout)
  local waited=0
  while kill -0 "$watch_pid" 2>/dev/null && [[ $waited -lt 8 ]]; do
    sleep 1
    waited=$((waited + 1))
  done

  if kill -0 "$watch_pid" 2>/dev/null; then
    kill "$watch_pid" 2>/dev/null || true
    echo "FAIL: watch did not detect state within 8s (STATE_POLL_INTERVAL should be 1s)" >&2
    return 1
  fi

  wait "$watch_pid" || true
  local result_json
  result_json=$(cat "$out")
  assert_match "result is ci-passed" '"result":"ci-passed"' "$result_json"
}

@test "watch resolves the headless backend from the env profile (#182 regression)" {
  worker_state_write 183 RUNNING "phase1:implement"
  echo "$TOKEN" > "${CEKERNEL_IPC_DIR}/handle-183.worker"
  mock_claude_enqueue_agents \
    "[$(mock_claude_agent_record "$TOKEN" background /tmp/wt 1700000000000 busy)]"

  # Backend comes from the env profile, NOT from CEKERNEL_BACKEND
  local env_dir="${BATS_TEST_TMPDIR}/envs"
  mkdir -p "$env_dir"
  echo "CEKERNEL_BACKEND=headless" > "${env_dir}/test-headless.env"
  export CEKERNEL_ENV=test-headless
  export _CEKERNEL_PLUGIN_ENVS_DIR="$env_dir"
  unset CEKERNEL_BACKEND

  local out="${BATS_TEST_TMPDIR}/watch-out.json"
  bash "$WATCH_SCRIPT" 183 > "$out" 2>/dev/null &
  local watch_pid=$!
  sleep 2
  worker_state_write 183 TERMINATED "merged:#999"
  wait "$watch_pid"

  local result_json
  result_json=$(cat "$out")
  assert_match "no false crash — result is merged" '"result":"merged"' "$result_json"
  assert_match "detail is #999" '"detail":"#999"' "$result_json"
}

# ── #630: chunk-based sentinel exit ──

@test "watch returns watching sentinel at chunk boundary (exit 0)" {
  # When CEKERNEL_WATCH_CHUNK_TIMEOUT < CEKERNEL_WORKER_TIMEOUT, watch
  # should exit 0 with a "watching" result at the chunk boundary — not
  # wait until WORKER_TIMEOUT.
  worker_state_write 630 RUNNING "phase1:implement"
  echo "$TOKEN" > "${CEKERNEL_IPC_DIR}/handle-630.worker"
  mock_claude_enqueue_agents \
    "[$(mock_claude_agent_record "$TOKEN" background /tmp/wt 1700000000000 busy)]"

  export CEKERNEL_WATCH_CHUNK_TIMEOUT=2
  export CEKERNEL_WORKER_TIMEOUT=10
  export CEKERNEL_STATE_POLL_INTERVAL=1

  # Create .spawned file with a recent epoch
  date +%s > "${CEKERNEL_IPC_DIR}/worker-630.spawned"

  run bash "$WATCH_SCRIPT" 630
  assert_eq "watch exits 0 at chunk boundary" "0" "$status"
  assert_match "result is watching" '"result":"watching"' "$output"
}

@test "watching sentinel includes elapsed seconds from .spawned" {
  worker_state_write 631 RUNNING "phase1:implement"
  echo "$TOKEN" > "${CEKERNEL_IPC_DIR}/handle-631.worker"
  mock_claude_enqueue_agents \
    "[$(mock_claude_agent_record "$TOKEN" background /tmp/wt 1700000000000 busy)]"

  export CEKERNEL_WATCH_CHUNK_TIMEOUT=2
  export CEKERNEL_WORKER_TIMEOUT=3600
  export CEKERNEL_STATE_POLL_INTERVAL=1

  # .spawned 60 seconds ago
  echo "$(( $(date +%s) - 60 ))" > "${CEKERNEL_IPC_DIR}/worker-631.spawned"

  local out="${BATS_TEST_TMPDIR}/watch-out-631.json"
  bash "$WATCH_SCRIPT" 631 > "$out" 2>/dev/null
  local exit_code=$?

  local result_json
  result_json=$(cat "$out")
  assert_eq "watch exits 0" "0" "$exit_code"
  assert_match "result is watching" '"result":"watching"' "$result_json"
  # elapsed should be ≥60 (60s before spawn + ~2s chunk wait)
  local elapsed
  elapsed=$(echo "$result_json" | jq -r '.elapsed')
  [[ "$elapsed" -ge 60 ]]
}

# ── #630: cumulative elapsed from .spawned ──

@test "timeout is based on cumulative elapsed from .spawned, not per-invocation" {
  # If .spawned is old enough that cumulative elapsed exceeds WORKER_TIMEOUT,
  # watch should return timeout immediately (within one chunk).
  worker_state_write 632 RUNNING "phase1:implement"
  echo "$TOKEN" > "${CEKERNEL_IPC_DIR}/handle-632.worker"
  mock_claude_enqueue_agents \
    "[$(mock_claude_agent_record "$TOKEN" background /tmp/wt 1700000000000 busy)]"

  export CEKERNEL_WORKER_TIMEOUT=10
  export CEKERNEL_WATCH_CHUNK_TIMEOUT=5
  export CEKERNEL_STATE_POLL_INTERVAL=1

  # .spawned 15 seconds ago — already past WORKER_TIMEOUT of 10s
  echo "$(( $(date +%s) - 15 ))" > "${CEKERNEL_IPC_DIR}/worker-632.spawned"

  run bash "$WATCH_SCRIPT" 632
  assert_eq "watch exits non-zero for timeout" "1" "$status"
  assert_match "result is timeout" '"result":"timeout"' "$output"
}

@test "completion within chunk is still detected normally" {
  # Chunk timeout should not interfere with normal state-file completion
  worker_state_write 633 RUNNING "phase1:implement"
  echo "$TOKEN" > "${CEKERNEL_IPC_DIR}/handle-633.worker"
  mock_claude_enqueue_agents \
    "[$(mock_claude_agent_record "$TOKEN" background /tmp/wt 1700000000000 busy)]"

  export CEKERNEL_WATCH_CHUNK_TIMEOUT=10
  export CEKERNEL_WORKER_TIMEOUT=3600
  export CEKERNEL_STATE_POLL_INTERVAL=1

  date +%s > "${CEKERNEL_IPC_DIR}/worker-633.spawned"

  local out="${BATS_TEST_TMPDIR}/watch-out-633.json"
  bash "$WATCH_SCRIPT" 633 > "$out" 2>/dev/null &
  local watch_pid=$!
  sleep 2
  worker_state_write 633 TERMINATED "ci-passed:77"
  wait "$watch_pid"

  local result_json
  result_json=$(cat "$out")
  assert_match "result is ci-passed" '"result":"ci-passed"' "$result_json"
  assert_match "detail is 77" '"detail":"77"' "$result_json"
}

# ── #651: banner accuracy — chunk timeout vs true completion ──

@test "chunk timeout banner says still running, not All workers finished" {
  # When chunk timeout fires (watching sentinel), the banner must NOT say
  # "All workers finished" — that is a Rule of Least Surprise violation.
  worker_state_write 651 RUNNING "phase1:implement"
  echo "$TOKEN" > "${CEKERNEL_IPC_DIR}/handle-651.worker"
  mock_claude_enqueue_agents \
    "[$(mock_claude_agent_record "$TOKEN" background /tmp/wt 1700000000000 busy)]"

  export CEKERNEL_WATCH_CHUNK_TIMEOUT=2
  export CEKERNEL_WORKER_TIMEOUT=10
  export CEKERNEL_STATE_POLL_INTERVAL=1

  date +%s > "${CEKERNEL_IPC_DIR}/worker-651.spawned"

  run bash "$WATCH_SCRIPT" 651
  assert_eq "watch exits 0 at chunk boundary" "0" "$status"
  # "All workers finished" must NOT appear in output (stdout+stderr via run)
  if [[ "$output" == *"All workers finished"* ]]; then
    echo "FAIL: 'All workers finished' banner appeared during chunk timeout" >&2
    echo "  output: $output" >&2
    return 1
  fi
  # Correct banner for chunk timeout should mention still running
  assert_match "banner says still running" "still running" "$output"
}

@test "true completion banner says All workers finished" {
  # When all workers genuinely complete, the banner must still say
  # "All workers finished" — only chunk timeouts should use a different banner.
  worker_state_write 652 RUNNING "phase1:implement"
  echo "$TOKEN" > "${CEKERNEL_IPC_DIR}/handle-652.worker"
  mock_claude_enqueue_agents \
    "[$(mock_claude_agent_record "$TOKEN" background /tmp/wt 1700000000000 busy)]"

  export CEKERNEL_WATCH_CHUNK_TIMEOUT=10
  export CEKERNEL_WORKER_TIMEOUT=3600
  export CEKERNEL_STATE_POLL_INTERVAL=1

  date +%s > "${CEKERNEL_IPC_DIR}/worker-652.spawned"

  local out="${BATS_TEST_TMPDIR}/watch-out-652.json"
  local err="${BATS_TEST_TMPDIR}/watch-err-652.txt"
  bash "$WATCH_SCRIPT" 652 > "$out" 2>"$err" &
  local watch_pid=$!
  sleep 2
  worker_state_write 652 TERMINATED "ci-passed:88"
  wait "$watch_pid"

  local stderr_text
  stderr_text=$(cat "$err")
  assert_match "banner says All workers finished" "All workers finished" "$stderr_text"
}

# ── blocked: stop before recording, never record while alive (#703) ──
# A blocked session can be approved via `claude attach`, so it is not dead.
# watch.sh must stop it before writing TERMINATED:blocked (kill-then-record)
# and must not write TERMINATED when the stop cannot be confirmed — the
# slot accounting (ADR-0020) assumes non-TERMINATED ⇔ live Worker.

@test "watch stops a blocked session before recording TERMINATED:blocked" {
  worker_state_write 710 RUNNING "phase1:implement"
  echo "$TOKEN" > "${CEKERNEL_IPC_DIR}/handle-710.worker"
  mock_claude_enqueue_agents \
    "[$(mock_claude_agent_record "$TOKEN" background /tmp/wt 1700000000000 blocked)]"
  mock_claude_enqueue_agents \
    "[$(mock_claude_agent_record "$TOKEN" background /tmp/wt 1700000000000 stopped)]"

  run bash "$WATCH_SCRIPT" 710
  assert_eq "watch exits non-zero" "1" "$status"
  assert_match "result is blocked" '"result":"blocked"' "$output"
  assert_file_exists "claude stop was called" "${MOCK_CLAUDE_STATE_DIR}/stop.log"
  assert_match "the blocked session was stopped" "${TOKEN:0:8}" \
    "$(cat "${MOCK_CLAUDE_STATE_DIR}/stop.log")"
  assert_match "TERMINATED:blocked recorded after the stop" "^TERMINATED:.*blocked:" \
    "$(cat "${CEKERNEL_IPC_DIR}/worker-710.state")"
}

@test "watch escalates without recording TERMINATED when a blocked session survives the stop" {
  worker_state_write 711 RUNNING "phase1:implement"
  echo "$TOKEN" > "${CEKERNEL_IPC_DIR}/handle-711.worker"
  # Stays blocked after `claude stop` (the last response repeats)
  mock_claude_enqueue_agents \
    "[$(mock_claude_agent_record "$TOKEN" background /tmp/wt 1700000000000 blocked)]"

  run bash "$WATCH_SCRIPT" 711
  assert_eq "watch exits non-zero" "1" "$status"
  assert_match "result is error (escalation)" '"result":"error"' "$output"
  assert_match "state is not TERMINATED (slot still held)" "^RUNNING:" \
    "$(cat "${CEKERNEL_IPC_DIR}/worker-711.state")"
}

@test "watch escalates without recording TERMINATED when the stop of a blocked session cannot be verified" {
  worker_state_write 712 RUNNING "phase1:implement"
  echo "$TOKEN" > "${CEKERNEL_IPC_DIR}/handle-712.worker"
  mock_claude_enqueue_agents \
    "[$(mock_claude_agent_record "$TOKEN" background /tmp/wt 1700000000000 blocked)]"
  # Every status query after the stop returns an unparseable report
  mock_claude_enqueue_agents "not-json"

  run bash "$WATCH_SCRIPT" 712
  assert_eq "watch exits non-zero" "1" "$status"
  assert_match "result is error (escalation)" '"result":"error"' "$output"
  assert_match "state is not TERMINATED (slot still held)" "^RUNNING:" \
    "$(cat "${CEKERNEL_IPC_DIR}/worker-712.state")"
}

# ── blocked: record what the session was waiting for (#776, #785) ──
# The pending tool call is readable only while the session is blocked:
# `claude stop` clears it. watch.sh reads it before the stop. The result
# detail and the state record end up in an issue comment, so they carry
# the tool and program name only; the command text stays local — in the
# IPC directory (worker-<issue>.blocked-cause) and in the worker log. It
# is never written to the worktree, where a commit could pick it up (#792).

# Build a repository with a worktree for <issue>, cd into the repository
# and set WORKTREE.
make_issue_worktree() {
  local issue="$1"
  local repo="${BATS_TEST_TMPDIR}/repo"
  git init -q "$repo"
  git -C "$repo" -c user.name=test -c user.email=test@example.com \
    commit -q --allow-empty -m init
  git -C "$repo" worktree add -q -b "issue/${issue}-blocked" \
    "${repo}/.worktrees/issue/${issue}-blocked"
  WORKTREE=$(cd "${repo}/.worktrees/issue/${issue}-blocked" && pwd -P)
  cd "$repo"
}

# Start a blocked session for <issue> that stops when asked, waiting on <needs>
blocked_session() {
  local issue="$1" needs="$2"
  worker_state_write "$issue" RUNNING "phase1:implement"
  echo "$TOKEN" > "${CEKERNEL_IPC_DIR}/handle-${issue}.worker"
  mock_claude_enqueue_agents \
    "[$(mock_claude_agent_record "$TOKEN" background /tmp/wt 1700000000000 blocked)]"
  mock_claude_enqueue_agents \
    "[$(mock_claude_agent_record "$TOKEN" background /tmp/wt 1700000000000 blocked)]"
  mock_claude_enqueue_agents \
    "[$(mock_claude_agent_record "$TOKEN" background /tmp/wt 1700000000000 stopped)]"
  mock_claude_job_needs "$TOKEN" "$needs"
}

# The path that a result detail gives for the full text
full_text_path() {
  echo "$1" | sed -n 's/.*full text: \(.*\.blocked-cause\).*/\1/p'
}

# The session's IPC directory as a result detail names it: the variable
# name is not expanded, so that no path of this machine is published (#802)
published_ipc_dir() {
  echo "\${CEKERNEL_VAR_DIR}/ipc/${CEKERNEL_SESSION_ID}"
}

# The files git sees as new or changed in WORKTREE
worktree_changes() {
  git -C "$WORKTREE" status --porcelain --untracked-files=all --ignored
}

@test "watch publishes the tool and program of a blocked session, not the arguments" {
  make_issue_worktree 720
  blocked_session 720 "approve Bash: make deploy --token=s3cr3t"

  run --separate-stderr bash "$WATCH_SCRIPT" 720
  assert_eq "watch exits non-zero" "1" "$status"
  assert_eq "result is blocked" "blocked" "$(echo "$output" | jq -r '.result')"
  local detail
  detail=$(echo "$output" | jq -r '.detail')
  assert_match "detail names waitingFor" "waitingFor: permission prompt" "$detail"
  assert_match "detail names the tool" "tool: Bash" "$detail"
  assert_match "detail names the program" "program: make" "$detail"
  assert_not_match "the result line has no argument" "deploy|s3cr3t" "$output"
  assert_not_match "stderr has no argument" "deploy|s3cr3t" "$stderr"
  local state_record
  state_record=$(cat "${CEKERNEL_IPC_DIR}/worker-720.state")
  assert_match "the state record names the program" "program: make" "$state_record"
  assert_not_match "the state record has no argument" "deploy|s3cr3t" "$state_record"
}

@test "watch keeps the full command in the IPC directory and the worker log" {
  make_issue_worktree 724
  blocked_session 724 "approve Bash: make deploy --token=s3cr3t"

  run --separate-stderr bash "$WATCH_SCRIPT" 724
  local file="${CEKERNEL_IPC_DIR}/worker-724.blocked-cause"
  assert_eq "the detail points at the file in the IPC directory" \
    "$(published_ipc_dir)/worker-724.blocked-cause" \
    "$(full_text_path "$(echo "$output" | jq -r '.detail')")"
  assert_match "the file keeps the full command" \
    "approve Bash: make deploy --token=s3cr3t" "$(cat "$file")"
  assert_eq "the file is readable by its owner only" "-rw-------" \
    "$(ls -l "$file" | cut -c1-10)"
  assert_match "the worker log keeps the full command" \
    "WORKER_BLOCKED_CAUSE .*approve Bash: make deploy --token=s3cr3t" \
    "$(cat "${CEKERNEL_IPC_DIR}/logs/worker-724.log")"
}

@test "watch writes nothing to the worktree of a blocked session" {
  # The repository has no ignore rule for cekernel files (#792)
  make_issue_worktree 725
  blocked_session 725 "approve Bash: make deploy"

  run --separate-stderr bash "$WATCH_SCRIPT" 725
  assert_file_exists "the full text file" "${CEKERNEL_IPC_DIR}/worker-725.blocked-cause"
  assert_eq "the worktree has no new file, ignored or not" "" "$(worktree_changes)"
}

@test "watch names the tool only when the pending call is not a Bash command" {
  make_issue_worktree 726
  blocked_session 726 "approve Write: /etc/secret.conf"

  run --separate-stderr bash "$WATCH_SCRIPT" 726
  local detail
  detail=$(echo "$output" | jq -r '.detail')
  assert_match "detail names the tool" "tool: Write" "$detail"
  assert_not_match "detail names no program" "program:" "$detail"
  assert_not_match "the result line has no input" "secret.conf" "$output"
}

@test "watch names no program when the command starts with an env assignment" {
  make_issue_worktree 727
  blocked_session 727 "approve Bash: API_TOKEN=s3cr3t curl https://example.com"

  run --separate-stderr bash "$WATCH_SCRIPT" 727
  local detail
  detail=$(echo "$output" | jq -r '.detail')
  assert_match "detail names the tool" "tool: Bash" "$detail"
  assert_not_match "the result line has no part of the command" \
    "program:|API_TOKEN|s3cr3t|curl" "$output"
}

@test "watch emits valid JSON when the pending command has quotes and newlines" {
  make_issue_worktree 721
  blocked_session 721 "approve Bash: python3 - <<'EOF'
open(\"Makefile\", \"w\")
EOF"

  run --separate-stderr bash "$WATCH_SCRIPT" 721
  assert_eq "watch exits non-zero" "1" "$status"
  assert_eq "one result line" "1" "${#lines[@]}"
  assert_eq "result is blocked" "blocked" "$(echo "$output" | jq -r '.result')"
  assert_match "detail names the program" "program: python3" \
    "$(echo "$output" | jq -r '.detail')"
  assert_not_match "the result line has no part of the script" "Makefile" "$output"
  assert_eq "the state record is one line" "1" \
    "$(wc -l < "${CEKERNEL_IPC_DIR}/worker-721.state" | tr -d ' ')"
  assert_match "the file keeps the script" 'open\("Makefile", "w"\)' \
    "$(cat "${CEKERNEL_IPC_DIR}/worker-721.blocked-cause")"
  assert_eq "the cause is one line of the worker log" "1" \
    "$(grep -c "Makefile" "${CEKERNEL_IPC_DIR}/logs/worker-721.log")"
}

@test "watch caps the length of the full command it keeps" {
  make_issue_worktree 728
  local long
  long=$(printf 'x%.0s' $(seq 1 20000))
  blocked_session 728 "approve Bash: make ${long}END"

  run --separate-stderr bash "$WATCH_SCRIPT" 728
  assert_eq "result is blocked" "blocked" "$(echo "$output" | jq -r '.result')"
  local file="${CEKERNEL_IPC_DIR}/worker-728.blocked-cause"
  local log="${CEKERNEL_IPC_DIR}/logs/worker-728.log"
  [ "$(wc -c < "$file")" -lt 6000 ]
  [ "$(wc -c < "$log")" -lt 8000 ]
  assert_not_match "the tail is cut from the file" "END" "$(cat "$file")"
  assert_match "the file says it was truncated" "truncated" "$(cat "$file")"
  assert_match "the log says it was truncated" "WORKER_BLOCKED_CAUSE .*truncated" "$(cat "$log")"
  [ "${#output}" -lt 1000 ]
  [ "$(wc -c < "${CEKERNEL_IPC_DIR}/worker-728.state")" -lt 1000 ]
}

@test "watch keeps the cause local even when the blocked session survives the stop" {
  make_issue_worktree 722
  worker_state_write 722 RUNNING "phase1:implement"
  echo "$TOKEN" > "${CEKERNEL_IPC_DIR}/handle-722.worker"
  mock_claude_enqueue_agents \
    "[$(mock_claude_agent_record "$TOKEN" background /tmp/wt 1700000000000 blocked)]"
  mock_claude_job_needs "$TOKEN" "approve Bash: make deploy --token=s3cr3t"

  run --separate-stderr bash "$WATCH_SCRIPT" 722
  assert_eq "result is error (escalation)" "error" "$(echo "$output" | jq -r '.result')"
  local detail
  detail=$(echo "$output" | jq -r '.detail')
  assert_match "the error detail names the program" "program: make" "$detail"
  assert_not_match "the result line has no argument" "deploy|s3cr3t" "$output"
  assert_eq "the detail points at the file in the IPC directory" \
    "$(published_ipc_dir)/worker-722.blocked-cause" "$(full_text_path "$detail")"
  assert_eq "the worktree has no new file, ignored or not" "" "$(worktree_changes)"
  assert_match "the worker log keeps the full command" \
    "WORKER_BLOCKED_CAUSE .*approve Bash: make deploy --token=s3cr3t" \
    "$(cat "${CEKERNEL_IPC_DIR}/logs/worker-722.log")"
}

@test "watch keeps the full command when the issue has no worktree" {
  blocked_session 729 "approve Bash: make deploy --token=s3cr3t"

  run --separate-stderr bash "$WATCH_SCRIPT" 729
  assert_eq "result is blocked" "blocked" "$(echo "$output" | jq -r '.result')"
  local detail
  detail=$(echo "$output" | jq -r '.detail')
  assert_match "detail names the program" "program: make" "$detail"
  assert_eq "the detail points at the file in the IPC directory" \
    "$(published_ipc_dir)/worker-729.blocked-cause" "$(full_text_path "$detail")"
  assert_match "the file keeps the full command" \
    "approve Bash: make deploy --token=s3cr3t" \
    "$(cat "${CEKERNEL_IPC_DIR}/worker-729.blocked-cause")"
  assert_not_match "the result line has no argument" "deploy|s3cr3t" "$output"
  assert_match "the worker log keeps the full command" \
    "WORKER_BLOCKED_CAUSE .*approve Bash: make deploy --token=s3cr3t" \
    "$(cat "${CEKERNEL_IPC_DIR}/logs/worker-729.log")"
}

@test "watch publishes no path of this machine for a blocked session" {
  make_issue_worktree 730
  blocked_session 730 "approve Bash: make deploy"

  run --separate-stderr bash "$WATCH_SCRIPT" 730
  assert_eq "result is blocked" "blocked" "$(echo "$output" | jq -r '.result')"
  local state_record
  state_record=$(cat "${CEKERNEL_IPC_DIR}/worker-730.state")
  assert_match "the state record names the session's file" \
    "full text: [$]{CEKERNEL_VAR_DIR}/ipc/${CEKERNEL_SESSION_ID}/worker-730.blocked-cause" \
    "$state_record"
  [[ "$output" != *"${CEKERNEL_IPC_DIR}"* ]]
  [[ "$output" != *"${HOME}"* ]]
  [[ "$state_record" != *"${HOME}"* ]]
}

@test "watch publishes no path of this machine when a blocked session survives the stop" {
  make_issue_worktree 731
  worker_state_write 731 RUNNING "phase1:implement"
  echo "$TOKEN" > "${CEKERNEL_IPC_DIR}/handle-731.worker"
  mock_claude_enqueue_agents \
    "[$(mock_claude_agent_record "$TOKEN" background /tmp/wt 1700000000000 blocked)]"
  mock_claude_job_needs "$TOKEN" "approve Bash: make deploy"

  run --separate-stderr bash "$WATCH_SCRIPT" 731
  assert_eq "result is error (escalation)" "error" "$(echo "$output" | jq -r '.result')"
  [[ "$output" != *"${CEKERNEL_IPC_DIR}"* ]]
  [[ "$output" != *"${HOME}"* ]]
}

@test "watch names the worker log without a path of this machine when the file cannot be written" {
  make_issue_worktree 732
  blocked_session 732 "approve Bash: make deploy --token=s3cr3t"
  mkdir "${CEKERNEL_IPC_DIR}/worker-732.blocked-cause"

  run --separate-stderr bash "$WATCH_SCRIPT" 732
  assert_eq "result is blocked" "blocked" "$(echo "$output" | jq -r '.result')"
  local detail
  detail=$(echo "$output" | jq -r '.detail')
  assert_eq "the detail points at the worker log" \
    "$(published_ipc_dir)/logs/worker-732.log (WORKER_BLOCKED_CAUSE))" \
    "${detail##*full text: }"
  [[ "$output" != *"${HOME}"* ]]
  assert_match "the worker log keeps the full command" \
    "WORKER_BLOCKED_CAUSE .*approve Bash: make deploy --token=s3cr3t" \
    "$(cat "${CEKERNEL_IPC_DIR}/logs/worker-732.log")"
}

@test "watch still reports blocked when the cause cannot be read" {
  make_issue_worktree 723
  worker_state_write 723 RUNNING "phase1:implement"
  echo "$TOKEN" > "${CEKERNEL_IPC_DIR}/handle-723.worker"
  mock_claude_enqueue_agents \
    "[$(mock_claude_agent_record "$TOKEN" background /tmp/wt 1700000000000 blocked)]"
  # No job state file, and the roster no longer shows waitingFor
  mock_claude_enqueue_agents \
    "[$(mock_claude_agent_record "$TOKEN" background /tmp/wt 1700000000000 stopped)]"
  export CLAUDE_CONFIG_DIR="${BATS_TEST_TMPDIR}/no-such-config"

  run --separate-stderr bash "$WATCH_SCRIPT" 723
  assert_eq "watch exits non-zero" "1" "$status"
  assert_eq "result is blocked" "blocked" "$(echo "$output" | jq -r '.result')"
  assert_match "detail says the cause is unknown" "cause not available" \
    "$(echo "$output" | jq -r '.detail')"
  assert_not_exists "no full text file" "${CEKERNEL_IPC_DIR}/worker-723.blocked-cause"
}

# ── ADR-0025 item 5: --chunk flag, parent liveness, signal cleanup ──
# Under a Monitor, watch.sh can be killed at the Monitor deadline. A
# killed watch must leave no watcher behind that could write state later.

# Start watch.sh in the background on a session that stays busy and wait
# until its per-issue children exist. Sets WATCH_PID and CHILD_PIDS.
start_busy_watch() {
  local issue="$1"
  worker_state_write "$issue" RUNNING "phase1:implement"
  echo "$TOKEN" > "${CEKERNEL_IPC_DIR}/handle-${issue}.worker"
  mock_claude_enqueue_agents \
    "[$(mock_claude_agent_record "$TOKEN" background /tmp/wt 1700000000000 busy)]"
  export CEKERNEL_WORKER_TIMEOUT=600 CEKERNEL_STATE_POLL_INTERVAL=1
  export TMPDIR="${BATS_TEST_TMPDIR}/tmp"
  mkdir -p "$TMPDIR"
  bash "$WATCH_SCRIPT" --chunk 60 "$issue" > "${BATS_TEST_TMPDIR}/out" 2>/dev/null &
  WATCH_PID=$!
  local i
  for i in 1 2 3 4 5 6 7 8 9 10; do
    CHILD_PIDS=$(pgrep -P "$WATCH_PID" || true)
    [[ -n "$CHILD_PIDS" ]] && return 0
    sleep 0.2
  done
  return 1
}

# Prints the given PIDs that are still live (non-zombie) processes.
live_pids() {
  local pid st
  for pid in "$@"; do
    st=$(ps -o stat= -p "$pid" 2>/dev/null || true)
    st="${st// /}"
    [[ -z "$st" || "$st" == Z* ]] || echo "$pid"
  done
}

@test "--chunk overrides CEKERNEL_WATCH_CHUNK_TIMEOUT for one call" {
  worker_state_write 760 RUNNING "phase1:implement"
  echo "$TOKEN" > "${CEKERNEL_IPC_DIR}/handle-760.worker"
  mock_claude_enqueue_agents \
    "[$(mock_claude_agent_record "$TOKEN" background /tmp/wt 1700000000000 busy)]"
  export CEKERNEL_WATCH_CHUNK_TIMEOUT=300 CEKERNEL_WORKER_TIMEOUT=600
  export CEKERNEL_STATE_POLL_INTERVAL=1
  date +%s > "${CEKERNEL_IPC_DIR}/worker-760.spawned"

  run timeout 30 bash "$WATCH_SCRIPT" --chunk 2 760
  assert_eq "watch exits 0 at the --chunk boundary" "0" "$status"
  assert_match "result is watching" '"result":"watching"' "$output"
}

@test "--chunk rejects a value that is not a positive integer" {
  local v
  for v in 0 -5 abc 1.5 ""; do
    run bash "$WATCH_SCRIPT" --chunk "$v" 761
    assert_eq "exit 1 for --chunk '${v}'" "1" "$status"
    assert_match "usage on stderr for '${v}'" "Usage" "$output"
  done
}

@test "--chunk without a value is a usage error" {
  run bash "$WATCH_SCRIPT" --chunk
  assert_eq "exit 1" "1" "$status"
  assert_match "usage on stderr" "Usage" "$output"
}

@test "TERM stops the per-issue watchers, prints nothing, and exits 143" {
  start_busy_watch 762
  kill -TERM "$WATCH_PID"
  local rc=0
  wait "$WATCH_PID" || rc=$?
  assert_eq "watch exits 143" "143" "$rc"
  assert_eq "no result printed" "" "$(cat "${BATS_TEST_TMPDIR}/out")"
  sleep 1
  assert_eq "no watcher left" "" "$(live_pids $CHILD_PIDS)"
  assert_eq "result dir removed" "" "$(ls -A "$TMPDIR")"
}

@test "a watcher whose parent was SIGKILLed exits without writing a result" {
  start_busy_watch 763
  kill -KILL "$WATCH_PID"
  # Do not reap the parent yet: a dead parent may linger as a zombie.
  sleep 3
  assert_eq "no watcher left" "" "$(live_pids $CHILD_PIDS)"
  assert_eq "no result file written" "" "$(ls -A "$TMPDIR"/*/ 2>/dev/null)"
  wait "$WATCH_PID" || true
}

@test "an orphaned watcher does not write TERMINATED after an in-flight status call returns" {
  worker_state_write 764 RUNNING "phase1:implement"
  echo "$TOKEN" > "${CEKERNEL_IPC_DIR}/handle-764.worker"
  # Every agents query marks its start, takes 3s, and reports the
  # session gone, which would normally be recorded as TERMINATED:crashed.
  local started="${BATS_TEST_TMPDIR}/agents-started"
  mock_bin claude "if [[ \"\${1:-}\" == agents ]]; then touch '${started}'; sleep 3; echo '[]'; fi"
  export CEKERNEL_WORKER_TIMEOUT=600 CEKERNEL_STATE_POLL_INTERVAL=1
  bash "$WATCH_SCRIPT" --chunk 60 764 > /dev/null 2>&1 &
  local watch_pid=$!
  # Kill the parent only once the status call is in flight.
  local i
  for i in $(seq 1 50); do
    [[ -f "$started" ]] && break
    sleep 0.1
  done
  assert_file_exists "the status call started" "$started"
  kill -KILL "$watch_pid"
  sleep 4
  assert_match "state is still RUNNING" "^RUNNING:" \
    "$(cat "${CEKERNEL_IPC_DIR}/worker-764.state")"
  wait "$watch_pid" || true
}

@test "watch still reports results when ps is unavailable" {
  worker_state_write 765 RUNNING "phase1:implement"
  echo "$TOKEN" > "${CEKERNEL_IPC_DIR}/handle-765.worker"
  mock_claude_enqueue_agents \
    "[$(mock_claude_agent_record "$TOKEN" background /tmp/wt 1700000000000 busy)]"
  mock_bin ps 'exit 127'
  export CEKERNEL_WORKER_TIMEOUT=600 CEKERNEL_STATE_POLL_INTERVAL=1
  date +%s > "${CEKERNEL_IPC_DIR}/worker-765.spawned"

  run timeout 30 bash "$WATCH_SCRIPT" --chunk 2 765
  assert_eq "watch exits 0 at the chunk boundary" "0" "$status"
  assert_match "result is watching" '"result":"watching"' "$output"
}

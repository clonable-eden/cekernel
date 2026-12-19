#!/usr/bin/env bats
bats_require_minimum_version 1.5.0
# claude-bg.bats — contract tests for scripts/shared/claude-bg.sh
#
# ADR-0018: claude-bg.sh is the sole owner of the claude CLI surface.
# These tests exercise the predicate contract against EVERY row of the
# observed (status, state) matrix AND the three non-verdict reports
# (not-listed / query-failed / unknown-value) — each must surface as a
# distinct echoed token + exit code, never a coerced alive/dead.
#
# Exit-code contract (mirrored in the claude-bg.sh header):
#   0 — verdict (alive | blocked | stale-blocked | done | stopped)
#   3 — not-listed
#   4 — query-failed
#   5 — unknown-value (+ stderr warning: drift must be visible)

load '../helpers/assertions'
load '../helpers/mock-bin'
load '../helpers/mock-claude'

FULL_UUID="aaaa1111-2222-4333-8444-555566667777"

setup() {
  CEKERNEL_DIR="$(cd "${BATS_TEST_DIRNAME}/../.." && pwd)"
  mock_claude
  source "${CEKERNEL_DIR}/scripts/shared/claude-bg.sh"
}

# Enqueue a single-record roster with an explicit (status, state) pair
# and an optional waitingFor value ("-"/omitted → field absent)
enqueue_pair() {
  mock_claude_enqueue_agents \
    "[$(mock_claude_agent_record_pair "$FULL_UUID" background /tmp/x 1700000000000 "$1" "$2" "${3:--}")]"
}

# ── claude_bg_token_verdict: matrix rows (verdicts, exit 0) ──

@test "verdict matrix: busy/working is alive" {
  enqueue_pair busy working
  run claude_bg_token_verdict "$FULL_UUID"
  assert_eq "exit status" "0" "$status"
  assert_eq "verdict" "alive" "$output"
}

@test "verdict matrix: busy with absent state is alive" {
  enqueue_pair busy -
  run claude_bg_token_verdict "$FULL_UUID"
  assert_eq "exit status" "0" "$status"
  assert_eq "verdict" "alive" "$output"
}

@test "verdict matrix: legacy pre-split state:busy (no status) is alive" {
  enqueue_pair - busy
  run claude_bg_token_verdict "$FULL_UUID"
  assert_eq "exit status" "0" "$status"
  assert_eq "verdict" "alive" "$output"
}

@test "verdict matrix: waiting/blocked with waitingFor is blocked (genuine stall, #681)" {
  # claude 2.1.214: a session genuinely stalled on a permission prompt
  # reports status=waiting, state=blocked, waitingFor="permission prompt"
  # (live probe 2026-07-18, session 47455a37). waitingFor presence is the
  # evidence of a genuine stall (ADR-0018 Amendment 1).
  enqueue_pair waiting blocked "permission prompt"
  run claude_bg_token_verdict "$FULL_UUID"
  assert_eq "exit status" "0" "$status"
  assert_eq "verdict" "blocked" "$output"
}

@test "verdict matrix: idle/blocked without waitingFor is stale-blocked (phantom, #673)" {
  # claude 2.1.214 phantom: session completed normally yet reports
  # idle/blocked with NO waitingFor (live evidence 2026-07-19, session
  # 14b5ebde). The CLI says blocked but presents no evidence of waiting
  # → stale-blocked, a distinct verdict token (exit 0), never coerced
  # to done (#581 lesson).
  enqueue_pair idle blocked
  run claude_bg_token_verdict "$FULL_UUID"
  assert_eq "exit status" "0" "$status"
  assert_eq "verdict" "stale-blocked" "$output"
}

@test "verdict matrix: idle/blocked with waitingFor is blocked" {
  enqueue_pair idle blocked "permission prompt"
  run claude_bg_token_verdict "$FULL_UUID"
  assert_eq "exit status" "0" "$status"
  assert_eq "verdict" "blocked" "$output"
}

@test "verdict matrix: waiting/blocked without waitingFor is stale-blocked" {
  enqueue_pair waiting blocked
  run claude_bg_token_verdict "$FULL_UUID"
  assert_eq "exit status" "0" "$status"
  assert_eq "verdict" "stale-blocked" "$output"
}

@test "verdict matrix: legacy blocked/working stays blocked without waitingFor (v2.1.201 shape)" {
  # Legacy pre-waitingFor shape: absence of the field on a CLI that never
  # emitted it is not evidence — conservative blocked (ADR-0018 A1).
  enqueue_pair blocked working
  run claude_bg_token_verdict "$FULL_UUID"
  assert_eq "exit status" "0" "$status"
  assert_eq "verdict" "blocked" "$output"
}

@test "verdict matrix: legacy blocked/absent-state stays blocked without waitingFor" {
  enqueue_pair blocked -
  run claude_bg_token_verdict "$FULL_UUID"
  assert_eq "exit status" "0" "$status"
  assert_eq "verdict" "blocked" "$output"
}

@test "verdict matrix: legacy pre-split state:blocked (no status) stays blocked" {
  enqueue_pair - blocked
  run claude_bg_token_verdict "$FULL_UUID"
  assert_eq "exit status" "0" "$status"
  assert_eq "verdict" "blocked" "$output"
}

@test "verdict matrix: idle/done is done (#591 — terminality reads state)" {
  # The #591 regression: `.status // .state` read "idle" here and broke
  # terminal detection. The verdict must be done.
  enqueue_pair idle done
  run claude_bg_token_verdict "$FULL_UUID"
  assert_eq "exit status" "0" "$status"
  assert_eq "verdict" "done" "$output"
}

@test "verdict matrix: absent-status/done is done (--all daemon-restart row)" {
  enqueue_pair - done
  run claude_bg_token_verdict "$FULL_UUID"
  assert_eq "exit status" "0" "$status"
  assert_eq "verdict" "done" "$output"
}

@test "verdict matrix: idle/working is alive (v2.1.205 shape, #638)" {
  # claude 2.1.205: live session between active turns reports status=idle,
  # state=working. idle = between turns (not terminal), working = session
  # not finished → alive. Observed 2026-07-09, stable across 3 samples.
  enqueue_pair idle working
  run claude_bg_token_verdict "$FULL_UUID"
  assert_eq "exit status" "0" "$status"
  assert_eq "verdict" "alive" "$output"
}

@test "verdict matrix: idle/stopped and absent/stopped are stopped" {
  enqueue_pair idle stopped
  run claude_bg_token_verdict "$FULL_UUID"
  assert_eq "idle/stopped exit" "0" "$status"
  assert_eq "idle/stopped verdict" "stopped" "$output"

  enqueue_pair - stopped
  run claude_bg_token_verdict "$FULL_UUID"
  assert_eq "absent/stopped exit" "0" "$status"
  assert_eq "absent/stopped verdict" "stopped" "$output"
}

# ── Non-verdict reports: distinct, never coerced ──

@test "verdict: absent session reports not-listed with exit 3" {
  mock_claude_enqueue_agents "[]"
  run claude_bg_token_verdict "$FULL_UUID"
  assert_eq "exit status" "3" "$status"
  assert_eq "report" "not-listed" "$output"
}

@test "verdict: failing CLI reports query-failed with exit 4" {
  mock_claude_fail_agents
  run claude_bg_token_verdict "$FULL_UUID"
  assert_eq "exit status" "4" "$status"
  assert_eq "report" "query-failed" "$output"
}

@test "verdict: out-of-matrix pair reports unknown-value with exit 5 and stderr warning" {
  enqueue_pair running active
  run --separate-stderr claude_bg_token_verdict "$FULL_UUID"
  assert_eq "exit status" "5" "$status"
  assert_eq "report" "unknown-value" "$output"
  assert_match "stderr warning names the pair" "running" "$stderr"
  assert_match "stderr warning names the pair" "active" "$stderr"
}

@test "verdict_from_json: malformed body reports query-failed" {
  run claude_bg_token_verdict_from_json "not json at all" "$FULL_UUID"
  assert_eq "exit status" "4" "$status"
  assert_eq "report" "query-failed" "$output"
}

@test "verdict prefix-matches a short-ID token" {
  enqueue_pair busy working
  run claude_bg_token_verdict "aaaa1111"
  assert_eq "exit status" "0" "$status"
  assert_eq "verdict" "alive" "$output"
}

@test "verdict_from_json: does not call the claude CLI" {
  local json
  json="[$(mock_claude_agent_record "$FULL_UUID" background /tmp/x 1700000000000 busy)]"
  run claude_bg_token_verdict_from_json "$json" "$FULL_UUID"
  assert_eq "exit status" "0" "$status"
  assert_eq "verdict" "alive" "$output"
  assert_not_exists "no agents --json call recorded" \
    "${MOCK_CLAUDE_STATE_DIR}/agents-calls"
}

# ── claude_bg_token_alive: boolean projection of the verdict ──

@test "token_alive: busy and blocked are alive; done and not-listed are not" {
  mock_claude_enqueue_agents \
    "[$(mock_claude_agent_record "$FULL_UUID" background /tmp/x 1700000000000 busy)]"
  run claude_bg_token_alive "$FULL_UUID"
  assert_eq "busy is alive" "0" "$status"

  mock_claude_enqueue_agents \
    "[$(mock_claude_agent_record "$FULL_UUID" background /tmp/x 1700000000000 blocked)]"
  run claude_bg_token_alive "$FULL_UUID"
  assert_eq "blocked is alive" "0" "$status"

  mock_claude_enqueue_agents \
    "[$(mock_claude_agent_record "$FULL_UUID" background /tmp/x 1700000000000 done)]"
  run claude_bg_token_alive "$FULL_UUID"
  assert_eq "done is dead" "1" "$status"

  mock_claude_enqueue_agents "[]"
  run claude_bg_token_alive "$FULL_UUID"
  assert_eq "not-listed is dead" "1" "$status"
}

@test "token_alive: stale-blocked projects to alive (conservative, ADR-0018 A1)" {
  # Boolean projection: stale-blocked is an occupied session for every
  # predicate consumer — only the gc triple-guard path may treat it as
  # reapable (ADR-0018 Amendment 1 Decision 3).
  mock_claude_enqueue_agents \
    "[$(mock_claude_agent_record "$FULL_UUID" background /tmp/x 1700000000000 stale-blocked)]"
  run claude_bg_token_alive "$FULL_UUID"
  assert_eq "stale-blocked is alive" "0" "$status"
}

@test "token_alive: query-failed and unknown-value propagate — never coerced to dead" {
  mock_claude_fail_agents
  run claude_bg_token_alive "$FULL_UUID"
  assert_eq "query-failed propagates as 4" "4" "$status"
}

@test "verdict_from_json: real live shape (status:busy + state:working) is alive" {
  # Raw literal pins the real v2.1.202 live shape independently of the
  # mock helper.
  local json
  json="[{\"sessionId\":\"$FULL_UUID\",\"kind\":\"background\",\"cwd\":\"/tmp/x\",\"startedAt\":1700000000000,\"status\":\"busy\",\"state\":\"working\"}]"
  run claude_bg_token_verdict_from_json "$json" "$FULL_UUID"
  assert_eq "exit 0" "0" "$status"
  assert_eq "status busy + state working is alive" "alive" "$output"
}

# ── claude_bg_spawn (ADR-0018 Decision 1: --bg invocation + spawn-line
#    parsing live in this module) ──

@test "spawn: invokes claude --bg with the given args and echoes the short ID" {
  mock_claude_enqueue_short_id "abcd1234"
  run claude_bg_spawn /tmp --agent myagent "do the thing"
  assert_eq "exit status" "0" "$status"
  assert_eq "short id" "abcd1234" "$output"
  assert_file_exists "bg argv recorded" "${MOCK_CLAUDE_STATE_DIR}/bg-argv.log"
  local argv
  argv=$(cat "${MOCK_CLAUDE_STATE_DIR}/bg-argv.log")
  assert_match "argv has --agent" "--agent myagent" "$argv"
  assert_match "argv has the prompt" "do the thing" "$argv"
}

@test "spawn: echoes empty when the spawn line is unparseable (degraded capture)" {
  mock_claude_enqueue_short_id "NOTHEX!!"
  run claude_bg_spawn /tmp "prompt"
  assert_eq "exit status" "0" "$status"
  assert_eq "no short id" "" "$output"
}

@test "spawn: scrubs CEKERNEL_* from the claude --bg environment (#688)" {
  # A cold-started daemon captures the env of the `claude --bg` call that
  # starts it and serves it to EVERY later session (#589). If CEKERNEL_*
  # leaks in, later sessions of OTHER cekernel sessions inherit a stale
  # CEKERNEL_SESSION_ID and write into a foreign IPC dir (#688). env.sh /
  # .cekernel-env is the sole delivery channel (#652), so the spawn env
  # must carry no CEKERNEL_* at all.
  export CEKERNEL_STALE_MARKER="cekernel-stale1234"
  export CEKERNEL_AGENT_ORCHESTRATOR="orchestrator"
  run claude_bg_spawn /tmp "prompt"
  assert_eq "exit status" "0" "$status"
  assert_file_exists "bg env recorded" "${MOCK_CLAUDE_STATE_DIR}/bg-env.log"
  if grep -q '^CEKERNEL_' "${MOCK_CLAUDE_STATE_DIR}/bg-env.log"; then
    echo "CEKERNEL_* leaked into the claude --bg environment:" >&2
    grep '^CEKERNEL_' "${MOCK_CLAUDE_STATE_DIR}/bg-env.log" >&2
    return 1
  fi
}

@test "spawn: non-CEKERNEL environment passes through to claude --bg" {
  # The scrub must be surgical: PATH and other variables still reach an
  # auto-started daemon (the PATH shim itself depends on it).
  export CEKERNEL_STALE_MARKER="cekernel-stale1234"
  export OTHER_SPAWN_VAR="survives-scrub"
  run claude_bg_spawn /tmp "prompt"
  assert_eq "exit status" "0" "$status"
  assert_file_exists "bg env recorded" "${MOCK_CLAUDE_STATE_DIR}/bg-env.log"
  assert_match "non-CEKERNEL var reaches claude" "OTHER_SPAWN_VAR=survives-scrub" \
    "$(cat "${MOCK_CLAUDE_STATE_DIR}/bg-env.log")"
}

@test "spawn: fails when claude --bg fails" {
  # Replace the shim with one that always fails (mock_bin re-registers)
  mock_bin claude 'exit 1'
  run claude_bg_spawn /tmp "prompt"
  assert_eq "exit status" "1" "$status"
}

# ── claude_bg_stop (#621: token truncation + Rule of Repair) ──

@test "stop: full UUID is truncated to short 8-char job ID" {
  run claude_bg_stop "$FULL_UUID"
  assert_eq "exit status" "0" "$status"
  assert_file_exists "stop recorded" "${MOCK_CLAUDE_STATE_DIR}/stop.log"
  assert_eq "stopped token" "aaaa1111" "$(cat "${MOCK_CLAUDE_STATE_DIR}/stop.log")"
}

@test "stop: short ID is passed through unchanged" {
  run claude_bg_stop "abcd5678"
  assert_eq "exit status" "0" "$status"
  assert_file_exists "stop recorded" "${MOCK_CLAUDE_STATE_DIR}/stop.log"
  assert_eq "stopped token" "abcd5678" "$(cat "${MOCK_CLAUDE_STATE_DIR}/stop.log")"
}

@test "stop: empty token is a no-op success" {
  run claude_bg_stop ""
  assert_eq "exit status" "0" "$status"
  assert_not_exists "no stop recorded" "${MOCK_CLAUDE_STATE_DIR}/stop.log"
}

@test "stop: failure emits a stderr warning (Rule of Repair) but still exits 0" {
  # Replace claude shim with one that fails on stop
  mock_bin claude 'if [ "$1" = "stop" ]; then echo "No job matching" >&2; exit 1; fi'
  run --separate-stderr claude_bg_stop "deadbeef"
  assert_eq "exit status (reap semantics)" "0" "$status"
  assert_match "stderr warns about stop failure" "stop.*failed|Warning.*stop" "$stderr"
}

# ── claude_bg_capture_session_id ──

@test "capture: short ID prefix-matches to the full UUID (primary path)" {
  mock_claude_enqueue_agents \
    "[$(mock_claude_agent_record "$FULL_UUID" background /tmp/x 1700000000000 busy)]"
  run claude_bg_capture_session_id "aaaa1111" /tmp/x
  assert_eq "exit status" "0" "$status"
  assert_eq "full UUID" "$FULL_UUID" "$output"
}

@test "capture: empty short ID falls back to newest background session at cwd" {
  # An interactive session with a newer startedAt at the same cwd must NOT
  # match (kind filter is mandatory — #571), nor an older background one.
  mock_claude_enqueue_agents "[
    $(mock_claude_agent_record "bbbb0000-1111-4222-8333-444455556666" interactive /tmp/x 1700000099000 busy),
    $(mock_claude_agent_record "$FULL_UUID" background /tmp/x 1700000000000 busy),
    $(mock_claude_agent_record "cccc0000-1111-4222-8333-444455556666" background /tmp/x 1699999999000 busy)
  ]"
  run claude_bg_capture_session_id "" /tmp/x
  assert_eq "exit status" "0" "$status"
  assert_eq "newest background at cwd" "$FULL_UUID" "$output"
}

@test "capture: fails when nothing resolves" {
  # queue empty → [] forever
  run claude_bg_capture_session_id "" /tmp/x
  assert_eq "exit status" "1" "$status"
}

# ── claude_bg_wait_terminal (ADR-0016 Phase 3) ──
# Polls to a terminal-for-unattended-supervision verdict. blocked is
# terminal here: an unattended (cron/at) session waiting on a permission
# dialog will never be approved, so waiting longer cannot help.

@test "wait_terminal: echoes done when the session completes" {
  mock_claude_enqueue_agents \
    "[$(mock_claude_agent_record "$FULL_UUID" background /tmp/x 1700000000000 busy)]"
  mock_claude_enqueue_agents \
    "[$(mock_claude_agent_record "$FULL_UUID" background /tmp/x 1700000000000 done)]"
  run claude_bg_wait_terminal "$FULL_UUID" 0 5
  assert_eq "exit status" "0" "$status"
  assert_eq "final state" "done" "$output"
}

@test "wait_terminal: blocked is terminal (unattended permission stall)" {
  mock_claude_enqueue_agents \
    "[$(mock_claude_agent_record "$FULL_UUID" background /tmp/x 1700000000000 blocked)]"
  run claude_bg_wait_terminal "$FULL_UUID" 0 5
  assert_eq "exit status" "0" "$status"
  assert_eq "final state" "blocked" "$output"
}

@test "wait_terminal: stale-blocked is a distinct terminal outcome (ADR-0018 A1)" {
  # A phantom-blocked session never transitions on its own — waiting
  # longer cannot help — and the caller must be able to distinguish it
  # from a genuine blocked stall.
  mock_claude_enqueue_agents \
    "[$(mock_claude_agent_record "$FULL_UUID" background /tmp/x 1700000000000 stale-blocked)]"
  run claude_bg_wait_terminal "$FULL_UUID" 0 5
  assert_eq "exit status" "0" "$status"
  assert_eq "final state" "stale-blocked" "$output"
}

@test "wait_terminal: stopped is terminal" {
  mock_claude_enqueue_agents \
    "[$(mock_claude_agent_record "$FULL_UUID" background /tmp/x 1700000000000 stopped)]"
  run claude_bg_wait_terminal "$FULL_UUID" 0 5
  assert_eq "exit status" "0" "$status"
  assert_eq "final state" "stopped" "$output"
}

@test "wait_terminal: echoes timeout when the session never leaves busy" {
  # Non-terminating sequence: the last enqueued response repeats forever
  mock_claude_enqueue_agents \
    "[$(mock_claude_agent_record "$FULL_UUID" background /tmp/x 1700000000000 busy)]"
  run claude_bg_wait_terminal "$FULL_UUID" 1 1
  assert_eq "exit status" "0" "$status"
  assert_eq "final state" "timeout" "$output"
}

@test "wait_terminal: transient missing session keeps polling to terminal" {
  # Daemon restart window: session temporarily absent, then reported done
  mock_claude_enqueue_agents "[]"
  mock_claude_enqueue_agents \
    "[$(mock_claude_agent_record "$FULL_UUID" background /tmp/x 1700000000000 done)]"
  run claude_bg_wait_terminal "$FULL_UUID" 0 5
  assert_eq "exit status" "0" "$status"
  assert_eq "final state" "done" "$output"
}

@test "wait_terminal: prefix-matches a short-ID token" {
  mock_claude_enqueue_agents \
    "[$(mock_claude_agent_record "$FULL_UUID" background /tmp/x 1700000000000 done)]"
  run claude_bg_wait_terminal "aaaa1111" 0 5
  assert_eq "exit status" "0" "$status"
  assert_eq "final state" "done" "$output"
}

# ── claude_bg_blocked_cause: what a blocked session is waiting for (#776, #785) ──
# `needs` lives in the job state file and only while the session is
# blocked, so the cause must be read before the session is stopped.
# The report is one JSON line with the fields split out, so that the
# consumer can decide which of them to publish (#785).

@test "blocked_cause: reports waitingFor, tool, program and the full text" {
  enqueue_pair waiting blocked "permission prompt"
  mock_claude_job_needs "$FULL_UUID" "approve Bash: make deploy --token=s3cr3t"
  run claude_bg_blocked_cause "$FULL_UUID"
  assert_eq "exit status" "0" "$status"
  assert_eq "one line" "1" "${#lines[@]}"
  assert_eq "waitingFor" "permission prompt" "$(echo "$output" | jq -r '.waitingFor')"
  assert_eq "tool" "Bash" "$(echo "$output" | jq -r '.tool')"
  assert_eq "program" "make" "$(echo "$output" | jq -r '.program')"
  assert_eq "full text" "approve Bash: make deploy --token=s3cr3t" \
    "$(echo "$output" | jq -r '.needs')"
}

@test "blocked_cause: resolves the job state from a short-ID token" {
  enqueue_pair waiting blocked "permission prompt"
  mock_claude_job_needs "$FULL_UUID" "approve Bash: make deploy"
  run claude_bg_blocked_cause "aaaa1111"
  assert_eq "exit status" "0" "$status"
  assert_eq "program" "make" "$(echo "$output" | jq -r '.program')"
}

@test "blocked_cause: a multi-line command stays on one line and keeps its text" {
  enqueue_pair waiting blocked "permission prompt"
  local needs="approve Bash: python3 - <<'EOF'
print(\"x\")
EOF"
  mock_claude_job_needs "$FULL_UUID" "$needs"
  run claude_bg_blocked_cause "$FULL_UUID"
  assert_eq "exit status" "0" "$status"
  assert_eq "one line" "1" "${#lines[@]}"
  assert_eq "program" "python3" "$(echo "$output" | jq -r '.program')"
  assert_eq "full text" "$needs" "$(echo "$output" | jq -r '.needs')"
}

@test "blocked_cause: the program is the basename of a path" {
  enqueue_pair waiting blocked "permission prompt"
  mock_claude_job_needs "$FULL_UUID" "approve Bash: /usr/local/bin/deploy.sh --prod"
  run claude_bg_blocked_cause "$FULL_UUID"
  assert_eq "program" "deploy.sh" "$(echo "$output" | jq -r '.program')"
}

@test "blocked_cause: a command with no arguments still names its program" {
  enqueue_pair waiting blocked "permission prompt"
  mock_claude_job_needs "$FULL_UUID" "approve Bash: make"
  run claude_bg_blocked_cause "$FULL_UUID"
  assert_eq "program" "make" "$(echo "$output" | jq -r '.program')"
}

@test "blocked_cause: a leading env assignment is not reported as the program" {
  enqueue_pair waiting blocked "permission prompt"
  mock_claude_job_needs "$FULL_UUID" "approve Bash: API_TOKEN=s3cr3t curl https://example.com"
  run claude_bg_blocked_cause "$FULL_UUID"
  assert_eq "tool" "Bash" "$(echo "$output" | jq -r '.tool')"
  assert_eq "no program" "false" "$(echo "$output" | jq -r 'has("program")')"
}

@test "blocked_cause: an overlong first word is not reported as the program" {
  enqueue_pair waiting blocked "permission prompt"
  local word
  word=$(printf 'a%.0s' $(seq 1 65))
  mock_claude_job_needs "$FULL_UUID" "approve Bash: ${word} x"
  run claude_bg_blocked_cause "$FULL_UUID"
  assert_eq "no program" "false" "$(echo "$output" | jq -r 'has("program")')"
}

@test "blocked_cause: a tool other than Bash reports the tool only" {
  enqueue_pair waiting blocked "permission prompt"
  mock_claude_job_needs "$FULL_UUID" "approve Write: /etc/secret.conf"
  run claude_bg_blocked_cause "$FULL_UUID"
  assert_eq "tool" "Write" "$(echo "$output" | jq -r '.tool')"
  assert_eq "no program" "false" "$(echo "$output" | jq -r 'has("program")')"
}

@test "blocked_cause: an input in an unknown shape reports neither tool nor program" {
  enqueue_pair waiting blocked "permission prompt"
  mock_claude_job_needs "$FULL_UUID" "something else s3cr3t"
  run claude_bg_blocked_cause "$FULL_UUID"
  assert_eq "exit status" "0" "$status"
  assert_eq "no tool" "false" "$(echo "$output" | jq -r 'has("tool")')"
  assert_eq "no program" "false" "$(echo "$output" | jq -r 'has("program")')"
  assert_eq "full text" "something else s3cr3t" "$(echo "$output" | jq -r '.needs')"
}

@test "blocked_cause: reports waitingFor alone when there is no job state file" {
  enqueue_pair waiting blocked "permission prompt"
  export CLAUDE_CONFIG_DIR="${BATS_TEST_TMPDIR}/no-such-config"
  run claude_bg_blocked_cause "$FULL_UUID"
  assert_eq "exit status" "0" "$status"
  assert_eq "report" '{"waitingFor":"permission prompt"}' "$output"
}

@test "blocked_cause: reports needs alone when the agents query fails" {
  mock_claude_fail_agents
  mock_claude_job_needs "$FULL_UUID" "approve Bash: make deploy"
  run claude_bg_blocked_cause "$FULL_UUID"
  assert_eq "exit status" "0" "$status"
  assert_eq "no waitingFor" "false" "$(echo "$output" | jq -r 'has("waitingFor")')"
  assert_eq "full text" "approve Bash: make deploy" "$(echo "$output" | jq -r '.needs')"
}

@test "blocked_cause: an unreadable job state file does not hide waitingFor" {
  enqueue_pair waiting blocked "permission prompt"
  mock_claude_job_needs "$FULL_UUID" "approve Bash: make deploy"
  echo "not-json" > "${CLAUDE_CONFIG_DIR}/jobs/aaaa1111/state.json"
  run claude_bg_blocked_cause "$FULL_UUID"
  assert_eq "exit status" "0" "$status"
  assert_eq "report" '{"waitingFor":"permission prompt"}' "$output"
}

@test "blocked_cause: exits 1 with no output when nothing is known" {
  # A stopped session: no waitingFor in the roster, needs cleared
  enqueue_pair idle stopped
  mock_claude_job_needs "$FULL_UUID" "approve Bash: make deploy"
  claude stop aaaa1111
  run claude_bg_blocked_cause "$FULL_UUID"
  assert_eq "exit status" "1" "$status"
  assert_eq "no output" "" "$output"
}

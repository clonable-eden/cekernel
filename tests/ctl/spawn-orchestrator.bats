#!/usr/bin/env bats
# spawn-orchestrator.bats — v2 contract tests for scripts/ctl/spawn-orchestrator.sh
#
# ADR-0016 Phase 2: Orchestrator spawn delegates to `claude --bg --agent`.
# The daemon-assigned session ID is captured (never injected) and persisted
# deterministically to orchestrator.claude-session-id at spawn time —
# replacing both orchestrator.pid liveness management and the startup
# discovery heuristic that caused the concurrent-session mis-attribution
# bug (#571). Asserts recorded argv and executed effects via the canonical
# mock-claude shim (ADR-0017) — never generated script text.

load '../helpers/assertions'
load '../helpers/session'
load '../helpers/mock-bin'
load '../helpers/mock-claude'

FULL_UUID="aaaa1111-2222-4333-8444-555566667777"

setup() {
  CEKERNEL_DIR="$(cd "${BATS_TEST_DIRNAME}/../.." && pwd)"
  SPAWN="${CEKERNEL_DIR}/scripts/ctl/spawn-orchestrator.sh"

  set_test_session_id
  source "${CEKERNEL_DIR}/scripts/shared/session-id.sh"
  rm -rf "$CEKERNEL_IPC_DIR"
  mkdir -p "$CEKERNEL_IPC_DIR"

  # --bare requires an explicit auth path (ADR-0016 Amendment 1)
  export ANTHROPIC_API_KEY="test-key-bare"
  unset CEKERNEL_CLAUDE_SETTINGS CEKERNEL_FALLBACK_MODEL CEKERNEL_AGENT_ORCHESTRATOR

  mock_claude

  # spawn-orchestrator resolves the repo root via git — use a real temp repo
  REPO="${BATS_TEST_TMPDIR}/repo"
  mkdir -p "$REPO"
  git -C "$REPO" init -q
  # agents --json reports realpath'd cwd (verified v2.1.201)
  REPO_REAL="$(cd "$REPO" && pwd -P)"
}

teardown() {
  rm -rf "$CEKERNEL_IPC_DIR"
}

# Run spawn-orchestrator.sh from inside the temp repo.
run_spawn() {
  run bash -c "cd '$REPO' && bash '$SPAWN' \"\$@\"" bash "$@"
}

# Enqueue the happy-path capture fixtures: short ID + matching agents record.
enqueue_capture() {
  mock_claude_enqueue_short_id "aaaa1111"
  mock_claude_enqueue_agents \
    "[$(mock_claude_agent_record "$FULL_UUID" background "$REPO_REAL" 1700000000000 busy)]"
}

# ── argv contract ──

@test "spawn launches claude --bg with agent, bare flags, and prompt" {
  enqueue_capture
  run_spawn "test prompt"
  assert_eq "exit status" "0" "$status"

  assert_file_exists "bg argv recorded" "${MOCK_CLAUDE_STATE_DIR}/bg-argv.log"
  local argv
  argv=$(cat "${MOCK_CLAUDE_STATE_DIR}/bg-argv.log")
  assert_match "argv has --bg" "--bg" "$argv"
  assert_match "argv has --agent orchestrator" "--agent orchestrator" "$argv"
  assert_match "argv has --bare" "--bare" "$argv"
  assert_match "argv has the prompt" "test prompt" "$argv"
}

@test "spawn does NOT use the removed -p print mode" {
  enqueue_capture
  run_spawn "test prompt"

  local argv
  argv=$(cat "${MOCK_CLAUDE_STATE_DIR}/bg-argv.log")
  if [[ "$argv" =~ (^|[[:space:]])-p([[:space:]]|$) ]]; then
    echo "FAIL: -p must not appear in claude argv: ${argv}" >&2
    return 1
  fi
}

@test "spawn passes CEKERNEL_AGENT_ORCHESTRATOR as the agent name" {
  enqueue_capture
  export CEKERNEL_AGENT_ORCHESTRATOR="cekernel:orchestrator"
  run_spawn "test prompt"

  local argv
  argv=$(cat "${MOCK_CLAUDE_STATE_DIR}/bg-argv.log")
  assert_match "argv has --agent cekernel:orchestrator" \
    "--agent cekernel:orchestrator" "$argv"
}

@test "spawn requires a prompt argument" {
  run_spawn
  assert_eq "missing prompt: non-zero exit" "1" "$status"
}

# ── session-ID capture (ADR-0016 normative order) ──

@test "spawn persists the captured full UUID to orchestrator.claude-session-id" {
  enqueue_capture
  run_spawn "test prompt"
  assert_eq "exit status" "0" "$status"

  assert_file_exists "claude-session-id written at spawn time" \
    "${CEKERNEL_IPC_DIR}/orchestrator.claude-session-id"
  assert_eq "persisted UUID" "$FULL_UUID" \
    "$(cat "${CEKERNEL_IPC_DIR}/orchestrator.claude-session-id")"
}

@test "spawn outputs the captured session token on stdout" {
  enqueue_capture
  run_spawn "test prompt"
  assert_eq "exit status" "0" "$status"
  assert_match "stdout carries the session token" "$FULL_UUID" "$output"
}

@test "spawn falls back to kind+cwd+startedAt when stdout parse fails" {
  # Non-hex short ID → stdout parse rejects it → fallback path.
  mock_claude_enqueue_short_id "zzzzzzzz"
  # An interactive session at the repo root with a NEWER startedAt must NOT
  # match — the kind filter is exactly the #571 structural fix: the
  # Orchestrator shares the repo-root cwd with interactive sessions.
  mock_claude_enqueue_agents "[
    $(mock_claude_agent_record "bbbb0000-1111-4222-8333-444455556666" interactive "$REPO_REAL" 1700000099000 busy),
    $(mock_claude_agent_record "$FULL_UUID" background "$REPO_REAL" 1700000000000 busy)
  ]"

  run_spawn "test prompt"
  assert_eq "exit status" "0" "$status"
  assert_eq "captured the background session, not the interactive one" \
    "$FULL_UUID" "$(cat "${CEKERNEL_IPC_DIR}/orchestrator.claude-session-id")"
}

@test "spawn degrades to the short ID when agents --json has no match" {
  # Default queue: short ID "deadbeef", agents --json replies []
  run_spawn "test prompt"
  assert_eq "exit status" "0" "$status"
  assert_eq "degrades to the short ID" "deadbeef" \
    "$(cat "${CEKERNEL_IPC_DIR}/orchestrator.claude-session-id")"
}

@test "spawn fails when neither short ID nor cwd fallback resolves" {
  mock_claude_enqueue_short_id "zzzzzzzz"
  # queue empty → agents --json replies [] forever

  run_spawn "test prompt"
  assert_eq "spawn fails" "1" "$status"
  assert_not_exists "no claude-session-id on capture failure" \
    "${CEKERNEL_IPC_DIR}/orchestrator.claude-session-id"
}

# ── PID management removal (session-ID based management) ──

@test "spawn does NOT write orchestrator.pid" {
  enqueue_capture
  run_spawn "test prompt"
  assert_eq "exit status" "0" "$status"
  assert_not_exists "no PID file under session-ID management" \
    "${CEKERNEL_IPC_DIR}/orchestrator.pid"
}

@test "spawn records the spawn epoch to orchestrator.spawned" {
  enqueue_capture
  run_spawn "test prompt"

  assert_file_exists "spawn marker written" \
    "${CEKERNEL_IPC_DIR}/orchestrator.spawned"
  assert_match "spawn marker is an epoch" '^[0-9]+$' \
    "$(cat "${CEKERNEL_IPC_DIR}/orchestrator.spawned")"
}

@test "spawn records the session's repo root to orchestrator.repo-root (#737)" {
  enqueue_capture
  run_spawn "test prompt"
  assert_eq "exit status" "0" "$status"

  assert_file_exists "repo root recorded" \
    "${CEKERNEL_IPC_DIR}/orchestrator.repo-root"
  assert_eq "repo root is the absolute toplevel of the spawning repo" \
    "$(git -C "$REPO" rev-parse --show-toplevel)" \
    "$(cat "${CEKERNEL_IPC_DIR}/orchestrator.repo-root")"
}

@test "spawn records the repo root even when session-ID capture fails (#737)" {
  # Unmatched short ID, empty roster → capture fails (exit 1), but a
  # session dir may still be left behind for gc to judge.
  mock_claude_enqueue_short_id "zzzzzzzz"
  run_spawn "test prompt"
  assert_eq "exit status" "1" "$status"
  assert_eq "repo root recorded before the spawn" \
    "$(git -C "$REPO" rev-parse --show-toplevel)" \
    "$(cat "${CEKERNEL_IPC_DIR}/orchestrator.repo-root" 2>/dev/null)"
}

# ── failure cleanup (#744) ──

@test "spawn removes its own metadata when claude --bg fails (no session created, #744)" {
  echo "my-repo" > "${CEKERNEL_IPC_DIR}/repo"   # written by the skill (Step D)
  mock_claude_fail_bg
  run_spawn "test prompt"
  assert_eq "spawn fails" "1" "$status"
  assert_not_exists "env.sh removed" "${CEKERNEL_IPC_DIR}/env.sh"
  assert_not_exists "settings removed" "${CEKERNEL_IPC_DIR}/orchestrator.settings.json"
  assert_not_exists "repo-root removed" "${CEKERNEL_IPC_DIR}/orchestrator.repo-root"
  assert_eq "skill's repo file untouched" "my-repo" "$(cat "${CEKERNEL_IPC_DIR}/repo")"
  # orchestrator-launch.md routes on these words (#750)
  assert_match "says no session was created" "no session created" "$output"
  assert_match "surfaces claude's own reason" "Workspace not trusted" "$output"
}

@test "spawn keeps its metadata and names the session dir when the session may be running (#744)" {
  # --bg succeeded, but neither the short ID nor the cwd fallback resolves:
  # an Orchestrator may be running and sources env.sh on every Bash call.
  mock_claude_enqueue_short_id "zzzzzzzz"
  run_spawn "test prompt"
  assert_eq "spawn fails" "1" "$status"
  assert_file_exists "env.sh kept" "${CEKERNEL_IPC_DIR}/env.sh"
  assert_file_exists "settings kept" "${CEKERNEL_IPC_DIR}/orchestrator.settings.json"
  assert_file_exists "repo-root kept" "${CEKERNEL_IPC_DIR}/orchestrator.repo-root"
  assert_match "stderr names the session dir" "$CEKERNEL_IPC_DIR" "$output"
  # orchestrator-launch.md routes on these words: report, never relaunch
  assert_match "says the Orchestrator may still be running" "may still be running" "$output"
}

@test "spawn refuses a session dir that already holds orchestrator metadata, touching nothing (#749)" {
  # A re-run of Step E alone against a dir whose earlier launch may still
  # be running: its env.sh must survive even if this run fails before --bg.
  echo "export CEKERNEL_SESSION_ID=earlier" > "${CEKERNEL_IPC_DIR}/env.sh"
  export CEKERNEL_CLAUDE_SETTINGS="${BATS_TEST_TMPDIR}/nope.json"   # would fail before --bg
  run_spawn "test prompt"
  assert_eq "spawn fails" "1" "$status"
  assert_eq "earlier env.sh untouched" "export CEKERNEL_SESSION_ID=earlier" \
    "$(cat "${CEKERNEL_IPC_DIR}/env.sh")"
  assert_not_exists "no claude --bg call" "${MOCK_CLAUDE_STATE_DIR}/bg-argv.log"
  assert_match "stderr names the session dir" "$CEKERNEL_IPC_DIR" "$output"
  assert_match "says the earlier Orchestrator may still be running" "may still be running" "$output"
}

@test "spawn says the Orchestrator may still be running on any failure after --bg succeeded (#750)" {
  # A write after the spawn fails (orchestrator.spawned is a directory):
  # the session exists, so the caller must report rather than relaunch.
  mkdir -p "${CEKERNEL_IPC_DIR}/orchestrator.spawned"
  enqueue_capture
  run_spawn "test prompt"
  assert_eq "spawn fails" "1" "$status"
  assert_match "says the Orchestrator may still be running" "may still be running" "$output"
  assert_match "names the session dir" "$CEKERNEL_IPC_DIR" "$output"
  assert_file_exists "env.sh kept for the running session" "${CEKERNEL_IPC_DIR}/env.sh"
}

@test "spawn refuses a session dir whose earlier launch recorded a session token (#749)" {
  echo "$FULL_UUID" > "${CEKERNEL_IPC_DIR}/orchestrator.claude-session-id"
  enqueue_capture
  run_spawn "test prompt"
  assert_eq "spawn fails" "1" "$status"
  assert_not_exists "no claude --bg call" "${MOCK_CLAUDE_STATE_DIR}/bg-argv.log"
  assert_not_exists "no env.sh written over the earlier launch" "${CEKERNEL_IPC_DIR}/env.sh"
  assert_eq "earlier token untouched" "$FULL_UUID" \
    "$(cat "${CEKERNEL_IPC_DIR}/orchestrator.claude-session-id")"
}

# ── stderr temp file (#750, #753) ──

# assert_no_spawn_err_left <dir> — no cekernel-spawn-err.* remains in <dir>
assert_no_spawn_err_left() {
  local left
  left=$(find "$1" -name 'cekernel-spawn-err.*' 2>/dev/null)
  assert_eq "no stderr temp file left" "" "$left"
}

# assert_spawn_err_seen_by_claude — the stderr temp file existed in $TMPDIR
# while claude --bg ran, so the cleanup assertion above is not vacuous (#758)
assert_spawn_err_seen_by_claude() {
  assert_match "stderr temp file was in TMPDIR during --bg" \
    "cekernel-spawn-err\\." "$(cat "${MOCK_CLAUDE_STATE_DIR}/bg-tmpdir.log" 2>/dev/null)"
}

@test "spawn leaves no stderr temp file on success (#753)" {
  export TMPDIR="${BATS_TEST_TMPDIR}/tmp"; mkdir -p "$TMPDIR"
  enqueue_capture
  run_spawn "test prompt"
  assert_eq "spawn succeeds" "0" "$status"
  assert_spawn_err_seen_by_claude
  assert_no_spawn_err_left "$TMPDIR"
}

@test "spawn leaves no stderr temp file when claude --bg fails (#753)" {
  export TMPDIR="${BATS_TEST_TMPDIR}/tmp"; mkdir -p "$TMPDIR"
  mock_claude_fail_bg
  run_spawn "test prompt"
  assert_eq "spawn fails" "1" "$status"
  assert_no_spawn_err_left "$TMPDIR"
}

@test "spawn leaves no stderr temp file on a failure after --bg succeeded (#753)" {
  export TMPDIR="${BATS_TEST_TMPDIR}/tmp"; mkdir -p "$TMPDIR"
  mkdir -p "${CEKERNEL_IPC_DIR}/orchestrator.spawned"
  enqueue_capture
  run_spawn "test prompt"
  assert_eq "spawn fails" "1" "$status"
  assert_no_spawn_err_left "$TMPDIR"
}

# ── env.sh generation (#652) ──

@test "spawn generates env.sh in CEKERNEL_IPC_DIR with CEKERNEL_* vars" {
  enqueue_capture
  export CEKERNEL_AGENT_WORKER="cekernel:worker"
  export CEKERNEL_AGENT_REVIEWER="cekernel:reviewer"
  run_spawn "test prompt"
  assert_eq "exit status" "0" "$status"

  assert_file_exists "env.sh generated" "${CEKERNEL_IPC_DIR}/env.sh"
  local content
  content=$(cat "${CEKERNEL_IPC_DIR}/env.sh")
  assert_match "env.sh has CEKERNEL_SESSION_ID" "CEKERNEL_SESSION_ID=" "$content"
  assert_match "env.sh has CEKERNEL_IPC_DIR" "CEKERNEL_IPC_DIR=" "$content"
  assert_match "env.sh has CEKERNEL_ENV" "CEKERNEL_ENV=" "$content"
  assert_match "env.sh has CEKERNEL_AGENT_WORKER" "CEKERNEL_AGENT_WORKER=" "$content"
  assert_match "env.sh has CEKERNEL_AGENT_REVIEWER" "CEKERNEL_AGENT_REVIEWER=" "$content"
}

@test "env.sh includes PATH with orchestrator, process, and shared scripts" {
  enqueue_capture
  run_spawn "test prompt"
  assert_eq "exit status" "0" "$status"

  local content
  content=$(cat "${CEKERNEL_IPC_DIR}/env.sh")
  assert_match "env.sh has PATH export" "export PATH=" "$content"
  assert_match "env.sh PATH includes orchestrator scripts" "scripts/orchestrator" "$content"
  assert_match "env.sh PATH includes process scripts" "scripts/process" "$content"
  assert_match "env.sh PATH includes shared scripts" "scripts/shared" "$content"
}

@test "env.sh is sourceable and sets variables" {
  enqueue_capture
  run_spawn "test prompt"
  assert_eq "exit status" "0" "$status"

  # Source env.sh in a clean environment and verify
  local sid
  sid=$(bash -c "unset CEKERNEL_SESSION_ID; source '${CEKERNEL_IPC_DIR}/env.sh' && echo \$CEKERNEL_SESSION_ID")
  assert_eq "sourcing env.sh sets CEKERNEL_SESSION_ID" "$CEKERNEL_SESSION_ID" "$sid"
}

# ── conditional --bare (ADR-0016 Amendment 1) ──

@test "spawn succeeds without --bare-compatible auth, dropping --bare (OAuth)" {
  enqueue_capture
  unset ANTHROPIC_API_KEY
  run_spawn "test prompt"

  assert_eq "spawn succeeds via OAuth" "0" "$status"
  assert_match "stderr notice: bare mode disabled" "bare mode disabled" "$output"

  local argv
  argv=$(cat "${MOCK_CLAUDE_STATE_DIR}/bg-argv.log")
  assert_match "argv has --bg" "--bg" "$argv"
  if [[ "$argv" == *"--bare"* ]]; then
    echo "FAIL: --bare must not appear without API-key auth: ${argv}" >&2
    return 1
  fi
  assert_match "argv keeps --plugin-dir context" "--plugin-dir" "$argv"
}

# ── background-task env delivery (#702) ──
# A session inherits the daemon's env, not the caller's: an env export
# never reaches it when the daemon is already running (verified v2.1.346).
# The env therefore travels in the session's settings (`env` key). A
# second --settings replaces the first entirely (verified with claude -p,
# v2.1.346), so exactly one merged settings file must be passed.

# settings_paths_from_argv — the value(s) of every --settings flag.
settings_paths_from_argv() {
  local argv
  argv=$(cat "${MOCK_CLAUDE_STATE_DIR}/bg-argv.log")
  printf '%s\n' "$argv" | tr ' ' '\n' | awk 'prev == "--settings" {print} {prev = $0}'
}

@test "spawn passes one --settings that disables background tasks" {
  enqueue_capture
  run_spawn "test prompt"
  assert_eq "exit status" "0" "$status"

  local paths
  paths=$(settings_paths_from_argv)
  assert_eq "exactly one --settings" "1" "$(printf '%s\n' "$paths" | grep -c .)"
  assert_file_exists "settings file exists" "$paths"
  assert_eq "background tasks disabled" "1" \
    "$(jq -r '.env.CLAUDE_CODE_DISABLE_BACKGROUND_TASKS' "$paths")"
}

@test "spawn merges CEKERNEL_CLAUDE_SETTINGS into the single --settings" {
  enqueue_capture
  local user_settings="${BATS_TEST_TMPDIR}/user-settings.json"
  printf '%s\n' '{"apiKeyHelper":"/bin/echo key","env":{"FOO":"bar"}}' > "$user_settings"
  export CEKERNEL_CLAUDE_SETTINGS="$user_settings"
  run_spawn "test prompt"
  assert_eq "exit status" "0" "$status"

  local paths
  paths=$(settings_paths_from_argv)
  assert_eq "exactly one --settings" "1" "$(printf '%s\n' "$paths" | grep -c .)"
  assert_eq "apiKeyHelper kept" "/bin/echo key" "$(jq -r '.apiKeyHelper' "$paths")"
  assert_eq "user env kept" "bar" "$(jq -r '.env.FOO' "$paths")"
  assert_eq "background tasks disabled" "1" \
    "$(jq -r '.env.CLAUDE_CODE_DISABLE_BACKGROUND_TASKS' "$paths")"
  assert_eq "user file untouched" '{"apiKeyHelper":"/bin/echo key","env":{"FOO":"bar"}}' \
    "$(cat "$user_settings")"
}

@test "spawn fails without spawning when CEKERNEL_CLAUDE_SETTINGS is missing or invalid" {
  export CEKERNEL_CLAUDE_SETTINGS="${BATS_TEST_TMPDIR}/nope.json"
  run_spawn "test prompt"
  assert_eq "missing file fails" "1" "$status"
  assert_not_exists "no claude --bg call" "${MOCK_CLAUDE_STATE_DIR}/bg-argv.log"

  printf '%s\n' '{not json' > "${BATS_TEST_TMPDIR}/bad.json"
  export CEKERNEL_CLAUDE_SETTINGS="${BATS_TEST_TMPDIR}/bad.json"
  run_spawn "test prompt"
  assert_eq "invalid JSON fails" "1" "$status"
  assert_not_exists "no claude --bg call" "${MOCK_CLAUDE_STATE_DIR}/bg-argv.log"
}

@test "spawn writes the merged settings file readable only by the owner" {
  enqueue_capture
  local user_settings="${BATS_TEST_TMPDIR}/user-settings.json"
  printf '%s\n' '{"env":{"API_KEY":"secret"}}' > "$user_settings"
  export CEKERNEL_CLAUDE_SETTINGS="$user_settings"
  umask 022
  run_spawn "test prompt"
  assert_eq "exit status" "0" "$status"

  local path mode
  path=$(settings_paths_from_argv)
  mode=$(stat -c '%a' "$path" 2>/dev/null || stat -f '%Lp' "$path")
  assert_eq "owner-only mode" "600" "$mode"
}

#!/usr/bin/env bats
# transcript-locator.bats — bats-core tests for scripts/shared/transcript-locator.sh
#
# Covers the captured-UUID direct lookup (ADR-0016 Phase 1, #528):
# headless spawns persist the session UUID to
# ${var-dir}/ipc/<session>/{type}-{issue}.claude-session-id, so
# transcript_locate_worker can resolve the exact transcript file instead
# of globbing. The glob remains the fallback (degraded short-ID capture,
# pre-v2 sessions).
#
# Also covers orchestrator transcript discovery (subagent path,
# .spawned reverse lookup, locate_all).

load '../helpers/assertions'

UUID="aaaa1111-2222-4333-8444-555566667777"
OTHER_UUID="bbbb0000-1111-4222-8333-444455556666"

setup() {
  CEKERNEL_DIR="$(cd "${BATS_TEST_DIRNAME}/../.." && pwd)"
  source "${CEKERNEL_DIR}/scripts/shared/transcript-locator.sh"

  CLAUDE_HOME="${BATS_TEST_TMPDIR}/claude-home"
  VAR_DIR="${BATS_TEST_TMPDIR}/var"
  PROJECT_DIR="${CLAUDE_HOME}/projects/-Users-t-repo--worktrees-issue-42-feat-x"
  IPC_DIR="${VAR_DIR}/ipc/test-session-00000001"
  mkdir -p "$PROJECT_DIR" "$IPC_DIR"

  # Two transcripts in the worker project dir: only $UUID belongs to the
  # captured session (the other could be a stale/parallel session)
  echo '{"type":"test"}' > "${PROJECT_DIR}/${UUID}.jsonl"
  echo '{"type":"test"}' > "${PROJECT_DIR}/${OTHER_UUID}.jsonl"
}

@test "locate_worker prefers the captured UUID over the glob" {
  echo "$UUID" > "${IPC_DIR}/worker-42.claude-session-id"

  run transcript_locate_worker 42 "$CLAUDE_HOME" "$VAR_DIR"
  assert_eq "exit status" "0" "$status"
  assert_match "captured transcript found" "${UUID}\.jsonl" "$output"
  if [[ "$output" == *"${OTHER_UUID}"* ]]; then
    echo "FAIL: glob result must not appear when the UUID resolves: ${output}" >&2
    return 1
  fi
}

@test "locate_worker falls back to the glob when no UUID is recorded" {
  run transcript_locate_worker 42 "$CLAUDE_HOME" "$VAR_DIR"
  assert_eq "exit status" "0" "$status"
  assert_match "glob finds the first transcript" "${UUID}\.jsonl" "$output"
  assert_match "glob finds the second transcript" "${OTHER_UUID}\.jsonl" "$output"
}

@test "locate_worker falls back to the glob for a short-ID token (degraded capture)" {
  echo "deadbeef" > "${IPC_DIR}/worker-42.claude-session-id"

  run transcript_locate_worker 42 "$CLAUDE_HOME" "$VAR_DIR"
  assert_eq "exit status" "0" "$status"
  assert_match "glob finds the transcripts" "${UUID}\.jsonl" "$output"
}

@test "locate_worker still fails when nothing matches" {
  run transcript_locate_worker 99 "$CLAUDE_HOME" "$VAR_DIR"
  assert_eq "exit status" "1" "$status"
}

# ── Orchestrator transcript discovery ──

@test "locate_orchestrator finds subagent transcripts by session ID" {
  local sess_dir="${CLAUDE_HOME}/projects/-Users-t-repo/session-orch1/subagents"
  mkdir -p "$sess_dir"
  touch "${sess_dir}/agent-001.jsonl"
  touch "${sess_dir}/agent-002.jsonl"

  run transcript_locate_orchestrator "session-orch1" "$CLAUDE_HOME" "-Users-t-repo"
  assert_eq "exit 0" "0" "$status"
  local count
  count=$(echo "$output" | wc -l | tr -d ' ')
  assert_eq "finds 2 subagent transcripts" "2" "$count"
}

@test "locate_orchestrator returns exit 1 when session not found" {
  run transcript_locate_orchestrator "nonexistent-session" "$CLAUDE_HOME" "-Users-t-repo"
  assert_eq "exit 1" "1" "$status"
}

@test "locate_orchestrator_by_issue finds transcripts via .spawned reverse lookup" {
  local mock_session="mock-orch-sess"
  local mock_ipc="${VAR_DIR}/ipc/${mock_session}"
  mkdir -p "$mock_ipc"
  touch "${mock_ipc}/worker-42.spawned"

  local sess_dir="${CLAUDE_HOME}/projects/-Users-t-repo/${mock_session}/subagents"
  mkdir -p "$sess_dir"
  touch "${sess_dir}/agent-010.jsonl"

  run transcript_locate_orchestrator_by_issue 42 "$VAR_DIR" "$CLAUDE_HOME" "-Users-t-repo"
  assert_eq "exit 0" "0" "$status"
  assert_match "finds orchestrator transcript" "agent-010\.jsonl" "$output"
}

# ── Orchestrator prompt scan (#778) ──
# `orchctl gc` reclaims the IPC directory, and the .spawned records with
# it. The Orchestrator transcript is then found by its agentSetting and
# the issue list in its launch prompt.

MAIN_PROJECT="-Users-t-repo"

# make_orchestrator <project-slug> <uuid> <agent-setting> <issue-list>
make_orchestrator() {
  local dir="${CLAUDE_HOME}/projects/$1"
  mkdir -p "$dir"
  {
    printf '{"type":"agent-setting","agentSetting":"%s","sessionId":"%s"}\n' "$3" "$2"
    printf '{"type":"mode","mode":"normal","sessionId":"%s"}\n' "$2"
    printf '{"type":"user","message":{"role":"user","content":"Process the following issues: %s\\nExecution order: in parallel\\n\\nEnvironment bootstrap (run at the start of every Bash call):\\n  source \\"/var/ipc/env.sh\\" && verify-env.sh"}}\n' "$4"
  } > "${dir}/$2.jsonl"
}

@test "locate_orchestrator_by_issue finds the transcript by its prompt after gc removed the .spawned records" {
  make_orchestrator "$MAIN_PROJECT" "$ORCH_UUID" orchestrator "#42 fix: widget"

  run transcript_locate_orchestrator_by_issue 42 "$VAR_DIR" "$CLAUDE_HOME" "$MAIN_PROJECT"
  assert_eq "exit 0" "0" "$status"
  assert_eq "found by prompt" "${CLAUDE_HOME}/projects/${MAIN_PROJECT}/${ORCH_UUID}.jsonl" "$output"
}

@test "locate_orchestrator_by_issue finds the transcript by its prompt when the IPC base dir is gone" {
  rm -rf "$VAR_DIR"
  make_orchestrator "$MAIN_PROJECT" "$ORCH_UUID" orchestrator "#42 fix: widget"

  run transcript_locate_orchestrator_by_issue 42 "$VAR_DIR" "$CLAUDE_HOME" "$MAIN_PROJECT"
  assert_eq "exit 0" "0" "$status"
  assert_eq "found by prompt" "${CLAUDE_HOME}/projects/${MAIN_PROJECT}/${ORCH_UUID}.jsonl" "$output"
}

@test "locate_orchestrator_by_issue returns only the Orchestrator whose prompt lists the issue" {
  make_orchestrator "$MAIN_PROJECT" "$ORCH_UUID" orchestrator "#41 feat: a, #42 fix: widget, #43 docs: b"
  make_orchestrator "$MAIN_PROJECT" "$OTHER_UUID" orchestrator "#44 feat: c"

  run transcript_locate_orchestrator_by_issue 42 "$VAR_DIR" "$CLAUDE_HOME" "$MAIN_PROJECT"
  assert_eq "exit 0" "0" "$status"
  assert_eq "only the issue-42 orchestrator" "${CLAUDE_HOME}/projects/${MAIN_PROJECT}/${ORCH_UUID}.jsonl" "$output"
}

@test "locate_orchestrator_by_issue does not match an issue number that is part of another" {
  make_orchestrator "$MAIN_PROJECT" "$ORCH_UUID" orchestrator "#219 fix: a, #1421 fix: b"

  run transcript_locate_orchestrator_by_issue 21 "$VAR_DIR" "$CLAUDE_HOME" "$MAIN_PROJECT"
  assert_eq "exit 1 for 21" "1" "$status"
  run transcript_locate_orchestrator_by_issue 42 "$VAR_DIR" "$CLAUDE_HOME" "$MAIN_PROJECT"
  assert_eq "exit 1 for 42" "1" "$status"
}

@test "locate_orchestrator_by_issue does not match an issue that another issue's title mentions" {
  make_orchestrator "$MAIN_PROJECT" "$ORCH_UUID" orchestrator "#50 fix: follow-up of #42"

  run transcript_locate_orchestrator_by_issue 42 "$VAR_DIR" "$CLAUDE_HOME" "$MAIN_PROJECT"
  assert_eq "exit 1" "1" "$status"
}

@test "locate_orchestrator_by_issue matches the plugin-namespaced orchestrator" {
  make_orchestrator "$MAIN_PROJECT" "$ORCH_UUID" "cekernel:orchestrator" "#42 fix: widget"

  run transcript_locate_orchestrator_by_issue 42 "$VAR_DIR" "$CLAUDE_HOME" "$MAIN_PROJECT"
  assert_eq "exit 0" "0" "$status"
  assert_eq "found by prompt" "${CLAUDE_HOME}/projects/${MAIN_PROJECT}/${ORCH_UUID}.jsonl" "$output"
}

@test "locate_orchestrator_by_issue ignores a non-Orchestrator session with the same prompt" {
  make_orchestrator "$MAIN_PROJECT" "$ORCH_UUID" worker "#42 fix: widget"

  run transcript_locate_orchestrator_by_issue 42 "$VAR_DIR" "$CLAUDE_HOME" "$MAIN_PROJECT"
  assert_eq "exit 1" "1" "$status"
}

@test "locate_orchestrator_by_issue ignores another repository's issue with the same number" {
  make_orchestrator "$MAIN_PROJECT" "$ORCH_UUID" orchestrator "#42 fix: widget"
  make_orchestrator "-Users-t-other" "$OTHER_UUID" orchestrator "#42 feat: unrelated"

  run transcript_locate_orchestrator_by_issue 42 "$VAR_DIR" "$CLAUDE_HOME" "$MAIN_PROJECT"
  assert_eq "exit 0" "0" "$status"
  assert_eq "only this repository's orchestrator" "${CLAUDE_HOME}/projects/${MAIN_PROJECT}/${ORCH_UUID}.jsonl" "$output"
}

@test "locate_orchestrator_by_issue derives the project from the current git repository" {
  local repo="${BATS_TEST_TMPDIR}/work.d/my_repo"
  mkdir -p "$repo"
  git -C "$repo" init -q
  local slug
  slug=$(cd "$repo" && pwd -P | sed 's/[^A-Za-z0-9]/-/g')
  make_orchestrator "$slug" "$ORCH_UUID" orchestrator "#42 fix: widget"
  make_orchestrator "-Users-t-other" "$OTHER_UUID" orchestrator "#42 feat: unrelated"

  cd "$repo"
  run transcript_locate_orchestrator_by_issue 42 "$VAR_DIR" "$CLAUDE_HOME"
  assert_eq "exit 0" "0" "$status"
  assert_eq "only the current repository's orchestrator" "${CLAUDE_HOME}/projects/${slug}/${ORCH_UUID}.jsonl" "$output"
}

@test "locate_orchestrator_by_issue does not scan other projects when the project cannot be determined" {
  make_orchestrator "-Users-t-other" "$OTHER_UUID" orchestrator "#42 feat: unrelated"
  mkdir -p "${BATS_TEST_TMPDIR}/nogit"

  cd "${BATS_TEST_TMPDIR}/nogit"
  GIT_CEILING_DIRECTORIES="$BATS_TEST_TMPDIR" run transcript_locate_orchestrator_by_issue 42 "$VAR_DIR" "$CLAUDE_HOME"
  assert_eq "exit 1" "1" "$status"
}

@test "locate_orchestrator_by_issue filters by issue even when the session recorded orchestrator.spawned" {
  touch "${IPC_DIR}/worker-42.spawned" "${IPC_DIR}/orchestrator.spawned"
  make_orchestrator "$MAIN_PROJECT" "$ORCH_UUID" orchestrator "#42 fix: widget"
  make_orchestrator "$MAIN_PROJECT" "$OTHER_UUID" orchestrator "#44 feat: c"

  run transcript_locate_orchestrator_by_issue 42 "$VAR_DIR" "$CLAUDE_HOME" "$MAIN_PROJECT"
  assert_eq "exit 0" "0" "$status"
  assert_eq "only the issue-42 orchestrator" "${CLAUDE_HOME}/projects/${MAIN_PROJECT}/${ORCH_UUID}.jsonl" "$output"
}

@test "locate_orchestrator_by_issue names the IPC dir and the scanned project when nothing is found" {
  make_orchestrator "$MAIN_PROJECT" "$ORCH_UUID" orchestrator "#44 feat: c"

  run transcript_locate_orchestrator_by_issue 42 "$VAR_DIR" "$CLAUDE_HOME" "$MAIN_PROJECT"
  assert_eq "exit 1" "1" "$status"
  assert_match "names the IPC dir without a record" "${VAR_DIR}/ipc" "$output"
  assert_match "names the scanned project dir" "${CLAUDE_HOME}/projects/${MAIN_PROJECT}" "$output"
}

@test "locate_orchestrator_by_issue rejects a non-numeric issue number" {
  run transcript_locate_orchestrator_by_issue abc "$VAR_DIR" "$CLAUDE_HOME"
  assert_eq "exit 1" "1" "$status"
}

# ── Reviewer subagent transcripts (#770) ──
# The Reviewer runs as an Orchestrator subagent (ADR-0012 Amendment 2), so
# its transcript lives under <project>/<orchestrator UUID>/subagents/ with
# a sibling agent-<id>.meta.json naming the agent type.

ORCH_UUID="cccc2222-3333-4444-8555-666677778888"

# make_subagent <dir> <name> <agentType> <prompt>
make_subagent() {
  mkdir -p "$1"
  printf '{"agentType":"%s","description":"Review PR"}\n' "$3" > "$1/$2.meta.json"
  printf '{"type":"user","message":{"role":"user","content":"%s"}}\n' "$4" > "$1/$2.jsonl"
}

@test "locate_reviewer finds the Reviewer subagent transcript via the orchestrator UUID" {
  echo "$ORCH_UUID" > "${IPC_DIR}/orchestrator.claude-session-id"
  touch "${IPC_DIR}/worker-42.spawned"
  local sub="${CLAUDE_HOME}/projects/-Users-t-repo/${ORCH_UUID}/subagents"
  make_subagent "$sub" agent-r42 "cekernel:reviewer" "Review PR #50 for issue #42. The PR base branch is main."
  make_subagent "$sub" agent-r43 "cekernel:reviewer" "Review PR #51 for issue #43. The PR base branch is main."
  make_subagent "$sub" agent-x42 "general-purpose" "Review PR #50 for issue #42."

  run transcript_locate_reviewer 42 "$VAR_DIR" "$CLAUDE_HOME"
  assert_eq "exit 0" "0" "$status"
  assert_eq "only the issue-42 reviewer" "${sub}/agent-r42.jsonl" "$output"
}

@test "locate_reviewer does not match an issue number that is a prefix of another" {
  echo "$ORCH_UUID" > "${IPC_DIR}/orchestrator.claude-session-id"
  touch "${IPC_DIR}/worker-42.spawned"
  local sub="${CLAUDE_HOME}/projects/-Users-t-repo/${ORCH_UUID}/subagents"
  make_subagent "$sub" agent-r420 "reviewer" "Review PR #60 for issue #420. The PR base branch is main."

  run transcript_locate_reviewer 42 "$VAR_DIR" "$CLAUDE_HOME"
  assert_eq "exit 1" "1" "$status"
}

@test "locate_reviewer scans the project's subagent dirs when no orchestrator UUID is recorded" {
  local sub="${CLAUDE_HOME}/projects/-Users-t-repo/${ORCH_UUID}/subagents"
  make_subagent "$sub" agent-r42 "reviewer" "Review PR #50 for issue #42. The PR base branch is main."

  run transcript_locate_reviewer 42 "$VAR_DIR" "$CLAUDE_HOME" "-Users-t-repo"
  assert_eq "exit 0" "0" "$status"
  assert_eq "found by scan" "${sub}/agent-r42.jsonl" "$output"
}

@test "locate_reviewer scan ignores another repository's issue with the same number" {
  local sub="${CLAUDE_HOME}/projects/-Users-t-repo/${ORCH_UUID}/subagents"
  local other="${CLAUDE_HOME}/projects/-Users-t-other/${OTHER_UUID}/subagents"
  make_subagent "$sub" agent-r42 "reviewer" "Review PR #50 for issue #42. The PR base branch is main."
  make_subagent "$other" agent-o42 "reviewer" "Review PR #9 for issue #42. The PR base branch is main."

  run transcript_locate_reviewer 42 "$VAR_DIR" "$CLAUDE_HOME" "-Users-t-repo"
  assert_eq "exit 0" "0" "$status"
  assert_eq "only this repository's reviewer" "${sub}/agent-r42.jsonl" "$output"
}

@test "locate_reviewer derives the project from the current git repository" {
  # Claude Code maps every non-alphanumeric character of the path to "-"
  # (verified on claude 2.1.346: my_repo.x -> my-repo-x).
  local repo="${BATS_TEST_TMPDIR}/work.d/my_repo"
  mkdir -p "$repo"
  git -C "$repo" init -q
  local slug
  slug=$(cd "$repo" && pwd -P | sed 's/[^A-Za-z0-9]/-/g')
  assert_match "slug maps . and _ to -" "-work-d-my-repo$" "$slug"
  local sub="${CLAUDE_HOME}/projects/${slug}/${ORCH_UUID}/subagents"
  local other="${CLAUDE_HOME}/projects/-Users-t-other/${OTHER_UUID}/subagents"
  make_subagent "$sub" agent-r42 "reviewer" "Review PR #50 for issue #42. The PR base branch is main."
  make_subagent "$other" agent-o42 "reviewer" "Review PR #9 for issue #42. The PR base branch is main."

  cd "$repo"
  run transcript_locate_reviewer 42 "$VAR_DIR" "$CLAUDE_HOME"
  assert_eq "exit 0" "0" "$status"
  assert_eq "only the current repository's reviewer" "${sub}/agent-r42.jsonl" "$output"
}

@test "locate_reviewer does not scan other projects when the project cannot be determined" {
  local other="${CLAUDE_HOME}/projects/-Users-t-other/${OTHER_UUID}/subagents"
  make_subagent "$other" agent-o42 "reviewer" "Review PR #9 for issue #42. The PR base branch is main."
  mkdir -p "${BATS_TEST_TMPDIR}/nogit"

  cd "${BATS_TEST_TMPDIR}/nogit"
  GIT_CEILING_DIRECTORIES="$BATS_TEST_TMPDIR" run transcript_locate_reviewer 42 "$VAR_DIR" "$CLAUDE_HOME"
  assert_eq "exit 1" "1" "$status"
}

@test "locate_reviewer returns exit 1 when no Reviewer transcript exists" {
  run transcript_locate_reviewer 42 "$VAR_DIR" "$CLAUDE_HOME"
  assert_eq "exit 1" "1" "$status"
}

@test "locate_reviewer rejects a non-numeric issue number" {
  run transcript_locate_reviewer abc "$VAR_DIR" "$CLAUDE_HOME"
  assert_eq "exit 1" "1" "$status"
}

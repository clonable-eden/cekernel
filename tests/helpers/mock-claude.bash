# mock-claude.bash — canonical `claude` CLI shim for v2 spawn-path tests
# (ADR-0017 Decision 2, emulating the ADR-0016 delegated-spawn contract;
# executable specification of the ADR-0018 platform interface contract)
#
# Contract source: docs/claude-code-constraints.md
#   § Background Agent Sessions (`--bg` / on-demand daemon)
# Observed claude version: v2.1.202 (2026-07-07, #593 roster observation;
# earlier probes: v2.1.201 #546 — `--bg --bare` + prompt composes; real
# `agents --json` records carry extra fields — pid, id, name — and a
# numeric epoch-millis startedAt, with a realpath'd cwd).
#
# ── Observed (status, state, waitingFor) matrix — v2.1.214, 2026-07-18/19
#    (ADR-0018 + Amendment 1: `waitingFor` is the third verdict input) ──
#
#   | `status`  | `state`   | `waitingFor` | Verdict            |
#   |-----------|-----------|--------------|--------------------|
#   | busy      | working   | any          | alive              |
#   | busy      | (absent)  | any          | alive              |
#   | (absent)  | busy      | any          | alive   (pre-split legacy shape)      |
#   | idle      | working   | any          | alive   (v2.1.205: between turns, #638)  |
#   | blocked   | working   | any          | blocked (v2.1.201 legacy pre-waitingFor shape) |
#   | blocked   | (absent)  | any          | blocked (legacy pre-waitingFor shape) |
#   | (absent)  | blocked   | any          | blocked (legacy pre-waitingFor shape) |
#   | idle      | blocked   | present      | blocked            |
#   | idle      | blocked   | absent       | stale-blocked (v2.1.214 phantom, #673) |
#   | waiting   | blocked   | present      | blocked (v2.1.214: permission prompt, #681)  |
#   | waiting   | blocked   | absent       | stale-blocked      |
#   | idle      | done      | any          | done               |
#   | (absent)  | done      | any          | done    (--all, daemon-restart rows)  |
#   | idle      | stopped   | any          | stopped            |
#   | (absent)  | stopped   | any          | stopped (--all, daemon-restart rows)  |
#   | — session absent —                   | not-listed         |
#   | anything else                        | unknown-value      |
#
# The same table lives in scripts/shared/claude-bg.sh (the sole parser)
# and docs/claude-code-constraints.md § Background Agent Sessions.
#
# STALENESS COUPLING (ADR-0017 follow-up, ADR-0018 Decision 2): any PR
# that updates the "Background Agent Sessions" section of
# docs/claude-code-constraints.md MUST update this mock in the same PR.
# This file is the single point of update when the real `claude --bg`
# surface changes.
#
# Requires mock-bin.bash (PATH shim layer). Function overrides are banned
# — see mock-bin.bash header.
#
# Usage (in a .bats file):
#   load '../helpers/mock-bin'
#   load '../helpers/mock-claude'
#
#   setup() { mock_claude; }
#
# API:
#   mock_claude
#     Installs the `claude` PATH shim and exports MOCK_CLAUDE_STATE_DIR
#     (under BATS_TEST_TMPDIR — auto-cleaned per test, like MOCK_BIN_DIR).
#
#   mock_claude_enqueue_short_id <short-id>
#     Queues a short ID (8 hex chars) for the next `--bg` call. Each
#     `--bg` call pops one; when the queue is empty a fixed default
#     ("deadbeef") is used.
#
#   mock_claude_enqueue_agents <json>
#     Queues one full `agents --json` response body (a JSON array).
#     Each `agents --json` call consumes one queued response IN ORDER;
#     after the queue is exhausted the LAST response repeats forever.
#     This makes non-terminating sequences scriptable (e.g. a session
#     that stays `busy`, for poll-timeout branches): simply end the
#     queue with a non-terminal state. With an empty queue, `[]` is
#     emitted.
#
#   mock_claude_agent_record <sessionId> <kind> <cwd> <startedAt> <state>
#     Prints one FULL agents record as a JSON object. All five fields
#     are mandatory (ADR-0017): full records keep both normative capture
#     paths testable — short-ID prefix match against sessionId, and the
#     kind+cwd+startedAt fallback including the interactive-session
#     mis-match regression at repo root.
#     The <state> argument is the LOGICAL session state (busy|blocked|
#     stale-blocked|done|stopped). It is emitted in the canonical field
#     shape from the matrix above: busy → status:"busy",state:"working";
#     blocked → status:"waiting",state:"blocked",waitingFor:"permission
#     prompt" (the v2.1.214 genuine-stall shape, #681); stale-blocked →
#     status:"idle",state:"blocked" with waitingFor OMITTED (the
#     v2.1.214 phantom shape, #673); done → status:"idle",state:"done";
#     stopped → status:"idle",state:"stopped".
#     Non-canonical / legacy / out-of-matrix pairs are emitted with
#     mock_claude_agent_record_pair below.
#     Real records carry ADDITIONAL fields (pid, id, name) and a
#     realpath'd cwd (verified 2026-07-07) — consumers MUST NOT assume
#     an exclusive field set.
#     <startedAt> is emitted UNQUOTED to match the real numeric
#     epoch-millis shape — pass numeric values (e.g. 1700000000000).
#
#   mock_claude_agent_record_pair <sessionId> <kind> <cwd> <startedAt> \
#                                 <status|-> <state|-> [waitingFor|-]
#     Prints one FULL agents record with an EXPLICIT (status, state)
#     pair; "-" omits the field. Covers the non-canonical matrix rows
#     (busy/-, -/done, blocked/working, pre-split legacy -/busy) and
#     out-of-matrix pairs for unknown-value contract tests (ADR-0018).
#     The optional 7th argument emits a waitingFor field with the given
#     value ("-" or omitted → field absent) — the third verdict input
#     (ADR-0018 Amendment 1, #673).
#
#   mock_claude_job_needs <sessionId> <needs>
#     Writes the job state file of a session that is waiting on a
#     permission dialog: `<config-dir>/jobs/<short-id>/state.json` with
#     `"needs": "<needs>"` (observed v2.1.346, 2026-12-19, #776: e.g.
#     `approve Bash: <command>`; the field holds a value only while the
#     session is blocked). Exports CLAUDE_CONFIG_DIR so that the code
#     under test reads the mock's config dir instead of the real
#     `~/.claude`. A later `claude stop <short-id>` rewrites the file
#     with `"needs": null`, as the real CLI does — the pending tool call
#     can only be read before the session is stopped.
#
#   mock_claude_fail_bg
#     Makes every subsequent `claude --bg` call fail the way an untrusted
#     workspace does (verified v2.1.317, docs/claude-code-constraints.md):
#     prints `Workspace not trusted. ...` on stderr, exits 1, and creates
#     no session (agents --json is unaffected). argv is still recorded.
#
#   mock_claude_fail_agents
#     Makes every subsequent `claude agents --json` call fail (exit 1,
#     no output) — the query-failed contract report (ADR-0018: CLI
#     error / daemon unreachable).
#     NOTE: a NOT-RUNNING daemon is NOT a query failure — the real CLI
#     returns `[]` exit 0 without starting a daemon (verified v2.1.202,
#     2026-07-07, isolated-HOME probe, #593). Model that case with an
#     empty queue instead.
#
# Recorded state (files under MOCK_CLAUDE_STATE_DIR):
#   bg-argv.log   one line per `--bg` call: the full argv, space-joined
#   bg-env.log    env(1) output observed by each `--bg` call, appended —
#                 the environment a cold-started daemon would capture
#                 (#688: spawn-time env scrubbing is behavior, so tests
#                 assert on what the claude process actually saw)
#   bg-tmpdir.log `ls -A "$TMPDIR"` observed by each `--bg` call, appended,
#                 only when TMPDIR is set — lets tests see temp files the
#                 caller created before invoking claude (#758)
#   stop.log      one line per `stop <id>` call: the <id> argument
#   config/       CLAUDE_CONFIG_DIR, created by mock_claude_job_needs:
#                 jobs/<short-id>/state.json
#
# Shim behavior:
#   claude ... --bg ...    → prints `backgrounded · <short-id>`, records argv
#   claude agents --json   → replays the enqueued response sequence
#   claude stop <id>       → appends <id> to stop.log (the real CLI
#                            accepts only the short 8-char job ID — #621;
#                            claude-bg.sh truncates before calling) and
#                            clears `needs` in that job's state file
#   anything else          → diagnostic on stderr, exit 1 (Rule of Repair:
#                            argv shapes the mock does not model must fail
#                            noisily, never pass silently)

mock_claude() {
  MOCK_CLAUDE_STATE_DIR="${BATS_TEST_TMPDIR:?mock_claude requires bats (BATS_TEST_TMPDIR unset)}/mock-claude"
  mkdir -p "$MOCK_CLAUDE_STATE_DIR"
  export MOCK_CLAUDE_STATE_DIR

  # NOTE: if/elif instead of case — unquoted `)` in case patterns breaks
  # command-substitution parsing when this template is later embedded in
  # a double-quoted string (bash 3.2 compatibility).
  local shim_template
  shim_template=$(cat <<'SHIM'
if [[ "${1:-}" == "agents" ]]; then
  # query-failed mode (ADR-0018 contract): CLI error / daemon unreachable
  if [[ -f "$STATE_DIR/agents-fail" ]]; then
    exit 1
  fi
  # Replay the enqueued response sequence: one response per call,
  # repeating the last response after the queue is exhausted.
  n=0
  [[ -f "$STATE_DIR/agents-calls" ]] && n=$(cat "$STATE_DIR/agents-calls")
  n=$((n + 1))
  echo "$n" > "$STATE_DIR/agents-calls"
  total=0
  [[ -f "$STATE_DIR/agents-enqueued" ]] && total=$(cat "$STATE_DIR/agents-enqueued")
  idx=$n
  [[ "$idx" -gt "$total" ]] && idx=$total
  if [[ "$idx" -ge 1 ]]; then
    cat "$STATE_DIR/agents-response.$idx"
  else
    echo "[]"
  fi
elif [[ "${1:-}" == "stop" ]]; then
  echo "${2:?mock-claude: stop requires an id}" >> "$STATE_DIR/stop.log"
  if [[ -f "$STATE_DIR/config/jobs/$2/state.json" ]]; then
    echo '{"state":"stopped","detail":"stopped","tempo":"idle","needs":null}' \
      > "$STATE_DIR/config/jobs/$2/state.json"
  fi
else
  for arg in "$@"; do
    if [[ "$arg" == "--bg" ]]; then
      echo "$*" >> "$STATE_DIR/bg-argv.log"
      env >> "$STATE_DIR/bg-env.log"
      if [[ -n "${TMPDIR:-}" ]]; then
        ls -A "$TMPDIR" >> "$STATE_DIR/bg-tmpdir.log" 2>/dev/null || true
      fi
      if [[ -f "$STATE_DIR/bg-fail" ]]; then
        echo "Workspace not trusted. Run claude once in this directory to accept the trust dialog." >&2
        exit 1
      fi
      short_id=""
      if [[ -s "$STATE_DIR/short-ids" ]]; then
        short_id=$(head -n 1 "$STATE_DIR/short-ids")
        tail -n +2 "$STATE_DIR/short-ids" > "$STATE_DIR/short-ids.tmp"
        mv "$STATE_DIR/short-ids.tmp" "$STATE_DIR/short-ids"
      fi
      [[ -z "$short_id" ]] && short_id="deadbeef"
      echo "backgrounded · $short_id"
      exit 0
    fi
  done
  echo "mock-claude: unsupported invocation: $*" >&2
  exit 1
fi
SHIM
)
  mock_bin claude "STATE_DIR=\"${MOCK_CLAUDE_STATE_DIR}\"
${shim_template}"
}

mock_claude_enqueue_short_id() {
  local short_id="${1:?Usage: mock_claude_enqueue_short_id <short-id>}"
  echo "$short_id" >> "${MOCK_CLAUDE_STATE_DIR:?call mock_claude first}/short-ids"
}

mock_claude_enqueue_agents() {
  local json="${1:?Usage: mock_claude_enqueue_agents <json>}"
  local state_dir="${MOCK_CLAUDE_STATE_DIR:?call mock_claude first}"
  local total=0
  [[ -f "${state_dir}/agents-enqueued" ]] && total=$(cat "${state_dir}/agents-enqueued")
  total=$((total + 1))
  printf '%s\n' "$json" > "${state_dir}/agents-response.${total}"
  echo "$total" > "${state_dir}/agents-enqueued"
}

mock_claude_agent_record() {
  local session_id="${1:?Usage: mock_claude_agent_record <sessionId> <kind> <cwd> <startedAt> <state>}"
  local kind="${2:?missing <kind>}"
  local cwd="${3:?missing <cwd>}"
  local started_at="${4:?missing <startedAt>}"
  local state="${5:?missing <state>}"
  # Canonical field shapes from the (status, state, waitingFor) matrix
  # above (#591: liveness lives in `status`, terminality in `state`;
  # ADR-0018 Amendment 1: `waitingFor` presence splits the blocked
  # verdict — genuine stall observed as waiting/blocked + waitingFor,
  # phantom as idle/blocked without it, both on v2.1.214).
  case "$state" in
    busy)
      mock_claude_agent_record_pair "$session_id" "$kind" "$cwd" "$started_at" busy working ;;
    blocked)
      mock_claude_agent_record_pair "$session_id" "$kind" "$cwd" "$started_at" \
        waiting blocked "permission prompt" ;;
    stale-blocked)
      mock_claude_agent_record_pair "$session_id" "$kind" "$cwd" "$started_at" idle blocked ;;
    done|stopped)
      mock_claude_agent_record_pair "$session_id" "$kind" "$cwd" "$started_at" idle "$state" ;;
    *)
      echo "mock_claude_agent_record: unknown logical state '$state'" \
        "(use mock_claude_agent_record_pair for out-of-matrix pairs)" >&2
      return 1 ;;
  esac
}

mock_claude_agent_record_pair() {
  local session_id="${1:?Usage: mock_claude_agent_record_pair <sessionId> <kind> <cwd> <startedAt> <status|-> <state|-> [waitingFor|-]}"
  local kind="${2:?missing <kind>}"
  local cwd="${3:?missing <cwd>}"
  local started_at="${4:?missing <startedAt>}"
  local status="${5:?missing <status|->}"
  local state="${6:?missing <state|->}"
  local waiting_for="${7:--}"
  local fields
  fields=$(printf '"sessionId":"%s","kind":"%s","cwd":"%s","startedAt":%s' \
    "$session_id" "$kind" "$cwd" "$started_at")
  [[ "$status" != "-" ]] && fields="${fields},\"status\":\"${status}\""
  [[ "$state" != "-" ]] && fields="${fields},\"state\":\"${state}\""
  [[ "$waiting_for" != "-" ]] && fields="${fields},\"waitingFor\":\"${waiting_for}\""
  printf '{%s}' "$fields"
}

mock_claude_job_needs() {
  local session_id="${1:?Usage: mock_claude_job_needs <sessionId> <needs>}"
  local needs="${2:?missing <needs>}"
  export CLAUDE_CONFIG_DIR="${MOCK_CLAUDE_STATE_DIR:?call mock_claude first}/config"
  local job_dir="${CLAUDE_CONFIG_DIR}/jobs/${session_id:0:8}"
  mkdir -p "$job_dir"
  jq -cn --arg needs "$needs" \
    '{state: "working", detail: "mock", tempo: "blocked", needs: $needs}' \
    > "${job_dir}/state.json"
}

mock_claude_fail_bg() {
  touch "${MOCK_CLAUDE_STATE_DIR:?call mock_claude first}/bg-fail"
}

mock_claude_fail_agents() {
  touch "${MOCK_CLAUDE_STATE_DIR:?call mock_claude first}/agents-fail"
}

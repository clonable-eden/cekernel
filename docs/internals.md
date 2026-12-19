# cekernel Internals

Internal design details of cekernel's logging, resource governance, and IPC mechanisms.

## Logging

Worker lifecycle events are recorded in the session-scoped log directory.

```
$CEKERNEL_VAR_DIR/ipc/{CEKERNEL_SESSION_ID}/
├── orchestrator.claude-session-id # Claude Code session UUID (captured by spawn-orchestrator.sh)
├── orchestrator.spawned  # Orchestrator spawn timestamp (epoch, spawn-orchestrator.sh)
├── orchestrator.repo-root # Absolute repo root of the session (spawn-orchestrator.sh, #737)
├── orchestrator.reaped   # gc reaped the dead Orchestrator but kept resume records or a blocked cause: verdict, reaped_at, repo_root (#737, #792)
├── env.sh                # Orchestrator env delivery script (#652, spawn-orchestrator.sh)
├── orchestrator.settings.json # Merged --settings file, owner-only (#702, spawn-orchestrator.sh)
├── repo                  # Repo name for orchctl ls/ps filtering (orchestrator-launch)
├── worker-4.state        # Worker #4 state file
├── worker-4.type         # Agent type: worker or reviewer (spawn.sh)
├── worker-4.backend      # Resolved backend name (spawn.sh)
├── worker-4.signal       # Pending signal: TERM/SUSPEND (send-signal.sh)
├── worker-4.blocked-cause # Full text of what a blocked Worker #4 waited on, owner-only (watch.sh, #792)
├── handle-4.worker       # Opaque session token / PID handle (bg-session.sh)
├── pane-4.worker         # WezTerm/tmux pane target (backends, legacy liveness)
├── worker-7.state        # Worker #7 state file
└── logs/
    ├── worker-4.log      # Worker #4 log
    └── worker-7.log      # Worker #7 log
```

### Log Format

```
[2026-02-25T15:30:00Z] SPAWN issue=#4 branch=issue/4-add-feature
[2026-02-25T15:45:00Z] COMPLETE issue=#4 result=ci-passed detail=42
[2026-02-25T15:46:00Z] FAILED issue=#7 result=failed detail=CI failed 3 times
```

### Log Monitoring

```bash
scripts/orchestrator/watch-logs.sh             # All Workers
scripts/orchestrator/watch-logs.sh 4           # Specific Worker
```

### Log Lifecycle

- **Creation**: `spawn.sh` creates on Worker spawn
- **Writing**: `spawn.sh` (SPAWN), `notify-complete.sh` (COMPLETE/FAILED), `watch.sh` (supervision events, e.g. `WORKER_BLOCKED_CAUSE` — what a blocked session was waiting for, with the full text of the pending command, #776, #785)
- **Deletion**: `cleanup-worktree.sh` deletes during worktree cleanup

## Transcript Discovery

Post-mortem analysis (`/postmortem` skill, [ADR-0013](./adr/0013-transcript-based-postmortem-analysis.md)) uses Claude Code's internal conversation transcripts. Two scripts support discovery:

### Claude Code Session ID (`claude-session-id.sh`)

`spawn-orchestrator.sh` captures the daemon-assigned Claude Code session UUID from the `claude --bg` spawn and persists it to `${CEKERNEL_IPC_DIR}/orchestrator.claude-session-id` at spawn time (ADR-0016 Phase 2 — deterministic, unlike the removed discovery heuristic that mis-attributed concurrent sessions, #571). This bridges the gap between cekernel's `CEKERNEL_SESSION_ID` and Claude Code's internal session storage, and doubles as the liveness token for `orchctl ps`/`count`/`gc`.

Functions:
- `claude_session_id_persist <uuid>` — write UUID to `${CEKERNEL_IPC_DIR}/orchestrator.claude-session-id`

### Spawn Markers (`.spawned` files)

`spawn.sh` creates `{agent-type}-{N}.spawned` in the IPC directory on successful spawn. These files are **not cleaned up** by `cleanup-worktree.sh` — they persist across the session for post-mortem transcript discovery.

```
$CEKERNEL_VAR_DIR/ipc/{CEKERNEL_SESSION_ID}/
├── worker-42.spawned     # Worker spawn marker
├── reviewer-42.spawned   # Reviewer spawn marker
├── worker-42.state       # Worker state file
└── ...
```

`transcript_locate_orchestrator_by_issue` scans these files to reverse-lookup which session handled a given issue. `orchctl gc` removes them together with the session's IPC directory; the locator then falls back to the Orchestrator's launch prompt (#778).

### Transcript Locator (`transcript-locator.sh`)

Locates `.jsonl` transcript files by issue number or session ID.

| Function | Input | Discovery method |
|----------|-------|-----------------|
| `transcript_locate_worker` | issue number | Glob `~/.claude/projects/*-issue-{N}-*/*.jsonl` |
| `transcript_locate_orchestrator` | session UUID | Glob `~/.claude/projects/*/{uuid}/subagents/*.jsonl` |
| `transcript_locate_orchestrator_by_issue` | issue number | Scan `${CEKERNEL_VAR_DIR}/ipc/*/{worker,reviewer}-{N}.spawned` for session reverse lookup; when that finds nothing (e.g. after `orchctl gc`), scan the repository's project dir for a transcript whose `agentSetting` is the orchestrator and whose `Process the following issues:` prompt line lists `#N` |

> **Note**: Transcript paths depend on Claude Code's internal storage layout. All path resolution is centralized in these two scripts to localize the impact of upstream changes.

## Resource Governance

### Concurrency Limit

The `CEKERNEL_MAX_ORCH_CHILDREN` environment variable limits concurrent children per orchestrator (default: 5).
`spawn.sh` counts non-TERMINATED state files in the session and returns exit 2 when the limit is reached.
The Orchestrator uses this exit code to perform queuing.

### Process Status

Use `process-status.sh` to check active processes (Workers and Reviewers) in the session in JSON Lines format:

```bash
scripts/orchestrator/process-status.sh
# {"issue":4,"type":"worker","worktree":"/path/.worktrees/issue/4-...","uptime":"12m","state":"RUNNING","state_detail":"phase1:implement"}
```

## Resuming a Blocked Worker

A Worker that stalls on a permission dialog is stopped by `watch.sh` and
recorded as `TERMINATED:blocked`. The Orchestrator escalates it and never
resumes it itself: the cause is a permission only a human can grant.
This is the one way back (#776). `orchctl resume` refuses
`TERMINATED:blocked`; whether it should hand a resumed Worker to an
Orchestrator is decided in #779.

**1. Find the cause.** `watch.sh` reads it before it stops the session —
afterwards neither `claude agents --json` nor the transcript has it
(see `claude-code-constraints.md`, Background Agent Sessions).

The pending command can hold secrets, and an issue comment may be
public. So the places that reach the issue carry a summary — the tool,
and for Bash the program name, never an argument — and the full command
stays on the machine that ran the Worker (#785):

| Where | What | Lifetime |
|-------|------|----------|
| Escalation comment on the issue | `Cause:` block — the summary, with the path of the full text | permanent |
| `watch.sh` result line, `detail` | `Worker session is waiting on a permission dialog (waitingFor: …; tool: <Tool>; program: <program>; full text: ${CEKERNEL_VAR_DIR}/ipc/<session-id>/worker-<issue>.blocked-cause)` | the Orchestrator's transcript |
| `worker-<issue>.state` | `TERMINATED:<timestamp>:blocked:<detail>` (the same summary) | until the escalation cleanup deletes it |
| `${CEKERNEL_IPC_DIR}/worker-<issue>.blocked-cause` | **full text**: `waitingFor`, tool, program, and the command as it was asked | as long as the worktree is kept; the next stall overwrites it |
| `${CEKERNEL_IPC_DIR}/logs/worker-<issue>.log` | **full text** on one line: `WORKER_BLOCKED_CAUSE issue=#<issue> waitingFor: …; needs: approve <Tool>: <input>` | as long as the file above is kept; then until `orchctl gc` sweeps the log |

`program:` is left out when the tool is not Bash or the command does not
start with a plain program name (e.g. `TOKEN=… curl …`). `full text:`
names the worker log
(`${CEKERNEL_VAR_DIR}/ipc/<session-id>/logs/worker-<issue>.log`) when the
file could not be written. The full text
is cut at 4096 characters, and says so when it was cut. In the worker log
a newline inside the command is written as a literal `\n`. `cause not
available` means neither `waitingFor` nor the job state file could be
read; the session then has to be caught while it is blocked (step 3).

An absolute path would publish the user name and the directory layout
of the machine that ran the Worker. So the summary names the full text
with the variable name as is — `${CEKERNEL_VAR_DIR}`, never expanded —
followed by `ipc/<session-id>/`, which tells the sessions apart
(`${CEKERNEL_IPC_DIR}` would hide the session ID). The default of
`CEKERNEL_VAR_DIR` is in [`envs/README.md`](../envs/README.md). The
comment names the worktree the same way, relative to the repository
root: `.worktrees/issue/<N>-<slug>` (#802). The worker log and the files
in the IPC directory stay on the machine and keep real paths.

`worker-<issue>.blocked-cause` is created readable by its owner only. It
is in the IPC directory, outside the repository, and nothing is written
to the worktree: no ignore rule of the target repository is needed to
keep the command out of a commit (#792).

The file lives as long as the worktree:

- `CEKERNEL_KEEP_WORKTREE=true cleanup-worktree.sh` (the escalation
  cleanup) keeps it. A cleanup that removes the worktree removes it too.
- `orchctl gc` keeps it, and the worker log with it, under the rule it
  uses for resume records (#737): they are removed only when the
  session's repo root is the repository gc runs in and that repository
  has no `.worktrees/issue/<issue>-*`. A session whose Orchestrator has
  ended keeps its directory, marked with `orchestrator.reaped`, until
  then. Run gc from another repository, or outside one, and it keeps
  them.
- `orchctl gc` never removes it from a session that has no Orchestrator
  session token (`orchestrator.claude-session-id`): an Orchestrator that
  was started interactively, or one whose token capture failed. gc
  cannot tell whether such an Orchestrator is alive, so it writes no
  `orchestrator.reaped` marker and the rule above never applies. On
  every run, `--dry-run` included, it reports the file instead (#795):

  ```
  gc: blocked cause kept in a session without a token: <path> (worktree: <state>) — remove it and the worker log <log> by hand once the permission is resolved
  ```

  `<state>` is `none`, the path of the worktree, or `unknown` when the
  session records no repo root (`orchestrator.repo-root`, written only
  by `spawn-orchestrator.sh`). Delete the file and the worker log once
  the permission is resolved. Resume records (`crashed*`,
  `cancelled:SUSPEND*`) left in such a session are reported the same
  way, as `gc: resume record kept in a session without a token: …`.
- The cleanup in step 5 runs under the resumed Worker's session, so it
  does not reach the file of the session that escalated: the next
  `orchctl gc` removes it, or reports it when that session has no
  token.

**2. Resolve the permission.** Either allow the tool call in the settings
the Worker session loads (the target repository's
`.claude/settings.json` `permissions.allow`, see
`claude-code-constraints.md`, Permission Model), or decide to approve it
by hand in step 3. Without one of the two the resumed Worker stalls on
the same call again (test-cekernel#219).

**3. Resume.** From the repository root:

```bash
spawn-worker.sh --resume <issue>
```

It prints `session: <id>` — note it for step 5. The Worker continues from
the worktree state (interrupted resume, `agents/worker.md`). **No
Orchestrator watches this Worker**: nothing detects a second stall, and
nothing reviews or cleans up after it. Check on it with `/orchctl ps`; a
`blocked` verdict means it waits on a dialog again — `claude attach
<short-id>` to see and approve it.

**4. Review and merge by hand.** The Worker ends with a Result comment on
the issue (`ci-passed` and the PR number). No Reviewer runs. Review the
PR and merge it yourself.

**5. Clean up by hand.** With the session ID from step 3:

```bash
export CEKERNEL_SESSION_ID=<id>
cleanup-worktree.sh <issue>
source issue-lock.sh && issue_lock_release "$(git rev-parse --show-toplevel)" <issue>
```

`ci-passed` keeps the issue lock for an Orchestrator that is not there,
so the release is yours.

To give the issue up instead of resuming, run the two cleanup commands
right away (no session ID is needed: the escalation already removed the
Worker's records). This deletes the worktree and any commit that was
never pushed.

## IPC: Session Scope

State file paths are namespaced per session:

```
$CEKERNEL_VAR_DIR/ipc/{CEKERNEL_SESSION_ID}/worker-{issue}.state
```

`CEKERNEL_SESSION_ID` is auto-generated by `session-id.sh` (format: `{repo-name}-{hex8}`).
If the `CEKERNEL_SESSION_ID` environment variable is already set, it is used as-is.
`spawn.sh` propagates `CEKERNEL_SESSION_ID` to Workers via the backend (WezTerm Lua event, tmux send-keys, or environment variable for headless).

This ensures that multiple orchestrate sessions running concurrently on the same machine do not have IPC collisions.

### WezTerm Backend: send-text 1024-byte Limit

`wezterm cli send-text` silently truncates payloads exceeding **1024 bytes**. This is a WezTerm CLI limitation, not an OS-level restriction.

When spawning a Worker, the Orchestrator sends a JSON payload (worktree path, session ID, prompt, etc.) via an OSC user-var escape sequence. The payload is base64-encoded and embedded in the `send-text` command. With absolute paths in `BASH_PREFIX`, the total command easily exceeds 1024 bytes, causing the OSC sequence to be silently truncated and the Worker to fail to start.

#### Workaround: File-based Payload

Instead of embedding the base64 payload inline, `backends/wezterm.sh` writes it to a file and uses `$(cat ...)` to read it at execution time:

```
${CEKERNEL_IPC_DIR}/payload-{issue}.b64
```

```bash
# Write payload to file
printf '%s' "$payload_b64" > "${CEKERNEL_IPC_DIR}/payload-${issue}.b64"

# OSC command references the file instead of embedding the payload (~124 bytes vs ~1173 bytes)
printf '\033]1337;SetUserVar=%s=%s\007' cekernel_worker_layout "$(cat '${payload_file}')"
```

This reduces the `send-text` command from ~1173 bytes to ~124 bytes, well within the limit.

#### Payload File Lifecycle

| Event | Action |
|---|---|
| `backend_spawn_worker` | Creates `payload-{issue}.b64` |
| `backend_kill_worker` | Deletes `payload-{issue}.b64` |
| `spawn.sh` rollback | Deletes `payload-{issue}.b64` |
| `cleanup-worktree.sh` | Deletes `payload-{issue}.b64` |

Related: [#173](https://github.com/clonable-eden/cekernel/issues/173), [PR #175](https://github.com/clonable-eden/cekernel/pull/175).

## Claude Code Environment Variable Cleanup

When spawning a child `claude` process (e.g. `claude --bg`) from within a running Claude Code session, certain environment variables must be **unset** to prevent nested-session detection failures. Claude Code sets these variables in its session environment, and if they leak into child processes, the child process will detect that it is running inside an existing session and fail to start.

### Variables to Unset

| Variable | Purpose | Why It Must Be Unset |
|---|---|---|
| `CLAUDECODE` | Session detection marker | Child process detects a parent session and refuses to start |
| `CLAUDE_CODE_ENTRYPOINT` | Entrypoint type identifier | Causes entrypoint mismatch in child process |
| `CLAUDE_CODE_SESSION_ACCESS_TOKEN` | Session access token | Child inherits parent's token, causing authentication conflicts |

### Usage

Before spawning a child `claude` process, unset all three variables:

```bash
unset CLAUDECODE CLAUDE_CODE_ENTRYPOINT CLAUDE_CODE_SESSION_ACCESS_TOKEN
claude --bg --agent worker "$prompt"
```

Or in a subshell to avoid affecting the parent:

```bash
(
  unset CLAUDECODE CLAUDE_CODE_ENTRYPOINT CLAUDE_CODE_SESSION_ACCESS_TOKEN
  claude --bg --agent worker "$prompt"
)
```

### Where This Is Applied

The shared spawn core (`scripts/shared/bg-session.sh`, used by all backends since ADR-0016 Phase 5) applies this cleanup when spawning Worker sessions via `claude --bg`. Terminal-based backends (WezTerm, tmux) additionally prefix their attach-pane command with `env -u` for the same variables, in case the mux server environment carries them.

Related: [#117](https://github.com/clonable-eden/cekernel/issues/117), [PR #178](https://github.com/clonable-eden/cekernel/pull/178).

## Scheduler Runtime

Scheduled execution infrastructure for `/cron` and `/at` skills. Runtime state is stored in `CEKERNEL_VAR_DIR` (default: `~/.local/var/cekernel`, configurable via user profile or environment variable).

```
$CEKERNEL_VAR_DIR/              # default: ~/.local/var/cekernel (user-specified via /setup)
├── schedules.json          # Schedule registry (CRUD via registry.sh)
├── ipc/                    # Session-scoped IPC directories ({SESSION_ID}/)
├── locks/                  # Issue-level locks (repo-hash/issue-number.lock)
├── logs/
│   └── schedule.log        # Scheduled execution output
└── runners/
    └── <id>.sh             # Generated wrapper scripts (chmod 700)
```

### Setup

```bash
/cekernel:setup
```

### Registry

`schedules.json` stores schedule metadata. CRUD operations via `scripts/scheduler/registry.sh`:

- `schedule_registry_add` / `remove` / `update_status` — acquire `mkdir`-based lock (`schedules.json.lock`)
- `schedule_registry_list` / `get` — read-only, no lock required

### Wrapper Scripts

`scripts/scheduler/wrapper.sh` generates runner scripts at `runners/<id>.sh`. Each wrapper:

1. Sets `PATH` (registration-time snapshot)
2. Spawns a `claude --bg` background session via `claude_bg_spawn`, then polls
   it to a terminal state with `claude_bg_wait_terminal` (ADR-0016 Phase 3;
   `if/else` pattern, `set -e` safe)
3. Updates registry status (`success` / `error`)
4. Sends OS-native notification on failure (best-effort)

### Preflight

`scripts/scheduler/preflight.sh` validates the environment before registration:

1. `claude`, `gh`, `git` are in PATH
2. `.claude/settings.json` exists in the target repo
3. OS scheduler is accessible (launchctl / crontab)
4. `atd` is running (Linux, `/at` only)

### Cron Backend

`scripts/scheduler/cron-backend.sh` dispatches to the platform-appropriate backend:

| Platform | Backend | Implementation |
|----------|---------|---------------|
| macOS | launchd | `cron-backends/launchd.sh` — plist generation + `launchctl bootstrap/bootout` |
| Linux/WSL | crontab | `cron-backends/crontab.sh` — `crontab` entry manipulation |

The launchd backend includes a cron expression parser that converts 5-field cron expressions to `StartCalendarInterval` dict arrays. Supported syntax: `*`, `N`, `N-M`, `*/N`, `N-M/N`, and comma-separated combinations. Day-of-week `7` is normalized to `0` (Sunday).

### At Backend

`scripts/scheduler/at-backend.sh` dispatches to the platform-appropriate backend:

| Platform | Backend | Implementation |
|----------|---------|---------------|
| macOS | launchd | `at-backends/launchd.sh` — one-shot plist (`StartCalendarInterval` single dict) + runner cleanup injection |
| Linux/WSL | atd | `at-backends/atd.sh` — `at -t` scheduling, `os_ref` = job number |

The launchd at-backend injects `launchctl bootout` into the runner script during registration, so the launchd job is automatically unloaded after execution. ISO 8601 datetime (`YYYY-MM-DDThh:mm`) is parsed into `StartCalendarInterval` fields (Month, Day, Hour, Minute).

On Linux, the `at` command's job number is stored as `os_ref` (unlike cron where `os_ref` = cekernel ID). The `cancel` command reads `os_ref` from the registry to call `atrm`.

Related: [ADR-0011](./adr/0011-scheduled-trigger-via-os-native-schedulers.md).

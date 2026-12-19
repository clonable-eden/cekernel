# Environment Variable Catalog

`CEKERNEL_*` variables that are read from the environment or handed from one file
to another (script, skill, or agent). Names that a single file assigns and reads
itself are not catalogued in the tables — see [Not Catalogued](#not-catalogued).

## User-configurable Variables

These can be set via env profiles or explicit `export`.

| Variable | Default | Valid Values | Used by | Purpose |
|----------|---------|-------------|---------|---------|
| `CEKERNEL_BACKEND` | `headless` | `wezterm`, `tmux`, `headless` | `backend-adapter.sh` | Select Worker process backend |
| `CEKERNEL_MAX_ORCHESTRATORS` | `3` | Positive integer | `orchestrator-launch.md` (`/dispatch`, `/orchestrate`) | Maximum number of concurrently running orchestrators |
| `CEKERNEL_MAX_ORCH_CHILDREN` | `5` | Positive integer | `spawn.sh` | Maximum concurrent workers per orchestrator (reviewer subagents are not counted) |
| `CEKERNEL_WORKER_TIMEOUT` | `3600` | Positive integer (seconds) | `watch.sh` | Worker timeout before auto-termination |
| `CEKERNEL_WATCH_CHUNK_TIMEOUT` | `540` | Positive integer (seconds) | `watch.sh` | Max seconds per `watch.sh` invocation (overridden per call by `watch.sh --chunk <seconds>`, ADR-0025) before returning a `watching` sentinel (exit 0). Must be shorter than the Bash tool's 600s hard limit to avoid SIGTERM. The Orchestrator re-calls `watch.sh` on a `watching` result; cumulative elapsed is computed from the Worker's `.spawned` timestamp (#630) |
| `CEKERNEL_STATE_POLL_INTERVAL` | `5` | Positive integer (seconds) | `watch.sh` | State file poll interval (local fs read — cheap). Completion latency is bounded by this value (ADR-0020 Phase 1: polling split) |
| `CEKERNEL_POLL_INTERVAL` | `30` | Positive integer (seconds) | `watch.sh` | Backend verdict poll interval (`claude agents --json` — spawns a process, heavier). Controls how often `watch.sh` checks backend liveness (ADR-0020 Phase 1: polling split) |
| `CEKERNEL_WATCH_QUERY_RETRY_MAX` | `3` | Positive integer | `watch.sh` | Consecutive unverifiable liveness polls (`query-failed` / `unknown-value` verdicts, ADR-0018) tolerated before watch escalates an `error` result. The escalation detail warns the Worker may still be running — do not clean up on this result alone |
| `CEKERNEL_CHECKPOINT_FILENAME` | `.cekernel-checkpoint.md` | Any filename | `checkpoint-file.sh` | Checkpoint file name in worktree |
| `CEKERNEL_TASK_FILENAME` | `.cekernel-task.md` | Any filename | `task-file.sh`, `worker-stop-guard.sh` | Task file name in worktree |
| `CEKERNEL_CI_CHUNK_TIMEOUT` | `540` | Positive integer (seconds) | `wait-ci.sh` | Max seconds per `wait-ci.sh` invocation before returning a `watching` sentinel (exit 0). Must be shorter than the Bash tool's 600s hard limit to avoid SIGTERM. The Worker re-calls `wait-ci.sh` on a `watching` result (#650) |
| `CEKERNEL_CI_REGISTER_GRACE` | `120` | Non-negative integer (seconds), at most half of `CEKERNEL_CI_CHUNK_TIMEOUT` (else exit 1; the default drops to half a shorter chunk) | `wait-ci.sh` | Seconds to wait, within one invocation, for the first check to register after `gh pr create` ("no checks reported"). When none appears, `wait-ci.sh` returns `no-checks` instead of `failed` (#768) |
| `CEKERNEL_CI_MAX_RETRIES` | `3` | Positive integer | `worker.md` (Phase 3) | Maximum CI retry attempts before Worker reports failure |
| `CEKERNEL_AUTO_MERGE` | `false` | `true`, `false` | `orchestrator.md` | `true`: Orchestrator auto-merges after Reviewer approval. `false`: desktop notification only, human merges manually |
| `CEKERNEL_KEEP_WORKTREE` | `false` | `true`, `false` | `cleanup-worktree.sh` | `true`: preserve the worktree and local branch on cleanup (Worker is still killed, IPC still removed). `--force` always removes regardless. Useful with `CEKERNEL_AUTO_MERGE=false` for manual pre-merge verification |
| `CEKERNEL_REVIEW_MAX_RETRIES` | `2` | Positive integer | `orchestrator.md` | Max cycles of Reviewer reject → Worker re-implement. Escalates to human when exceeded |
| `CEKERNEL_GC_STALE_TIMEOUT` | `1800` | Positive integer (seconds) | `orchctl.sh` (`gc`) | Age threshold for reaping a NEW/READY worker state with no handle file. Younger states are preserved (the worker may still be starting up) |
| `CEKERNEL_GC_STALE_BLOCKED_GRACE` | `600` | Positive integer (seconds) | `orchctl.sh` (`gc`) | Grace period in the stale-blocked orchestrator triple guard (ADR-0018 Amendment 1): gc reaps a `stale-blocked` (phantom blocked) orchestrator session only when all child workers are TERMINATED AND the session's IPC dir has been quiescent for at least this long. Any guard failing keeps the session; genuine `blocked` is never reaped |
| `CEKERNEL_NOTIFY_MACOS_ACTION` | `none` | `none`, `open`, `pbcopy` | `desktop-notify-backend/macos.sh` | macOS notification URL action: `none` = notify only, `open` = open URL in browser, `pbcopy` = copy URL to clipboard |
| `CEKERNEL_VAR_DIR` | `~/.local/var/cekernel` | Directory path | `session-id.sh`, `issue-lock.sh`, `transcript-locator.sh`, `orchctl.sh`, scheduler scripts (`at.sh`, `cron.sh`, `registry.sh`, `wrapper.sh`, launchd backends) | Runtime state directory (IPC, locks, logs, runners, registry) |
| `CEKERNEL_SCHEDULE_POLL_INTERVAL` | `15` | Positive integer (seconds) | `wrapper.sh` | Poll interval for the scheduled runner's `agents --json` supervision loop (ADR-0016 Phase 3). Captured at schedule time — exported env vars do not reach the cron/at runtime |
| `CEKERNEL_SCHEDULE_POLL_TIMEOUT` | `3600` | Positive integer (seconds) | `wrapper.sh` | Poll window before a scheduled run is recorded as `error` with state `timeout` (ADR-0016 Phase 3). On timeout the background session is left running — only the registry outcome is affected. Raise for long `/dispatch` runs. Captured at schedule time |
| `CEKERNEL_FALLBACK_MODEL` | (unset) | Claude model name (e.g. `claude-haiku-4-5-20251001`) | `bare-mode.sh` (all spawn paths), `spawn.sh` (`--fallback-model` flag) | Forwarded to `claude` as `--fallback-model <model>`: automatic fallback to a smaller model when the primary model is unavailable (e.g. quota exhaustion). Safety valve for unattended runs — `headless.env` sets a default; interactive profiles leave it unset (opt-in). Unset: no flag is added (existing behavior). `spawn.sh --fallback-model` overrides the env/profile value |
| `CEKERNEL_DISABLE_STOP_GUARD` | (unset) | `1` to disable | `worker-stop-guard.sh` (plugin Stop hook, ADR-0018) | `1`: disable the Worker lifecycle Stop hook guard. Set in the environment of a session running inside a Worker worktree (e.g. a human debugging interactively) to stop the guard from injecting continue-the-protocol feedback on every turn end |
| `CEKERNEL_CLAUDE_SETTINGS` | (unset) | Path to a Claude settings JSON | `bare-mode.sh` (all spawn paths) | Passed to `claude` via `--settings`. `--bare` is conditional on auth availability (ADR-0016 Amendment 1): when `ANTHROPIC_API_KEY` or this variable is set, spawns run in `--bare` mode (which never reads OAuth/keychain — auth is strictly `ANTHROPIC_API_KEY` or `apiKeyHelper` via this settings file); otherwise interactive spawns drop `--bare` and authenticate via OAuth/keychain, emitting a one-line stderr notice. **Required for cron/at scheduled jobs**, where exported env vars do not reach the generated runner (the path is captured at schedule time) — scheduled-job generation fails fast when neither auth source is available |

## Internal Variables

Auto-generated or derived. Not intended for user configuration.

| Variable | Default | Used by | Purpose |
|----------|---------|---------|---------|
| `CEKERNEL_SESSION_ID` | Auto-generated (`{repo}-{hex8}`) | `session-id.sh` -> all scripts | Session namespace for IPC |
| `CEKERNEL_IPC_DIR` | `${CEKERNEL_VAR_DIR}/ipc/${CEKERNEL_SESSION_ID}` | `session-id.sh` -> all scripts | IPC directory path |
| `CEKERNEL_ACTIVE_BACKEND` | Derived from `CEKERNEL_BACKEND` | `backend-adapter.sh` -> `spawn.sh` | Resolved backend name. Shell variable, not exported |
| `CEKERNEL_TERM_GRACE_PERIOD` | `120` | `orchestrator.md` | Grace period (seconds) after TERM on timeout before checking whether the Worker stopped |
| `CEKERNEL_NS` | Detected (`local` or `plugin`) | `namespace-detection.md` -> skills | Whether cekernel runs as a local checkout or as a plugin (ADR-0009). Set in the skill's session, not exported to scripts |
| `CEKERNEL_SCRIPTS` | Resolved from the skill's location | `namespace-detection.md`, `orchestrator-launch.md` -> skills, `issue-lock.sh` | Absolute path of the `scripts/` directory. `issue-lock.sh` falls back to it when it cannot locate itself (sourced in zsh) |
| `CEKERNEL_AGENT_ORCHESTRATOR` | `orchestrator` | `orchestrator-launch.md` -> `spawn-orchestrator.sh` | Orchestrator agent name passed to `claude --agent`. `cekernel:orchestrator` in plugin mode (ADR-0009) |
| `CEKERNEL_AGENT_WORKER` | `worker` | `orchestrator-launch.md` -> `spawn.sh` | Worker agent name. `cekernel:worker` in plugin mode (ADR-0009) |
| `CEKERNEL_AGENT_REVIEWER` | Set at launch (`reviewer`) | `orchestrator-launch.md` -> `orchestrator.md` | Reviewer subagent type. `cekernel:reviewer` in plugin mode (ADR-0009) |
| `CEKERNEL_BARE_FLAGS` | Built by `bare_mode_prepare` | `bare-mode.sh` -> `bg-session.sh`, `spawn-orchestrator.sh` | Shell array (not exported) of the flags passed to `claude --bg` spawns. Always holds `--plugin-dir`. The rest are conditional: `--bare` when a bare-compatible auth path exists (ADR-0016 Amendment 1), `--add-dir` when a context directory is given, `--settings` when `CEKERNEL_CLAUDE_SETTINGS` is set or `bare_mode_add_env` delivers session env, `--fallback-model` when `CEKERNEL_FALLBACK_MODEL` is set |
| `CEKERNEL_IPC_BASE` | `${CEKERNEL_VAR_DIR}/ipc` | `orchctl.sh` | Directory that holds the per-session IPC directories `orchctl.sh` scans. `session-id.sh` does not read it |
| `CEKERNEL_LAUNCHD_DIR` | `~/Library/LaunchAgents` | `cron-backends/launchd.sh`, `at-backends/launchd.sh` | Directory the launchd backends write plist files to. The test suite points it at a temporary directory |
| `CEKERNEL_MIN_RUNTIME` | `300` | — | **Deprecated** (ADR-0023): read by nothing since automatic preemption was retired; removal is left to the next major version |

## Meta Variable

| Variable | Default | Used by | Purpose |
|----------|---------|---------|---------|
| `CEKERNEL_ENV` | `default` | `load-env.sh`, `verify-env.sh` | Select which env profile to load. `spawn.sh` and `spawn-orchestrator.sh` hand it to the sessions they spawn; `verify-env.sh` fails when it is unset |

## Not Catalogued

A name that one file assigns and reads itself is an implementation detail of that
file. Renaming it affects nothing else, so the tables above leave these out:

| Name | File |
|------|------|
| `CEKERNEL_AGENT_PROBE` | `skills/probe/SKILL.md` |
| `CEKERNEL_ORCHESTRATOR_SCRIPTS`, `CEKERNEL_PROCESS_SCRIPTS`, `CEKERNEL_SHARED_SCRIPTS` | `spawn-orchestrator.sh` |
| `CEKERNEL_WORKER_SCRIPTS`, `CEKERNEL_SHARED_SCRIPTS` | `spawn.sh` |
| `CEKERNEL_DIR` | The runner that `wrapper.sh` generates |
| `CEKERNEL_REGISTRY`, `CEKERNEL_REGISTRY_LOCK` | `registry.sh` |
| `_CEKERNEL_VALID_STATES` | `worker-state.sh` |
| `_CEKERNEL_REVIEWER_VALID_STATES`, `_CEKERNEL_REVIEWER_VALID_VERDICTS` | `reviewer-state.sh` |
| `_CEKERNEL_PLUGIN_ENVS_DIR`, `_CEKERNEL_PROJECT_ENVS_DIR`, `_CEKERNEL_USER_ENVS_DIR` | `load-env.sh` (the test suite sets them to redirect the profile directories) |

Names with a leading underscore (`_CEKERNEL_*`) are private to their file and are not part of the configuration surface.

## Profiles

Env profiles are `.env` files containing coherent sets of variable assignments.
Profiles are **partial** — they only set variables that differ from defaults.

### Loading Priority (lowest to highest)

1. **Script defaults** — `${VAR:-default}` in each script
2. **Plugin profile** — `envs/${CEKERNEL_ENV}.env`
3. **Project profile** — `.cekernel/envs/${CEKERNEL_ENV}.env`
4. **User profile** — `~/.config/cekernel/envs/${CEKERNEL_ENV}.env`
5. **Environment variables** — explicit `export` before invocation

Profiles only fill unset variables. Explicit `export` always wins.

### Available Profiles

| Profile | Description |
|---------|-------------|
| `default.env` | Symlink to `headless.env` (loaded when `CEKERNEL_ENV` is unset or `default`) |
| `wezterm.env` | WezTerm backend with standard concurrency |
| `tmux.env` | tmux backend with standard concurrency |
| `headless.env` | Terminal-free execution (headless backend, 5 children, 3600s timeout, fallback model enabled for unattended runs) |

### User Profile

User-level configuration that applies across all projects. Created by `/setup`:

```
~/.config/cekernel/
  envs/
    default.env    # User defaults (e.g., CEKERNEL_VAR_DIR, CEKERNEL_BACKEND)
```

Run `/cekernel:setup` to create this interactively.

### Project Overrides

Projects can create `.cekernel/envs/` for project-specific configuration:

```
my-project/
  .cekernel/
    envs/
      default.env    # Override: CEKERNEL_BACKEND=wezterm
      wezterm.env    # Override: CEKERNEL_MAX_ORCH_CHILDREN=2
```

Custom profile names (e.g., `staging.env`) are supported — the project layer
is not limited to overriding plugin-defined profiles.

See [ADR-0006](../docs/adr/0006-env-var-catalog-and-profiles.md) for design rationale.

---
description: Control running Workers and Orchestrators (systemctl for cekernel). List, suspend, resume, kill, manage priorities, and show process trees.
argument-hint: "<command> [target] [args...]"
allowed-tools: Bash, Read
---

# /orchctl

Worker control interface for cekernel — like `systemctl` / `supervisorctl`, manages running Workers across all sessions.

```
/orchctl ls | ps [--session <id>] | suspend|resume|recover|term|kill <target> | nice <target> <priority> | gc [--dry-run]
```

Note: In plugin mode, `/cekernel:orchctl` also works.

## Addressing: `<target>`

| Format | Example | Usage |
|--------|---------|-------|
| `<issue>` | `4` | Unique across all sessions |
| `<repo>:<issue>` | `cekernel:4` | Filter by repo name (session ID prefix) |
| `<issue> --session <id>` | `4 --session cekernel-7861a821` | Explicit session ID (for scripting) |

Try `<issue>` alone first; if multiple sessions match, show the candidates and ask the user to disambiguate. A kept `resume` record can leave the same issue in more than one session (e.g. a reaped session and a live one), so `resume` then needs `--session`.

## Workflow

### Step 1: Detect Namespace and Script Location

1. Read `skills/references/namespace-detection.md` from the repository root (`$(git rev-parse --show-toplevel)/skills/references/namespace-detection.md`). If the Read fails (file not found), you are in plugin mode.
2. Execute the detection Bash snippet from the reference file.
3. Set the script path:
   - `CEKERNEL_NS=local` → `ORCHCTL="scripts/ctl/orchctl.sh"`
   - `CEKERNEL_NS=plugin` → `ORCHCTL="$(dirname "$(dirname "$(which spawn-worker.sh 2>/dev/null || echo "")")")/scripts/ctl/orchctl.sh"`

### Step 2: Execute `bash "$ORCHCTL" <command> [args]`

| Command | Behavior | Present to user as |
|---------|----------|--------------------|
| `ls` | JSON Lines, one per Worker (`session`, `repo`, `issue`, `type`, `state`, `detail`, `priority`, `priority_name`, `elapsed`, `backend`); if none, stdout is empty (0 lines) and `no workers.` goes to stderr | Table: Session / Repo / Issue / Type / State / Detail / Priority / Elapsed / Backend. Use `orchctl ls \| jq 'select(.issue == N)'` to filter a specific worker |
| `ps [--session <id>]` | JSON Lines, one per process (`session`, `type` [orchestrator/worker/reviewer], `claude`, `elapsed`, `verdict`, plus `issue`/`phase`/`priority` for workers, `state`/`detail` for reviewers); if none, stdout is empty (0 lines) and `no orchestrators.` goes to stderr | Table: Session / Type / Issue / Verdict / Phase / Priority / Elapsed |
| `suspend <target>` | Sends SUSPEND (RUNNING/WAITING/READY only); Worker checkpoints and stops at the next phase boundary. Its slot goes to the same Orchestrator's queued issues first; the Orchestrator resumes it once the queue is empty (ADR-0023) | Confirm action |
| `resume <target>` | SUSPENDED, TERMINATED with `crashed*` detail, or TERMINATED with `cancelled:SUSPEND*` detail (a human-suspended Worker, ADR-0023) → READY; prints the restart command. A `cancelled:SUSPEND*` Worker is refused while its Orchestrator may be alive (the Orchestrator resumes it itself) or cannot be verified | Confirm, then show the printed `spawn-worker.sh --resume` command for the user to run. On refusal, relay the reason. If the session has no Orchestrator record at all (no session token, reaped marker, or pid), it stays refused: to give the issue up instead, run `cleanup-worktree.sh <issue>` with that session's `CEKERNEL_SESSION_ID` (add `CEKERNEL_KEEP_WORKTREE=true` to keep the worktree). The READY state takes one of the session's slots, so the command exits 2 when the session is at `CEKERNEL_MAX_ORCH_CHILDREN` |
| `recover <target>` | Marks a dead RUNNING/WAITING Worker as `TERMINATED`/`crashed:detected-by-recover`; errors if the process is alive (suggest `term`/`kill`) | Confirm transition, suggest `orchctl resume` next |
| `term <target>` | Sends TERM — graceful exit at the next signal check | Confirm action |
| `kill <target>` | Immediate termination + TERMINATED (when `term` is insufficient) | Confirm action |
| `nice <target> <priority>` | Change priority: `critical` (0), `high` (5), `normal` (10), `low` (15), or numeric 0-19 (lower = higher) | Confirm action |
| `gc [--dry-run]` | Reap stale resources across all sessions: dead-PID locks, orphan IPC files, dead orchestrator sessions and their metadata, stale worker states (writes `TERMINATED`/`crashed:detected-by-gc`). Records `resume` needs (`cancelled:SUSPEND*` / `crashed*`) and the full text of a blocked cause (`worker-{N}.blocked-cause`, with the worker log) are kept while their worktree may exist; a dead orchestrator's session holding them gets an `orchestrator.reaped` marker. They are released when the worktree sweep reclaims the worktree, or when gc runs in the same repo and no `.worktrees/issue/{N}-*` exists. A session dir holding `env.sh` / `orchestrator.settings.json` but no session token (a launch in progress, or a session whose token capture failed) is reported as untracked and left for a human. In a session with no session token and no `orchestrator.reaped` marker (an interactive Orchestrator, or a failed token capture) the kept records are never released: every run reports each one as `blocked cause kept in a session without a token: <path> (worktree: none \| <path> \| unknown)` or `resume record kept in a session without a token: …`, and deletes nothing. `--dry-run` reports without removing | Show the summary line; with `--dry-run`, list what would be cleaned. Relay every `kept in a session without a token` line with its path and worktree state: a blocked cause may hold secrets, and the user removes it (and the worker log the line names) by hand once the permission is resolved |

`ps` notes: Output is JSON Lines (same as `ls`). Each line has a `type` field: `orchestrator`, `worker`, or `reviewer`. The `verdict` field shows the ADR-0018 verdict (`alive`, `blocked`, `done`, `not-listed`, etc.). **`blocked` means stalled on a permission dialog — surface it prominently.** Reviewer rows come from `reviewer-*.state` files (subagents have no session token) and show `state`/`detail`. Sessions spawned by an interactive Orchestrator have no `orchestrator` row, but their Worker rows still appear. Tree structure assembly (grouping workers under their orchestrator) is the skill's responsibility.

Crash recovery sequence: `health-check.sh` (detect zombie) → `orchctl recover` → `orchctl resume` → `spawn-worker.sh --resume`.

Blocked Workers: `resume` refuses `TERMINATED` with a `blocked*` detail (a Worker stopped on a permission dialog). Relay the refusal and point the user to `docs/internals.md` § Resuming a Blocked Worker: resolve the permission named in the escalation comment, then run `spawn-worker.sh --resume <issue>` directly; review, merge and cleanup are manual.

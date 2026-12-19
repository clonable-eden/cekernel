# Formal Verification (TLA+ PoC)

This document records the TLA+ proof of concept from #699. The PoC modeled
the Worker lifecycle, the issue lock, and preemption, then used the TLC model
checker to look for concurrency bugs that bats-core scenario tests cannot reach.
ADR-0023 later retired automatic preemption. Slice 3 now models the
human-initiated suspend that replaced it (`Yield.tla`, #740); the
preemption findings below are kept as history.

It adds no runtime behavior. Its outputs are the specs under
[`spec/tla/`](../spec/tla/), the findings below, and the issues they
produced.

## Why model checking

bats tests run the scenarios someone thought of. Most cekernel failures come
from **interleavings**: the Orchestrator, Workers, signals, crash detection,
and cleanup all act on shared files (`worker-*.state`, `*.signal`, the issue
lock) without a common lock. TLC explores every reachable state of a small,
bounded model. That includes interleavings nobody wrote a test for.

The PoC found three bugs that were outside the hypotheses we formed by
reading the code: #701 paths ②–④, #703, and #704.

## Running the specs

The PoC used `tla2tools.jar` from the
[tlaplus v1.7.4 release](https://github.com/tlaplus/tlaplus/releases/tag/v1.7.4)
(TLC 2.19) on Java 21 (sha256
`936a262061c914694dfd669a543be24573c45d5aa0ff20a8b96b23d01e050e88`; it
prints `TLC2 Version 2.19 of 08 August 2024 (rev: 5a47802)`). Newer jars
from other releases may be rolling builds with a different version string.

```bash
cd spec/tla
java -XX:+UseParallelGC -cp /path/to/tla2tools.jar tlc2.TLC \
  -workers 1 -metadir /tmp/tlc-states -config <Config>.cfg <Module>
```

Pass `-metadir` so that TLC's `states/` directory stays out of the
repository. Every config finishes in a few seconds.

To check every config against the manifest, as CI does:

```bash
spec/tla/check.sh --jar /path/to/tla2tools.jar
```

| Module | Config | Models | Expected result | Distinct states |
|---|---|---|---|---|
| `IssueLock` | `IssueLock.cfg` | pre-fix directory lock (before the #701 fix, `5235f6f`), no lock at start | **violation** (`MutualExclusion`, #701 ③) | 56 |
| `IssueLock` | `IssueLockStale.cfg` | pre-fix directory lock, stale lock at start | **violation** (`MutualExclusion`, #701 ①④) | 238 |
| `IssueLockFixed` | `IssueLockFixed.cfg` | symlink lock (the #701 fix; the current lock) | holds | 27 |
| `IssueLockFixed` | `IssueLockFixedStale.cfg` | same, stale lock at start | holds | 118 |
| `IssueLockFixed` | `IssueLockFixedStale{NoGuard,NoRecheck}{MutualExclusion,LockNamesOwner}.cfg` (4 configs) | same as `IssueLockFixedStale`, with the reap guard or the re-read disabled (`Mutation`), one property each | **violation** of the checked property | 117–156 |
| `WorkerLifecycle` | `WorkerLifecycle.cfg` | pre-fix (before the #703 fix, `Fixes = {}`), headless, worktree removed | **violation** (`NoResurrection`) | 194 |
| `WorkerLifecycle` | `WorkerLifecycleAttach.cfg` | pre-fix, dialog approvable, `KEEP_WORKTREE=true` | **violation** (`NoResurrection`, #703) | 205 |
| `WorkerLifecycle` | `WorkerLifecycleAttachWithinLimit.cfg` | same as `WorkerLifecycleAttach`, `WithinLimit` only | **violation** (`WithinLimit`, #703 slot overflow) | 366 |
| `WorkerLifecycle` | `WorkerLifecycleAttachTerminatedIsFinal.cfg` | same, `TerminatedIsFinal` only | **violation** (`TerminatedIsFinal`, #703) | 873 |
| `WorkerLifecycle` | `WorkerLifecycleAttachResultPreserved.cfg` | same, `ResultPreserved` only | **violation** (`ResultPreserved`, #703) | 880 |
| `WorkerLifecycle` | `WorkerLifecycleFixed.cfg` | #703 fix (b)+(c), as implemented | holds | 4,683 |
| `Yield` | `Yield.cfg` | human suspend, queue-first backfill, termination (ADR-0023) | holds | 264 |
| `Yield` | `YieldNoSlotGuard.cfg` | same, with the `spawn.sh` slot guard disabled (`Mutation`), `WithinLimit` only | **violation** (`WithinLimit`) | 5 |
| `Yield` | `YieldNoHandover.cfg` | same, `--resume` does not acquire the lock (the #700 bug), `SuspendedEventuallyResumes` only | **violation** (`SuspendedEventuallyResumes`) | 241 |
| `Yield` | `YieldResumeFirst.cfg` | same, Auto-Resume ignores the queue, `ResumeAfterQueue` only | **violation** (`ResumeAfterQueue`) | 24 |
| `Yield` | `YieldNoSuspendedCheck.cfg` | same, Completion ignores the Suspended Issues List, `EveryIssueResolved` only | **violation** (`EveryIssueResolved`) | 276 |

`Preemption.tla` and its four configs (`Preemption`, `PreemptionFix700`,
`PreemptionFix704`, `PreemptionFix704NoSlotGuard`) were removed: the
behavior they modelled was retired by ADR-0023. The #700 and #704 findings
they produced are kept below.

The models are small: two acquirers or Workers (three for the lock fix),
two issues, and `MaxChildren = 1`. Small bounds find most interleaving bugs.
They do not prove correctness at larger sizes.

## Modeling assumptions

These hold for every slice unless a slice says otherwise.

| Assumption | Basis | Consequence if false |
|---|---|---|
| A single Orchestrator runs its scripts **sequentially**, except `watch.sh`, which may run concurrently under a Monitor (one per issue, writing only that issue's files; ADR-0025 item 4). The model keeps one sequential Orchestrator: concurrent per-issue watches are covered by that argument, not by TLC | Bash tool calls run sequentially ([agent-loop docs](https://code.claude.com/docs/en/agent-sdk/agent-loop.md), and observed directly). `spawn-orchestrator.sh` passes `CLAUDE_CODE_DISABLE_BACKGROUND_TASKS=1` in the session's `--settings` `env`, which reaches the session regardless of daemon state (verified v2.1.346, #702; the `--bare` path is unverified) | Hypotheses A and H (concurrent `spawn.sh` in one session) become reachable |
| Different Orchestrators (sessions) run concurrently | `/dispatch`, `/cron`, and manual `/orchestrate` can overlap | Used by the lock model, since the lock is global per repo × issue |
| One filesystem operation is one atomic step where a race was suspected | Lock (`mkdir`, `cat`, `rm`, `rmdir`, `>` split into truncate + write), `watch.sh` re-read/write, Worker state write (check + `mv`) | Coarser steps hide races. The `NoResurrection` violation in `WorkerLifecycle.cfg` only appeared after the Worker write was split into two steps |
| Windows of a few milliseconds between two writes by the same script are excluded when they race an LLM step that takes seconds | Hypothesis G (`spawn.sh` READY overwriting a Worker RUNNING) | Recorded as a modeling artifact, not a bug |
| `claude stop` may fail | `cleanup-worktree.sh` calls `backend_kill_worker ... \|\| true` | Required for #703's slot overflow and the resurrection paths |
| A blocked session can be approved by a human | `claude attach` is the documented way to answer a background session's permission prompt ([agent-view docs](https://code.claude.com/docs/en/agent-view.md)) | `CanUnblock` constant. #703 depends on it |
| Grace periods race freely with Worker phase boundaries | Grace is wall-clock (120 s). Phases take minutes | Either may come first. #704 depended on it (retired preemption path). Slice 2 does not model grace; there the Worker's own write interleaves with the TERM handler |
| Weak fairness for the Orchestrator and each Worker (liveness only; `Yield.tla` is the only module with liveness properties). The retired `Preemption.tla` also gave issue arrival weak fairness. The human's `Suspend` has none | Without fairness, "nobody acts" is itself a liveness violation | Crash and blocked are excluded from the liveness slice, because they defeat progress under any fairness |
| LLM protocol steps that `orchestrator.md` leaves unspecified are nondeterministic | Within the queue, which issue goes first (nice order is not modeled). The preemption slice also left open how to handle `cancelled` caused by TERM and whether to retry a failed `--resume`; `orchestrator.md` now specifies both | All branches are explored |
| A human suspends an issue at most once, and need not suspend at all | `orchctl suspend` is a human action (ADR-0023 Decision 3). Endless suspend/resume cycles are the human's choice, not a protocol defect | `Yield.tla`: `Suspend` is an environment action without fairness, bounded by `suspends` |
| Holder values (session tokens) are never reused | Applies to the #701 symlink fix | PID holders (`$$`) carry a theoretical reuse risk for a short time |

## Spec ↔ script mapping

The tables name each place by a landmark: a function, a `case` branch, or
the call or command itself. They do not use line numbers, which move with
every unrelated edit to a script. Each landmark identifies one place in the
script.

### Slice 1: issue lock (`IssueLock.tla`, `IssueLockFixed.tla`)

`IssueLock.tla` models the directory lock that the #701 fix (`5235f6f`)
removed from `issue_lock_acquire`. Its landmarks are in the script as it was
before that commit (`git show 5235f6f^:scripts/shared/issue-lock.sh`), not in
the current one.

| Action (`IssueLock.tla`) | `issue-lock.sh` before `5235f6f`, in `issue_lock_acquire` |
|---|---|
| `Mkdir1`, `Mkdir2` | The first `mkdir "$lock_dir"`, and the second one after the stale lock is removed |
| `Truncate`, `Fill` | `echo "$$" > "${lock_dir}/pid"` after each `mkdir`: open(O_TRUNC), then write(2) |
| `CheckPid` / `ReadPid` | `[[ -f "$pid_file" ]]` / `holder_pid=$(cat "$pid_file")` |
| `Verdict` | `_issue_lock_holder_alive "$holder_pid"`. An empty holder counts as dead (the `[[ -z "$holder" ]]` guard in `_issue_lock_holder_alive`) |
| `RmPid`, `Rmdir` | `rm -f "$pid_file"`, `rmdir "$lock_dir"` |

`IssueLockFixed.tla` models the symlink lock, which is the current
`issue-lock.sh`.

| Action (`IssueLockFixed.tla`) | `issue-lock.sh` |
|---|---|
| `Ln1` | `issue_lock_acquire`: `ln -sn "$$" "$lock"` |
| `Read` | `issue_lock_acquire`: `holder=$(readlink "$lock")` |
| `Verdict` | `issue_lock_acquire`: `_issue_lock_holder_alive "$holder"` |
| `Guard` | `_issue_lock_reap`: `mkdir "$guard"` |
| `Recheck` | `_issue_lock_reap`: `[[ "$(readlink "$lock")" == "$holder" ]]` |
| `Rm` | `_issue_lock_reap`: `rm -f "$lock"` |
| `Ln2` | `_issue_lock_reap`: `ln -sn "$new_holder" "$lock"` |
| `Unguard` | `_issue_lock_reap`: `rmdir "$guard"` |
| `UpdateAndExit` | `issue_lock_update_pid`: `ln -sn "$new_pid" "$tmp" && mv -f "$tmp" "$lock"` |

### Slice 2: state file and slots (`WorkerLifecycle.tla`)

| Action | Script |
|---|---|
| `Spawn` | `spawn.sh`: the slot count (`active_worker_count` compared with `MAX_ORCH_CHILDREN`), `worker_state_write … NEW`, and `worker_state_write … READY`, folded into one step |
| `WorkerIntend` + `WorkerCommit` | `phase-transition.sh` → `worker-state-write.sh` → `worker_state_write` (tmp + `mv`), and `notify-complete.sh`: `worker_state_write … TERMINATED "${RESULT}:${DETAIL}"` |
| `WorkerBlock` / `WorkerUnblock` | permission dialog / `claude attach` approval |
| `Watch` | `watch.sh` `watch_one`: the `worker_state_read` at the top of the `while` loop with its `TERMINATED` check (state poll), then `case "$wstatus"` on the `backend_worker_status` result (verdict) |
| `Reread` + `WriteTerminated` | `watch.sh` `watch_one`. Blocked: in the `blocked)` branch, `worker_state_read`, then `worker_state_write … TERMINATED "blocked:…"`. Crashed: in the `worker_dead` block, `worker_state_read`, then `worker_state_write … TERMINATED "crashed:…"` |
| `Timeout` | `watch.sh` timeout → `orchestrator.md` TERM → grace → `health-check.sh` → `--force` |
| `Kill` / `Reap` | `cleanup-worktree.sh`. Kill: the `backend_stop_confirm` loop over the handle files, then `backend_kill_worker … \|\| true`. Reap: `git worktree remove --force` (skipped when `KEEP_WORKTREE` is `true`), then `rm -f` of `worker-${ISSUE_NUMBER}.state` |
| `Fixes` "a" | Not implemented: `worker_state_write` has no guard against a `TERMINATED` or missing state file. TLC showed that (a) is not needed on top of (b)+(c) |
| `Fixes` "b" (`BlockStop`) | Implemented (#703, ADR-0020 Amendment 1). `watch.sh` `watch_one`, the `blocked)` branch: `backend_stop_confirm "$issue" worker` runs before the `worker_state_read` and the `worker_state_write … TERMINATED "blocked:…"` |
| `Fixes` "c" (`AfterStop`) | Implemented (#703, ADR-0020 Amendment 1). `watch.sh` `watch_one`, the `blocked)` branch: a `backend_stop_confirm` result other than `stopped` writes no state and returns `error`. `cleanup-worktree.sh`: the `survived)` branch of `case "$_stop_result"` exits 1 before anything is removed. The `unverified)` branch warns and proceeds, which the model does not cover |

### Slice 3: human suspend (`Yield.tla`)

ADR-0023 retired the Orchestrator-initiated `Preempt` action and its
grace-and-stop path, which `Preemption.tla` modelled (#700, #704). `Yield.tla`
replaces it with the human yield: both issues are queued at start (no
arrivals), and a human may suspend a running Worker once per issue.
`SpawnFresh` and `Resume` are enabled as soon as a slot is free, even before
the Orchestrator has processed the completion that freed it, whereas
`orchestrator.md` (Queuing step 3) backfills after processing it. The model
therefore explores a superset of the real orderings: sound for safety, and
the liveness properties hold on the larger set.

| Action | Script / protocol |
|---|---|
| `Suspend` | `orchctl suspend` (`cmd_suspend`): writes `SUSPEND` to the signal file in READY / RUNNING / WAITING |
| `WorkerBoundary` | `phase-transition.sh` → `check-signal.sh`. On a signal: `notify-complete.sh cancelled` (lock released: the `*)` branch of `case "$RESULT"` calls `issue_lock_release`) |
| `WorkerFinish` | `notify-complete.sh merged`. No signal check, so a late SUSPEND stays in the signal file until cleanup |
| `SpawnFresh` / `Resume` | `spawn.sh`: slot guard (`active_worker_count` at or above `MAX_ORCH_CHILDREN` → `exit 2`), then the `issue_lock_acquire` call, for fresh and `--resume` alike (the #700 handover). Without the lock, the `issue_lock_update_pid` call fails and `trap rollback ERR` rolls back |
| `Resume` guard | `orchestrator.md` Auto-Resume: the queue first, the Suspended Issues List only when the queue is empty |
| `Resume` rollback branch | `orchestrator.md` Error Handling: a non-zero exit other than the listed exit 2 cases removes the issue from the list and escalates |
| `Complete` | `orchestrator.md` result dispatch: `merged` → cleanup; `cancelled` / SUSPEND → Suspended Issues List, no cleanup |
| `Finish` | `orchestrator.md` Queuing / Completion: the queue and the Suspended Issues List are empty and every Worker is terminal |

| Property | Kind | Witness (`Mutation`) |
|---|---|---|
| `WithinLimit` | invariant | `noSlotGuard` |
| `ResumeAfterQueue` | action property | `resumeFirst` |
| `SuspendedEventuallyResumes` | liveness | `noHandover` (#700) |
| `EveryIssueResolved` | liveness | `noSuspendedCheck` |

Probe invariants on a scratch copy of the fixed model were all refuted, so
these states are reachable: an issue suspended; an issue suspended while
another is queued; both issues suspended and later done; a suspended issue
resumed and merged; a late SUSPEND left after `merged`; the Orchestrator
finished.

## Findings and triage

Hypotheses A–J came from reading the code before modeling. #701 paths ②–④,
#703, and #704 were found by TLC alone.

| # | Finding | Verdict | Evidence | Issue |
|---|---|---|---|---|
| D | `--resume` after SUSPEND always rolls back: `cancelled` releases the lock, and `issue_lock_update_pid` then fails | **Bug** | bats repro; TLC liveness (`SuspendedEventuallyResumes`) | #700 |
| B / #701 ① | Stale-lock reclaim TOCTOU: two acquirers both succeed | **Bug** | bats repro (delay injection); TLC | #701 |
| #701 ② | `-f` passes, then `cat` reads `""`. An empty holder counts as dead, so the lock is stolen | **Bug** | TLC | #701 |
| #701 ③ | Live lock stolen during `>` truncate. No stale lock is needed | **Bug** (µs window) | TLC | #701 |
| #701 ④ | `echo > pid` fails but `issue_lock_acquire` returns 0 (errexit is off inside `if !`) | **Bug** | TLC; bash | #701 |
| #703 | Blocked session approved via `claude attach` overwrites `TERMINATED:blocked`. With a failed stop and `KEEP_WORKTREE`, it resurrects its state file and exceeds `MaxChildren` | **Bug** | TLC; agent-view docs | #703 |
| (slice 2) | In-flight state write lands after a forced cleanup whose stop failed (headless) | **Bug** (rare: needs stop failure and a ms window) | TLC | #703 (fixed by (c)) |
| J / #704 | Preemption victim that does not reach a phase boundary within 2 × grace is force-killed and silently dropped | **Bug** (likely the common case) | TLC | #704 |
| #702 | `orchestrator.md` recommends `run_in_background` while background tasks are disabled; env delivery unverified | **Doc / config inconsistency** | Code reading | #702 |
| I | Concurrent `git worktree add -b` from two sessions collides on `.git/config` lock | Real, noisy failure (rollback + exit 1). No duplication | bats repro | Recorded only |
| A | `spawn.sh` slot guard is check-then-act | **Unreachable** under the sequential-Orchestrator assumption | bats repro of the guard bypass | Depends on #702 |
| H | Rollback `rmdir LOG_DIR` removes a concurrent spawn's log dir | **Unreachable** (same assumption) | bats repro | Depends on #702 |
| E (crash) | `watch.sh` overwrites `merged` with `crashed` | **Unreachable**: `notify-complete.sh` writes before the session exits | TLC (holds) | — |
| F | Surviving Worker recreates its state file after cleanup | Reachable only through #703's paths | TLC | #703 |
| C | Empty `BACKEND_HANDLE` leaves the holder as `spawn.sh`'s `$$` | **Unreachable** today: the handle file is written at spawn; capture falls back to the short ID | Code reading | — |
| G | `spawn.sh` READY overwrites a Worker's RUNNING | **Modeling artifact** (ms window vs. LLM startup) | Code reading | — |

### Candidate fixes checked with TLC

These were candidates when the PoC ran. The #700, #701, and #703 rows are
now implemented. The #704 row was implemented and then retired with
preemption (ADR-0023).

| Issue | Candidate | Result |
|---|---|---|
| #700 | `--resume` acquires the lock if it is absent | `SuspendedEventuallyResumes` holds |
| #701 | Symlink lock + per-holder reap guard + re-read | `MutualExclusion` and `LockNamesOwner` hold (2 and 3 acquirers, with and without a stale lock). Removing the re-read or the guard brings back a violation |
| #703 | (b) stop before recording `TERMINATED:blocked` + (c) escalate when `claude stop` fails. Both are implemented (ADR-0020 Amendment 1). (a), a guard in `worker_state_write`, is not | All four properties hold. (a), (b), and (c) alone each fail. (a) fails on its own check-then-write race |
| #704 | (c)+(d): a victim still alive after the SUSPEND grace is stopped with its worktree kept and added to the Suspended list (no TERM, no `--force`); `cancelled` by TERM escalates (that branch is unreachable in the model, which sends no TERM under the fix) | All four properties hold, including a Worker passing a phase boundary between the re-check and the stop. Without the #700 fix, `SuspendedEventuallyResumes` fails |

## Method notes

**A passing check proves nothing until reachability is confirmed.** Two of
the PoC's "no error" results were wrong at first:

- `Preemption.tla` first gave each Worker run a single phase boundary. After
  the victim reached RUNNING, no signal could ever be consumed, so
  `SuspendedEventuallyResumes` held vacuously, even on the buggy model. A
  probe invariant (`NeverSuspended`) showed that `suspended` was unreachable.
- `WorkerLifecycle.cfg` reported no violation while Worker writes were a
  single atomic step. Splitting a write into check + commit exposed the
  resurrection path.

Two further practices were used and should become routine:

- **Probe invariants.** Before trusting a "holds" result, assert that each
  interesting state is *never* reached (for example `NeverEscalated` or
  `NeverBlockedRecorded`) and check that TLC refutes the assertion.
  For `PreemptionFix704`, these were refuted: `NeverStopped`
  (`opc # "stopping"`), `NeverStopRace`
  (`~(opc = "stopping" /\ sf[Victim] = "TERMINATED")`, the Worker passes a
  boundary between the re-check and the stop), and `NeverStoppedThenDone`
  (`~(stopped /\ ostat[Victim] = "done")`, with a probe-only history
  variable `stopped` set once a `stopping` state is left). Probes live in
  a scratch copy of the module, not in `spec/`.
- **Mutation checks.** Remove one element of a fix (the re-read, the guard)
  and check that the violation comes back. This shows the property can detect
  the failure at all.

**Read every trace before filing it.** One slice 2 counterexample came from
a modeling error: the timeout handler allowed a plain cleanup of a live
Worker. Reading the trace against `orchestrator.md` caught it.

## What TLC does not check

TLC checks the model, not the scripts. A change to the scripts that leaves
the spec untouched keeps TLC green. Model–code drift is the main cost of
keeping these specs. Ways to reduce it, from cheapest to strongest:

1. Run TLC when `spec/` changes (design regressions only).
2. Use a path filter: when one of the mapped scripts changes, warn that the
   spec may need an update.
3. Trace validation: record real state, lock, and signal transitions (from
   bats runs or `logs/worker-*.log`) and have TLC check that they are
   behaviors of the spec.
4. Turn counterexamples into bats repro tests (done here for D, B, A, H, and
   I as scratch scripts, not committed).

## CI

TLC runs in CI. See [ADR-0022](adr/0022-tlc-model-checking-in-ci.md) for the
decision and [`spec/tla/manifest.txt`](../spec/tla/manifest.txt) for the
expected result of every config. The PoC's earlier plan (holds-only configs
plus a mapped-script path filter) was replaced by that ADR.

## Out of scope / next slices

- Priority (nice) order within the queue, and more than two issues
- `/cron` and `/at` schedulers
- Backend differences beyond the `CanUnblock` abstraction
- Reviewer subagent flow

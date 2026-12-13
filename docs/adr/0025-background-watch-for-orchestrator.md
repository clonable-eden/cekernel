# ADR-0025: Orchestrator Waits on Workers via Monitor-Driven `watch.sh`

## Status

Accepted (Phase 2, #766 — see Amendment 1)

## Context

The Orchestrator waits on Workers with a **foreground** `watch.sh` call.
The Bash tool kills a foreground command after 600s, so `watch.sh`
self-limits each call to `CEKERNEL_WATCH_CHUNK_TIMEOUT` (540s) and returns
a `watching` sentinel; the Orchestrator re-invokes it (#630).

This has two costs:
- A Worker that runs for an hour costs about seven Orchestrator LLM turns
  that carry no information (#675).
- Waiting on several Workers in one call is slow. `watch.sh 4 5` returns
  only when every listed issue has a result, so an early finisher waits up
  to one chunk before its slot is backfilled.

The Orchestrator runs with `CLAUDE_CODE_DISABLE_BACKGROUND_TASKS=1`,
delivered via `--settings` (#558, #702). Per the
[env-vars docs](https://code.claude.com/docs/en/env-vars), the flag does
several things. It removes `run_in_background` from the Bash and subagent
tools. It also stops Claude Code from moving subagents, long MCP calls,
and timed-out shell commands to the background automatically. Three
guarantees rest on it:

- **The sequential-Orchestrator assumption in
  `docs/formal-verification.md`.** If it fails, Hypotheses A and H
  (concurrent `spawn.sh` in one session) become reachable.
- **The Reviewer subagent runs in the foreground (ADR-0021).** Without
  the flag, subagents start in the background by default.
- **No auto-detached wait.** That failure class is #558's.

A first draft of this ADR removed the flag and used `run_in_background`.
Review showed that this breaks all three guarantees, and that each would
need its own replacement: a spawn lock, a Reviewer foreground mechanism,
and handling for the background time limit. That draft was abandoned.

The same docs say that **"MCP tasks and the Monitor tool still run in the
background"** with the flag set. Probes on claude v2.1.346 (#675 issue
comments) checked whether that is enough. Each probe used a `--bg`
session in a foreign repo.

| Probe | Result |
|---|---|
| A `--bg` session with the flag in `--settings` env (as `spawn-orchestrator.sh` does) | `run_in_background` absent; **Monitor available** |
| Monitor on a script that prints one line after 90s, then the turn ends | The event **re-invoked the session** about 90s later |
| `claude agents --json` while the session waits on the Monitor | `status: busy`, `state: working`. `claude_bg_verdict` reads this as `alive` |
| (Earlier, without the flag) a background Bash task completing after a turn ended | Re-invoked the session, including after a ~10 minute wait |

The issue proposed a separate detached supervisor process
(`nohup` / launchd). That is unnecessary. `watch.sh` already polls the
state file (ADR-0020) and the backend verdict (ADR-0018) until a
terminal result. What was missing was a way to wake the Orchestrator
when it prints that result. A Monitor provides one: each stdout line is
an event.

## Decision

1. **Keep `CLAUDE_CODE_DISABLE_BACKGROUND_TASKS=1`.** The three
   guarantees above stay as they are. Nothing in `spawn.sh`, the
   Reviewer contract, or the formal model changes.
2. **The Orchestrator waits with one Monitor per Worker.**
   - After spawning issue N, it starts a Monitor with
     `timeout_ms: 1800000` and the command below, then ends its turn:

     ```bash
     source "<CEKERNEL_IPC_DIR>/env.sh" && verify-env.sh \
       && watch.sh --chunk 1500 N 2>>"<CEKERNEL_IPC_DIR>/logs/watch-N.stderr"
     ```

   - The command needs `env.sh` like every Bash call
     (`orchestrator.md` startup checklist). Without it, `watch.sh`
     resolves a fresh session ID, finds no state file, and returns
     `watching` forever without failing.
     - `verify-env.sh` prints nothing on success, so it adds no event.
     - On failure it exits 1 with no stdout.
   - `watch.sh`'s stderr is redirected to a log file, so its progress
     lines cannot become events. The docs say a Monitor feeds back
     "each output line" without saying whether stderr counts.
     `verify-env.sh`'s stderr is deliberately left unredirected: if
     stderr does produce events, a failed environment check wakes the
     Orchestrator, which is the wanted behavior.
   - `--chunk` is a new `watch.sh` flag (item 5). It replaces an
     environment-variable prefix, which an allow rule may not match.
     The permission docs say an allow rule "matches past only certain
     known-safe variables".
   - The chunk (25 min) is meant to end before the Monitor deadline,
     which the docs put at 30 minutes (unverified for `--bg`, see
     *Platform Constraints*). It is not a guarantee. `watch.sh` counts sleep time
     only, and slow `claude agents` calls stretch a chunk in wall-clock
     time.
   - **Waking:**
     - On a result line, the Orchestrator acts on the result.
     - On `watching`, it starts a new Monitor for that issue.
     - On a monitor-expiry notice, or on the Monitor ending without a
       result line, it first runs `verify-env.sh` in the foreground and
       stops on failure, as today. Otherwise it starts a new Monitor.
     - **Re-arming is capped.** After two consecutive endings without a
       result line for the same issue, the Orchestrator runs one
       foreground `watch.sh N` (the item 6 fallback) and acts on its
       output and exit code. This covers a failure that would repeat on
       every re-arm, such as `set -e` aborting, a denied permission, a
       failed redirect, or a SIGKILL. The foreground run surfaces its
       stderr, so the cause becomes visible instead of looping
       silently.
3. **One Monitor per Worker, not one per batch.** Each Worker's result
   wakes the Orchestrator on its own, so a slot is backfilled as soon as
   its Worker finishes.
4. **Only `watch.sh` runs under a Monitor.** Every other script and the
   Reviewer stay foreground; the flag enforces this for Bash and
   subagents.
   - What newly runs concurrently is a set of per-issue watches alongside
     the Orchestrator's foreground calls.
   - The Orchestrator acts on issue N only after N's watch has stopped,
     so a watch and a foreground action never target the same issue.
     "Stopped" has to include the case where the Monitor deadline kills
     the watch. `watch.sh` runs one child per issue (`watch_one &`). The
     docs say neither which signal the deadline sends nor whether it
     kills the process group. Item 5 therefore makes each child stop
     when its parent is gone, whatever the signal.
     - One gap remains. A command substitution already running inside a
       child (`backend_worker_status`, `backend_stop_confirm`) can
       finish after the parent dies. Each is a single bounded call.
       - Under TERM, the trap stops the child, so the late return never
         reaches a write.
       - Under SIGKILL, the child is still running. The liveness check
         therefore also runs right after each external call and right
         before each `worker_state_write`, so an orphaned child cannot
         overwrite a `TERMINATED` record. No trap runs, so `RESULT_DIR`
         is left behind.
   - Each watch writes only its own issue's files:
     - the state file (`TERMINATED` for `crashed` / `blocked`)
     - its `logs/worker-N.log` lines
     - `claude stop` of its own session via `backend_stop_confirm`
   - The count of active Workers that `spawn.sh` reads can only decrease
     while a watch runs. A stale read can only overcount, so the slot
     guard never admits more Workers than the limit.
   - `spawn.sh` itself still never runs concurrently, so Hypotheses A
     and H stay unreachable.
5. **`watch.sh` gets three small changes, all under TDD.**
   - A `--chunk <seconds>` flag that overrides
     `CEKERNEL_WATCH_CHUNK_TIMEOUT` for one call. A value that is not a
     positive integer is a usage error (exit 1).
   - A parent-liveness check at the top of each `watch_one` loop
     iteration, after each external call, and before each state write.
     - It asks `kill -0` about the parent PID, saved before the fork.
       `ps` then treats a zombie parent (SIGKILLed, not yet reaped) as
       gone. Where `ps` is missing or fails, only that zombie case is
       lost; the parent is never taken as gone by mistake (#763).
     - A child whose parent is gone exits without writing anything.
     - This works for any signal, SIGKILL included.
   - A TERM/INT/HUP trap. It stops the children, removes `RESULT_DIR`,
     and exits 128+signal (143 for TERM). Without the `exit`, the
     interrupted `wait` would fall through and print partial results.

   The state-file protocol, the verdict handling, and the result format
   do not change.
6. **`agents/orchestrator.md` gains `Monitor` in `tools`** and a
   procedure for waiting with it. The foreground chunk procedure stays
   as the fallback. It applies wherever Monitor is unavailable: the tool
   missing from the session, or bare mode, which is unverified.
7. **Rollout.**
   - **Phase 1** (items 1–6) merges only after dogfooding a real
     Orchestrator in a foreign repo via `--plugin-dir`, covering the
     unverified points below.
     - *Amended at merge (#675):* the dogfood ran an Orchestrator-
       configured `--bg` session, not a full Orchestrator with Workers.
       The dogfood environment could not reach a foreign GitHub repo. With the foreground
       procedure kept as the fallback, Phase 1 merged on that evidence.
       A full Orchestrator run moves to Phase 2. Results are under
       *Platform Constraints*.
   - The same PR updates `docs/claude-code-constraints.md` (Background
     Tasks) and `orchestrator.md` (Turn Lifetime), so docs and code
     agree.
   - **Phase 2** decides from real runs whether the foreground
     procedure can leave the default path.
     - *Decided (Amendment 1):* it has. The foreground procedure is the
       fallback only.

### UNIX Philosophy Alignment

> Rule of Parsimony: "Write a big program only when it is clear by demonstration that nothing else will do."

No new process, state file, or lock. `watch.sh` is reused as the event
source. Its only changes are a flag, a liveness check, and a cleanup
trap (item 5). The
rest is Orchestrator configuration and instructions.

> Rule of Economy: "Programmer time is expensive; conserve it in preference to machine time."

Here the expensive resource is LLM turns. A one-hour Worker goes from
about seven Orchestrator turns spent only on waiting to two or three.

> Rule of Composition: "Design programs to be connected with other programs."

`watch.sh` already emits one JSON line per result. The Monitor treats
each stdout line as an event, so the two connect with no adapter.

> Rule of Repair: "When you must fail, fail noisily and as soon as possible."

The flag, which turns the known stall classes into foreground behavior,
stays in place. If the Monitor deadline and its expiry notice behave as
documented (Phase 1 checks both), every wait has a bounded end with a
notice. The re-arm cap (item 2) turns a failure that repeats on every
re-arm into a visible foreground run.

### Platform Constraints

Observed on v2.1.346:

- **A Monitor event re-invokes a `--bg` session whose turn has ended.**
  This holds with `CLAUDE_CODE_DISABLE_BACKGROUND_TASKS=1` set.
- **The session is `busy/working` while it waits** (verdict `alive`), so
  `orchctl` and the scheduler do not mistake a waiting Orchestrator for
  a finished one.
- **Monitor stays available with the flag set.** This rests on the
  env-vars docs and on probe 3 in #675, which is the primary evidence if
  the docs' wording changes.

Phase 1 dogfood (2026-12-13, v2.1.346). The setup was a `--bg` session
in a foreign directory with `--plugin-dir`, the flag set through
`--settings`, and the item 2 command exactly as written. A fake Worker's
state file was driven by hand.

- **`timeout_ms: 1800000` was accepted** ("timeout 30m"). The Monitor
  was still running at 11 minutes, so the `-p` 10-minute cap did not
  apply.
- **The result line woke the session** about one second after the state
  file turned `TERMINATED`. The notice read `stream ended; event:
  {"issue":9001,"result":"merged",...}`.
- **`watch.sh`'s stderr stayed in the log file.** Only the result line
  reached the session.
- **The command ran without a permission prompt** under allow rules for
  `source`, `verify-env.sh` and `watch.sh`. A Monitor command follows
  the same rules as the Orchestrator's Bash calls.
- **A nested command (`$(...)`) raised a permission prompt** and left
  the session `blocked`. `orchestrator.md` forbids wrapping the Monitor
  command.
- **Monitor is available to `--agent cekernel:orchestrator` under
  `--plugin-dir` only when `tools` lists it** (checked with and without).

The Background Tasks section of `docs/claude-code-constraints.md` marks
these Evolving. They must be re-checked when the CLI changes how
Monitor or `--bg` sessions work.

Not yet verified (Phase 1 dogfood items):

- whether the full 30 minutes is honored under `--bg` (the dogfood
  showed only that 11 minutes is). If a cap below 25 minutes appears,
  the chunk drops below it (for example 540, today's foreground value).
  Wakes per hour then match today's, and only the backfill gain remains.
- the item 2 command in local (non-plugin) mode
- a `verify-env.sh` failure inside the Monitor waking the Orchestrator
- whether unredirected stderr lines become events (item 2 redirects
  `watch.sh`'s either way)
- which signal the deadline sends and whether it reaches the process
  group. Item 5's liveness check covers any signal, except for a single
  in-flight call.
- several Monitors delivering events close together *(settled by
  Amendment 1: S1)*
- an event arriving mid-turn, for example while the Reviewer subagent
  runs *(settled by Amendment 1: S1)*
- the monitor-expiry notice re-invoking the session
- behavior across a daemon restart *(partly settled by Amendment 1: S4 —
  on a transient daemon, a stop ends the session; a restart with a
  successor daemon and a non-transient daemon remain unverified)*
- a real Orchestrator model ending its turn rather than polling
  *(settled by Amendment 1: S1)*

## Alternatives Considered

### Alternative: Remove the flag and use `run_in_background`

This was the first draft of this ADR. A background Bash task does
re-invoke the session after it completes. But removing the flag:

- makes subagents (the Reviewer) background by default, breaking
  ADR-0021's blocking contract;
- lets a timed-out foreground `spawn.sh` be auto-detached, which
  reopens Hypotheses A and H. A spawn lock would have to cover the
  rollback path too;
- exposes the wait to the unattended-session background time limit,
  where `watch.sh` is killed without printing a result.

Each of these needs its own replacement. Rejected: it costs three new
guarantees to save one or two wakes per one-hour Worker compared with this decision.

### Alternative: Detached supervisor process + terminal state file (as proposed in #675)

This duplicates `watch.sh` and still needs a way to wake the
Orchestrator. It adds a process with its own lifecycle (orphaning,
cleanup, macOS/Linux differences). Rejected under the Rule of Parsimony.

### Alternative: One Monitor for all Workers

A single `watch.sh 4 5` keeps the "all issues return together"
semantics and so keeps the backfill latency. Per-Worker Monitors cost
one background task each, bounded by `CEKERNEL_MAX_ORCH_CHILDREN`. Rejected.

### Alternative: Keep the foreground chunk loop only

Zero risk, but it keeps the cost that #675 is about. It remains as the
fallback (item 6) rather than the default.

## Consequences

### Positive

- Wakes per one-hour Worker drop from about seven to two or three.
- Slots are backfilled as soon as a Worker finishes.
- Every guarantee that rests on the flag (sequential spawns, foreground
  Reviewer, no auto-detach) is kept unchanged.
- The state-file protocol (ADR-0020) and the backend verdict (ADR-0018)
  are unchanged. `watch.sh` keeps its result format, and gains only a
  flag and a cleanup trap.

### Negative

- **A lost event delays the Orchestrator by up to 30 minutes.**
  - If a Monitor event is dropped, the Orchestrator learns of the result
    only at the monitor's expiry notice. It then re-checks the issue by
    starting a new watch, which returns the terminal result at once.
  - If the expiry notice is also lost, the wait is unbounded. A stop of
    a transient daemon does not cause this: it ends the whole session
    (Amendment 1). A non-transient daemon is not verified.
  - Phase 2 decides from real runs whether an external watchdog is
    needed. It could be built on the cron/at scheduler from ADR-0016
    Phase 3. *Amendment 1: not now.*
- **Dependence on Evolving platform behavior.** Monitor re-invocation is
  an observation of v2.1.346, not a documented contract. The fallback in
  item 6 limits the cost of a change.
- **Concurrency inside one Orchestrator session becomes possible.** It is
  confined to per-issue watches (item 4). Any future script the
  Orchestrator runs under a Monitor must be checked against the same
  argument. The sequential-Orchestrator row of
  `docs/formal-verification.md` and the matching assumption comment in
  `spec/tla/WorkerLifecycle.tla` are updated to say that only `watch.sh`
  may run concurrently.

### Trade-offs

This gives up some of the possible saving: one wake per Worker would
need the flag removed. In return it keeps every guarantee the flag
provides. A wake every 25 minutes is cheap. A replacement for each
guarantee would not be: a spawn lock with stale reclaim, a Reviewer
foreground mechanism, and handling for silent kills at the time limit.

## Amendment 1: Phase 2 Results (2026-12-13, #766)

### Runs

A real Orchestrator ran in the foreign repo `clonable-eden/test-cekernel`
via `--plugin-dir`, at plugin `e6f518d`, claude v2.1.346, in auto mode
(#766 comment 7672442131). The S4 isolation ran separately in a cloud
container (#766 comment 7672551858).

| Scenario | Result |
|---|---|
| S1: two Workers in parallel | ✅ One Monitor per issue, with the item 2 command verbatim. The Orchestrator ended its turn after arming them: no `sleep`, `run_in_background`, `process-status.sh` or foreground `watch.sh`. Each result woke it alone. Two results 7s apart were both handled. A result that arrived while the Reviewer ran was handled after it. |
| S2: backfill at one slot | ✅ The queued issue was spawned 4s and armed 10s after the first result. The first `spawn-worker.sh` exit 2 was kept as queued, not treated as a failure. |
| S3: a 36-minute Worker | ✅ The chunk ended with `watching` at 1530s, before the 30-minute deadline. The Orchestrator re-armed once and resumed counting from 1533s. |
| S4: `claude daemon stop --keep-workers --any` mid-wait | ❌ About 60s later, the Orchestrator, its Worker and the Monitor were gone. No new daemon started. |

### Decision

1. **The Monitor procedure is the default; the foreground chunk loop is
   the fallback only.** S1–S3 meet the Phase 2 criterion. Status moves to
   Accepted.
2. **S4 is outside this ADR's scope, and no watchdog is added.**
   - Both observations used a transient daemon (started on demand by
     `claude --bg`). The isolation ran three `--bg` sessions under it: one
     waiting on a Monitor, one blocked on a permission prompt, and one
     idle. All three died 50–70s after the stop.
   - So what dies is the session, not the Monitor. A watchdog inside the
     session cannot survive this. A Monitor-free Orchestrator would not
     survive it either.
   - Recovery is external and already exists:
     - The dead tokens are `not-listed` in a later `claude agents --json`.
     - `orchctl gc` therefore records each Worker as
       `TERMINATED:…:crashed:detected-by-gc`.
     - It writes `orchestrator.reaped` and keeps the records that
       `orchctl resume` needs (ADR-0023 Decision 4).
   - The isolation did not exercise the issue lock or the worktree.
     - The lock holder is judged by the same token verdict
       (`issue-lock.sh`), so a `not-listed` holder's lock is reclaimed.
     - That happens only at the next `orchctl gc` (step 2) or the next
       acquire of that issue's lock (a spawn or resume). Until then the
       lock stays, which is why the S4 run cleaned it by hand.
     - The worktree is kept for resume, as by design.
   - The facts are in `docs/claude-code-constraints.md` (Background Agent
     Sessions).
3. **A slot is backfilled after the finished issue is handled.**
   - In S2 the Orchestrator backfilled before the Reviewer ran. That
     departs from `orchestrator.md`, and it would break a
     changes-requested verdict: `spawn-worker.sh --resume` is bound by
     the same slot limit, so the re-spawn would get exit 2. Nothing tells
     the Orchestrator what to do then.
   - Queuing step 3 now states the order: the Reviewer Phase and the
     action on its verdict come first, then the backfill.
   - The cost is one idle slot for the length of a review.

### Still not verified

- whether the 30-minute deadline is honored under `--bg`. Chunks always
  end first, so a normal run never reaches it.
- the monitor-expiry notice re-invoking the session
- the item 2 command in local (non-plugin) mode (S5)
- a `verify-env.sh` failure inside the Monitor waking the Orchestrator
- whether unredirected stderr lines become events
- which signal the deadline sends and whether it reaches the process
  group
- a daemon stop on a non-transient (installed) daemon, and why sessions
  end about 60s after the stop. The cause may be `--keep-workers` with a
  transient daemon, a fixed grace period, or the absence of a successor
  daemon. None of these would change Decision 2: whatever ends the
  session also ends anything running inside it.
- permission prompts outside auto mode
  - In the S4 isolation, under the same allow rules, the item 2 command
    ran without a prompt under a Monitor.
  - A foreground `source "<IPC>/env.sh" && … watch.sh N` raised
    "'source' evaluates arguments as shell code" and blocked the session.
  - The cause is not known. It matters for the re-arm cap's foreground
    run.

### Dogfood note

The harness blocks a standalone foreground `sleep 540` in a Worker. To
simulate a long Worker, loop on a bounded condition instead, for example
`timeout 540 bash -c 'until <check>; do sleep 30; done'`.

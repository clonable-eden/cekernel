# ADR-0025: Orchestrator Waits on Workers via Background `watch.sh`

## Status

Proposed

## Context

The Orchestrator waits on Workers with a **foreground** `watch.sh` call.
The Bash tool kills a foreground command after 600s, so `watch.sh`
self-limits each call to `CEKERNEL_WATCH_CHUNK_TIMEOUT` (540s) and returns
a `watching` sentinel; the Orchestrator re-invokes it (#630). A Worker
that runs for an hour costs about seven Orchestrator LLM turns that carry
no information (#675). Waiting on several Workers in one call adds a
second cost: `watch.sh 4 5` returns only when every listed issue has a
result, so an early finisher waits up to one chunk before its slot is
backfilled.

Background tasks were ruled out for the Orchestrator because of #558: in
`claude -p`, the harness could auto-detach a long foreground call, the
agent ended its turn expecting to be re-invoked, and the process died
with its watchers. ADR-0016 moved sessions to `claude --bg`, where turn
end no longer kills the process. But whether a background-task
completion re-invokes a session whose turn has ended stayed
**unverified**, so the Orchestrator kept
`CLAUDE_CODE_DISABLE_BACKGROUND_TASKS=1` (#702).

That flag does more than prevent stalls. The
[env-vars docs](https://code.claude.com/docs/en/env-vars) describe its
effects. It removes `run_in_background` from the Bash and subagent
tools. It also stops Claude Code from moving subagents, long MCP calls,
and timed-out shell commands to the background automatically. That
second effect underpins a modeling assumption in
`docs/formal-verification.md`: a single Orchestrator runs its scripts
sequentially. If that assumption fails, Hypotheses A (`spawn.sh` slot
guard is check-then-act) and H (rollback removes a concurrent spawn's
log dir) become reachable. Per the
[tools reference](https://code.claude.com/docs/en/tools-reference), a
foreground command is moved to the background only "when \[it\] reaches
its timeout without finishing" (default 120s, or the `timeout` the
model passes).

Probes on claude v2.1.346 (#675 issue comments) used a `--bg` session in
a foreign repo, with background tasks enabled and a single background
job:

| Probe | Result |
|---|---|
| A 90s background job, then the turn ends (`done · 1 shell still running`) | The completion re-invoked the session within 1s |
| A 600s background job started with an explicit `timeout: 120000`, then the turn ends | The explicit timeout was not applied. The job ran to completion and re-invoked the session within 1s, after about 10 minutes |
| `claude agents --json` while the session waits on its background job | `status: busy`, `state: working`. `claude_bg_verdict` reads this as `alive` |

The issue proposed a separate detached supervisor process
(`nohup` / launchd) that writes a terminal state file. `watch.sh`
already *is* that supervisor. It polls the state file (ADR-0020) and
the backend verdict (ADR-0018) until a terminal result. What was
missing was not a supervisor but a way to wake the Orchestrator when
it finishes. The probes show that the harness provides one.

## Decision

1. **The Orchestrator waits with one background `watch.sh` per Worker.**
   - After spawning issue N, it runs `watch.sh N` with
     `run_in_background: true` and a chunk large enough to cover the
     Worker's whole life, for example
     `CEKERNEL_WATCH_CHUNK_TIMEOUT=86400`. Then it ends its turn.
   - The completion notification re-invokes it, and it reads the task's
     output. The output is one JSON line, as today.
   - `watch.sh` does not change. Its loop budget is already the lesser
     of the chunk and the remaining Worker budget
     (`CEKERNEL_WORKER_TIMEOUT`, which `watch.sh` loads from the
     profile and the Orchestrator may not see). With a chunk at least
     that budget, the call returns once with a terminal result.
   - The procedure still handles `watching` (re-launch the background
     watch). That keeps it correct if the chunk ends up smaller than
     the effective Worker timeout. It also covers the case where the
     harness ends a long background command: the docs describe a
     background time limit in unattended sessions (v2.1.285+), which
     was not observed in the probes.
2. **One watch per Worker, not one per batch.** Each Worker's result
   wakes the Orchestrator on its own, so a slot is backfilled as soon as
   its Worker finishes.
3. **`watch.sh` is the only thing the Orchestrator runs in the
   background.**
   - `spawn.sh`, `cleanup-worktree.sh`, `send-signal.sh` and the
     Reviewer subagent stay foreground. `orchestrator.md` says so
     explicitly.
   - Background `watch.sh` calls run alongside these, but never on the
     same issue. The Orchestrator acts on issue N only after N's watch
     has returned. Each watch writes only its own issue's state file
     (`TERMINATED` for `crashed` / `blocked`). Concurrent watches on
     different issues therefore touch disjoint files.
   - The slot accounting that `spawn.sh` reads can change during a
     spawn, but only downward: a watch can mark a Worker `TERMINATED`,
     never start one. A concurrent watch can only make the guard more
     conservative. It cannot let an extra Worker through.
4. **`spawn.sh` serializes itself, so the sequential-Orchestrator
   assumption no longer carries Hypotheses A and H.**
   - With the flag gone, a foreground `spawn.sh` that hits its tool
     timeout would be moved to the background, and the next spawn could
     overlap it.
   - Phase 1 makes the slot check and the reservation one critical
     section, using a per-repository lock built on `mkdir`, which
     `issue-lock.sh` already uses as its reclaim guard.
   - The A and H findings were reproduced with bats but never committed
     (`docs/formal-verification.md`). Phase 1 adds them as regression
     tests (RED first).
   - `docs/formal-verification.md` replaces the assumption's basis
     (flag → lock). The TLA+ model is updated if the lock changes what
     `Spawn` does atomically (ADR-0022 drift check).
5. **`spawn-orchestrator.sh` stops setting
   `CLAUDE_CODE_DISABLE_BACKGROUND_TASKS=1`.**
   - Phase 1 makes this change in the same PR as items 1–4.
   - The same PR updates `docs/claude-code-constraints.md`
     (Background Tasks) and `orchestrator.md` (Turn Lifetime), so docs
     and code never disagree.
   - The Worker Stop guard (ADR-0019) applies only to Workers
     (`worker-stop-guard.sh`), so letting the Orchestrator end its turn
     while it waits does not conflict with it.
6. **The foreground chunk loop stays as the fallback.**
   `orchestrator.md` keeps the foreground procedure for sessions where
   `run_in_background` is unavailable. One example is a user's settings
   that disable background tasks.
7. **Rollout.**
   - **Phase 1** (items 1–6) merges only after dogfooding a real
     Orchestrator in a foreign repo via `--plugin-dir`. The dogfood must
     cover the unverified points under *Platform Constraints*:
     - two or more concurrent background watches
     - a completion arriving while the Reviewer subagent is running
     - the Orchestrator ending its turn instead of polling
   - **Phase 2** decides, from real runs, whether a watchdog for lost
     notifications is needed (see *Negative*). It also decides whether
     the foreground procedure can leave the default path.

### UNIX Philosophy Alignment

> Rule of Parsimony: "Write a big program only when it is clear by demonstration that nothing else will do."

No new supervisor process or state file. The existing `watch.sh`
becomes the background job. The only new code is the spawn lock in
item 4. It is needed because the flag no longer guarantees sequential
spawns.

> Rule of Economy: "Programmer time is expensive; conserve it in preference to machine time."

Here the expensive resource is LLM turns. A one-hour Worker goes from
about seven Orchestrator turns spent only on waiting to one.

> Rule of Repair: "When you must fail, fail noisily and as soon as possible."

The flag removed in item 5 guarded against an unverified stall and,
implicitly, against concurrent spawns. The second guarantee moves into
`spawn.sh` itself (item 4), where a lock fails visibly. The first is
replaced by an observed platform behavior. Its unverified edges are
listed below and become dogfood checks, not assumptions.

> Rule of Separation: "Separate policy from mechanism."

`watch.sh` (mechanism) is unchanged. How long to block and whether to
detach (policy) move to the caller's invocation.

### Platform Constraints

Observed on v2.1.346, with one background job and an idle session:

- **A background-task completion re-invokes a `--bg` session.** This is
  marked Evolving in `docs/claude-code-constraints.md`. It must be
  re-checked when the CLI changes how background tasks or `--bg`
  sessions work.
- **An explicit `timeout` on a background task was not applied.** The
  docs describe a separate background time limit in unattended sessions
  (v2.1.285+). It was not observed and is not relied on: the wait is
  bounded by `watch.sh`'s Worker timeout, and item 1 handles an early
  end.

Not yet verified (Phase 1 dogfood items):

- several background tasks completing while the session waits
- a completion arriving mid-turn, for example during the Reviewer
  subagent
- behavior across a daemon restart. If the restart drops the background
  task or its notification, the Orchestrator stalls.
- notification reliability beyond the two probes. The constraints doc
  records "known issues" with notifications in general.

## Alternatives Considered

### Alternative: Detached supervisor process + terminal state file (as proposed in #675)

A `nohup` / launchd process watches the Worker and writes a terminal
state file. This duplicates `watch.sh` and still needs a way to wake the
Orchestrator. That wake would itself be a background task waiting on
the file. It adds a process with its own lifecycle (orphaning, cleanup,
macOS/Linux differences) for no gain over running `watch.sh` itself in
the background. Rejected under the Rule of Parsimony.

### Alternative: Keep the flag and find a narrower switch

Keep the flag for its auto-backgrounding effect and enable only
`run_in_background`. The docs list no such switch: the flag is the only
one, and it removes `run_in_background` too. Rejected because it is not
available.

### Alternative: Longer chunks without background tasks

The foreground limit is 600s, so a chunk cannot grow beyond it.
Rejected because it cannot reach the goal.

### Alternative: One background `watch.sh` for all Workers

This keeps the "all issues return together" semantics and so keeps the
backfill latency. Per-Worker watches cost one background task each,
bounded by `CEKERNEL_MAX_PROCESSES`. Rejected.

## Consequences

### Positive

- Waiting no longer consumes Orchestrator turns: one wake per Worker
  result instead of one per 540s.
- Slots are backfilled as soon as a Worker finishes.
- The spawn slot guard becomes safe on its own instead of relying on a
  session setting, which also covers future callers.
- `watch.sh`, the state-file protocol (ADR-0020) and the backend verdict
  (ADR-0018) are unchanged.

### Negative

- **A lost notification is a silent stall, and nothing bounds it
  automatically.**
  - Today a stall surfaces within one chunk. After this change, a
    dropped notification (or a daemon restart that drops the task)
    leaves the Orchestrator waiting with no timer of its own.
  - How `claude agents` shows such a session was not observed. If it
    stays `busy` or `alive`, it looks healthy from outside and hides the
    stall.
  - The only trace is indirect: a Worker whose state file is
    `TERMINATED` but which the Orchestrator never cleans up. A human
    sees it with `orchctl`.
  - Phase 2 decides from real runs whether an unattended watchdog
    (ADR-0016 Phase 3, cron/at) is needed.
- **Dependence on Evolving platform behavior.** Re-invocation is an
  observation of v2.1.346, not a documented contract. A CLI change could
  break the wait. The fallback in item 6 limits the cost.
- **Concurrency inside one Orchestrator session becomes possible.**
  Item 3 confines it to per-issue watches, and item 4 makes `spawn.sh`
  safe against overlapping spawns. Any future script the Orchestrator
  runs in the background must be checked against the same assumption.
- **It reverses part of #558 / #702.** The env delivery work from #702
  (`--settings` env) stays valid. Only this flag's value changes.

### Trade-offs

This trades certainty for cost. The chunk loop is safe but spends LLM
turns on nothing. The background wait is cheap, but its correctness
rests on a platform behavior that has been observed, not guaranteed.
It also gives up a sequential-execution guarantee that the flag
provided implicitly.

The trade is accepted for four reasons:
- the behavior was observed directly on the current CLI;
- the guarantee the flag provided implicitly is replaced by an explicit
  lock;
- the unverified edges are dogfood gates for Phase 1;
- the foreground path remains as a fallback.

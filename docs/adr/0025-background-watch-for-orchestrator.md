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
`CLAUDE_CODE_DISABLE_BACKGROUND_TASKS=1` (#702). The reasoning was that a
known crash is better than a silent stall (Rule of Repair).

That question is now answered. Probes on claude v2.1.346 (#675 issue
comments) used a `--bg` session in a foreign repo with background tasks
enabled:

| Probe | Result |
|---|---|
| A 90s background job, then the turn ends (`done · 1 shell still running`) | The completion re-invoked the session within 1s |
| A 600s background job with `timeout: 120000`, then the turn ends | The timeout was **not** applied; the job ran to completion and re-invoked the session within 1s after ~10 minutes |
| `claude agents --json` while the session waits on its background job | `status: busy`, `state: working`. `claude_bg_verdict` reads this as `alive` |

The issue proposed a separate detached supervisor process
(`nohup` / launchd) that writes a terminal state file. `watch.sh`
already *is* that supervisor: it polls the state file (ADR-0020) and
the backend verdict (ADR-0018) until a terminal result. What was
missing was not a supervisor but a way to wake the Orchestrator when
it finishes, and the probes show the harness provides one.

## Decision

1. **The Orchestrator waits with one background `watch.sh` per Worker.**
   After spawning issue N, it runs
   `CEKERNEL_WATCH_CHUNK_TIMEOUT=<worker timeout> watch.sh N` with
   `run_in_background: true`, then ends its turn. The completion
   notification re-invokes it, and it reads the task's output (one JSON
   line, as today). Setting the chunk to the Worker timeout removes the
   `watching` sentinel without changing `watch.sh`: its loop budget is
   already the lesser of the chunk and the remaining Worker budget, so
   the call returns exactly once with a terminal result (`merged`,
   `ci-passed`, `failed`, `timeout`, `crashed`, `blocked`, `error`, ...).
2. **One watch per Worker, not one per batch.** Each Worker's result
   wakes the Orchestrator on its own, so a slot is backfilled as soon as
   its Worker finishes. The "early finisher waits up to one chunk" cost
   disappears.
3. **`spawn-orchestrator.sh` stops setting
   `CLAUDE_CODE_DISABLE_BACKGROUND_TASKS=1`.** The flag existed to turn
   an auto-detached wait into a crash instead of a silent stall. With
   re-invocation verified, an auto-detached wait is simply a background
   wait.
4. **The foreground chunk loop stays as the fallback.**
   `CEKERNEL_WATCH_CHUNK_TIMEOUT` keeps its meaning. `orchestrator.md`
   keeps the foreground procedure for the case where `run_in_background`
   is unavailable (for example, a user's settings disable background
   tasks).
5. **Rollout in two steps.**
   - **Phase 1**: implement items 1–4. Before merging, dogfood with a
     real Orchestrator in a foreign repo via `--plugin-dir`. This
     confirms that the Orchestrator model ends its turn instead of
     polling, and that plugin mode behaves the same.
   - **Phase 2**: record the result in `docs/claude-code-constraints.md`.
     Remove the chunk loop from the default procedure only after
     multi-hour waits have been observed in real runs.

### UNIX Philosophy Alignment

> Rule of Parsimony: "Write a big program only when it is clear by demonstration that nothing else will do."

No new supervisor process, state file, or script. The existing
`watch.sh` becomes the background job, and the change is configuration
plus Orchestrator instructions.

> Rule of Economy: "Programmer time is expensive; conserve it in preference to machine time."

Here the expensive resource is LLM turns. A one-hour Worker goes from
about seven Orchestrator turns spent only on waiting to one.

> Rule of Repair: "When you must fail, fail noisily and as soon as possible."

The flag removed in item 3 was a Rule-of-Repair measure against an
unverified failure. With the failure mode now observed not to occur,
keeping the flag would trade a measured cost (wasted turns) for an
unobserved risk. The remaining risk, a lost notification, is bounded
below.

> Rule of Separation: "Separate policy from mechanism."

`watch.sh` (mechanism) is unchanged. How long to block and whether to
detach (policy) move to the caller's invocation.

### Platform Constraints

- **Background-task completion re-invokes a `--bg` session** (verified
  v2.1.346, two probes). This is marked Evolving in
  `docs/claude-code-constraints.md`. The decision depends on it, and it
  must be re-checked when the CLI changes how background tasks or
  `--bg` sessions work.
- **`timeout` does not apply to background tasks** (v2.1.346). The wait
  is bounded by `watch.sh`'s own Worker timeout
  (`CEKERNEL_WORKER_TIMEOUT`, default 3600s), not by the harness.
- **Notification reliability is not established.** It was observed twice.
  `docs/claude-code-constraints.md` records "known issues" with
  notifications in general.

## Alternatives Considered

### Alternative: Detached supervisor process + terminal state file (as proposed in #675)

A `nohup` / launchd process watches the Worker and writes a terminal
state file. This duplicates `watch.sh` and still needs a way to wake the
Orchestrator. That wake would itself be a background task waiting on
the file. It adds a process with its own lifecycle (orphaning, cleanup,
macOS/Linux differences) for no gain over running `watch.sh` itself in
the background. Rejected under the Rule of Parsimony.

### Alternative: Longer chunks without background tasks

The foreground limit is 600s, so a chunk cannot grow beyond it. Shorter
polling intervals inside a chunk do not reduce turns either. Rejected:
this cannot reach the goal.

### Alternative: One background `watch.sh` for all Workers

This keeps today's "all issues return together" semantics and so keeps
the backfill latency. Per-Worker watches cost one background task each.
That is bounded by `CEKERNEL_MAX_PROCESSES`. Rejected.

## Consequences

### Positive

- Waiting no longer consumes Orchestrator turns: one wake per Worker
  result instead of one per 540s.
- Slots are backfilled as soon as a Worker finishes.
- `watch.sh`, the state-file protocol (ADR-0020) and the backend
  verdict (ADR-0018) are unchanged.

### Negative

- **A lost notification is a silent stall.** If the harness drops a
  completion notification, the Orchestrator never wakes. Today the
  failure surfaces within one chunk.
  - What bounds it: the Orchestrator stays `alive` in `claude agents`.
  - What exposes it: the Worker's state file reaches `TERMINATED`, and
    `orchctl` shows a finished Worker whose Orchestrator has not
    cleaned it up.
  - It is not detected automatically. Phase 2 must decide whether an
    unattended watchdog (ADR-0016 Phase 3, cron/at) is needed.
- **Dependence on Evolving platform behavior.** Re-invocation and the
  missing background timeout are observations of v2.1.346, not
  documented contracts. A CLI change could break the wait. The fallback
  in item 4 limits the cost of that.
- **It reverses part of #558 / #702.** The env delivery work from #702
  (`--settings` env) stays valid. Only this flag's value changes.

### Trade-offs

This trades certainty for cost. The chunk loop is safe but spends LLM
turns on nothing. The background wait is cheap, but its correctness
rests on a platform behavior that has been observed, not guaranteed.
The trade is accepted because the behavior was observed directly on the
current CLI, the foreground path remains as a fallback, and the
remaining failure (a lost notification) leaves visible traces rather
than corrupting state.

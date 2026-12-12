# ADR-0023: Retire automatic preemption; keep SUSPEND as a human-initiated yield

## Status

Proposed

Supersedes ADR-0008 Decision 3 (Preemption via SUSPEND) and amends
ADR-0008 Decision 4 (Auto-resume). Resolves #674; closes #732 as not
planned; makes #733 moot.

## Context

ADR-0008 Decision 3 lets the Orchestrator SUSPEND its lowest-priority
Worker "when a high-priority issue arrives and all Worker slots are
full". The motivating expectation (ADR-0008, *Alternative:
Work-conserving scheduler*) was: "If a user marks issue #42 as
`critical` and runs `/cekernel:orchestrate`, they expect it to start
soon."

Three findings show that the mechanism is unreachable in practice and
that the expectation is already met without it.

**1. Nothing ever "arrives" at a running Orchestrator** (#732). An
Orchestrator receives its issue list once, in its launch prompt
(`spawn-orchestrator.sh`), and spawns that list in priority order
(`orchestrator.md` *Queuing*). Within one list, the highest-priority
issues are spawned first, so the preemption precondition (an incoming
issue with a strictly lower nice value than a running Worker) never
holds. No channel delivers a new issue to a running Orchestrator: it
only wakes when `watch.sh` returns. The #704 field test had to inject
the "arrival" with a cross-session message, which is not a cekernel
interface. The real operation logs contain no preemption.

**2. A new `/orchestrate` already gives an urgent issue a free slot.**
The slot limit is per Orchestrator, not global. `spawn.sh` counts the
non-TERMINATED `worker-*.state` files in its own
`CEKERNEL_IPC_DIR` (one directory per `CEKERNEL_SESSION_ID`) against
`CEKERNEL_MAX_ORCH_CHILDREN` (default 5). Up to
`CEKERNEL_MAX_ORCHESTRATORS` (default 3) Orchestrators run
concurrently (`envs/README.md`). A critical issue handed to a new
`/orchestrate` therefore starts at once, in its own slot pool, without
displacing anyone. The cost is that total concurrency rises above one
Orchestrator's limit, bounded by `MAX_ORCHESTRATORS ×
MAX_ORCH_CHILDREN`.

**3. Even when triggered, preemption rarely does what it promises.**
- A Worker consumes SUSPEND only at phase boundaries. In the #704 field
  test the victim stayed in `phase0:plan` for about 10 minutes, so a
  120 s grace period cannot cover the common case. #712 replaced the
  resulting force-kill with a stop-and-keep-worktree path, so no work is
  lost. A preempted Worker is now effectively stopped and restarted, not
  suspended.
- In the same test, the urgent spawn after the stop was refused by the
  auto-mode permission classifier (#733), and the freed slot went back to
  the victim. The net effect was to stop the victim and resume it.

Making automatic preemption real would take three new parts: an arrival
channel (#732), a classifier-safe spawn path for arrived issues (#733),
and acceptance that most victims are stopped rather than suspended. That
work buys a benefit that finding 2 already provides.

**What stays in use.** `spawn-worker.sh --resume` also serves the
changes-requested review loop and crash recovery (`orchctl recover` →
`resume`), and both stay. `orchctl suspend` and `orchctl resume`, the
SUSPEND signal, checkpoints (`create-checkpoint.sh`) and the
interrupted-resume startup mode (`worker.md`) are general mechanisms. A
human can use them without any automatic policy.

**A latent conflict in Auto-Resume.** `orchestrator.md` *Queuing* step 3
backfills a freed slot "Suspended Issues List first", and a Worker
suspended by `orchctl suspend` lands on that list. A human-initiated
suspend is therefore resumed into the very slot it freed, so the suspend
does nothing while the Orchestrator runs. Under preemption, putting the
Suspended Issues List first was correct: the victim had been displaced
by something already running. Under a human yield, it is wrong.

## Decision

1. **Retire automatic preemption.** The Orchestrator never sends SUSPEND
   on its own. `orchestrator.md` drops the *Preemption* section, including
   the #712 stop-and-keep-worktree path. It also drops the preemption
   rows of its env table and of the `process-status.sh` usage policy.
   ADR-0008 Decision 3 becomes **Superseded by ADR-0023**.

2. **An urgent issue goes to a new Orchestrator.** The supported way to
   start a high-priority issue while one Orchestrator is busy is a new
   `/orchestrate`, which gets its own slots. No arrival channel is built
   (#732 is closed as not planned). Within one Orchestrator, priority keeps
   its meaning: the queue is still ordered by nice value (ADR-0008
   Decision 1).

3. **SUSPEND is a human-initiated yield.** `orchctl suspend <issue>` means
   "give this Worker's slot to the queue and resume it later". The
   Orchestrator:
   - does not clean up the worktree of a Worker that reports `cancelled` /
     `"SUSPEND signal received"`, and records it on the Suspended Issues
     List (unchanged);
   - backfills a freed slot from the **queue first** and the Suspended
     Issues List second, reversing ADR-0008 Decision 4 rule 3, so that a
     suspended issue resumes when the queue no longer needs its slot;
   - resumes with `spawn-worker.sh --resume` as before, so the worktree,
     checkpoint and interrupted-resume detection all still apply.

   A human who wants an issue stopped, not merely deferred, uses
   `orchctl term` or `kill`, as today. SUSPEND remains best-effort: it
   takes effect at the Worker's next phase boundary, which may be many
   minutes away.

4. **Unused configuration is deprecated, not removed.** Nothing reads
   `CEKERNEL_MIN_RUNTIME` once Decision 1 lands. It is marked deprecated
   in `envs/README.md`, and removing it is left to the next major version
   (Versioning: removing env vars is a breaking change).
   `CEKERNEL_TERM_GRACE_PERIOD` still governs the TERM escalation on
   timeout (ADR-0008 Decision 2).

5. **The formal model follows the scripts (ADR-0022 drift rule).**
   `spec/tla/Preemption.tla` models the Orchestrator-initiated `Preempt`
   action and its grace-and-stop path. The implementation re-scopes it to
   a human `Suspend` (an environment action with no Orchestrator stop
   path) plus the queue-first backfill. It keeps the #700 property
   `SuspendedEventuallyResumes` guarded, and keeps the `WithinLimit` and
   `EveryIssueResolved` properties. `docs/formal-verification.md` records
   the re-scope and keeps the #700/#704 findings as history.

### UNIX Philosophy Alignment

> Rule of Parsimony: "Write a big program only when it is clear by
> demonstration that nothing else will do."

Demonstration showed the opposite: a second Orchestrator already starts
an urgent issue immediately. Building an inbox, a classifier workaround
and a stop path to reproduce that outcome inside one Orchestrator is
exactly the large program this rule warns against.

> Rule of Simplicity: "Design for simplicity; add complexity only where
> you must."

The Orchestrator is an LLM following a prompt (ADR-0008 already rejected
a multi-level feedback queue on these grounds). Removing a multi-step
conditional procedure that the agent never executes in practice removes
prompt surface that can be misapplied.

> Rule of Separation: "Separate policy from mechanism."

The mechanisms (SUSPEND signal, checkpoint, `--resume`, `orchctl`) stay.
Only the automatic policy that fires them goes, and the policy for when
to yield moves to the human, who has the context the Orchestrator lacks.

> Rule of Least Surprise: "In interface design, always do the least
> surprising thing."

`orchctl suspend` today is undone immediately by Auto-Resume, which is
surprising. After Decision 3 it does what its name says: the issue steps
aside for queued work and comes back later.

### Platform Constraints

- **Turn-based execution.** An Orchestrator only acts between turns, and
  with background tasks disabled (#558, #702) its turns end when
  `watch.sh` returns. Mid-run arrival would need a new wake-up source in
  `watch.sh`. Retiring preemption avoids depending on one.
- **Auto-mode permission classifier.** #733 showed that the classifier
  can refuse an Orchestrator-initiated spawn of an issue that is not in
  its launch prompt. A new `/orchestrate` passes the issue through the
  launch prompt, the path the classifier already accepts.
- **Phase-boundary signal checks.** Workers poll for signals only at
  phase boundaries (`worker.md`). This makes any SUSPEND slow, which is
  acceptable for a human yield but not for an automatic preemption that
  must free a slot within a grace period.

## Alternatives Considered

### Alternative: Build the arrival channel and keep automatic preemption (#732)

Add a per-session inbox (`orchctl enqueue <issue> --priority`). Make
`watch.sh` return on an inbox write, have the Orchestrator run the
preemption rules on each return, and make the arrived-issue spawn
classifier-safe (#733).

Rejected. This adds a new IPC channel, a new `watch.sh` wake-up
condition, prompt rules and permission work. In the common case the
result is still a stopped and restarted victim (finding 3). A new
`/orchestrate` delivers the same user-visible outcome today (Rule of
Parsimony). If a global concurrency cap is ever required, so that a
second Orchestrator is not acceptable, this alternative should be
revisited together with that cap.

### Alternative: Remove SUSPEND and checkpoints entirely (#674 option c)

Delete the SUSPEND signal, `create-checkpoint.sh`, the checkpoint branch
of `worker.md` and `orchctl suspend`/`resume`.

Rejected. These mechanisms are small, unit-tested
(`checkpoint-file.bats`, `send-signal.bats`, `check-signal.bats`) and
give the human a yield that `term`/`kill` do not. Removing them would
also touch the interrupted-resume path that `--resume` shares with crash
recovery. The cost of keeping them is low once no automatic policy
depends on their timing.

### Alternative: Keep preemption, document it as best-effort (#674 option b)

Leave the procedure in `orchestrator.md` and note that it rarely fires.

Rejected. The procedure would stay unreachable (finding 1) while it
still costs prompt surface and model maintenance (`Preemption.tla`). It
would also keep the Auto-Resume ordering that defeats `orchctl suspend`.

## Consequences

### Positive

- `orchestrator.md` loses its largest conditional procedure and the
  stop-path edge cases that came with it (#704, #712).
- `orchctl suspend` becomes meaningful while an Orchestrator runs.
- #733 has no remaining trigger: the Orchestrator never spawns an issue
  that was absent from its launch prompt.
- Priority keeps its documented meaning within one Orchestrator's queue.

### Negative

- Total concurrency can exceed one Orchestrator's limit when an urgent
  issue is started with a new `/orchestrate`. It remains bounded by
  `MAX_ORCHESTRATORS × MAX_ORCH_CHILDREN`, and each Orchestrator has its
  own context and cost.
- An urgent issue no longer pushes lower-priority work aside
  automatically. A human who wants that pairs `orchctl suspend` with a
  new `/orchestrate`.
- `CEKERNEL_MIN_RUNTIME` lingers as a deprecated, unread variable until
  the next major version.

### Trade-offs

Global resource fairness (one pool of slots, shared by priority) is
traded for a design with no unreachable code paths. The workload this
project targets (a few Orchestrators with 3–6 Workers each) does not
need a global scheduler. If it ever does, the right response is a
global cap plus the arrival channel, decided together and from
demonstrated need, rather than a per-Orchestrator preemption rule that
never fires.

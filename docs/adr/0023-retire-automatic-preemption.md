# ADR-0023: Retire automatic preemption; keep SUSPEND as a human-initiated yield

## Status

Proposed

Supersedes ADR-0008 Decision 3 (Preemption via SUSPEND) and amends
ADR-0008 Decision 4 (Auto-resume: backfill order and termination).
Resolves #674; closes #732 as not planned; makes #733 moot.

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
displacing anyone, as long as fewer than `MAX_ORCHESTRATORS`
Orchestrators are running. That limit is a soft one: only the skills
enforce it, through the LLM procedure in
`skills/references/orchestrator-launch.md` Step C. At the limit,
`/orchestrate` offers to wait or cancel, and `/dispatch` defers the
issue. No script reads `CEKERNEL_MAX_ORCHESTRATORS`. The cost is that
total concurrency rises above one Orchestrator's limit. That total is
bounded by `MAX_ORCHESTRATORS × MAX_ORCH_CHILDREN` only as far as the
skills enforce the Orchestrator limit.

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
`resume`), and both stay. The SUSPEND signal (`orchctl suspend`),
checkpoints (`create-checkpoint.sh`) and the interrupted-resume startup
mode (`worker.md`) are general mechanisms that do not depend on an
automatic policy.

**The human resume path is broken.** A Worker that consumes SUSPEND
checkpoints and runs `notify-complete.sh <issue> cancelled "SUSPEND
signal received"` (`worker.md`). That records `TERMINATED` with detail
`cancelled:SUSPEND signal received` (`notify-complete.sh`). `orchctl
resume` accepts only `SUSPENDED`, or `TERMINATED` with a `crashed*`
detail. No script ever writes `SUSPENDED`: the state exists only in the
`worker-state.sh` vocabulary. So `orchctl resume` on a Worker that a
human suspended always fails with `cannot resume ... in state
TERMINATED`. Only an Orchestrator that still holds the issue on its
in-memory Suspended Issues List can resume it today.

**A latent conflict in Auto-Resume.** `orchestrator.md` *Queuing* step 3
backfills a freed slot "Suspended Issues List first", and a Worker
suspended by `orchctl suspend` lands on that list. A human-initiated
suspend is therefore resumed into the very slot it freed, so the suspend
does nothing while the Orchestrator runs. The exception is another
suspended issue with a lower nice value, which would be resumed instead.
Under preemption, putting the Suspended Issues List first was correct:
the victim had been displaced by something already running. Under a
human yield, it is wrong.

**A latent gap in termination.** *Queuing* step 4 repeats "until the
queue is empty and all Workers are terminal". A suspended Worker is
`TERMINATED` (`cancelled`), so read literally, an Orchestrator may
finish while issues remain on its Suspended Issues List.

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

3. **SUSPEND is a human-initiated yield.** `orchctl suspend <issue>`
   means "give this Worker's slot to the queued issues of the same
   Orchestrator, and resume it afterwards". The freed slot stays with
   the suspending Orchestrator: slots are per Orchestrator, so it cannot
   go to another one. The Orchestrator:
   - does not clean up the worktree of a Worker that reports `cancelled` /
     `"SUSPEND signal received"`, and records it on the Suspended Issues
     List (unchanged);
   - backfills a freed slot from the **queue first, regardless of nice
     value**, and from the Suspended Issues List (lowest nice first) only
     when the queue is empty.
     A suspended `critical` issue therefore waits behind a queued `low`
     one: the human has asked it to step aside. This changes the backfill
     order of ADR-0008 Decision 4 rules 1–3, not only rule 3;
   - terminates only when the queue **and the Suspended Issues List** are
     both empty and all Workers are terminal (*Queuing* step 4 gains the
     second condition);
   - resumes with `spawn-worker.sh --resume` as before, so the worktree,
     checkpoint and interrupted-resume detection all still apply.

   If the queue is already empty, the suspended issue is resumed into the
   slot it freed. In that case a suspend amounts to a restart at the next
   phase boundary with a fresh context. This is accepted as specified
   behavior, not treated as an error.

   A human who wants an issue stopped, not merely deferred, uses
   `orchctl term` or `kill`, as today. SUSPEND remains best-effort: it
   takes effect at the Worker's next phase boundary, which may be many
   minutes away.

4. **`orchctl resume` accepts a suspended Worker, but only once its
   Orchestrator is gone.** While the Orchestrator that suspended the
   Worker is alive, the issue belongs to that Orchestrator's Suspended
   Issues List, and Decision 3 guarantees that it will be resumed before
   the Orchestrator finishes. A human resume at that point would compete
   with the Orchestrator:
   - the `READY` state written by `orchctl resume` occupies one of the
     Orchestrator's slots (`spawn.sh` counts every non-`TERMINATED` state);
   - a Worker started from the printed command joins that slot pool
     without being watched or reviewed by the Orchestrator;
   - the Orchestrator's own later `--resume` then fails on the issue lock
     with exit 2, which it cannot tell apart from a full slot pool, so the
     issue never leaves its List and the Orchestrator cannot finish.

   Therefore, for `TERMINATED` with a detail starting with
   `cancelled:SUSPEND`:
   - if the owning Orchestrator session is alive, `orchctl resume` refuses
     with a message that the Orchestrator will resume the issue. "Alive"
     means any verdict other than verifiably dead: the session token in
     `orchestrator.claude-session-id` is judged with
     `claude_bg_token_verdict`, as `orchctl gc` already does (ADR-0018).
     `query-failed`, `unknown-value` and `stale-blocked` all count as
     alive. Unlike gc, no triple guard is applied to `stale-blocked`,
     because a wrong refusal is recoverable and a double resume is not;
   - if the owning Orchestrator is verifiably dead (`done`, `stopped`,
     `not-listed`, or no token), `orchctl resume` sets `READY` and prints
     the `spawn-worker.sh --resume` command, as it does for `crashed*`.

   This is the human path after an Orchestrator crash or kill. Under
   Decision 3 it is the only way an Orchestrator can end with issues still
   suspended.

   **`orchctl gc` keeps the records this path needs.** Today, gc's orphan
   sweep deletes every `worker-*` file of a `TERMINATED` Worker, and it
   deletes a dead Orchestrator's whole session directory. After one gc
   run, `orchctl resume` therefore reports `no worker found`, even though
   the worktree and checkpoint survive. That is exactly the situation in
   which a human runs gc (`orchestrator.md`: a finished Orchestrator's
   session is reaped later by `orchctl gc`).

   So gc's orphan sweep (step 4) keeps the record of a `TERMINATED` Worker whose detail starts with `cancelled:SUSPEND` or
   `crashed`, while its worktree may still exist. It does so by
   registering the issue in step 4's active-issues list, the same pattern
   step 3 uses to protect live Reviewers, so its `worker-N.*`, handle,
   pane, payload and log files are treated as active. The record is
   released only when gc can show that the worktree is gone:
   - step 5 reclaims the worktree (its PR merged or closed) and removes
     the record with it, as `cleanup-worktree.sh` already does; or
   - the record's session belongs to the repository gc runs in (the
     `{repo}-` prefix of the session ID), and no
     `.worktrees/issue/{N}-*` exists there.

   When gc cannot decide, the record stays. That covers a session of
   another repository, and gc run outside a git repository. This follows
   ADR-0018's rule of not reaping on doubt. The retention applies to the
   orphan sweep only: an explicit `cleanup-worktree.sh`, including
   `CEKERNEL_KEEP_WORKTREE=true`, removes the record as it does today.
   The `crashed*` records get the same treatment. This closes the
   existing hole in the `orchctl recover` → `resume` path, where the
   "permanent crash evidence" was protected only within the gc run that
   created it.

   **A reaped session is marked.** When step 3 reaps a dead Orchestrator's
   session metadata, it writes `orchestrator.reaped` with the verdict and
   the time. `orchctl resume` then judges the owning Orchestrator as
   follows:
   - token present → `claude_bg_token_verdict`, as above;
   - no token, `orchestrator.reaped` present → dead;
   - only a legacy `orchestrator.pid` → dead, as gc already treats it;
   - neither → refuse, explaining that the Orchestrator's state is
     unknown. This happens when a spawn succeeded but its token could
     not be captured, so the Orchestrator may well be running.

   Decision 4 is a script change to `orchctl resume` and `orchctl gc`,
   done with TDD in the implementation. The tests switch the Orchestrator
   session between alive and dead with the mock `claude` shim. They check
   that `orchctl resume` still succeeds after `orchctl gc` has run, with
   the Orchestrator alive and with it dead. They also check that gc keeps
   a record of another repository, and every record when run outside a
   git repository. The never-written `SUSPENDED` state is left as is;
   removing it from the state vocabulary is a separate change.

5. **Unused configuration is deprecated, not removed.** Nothing reads
   `CEKERNEL_MIN_RUNTIME` once Decision 1 lands. It is marked deprecated
   in `envs/README.md`, and removing it is left to the next major version
   (Versioning: removing env vars is a breaking change).
   `CEKERNEL_TERM_GRACE_PERIOD` still governs the TERM escalation on
   timeout (ADR-0008 Decision 2).

6. **The formal model follows the scripts (ADR-0022 drift rule).**
   `spec/tla/Preemption.tla` models the Orchestrator-initiated `Preempt`
   action and its grace-and-stop path, both of which Decision 1 removes.
   The implementation replaces it with a module for the human yield:
   - `Suspend` is an environment action, bounded to at most one suspend
     per issue, so that `EveryIssueResolved` is not refuted by endless
     suspend/resume cycles. There is no Orchestrator stop path.
   - Backfill is guarded: `Resume` is enabled only when no issue is
     queued. A safety property states this order, with a mutation
     witness that resumes first.
   - `SuspendedEventuallyResumes` (#700) and `EveryIssueResolved` keep
     same-module witnesses. They are mutations that drop the #700 lock
     handover and the new termination condition, respectively. The old
     `SuspendedEventuallyResumes` witness (`Preemption.cfg`) already came
     from the missing #700 handover, so its replacement is the same fault
     in the new module. The old `EveryIssueResolved` witness
     (`PreemptionFix700.cfg`) came from the retired TERM/`--force` path
     and is replaced by the termination-condition mutation. `WithinLimit`
     keeps an equivalent of its slot-guard mutation witness
     (`PreemptionFix704NoSlotGuard.cfg`).
   - The `Preemption*.cfg` configs and their manifest lines are removed,
     with the reason "modelled behavior retired by ADR-0023".
     `docs/formal-verification.md` keeps the #700/#704 findings as
     history and maps the new module to the scripts.

   The witnesses above are the intended ones. The implementation must
   confirm with TLC that each mutation actually violates its property.
   If one does not, the property is listed as `unguarded` with the
   reason, rather than kept with a vacuous witness.

7. **ADR-0008 is annotated.** ADR-0008 Decision 3 is marked *Superseded
   by ADR-0023*, and Decision 4 is marked *Amended by ADR-0023* (the
   backfill order of rules 1–3 and the termination condition).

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

`orchctl suspend` today is undone immediately by Auto-Resume, and
`orchctl resume` rejects the Worker it suspended. Both are surprising.
After Decisions 3 and 4, a suspended issue steps aside for its
Orchestrator's queued issues and comes back afterwards, and a human can
resume it with the command named `resume`. When the queue is empty
there is nothing to step aside for, and the suspend is documented as a
restart.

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

Rejected. The signal and checkpoint helpers are small and unit-tested
(`checkpoint-file.bats`, `send-signal.bats`, `check-signal.bats`). With
the `orchctl resume` fix (Decision 4), they give the human a yield that
`term`/`kill` do not. Removing them would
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
- `orchctl suspend` becomes meaningful while an Orchestrator has queued
  issues, and `orchctl resume` works on a suspended Worker once its
  Orchestrator has ended, including after `orchctl gc`.
- `orchctl gc` no longer erases the record of a suspended or crashed
  Worker whose worktree is still there. This fixes the existing hole in
  `orchctl recover` → `resume`.
- An Orchestrator no longer finishes with suspended issues left behind.
- #733 has no remaining trigger: the Orchestrator never spawns an issue
  that was absent from its launch prompt.
- Priority keeps its documented meaning within one Orchestrator's queue.

### Negative

- Total concurrency can exceed one Orchestrator's limit when an urgent
  issue is started with a new `/orchestrate`. It is bounded by
  `MAX_ORCHESTRATORS × MAX_ORCH_CHILDREN` only as far as the skills
  enforce the Orchestrator limit, and each Orchestrator has its own
  context and cost.
- A Worker that a human resumes after its Orchestrator died has no
  Orchestrator watching it or running its review. This is the same
  limitation as the existing `crashed*` recovery path.
- `orchctl resume` on a suspended issue is refused while its
  Orchestrator is alive, including when the liveness query fails. The
  human then waits for the Orchestrator, or stops it first.
- `orchctl gc` keeps small session remnants (records only) for as long
  as their worktrees may exist. The scope of gc's sweep grows by one
  rule, which needs its own tests. A record that belongs to another
  repository stays until gc runs in that repository. When the same issue
  has records in several sessions, `orchctl resume` needs `--session`
  to pick one; the `orchctl` skill documents this together with the
  retention rule.
- A suspended high-priority issue waits behind queued low-priority ones
  (queue first, regardless of nice). This follows from treating a
  suspend as an explicit request to step aside.
- An urgent issue no longer pushes lower-priority work aside
  automatically. Suspending a Worker of a busy Orchestrator does not
  help a new one, because the freed slot belongs to the suspending
  Orchestrator.
- When `MAX_ORCHESTRATORS` Orchestrators are already running, the
  supported urgent path is blocked. `/orchestrate` asks the human to wait
  or cancel, and `/dispatch` defers the issue. The urgent issue may then
  wait until an existing Orchestrator finishes, possibly for hours,
  unless the human raises the limit or stops an Orchestrator. The limit
  is enforced only by the skills' LLM procedure, not by a script.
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

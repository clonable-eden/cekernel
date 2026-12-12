# ADR-0022: TLC model checking in CI

## Status

Accepted. Implemented in #723 (runner, manifest, workflow) and #724
(mutation witnesses, which close the coverage gaps listed below).

## Context

The TLA+ PoC (#699, [`docs/formal-verification.md`](../formal-verification.md))
added ten TLC configs under [`spec/tla/`](../../spec/tla/). They model the
issue lock, the Worker lifecycle and preemption. The PoC found #701, #703 and
#704, which bats scenario tests had not reached.

The PoC deferred CI ("CI decision: no-go for now, conditional go later").
Most configs reproduced open bugs, so a CI job would always be red. The
conditions it set are now met. The fixes for #700, #701, #703 and #704 are
on `main`, and the configs that model them hold.

The configs fall into two groups:

| Group | Configs | Expected TLC result |
|---|---|---|
| **Holds**: the fixed design | `IssueLockFixed`, `IssueLockFixedStale`, `WorkerLifecycleFixed`, `PreemptionFix704` | exit 0 |
| **Witness**: the pre-fix design, which reproduces a bug | `IssueLock`, `IssueLockStale`, `WorkerLifecycle`, `WorkerLifecycleAttach`, `Preemption`, `PreemptionFix700` | exit 12 (invariant violated) or 13 (temporal property violated) |

Exit codes were verified with TLC 2.19 (the pinned jar): `IssueLock` → 12,
`Preemption` → 13, `IssueLockFixed` and `PreemptionFix704` → 0. Every config
finishes in seconds (at most 4,683 distinct states).

Without automation, the specs can rot without anyone noticing. Someone edits
a module and breaks a fix property, or makes a property vacuous, and nothing
reports it until the next manual TLC run. The PoC's method notes record two
"holds" results that were wrong at first. One was vacuous: the property
could not be violated because the bad state was unreachable. The other hid
a race behind a too-coarse atomic step. A witness can catch the first kind
of error, but not the second (see Consequences).

A witness only guards a property if it runs the **same module** and the
**same property** as the holds config. Today that coverage has gaps:

| Module | Property in a holds config | Same-module witness that violates it |
|---|---|---|
| `IssueLockFixed` | `MutualExclusion`, `LockNamesOwner` | none (`IssueLock` is a separate module) |
| `WorkerLifecycle` | `NoResurrection` | `WorkerLifecycle`, `WorkerLifecycleAttach` |
| `WorkerLifecycle` | `WithinLimit` | none today (TLC stops at the first violation, `NoResurrection`). Checked alone, `WorkerLifecycle` and `WorkerLifecycleAttach` violate it |
| `WorkerLifecycle` | `TerminatedIsFinal`, `ResultPreserved` | none today (same reason). Checked alone, `WorkerLifecycleAttach` violates them |
| `Preemption` | `SuspendedEventuallyResumes` | `Preemption` only (`PreemptionFix700` includes the #700 fix and satisfies it) |
| `Preemption` | `EveryIssueResolved` | `Preemption`, `PreemptionFix700`. With both liveness properties in one config, TLC does not report which one fails |
| `Preemption` | `WithinLimit` | none |

So the `WorkerLifecycle` gaps close by splitting configs per property. A
new model constant (a mutation) is needed only for `IssueLockFixed`'s two
properties and `Preemption`'s `WithinLimit`. These per-property results were
checked with TLC 2.19 and `-workers 1`.

`TypeOK` is excluded: it is a type invariant, not a design property.

Adding TLC to CI is a new kind of verification. CLAUDE.md
[Testing](../../CLAUDE.md#testing) limits tests to the behavior of
executable scripts. A TLA+ module is not an executable script, but TLC
executes it. This ADR records that exception and where it stops.

## Decision

Run TLC in CI on every config, and compare each result with an expectation
recorded as data.

1. **Expectation manifest.** A plain-text file in `spec/tla/` lists one line
   per config: module, config and expected exit code (`0`, `12` or `13`).
   For an expected exit 12, the line also names the invariant that must be
   violated. TLC prints `Invariant <Name> is violated.`, so the check can
   tell the intended violation from an unrelated one. TLC runs with
   `-workers 1`, so that the first reported violation does not depend on
   the search order of parallel workers. An expected exit 13 for an
   action property (`[][A]_vars`) also names it: TLC prints
   `Action property <Name> is violated.` Only a liveness violation is
   reported without a name.
2. **Runner script.** A small script reads the manifest, runs TLC for each
   line, and compares exit code and invariant name. It prints one line per
   config and exits non-zero on any mismatch. It is an executable script, so
   it gets a bats test with a `java` PATH shim (ADR-0017). The test checks the
   comparison logic, not TLC.
3. **Witness configs stay in CI, one property each.** A witness that stops
   violating means the model lost its power to detect the bug. That is the
   vacuity failure the PoC hit, and it is caught here as a CI failure.
   The guard is per (module, property). The target is that every design
   property checked by a holds config has a same-module witness that
   violates it. To get there:
   - A witness config checks exactly one property (plus `TypeOK`). This
     avoids "TLC stops at the first violation". It also makes an exit 13
     unambiguous, because only one temporal property is checked.
   - Where no pre-fix behavior violates a property, the witness disables one
     element of the fix through a model constant. This is a mutation check,
     like the PoC's #701 checks (remove the re-read or the guard). It is
     recorded as a config instead of a scratch run.
   - A property with no witness yet is listed in the manifest as
     unguarded. That makes the gap visible, not silent.
4. **Workflow.** A separate workflow (`tla.yml`) runs when `spec/tla/**`,
   the runner, or the workflow itself changes. It follows the pattern in
   `cekernel-tests.yml`: a `changes` job with paths-filter, the check job,
   and an always-run status job for a ruleset required check. Java 21 (the
   version the PoC used) is the JDK preinstalled on the GitHub-hosted
   runner image (`JAVA_HOME_21_X64`). The job fails if it is missing. This
   adds no third-party action. (#723 changed this from `actions/setup-java`,
   which would add an action to `actions.lock` for no gain.) The jar is downloaded
   from the pinned tlaplus release and verified against its sha256 before
   use. Registering the status job as a required check is a repository
   setting, and is part of the implementation.
5. **Model–code drift is handled in review.** When a script in the
   spec ↔ script mapping (`docs/formal-verification.md`) changes, the
   reviewer checks whether the spec needs an update. That is one line in
   CLAUDE.md's Review section. CI does not run TLC on script-only changes,
   because the result could not change.
6. **The testing rule's exception is narrow.** TLC runs on `spec/tla/` only.
   This decision does not allow content assertions on `*.md` or other
   non-executable files.
7. **`docs/formal-verification.md` points here.** Its "CI decision" section
   planned holds-only configs with option 1+2. When this ADR is accepted,
   that section is replaced by a link to this ADR.

### UNIX Philosophy Alignment

> Rule of Representation: "Fold knowledge into data so program logic can be stupid and robust."

The expected result of each config is data in the manifest. It is not
encoded in workflow YAML or in the runner. Adding a config, or moving a
witness to "holds" after a fix, is a one-line data change.

> Rule of Repair: "When you must fail, fail noisily and as soon as possible."

Today a broken or vacuous spec stays silent until someone runs TLC by hand.
With this change it fails the PR that broke it.

> Rule of Modularity: "Write simple parts connected by clean interfaces."

TLC gets its own workflow and its own required check. A spec failure is
never mistaken for a bats failure. The bats job does not need Java.

> Rule of Silence: "When a program has nothing surprising to say, it should say nothing."

This is why drift detection (point 5) is not a CI warning. A warning on
every PR that touches a mapped script would fire mostly when the spec
needs no change. Readers would learn to ignore it.

### Platform Constraints

No Claude Code platform constraints apply. The change is GitHub Actions
only and is not part of the distributed plugin runtime, so the plugin-mode
feasibility check (CLAUDE.md, Design Decisions) does not apply.

## Alternatives Considered

### Alternative: Run only the "holds" configs

This is simpler: every config expects exit 0. But it drops the vacuity
guard. An edit that makes `SuspendedEventuallyResumes` hold trivially
would stay green, and that is the failure mode the PoC actually hit.
Rejected.

### Alternative: Delete the witness configs now that the bugs are fixed

This means less to maintain. But the witnesses are the only evidence that
each property can detect its bug. Without them, a "holds" result cannot be
told apart from a vacuous one. Rejected.

### Alternative: Add TLC as a step in `cekernel-tests.yml`

This means one workflow fewer. But it couples two failure domains and
installs Java for every bats run. It also widens the bats job's path
filter. Rejected (Rule of Modularity).

### Alternative: Warn in CI when a mapped script changes without a spec change

This is option 2 in `docs/formal-verification.md`. It automates the drift
reminder, but most of its warnings would be false positives (Rule of
Silence). Deferred. Revisit it, or go further with trace validation
(option 3), when a postmortem first finds a failure caused by model–code
drift that review missed.

## Consequences

### Positive

- Spec regressions and vacuous properties fail the PR that introduced them.
- Each config's expected result is in one place, readable without running TLC.
- The PoC's specs become maintained artifacts and stop being a snapshot.

### Negative

- CI depends on the runner image shipping JDK 21. If an image update drops
  it, the TLC job fails noisily at its first step.
- CI gains a Java/TLC dependency and a jar download from GitHub Releases.
  The download is pinned by sha256, so a changed or yanked asset fails
  noisily.
- TLC does not name a violated liveness property (exit 13, `Temporal
  properties were violated.`). Point 3's one-property witnesses make this
  unambiguous, at the cost of more config files.
- Witnesses guard against vacuity only. An abstraction that hides a race
  (for example a too-coarse atomic step, as in the PoC's `WorkerLifecycle`
  case) passes both holds and witness configs. Only modeling review catches
  that.
- Until the witness gaps in the Context table are filled, some holds results
  are not guarded. The manifest lists those properties as unguarded.
  (Closed by #724: no property is unguarded.)
- TLC still checks the model, not the scripts. Drift is caught only in
  review (point 5).

### Trade-offs

Witness configs mean that a deliberate spec change can require updating
the manifest. That friction is intended. Changing what a model can detect
should be an explicit, reviewed edit. The narrow exception to the testing
rule costs some purity. It is accepted because TLC executes the spec, so
CI checks the spec's behavior, not its text.

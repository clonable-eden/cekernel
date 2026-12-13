# ADR-0024: Detect duplicate ADR numbers in CI instead of reserving them

## Status

Proposed

Resolves #598.

## Context

ADR numbers are allocated by hand: the author runs
`ls docs/adr/*.md | sort -V | tail -1` and takes the next number
(CLAUDE.md *ADRs*, `/unix-architect adr` Phase 6a). The "next number" is
a shared resource with no arbiter. Two authors working in parallel, such
as Workers in separate worktrees or a supervising session, read the same
directory state and take the same number.

This has already happened. On 2026-07-07 two ADR-0018s were created:
#533 (stop hook) and #593 (platform contracts). Each branch was
consistent on its own, and the collision became visible only after both
reached `main`. It was repaired by renaming the stop-hook ADR to 0019. This
is the allocation version of the boundary problem in ADR-0018: a
cross-boundary assumption that nobody owns.

ADR authors do not share a filesystem. They may run in worktrees of one
clone, in separate local clones, or in separate cloud sessions. The only
point every ADR passes through is a pull request into `main`, and CI
runs there.

Collisions are rare: one in 23 ADRs, with a human and a few Workers.

## Decision

Keep the allocation procedure unchanged (`ls | sort -V`, increment).
Add a CI check that fails when two ADRs share a number.

- `scripts/ci/check-adr-numbers.sh [adr-dir]` lists `NNNN-*.md` in
  `docs/adr/`. It prints nothing and exits 0 when every number is
  unique. Otherwise it writes `duplicate ADR number NNNN: <file>` to
  stderr for every file that holds a duplicated number, and exits 1.
- `cekernel-tests.yml` runs it in the `test` job after `bats`. The job
  already runs when `docs/**` or `scripts/**` change, and its result
  feeds the required `cekernel tests` status check.
- On a pull request, GitHub checks out the PR merged into the current
  `main`. A PR that adds `0024-*.md` after another `0024-*.md` has
  landed therefore fails. The fix is to rename the later ADR to the next
  free number and update its references.

### UNIX Philosophy Alignment

> Rule of Repair: "When you must fail, fail noisily and as soon as
> possible."

The collision cannot be prevented cheaply across clones, but it can be
caught at the first point where both ADRs meet: the merge into `main`.
The check names the number and the files, so the repair is obvious.

> Rule of Simplicity: "Design for simplicity; add complexity only where
> you must."

The check is a short script and one workflow step. Authors keep the
procedure they already know, and no new state or protocol is added.

> Rule of Silence: "When a program has nothing surprising to say, it
> should say nothing."

A clean directory produces no output.

### Platform Constraints

ADR authors may be Workers in worktrees, local sessions, or cloud
sessions with their own clones. No local mechanism (lock file, ref,
temp file) is visible to all of them. This is why the check sits at
the pull request, the one place they share.

## Alternatives Considered

### Alternative: Reserve the number atomically

Reserve the number before writing the ADR, for example with
`git update-ref refs/adr/NNNN HEAD ""`, which fails if the ref exists.
This is atomic within one clone, so it covers worktrees of the same
repository. It does not cover separate clones or cloud sessions: a
local reservation is invisible to them. Reserving through a remote ref
(`git push origin <sha>:refs/adr/NNNN`) would reach every clone. But it
adds a network protocol, abandoned reservations that must be collected,
and a step every author must remember. That is a lot of machinery for a
collision seen once in 23 ADRs (Rule of Simplicity, Rule of Parsimony).

### Alternative: Name ADRs by date and slug

Name ADRs as `YYYY-MM-DD-<slug>.md`, which makes collisions structurally
impossible. Every existing reference ("ADR-0018", file links in docs,
skills, agents and test comments) would need rewriting, and the short
"ADR-NNNN" handle that issues and reviews use would be lost. The cost is
far larger than the rare collision it removes (Rule of Economy).

## Consequences

### Positive

- Through an ordinary PR, a duplicate number cannot reach `main`. The
  `main` ruleset requires `cekernel tests` with
  `strict_required_status_checks_policy: true`, so the later of two
  colliding PRs must be brought up to date first. Its CI then reruns on
  the merge ref and fails.
- The check works for every kind of author (worktree, clone, cloud
  session), since it does not depend on where the ADR was written.
- The allocation procedure in CLAUDE.md and `/unix-architect` does not
  change.

### Negative

- The collision itself is not prevented. The later PR must rename its
  ADR and fix references to it.
- Two paths skip that gate: a merge by the ruleset's bypass actor (the
  admin role, `bypass_mode: always`) and a direct push. In both cases
  the duplicate lands on `main`, the check fails on the `push` to
  `main`, and the repair happens there.

### Trade-offs

Prevention would need a shared reservation service across clones.
Detection needs only the CI that every change already passes. Given how
rare collisions are, a cheap repair after detection is a better trade
than paying for prevention on every ADR.

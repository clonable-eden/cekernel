----------------------------- MODULE Preemption -----------------------------
(***************************************************************************)
(* Slice 3 of the TLA+ PoC (#699): signals, preemption and auto-resume.   *)
(*                                                                         *)
(* Issue 1 is running; issue 2 (higher priority) arrives later with all   *)
(* slots full, so the Orchestrator preempts issue 1 (orchestrator.md      *)
(* "Preemption") and resumes it once a slot frees ("Auto-Resume").        *)
(*                                                                         *)
(* Modeled                                                                 *)
(*  send-signal.sh       one signal file per issue, overwritten            *)
(*  phase-transition.sh  check-signal + state write at a phase boundary    *)
(*  notify-complete.sh   TERMINATED:<result>; releases the issue lock for  *)
(*                       merged and cancelled                              *)
(*  spawn.sh             fresh: acquire lock; --resume: no acquire, and   *)
(*                       issue_lock_update_pid fails without a lock ->    *)
(*                       rollback (#700). Fix700 = resume acquires it.     *)
(*  Orchestrator         SUSPEND -> grace -> health-check -> TERM ->       *)
(*                       grace -> cleanup --force. Grace is wall-clock:    *)
(*                       it races freely with the Worker's next phase      *)
(*                       boundary (minutes), so either may come first.     *)
(*                                                                         *)
(*  Fix704               victim still alive after the SUSPEND grace:      *)
(*                       re-check (process-status.sh), then               *)
(*                       KEEP_WORKTREE cleanup: stop + free the slot,     *)
(*                       keep worktree, add to the Suspended list. No     *)
(*                       TERM, no --force. The re-check and the stop are  *)
(*                       separate steps (the Worker may pass a boundary   *)
(*                       in between). cancelled+TERM escalates. A stop    *)
(*                       that fails is #703's (WorkerLifecycleFixed).     *)
(*                                                                         *)
(* Under-specified protocol steps (the LLM may do either):                 *)
(*  - "cancelled" with TERM detail: SUSPEND handling, or terminal          *)
(*  - after a failed --resume: retry, or escalate                          *)
(*                                                                         *)
(* Out of scope: crash/blocked (slice 2), lock races (slice 1), Reviewer. *)
(***************************************************************************)
EXTENDS Naturals, FiniteSets

CONSTANTS
    MaxChildren,    \* CEKERNEL_MAX_ORCH_CHILDREN
    Phases,         \* phase boundaries per Worker run (implement, PR, CI)
    Fix700,         \* TRUE: spawn.sh --resume acquires the lock if absent
    Fix704,         \* TRUE: keep a victim that did not suspend in time
    Mutation        \* "none", or "noSlotGuard": spawn.sh skips the
                    \* CEKERNEL_MAX_ORCH_CHILDREN check (ADR-0022 witness)

ASSUME Mutation \in {"none", "noSlotGuard"}

Issues == {1, 2}
Victim == 1
Urgent == 2

VARIABLES
    sf,         \* state file: "absent" | "READY" | "RUNNING" | "TERMINATED"
    res,        \* result in a TERMINATED record: none|merged|susp|term
    ws,         \* Worker process: none | alive | exited
    wph,        \* Worker: phase boundaries passed in this run (0..Phases)
    wdone,      \* Worker has run notify-complete.sh
    sig,        \* signal file: none | SUSPEND | TERM
    lock,       \* issue lock held
    arrived,    \* the issue has been handed to the Orchestrator
    ostat,      \* Orchestrator view: queued|running|suspended|done|
                \*                    escalated|cancelled
    preempted,  \* at most one preemption per scheduling cycle
    opc         \* Orchestrator: idle | graceS | graceT | stopping

vars == <<sf, res, ws, wph, wdone, sig, lock, arrived, ostat, preempted, opc>>

TypeOK ==
    /\ sf \in [Issues -> {"absent", "READY", "RUNNING", "TERMINATED"}]
    /\ res \in [Issues -> {"none", "merged", "susp", "term"}]
    /\ ws \in [Issues -> {"none", "alive", "exited"}]
    /\ wph \in [Issues -> 0..Phases]
    /\ wdone \in [Issues -> BOOLEAN]
    /\ sig \in [Issues -> {"none", "SUSPEND", "TERM"}]
    /\ lock \in [Issues -> BOOLEAN]
    /\ arrived \in [Issues -> BOOLEAN]
    /\ ostat \in [Issues -> {"queued", "running", "suspended", "done",
                             "escalated", "cancelled"}]
    /\ preempted \in BOOLEAN
    /\ opc \in {"idle", "graceS", "graceT", "stopping"}

Active == {i \in Issues : sf[i] \in {"READY", "RUNNING"}}

Init ==
    /\ sf = [i \in Issues |-> "absent"]
    /\ res = [i \in Issues |-> "none"]
    /\ ws = [i \in Issues |-> "none"]
    /\ wph = [i \in Issues |-> 0]
    /\ wdone = [i \in Issues |-> FALSE]
    /\ sig = [i \in Issues |-> "none"]
    /\ lock = [i \in Issues |-> FALSE]
    /\ arrived = [i \in Issues |-> i = Victim]
    /\ ostat = [i \in Issues |-> "queued"]
    /\ preempted = FALSE
    /\ opc = "idle"

-----------------------------------------------------------------------------
(* Environment                                                             *)

ArriveUrgent ==
    /\ ~arrived[Urgent]
    /\ arrived' = [arrived EXCEPT ![Urgent] = TRUE]
    /\ UNCHANGED <<sf, res, ws, wph, wdone, sig, lock, ostat, preempted, opc>>

-----------------------------------------------------------------------------
(* Worker                                                                  *)

\* phase-transition.sh: a pending signal wins over the state write.
\* On SUSPEND: checkpoint + notify cancelled; on TERM: notify cancelled.
\* notify-complete.sh releases the lock for "cancelled".
WorkerBoundary(i) ==
    /\ ws[i] = "alive" /\ ~wdone[i] /\ wph[i] < Phases
    /\ IF sig[i] = "none"
         THEN /\ sf' = [sf EXCEPT ![i] = "RUNNING"]
              /\ wph' = [wph EXCEPT ![i] = @ + 1]
              /\ UNCHANGED <<res, sig, lock, wdone>>
         ELSE /\ sf' = [sf EXCEPT ![i] = "TERMINATED"]
              /\ res' = [res EXCEPT ![i] =
                          IF sig[i] = "SUSPEND" THEN "susp" ELSE "term"]
              /\ sig' = [sig EXCEPT ![i] = "none"]
              /\ lock' = [lock EXCEPT ![i] = FALSE]
              /\ wdone' = [wdone EXCEPT ![i] = TRUE]
              /\ UNCHANGED wph
    /\ UNCHANGED <<ws, arrived, ostat, preempted, opc>>

\* Last step: notify-complete.sh merged (no signal check here).
WorkerFinish(i) ==
    /\ ws[i] = "alive" /\ ~wdone[i] /\ wph[i] = Phases
    /\ sf' = [sf EXCEPT ![i] = "TERMINATED"]
    /\ res' = [res EXCEPT ![i] = "merged"]
    /\ lock' = [lock EXCEPT ![i] = FALSE]
    /\ wdone' = [wdone EXCEPT ![i] = TRUE]
    /\ UNCHANGED <<ws, wph, sig, arrived, ostat, preempted, opc>>

WorkerExit(i) ==
    /\ ws[i] = "alive" /\ wdone[i]
    /\ ws' = [ws EXCEPT ![i] = "exited"]
    /\ UNCHANGED <<sf, res, wph, wdone, sig, lock, arrived, ostat, preempted, opc>>

-----------------------------------------------------------------------------
(* Orchestrator                                                            *)

Idle == opc = "idle"

\* Higher priority first: the urgent issue, once arrived and queued,
\* is served before anything else (queued or suspended).
UrgentWaiting == arrived[Urgent] /\ ostat[Urgent] = "queued"
MayServe(i) == i = Urgent \/ ~UrgentWaiting

StartWorker(i) ==
    /\ sf' = [sf EXCEPT ![i] = "READY"]
    /\ res' = [res EXCEPT ![i] = "none"]
    /\ ws' = [ws EXCEPT ![i] = "alive"]
    /\ wph' = [wph EXCEPT ![i] = 0]
    /\ wdone' = [wdone EXCEPT ![i] = FALSE]
    /\ lock' = [lock EXCEPT ![i] = TRUE]
    /\ ostat' = [ostat EXCEPT ![i] = "running"]

\* spawn.sh slot guard: exit 2 at the limit.
SlotFree == Mutation = "noSlotGuard" \/ Cardinality(Active) < MaxChildren

\* spawn-worker.sh <issue>
SpawnFresh(i) ==
    /\ Idle /\ arrived[i] /\ ostat[i] = "queued" /\ MayServe(i)
    /\ SlotFree
    /\ ~lock[i]
    /\ StartWorker(i)
    /\ UNCHANGED <<sig, arrived, preempted, opc>>

\* spawn-worker.sh --resume <issue>
Resume(i) ==
    /\ Idle /\ ostat[i] = "suspended" /\ MayServe(i)
    /\ SlotFree
    /\ IF lock[i] \/ Fix700
         THEN /\ StartWorker(i)
              /\ UNCHANGED <<sig, arrived, preempted, opc>>
         ELSE \* update_pid fails -> trap rollback: state file removed.
              /\ sf' = [sf EXCEPT ![i] = "absent"]
              /\ \/ UNCHANGED ostat                                \* retry
                 \/ ostat' = [ostat EXCEPT ![i] = "escalated"]     \* give up
              /\ UNCHANGED <<res, ws, wph, wdone, sig, lock, arrived, preempted, opc>>

\* cleanup-worktree.sh (normal): state and signal files removed.
Cleanup(i) ==
    /\ sf' = [sf EXCEPT ![i] = "absent"]
    /\ sig' = [sig EXCEPT ![i] = "none"]

\* watch.sh returned the TERMINATED record; dispatch on the result.
Complete(i) ==
    /\ Idle /\ ostat[i] = "running" /\ sf[i] = "TERMINATED"
    /\ CASE res[i] = "merged" ->
              /\ Cleanup(i) /\ ostat' = [ostat EXCEPT ![i] = "done"]
         [] res[i] = "susp" ->     \* do NOT clean up a suspended Worker
              /\ ostat' = [ostat EXCEPT ![i] = "suspended"]
              /\ UNCHANGED <<sf, sig>>
         [] res[i] = "term" /\ Fix704 ->   \* "Cancelled by TERM": escalate.
                                           \* Unreachable here: Fix704 sends
                                           \* no TERM. Kept as the procedure.
              /\ ostat' = [ostat EXCEPT ![i] = "escalated"]
              /\ UNCHANGED <<sf, sig>>
         [] res[i] = "term" /\ ~Fix704 ->  \* under-specified before #704
              \/ /\ ostat' = [ostat EXCEPT ![i] = "suspended"]
                 /\ UNCHANGED <<sf, sig>>
              \/ /\ Cleanup(i) /\ ostat' = [ostat EXCEPT ![i] = "cancelled"]
    /\ UNCHANGED <<res, ws, wph, wdone, lock, arrived, preempted, opc>>

\* All rules hold: slots full, urgent waiting, victim RUNNING, once.
Preempt ==
    /\ Idle /\ ~preempted /\ UrgentWaiting
    /\ Cardinality(Active) >= MaxChildren
    /\ ostat[Victim] = "running" /\ sf[Victim] = "RUNNING"
    /\ sig' = [sig EXCEPT ![Victim] = "SUSPEND"]
    /\ preempted' = TRUE
    /\ opc' = "graceS"
    /\ UNCHANGED <<sf, res, ws, wph, wdone, lock, arrived, ostat>>

\* health-check.sh: a Worker that already notified is about to exit.
StillWorking(i) == ws[i] = "alive" /\ ~wdone[i]

\* sleep grace; health-check (+ process-status.sh re-check); still alive ->
\* before #704: send-signal TERM; Fix704: go stop it, keeping the worktree.
GraceAfterSuspend ==
    /\ opc = "graceS"
    /\ IF StillWorking(Victim)
         THEN IF Fix704
                THEN /\ opc' = "stopping"
                     /\ UNCHANGED sig
                ELSE /\ sig' = [sig EXCEPT ![Victim] = "TERM"]   \* overwrites
                     /\ opc' = "graceT"
         ELSE /\ opc' = "idle"
              /\ UNCHANGED sig
    /\ UNCHANGED <<sf, res, ws, wph, wdone, lock, arrived, ostat, preempted>>

\* sleep grace; still alive -> cleanup-worktree.sh --force (kills it).
\* What becomes of the victim issue afterwards is not specified.
GraceAfterTerm ==
    /\ opc = "graceT"
    /\ IF StillWorking(Victim)
         THEN /\ ws' = [ws EXCEPT ![Victim] = "exited"]
              /\ Cleanup(Victim)
              /\ ostat' = [ostat EXCEPT ![Victim] = "cancelled"]
         ELSE UNCHANGED <<ws, sf, sig, ostat>>
    /\ opc' = "idle"
    /\ UNCHANGED <<res, wph, wdone, lock, arrived, preempted>>

\* Fix704: CEKERNEL_KEEP_WORKTREE=true cleanup-worktree.sh <victim>.
\* Stops the session (confirmed, #703), removes the state and signal files
\* (slot freed), keeps the worktree and the lock file (its holder is now
\* dead; --resume reclaims it). The victim joins the Suspended list and is
\* no longer watched. Runs whatever the Worker did since the re-check,
\* even if it reached merged (ci-passed) in that window: the victim is
\* still marked suspended, and its next run restarts at wph = 0. The real
\* Worker would continue from the existing PR (interrupted resume); the
\* abstraction only adds work, so liveness conclusions are unaffected.
StopVictim ==
    /\ opc = "stopping"
    /\ ws' = [ws EXCEPT ![Victim] = "exited"]
    /\ Cleanup(Victim)
    /\ ostat' = [ostat EXCEPT ![Victim] = "suspended"]
    /\ opc' = "idle"
    /\ UNCHANGED <<res, wph, wdone, lock, arrived, preempted>>

-----------------------------------------------------------------------------

Worker(i) == WorkerBoundary(i) \/ WorkerFinish(i) \/ WorkerExit(i)

Orchestrator ==
    \/ \E i \in Issues : SpawnFresh(i) \/ Resume(i) \/ Complete(i)
    \/ Preempt \/ GraceAfterSuspend \/ GraceAfterTerm \/ StopVictim

Next == ArriveUrgent \/ Orchestrator \/ \E i \in Issues : Worker(i)

Fairness ==
    /\ WF_vars(ArriveUrgent)
    /\ WF_vars(Orchestrator)
    /\ \A i \in Issues : WF_vars(Worker(i))

Spec == Init /\ [][Next]_vars /\ Fairness

-----------------------------------------------------------------------------
(* Properties                                                              *)

WithinLimit == Cardinality(Active) <= MaxChildren

\* #700: a suspended issue eventually runs again.
SuspendedEventuallyResumes ==
    \A i \in Issues : (ostat[i] = "suspended") ~> (ostat[i] = "running")

\* Every issue ends merged, or visibly escalated to a human.
\* "cancelled" by preemption is a silent loss, not a resolution.
EveryIssueResolved ==
    <>[](\A i \in Issues : ostat[i] \in {"done", "escalated"})

=============================================================================

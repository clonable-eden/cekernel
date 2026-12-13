------------------------------- MODULE Yield -------------------------------
(***************************************************************************)
(* Slice 3 of the TLA+ PoC (#699), after ADR-0023: SUSPEND as a           *)
(* human-initiated yield, backfill order, and termination.                *)
(*                                                                         *)
(* Both issues are queued when the Orchestrator starts (no arrivals,      *)
(* orchestrator.md "Queuing"). A human may suspend a running Worker       *)
(* (orchctl suspend), at most once per issue. The Orchestrator keeps the  *)
(* suspended issue on its Suspended Issues List, backfills the freed slot *)
(* from the queue first, resumes from the list only when the queue is     *)
(* empty, and finishes only when the queue and the list are both empty    *)
(* and every Worker is terminal.                                           *)
(*                                                                         *)
(* Modeled                                                                 *)
(*  orchctl suspend      SUSPEND written to the signal file of a Worker   *)
(*                       in READY / RUNNING (WAITING folds into RUNNING)  *)
(*  phase-transition.sh  check-signal + state write at a phase boundary    *)
(*  notify-complete.sh   TERMINATED:<result>; releases the issue lock for  *)
(*                       merged and cancelled                              *)
(*  spawn.sh             slot guard (exit 2), then the issue lock for     *)
(*                       fresh spawns and --resume alike (#700: resume    *)
(*                       acquires the lock that cancelled released).      *)
(*                       Without the lock, issue_lock_update_pid fails    *)
(*                       and the ERR trap rolls back.                      *)
(*  Orchestrator         watch.sh result dispatch, Suspend / Auto-Resume / *)
(*                       Completion of orchestrator.md                     *)
(*                                                                         *)
(* Bounding Suspend to once per issue keeps EveryIssueResolved from being *)
(* refuted by endless suspend/resume cycles, which a human could cause    *)
(* but which are not a defect of the protocol.                            *)
(*                                                                         *)
(* Out of scope: crash/blocked (slice 2), lock races (slice 1), Reviewer, *)
(* TERM on timeout (slice 2).                                              *)
(***************************************************************************)
EXTENDS Naturals, FiniteSets

CONSTANTS
    MaxChildren,    \* CEKERNEL_MAX_ORCH_CHILDREN
    Phases,         \* phase boundaries per Worker run (implement, PR, CI)
    Mutation        \* "none", or one fix element disabled (ADR-0022
                    \* witness):
                    \*   "noSlotGuard"      spawn.sh skips the slot check
                    \*   "noHandover"       spawn.sh --resume does not
                    \*                      acquire the lock (#700)
                    \*   "resumeFirst"      Auto-Resume ignores the queue
                    \*   "noSuspendedCheck" Completion ignores the
                    \*                      Suspended Issues List

ASSUME Mutation \in {"none", "noSlotGuard", "noHandover", "resumeFirst",
                     "noSuspendedCheck"}

Issues == {1, 2}

VARIABLES
    sf,         \* state file: "absent" | "READY" | "RUNNING" | "TERMINATED"
    res,        \* result in a TERMINATED record: none | merged | susp
    wph,        \* Worker: phase boundaries passed in this run (0..Phases)
    sig,        \* signal file: none | SUSPEND
    lock,       \* issue lock held
    suspends,   \* human suspends sent to the issue so far (0..1)
    ostat,      \* Orchestrator view: queued | running | suspended | done |
                \*                    escalated
    finished    \* the Orchestrator has ended its run

vars == <<sf, res, wph, sig, lock, suspends, ostat, finished>>

TypeOK ==
    /\ sf \in [Issues -> {"absent", "READY", "RUNNING", "TERMINATED"}]
    /\ res \in [Issues -> {"none", "merged", "susp"}]
    /\ wph \in [Issues -> 0..Phases]
    /\ sig \in [Issues -> {"none", "SUSPEND"}]
    /\ lock \in [Issues -> BOOLEAN]
    /\ suspends \in [Issues -> 0..1]
    /\ ostat \in [Issues -> {"queued", "running", "suspended", "done",
                             "escalated"}]
    /\ finished \in BOOLEAN

Active == {i \in Issues : sf[i] \in {"READY", "RUNNING"}}

\* A Worker process that has not yet run notify-complete.sh.
Working(i) == sf[i] \in {"READY", "RUNNING"}

Init ==
    /\ sf = [i \in Issues |-> "absent"]
    /\ res = [i \in Issues |-> "none"]
    /\ wph = [i \in Issues |-> 0]
    /\ sig = [i \in Issues |-> "none"]
    /\ lock = [i \in Issues |-> FALSE]
    /\ suspends = [i \in Issues |-> 0]
    /\ ostat = [i \in Issues |-> "queued"]
    /\ finished = FALSE

-----------------------------------------------------------------------------
(* Environment: the human                                                  *)

\* orchctl suspend <issue>: accepted in READY / RUNNING / WAITING.
Suspend(i) ==
    /\ Working(i) /\ suspends[i] = 0
    /\ sig' = [sig EXCEPT ![i] = "SUSPEND"]
    /\ suspends' = [suspends EXCEPT ![i] = 1]
    /\ UNCHANGED <<sf, res, wph, lock, ostat, finished>>

-----------------------------------------------------------------------------
(* Worker                                                                  *)

\* phase-transition.sh: a pending signal wins over the state write.
\* On SUSPEND: checkpoint + notify-complete.sh cancelled (lock released).
WorkerBoundary(i) ==
    /\ Working(i) /\ wph[i] < Phases
    /\ IF sig[i] = "none"
         THEN /\ sf' = [sf EXCEPT ![i] = "RUNNING"]
              /\ wph' = [wph EXCEPT ![i] = @ + 1]
              /\ UNCHANGED <<res, sig, lock>>
         ELSE /\ sf' = [sf EXCEPT ![i] = "TERMINATED"]
              /\ res' = [res EXCEPT ![i] = "susp"]
              /\ sig' = [sig EXCEPT ![i] = "none"]
              /\ lock' = [lock EXCEPT ![i] = FALSE]
              /\ UNCHANGED wph
    /\ UNCHANGED <<suspends, ostat, finished>>

\* Last step: notify-complete.sh merged (no signal check here). A SUSPEND
\* that arrives too late stays in the signal file; cleanup removes it.
WorkerFinish(i) ==
    /\ Working(i) /\ wph[i] = Phases
    /\ sf' = [sf EXCEPT ![i] = "TERMINATED"]
    /\ res' = [res EXCEPT ![i] = "merged"]
    /\ lock' = [lock EXCEPT ![i] = FALSE]
    /\ UNCHANGED <<wph, sig, suspends, ostat, finished>>

-----------------------------------------------------------------------------
(* Orchestrator                                                            *)

Queued == {i \in Issues : ostat[i] = "queued"}

\* spawn.sh slot guard: exit 2 at the limit.
SlotFree == Mutation = "noSlotGuard" \/ Cardinality(Active) < MaxChildren

StartWorker(i) ==
    /\ sf' = [sf EXCEPT ![i] = "READY"]
    /\ res' = [res EXCEPT ![i] = "none"]
    /\ wph' = [wph EXCEPT ![i] = 0]
    /\ lock' = [lock EXCEPT ![i] = TRUE]
    /\ ostat' = [ostat EXCEPT ![i] = "running"]

\* spawn-worker.sh <issue>. Within the queue, nice order is not modeled:
\* either queued issue may go first.
SpawnFresh(i) ==
    /\ ~finished /\ ostat[i] = "queued"
    /\ SlotFree
    /\ ~lock[i]
    /\ StartWorker(i)
    /\ UNCHANGED <<sig, suspends, finished>>

\* Auto-Resume: spawn-worker.sh --resume <issue>, only when the queue is
\* empty (queue first, regardless of nice).
Resume(i) ==
    /\ ~finished /\ ostat[i] = "suspended"
    /\ Mutation = "resumeFirst" \/ Queued = {}
    /\ SlotFree
    /\ IF Mutation # "noHandover" \/ lock[i]
         THEN /\ StartWorker(i)
              /\ UNCHANGED <<sig, suspends, finished>>
         ELSE \* issue_lock_update_pid fails -> ERR trap rollback (exit 1):
              \* removed from the Suspended Issues List and escalated.
              /\ sf' = [sf EXCEPT ![i] = "absent"]
              /\ ostat' = [ostat EXCEPT ![i] = "escalated"]
              /\ UNCHANGED <<res, wph, sig, lock, suspends, finished>>

\* cleanup-worktree.sh (normal): state and signal files removed.
Cleanup(i) ==
    /\ sf' = [sf EXCEPT ![i] = "absent"]
    /\ sig' = [sig EXCEPT ![i] = "none"]

\* watch.sh returned the TERMINATED record; dispatch on the result.
Complete(i) ==
    /\ ~finished /\ ostat[i] = "running" /\ sf[i] = "TERMINATED"
    /\ CASE res[i] = "merged" ->
              /\ Cleanup(i) /\ ostat' = [ostat EXCEPT ![i] = "done"]
         [] res[i] = "susp" ->     \* Suspend: no cleanup; add to the list
              /\ ostat' = [ostat EXCEPT ![i] = "suspended"]
              /\ UNCHANGED <<sf, sig>>
    /\ UNCHANGED <<res, wph, lock, suspends, finished>>

\* Completion: the queue and the Suspended Issues List are empty and every
\* Worker is terminal.
Finish ==
    /\ ~finished
    /\ \A i \in Issues : ostat[i] \notin {"queued", "running"}
    /\ Mutation = "noSuspendedCheck"
         \/ \A i \in Issues : ostat[i] # "suspended"
    /\ finished' = TRUE
    /\ UNCHANGED <<sf, res, wph, sig, lock, suspends, ostat>>

-----------------------------------------------------------------------------

Worker(i) == WorkerBoundary(i) \/ WorkerFinish(i)

Orchestrator ==
    \/ \E i \in Issues : SpawnFresh(i) \/ Resume(i) \/ Complete(i)
    \/ Finish

Human == \E i \in Issues : Suspend(i)

Next == Human \/ Orchestrator \/ \E i \in Issues : Worker(i)

\* No fairness for the human: a suspend may never be sent.
Fairness ==
    /\ WF_vars(Orchestrator)
    /\ \A i \in Issues : WF_vars(Worker(i))

Spec == Init /\ [][Next]_vars /\ Fairness

-----------------------------------------------------------------------------
(* Properties                                                              *)

WithinLimit == Cardinality(Active) <= MaxChildren

\* ADR-0023 Decision 3: a suspended issue is resumed only when no issue is
\* queued.
ResumeAfterQueue ==
    [][\A i \in Issues :
         (ostat[i] = "suspended" /\ ostat'[i] = "running") => Queued = {}
      ]_vars

\* #700: a suspended issue eventually runs again.
SuspendedEventuallyResumes ==
    \A i \in Issues : (ostat[i] = "suspended") ~> (ostat[i] = "running")

\* Every issue ends merged, or visibly escalated to a human.
EveryIssueResolved ==
    <>[](\A i \in Issues : ostat[i] \in {"done", "escalated"})

=============================================================================

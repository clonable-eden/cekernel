-------------------------- MODULE WorkerLifecycle --------------------------
(***************************************************************************)
(* Slice 2 of the TLA+ PoC (#699): Worker state file and slot accounting. *)
(*                                                                         *)
(* Actors                                                                  *)
(*  - One Orchestrator, strictly sequential (Bash tool calls run          *)
(*    sequentially; background tasks disabled -- see #702).              *)
(*  - One Worker process per issue (claude --bg session).                 *)
(*                                                                         *)
(* Scripts modeled                                                         *)
(*  spawn.sh            slot check + NEW + READY, one step (the READY      *)
(*                      overwrite race G is excluded: ms window)           *)
(*  phase-transition.sh Worker writes RUNNING/WAITING, unconditionally     *)
(*  notify-complete.sh  Worker writes TERMINATED:merged, then exits        *)
(*  watch.sh            poll -> (crashed|blocked): re-read, then write     *)
(*                      TERMINATED -- two steps (hypothesis E)             *)
(*  health-check.sh     folded into the timeout handler                    *)
(*  cleanup-worktree.sh kill (may fail: `|| true`) -> remove worktree      *)
(*                      unless kept -> delete state -- two steps (F)       *)
(*                                                                         *)
(* Out of scope: issue lock (slice 1), signals, SUSPEND/resume, priority.  *)
(***************************************************************************)
EXTENDS Naturals, FiniteSets

CONSTANTS
    Issues,         \* issue numbers handled by the Orchestrator
    MaxChildren,    \* CEKERNEL_MAX_ORCH_CHILDREN
    KeepWorktree,   \* CEKERNEL_KEEP_WORKTREE (ignored by --force)
    CanUnblock      \* a human can approve the permission dialog
                    \* (terminal backends: `claude attach` pane)

States  == {"NEW", "READY", "RUNNING", "WAITING", "TERMINATED"}
Results == {"none", "merged", "crashed", "blocked"}

Absent == [st |-> "absent", res |-> "none"]
SF(s, r) == [st |-> s, res |-> r]

VARIABLES
    sf,         \* state file worker-{i}.state (Absent if missing)
    ws,         \* Worker process: none | alive | blocked | exited
    wdone,      \* Worker has run notify-complete.sh
    wt,         \* worktree exists (Worker can source .cekernel-env)
    cleaned,    \* Orchestrator has finished cleanup for the issue
    opc,        \* Orchestrator program counter
    target      \* issue the Orchestrator is currently handling

vars == <<sf, ws, wdone, wt, cleaned, opc, target>>

OLabels == {"idle", "crashReread", "crashWrite", "blockReread", "blockWrite",
            "kill", "kill_force", "reap", "reap_force"}

TypeOK ==
    /\ sf \in [Issues -> {Absent} \cup {SF(s, r) : s \in States, r \in Results}]
    /\ ws \in [Issues -> {"none", "alive", "blocked", "exited"}]
    /\ wdone \in [Issues -> BOOLEAN]
    /\ wt \in [Issues -> BOOLEAN]
    /\ cleaned \in [Issues -> BOOLEAN]
    /\ opc \in OLabels
    /\ target \in Issues

\* spawn.sh active_worker_count: non-TERMINATED state files.
Active == {i \in Issues : sf[i].st \notin {"absent", "TERMINATED"}}

Init ==
    /\ sf = [i \in Issues |-> Absent]
    /\ ws = [i \in Issues |-> "none"]
    /\ wdone = [i \in Issues |-> FALSE]
    /\ wt = [i \in Issues |-> FALSE]
    /\ cleaned = [i \in Issues |-> FALSE]
    /\ opc = "idle"
    /\ target = CHOOSE i \in Issues : TRUE

-----------------------------------------------------------------------------
(* Worker                                                                  *)

CanWrite(i) == ws[i] = "alive" /\ ~wdone[i] /\ wt[i]

\* phase-transition.sh: worker_state_write has no transition guard.
WorkerPhase(i) ==
    /\ CanWrite(i)
    /\ \E s \in {"RUNNING", "WAITING"} : sf' = [sf EXCEPT ![i] = SF(s, "none")]
    /\ UNCHANGED <<ws, wdone, wt, cleaned, opc, target>>

\* notify-complete.sh: TERMINATED is written first, then the session ends.
WorkerNotify(i) ==
    /\ CanWrite(i)
    /\ sf' = [sf EXCEPT ![i] = SF("TERMINATED", "merged")]
    /\ wdone' = [wdone EXCEPT ![i] = TRUE]
    /\ UNCHANGED <<ws, wt, cleaned, opc, target>>

WorkerExit(i) ==
    /\ ws[i] = "alive" /\ wdone[i]
    /\ ws' = [ws EXCEPT ![i] = "exited"]
    /\ UNCHANGED <<sf, wdone, wt, cleaned, opc, target>>

WorkerCrash(i) ==
    /\ ws[i] \in {"alive", "blocked"} /\ ~wdone[i]
    /\ ws' = [ws EXCEPT ![i] = "exited"]
    /\ UNCHANGED <<sf, wdone, wt, cleaned, opc, target>>

\* Stalls on a permission dialog.
WorkerBlock(i) ==
    /\ ws[i] = "alive" /\ ~wdone[i]
    /\ ws' = [ws EXCEPT ![i] = "blocked"]
    /\ UNCHANGED <<sf, wdone, wt, cleaned, opc, target>>

WorkerUnblock(i) ==
    /\ CanUnblock
    /\ ws[i] = "blocked"
    /\ ws' = [ws EXCEPT ![i] = "alive"]
    /\ UNCHANGED <<sf, wdone, wt, cleaned, opc, target>>

-----------------------------------------------------------------------------
(* Orchestrator (sequential)                                               *)

OGoto(l, i) == opc' = l /\ target' = i

\* spawn.sh (fresh spawn; each issue is spawned at most once in slice 2)
Spawn(i) ==
    /\ opc = "idle"
    /\ ws[i] = "none"
    /\ Cardinality(Active) < MaxChildren
    /\ sf' = [sf EXCEPT ![i] = SF("READY", "none")]
    /\ ws' = [ws EXCEPT ![i] = "alive"]
    /\ wt' = [wt EXCEPT ![i] = TRUE]
    /\ UNCHANGED <<wdone, cleaned, opc, target>>

\* watch.sh one poll: state file first, then the backend verdict.
Watch(i) ==
    /\ opc = "idle"
    /\ ws[i] # "none" /\ ~cleaned[i]
    /\ CASE sf[i].st = "TERMINATED" -> OGoto("kill", i)       \* normal path
         [] ws[i] = "exited"        -> OGoto("crashReread", i)
         [] ws[i] = "blocked"       -> OGoto("blockReread", i)
         [] OTHER                   -> FALSE                  \* keep polling
    /\ UNCHANGED <<sf, ws, wdone, wt, cleaned>>

\* watch.sh returns timeout (no state write), Orchestrator sends TERM,
\* waits, then health-check.sh: alive -> cleanup --force.
\* (A Worker that honours TERM writes TERMINATED:cancelled itself; that is
\* the normal notify path, and a Worker that died is the crash path.)
Timeout(i) ==
    /\ opc = "idle"
    /\ ws[i] \in {"alive", "blocked"} /\ ~cleaned[i]
    /\ sf[i].st # "TERMINATED"
    /\ OGoto("kill_force", i)
    /\ UNCHANGED <<sf, ws, wdone, wt, cleaned>>

\* watch.sh L218-226 / L168-176: re-read, then write if not TERMINATED.
Reread(from, to) ==
    /\ opc = from
    /\ IF sf[target].st = "TERMINATED"
         THEN OGoto("kill", target)
         ELSE OGoto(to, target)
    /\ UNCHANGED <<sf, ws, wdone, wt, cleaned>>

WriteTerminated(from, res) ==
    /\ opc = from
    /\ sf' = [sf EXCEPT ![target] = SF("TERMINATED", res)]
    /\ OGoto("kill", target)
    /\ UNCHANGED <<ws, wdone, wt, cleaned>>

\* cleanup-worktree.sh L44-47: backend_kill_worker ... || true
Kill(from, to) ==
    /\ opc = from
    /\ \/ ws' = [ws EXCEPT ![target] =
                    IF @ \in {"alive", "blocked"} THEN "exited" ELSE @]
       \/ UNCHANGED ws                       \* claude stop failed
    /\ OGoto(to, target)
    /\ UNCHANGED <<sf, wdone, wt, cleaned>>

\* cleanup-worktree.sh L65-98: remove worktree (unless kept), delete state.
Reap(from, force) ==
    /\ opc = from
    /\ wt' = [wt EXCEPT ![target] = IF KeepWorktree /\ ~force THEN @ ELSE FALSE]
    /\ sf' = [sf EXCEPT ![target] = Absent]
    /\ cleaned' = [cleaned EXCEPT ![target] = TRUE]
    /\ OGoto("idle", target)
    /\ UNCHANGED <<ws, wdone>>

-----------------------------------------------------------------------------

Next ==
    \/ \E i \in Issues :
          \/ WorkerPhase(i) \/ WorkerNotify(i) \/ WorkerExit(i)
          \/ WorkerCrash(i) \/ WorkerBlock(i) \/ WorkerUnblock(i)
          \/ Spawn(i) \/ Watch(i) \/ Timeout(i)
    \/ Reread("crashReread", "crashWrite")
    \/ Reread("blockReread", "blockWrite")
    \/ WriteTerminated("crashWrite", "crashed")
    \/ WriteTerminated("blockWrite", "blocked")
    \/ Kill("kill", "reap")
    \/ Kill("kill_force", "reap_force")
    \/ Reap("reap", FALSE)
    \/ Reap("reap_force", TRUE)

Spec == Init /\ [][Next]_vars

-----------------------------------------------------------------------------
(* Properties                                                              *)

\* The slot limit holds.
WithinLimit == Cardinality(Active) <= MaxChildren

\* A cleaned-up issue stays cleaned up (no resurrected state file).
NoResurrection == \A i \in Issues : cleaned[i] => sf[i] = Absent

\* TERMINATED is final: only deletion (cleanup) may follow it.
TerminatedIsFinal ==
    [][\A i \in Issues :
         sf[i].st = "TERMINATED" => sf'[i].st \in {"TERMINATED", "absent"}]_vars

\* A merged result is never overwritten (hypothesis E).
ResultPreserved ==
    [][\A i \in Issues :
         sf[i].res = "merged" => sf'[i] \in {sf[i], Absent}]_vars

=============================================================================

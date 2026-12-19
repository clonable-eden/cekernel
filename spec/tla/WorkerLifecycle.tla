-------------------------- MODULE WorkerLifecycle --------------------------
(***************************************************************************)
(* Slice 2 of the TLA+ PoC (#699): Worker state file and slot accounting. *)
(*                                                                         *)
(* Actors                                                                  *)
(*  - One Orchestrator, strictly sequential (Bash tool calls run          *)
(*    sequentially; background tasks disabled -- see #702). Only           *)
(*    watch.sh may run concurrently, under a Monitor, one per issue,       *)
(*    so a Watch step still touches only its own issue (ADR-0025).         *)
(*    The model keeps one sequential Orchestrator: concurrent watches      *)
(*    are covered by that argument, not explored by TLC.                   *)
(*  - One Worker process per issue (claude --bg session).                 *)
(*                                                                         *)
(* Scripts modeled                                                         *)
(*  spawn.sh            slot check + NEW + READY, one step (the READY      *)
(*                      overwrite race G is excluded: ms window)           *)
(*  phase-transition.sh Worker writes RUNNING/WAITING                      *)
(*  notify-complete.sh  Worker writes TERMINATED:merged, then exits        *)
(*                      (Worker writes are intend + commit: two steps, so  *)
(*                      a check-then-write guard is not atomic)            *)
(*  watch.sh            poll -> (crashed|blocked): re-read, then write     *)
(*                      TERMINATED -- two steps (hypothesis E)             *)
(*  health-check.sh     folded into the timeout handler                    *)
(*  cleanup-worktree.sh kill (may fail: `|| true`) -> remove worktree      *)
(*                      unless kept -> delete state -- two steps (F)       *)
(*                                                                         *)
(* Fixes for #703 (constant Fixes). "b" and "c" are implemented            *)
(* (ADR-0020 Amendment 1); "a" is not:                                     *)
(*  "a"  worker_state_write refuses when the state file is TERMINATED or  *)
(*       missing (check-then-write, not atomic)                           *)
(*  "b"  watch.sh stops the blocked session before recording TERMINATED   *)
(*  "c"  a failed `claude stop` escalates instead of being swallowed      *)
(*                                                                         *)
(* Out of scope: issue lock (slice 1), signals, SUSPEND/resume, priority.  *)
(***************************************************************************)
EXTENDS Naturals, FiniteSets

CONSTANTS
    Issues,         \* issue numbers handled by the Orchestrator
    MaxChildren,    \* CEKERNEL_MAX_ORCH_CHILDREN
    KeepWorktree,   \* CEKERNEL_KEEP_WORKTREE (ignored by --force)
    CanUnblock,     \* a human can approve the permission dialog
                    \* (`claude attach`, documented in agent-view docs)
    Fixes           \* subset of {"a", "b", "c"}

States  == {"NEW", "READY", "RUNNING", "WAITING", "TERMINATED"}
Results == {"none", "merged", "crashed", "blocked"}

Absent == [st |-> "absent", res |-> "none"]
SF(s, r) == [st |-> s, res |-> r]
NoWrite == [st |-> "nowrite", res |-> "none"]

WorkerWrites == {SF("RUNNING", "none"), SF("WAITING", "none"),
                 SF("TERMINATED", "merged")}

VARIABLES
    sf,         \* state file worker-{i}.state (Absent if missing)
    ws,         \* Worker process: none | alive | blocked | exited
    wpend,      \* Worker write in flight (NoWrite if none)
    wdone,      \* Worker has run notify-complete.sh
    wt,         \* worktree exists (Worker can source .cekernel-env)
    cleaned,    \* Orchestrator has finished cleanup for the issue
    escalated,  \* Orchestrator gave up on the issue (fix c)
    opc,        \* Orchestrator program counter
    target      \* issue the Orchestrator is currently handling

vars == <<sf, ws, wpend, wdone, wt, cleaned, escalated, opc, target>>
wvars == <<sf, ws, wpend, wdone>>
ovars == <<wt, cleaned, escalated, opc, target>>

OLabels == {"idle", "crashReread", "crashWrite", "blockStop", "blockReread",
            "blockWrite", "kill", "kill_force", "reap", "reap_force"}

TypeOK ==
    /\ sf \in [Issues -> {Absent} \cup {SF(s, r) : s \in States, r \in Results}]
    /\ ws \in [Issues -> {"none", "alive", "blocked", "exited"}]
    /\ wpend \in [Issues -> WorkerWrites \cup {NoWrite}]
    /\ wdone \in [Issues -> BOOLEAN]
    /\ wt \in [Issues -> BOOLEAN]
    /\ cleaned \in [Issues -> BOOLEAN]
    /\ escalated \in [Issues -> BOOLEAN]
    /\ opc \in OLabels
    /\ target \in Issues

\* spawn.sh active_worker_count: non-TERMINATED state files.
Active == {i \in Issues : sf[i].st \notin {"absent", "TERMINATED"}}

Init ==
    /\ sf = [i \in Issues |-> Absent]
    /\ ws = [i \in Issues |-> "none"]
    /\ wpend = [i \in Issues |-> NoWrite]
    /\ wdone = [i \in Issues |-> FALSE]
    /\ wt = [i \in Issues |-> FALSE]
    /\ cleaned = [i \in Issues |-> FALSE]
    /\ escalated = [i \in Issues |-> FALSE]
    /\ opc = "idle"
    /\ target = CHOOSE i \in Issues : TRUE

-----------------------------------------------------------------------------
(* Worker                                                                  *)

\* Start of phase-transition.sh / notify-complete.sh. With fix "a" the
\* script first reads the state file and refuses (exit 1, no write) when it
\* is TERMINATED or missing; the Worker may retry later.
WorkerIntend(i) ==
    /\ ws[i] = "alive" /\ ~wdone[i] /\ wt[i] /\ wpend[i] = NoWrite
    /\ \E w \in WorkerWrites :
         IF "a" \in Fixes /\ sf[i].st \in {"TERMINATED", "absent"}
           THEN UNCHANGED wpend
           ELSE wpend' = [wpend EXCEPT ![i] = w]
    /\ UNCHANGED <<sf, ws, wdone>> /\ UNCHANGED ovars

\* The tmp+mv write lands. notify-complete.sh then lets the session end.
WorkerCommit(i) ==
    /\ ws[i] = "alive" /\ wpend[i] # NoWrite
    /\ sf' = [sf EXCEPT ![i] = wpend[i]]
    /\ wdone' = [wdone EXCEPT ![i] = (wpend[i].st = "TERMINATED")]
    /\ wpend' = [wpend EXCEPT ![i] = NoWrite]
    /\ UNCHANGED ws /\ UNCHANGED ovars

WorkerExit(i) ==
    /\ ws[i] = "alive" /\ wdone[i]
    /\ ws' = [ws EXCEPT ![i] = "exited"]
    /\ UNCHANGED <<sf, wpend, wdone>> /\ UNCHANGED ovars

WorkerCrash(i) ==
    /\ ws[i] \in {"alive", "blocked"} /\ ~wdone[i]
    /\ ws' = [ws EXCEPT ![i] = "exited"]
    /\ wpend' = [wpend EXCEPT ![i] = NoWrite]
    /\ UNCHANGED <<sf, wdone>> /\ UNCHANGED ovars

\* Stalls on a permission dialog (between tool calls, not mid-write).
WorkerBlock(i) ==
    /\ ws[i] = "alive" /\ ~wdone[i] /\ wpend[i] = NoWrite
    /\ ws' = [ws EXCEPT ![i] = "blocked"]
    /\ UNCHANGED <<sf, wpend, wdone>> /\ UNCHANGED ovars

\* A human answers the dialog via `claude attach`.
WorkerUnblock(i) ==
    /\ CanUnblock
    /\ ws[i] = "blocked"
    /\ ws' = [ws EXCEPT ![i] = "alive"]
    /\ UNCHANGED <<sf, wpend, wdone>> /\ UNCHANGED ovars

-----------------------------------------------------------------------------
(* Orchestrator (sequential)                                               *)

OGoto(l, i) == opc' = l /\ target' = i

\* claude stop <token>: succeeds (session ends) or fails.
StopOutcomes(i) ==
    { [ws EXCEPT ![i] = IF @ \in {"alive", "blocked"} THEN "exited" ELSE @],
      ws }

\* fix "c": a failed stop escalates (issue left as is, slot held).
AfterStop(newWs, next) ==
    IF "c" \in Fixes /\ newWs[target] \in {"alive", "blocked"}
      THEN /\ escalated' = [escalated EXCEPT ![target] = TRUE]
           /\ OGoto("idle", target)
      ELSE /\ UNCHANGED escalated
           /\ OGoto(next, target)

\* spawn.sh (fresh spawn; each issue is spawned at most once in slice 2)
Spawn(i) ==
    /\ opc = "idle"
    /\ ws[i] = "none"
    /\ Cardinality(Active) < MaxChildren
    /\ sf' = [sf EXCEPT ![i] = SF("READY", "none")]
    /\ ws' = [ws EXCEPT ![i] = "alive"]
    /\ wt' = [wt EXCEPT ![i] = TRUE]
    /\ UNCHANGED <<wpend, wdone, cleaned, escalated, opc, target>>

Handled(i) == ws[i] # "none" /\ ~cleaned[i] /\ ~escalated[i]

\* watch.sh one poll: state file first, then the backend verdict.
Watch(i) ==
    /\ opc = "idle"
    /\ Handled(i)
    /\ CASE sf[i].st = "TERMINATED" -> OGoto("kill", i)       \* normal path
         [] ws[i] = "exited"        -> OGoto("crashReread", i)
         [] ws[i] = "blocked"       ->
              OGoto(IF "b" \in Fixes THEN "blockStop" ELSE "blockReread", i)
         [] OTHER                   -> FALSE                  \* keep polling
    /\ UNCHANGED wvars /\ UNCHANGED <<wt, cleaned, escalated>>

\* watch.sh returns timeout (no state write), Orchestrator sends TERM,
\* waits, then health-check.sh: alive -> cleanup --force.
\* (A Worker that honours TERM writes TERMINATED:cancelled itself; that is
\* the normal notify path, and a Worker that died is the crash path.)
Timeout(i) ==
    /\ opc = "idle"
    /\ Handled(i)
    /\ ws[i] \in {"alive", "blocked"}
    /\ sf[i].st # "TERMINATED"
    /\ OGoto("kill_force", i)
    /\ UNCHANGED wvars /\ UNCHANGED <<wt, cleaned, escalated>>

\* fix "b": stop the blocked session before recording anything.
BlockStop ==
    /\ opc = "blockStop"
    /\ \E newWs \in StopOutcomes(target) :
         /\ ws' = newWs
         /\ AfterStop(newWs, "blockReread")
    /\ UNCHANGED <<sf, wpend, wdone, wt, cleaned>>

\* watch.sh watch_one, the `blocked)` branch and the `worker_dead` block:
\* worker_state_read, then worker_state_write ... TERMINATED if the state
\* is not TERMINATED yet.
Reread(from, to) ==
    /\ opc = from
    /\ IF sf[target].st = "TERMINATED"
         THEN OGoto("kill", target)
         ELSE OGoto(to, target)
    /\ UNCHANGED wvars /\ UNCHANGED <<wt, cleaned, escalated>>

WriteTerminated(from, res) ==
    /\ opc = from
    /\ sf' = [sf EXCEPT ![target] = SF("TERMINATED", res)]
    /\ OGoto("kill", target)
    /\ UNCHANGED <<ws, wpend, wdone, wt, cleaned, escalated>>

\* cleanup-worktree.sh: the backend_stop_confirm loop over the handle
\* files, then backend_kill_worker ... || true
Kill(from, to) ==
    /\ opc = from
    /\ \E newWs \in StopOutcomes(target) :
         /\ ws' = newWs
         /\ AfterStop(newWs, to)
    /\ UNCHANGED <<sf, wpend, wdone, wt, cleaned>>

\* cleanup-worktree.sh: git worktree remove --force (unless kept), then
\* rm -f of worker-${ISSUE_NUMBER}.state.
Reap(from, force) ==
    /\ opc = from
    /\ wt' = [wt EXCEPT ![target] = IF KeepWorktree /\ ~force THEN @ ELSE FALSE]
    /\ sf' = [sf EXCEPT ![target] = Absent]
    /\ cleaned' = [cleaned EXCEPT ![target] = TRUE]
    /\ OGoto("idle", target)
    /\ UNCHANGED <<ws, wpend, wdone, escalated>>

-----------------------------------------------------------------------------

Next ==
    \/ \E i \in Issues :
          \/ WorkerIntend(i) \/ WorkerCommit(i) \/ WorkerExit(i)
          \/ WorkerCrash(i) \/ WorkerBlock(i) \/ WorkerUnblock(i)
          \/ Spawn(i) \/ Watch(i) \/ Timeout(i)
    \/ BlockStop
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

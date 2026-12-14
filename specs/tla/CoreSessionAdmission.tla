---- MODULE CoreSessionAdmission ----
\* sync: c678c052fd9ca13c8b00e5214a8fd3a7d951b541
\* One Core session ID, normal build reservation and agent close.
EXTENDS Naturals, FiniteSets
CONSTANT Workers
Actors == 1..Workers

\* anchor phase: crates/code/core/src/agent_api/agent_sessions.rs:30-46@c678c052fd9ca13c8b00e5214a8fd3a7d951b541
\* anchor slot: crates/code/core/src/agent_api/agent_sessions.rs:517-541@c678c052fd9ca13c8b00e5214a8fd3a7d951b541
\* anchor closed: crates/code/core/src/agent_api/agent_sessions.rs:688-704@c678c052fd9ca13c8b00e5214a8fd3a7d951b541
\* anchor late: model-only — records whether a build published after agent close
VARIABLES phase, slot, closed, late
vars == <<phase, slot, closed, late>>

Init == /\ phase = [w \in Actors |-> "idle"]
        /\ slot = 0
        /\ closed = FALSE
        /\ late = FALSE

\* anchor Reserve: crates/code/core/src/agent_api/agent_sessions.rs:517-541@c678c052fd9ca13c8b00e5214a8fd3a7d951b541
Reserve(w) == /\ phase[w] = "idle"
              /\ ~closed /\ slot = 0
              /\ phase' = [phase EXCEPT ![w] = "building"]
              /\ slot' = w
              /\ UNCHANGED <<closed, late>>

\* anchor Reject: crates/code/core/src/agent_api/agent_sessions.rs:521-532@c678c052fd9ca13c8b00e5214a8fd3a7d951b541
Reject(w) == /\ phase[w] = "idle"
             /\ (closed \/ slot # 0)
             /\ phase' = [phase EXCEPT ![w] = "finished"]
             /\ UNCHANGED <<slot, closed, late>>

\* anchor Cancel: crates/code/core/src/agent_api/agent_sessions.rs:246-256@c678c052fd9ca13c8b00e5214a8fd3a7d951b541
\* anchor Cancel: crates/code/core/src/agent_api/agent_sessions.rs:75-84@c678c052fd9ca13c8b00e5214a8fd3a7d951b541
Cancel(w) == /\ phase[w] = "building"
             /\ phase' = [phase EXCEPT ![w] = "finished"]
             /\ slot' = IF slot = w THEN 0 ELSE slot
             /\ UNCHANGED <<closed, late>>

\* anchor Finalize: crates/code/core/src/agent_api/agent_sessions.rs:211-245@c678c052fd9ca13c8b00e5214a8fd3a7d951b541
Finalize(w) == /\ phase[w] = "building" /\ slot = w
               /\ ~closed
               /\ phase' = [phase EXCEPT ![w] = "live"]
               /\ late' = (late \/ closed)
               /\ UNCHANGED <<slot, closed>>

\* anchor CancelAfterClose: crates/code/core/src/agent_api/agent_sessions.rs:218-221@c678c052fd9ca13c8b00e5214a8fd3a7d951b541
CancelAfterClose(w) == /\ phase[w] = "building" /\ closed
                       /\ phase' = [phase EXCEPT ![w] = "finished"]
                       /\ slot' = IF slot = w THEN 0 ELSE slot
                       /\ UNCHANGED <<closed, late>>

\* anchor Close: crates/code/core/src/agent_api/agent_sessions.rs:688-716@c678c052fd9ca13c8b00e5214a8fd3a7d951b541
Close == /\ ~closed
         /\ closed' = TRUE
         /\ UNCHANGED <<phase, slot, late>>

\* anchor FinishClose: crates/code/core/src/agent_api/agent_sessions.rs:705-718@c678c052fd9ca13c8b00e5214a8fd3a7d951b541
FinishClose(w) == /\ phase[w] = "live" /\ closed
                  /\ phase' = [phase EXCEPT ![w] = "finished"]
                  /\ UNCHANGED <<slot, closed, late>>

\* anchor Done: model-only — allows the fully retired flow to idle
Done == /\ closed /\ \A w \in Actors : phase[w] = "finished"
        /\ UNCHANGED vars

Next == \/ \E w \in Actors :
             Reserve(w) \/ Reject(w) \/ Cancel(w) \/ Finalize(w)
             \/ CancelAfterClose(w) \/ FinishClose(w)
        \/ Close
        \/ Done

ExclusiveBuild == Cardinality({w \in Actors : phase[w] \in {"building", "live"}}) <= 1
NoLateFinalize == ~late
====

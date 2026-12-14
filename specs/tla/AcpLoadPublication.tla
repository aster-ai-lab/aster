---- MODULE AcpLoadPublication ----
\* sync: c678c052fd9ca13c8b00e5214a8fd3a7d951b541
\* Single ACP session load with concurrent session/info requests.
\* Signal models the local send_replace patch at agent.rs:333.
EXTENDS Naturals
CONSTANT Readers
Clients == 1..Readers

\* anchor load: crates/code/acp/src/agent.rs:275-304@c678c052fd9ca13c8b00e5214a8fd3a7d951b541
\* anchor ready: crates/code/acp/src/agent.rs:310-335@c678c052fd9ca13c8b00e5214a8fd3a7d951b541
\* anchor lookup: crates/code/acp/src/agent.rs:306-328@c678c052fd9ca13c8b00e5214a8fd3a7d951b541
\* anchor arrivedAfterSignal: model-only — tracks the arrival order of each lookup
VARIABLES load, ready, lookup, arrivedAfterSignal
vars == <<load, ready, lookup, arrivedAfterSignal>>

Init == /\ load = "unstarted"
        /\ ready = FALSE
        /\ lookup = [r \in Clients |-> "idle"]
        /\ arrivedAfterSignal = [r \in Clients |-> FALSE]

\* anchor Begin: crates/code/acp/src/agent.rs:293-305@c678c052fd9ca13c8b00e5214a8fd3a7d951b541
Begin == /\ load = "unstarted" /\ load' = "building"
         /\ UNCHANGED <<ready, lookup, arrivedAfterSignal>>

\* anchor Insert: crates/code/acp/src/agent/protocol.rs:521-534@c678c052fd9ca13c8b00e5214a8fd3a7d951b541
Insert == /\ load = "building" /\ load' = "inserted"
          /\ UNCHANGED <<ready, lookup, arrivedAfterSignal>>

\* anchor Signal: crates/code/acp/src/agent.rs:330-335@c678c052fd9ca13c8b00e5214a8fd3a7d951b541
\* anchor Signal: crates/code/acp/src/agent/protocol.rs:534-535@c678c052fd9ca13c8b00e5214a8fd3a7d951b541
Signal == /\ load = "inserted" /\ load' = "signalled"
          /\ ready' = TRUE
          /\ UNCHANGED <<lookup, arrivedAfterSignal>>

\* anchor Fail: crates/code/acp/src/agent.rs:357-363@c678c052fd9ca13c8b00e5214a8fd3a7d951b541
Fail == /\ load = "building" /\ load' = "failed"
        /\ UNCHANGED <<ready, lookup, arrivedAfterSignal>>

\* anchor Finish: crates/code/acp/src/agent/protocol.rs:565-573@c678c052fd9ca13c8b00e5214a8fd3a7d951b541
\* anchor Finish: crates/code/acp/src/agent.rs:357-363@c678c052fd9ca13c8b00e5214a8fd3a7d951b541
Finish == /\ load = "signalled" /\ load' = "finished"
          /\ UNCHANGED <<ready, lookup, arrivedAfterSignal>>

\* anchor Lookup: crates/code/acp/src/agent.rs:306-324@c678c052fd9ca13c8b00e5214a8fd3a7d951b541
Lookup(r) == /\ lookup[r] = "idle"
             /\ arrivedAfterSignal' = [arrivedAfterSignal EXCEPT ![r] = (load = "signalled")]
             /\ lookup' = [lookup EXCEPT ![r] =
                  IF load \in {"building", "inserted", "signalled"} /\ ~ready
                  THEN "waiting" ELSE "finished"]
             /\ UNCHANGED <<load, ready>>

\* anchor Resume: crates/code/acp/src/agent.rs:315-328@c678c052fd9ca13c8b00e5214a8fd3a7d951b541
Resume(r) == /\ lookup[r] = "waiting"
             /\ (ready \/ load \in {"failed", "finished"})
             /\ lookup' = [lookup EXCEPT ![r] = "finished"]
             /\ UNCHANGED <<load, ready, arrivedAfterSignal>>

\* anchor Done: model-only — allows the terminal load and all lookups to idle
Done == /\ load \in {"failed", "finished"}
        /\ \A r \in Clients : lookup[r] = "finished"
        /\ UNCHANGED vars

Next == Begin \/ Insert \/ Signal \/ Fail \/ Finish
        \/ (\E r \in Clients : Lookup(r) \/ Resume(r)) \/ Done

LateLookupSeesPublication ==
    \A r \in Clients : arrivedAfterSignal[r] => lookup[r] = "finished"
====

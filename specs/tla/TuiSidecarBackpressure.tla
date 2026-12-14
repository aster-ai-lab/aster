---- MODULE TuiSidecarBackpressure ----
\* sync: c678c052fd9ca13c8b00e5214a8fd3a7d951b541
\* One response after a burst of sidecar notifications.
\* Admit and ReadResponse model the local waiting filter in line_reader.rs.
EXTENDS Naturals
CONSTANT Capacity
Frames == Capacity + 1

\* anchor queued: crates/terminal/crates/codegen/aster-pager/src/acp/aster_spawn.rs:785-819@c678c052fd9ca13c8b00e5214a8fd3a7d951b541
\* anchor applied: crates/terminal/crates/codegen/aster-pager/src/app/acp_handler/mod.rs:584-593@c678c052fd9ca13c8b00e5214a8fd3a7d951b541
\* anchor response: crates/terminal/crates/codegen/aster-acp-lib/src/line_reader.rs:129-149@c678c052fd9ca13c8b00e5214a8fd3a7d951b541
VARIABLES queued, applied, response
vars == <<queued, applied, response>>

Init == /\ queued = 0 /\ applied = 0 /\ response = FALSE

\* anchor Admit: crates/terminal/crates/codegen/aster-pager/src/acp/aster_spawn.rs:785-819@c678c052fd9ca13c8b00e5214a8fd3a7d951b541
\* anchor Admit: crates/terminal/crates/codegen/aster-acp-lib/src/line_reader.rs:129-136@c678c052fd9ca13c8b00e5214a8fd3a7d951b541
Admit == /\ queued < Frames
         /\ queued - applied < Capacity
         /\ queued' = queued + 1
         /\ UNCHANGED <<applied, response>>

\* anchor Apply: crates/terminal/crates/codegen/aster-pager/src/app/acp_handler/mod.rs:584-593@c678c052fd9ca13c8b00e5214a8fd3a7d951b541
Apply == /\ applied < queued
         /\ applied' = applied + 1
         /\ UNCHANGED <<queued, response>>

\* anchor ReadResponse: crates/terminal/crates/codegen/aster-acp-lib/src/line_reader.rs:129-149@c678c052fd9ca13c8b00e5214a8fd3a7d951b541
ReadResponse == /\ ~response
                /\ queued = Frames
                /\ response' = TRUE
                /\ UNCHANGED <<queued, applied>>

\* anchor Done: model-only — all frames have been admitted and applied
Done == /\ response /\ applied = Frames
        /\ UNCHANGED vars

Next == Admit \/ Apply \/ ReadResponse \/ Done

BoundedNotifications == queued - applied <= Capacity
OrderedResponse == response => queued = Frames
====

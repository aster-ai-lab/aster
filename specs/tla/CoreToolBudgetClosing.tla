---- MODULE CoreToolBudgetClosing ----
\* sync: c678c052fd9ca13c8b00e5214a8fd3a7d951b541
\* One inference and its downstream scheduler transition. Request and ReceiveTool
\* model the working-tree mode dispatch at the anchored completion boundaries.
EXTENDS Naturals
CONSTANT Bound
Absent == Bound + 1

\* anchor runs: crates/effect/src/coding.rs:1454-1467@c678c052fd9ca13c8b00e5214a8fd3a7d951b541
\* anchor roundCap: crates/effect/src/coding.rs:393-400@c678c052fd9ca13c8b00e5214a8fd3a7d951b541
\* anchor allowance: crates/effect/src/coding.rs:402-409@c678c052fd9ca13c8b00e5214a8fd3a7d951b541
\* anchor visible: crates/code/core/src/fact_control.rs:1132-1156@c678c052fd9ca13c8b00e5214a8fd3a7d951b541
\* anchor phase: model-only — the inference and scheduler program counter
\* anchor closing: crates/effect/src/coding.rs:1593-1605@c678c052fd9ca13c8b00e5214a8fd3a7d951b541
\* anchor offered: crates/code/core/src/fact_control.rs:1132-1156@c678c052fd9ca13c8b00e5214a8fd3a7d951b541
\* anchor repaired: crates/code/core/src/fact_control.rs:1329-1348@c678c052fd9ca13c8b00e5214a8fd3a7d951b541
VARIABLES runs, roundCap, allowance, visible, phase, closing, offered, repaired

fixed == <<runs, roundCap, allowance, visible>>
request == <<closing, offered, repaired>>
vars == <<fixed, phase, request>>
Withdrawn == roundCap # Absent /\ runs >= roundCap
Exhausted == allowance # Absent /\ runs >= allowance

Init == /\ runs \in 0..Bound
        /\ roundCap \in 0..Absent
        /\ allowance \in 0..Absent
        /\ visible \in BOOLEAN
        /\ phase = "ready"
        /\ closing = FALSE /\ offered = FALSE /\ repaired = FALSE

\* anchor Request: crates/effect/src/coding.rs:1593-1605@c678c052fd9ca13c8b00e5214a8fd3a7d951b541
Request == /\ phase = "ready"
           /\ closing' = (Withdrawn /\ Exhausted)
           /\ offered' = (visible /\ ~Withdrawn)
           /\ phase' = "waiting"
           /\ UNCHANGED <<fixed, repaired>>

\* anchor ReceiveTool: crates/code/core/src/fact_control.rs:1320-1348@c678c052fd9ca13c8b00e5214a8fd3a7d951b541
ReceiveTool == /\ phase = "waiting"
               /\ phase' = IF offered \/ closing THEN "tool-decision"
                           ELSE IF repaired THEN "provider-error" ELSE "repair"
               /\ UNCHANGED <<fixed, request>>

\* anchor ReceiveText: crates/effect/src/coding.rs:828-841@c678c052fd9ca13c8b00e5214a8fd3a7d951b541
ReceiveText == /\ phase = "waiting"
               /\ phase' = "answered"
               /\ UNCHANGED <<fixed, request>>

\* anchor Repair: crates/code/core/src/fact_control.rs:1334-1348@c678c052fd9ca13c8b00e5214a8fd3a7d951b541
Repair == /\ phase = "repair"
          /\ repaired' = TRUE
          /\ phase' = "waiting"
          /\ UNCHANGED <<fixed, closing, offered>>

\* anchor Cancel: crates/code/core/src/fact_control.rs:1349-1368@c678c052fd9ca13c8b00e5214a8fd3a7d951b541
Cancel == /\ phase \in {"waiting", "repair"}
          /\ phase' = "cancelled"
          /\ UNCHANGED <<fixed, request>>

\* anchor FoldTool: crates/effect/src/coding.rs:899-924@c678c052fd9ca13c8b00e5214a8fd3a7d951b541
FoldTool == /\ phase = "tool-decision"
            /\ phase' = IF Exhausted THEN "deny" ELSE "preparable"
            /\ UNCHANGED <<fixed, request>>

\* anchor RecordDenial: crates/effect/src/coding.rs:1850-1861@c678c052fd9ca13c8b00e5214a8fd3a7d951b541
RecordDenial == /\ phase = "deny"
                /\ phase' = "budget-denied"
                /\ UNCHANGED <<fixed, request>>

\* anchor Done: model-only — stop once the inference and admission are settled
Done == /\ phase \in {"answered", "provider-error", "cancelled", "preparable", "budget-denied"}
        /\ UNCHANGED vars

Next == Request \/ ReceiveTool \/ ReceiveText \/ Repair \/ Cancel \/ FoldTool \/ RecordDenial \/ Done

ClosingHasBudgetAuthority == closing => Withdrawn /\ Exhausted /\ ~offered
ClosingToolBypassesRepair == closing => phase \notin {"repair", "provider-error"}
PreparationRequiresAllowance == phase = "preparable" => offered /\ ~Exhausted
====

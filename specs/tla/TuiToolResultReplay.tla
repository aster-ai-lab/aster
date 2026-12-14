---- MODULE TuiToolResultReplay ----
\* sync: c678c052fd9ca13c8b00e5214a8fd3a7d951b541
\* Ordinary visible tool cards on one FIFO replay stream. Pending
\* cards can attach a result update, while terminal starts close them.
EXTENDS Naturals, Sequences
CONSTANT CallCount

Calls == 1..CallCount
Outcomes == {"succeeded", "failed", "denied", "unfinished"}

\* anchor outcomes: crates/code/acp/src/agent/extensions.rs:114-120@c678c052fd9ca13c8b00e5214a8fd3a7d951b541
\* anchor nextCall: crates/code/acp/src/agent/extensions.rs:90-95@c678c052fd9ca13c8b00e5214a8fd3a7d951b541
\* anchor sendingResult: model-only — the producer has emitted a call and owes its result
\* anchor wire: crates/code/acp/src/agent/extensions.rs:130-153@c678c052fd9ca13c8b00e5214a8fd3a7d951b541
\* anchor pending: crates/terminal/crates/codegen/aster-pager/src/acp/tracker.rs:1331-1359@c678c052fd9ca13c8b00e5214a8fd3a7d951b541
\* anchor cards: crates/terminal/crates/codegen/aster-pager/src/acp/tracker.rs:1331-1359@c678c052fd9ca13c8b00e5214a8fd3a7d951b541
\* anchor visible: crates/terminal/crates/codegen/aster-pager/src/acp/tracker.rs:1536-1554@c678c052fd9ca13c8b00e5214a8fd3a7d951b541
\* anchor orphans: crates/terminal/crates/codegen/aster-pager/src/acp/tracker.rs:1555-1557@c678c052fd9ca13c8b00e5214a8fd3a7d951b541
VARIABLES outcomes, nextCall, sendingResult, wire, pending, cards, visible, orphans
vars == <<outcomes, nextCall, sendingResult, wire, pending, cards, visible, orphans>>

Init == /\ outcomes \in [Calls -> Outcomes]
        /\ nextCall = 1
        /\ sendingResult = FALSE
        /\ wire = <<>>
        /\ pending = {}
        /\ cards = [call \in Calls |-> "absent"]
        /\ visible = {}
        /\ orphans = {}

HasResult(call) == outcomes[call] \in {"succeeded", "failed"}

FinalStatus(call) ==
    CASE outcomes[call] = "succeeded" -> "completed"
      [] outcomes[call] = "unfinished" -> "pending"
      [] OTHER -> "failed"

StartStatus(call) == IF outcomes[call] = "denied" THEN "failed" ELSE "pending"

\* anchor EmitCall: crates/code/acp/src/agent/extensions.rs:114-134@c678c052fd9ca13c8b00e5214a8fd3a7d951b541
EmitCall ==
    /\ nextCall \in Calls
    /\ ~sendingResult
    /\ wire' = Append(wire, [call |-> nextCall, event |-> "call",
                             status |-> StartStatus(nextCall)])
    /\ sendingResult' = HasResult(nextCall)
    /\ nextCall' = IF HasResult(nextCall) THEN nextCall ELSE nextCall + 1
    /\ UNCHANGED <<outcomes, pending, cards, visible, orphans>>

\* anchor EmitResult: crates/code/acp/src/agent/extensions.rs:135-153@c678c052fd9ca13c8b00e5214a8fd3a7d951b541
EmitResult ==
    /\ sendingResult
    /\ wire' = Append(wire, [call |-> nextCall, event |-> "result",
                             status |-> FinalStatus(nextCall)])
    /\ sendingResult' = FALSE
    /\ nextCall' = nextCall + 1
    /\ UNCHANGED <<outcomes, pending, cards, visible, orphans>>

\* anchor ReceiveCall: crates/terminal/crates/codegen/aster-pager/src/acp/tracker.rs:1331-1359@c678c052fd9ca13c8b00e5214a8fd3a7d951b541
ReceiveCall ==
    /\ Len(wire) > 0
    /\ LET message == Head(wire)
       IN /\ message.event = "call"
          /\ cards' = [cards EXCEPT ![message.call] = message.status]
          /\ pending' = IF message.status = "pending"
                        THEN pending \cup {message.call} ELSE pending
    /\ wire' = Tail(wire)
    /\ UNCHANGED <<outcomes, nextCall, sendingResult, visible, orphans>>

\* anchor ReceiveResult: crates/terminal/crates/codegen/aster-pager/src/acp/tracker.rs:1536-1557@c678c052fd9ca13c8b00e5214a8fd3a7d951b541
ReceiveResult ==
    /\ Len(wire) > 0
    /\ LET message == Head(wire)
       IN /\ message.event = "result"
          /\ IF message.call \in pending
             THEN /\ cards' = [cards EXCEPT ![message.call] = message.status]
                  /\ pending' = pending \ {message.call}
                  /\ visible' = visible \cup {message.call}
                  /\ UNCHANGED orphans
             ELSE /\ orphans' = orphans \cup {message.call}
                  /\ UNCHANGED <<cards, pending, visible>>
    /\ wire' = Tail(wire)
    /\ UNCHANGED <<outcomes, nextCall, sendingResult>>

Finished == nextCall = CallCount + 1 /\ Len(wire) = 0

\* anchor Done: model-only — allows a finished replay to idle
Done == /\ Finished
        /\ UNCHANGED vars

Next == EmitCall \/ EmitResult \/ ReceiveCall \/ ReceiveResult \/ Done

NoOrphanedTerminalResult == orphans = {}

ReplayCompleteKeepsSettledResults ==
    Finished =>
        /\ visible = {call \in Calls : HasResult(call)}
        /\ \A call \in Calls : cards[call] = FinalStatus(call)
        /\ pending = {call \in Calls : outcomes[call] = "unfinished"}

OutputsWereRecorded == visible \subseteq {call \in Calls : HasResult(call)}
====

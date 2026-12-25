---------------------- MODULE ControlReceipts -----------------------
EXTENDS Naturals, FiniteSets

CONSTANTS Keys, Capacity, Runs, Turns
VARIABLES epoch, turn, phase, receipts, pending, ordinal
vars == <<epoch, turn, phase, receipts, pending, ordinal>>

Blank == [state |-> "new", seq |-> 0, rev |-> 0, mode |-> "none"]
Fresh == [k \in Keys |-> Blank]
Queued == {k \in Keys : receipts[k].state = "accepted"}
Known == {k \in Keys : receipts[k] # Blank}
Interrupts == {k \in Known : receipts[k].mode = "interrupt"}

Begin(e) ==
    /\ epoch' = e /\ turn' = 1 /\ phase' = "active"
    /\ receipts' = Fresh /\ pending' = 0 /\ ordinal' = 0

Init == /\ epoch = 1 /\ turn = 1 /\ phase = "active"
        /\ receipts = Fresh /\ pending = 0 /\ ordinal = 0

\* Absent, stale, duplicate (including changed payload), expired, and
\* over-capacity submissions have no side effect. A retransmission returns
\* the original receipt only when its fingerprint still matches.
Admit(k, e, t, mode) ==
    /\ e = epoch /\ t = turn /\ phase = "active"
    /\ pending < Capacity /\ receipts[k] = Blank
    /\ receipts' = [receipts EXCEPT ![k] =
           [state |-> "accepted", seq |-> ordinal+1, rev |-> turn, mode |-> mode]]
    /\ ordinal' = ordinal + 1 /\ pending' = pending + 1
    /\ phase' = IF mode = "interrupt" THEN "closing" ELSE phase
    /\ UNCHANGED <<epoch, turn>>

Ack(k, e, applied) ==
    /\ e = epoch /\ k \in Queued /\ receipts[k].mode = "steer"
    /\ receipts' = [receipts EXCEPT ![k].state = IF applied THEN "applied" ELSE "rejected",
                                    ![k].rev = IF applied THEN turn ELSE @]
    /\ pending' = pending - 1
    /\ UNCHANGED <<epoch, turn, phase, ordinal>>

Finish(cancelled) ==
    /\ phase # "idle" /\ phase' = "idle"
    /\ pending' = 0
    /\ receipts' = [k \in Keys |-> IF k \in Queued THEN
          [receipts[k] EXCEPT !.state = IF cancelled /\ k \in Interrupts
                                        THEN "applied" ELSE "settled"]
          ELSE receipts[k]]
    /\ UNCHANGED <<epoch, turn, ordinal>>

Advance == /\ phase = "active" /\ turn < Turns /\ turn' = turn+1
           /\ UNCHANGED <<epoch, phase, pending, receipts, ordinal>>
Restart == /\ phase = "idle" /\ epoch < Runs /\ Begin(epoch+1)
Close == \E cancelled \in BOOLEAN : Finish(cancelled)
Complete == phase = "idle" /\ epoch = Runs
Next == \/ Advance \/ Restart \/ Close \/ (Complete /\ UNCHANGED vars)
        \/ \E k \in Keys, e \in 1..Runs :
              \/ \E t \in 1..Turns, mode \in {"steer","interrupt"} : Admit(k,e,t,mode)
              \/ \E success \in BOOLEAN : Ack(k,e,success)
Spec == Init /\ [][Next]_vars /\ WF_vars(Close) /\ WF_vars(Restart)

Bounded == /\ pending = Cardinality(Queued) /\ pending \in 0..Capacity
           /\ ordinal = Cardinality(Known)
           /\ (phase = "idle" => pending = 0)
Target == /\ Cardinality(Interrupts) <= 1
          /\ (phase = "active" => Interrupts = {})
          /\ (phase = "closing" => Cardinality(Interrupts) = 1)
          /\ \A k \in Interrupts : receipts[k].seq = ordinal
Identity == /\ {receipts[k].seq : k \in Known} = 1..ordinal
            /\ \A k \in Known : receipts[k].rev \in 1..turn
Immutable == [][epoch = epoch' =>
                \A k \in Known \ Queued : receipts'[k] = receipts[k]]_vars
EventualSettlement == <>[]Complete
=====================================================================

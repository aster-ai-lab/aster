--------------------------- MODULE AgentRouting ---------------------------
EXTENDS Naturals, Sequences
CONSTANT Bound
VARIABLES trace, serial, active, pending, source, target
vars == <<trace, serial, active, pending, source, target>>

\* One reusable socket slot, one outstanding RPC. A generation is allocated
\* before authentication. Zero denotes an absent connection or request.
\* H and Q carry a valid bearer or query. B carries an invalid bearer and
\* a valid query. D has neither. C disconnects, N queues, R completes.
Events == {"H", "Q", "B", "D", "C", "N", "R"}
Opening(k) == active = 0 /\ k \in {"H", "Q", "B", "D"}
Deliver == active # 0 /\ pending # 0 /\ pending = active

Init == /\ trace = <<>>
        /\ serial = 0
        /\ active = 0
        /\ pending = 0
        /\ source = 0
        /\ target = 0

Step(k) ==
    /\ trace' = Append(trace, k)
    /\ serial' = IF Opening(k) THEN serial + 1 ELSE serial
    /\ active' = CASE Opening(k) /\ k \in {"H", "Q"} -> serial + 1
                   [] k = "C" -> 0
                   [] OTHER -> active
    /\ pending' = CASE k = "N" /\ pending = 0 -> active
                    [] k = "R" -> 0
                    [] OTHER -> pending
    /\ source' = IF k = "R" THEN pending ELSE source
    /\ target' = IF k = "R" THEN (IF Deliver THEN active ELSE 0) ELSE target

Next == IF Len(trace) < Bound THEN \E k \in Events : Step(k)
        ELSE UNCHANGED vars

NoCrossDelivery == target = 0 \/ target = source
ValidGeneration == /\ serial \in 0..Len(trace)
                   /\ active \in {0, serial}
                   /\ pending \in 0..serial
                   /\ source \in 0..serial
                   /\ target \in 0..serial
============================================================================

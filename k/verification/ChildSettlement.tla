------------------------- MODULE ChildSettlement -------------------------
EXTENDS Naturals, FiniteSets, TLC

\* The dispatcher processes notices one at a time. A worker and a canceller
\* compete for the open gate. A foreground receipt follows thread join, a
\* detached receipt acknowledges ownership at launch.
CONSTANTS Last, Quorum
Jobs == 1..Last
Detached == {Last}
Foreground == Jobs \ Detached
VARIABLES gate, acknowledged, result, reaped, released, closing, early
vars == <<gate, acknowledged, result, reaped, released, closing, early>>

Init ==
    /\ gate = [i \in Jobs |-> "open"]
    /\ acknowledged = [i \in Jobs |-> IF i \in Detached THEN 1 ELSE 0]
    /\ result = [i \in Jobs |-> "waiting"]
    /\ reaped = {}
    /\ released = FALSE /\ closing = FALSE /\ early = FALSE

Winner(i, outcome) ==
    /\ gate[i] = "open"
    /\ gate' = [gate EXCEPT ![i] = outcome]
    /\ UNCHANGED <<acknowledged, result, reaped, released, closing, early>>

Resolve(i) == \E x \in {"success", "failed", "cancelled"} : Winner(i, x)

CancelOpen(group) ==
    gate' = [i \in Jobs |-> IF i \in group /\ gate[i] = "open" THEN "cancelled" ELSE gate[i]]

Join(i) ==
    /\ gate[i] # "open" /\ i \notin reaped
    /\ reaped' = reaped \cup {i}
    /\ result' = [result EXCEPT ![i] = gate[i]]
    /\ acknowledged' = IF i \in Detached THEN acknowledged ELSE [acknowledged EXCEPT ![i] = @ + 1]
    /\ UNCHANGED <<gate, released, closing, early>>

Successful == {i \in Foreground : result[i] = "success"}
EarlyStop ==
    /\ ~early /\ ~released /\ Cardinality(Successful) >= Quorum
    /\ early' = TRUE /\ CancelOpen(Foreground)
    /\ UNCHANGED <<acknowledged, result, reaped, released, closing>>

Close ==
    /\ ~closing /\ closing' = TRUE /\ CancelOpen(Jobs)
    /\ UNCHANGED <<acknowledged, result, reaped, released, early>>

Release ==
    /\ ~released /\ \A i \in Jobs : acknowledged[i] = 1
    /\ released' = TRUE /\ UNCHANGED <<gate, acknowledged, result, reaped, closing, early>>

Done == released /\ closing /\ reaped = Jobs /\ UNCHANGED vars
Next == Done \/ (\E i \in Jobs : Resolve(i) \/ Join(i)) \/ Close \/ Release \/ EarlyStop
Spec == Init /\ [][Next]_vars /\ WF_vars(Release)
        /\ \A i \in Jobs : WF_vars(Resolve(i)) /\ WF_vars(Join(i))

NoDoubleReceipt == \A i \in Jobs : acknowledged[i] \in 0..1
NoLostOwnership == released => Foreground \subseteq reaped
NoOpeningAfterClose == closing => \A i \in Jobs : gate[i] # "open"
NoLateCancellation == \A i \in reaped : gate[i] = result[i] /\ result[i] # "waiting"
QuorumSafe == early => Cardinality(Successful) >= Quorum /\ \A i \in Foreground : gate[i] # "open"
Settles == <> (released /\ reaped = Jobs)
==========================================================================

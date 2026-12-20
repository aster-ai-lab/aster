---------------------- MODULE TraceSelection --------------------------
EXTENDS Naturals
VARIABLES highlighted, decision, first, count, sent
vars == <<highlighted,decision,first,count,sent>>
Init == /\ highlighted = 2 /\ decision = 0 /\ sent = FALSE
        /\ first = 0 /\ count = 0
Paint == /\ first' \in 0..40 /\ count' \in 0..3
         /\ UNCHANGED <<highlighted,decision,sent>>
Click(y) == /\ highlighted' = IF y >= first /\ y < first+count
                               THEN y-first+1 ELSE highlighted
            /\ UNCHANGED <<decision,sent,first,count>>
Confirm == /\ decision' = highlighted /\ sent' = TRUE
           /\ UNCHANGED <<first,count,highlighted>>
Next == IF sent THEN UNCHANGED vars
        ELSE Paint \/ (\E y \in 0..43 : Click(y)) \/ Confirm
Spec == Init /\ [][Next]_vars
Safe == /\ highlighted \in 1..3
        /\ IF sent THEN decision = highlighted ELSE decision = 0
PointerOnly == [][(decision' # decision => Confirm)]_vars
========================================================================

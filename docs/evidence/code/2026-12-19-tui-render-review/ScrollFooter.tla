----------------------------- MODULE ScrollFooter -----------------------------
EXTENDS Naturals
VARIABLES lines, height, step, offset
vars == <<lines, height, step, offset>>
Limit == IF lines > height THEN lines - height ELSE 0
Up == IF offset > step THEN offset - step ELSE 0
Down == IF offset + step < Limit THEN offset + step ELSE Limit
Init == /\ lines \in 0..60 /\ height \in 1..24 /\ step \in 1..3 /\ offset = 0
Next == /\ UNCHANGED <<lines, height, step>>
        /\ \/ /\ offset > 0 /\ offset' = Up
           \/ /\ offset < Limit /\ offset' = Down
           \/ UNCHANGED offset
Spec == Init /\ [][Next]_vars
Bounds == /\ offset \in 0..Limit
          /\ ((offset > 0) <=> (Up < offset))
          /\ ((offset < Limit) <=> (Down > offset))
          /\ (height >= lines => (Up = 0 /\ Down = 0))
=============================================================================

---------------------------- MODULE FormErrorScroll ----------------------------
EXTENDS Integers
VARIABLES rows, viewport, first, offset, phase
Min(a,b) == IF a < b THEN a ELSE b
Max(a,b) == IF a > b THEN a ELSE b
Limit == Max(0,rows-viewport)
Reveal == Min(first,Limit)
\* Each field before the first error contributes one row when actions have focus.
Init == /\ rows \in 2..24 /\ viewport \in 1..8 /\ first \in 0..(rows-2)
        /\ offset = Reveal /\ phase = "submit"
Next == /\ UNCHANGED <<rows,viewport,first>>
        /\ \/ /\ phase \in {"submit","down"} /\ offset < Limit
              /\ offset' = offset+1 /\ phase' = "down"
           \/ /\ phase \in {"submit","down"} /\ offset = Limit
              /\ offset' = offset /\ phase' = "bottom"
           \/ /\ phase \in {"bottom","up"} /\ offset > 0
              /\ offset' = offset-1 /\ phase' = "up"
           \/ /\ phase \in {"bottom","up"} /\ offset = 0
              /\ offset' = Reveal /\ phase' = "submit"
Fits == /\ offset \in 0..Limit
        /\ (phase = "submit" => offset <= first /\ first < offset+viewport)
        /\ (phase = "submit" /\ viewport >= 2 => first+1 < offset+viewport)
        /\ (phase = "bottom" => rows <= offset+viewport)
\* Liveness assumes the operator continues the down, up and resubmit sequence.
Vars == <<rows,viewport,first,offset,phase>>
Spec == Init /\ [][Next]_Vars /\ WF_Vars(Next)
Traversal == /\ []<>(phase = "bottom") /\ []<>(offset = 0)
===============================================================================

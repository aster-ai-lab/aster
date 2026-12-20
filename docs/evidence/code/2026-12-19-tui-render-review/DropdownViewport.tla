----------------------- MODULE DropdownViewport -----------------------
EXTENDS Integers
VARIABLES space, total, selected
Init == /\ space \in 0..48
        /\ total \in 1..64
        /\ selected \in 0..(total-1)
Next == UNCHANGED <<space,total,selected>>
Visible == IF space < 3 THEN 0 ELSE IF total <= space-2 THEN total ELSE space-2
Half == Visible \div 2
Offset == IF total <= Visible \/ selected < Half THEN 0
          ELSE IF selected + Half >= total THEN total - Visible
          ELSE selected - Half
Fits == /\ (Visible = 0 <=> space < 3)
        /\ (Visible > 0 => /\ Visible + 2 <= space
                            /\ Offset >= 0
                            /\ Offset <= selected
                            /\ selected < Offset + Visible
                            /\ Offset + Visible <= total
                            /\ \A y \in 0..(Visible-1): Offset + y \in 0..(total-1))
======================================================================

----------------------- MODULE ScrollbackCorners -----------------------
EXTENDS Integers
VARIABLES origin, height, first, last, cutAbove, cutBelow
EndRow == origin + height
Rows == origin..(EndRow - 1)
Init == /\ origin \in 0..4
        /\ height \in 1..42
        /\ first \in Rows
        /\ last \in first..(EndRow - 1)
        /\ cutAbove \in BOOLEAN
        /\ cutBelow \in BOOLEAN
Next == UNCHANGED <<origin, height, first, last, cutAbove, cutBelow>>
Top == IF cutAbove \/ first <= origin THEN {} ELSE {first - 1}
Bottom == IF cutBelow \/ last + 1 >= EndRow THEN {} ELSE {last + 1}
Confined == /\ (Top \cup Bottom) \subseteq Rows
            /\ (Top # {}) <=> (~cutAbove /\ first - 1 \in Rows)
            /\ (Bottom # {}) <=> (~cutBelow /\ last + 1 \in Rows)
========================================================================

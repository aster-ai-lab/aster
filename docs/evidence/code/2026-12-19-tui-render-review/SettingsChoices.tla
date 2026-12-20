---------------------------- MODULE SettingsChoices ----------------------------
EXTENDS Naturals, Sequences, FiniteSets
VARIABLES heights, room, focus, group
vars == <<heights, room, focus, group>>
Init == /\ group \in BOOLEAN
        /\ room \in 1..8
        /\ heights \in IF group THEN { [i \in 1..8 |-> 1] }
                       ELSE UNION { [1..n -> 1..5] : n \in 1..4 }
        /\ focus \in 1..Len(heights)
Next == UNCHANGED vars
RECURSIVE Sum(_, _, _)
Sum(h, i, j) == IF i > j THEN 0 ELSE h[i] + Sum(h, i+1, j)
Count == Len(heights)
Compact == /\ ~group
           /\ Sum(heights,1,Count) > room
           /\ \E i \in 1..Count : heights[i] >= room
Rows == IF Compact THEN [i \in 1..Count |-> 1] ELSE heights
More == ~group /\ Sum(Rows,1,Count) > room
Budget == IF More /\ room > 1 THEN room - 1 ELSE room
RECURSIVE Start(_)
Start(i) == IF i = Count \/ Sum(Rows,i,focus) <= Budget
            THEN i ELSE Start(i+1)
First == IF group THEN (IF focus <= room THEN 1 ELSE focus - room + 1)
         ELSE Start(1)
Visible == {i \in First..Count : Sum(Rows,First,i) <= Budget}
Fits == /\ focus \in Visible
        /\ \A i \in Visible : Sum(Rows,First,i) <= room
        /\ \A i \in 1..Count : Rows[i] >= 1
        /\ (~More /\ ~group => Cardinality(Visible) = Count)
===============================================================================

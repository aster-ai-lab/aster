----------------------- MODULE CancelTurnRows -----------------------
EXTENDS Integers
VARIABLES height, wide, origin, choice
Spare == height - 4
RowIf(p) == IF p THEN 1 ELSE 0
Start == origin + RowIf(Spare >= 4) + RowIf(Spare > 0)
                + RowIf(Spare > 1 /\ wide) + RowIf(Spare >= 3)
Init == /\ height \in 4..36
        /\ wide \in BOOLEAN
        /\ origin \in 0..12
        /\ choice \in 0..3
Next == UNCHANGED <<height, wide, origin, choice>>
Inside == /\ Start + choice \in origin..(origin + height - 1)
          /\ \A other \in 0..3 : (Start + choice = Start + other) <=> (choice = other)
====================================================================

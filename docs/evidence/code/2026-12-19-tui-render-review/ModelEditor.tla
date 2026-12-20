----------------------------- MODULE ModelEditor -----------------------------
EXTENDS Naturals
VARIABLES width, label, before, origin
vars == <<width, label, before, origin>>
Min(a,b) == IF a < b THEN a ELSE b
Init == /\ width \in 3..120 /\ label \in {11,13}
        /\ before \in 0..150 /\ origin \in {0,2,41}
Next == UNCHANGED vars
Prefix == Min(label, width - 3)
Start == origin + 2 + Prefix
Room == origin + width - Start
Cursor == Start + Min(before, Room - 1)
Fits == /\ Room > 0
        /\ origin + 2 <= Cursor /\ Cursor < origin + width
        /\ (width >= label + 3 => Prefix = label)
        /\ (before < Room => Cursor = Start + before)
        /\ (before >= Room => Cursor = origin + width - 1)
=============================================================================

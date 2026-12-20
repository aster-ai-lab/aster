-------------------- MODULE PickerFieldRows --------------------
EXTENDS Integers, Sequences
VARIABLES field, used, capacity, counts
Min(a,b) == IF a < b THEN a ELSE b
Size(i) == IF counts[i] = 0 THEN 1 ELSE counts[i]
Init == /\ counts \in [1..3 -> 0..8]
        /\ capacity \in 1..28
        /\ field = 1
        /\ used = 1
Advance == /\ field <= 3
           /\ used' = used + Min(capacity - used, Size(field))
           /\ field' = field + 1
           /\ UNCHANGED <<capacity,counts>>
Next == Advance \/ (field = 4 /\ UNCHANGED <<field,used,capacity,counts>>)
Predicted == 1 + Size(1) + Size(2) + Size(3)
Fits == /\ used \in 1..capacity
        /\ field = 4 => used = Min(Predicted,capacity)
================================================================

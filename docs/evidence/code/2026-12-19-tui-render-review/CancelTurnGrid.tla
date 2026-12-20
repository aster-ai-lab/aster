------------------------- MODULE CancelTurnGrid -------------------------
EXTENDS Integers
VARIABLES h,w,active
Init == /\ h \in 2..10
        /\ w \in 20..125
        /\ active \in 0..3
Next == UNCHANGED <<h,w,active>>
Grid == h <= 5 /\ w >= 50
Spare == IF Grid THEN h-2 ELSE h-4
Flag(p) == IF p THEN 1 ELSE 0
Single == Grid /\ Spare = 1
Title == Spare > 0 /\ ~Single
Count == Single \/ (Spare > 1 /\ w-5 >= 39)
First == IF Grid \/ active < h THEN 0 ELSE active+1-h
Start == Flag(Spare >= 4) + Flag(Title) + Flag(Count) + Flag(Spare >= 3)
Width == IF Grid THEN (w-8) \div 2 ELSE w-5
Left(i) == 2 + (IF Grid THEN (i % 2)*(Width+3) ELSE 0)
Row(i) == Start + (IF Grid THEN i \div 2 ELSE i - First)
Painted == {i \in 0..3 : i >= First /\ Row(i) < h}
Hits(i) == {j \in Painted : Row(i) = Row(j) /\ Left(i) <= Left(j)+Width+1 /\ Left(j) <= Left(i)+Width+1}
Fits == /\ active \in Painted
        /\ (Grid \/ h >= 4 => Painted = 0..3)
        /\ (w >= 50 /\ h >= 3 => Count)
        /\ \A i \in Painted : /\ Hits(i) = {i}
                              /\ Row(i) >= 0
                              /\ Left(i)+Width+1 < w
=========================================================================

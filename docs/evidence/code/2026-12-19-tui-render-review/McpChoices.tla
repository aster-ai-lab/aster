---- MODULE McpChoices ----
EXTENDS Integers
VARIABLES h, count, selected, previous
Init == /\ h \in 3..50
        /\ count \in 1..64
        /\ selected \in 0..(count-1)
        /\ previous \in {0, selected, selected \div 2, count-1}
Next == UNCHANGED <<h,count,selected,previous>>
Header == IF h < 5 THEN 1 ELSE IF h = 5 THEN 2 ELSE 3
Room == h - Header - 1
Min(a,b) == IF a < b THEN a ELSE b
Max(a,b) == IF a > b THEN a ELSE b
Offset(old, pick) == Max(Min(Min(old,Max(0,count-Room)),pick),Max(0,pick+1-Room))
Start == Offset(previous,selected)
Rows == Min(count - Start, Room)
Top == IF count >= Room THEN 0 ELSE (Room-count) \div 2
First == Top + Header
ErrorRow == First + Rows
Click(y) == Start + y - First
Fits == /\ First > 0 /\ ErrorRow < h
        /\ selected \in Start..(Start+Rows-1)
        /\ (h >= 4 /\ count >= 2) => Rows >= 2
Mapping == \A y \in First..(ErrorRow-1):
           /\ Click(y) \in 0..(count-1)
           /\ First + (Click(y)-Start) = y
           /\ Offset(Start,Click(y)) = Start
====

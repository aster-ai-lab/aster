----------------------- MODULE PermissionWindow -----------------------
EXTENDS Integers
VARIABLES count, rows, chosen, old
Min(x,y) == IF x < y THEN x ELSE y
Max(x,y) == IF x > y THEN x ELSE y
Init == /\ count \in 1..16
        /\ rows \in 1..16
        /\ chosen \in 0..(count-1)
        /\ old \in 0..16
Next == UNCHANGED <<count,rows,chosen,old>>
Start(i,offset) == IF rows >= count THEN 0
                   ELSE Min(i,Max(i+1-rows,Min(offset,count-rows)))
First == Start(chosen,old)
Visible == First..Min(count-1,First+rows-1)
Paint(i) == i-First
Hit(row) == First+row
EditorRows == IF chosen+1 = count THEN Max(1,rows-Paint(chosen)-1) ELSE 1
Fits == /\ chosen \in Visible
        /\ Paint(chosen)+EditorRows <= rows
        /\ \A i \in Visible :
            /\ Paint(i) \in 0..(rows-1)
            /\ Hit(Paint(i)) = i
            /\ Start(i,First) = First
            /\ (i > chosen => Paint(i) >= Paint(chosen)+EditorRows)
=======================================================================

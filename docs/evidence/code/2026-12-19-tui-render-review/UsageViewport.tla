------------------------- MODULE UsageViewport ------------------------------
EXTENDS Naturals
VARIABLES height, footer, rows, length, top
vars == <<height,footer,rows,length,top>>
Min(a,b) == IF a < b THEN a ELSE b
Sub(a,b) == IF a < b THEN 0 ELSE a-b
Free == height-2-footer
Tabs == Min(rows, IF Free < 5 THEN 1 ELSE Free-4)
Body == Free-Tabs-1
Last == Sub(length,Body)
Forward(n) == Min(Last,top+Min(n,Body))
Back(n) == Sub(top,Min(n,Body))
Init == /\ height \in 8..30
        /\ footer \in 1..Min(5,height-5)
        /\ rows \in 1..3
        /\ length \in 1..40
        /\ top = 0
Next == /\ UNCHANGED <<height,footer,rows,length>>
        /\ top' \in {Forward(1),Forward(3),Forward(10),Back(1),Back(3),Back(10)}
Spec == Init /\ [][Next]_vars
Visible == /\ Tabs >= 1 /\ Body >= 1 /\ top <= Last
           /\ (length <= Body => top = 0)
           /\ (top > 0 => top + Body <= length)
           /\ (top = Last => top + Body >= length)
           /\ \A n \in {1,3,10} :
              /\ Forward(n) <= top+Body
              /\ Back(n)+Body >= top
              /\ (top < Last => Forward(n) > top)
              /\ (top > 0 => Back(n) < top)
=============================================================================

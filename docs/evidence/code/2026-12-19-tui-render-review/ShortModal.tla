--------------------------- MODULE ShortModal ---------------------------
EXTENDS Naturals
VARIABLES height, pad, controls, margin, rows
vars == <<height,pad,controls,margin,rows>>
Min(a,b) == IF a < b THEN a ELSE b
Max(a,b) == IF a > b THEN a ELSE b
Init == /\ height \in 8..50 /\ pad \in 0..2 /\ controls \in 1..5
        /\ margin \in {0,4,7} /\ rows \in 3..72
Next == UNCHANGED vars
Chrome == 2 + pad + controls
Available == Max(0,height-Chrome)
Limit == Max(0,Available-3) \div 2
Base == Available - 2 * Min(margin,Limit)
Fitted == Max(margin,Max(0,Available-rows) \div 2)
Body == Available - 2 * Min(Fitted,Limit)
Fits == /\ Body >= Min(Base,rows)
        /\ Body <= Min(Base,rows+1)
        /\ (rows >= Base => Body = Base)
        /\ Body % 2 = Available % 2
=============================================================================

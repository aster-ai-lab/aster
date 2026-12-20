---------------------------- MODULE ShortPanels ----------------------------
EXTENDS Naturals, Sequences
VARIABLES width, height, kind, pad, footer
Init == /\ width \in 20..64 /\ height \in 8..18 /\ kind \in 1..6
        /\ pad \in 0..2 /\ footer \in 0..6
Next == UNCHANGED <<width,height,kind,pad,footer>>
\* Browse memory with optional Vim hint, preview, run list, active run.
Keys == CASE kind=1 -> <<1,1,1,5,1,1,1,2,3>>
          [] kind=2 -> <<1,1,1,5,1,1,1,2,3,1>>
          [] kind=3 -> <<1,1,4,3,2>>
          [] kind=4 -> <<1,1,5,1,3>>
          [] kind=5 -> <<1,1,5,1,1,1,3>>
          [] kind=6 -> <<1,1,5,5,1,1,1,3>>
Gap == IF width < 25 THEN 3 ELSE 5
RECURSIVE Rows(_,_)
Rows(keys,used) ==
    IF Len(keys)=0 THEN 1
    ELSE LET n == used + (IF used=0 THEN 0 ELSE Gap) + Head(keys)
         IN IF n <= width THEN Rows(Tail(keys),n)
            ELSE 1 + Rows(Tail(keys),Head(keys))
Min(a,b) == IF a < b THEN a ELSE b
Max(a,b) == IF a > b THEN a ELSE b
Target == IF kind=3 \/ kind=4 THEN 3 ELSE 4
Room == height - 2 - Target
Needed == Rows(Keys,0)
Reserved == Max(Needed,Min(Min(footer,Room),Needed+1))
Body == height - 2 - Reserved - Min(pad,Max(0,Room-Reserved))
Fits == /\ Reserved >= Needed
        /\ Body >= (IF kind=5 THEN 4 ELSE 3)
        /\ (Needed <= Room => Body >= Target)
=============================================================================

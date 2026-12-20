---------------------------- MODULE PickerBody ----------------------------
EXTENDS Naturals, Sequences
VARIABLES width, height, kind, pad, footer
Init == /\ width \in 20..116 /\ height \in 8..40 /\ kind \in 1..6
        /\ pad \in 0..2 /\ footer \in 0..6
Next == UNCHANGED <<width,height,kind,pad,footer>>
Keys == CASE kind=1 -> <<1,1,5,3>>
          [] kind=2 -> <<1,1,5,3,1,1,1,1>>
          [] kind=3 -> <<1,1,1,9,5,1,3>>
          [] kind=4 -> <<1,5,1,1,3>>
          [] kind=5 -> <<1,1,5,3,1,1>>
          [] kind=6 -> <<1,1,5,3,3>>
Gap == IF width < 25 THEN 3 ELSE 5
RECURSIVE Rows(_,_)
Rows(keys,used) ==
    IF Len(keys)=0 THEN 1
    ELSE LET n == used + (IF used=0 THEN 0 ELSE Gap) + Head(keys)
         IN IF n <= width THEN Rows(Tail(keys),n)
            ELSE 1 + Rows(Tail(keys),Head(keys))
Min(a,b) == IF a < b THEN a ELSE b
Max(a,b) == IF a > b THEN a ELSE b
\* A provider tab consumes two extra lines. Headers can scroll out.
Target == CASE kind=1 -> 5 [] kind=4 -> 3 [] OTHER -> 4
Room == height - 2 - Target
Needed == Rows(Keys,0)
Reserved == Max(Needed,Min(Min(footer,Room),Needed+1))
Body == height - 2 - Reserved - Min(pad,Max(0,Room-Reserved))
Fits == /\ Reserved >= Needed
        /\ Body >= (IF kind=1 THEN 5 ELSE IF kind=6 THEN 4 ELSE 3)
        /\ (Needed <= Room => Body >= Target)
=============================================================================

-------------------------- MODULE ShortcutDetail --------------------------
EXTENDS Integers, Sequences
VARIABLES width, height, pad, extra, host
Init == /\ width \in 20..76 /\ height \in 8..20 /\ pad \in 0..1
        /\ extra \in 0..2 /\ host \in 0..1
Next == UNCHANGED <<width,height,pad,extra,host>>
Min(a,b) == IF a < b THEN a ELSE b
Max(a,b) == IF a > b THEN a ELSE b
RECURSIVE Rows(_,_,_,_)
Rows(keys,used,w,gap) ==
    IF Len(keys)=0 THEN 1
    ELSE LET n == used + (IF used=0 THEN 0 ELSE gap) + Head(keys)
         IN IF n <= w THEN Rows(Tail(keys),n,w,gap)
            ELSE 1 + Rows(Tail(keys),Head(keys),w,gap)
\* Scrolling detail, four or more wrapped lines, with optional embedded title.
Room == height - (2-host) - 4
Full == Rows(<<8,1,1,14>>,0,width,5)
Needed == IF Full <= Room THEN Full
          ELSE Rows(<<3,1,1,8>>,0,width+extra,IF width+extra < 25 THEN 3 ELSE 5)
Foot == Max(Needed,Min(Min(Full+1,Room),Needed+1))
Body == height - (2-host) - Foot - Min(pad,Max(0,Room-Foot))
Fits == /\ Foot >= Needed /\ Body >= 4
===========================================================================

------------------------ MODULE ScrollbackSpacing ------------------------
EXTENDS Integers
VARIABLES width, left, right, gap, compact
Init == /\ width \in 0..160
        /\ left \in 0..8
        /\ right \in 0..8
        /\ gap \in 0..3
        /\ compact \in BOOLEAN
Next == UNCHANGED <<width, left, right, gap, compact>>
Min(a,b) == IF a < b THEN a ELSE b
Max(a,b) == IF a > b THEN a ELSE b
Fits(w) == w >= 19 + Min(1,left) + Min(1,right)
Budget(w) == Max(0,w-19)
L(w) == IF Fits(w) THEN Min(left,Max(1,Budget(w)-Min(1,right))) ELSE left
R(w) == IF Fits(w) THEN Min(right,Max(1,Budget(w)-L(w)))
        ELSE Min(right,Max(0,w-18-left))
Body(w) == Max(0,w-1-L(w)-R(w))
\* One left margin and a rightmost scrollbar column.
Available(t) == Max(0,t-2)
Requested(t) == Max(0,Available(t)-gap)
CompactGap(w) == IF gap > 0 /\ L(w) < left /\ L(Max(0,w-1)) = left
                 THEN 1 ELSE 0
Gap(t) == IF compact THEN CompactGap(Available(t))
          ELSE IF Body(Requested(t)) < 17 \/ L(Requested(t)) < left
          THEN Max(0,gap-1) ELSE gap
Entry(t) == Max(0,Available(t)-Gap(t))
Inside == /\ Gap(width) \in 0..gap
          /\ Entry(width) \in Requested(width)..Available(width)
          /\ L(width) \in Min(1,left)..left
          /\ R(width) \in 0..right
          /\ (Fits(width) => /\ Body(width) >= 18
                              /\ R(width) >= Min(1,right))
          /\ (~Fits(width) => L(width) = left)
          /\ Body(width) >= Max(0,width-1-left-right)
          /\ (width >= 1 + left + right =>
                Body(width) + L(width) + R(width) + 1 = width)
Stable == /\ (compact /\ Gap(width) > 0 =>
                /\ Gap(width) = 1
                /\ L(Entry(width)) = left
                /\ L(Available(width)) < left)
          /\ Body(width+1) >= Body(width)
          /\ Body(Entry(width+1)) >= Body(Entry(width))
          /\ (width >= 22 /\ left = 2 /\ right = 2 /\ gap = 1 =>
               /\ L(Entry(width)) = 2
               /\ Body(Entry(width)) >= 17
               /\ (width >= 24 => Body(Entry(width)) >= 18))
=========================================================================

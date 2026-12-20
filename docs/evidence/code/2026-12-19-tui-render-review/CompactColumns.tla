-------------------------- MODULE CompactColumns --------------------------
EXTENDS Integers
VARIABLES width, left, right, kind
Init == /\ width \in 0..120
        /\ kind \in {"scroll","picker"}
        /\ left \in 0..(IF kind="scroll" THEN 8 ELSE 24)
        /\ right \in 0..(IF kind="scroll" THEN 8 ELSE 24)
Next == UNCHANGED <<width,left,right,kind>>
Min(a,b) == IF a < b THEN a ELSE b
Max(a,b) == IF a > b THEN a ELSE b
Wide(w) == w >= 19 + Min(left,1) + Min(right,1)
L(w) == IF Wide(w) THEN Min(left,Max(1,w-19-Min(1,right)))
        ELSE IF w < 18 THEN left ELSE Min(left,w-18)
R(w) == IF Wide(w) THEN Min(right,Max(1,w-19-L(w)))
        ELSE Min(right,Max(0,w-18-L(w)))
Body(w) == Max(0,w-1-L(w)-R(w))
Insets == kind="scroll" =>
    /\ Body(width) <= Body(width+1)
    /\ (width >= 18 => Body(width) >= 17)
    /\ L(width) \in 0..left /\ R(width) \in 0..right
    /\ (width >= 21 => Body(width) >= 18)
    /\ (width >= 19+left+right => L(width)=left /\ R(width)=right)
\* Compact mode with a requested separator. With no request, Insets applies directly.
Gap(w) == IF w > 18 /\ L(w) < left /\ L(w-1) = left THEN 1 ELSE 0
CompactGap == kind="scroll" /\ width >= 18 =>
    /\ Body(width - Gap(width)) >= 17
    /\ Body(width - Gap(width)) <= Body(width+1 - Gap(width+1))
Key == Min(right,Max(width \div 2,width-left))
Label == Min(left,width-Key)
Picker == kind="picker" =>
    /\ Label + Key <= width
    /\ Label >= Min(left,width - width \div 2)
    /\ (left+right <= width => Label=left /\ Key=right)
============================================================================

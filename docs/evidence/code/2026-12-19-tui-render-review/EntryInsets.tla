------------------------- MODULE EntryInsets -------------------------
EXTENDS Integers
VARIABLES width, left, right
Init == /\ width \in 0..160
        /\ left \in 0..8
        /\ right \in 0..8
Next == UNCHANGED <<width, left, right>>
Min(a,b) == IF a < b THEN a ELSE b
Max(a,b) == IF a > b THEN a ELSE b
Budget(w) == Max(w - 1 - 18, 0)
L(w) == Min(left, Max(1, Budget(w) - Min(1,right)))
R(w) == Min(right, Max(1, Budget(w) - L(w)))
Body(w) == Max(0, w - 1 - L(w) - R(w))
Fits(w) == w >= 19 + Min(1,left) + Min(1,right)
EntryLeft(w) == IF Fits(w) THEN L(w) ELSE left
EntryRight(w) == IF Fits(w) THEN R(w) ELSE right
EntryBody(w) == Max(0, w - 1 - EntryLeft(w) - EntryRight(w))
Stable == /\ EntryBody(width+1) >= EntryBody(width)
          /\ (Fits(width) => EntryBody(width) >= 18)
          /\ (~Fits(width) => /\ EntryLeft(width) = left
                              /\ EntryRight(width) = right)
          /\ EntryBody(width) >= Max(0,width - 1 - left - right)
          /\ (width >= 1 + left + right =>
                   EntryBody(width) + EntryLeft(width) + EntryRight(width) + 1 = width)
Safe == /\ L(width) \in Min(1,left)..left
        /\ R(width) \in Min(1,right)..right
        /\ Body(width+1) \in Body(width)..(Body(width)+1)
        /\ (width >= 21 => Body(width) >= 18)
        /\ (width >= 19 + left + right => /\ left = L(width)
                                          /\ right = R(width))
        /\ (width >= 3 => Body(width) + L(width) + R(width) + 1 = width)
=======================================================================

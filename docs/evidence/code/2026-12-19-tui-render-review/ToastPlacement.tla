-------------------------- MODULE ToastPlacement --------------------------
EXTENDS Integers
VARIABLES width, height, text, occupied

\* Occupied rows intersect the right-aligned, padded message.
Init == /\ width \in 5..28
        /\ height \in 1..7
        /\ text \in 0..(width-4)
        /\ occupied \in SUBSET (0..(height-1))
Next == UNCHANGED <<width, height, text, occupied>>
Span == text+2
X == width-Span-1
Rows == 0..(height-1)
Free == Rows \ occupied
Y == IF Free = {} THEN height-1
     ELSE CHOOSE y \in Free : \A r \in Free : r <= y
Fits == /\ X >= 1
        /\ X + Span < width
        /\ Y \in Rows
AvoidOccupied == IF Free = {} THEN Y = height-1
                 ELSE /\ Y \notin occupied
                      /\ ((Y+1)..(height-1)) \subseteq occupied
=============================================================================

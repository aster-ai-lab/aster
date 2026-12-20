-------------------------- MODULE HistoryHeight --------------------------
EXTENDS Integers
VARIABLES total, previous, current, offset
\* Same width, non-following, with no pending content mutation.
MaxOffset(h) == IF total > h THEN total - h ELSE 0
Init == /\ total \in 0..48
        /\ previous \in {1, 8, 18, 22, 34, 36, 40}
        /\ current \in 0..40
        /\ offset \in 0..MaxOffset(previous)
Next == UNCHANGED <<total, previous, current, offset>>
AtTail == offset > 0 /\ offset = MaxOffset(previous)
Position == IF current = previous THEN offset
            ELSE IF AtTail THEN MaxOffset(current)
            ELSE IF offset > MaxOffset(current) THEN MaxOffset(current)
            ELSE offset
InBounds == Position \in 0..MaxOffset(current)
StaysAtTail == AtTail => Position = MaxOffset(current)
PreservesTop == (~AtTail /\ offset <= MaxOffset(current)) => Position = offset
ClampsOverflow == (offset + current > total) => Position = MaxOffset(current)
==========================================================================

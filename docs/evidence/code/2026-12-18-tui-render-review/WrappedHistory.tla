---- MODULE WrappedHistory ----
\* One non-empty selectable paragraph with arbitrary soft-wrap breaks.
\* Byte positions of row starts include the joiners used when copying.
\* Viewport rows exclude chrome. No gaps, padding, mutation, lazy heights
\* or automatic follow are modeled. One reflow per initial state.
EXTENDS Naturals, FiniteSets
CONSTANT Bytes
VARIABLES oldRows, rows, height, top, newHeight, anchored, done
Breaks == { {0} \cup bs : bs \in SUBSET (1..(Bytes-1)) }
LastTop(rs, h) == IF Cardinality(rs) > h THEN Cardinality(rs) - h ELSE 0
Rank(rs, pos) == Cardinality({b \in rs : b <= pos}) - 1
Start(rs, n) == CHOOSE b \in rs : Rank(rs,b) = n
ManualBottom == top > 0 /\ top = LastTop(oldRows, height)
Init == /\ oldRows \in Breaks
        /\ rows \in Breaks
        /\ height \in 1..3
        /\ newHeight \in 1..3
        /\ top \in 0..LastTop(oldRows, height)
        /\ anchored = 0
        /\ done = FALSE
Next == LET firstByte == Start(oldRows, top)
            wraps == {b \in rows : b > 0 /\ b <= firstByte}
            target == Cardinality(wraps)
            limit == LastTop(rows,newHeight)
        IN /\ anchored' = IF ManualBottom \/ target > limit THEN limit ELSE target
           /\ done' = TRUE
           /\ UNCHANGED <<oldRows, rows, height, top, newHeight>>
InBounds == done => anchored \in 0..LastTop(rows,newHeight)
KeepBottom == done /\ ManualBottom => anchored = LastTop(rows,newHeight)
KeepText == done /\ ~ManualBottom =>
    LET firstByte == Start(oldRows,top)
    IN /\ Start(rows,anchored) <= firstByte
       /\ \A b \in rows : Rank(rows,b) >= anchored + newHeight => b > firstByte
====

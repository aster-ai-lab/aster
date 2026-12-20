------------------------ MODULE QuotedTaskInset ------------------------
EXTENDS Integers, Sequences
VARIABLES path, width
Kinds == {"quote", "bullet", "number"}
Init == /\ path \in UNION {[1..n -> Kinds] : n \in 0..3}
        /\ width \in 1..88
Next == UNCHANGED <<path, width>>

\* One container per source token in the screenshot corpus.
RECURSIVE Cells(_), Last(_, _)
Cells(n) == IF n = 0 THEN 0 ELSE
    Cells(n-1) + (IF path[n] = "number" THEN 4 ELSE 2)
Last(n, quote) == IF n = 0 THEN 0 ELSE
    IF (path[n] = "quote") = quote THEN n ELSE Last(n-1, quote)

Parent == Last(Len(path), FALSE)
Outer == Last(Parent, TRUE)
Anchor == IF Outer = 0 THEN 2 ELSE Cells(Outer)
InnerRails == Len(path) - Parent
Original == Cells(Len(path)) + 6
Move == Parent > 0 /\ Original + 6 > width /\ Anchor < Cells(Parent)
Body == IF Move THEN Anchor + 2 * InnerRails + 6 ELSE Original

Safe == /\ Body <= Original
        /\ Body >= 6
        /\ Body >= 6 + Cells(Outer) + 2 * InnerRails
        /\ (width >= 18 => width - Body >= 6)
        /\ (width >= Original + 6 => Body = Original)
=======================================================================

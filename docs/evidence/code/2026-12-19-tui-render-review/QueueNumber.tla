----------------------------- MODULE QueueNumber -----------------------------
EXTENDS Integers
VARIABLES width, digits, rights
Init == /\ width \in 1..120
        /\ digits \in 1..5
        /\ rights \in 0..7
Next == UNCHANGED <<width, digits, rights>>
Cancel == IF rights % 2 = 1 /\ width >= 8 THEN 8 ELSE 0
Send == IF rights % 4 >= 2 /\ width - Cancel >= 10 THEN 10 ELSE 0
Edit == IF rights >= 4 /\ width - Cancel - Send >= 6 THEN 6 ELSE 0
Flag(n) == IF n > 0 THEN 1 ELSE 0
Count == Flag(Cancel) + Flag(Send) + Flag(Edit)
Remaining == width - Cancel - Send - Edit
Space == Remaining - (digits + 4)
Gaps == IF Space >= Count THEN Count ELSE Flag(Space)
Cleared == Count > 0 /\ Remaining > 0 /\ Remaining < digits + 1
Visible == IF Cleared THEN 0 ELSE Remaining - Gaps
Fits == /\ Remaining >= Gaps
        /\ Count > 0 => (Visible = 0 \/ Visible >= digits + 1)
        /\ Cleared => Gaps = 0
        /\ Remaining >= digits + 1 => Visible >= digits + 1
=============================================================================

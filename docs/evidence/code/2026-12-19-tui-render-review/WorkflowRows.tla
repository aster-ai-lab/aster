--------------------------- MODULE WorkflowRows ------------------------------
EXTENDS Naturals
VARIABLES body, status, phases, selected, viewport
Gap == IF body >= 6 + status THEN 1 ELSE 0
First == 2 + Gap + status + 1
Rows == body - First
Limit == IF phases > Rows THEN phases - Rows ELSE 0
Adjust(old, sel) ==
    LET top == IF old > Limit THEN Limit ELSE old
    IN IF phases <= Rows THEN 0
       ELSE IF sel < top THEN sel
       ELSE IF sel >= top + Rows THEN sel + 1 - Rows
       ELSE top
Init == /\ body \in 5..40
        /\ status \in 0..1
        /\ phases \in 1..30
        /\ selected = 0
        /\ viewport = 0
Next == /\ UNCHANGED <<body, status, phases>>
        /\ selected' \in {IF selected = 0 THEN 0 ELSE selected-1,
                          IF selected+1 = phases THEN selected ELSE selected+1}
        /\ viewport' = Adjust(viewport, selected')
Spec == Init /\ [][Next]_<<body, status, phases, selected, viewport>>
Fits == /\ Rows >= 1
        /\ (body >= 5 + status => Rows >= 2)
        /\ selected \in 0..(phases-1)
        /\ viewport \in 0..Limit
        /\ selected \in viewport..(viewport+Rows-1)
        /\ First + selected - viewport < body
==============================================================================

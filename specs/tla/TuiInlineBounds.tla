------------------------- MODULE TuiInlineBounds -------------------------
EXTENDS Naturals

\* Heights are relative to the top of the live region. The buffer may
\* shrink after measurement. A separate status paint can have a stale y.
CONSTANT Limit
VARIABLES measured, buffer, requested, panel, overlay, body
vars == <<measured, buffer, requested, panel, overlay, body>>
Inputs ==
    /\ measured \in 0..Limit
    /\ buffer \in 0..Limit
    /\ requested \in 0..Limit
    /\ panel \in {"modal", "info", "overlay"}
    /\ overlay \in 1..Limit
    /\ body \in 1..Limit
Next == UNCHANGED vars

Min(a, b) == IF a < b THEN a ELSE b
Sub(a, b) == IF a > b THEN a - b ELSE 0
Height == Min(measured, buffer)
Status == IF Height > 1 THEN 1 ELSE 0
Script == Min(requested, Sub(Height, Status + 1))
Free == Sub(Height, Status + Script + 1)
Below == CASE panel = "modal" -> 0
           [] panel = "info" -> Min(1, Free)
           [] OTHER -> Min(overlay, Free)
Available == Sub(Height, Status + Script + Below)
Input == IF Height = 0 THEN 0 ELSE IF Available = 0 THEN 1 ELSE Min(body, Available)
Tail == Sub(Available, Input)
EndRow == Tail + Status + Input + Below + Script

\* Status painter runs independently of the layout. Its starting row
\* is the old measurement and can already be outside the buffer.
Painted == Min(requested, Sub(buffer, measured))
InvStatusInBounds == Painted = 0 \/ measured + Painted <= buffer
InvInputVisible == Height = 0 \/ Input >= 1
InvFits == EndRow = Height /\ EndRow <= buffer
=============================================================================

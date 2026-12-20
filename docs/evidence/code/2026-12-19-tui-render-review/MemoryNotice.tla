--------------------------- MODULE MemoryNotice -----------------------------
EXTENDS Naturals
VARIABLES height, footer, pad, rows, status, full
vars == <<height, footer, pad, rows, status, full>>
Min(a, b) == IF a < b THEN a ELSE b
Room == height - 5
Gap == IF Room < footer THEN 0 ELSE 1
Top == IF Room > footer THEN pad ELSE 0
Chrome == 2 + Top + (footer - 1) + Gap
Free == height - Chrome
Margin == IF full THEN 0 ELSE
    Min((Free - Min(Free, rows+1)) \div 2, (Free - 3) \div 2)
Body == Free - Margin * 2
Init == /\ height \in 8..60
        /\ footer \in 2..4
        /\ pad \in 0..1
        /\ rows \in 1..32
        /\ status = 0
        /\ full = FALSE
Next == /\ UNCHANGED <<height, footer, pad, rows>>
        /\ \/ /\ status' = 1-status /\ UNCHANGED full
           \/ /\ full' = ~full /\ UNCHANGED status
Spec == Init /\ [][Next]_vars
Fits == /\ Body >= 3
        /\ (height >= 5 + pad + footer => Chrome = 2 + pad + footer)
        /\ (height < 5 + pad + footer => Free = 3)
        /\ (full => Body = Free)
        /\ (rows+1 <= Free => rows <= Body - status)
        /\ (~full => Body <= IF rows < 2 THEN 4 ELSE rows+2)
        /\ 2*Margin + Body + Chrome = height
Stable == [][status' # status => Margin' = Margin]_vars
=============================================================================

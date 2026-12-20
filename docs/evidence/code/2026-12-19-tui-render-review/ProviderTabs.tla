------------------------- MODULE ProviderTabs ---------------------------------
EXTENDS Naturals
VARIABLES height, footer, rows, active
vars == <<height,footer,rows,active>>
Min(a,b) == IF a < b THEN a ELSE b
Sub(a,b) == IF a < b THEN 0 ELSE a-b
Visible == Min(rows, Sub(height,footer+6))
First == Min(Sub(active,Visible \div 2), rows-Visible)
After == First+Visible
Body == height-2-footer-Visible-1
Init == /\ height \in 10..40
        /\ footer \in 2..3
        /\ rows \in 1..32
        /\ active = 0
Next == /\ UNCHANGED <<height,footer,rows>>
        /\ active' \in {IF First > 0 THEN First-1 ELSE active,
                          IF After < rows THEN After ELSE active,
                          (active+1) % rows}
Spec == Init /\ [][Next]_vars
Fits == /\ Visible >= 1 /\ Body >= 3
        /\ First <= active /\ active < After /\ After <= rows
        /\ (First > 0 => First-1 < active)
        /\ (After < rows => After > active)
=============================================================================

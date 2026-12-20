-------------------------- MODULE DashboardHeight --------------------------
EXTENDS Naturals
VARIABLES height, footer, tabs, lines, compact
vars == <<height, footer, tabs, lines, compact>>
Init == /\ height \in 16..60 /\ footer \in 1..5
        /\ tabs \in 1..3 /\ lines \in 1..40 /\ compact \in BOOLEAN
Next == UNCHANGED vars
Min(a,b) == IF a < b THEN a ELSE b
Max(a,b) == IF a > b THEN a ELSE b
Margin == IF compact THEN 0 ELSE Min(2, (Max(height,footer+12)-footer-12) \div 2)
Chrome == 2 + tabs + 1 + footer
Cap(n) == Min(30, Max(16, Chrome + n))
Outer(n) == Min(height, Cap(n) + 2*Margin)
Popup(n) == Outer(n) - 2*Margin
Top(n) == (height - Outer(n)) \div 2 + Margin
Bottom(n) == height - Top(n) - Popup(n)
Body == Popup(lines) - Chrome
Fits == /\ Body >= 5
        /\ Popup(lines) <= 30
        /\ Bottom(lines) \in Top(lines)..(Top(lines)+1)
        /\ Body >= Min(lines, Min(30, height - 2*Margin) - Chrome)
        /\ (lines + Chrome <= 16 => Popup(lines) = Popup(1))
        /\ (lines + Chrome >= 16 => Body <= lines)
=============================================================================

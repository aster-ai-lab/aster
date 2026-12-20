----------------------------- MODULE SessionList -----------------------------
EXTENDS Naturals
VARIABLES height, pad, controls, sessions, groups, preview
vars == <<height, pad, controls, sessions, groups, preview>>
Max(a,b) == IF a > b THEN a ELSE b
Min(a,b) == IF a < b THEN a ELSE b
Init == /\ height \in 10..60 /\ pad \in 0..1 /\ controls \in 1..5
        /\ sessions \in 0..6 /\ groups \in 0..sessions
        /\ (groups = 0) = (sessions = 0)
        /\ preview \in BOOLEAN /\ (preview => sessions > 0)
Spec == Init /\ [][UNCHANGED vars]_vars
\* Borders, top padding, control rows and the blank row above them.
Free == height - (2 + pad + controls + 1)
\* Single-column collapsed entries or a metadata-only preview.
List == IF sessions = 0 THEN 3 ELSE 2 + groups + sessions + (groups - 1)
Need == IF preview THEN Max(9,List) ELSE List
Outer == IF pad = 0 THEN 0 ELSE Min(4,Max(0,Free - 7) \div 2)
Margin == Max(Outer,Max(0,Free - Need) \div 2)
Body == Free - 2 * Margin
Layout == /\ Body >= Min(Min(7,Need),Free)
          /\ (Free >= 2 * Outer + Need => Body \in Need..(Need + 1))
          /\ (Free < Need => Margin = Outer)
          /\ (Body >= Need => Body - Need <= 1)
=============================================================================

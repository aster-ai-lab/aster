---- MODULE UsageChart ----
EXTENDS Integers
VARIABLE width, height, chrome, margin
Init == /\ width \in 1..100
        /\ height \in 6..50
        /\ chrome \in 4..12
        /\ margin \in 0..2
Next == UNCHANGED <<width, height, chrome, margin>>
Columns == IF width < 50 THEN 10 ELSE 20
Rows == 100 \div Columns
Room == height - 2 * margin
Cap == IF Room < 30 THEN Room ELSE 30
Display == Cap - chrome >= Rows /\ width >= 2 * Columns - 1
Fits == Display => /\ Rows * Columns = 100
                   /\ Rows + chrome + 2 * margin <= height
                   /\ 2 * Columns - 1 <= width
                   /\ Rows + chrome <= 30
NoPartial == ~Display => (Rows + chrome > Room \/ 2 * Columns - 1 > width)
====

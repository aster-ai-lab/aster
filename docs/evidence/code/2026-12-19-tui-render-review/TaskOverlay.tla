-------------------------- MODULE TaskOverlay --------------------------
EXTENDS Integers
VARIABLES width, buttons, timer, count
Init == /\ width \in 0..120 /\ buttons \in {3,6}
        /\ timer \in 1..16 /\ count \in 0..14
Next == UNCHANGED <<width,buttons,timer,count>>
Show == width >= buttons + 2 + 3
Budget == width - buttons - 2 - 5 - 1
TimeCols == IF timer <= Budget THEN timer ELSE 0
CountCols == IF timer + count <= Budget THEN count ELSE 0
Gap == IF width > buttons + 2 + 3 THEN 1 ELSE 0
Label == width - buttons - TimeCols - CountCols - Gap - 2
Fits == Show => /\ Label >= 3
                /\ (TimeCols > 0 => Label >= 5 /\ Gap = 1)
                /\ (CountCols > 0 => TimeCols = timer)
                /\ (Gap = 0 => Label = 3)
=======================================================================

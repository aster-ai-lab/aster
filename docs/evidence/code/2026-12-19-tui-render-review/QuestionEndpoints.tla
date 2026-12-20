-------------------- MODULE QuestionEndpoints --------------------
EXTENDS Integers
VARIABLES rows, offset
Init == /\ rows \in 2..400
        /\ offset \in 0..(rows - 1)
Total == rows + 1
Maximum == Total - 1 - 1
Arrow == IF offset = 0 THEN "down" ELSE "up"
Jump == IF offset = 0 THEN Maximum ELSE 0
Next == /\ rows' = rows
        /\ offset' = Jump
Fits == /\ offset \in 0..(rows - 1)
        /\ Jump # offset
        /\ (Arrow = "down" => Jump = rows - 1)
        /\ (Arrow = "up" => Jump = 0)
=================================================================

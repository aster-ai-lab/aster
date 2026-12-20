----------------------- MODULE MinimalList -----------------------
EXTENDS Integers
VARIABLES ceiling, body, width, resume
Init == /\ ceiling \in 0..48
        /\ body \in 0..64
        /\ width \in {8,9,10,11,12,13,14,15,16,17,18,19,20,40,80}
        /\ resume \in BOOLEAN
Next == UNCHANGED <<ceiling, body, width, resume>>
Wanted == IF body = 0 THEN 5 ELSE 4 + body
Height == IF ceiling < Wanted THEN ceiling ELSE Wanted
Title == IF resume THEN IF width >= 15 THEN 14 ELSE 6
         ELSE IF width >= 19 THEN 18 ELSE IF width >= 12 THEN 11 ELSE 3
Top == 1 + (IF Height >= 4 THEN 1 ELSE 0) + (IF Height >= 5 THEN 1 ELSE 0)
Footer == Height - 1
Fits == /\ Height <= ceiling
        /\ Title + 1 <= width
        /\ (Height >= 3 => /\ Top >= 1
                            /\ Top < Footer
                            /\ Footer - Top >= 1
                            /\ (Height >= 5 => Footer - Top = Height - 4))
        /\ (Height = 2 => /\ Footer > 0
                           /\ (IF width >= 11 THEN 10 ELSE 3) + 1 <= width)
======================================================================

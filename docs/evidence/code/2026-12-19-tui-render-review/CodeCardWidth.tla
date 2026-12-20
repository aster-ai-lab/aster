---------------------- MODULE CodeCardWidth ----------------------
EXTENDS Integers
VARIABLES width, rail, text
Init == /\ width \in 1..160
        /\ rail \in 0..12
        /\ rail < width
        /\ text \in 0..200
Next == UNCHANGED <<width, rail, text>>
Min(a,b) == IF a < b THEN a ELSE b
Available == width - rail
Pad == IF Available <= 12 THEN 0 ELSE Min(2, (Available - 12) \div 2)
Columns == Available - 2*Pad
Painted == rail + Pad + Min(Columns,text)
Fits == /\ Columns >= Min(12, Available)
        /\ Painted + Pad <= width
        /\ (Available >= 16 => Pad = 2)
        /\ (Available <= 13 => Pad = 0)
==================================================================

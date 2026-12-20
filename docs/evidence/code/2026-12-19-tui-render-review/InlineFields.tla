---------------------- MODULE InlineFields ----------------------
EXTENDS Integers
VARIABLES width, used, full, short
Init == /\ width \in 0..100
        /\ used \in 0..width
        /\ full \in {4,5,6,8,11,16,17,24,40}
        /\ short \in {0,1,3,4,5,6,11}
Next == UNCHANGED <<width, used, full, short>>
Gap == IF used = 0 THEN 0 ELSE 3
Free == width - used - Gap
Field == IF full <= Free THEN full ELSE IF short <= Free THEN short ELSE 0
EndPos == IF Field = 0 THEN used ELSE used + Gap + Field
Fits == /\ EndPos \in used..width
        /\ (EndPos = used <=> Field = 0)
        /\ (Field > 0 => Field \in {full, short})
        /\ (Field > 0 /\ used > 0 => EndPos - used > 3)
=================================================================

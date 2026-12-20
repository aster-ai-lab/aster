------------------------- MODULE TipFit -------------------------
EXTENDS Integers
VARIABLES width, lengths
action == lengths[1]
suffix == lengths[2]
full == lengths[3]
Init == /\ width = 0
        /\ lengths \in {
           <<6,5,30>>, <<9,5,43>>, <<6,12,36>>, <<5,9,26>>,
           <<6,12,76>>, <<13,0,33>>, <<7,10,34>>, <<5,8,57>>}
Next == /\ UNCHANGED lengths
        /\ width' = IF width < 100 THEN width+1 ELSE width
Paint == IF full <= width THEN full
         ELSE IF action+suffix <= width THEN action+suffix
         ELSE IF action <= width THEN action ELSE 0
Whole == /\ Paint <= width
         /\ (width >= action => Paint >= action)
         /\ (Paint < full => Paint \in {0, action, action+suffix})
============================================================

------------------------ MODULE QuestionEnter ------------------------
EXTENDS Integers
VARIABLES tab, count, editing, freeform, click
Init == /\ count \in 1..8
        /\ tab \in 1..count
        /\ editing \in BOOLEAN
        /\ freeform \in BOOLEAN
        /\ editing => freeform
        /\ click \in BOOLEAN
Next == UNCHANGED <<tab, count, editing, freeform, click>>
Label == IF ~editing /\ freeform THEN "edit"
         ELSE IF tab >= count THEN "submit"
         ELSE IF editing THEN "next" ELSE "select"
Enter(inEditor) == IF inEditor
                   THEN IF tab = count THEN "submit" ELSE "next"
                   ELSE IF freeform THEN "edit"
                        ELSE IF tab < count THEN "select" ELSE "submit"
Dispatched == Enter(editing)
Consistent == /\ Label = Dispatched
              /\ (click /\ editing) => Dispatched # "edit"
=====================================================================

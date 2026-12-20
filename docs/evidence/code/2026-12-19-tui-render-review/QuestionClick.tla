------------------------- MODULE QuestionClick -------------------------
EXTENDS Integers
VARIABLES button, draft, marked
Init == /\ button \in {"Enter", "Previous", "Next"}
        /\ draft \in {"empty", "blank", "text"}
        /\ marked \in BOOLEAN
Next == UNCHANGED <<button, draft, marked>>
Precommit == button # "Enter"
Committed == Precommit \/ (button = "Enter" /\ ~Precommit)
Selected == IF Committed THEN draft = "text" ELSE marked
Outcome == IF Precommit
           THEN IF button = "Enter" THEN "edit" ELSE "navigate"
           ELSE IF button = "Enter" THEN "submit" ELSE "type"
Consistent == /\ Outcome = (IF button = "Enter" THEN "submit" ELSE "navigate")
              /\ Selected = (draft = "text")
========================================================================

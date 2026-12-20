--------------------- MODULE PromptGhost ---------------------
EXTENDS Integers
VARIABLES focused, hint, empty, voice, shell, prediction, width
Init == /\ focused \in BOOLEAN /\ hint \in BOOLEAN /\ empty \in BOOLEAN
        /\ voice \in BOOLEAN /\ shell \in BOOLEAN /\ prediction \in BOOLEAN
        /\ width = 0
Next == /\ UNCHANGED <<focused, hint, empty, voice, shell, prediction>>
        /\ width' = IF width < 80 THEN width + 1 ELSE width
\* Model eligible suggestions at the end of the draft, with no slash menu.
Visible == prediction /\ ~shell
Placeholder == empty /\ width > 0 /\ ~voice
               /\ (~focused \/ (hint /\ ~shell /\ ~Visible))
Suggested == focused /\ ~voice /\ (shell \/ Visible)
Cells(start, length) == (start..(start+length-1)) \cap (0..(width-1))
ClashFree ==
    LET label == IF Placeholder THEN Cells(IF focused THEN 1 ELSE 0, 15) ELSE {}
        ghost == IF Suggested THEN Cells(0, IF shell THEN 2 ELSE 4) ELSE {}
    IN /\ label \cap ghost = {}
       /\ (Suggested => label = {})
       /\ (empty /\ focused /\ hint /\ ~voice /\ ~Suggested /\ width >= 2
           => 1 \in label)
       /\ (empty /\ ~focused /\ ~voice /\ width > 0 => 0 \in label)
=============================================================

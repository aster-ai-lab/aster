------------------------ MODULE ShellDraft ------------------------
VARIABLES mode, draft, chat, blocked
vars == <<mode, draft, chat, blocked>>
Modes == {"Normal","Bash","Remember"}
Init == /\ mode = "Normal" /\ draft = "Empty" /\ chat = "Empty"
        /\ blocked \in BOOLEAN
TypeDraft == /\ draft = "Empty"
             /\ mode' \in Modes /\ draft' = mode'
             /\ UNCHANGED <<chat, blocked>>
Clear == /\ draft' = "Empty" /\ mode' = "Normal"
         /\ UNCHANGED <<chat, blocked>>
Submit == /\ draft # "Empty"
          /\ IF mode = "Bash" /\ blocked THEN UNCHANGED vars
             ELSE /\ chat' = IF mode = "Normal" THEN draft ELSE chat
                  /\ draft' = "Empty" /\ mode' = "Normal" /\ blocked' = blocked
Interject == IF mode = "Normal" THEN Submit ELSE UNCHANGED vars
Next == TypeDraft \/ Clear \/ Submit \/ Interject
NoLeak == chat \in {"Normal", "Empty"}
Typed == draft = "Empty" \/ draft = mode
==================================================================

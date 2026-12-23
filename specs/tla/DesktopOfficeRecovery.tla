----------------------- MODULE DesktopOfficeRecovery -------------------------
EXTENDS Naturals
\* Zero is an empty slot. Distinct values model content, not edit counts.
Values == 1..3
VARIABLES disk, base, text, tag, backup, phase
vars == <<disk, base, text, tag, backup, phase>>
Init == /\ disk = 1 /\ base = disk /\ text = disk
        /\ tag = 0 /\ backup = 0 /\ phase = "editing"
Edit(v) == /\ phase = "editing" /\ text' = v
           /\ UNCHANGED <<disk, base, tag, backup, phase>>
External(v) == /\ disk' = v /\ UNCHANGED <<base, text, tag, backup, phase>>
Put == /\ phase = "editing" /\ text # base
       /\ tag' = base /\ backup' = text
       /\ UNCHANGED <<disk, base, text, phase>>
\* A crash before a durable operation retains the preceding acknowledged state.
Restart == /\ base' = disk /\ text' = disk
           /\ phase' = IF backup \in {0, disk} THEN "editing" ELSE "review"
           /\ UNCHANGED <<disk, tag, backup>>
Restore == /\ phase = "review" /\ base = tag
           /\ text' = backup /\ phase' = "editing"
           /\ UNCHANGED <<disk, base, tag, backup>>
Save == /\ phase = "editing" /\ text # base /\ base = disk
        /\ disk' = text /\ base' = text
        /\ UNCHANGED <<tag, backup, phase, text>>
Discard == /\ backup' = 0 /\ tag' = 0 /\ text' = base
           /\ phase' = "editing" /\ UNCHANGED <<disk, base>>
Next == Restart \/ Put \/ Restore \/ Save \/ Discard
        \/ (\E v \in Values : Edit(v) \/ External(v))
ReviewBeforeRestore == phase = "review" => text = base /\ backup # 0
OfferAfterRestart == [][(Restart /\ backup \notin {0, disk} => phase' = "review")]_vars
OnlyMatchingCopy == [][(Restore => tag = base /\ text' = backup /\ disk' = disk)]_vars
CanRecover == phase = "review" /\ tag = base => ENABLED Restore
NoStaleSave == base # disk => ~ENABLED Save
=============================================================================

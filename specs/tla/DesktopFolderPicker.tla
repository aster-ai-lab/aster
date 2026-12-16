----------------------- MODULE DesktopFolderPicker -----------------------
EXTENDS TLC
VARIABLES local, phase, name, exists, created, selected
vars == <<local, phase, name, exists, created, selected>>
Init ==
  /\ local \in BOOLEAN
  /\ phase = "parent" /\ name = "invalid"
  /\ exists \in BOOLEAN /\ created = FALSE /\ selected = "none"

Edit ==
  /\ local /\ phase \in {"parent", "edit", "error"}
  /\ phase' = "edit" /\ name' \in {"valid", "invalid"}
  /\ UNCHANGED <<local, exists, created, selected>>
Cancel ==
  /\ phase \in {"edit", "error"}
  /\ phase' = "parent"
  /\ UNCHANGED <<local, name, exists, created, selected>>
Submit ==
  /\ phase \in {"edit", "error"} /\ name = "valid"
  /\ phase' = "pending"
  /\ UNCHANGED <<local, name, exists, created, selected>>
Settle(ok) ==
  /\ phase = "pending"
  /\ LET success == ok /\ ~exists
     IN /\ phase' = IF success THEN "refresh" ELSE "error"
        /\ created' = success /\ exists' = (exists \/ success)
  /\ UNCHANGED <<local, name, selected>>
Refresh ==
  /\ phase = "refresh" /\ phase' \in {"child","unavailable"}
  /\ UNCHANGED <<local, name, exists, created, selected>>
Choose ==
  /\ phase \in {"parent","child"}
  /\ selected' = phase /\ phase' = "done"
  /\ UNCHANGED <<local, name, exists, created>>
Next == Edit \/ Cancel \/ Submit \/ Settle(TRUE) \/ Settle(FALSE) \/ Refresh \/ Choose
        \/ (phase \in {"done","unavailable"} /\ UNCHANGED vars)
Spec == Init /\ [][Next]_vars
Safe == /\ (created => local /\ exists /\ name = "valid")
        /\ ((phase = "child" \/ selected = "child") => created)
        /\ (phase = "error" => ~created /\ ENABLED Edit /\ ENABLED Cancel)
        /\ (phase = "pending" => ~ENABLED Submit /\ ~ENABLED Choose)
        /\ (phase # "done" => selected = "none")
NoOverwrite == [][created' # created => ~exists /\ phase = "pending"]_vars
ExplicitChoice == [][selected' # selected => Choose]_vars
=============================================================================

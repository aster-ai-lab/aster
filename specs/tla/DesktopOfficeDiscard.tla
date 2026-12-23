-------------------------- MODULE DesktopOfficeDiscard -------------------------
EXTENDS Naturals
CONSTANT Bound
\* One dirty editor. A queued export can be invalidated, while an in-flight
\* PUT must settle before DELETE. Revision zero represents no recovery copy.
VARIABLES phase, edit, queued, writing, recovery, accepted
vars == <<phase, edit, queued, writing, recovery, accepted>>
Init == /\ phase = "editing" /\ edit = 1 /\ queued = 1
        /\ writing = 0 /\ recovery \in 0..1 /\ accepted = 0
Edit == /\ phase # "closed" /\ edit < Bound
        /\ edit' = edit + 1 /\ queued' = edit'
        /\ UNCHANGED <<phase, writing, recovery, accepted>>
StartPut == /\ phase = "editing" /\ queued # 0 /\ writing = 0
            /\ writing' = queued /\ queued' = 0
            /\ UNCHANGED <<phase, edit, recovery, accepted>>
FinishPut == /\ writing # 0 /\ recovery' \in {writing, recovery}
             /\ writing' = 0 /\ UNCHANGED <<phase, edit, queued, accepted>>
Confirm == /\ phase = "editing" /\ phase' = "waiting"
           /\ accepted' = edit /\ queued' = 0
           /\ UNCHANGED <<edit, writing, recovery>>
Delete == /\ phase = "waiting" /\ writing = 0 /\ phase' = "deleting"
          /\ UNCHANGED <<edit, queued, writing, recovery, accepted>>
Result(ok) ==
    /\ phase = "deleting" /\ recovery' = IF ok THEN 0 ELSE recovery
    /\ phase' = IF ok /\ accepted = edit THEN "closed" ELSE "editing"
    /\ queued' = IF phase' = "closed" THEN 0 ELSE edit
    /\ UNCHANGED <<edit, writing, accepted>>
Finish == /\ phase = "closed" /\ UNCHANGED vars
Next == Edit \/ StartPut \/ FinishPut \/ Confirm \/ Delete \/ Result(TRUE) \/ Result(FALSE) \/ Finish
ClosedClean == phase = "closed" => recovery = 0 /\ writing = 0 /\ queued = 0 /\ edit = accepted
DeleteAfterDrain == phase = "deleting" => writing = 0
CloseOnlyAfterDelete == [][(phase # "closed" /\ phase' = "closed" => phase = "deleting" /\ accepted = edit)]_vars
KeepLateEdits == [][(phase = "deleting" /\ phase' # phase /\ accepted # edit =>
                    phase' = "editing" /\ queued' = edit /\ UNCHANGED edit)]_vars
=============================================================================

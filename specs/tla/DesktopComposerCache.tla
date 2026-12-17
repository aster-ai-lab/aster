--------------------- MODULE DesktopComposerCache ---------------------
EXTENDS Naturals
VARIABLES key, saved, ready, read, current, shown
vars == <<key, saved, ready, read, current, shown>>
Keys == {1, 2}
Init ==
    /\ key \in Keys /\ saved \in Keys
    /\ ready = FALSE /\ read = 0 /\ current = FALSE /\ shown = 0
Start ==
    /\ read = 0 /\ read' = key /\ shown' = IF saved = key THEN key ELSE 0
    /\ UNCHANGED <<key, saved, ready, current>>
Finish ==
    /\ read # 0 /\ ready' = TRUE
    /\ current' = (key = read) /\ shown' = IF key = read THEN key ELSE shown
    /\ saved' = IF key = read THEN read ELSE saved
    /\ UNCHANGED <<key, read>>
Change ==
    /\ key = 1 /\ key' = 2 /\ shown' = 0 /\ current' = FALSE
    /\ saved' = 0 /\ UNCHANGED <<read, ready>>
Next == Start \/ Finish \/ Change
Spec == Init /\ [][Next]_vars /\ WF_vars(Start) /\ WF_vars(Finish)
Scoped == shown = 0 \/ shown = key
NoOldWrite == [][(Finish /\ key # read) => UNCHANGED saved]_vars
Immediate == [][(Start /\ key = saved) => shown' = key]_vars
Converged == <>(ready /\ (key = read => current))
====================================================================

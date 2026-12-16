---------------------- MODULE DesktopStartupModel ----------------------
EXTENDS TLC
VARIABLES trusted, acl, picked, override, running
vars == <<trusted, acl, picked, override, running>>
Models == {"one/foo", "two/foo"}
Effective == IF override = "" THEN acl ELSE override

Init ==
    /\ trusted \in SUBSET Models
    /\ acl = "deepseek/deepseek-flash"
    /\ picked = "" /\ override = "" /\ running = ""

Pick(id) ==
    /\ id \in trusted /\ picked' = id
    /\ UNCHANGED <<trusted, acl, override, running>>

Confirm ==
    /\ picked \in trusted
    /\ override' = picked /\ picked' = ""
    /\ UNCHANGED <<trusted, acl, running>>

Restart ==
    /\ running' = IF Effective \in trusted THEN Effective ELSE ""
    /\ picked' = ""
    /\ UNCHANGED <<trusted, acl, override>>

Next == (\E id \in Models : Pick(id)) \/ Confirm \/ Restart
Spec == Init /\ [][Next]_vars
Preserved == acl = "deepseek/deepseek-flash"
Admitted == running = "" \/ running \in trusted
Explicit == [][(override' # override) => (picked \in trusted /\ override' = picked)]_vars
Recoverable == (trusted # {}) => (ENABLED Confirm \/ (\E id \in Models : ENABLED Pick(id)))
Launches == [][(Restart /\ override \in trusted) => running' = override]_vars
=========================================================================

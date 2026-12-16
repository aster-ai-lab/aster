---------------------- MODULE DesktopProjectShelf ----------------------
EXTENDS Naturals
VARIABLES added, hidden, active, history, pinned, exists, temporary, old, search
vars == <<added, hidden, active, history, pinned, exists, temporary, old, search>>
Init ==
    /\ added = FALSE /\ hidden = FALSE /\ active = FALSE
    /\ history \in {"empty", "live", "archived"}
    /\ pinned = FALSE /\ exists = TRUE
    /\ temporary \in BOOLEAN /\ old \in BOOLEAN /\ search = FALSE
Choose ==
    /\ exists /\ added' = TRUE /\ active' = TRUE /\ hidden' = FALSE
    /\ UNCHANGED <<history, pinned, exists, temporary, old, search>>
Archive ==
    /\ history = "live" /\ history' = "archived"
    /\ UNCHANGED <<added, hidden, active, pinned, exists, temporary, old, search>>
Leave ==
    /\ active' = FALSE
    /\ UNCHANGED <<added, hidden, history, pinned, exists, temporary, old, search>>
Next == Choose \/ Archive \/ Leave
    \/ (/\ history' = "live" /\ active /\ exists
        /\ UNCHANGED <<added, hidden, active, pinned, exists, temporary, old, search>>)
    \/ (/\ hidden' \in BOOLEAN /\ pinned' \in BOOLEAN /\ exists' \in BOOLEAN
        /\ search' \in BOOLEAN
        /\ UNCHANGED <<added, active, history, temporary, old>>)
Spec == Init /\ [][Next]_vars
Live == history = "live"
ExplicitEmpty == added /\ exists /\ ~Live
Sticky == pinned \/ active \/ ExplicitEmpty
Shelf == IF Sticky THEN "main"
         ELSE IF ~exists \/ temporary THEN "missing"
         ELSE IF ~old /\ (Live \/ history = "empty") THEN "main" ELSE "older"
Listed == ~hidden /\ IF search THEN Live \/ active
                     ELSE Live \/ Sticky \/ history = "empty"
Safe ==
    /\ (added /\ exists /\ ~hidden /\ ~search /\ history = "archived"
        => Listed /\ Shelf = "main")
    /\ (hidden => ~Listed)
    /\ (~added /\ ~pinned /\ ~active /\ history = "archived" => ~Listed)
    /\ (search /\ ~active /\ ~Live => ~Listed)
KeepHistory == [][Choose => history' = history]_vars
=============================================================================

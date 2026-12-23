----------------------- MODULE DesktopOfficeBatchDiscard -----------------------
EXTENDS Naturals
\* Each editor drains active writes before delete (DesktopOfficeDiscard).
\* Here both editors are dirty. Finishing a local delete ends its local busy
\* state, but only the workspace can release the batch-wide pause.
Tabs == {1, 2}
VARIABLES phase, pending, failed, copies, timers
vars == <<phase, pending, failed, copies, timers>>
Init == /\ phase = "editing" /\ pending = {} /\ failed = {}
        /\ copies \in SUBSET Tabs /\ timers = Tabs
Discard == /\ phase = "editing" /\ phase' = "waiting"
           /\ pending' = Tabs /\ timers' = {} /\ failed' = {}
           /\ UNCHANGED copies
Returned(t, ok) ==
    /\ t \in pending
    /\ pending' = pending \ {t}
    /\ failed' = IF ok THEN failed ELSE failed \cup {t}
    /\ copies' = IF ok THEN copies \ {t} ELSE copies
    /\ UNCHANGED <<phase, timers>>
Settle == /\ phase = "waiting" /\ pending = {}
          /\ phase' = IF failed = {} THEN "closed" ELSE "editing"
          /\ timers' = IF failed = {} THEN {} ELSE Tabs
          /\ UNCHANGED <<pending, failed, copies>>
Backup(t) == /\ t \in timers /\ timers' = timers \ {t}
             /\ copies' = copies \cup {t}
             /\ UNCHANGED <<phase, pending, failed>>
Next == Discard \/ Settle \/ (phase = "closed" /\ UNCHANGED vars)
        \/ (\E t \in Tabs : Backup(t) \/ Returned(t, TRUE) \/ Returned(t, FALSE))
ClosedClean == phase = "closed" => copies = {} /\ timers = {} /\ pending = {} /\ failed = {}
BatchPaused == phase = "waiting" => timers = {}
CanRetry == phase = "editing" => ENABLED Discard
RestartAll == [][(phase = "waiting" /\ phase' = "editing" =>
                  failed # {} /\ timers' = Tabs)]_vars
=============================================================================

---------------------- MODULE DesktopApproval ----------------------
EXTENDS Integers, FiniteSets
VARIABLES clock, pending, allowed, refused, started, finished, ended, shown
vars == <<clock, pending, allowed, refused, started, finished, ended, shown>>
Tools == {"A/result.md", "B/result.md"}
Init ==
    /\ clock = 0 /\ pending = {} /\ allowed = {} /\ refused = {}
    /\ started = [t \in Tools |-> 0] /\ finished = started
    /\ ended = FALSE /\ shown = 0

Ask(t) ==
    /\ ~ended /\ t \notin (pending \cup allowed \cup refused)
    /\ pending' = pending \cup {t} /\ started' = [started EXCEPT ![t] = clock]
    /\ UNCHANGED <<clock, allowed, refused, finished, ended, shown>>
Decide(t, ok) ==
    /\ t \in pending
    /\ pending' = pending \ {t}
    /\ allowed' = IF ok THEN allowed \cup {t} ELSE allowed
    /\ refused' = IF ok THEN refused ELSE refused \cup {t}
    /\ finished' = [finished EXCEPT ![t] = clock]
    /\ UNCHANGED <<clock, started, ended, shown>>
Tick ==
    /\ clock < 6 /\ ~ended /\ clock' = clock + 1
    /\ shown' = IF pending = {} THEN shown ELSE shown + 1
    /\ UNCHANGED <<pending, allowed, refused, started, finished, ended>>
Finish ==
    /\ pending = {} /\ ended' = TRUE
    /\ UNCHANGED <<clock, pending, allowed, refused, started, finished, shown>>
Next == Tick \/ Finish \/ (\E t \in Tools : Ask(t) \/ (\E ok \in BOOLEAN : Decide(t, ok)))
Spec == Init /\ [][Next]_vars
Waited == UNION {started[t]..((IF t \in pending THEN clock ELSE finished[t]) - 1) : t \in Tools}
Timing == shown = Cardinality(Waited) /\ shown <= clock
Decision == (allowed \cap refused = {}) /\ (ended => pending = {})
Kept == [][refused \subseteq refused']_vars
=====================================================================

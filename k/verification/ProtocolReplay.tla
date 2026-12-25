-------------------- MODULE ProtocolReplay ---------------------
EXTENDS Naturals
CONSTANTS Runs, Prompts
VARIABLES state, bound, starts, active, latest, parent, effects, reply
vars == <<state, bound, starts, active, latest, parent, effects, reply>>
Init ==
    /\ state = [r \in Runs |-> "absent"]
    /\ bound = [r \in Runs |-> 0]
    /\ starts = [r \in Runs |-> 0]
    /\ active = 0 /\ latest = 0
    /\ parent = [r \in Runs |-> 0]
    /\ effects = [r \in Runs |-> 0]
    /\ reply = <<0,0,0>>

\* The host has already checked the session and release identity.
\* Checkpoint 0 is a fresh prompt, other checkpoints require cancellation.
Admit(r,p,c) ==
    /\ active = 0 /\ state[r] = "absent"
    /\ IF c = 0 THEN TRUE ELSE c = latest /\ state[c] = "cancelled"
    /\ bound' = [bound EXCEPT ![r] = p]
    /\ starts' = [starts EXCEPT ![r] = @ + 1]
    /\ state' = [state EXCEPT ![r] = "active"]
    /\ parent' = [parent EXCEPT ![r] = c]
    /\ active' = r
    /\ UNCHANGED <<effects, latest, reply>>

Replay(r,p,c) ==
    /\ state[r] # "absent"
    /\ reply' = IF bound[r] = p /\ parent[r] = c THEN <<r,p,c>> ELSE <<0,0,0>>
    /\ UNCHANGED <<bound, starts, parent, state, active, latest, effects>>

Settle(r) ==
    /\ active = r
    /\ \E final \in {"completed","cancelled"}:
         /\ state' = [state EXCEPT ![r] = final]
         /\ effects' = [effects EXCEPT ![r] = IF final = "completed" THEN @ + 1 ELSE @]
    /\ latest' = r /\ active' = 0
    /\ UNCHANGED <<parent, bound, starts, reply>>

Next ==
    \/ \E r \in Runs, p \in Prompts, c \in Runs \cup {0}: Admit(r,p,c) \/ Replay(r,p,c)
    \/ \E r \in Runs: Settle(r)
Spec == Init /\ [][Next]_vars /\ \A r \in Runs: WF_vars(Settle(r))
Once == \A r \in Runs: effects[r] <= starts[r] /\ starts[r] <= 1
Single == \A r \in Runs: (state[r] = "active") <=> (active = r)
Bound == IF reply[1] = 0 THEN TRUE ELSE bound[reply[1]] = reply[2] /\ parent[reply[1]] = reply[3]
Recovery == \A r \in Runs: IF parent[r] = 0 THEN TRUE ELSE state[parent[r]] = "cancelled" /\ parent[r] # r
Progress == \A r \in Runs: (active = r) ~> (state[r] \in {"completed","cancelled"})
==================================================================

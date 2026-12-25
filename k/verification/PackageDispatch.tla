--------------------- MODULE PackageDispatch -----------------------
EXTENDS Naturals

\* A generation in this small model names an immutable binding digest.
\* Missing, outdated and disconnected contexts are distinct inputs.
CONSTANTS Owners, Generations
VARIABLES saved, opened, state, approved, sent, inbox, accepted
vars == <<saved, opened, state, approved, sent, inbox, accepted>>
Empty == [owner |-> 0, generation |-> 0, valid |-> FALSE]

Init == /\ saved \in [Owners -> Generations]
        /\ opened = [o \in Owners |-> 0]
        /\ state = [o \in Owners |-> "closed"]
        /\ approved = [o \in Owners |-> FALSE]
        /\ sent = [o \in Owners |-> 0]
        /\ inbox = [o \in Owners |-> Empty]
        /\ accepted = inbox

Resume(o, g, online) ==
    LET ok == online /\ g = saved[o] IN
    /\ state[o] = "closed"
    /\ opened' = [opened EXCEPT ![o] = IF ok THEN g ELSE 0]
    /\ state' = [state EXCEPT ![o] = IF ok THEN "ask" ELSE "failed"]
    /\ UNCHANGED <<saved, approved, sent, inbox, accepted>>

Decide(o, permit) ==
    /\ state[o] = "ask"
    /\ approved' = [approved EXCEPT ![o] = permit]
    /\ state' = [state EXCEPT ![o] = IF permit THEN "ready" ELSE "failed"]
    /\ UNCHANGED <<saved, opened, sent, inbox, accepted>>

Dispatch(o) ==
    /\ state[o] = "ready"
    /\ sent' = [sent EXCEPT ![o] = @ + 1]
    /\ state' = [state EXCEPT ![o] = "waiting"]
    /\ UNCHANGED <<saved, opened, approved, inbox, accepted>>

\* A one-place reply queue is scoped to one invocation. An old generation,
\* bad provider, malformed result, or nonzero exit must not be accepted.
Deliver(o, generation, valid) ==
    /\ state[o] = "waiting"
    /\ inbox' = [inbox EXCEPT ![o] = [owner |-> o, generation |-> generation, valid |-> valid]]
    /\ state' = [state EXCEPT ![o] = "checking"]
    /\ UNCHANGED <<saved, opened, approved, sent, accepted>>

Check(o) ==
    LET ok == inbox[o].valid /\ opened[o] = inbox[o].generation IN
    /\ state[o] = "checking"
    /\ accepted' = [accepted EXCEPT ![o] = IF ok THEN inbox[o] ELSE Empty]
    /\ state' = [state EXCEPT ![o] = IF ok THEN "complete" ELSE "failed"]
    /\ UNCHANGED <<saved, opened, approved, sent, inbox>>

Expire(o) ==
    /\ state[o] \in {"ask", "ready", "waiting", "checking"}
    /\ state' = [state EXCEPT ![o] = "expired"]
    /\ UNCHANGED <<saved, opened, approved, sent, inbox, accepted>>

Step(o) ==
    \/ \E g \in Generations \cup {0}, on \in BOOLEAN : Resume(o, g, on)
    \/ \E allowed \in BOOLEAN : Decide(o, allowed)
    \/ Dispatch(o)
    \/ \E g \in Generations, ok \in BOOLEAN : Deliver(o, g, ok)
    \/ Check(o)
    \/ Expire(o)

Done == \A o \in Owners : state[o] \in {"failed", "complete", "expired"}
Next == (\E o \in Owners : Step(o)) \/ (Done /\ UNCHANGED vars)
Spec == Init /\ [][Next]_vars /\ (\A o \in Owners : WF_vars(Step(o)))

Binding == \A o \in Owners : opened[o] \in {0, saved[o]}
Approval == \A o \in Owners :
               /\ sent[o] \in 0..1
               /\ (sent[o] = 1 => (approved[o] /\ opened[o] = saved[o]))
Lineage == \A o \in Owners :
              IF state[o] = "complete"
              THEN /\ sent[o] = 1
                   /\ accepted[o] = [owner |-> o, generation |-> saved[o], valid |-> TRUE]
              ELSE accepted[o] = Empty
Progress == <>Done
====================================================================

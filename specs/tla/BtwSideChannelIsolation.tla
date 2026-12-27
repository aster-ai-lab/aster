----------------------- MODULE BtwSideChannelIsolation -----------------------
EXTENDS Naturals, FiniteSets

\* Two named /btw threads share a session. Other occupied names are fixed
\* during a trace. Payloads are abstracted to successful answer counts.
\* k/packages/aster_core/btw.k, admitted and record
\* k/apps/aster-acp/btw.k, side_request and completion by event.owner
\* k/apps/aster-acp/protocol.k, clear_side
CONSTANTS Limit, Turns
Threads == {1, 2}
VARIABLES other, main, phase, answers
vars == <<other, main, phase, answers>>
Named == {t \in Threads : answers[t] > 0 \/ phase[t] \in {"running", "cancelled"}}
Used == other + Cardinality(Named)

Init ==
    /\ other \in {0, Limit - 1, Limit}
    /\ main = FALSE
    /\ phase = [t \in Threads |-> "idle"]
    /\ answers = [t \in Threads |-> 0]

Admitted(count, existing, busy, turns) ==
    ~busy /\ turns < Turns /\ (existing \/ count < Limit)

Ask(t) ==
    /\ Admitted(Used, t \in Named, phase[t] # "idle", answers[t])
    /\ phase' = [phase EXCEPT ![t] = "running"]
    /\ UNCHANGED <<other, main, answers>>

Cancel(t) ==
    /\ phase[t] = "running"
    /\ phase' = [phase EXCEPT ![t] = "cancelled"]
    /\ UNCHANGED <<other, main, answers>>

Finish(t, success) ==
    /\ phase[t] # "idle"
    /\ phase' = [phase EXCEPT ![t] = "idle"]
    /\ answers' = IF success /\ phase[t] = "running"
                  THEN [answers EXCEPT ![t] = @ + 1] ELSE answers
    /\ UNCHANGED <<other, main>>

\* Changing the active session drops names and history immediately. A worker
\* still owns its physical slot until its cancelled completion is consumed.
ChangeOwner ==
    /\ phase' = [t \in Threads |-> IF phase[t] = "idle" THEN "idle" ELSE "draining"]
    /\ answers' = [t \in Threads |-> 0]
    /\ UNCHANGED <<other, main>>

MainStep == /\ main' = ~main
            /\ UNCHANGED <<other, phase, answers>>

Next == MainStep \/ ChangeOwner \/
        \E t \in Threads : Ask(t) \/ Cancel(t) \/ Finish(t, FALSE) \/ Finish(t, TRUE)
Spec == Init /\ [][Next]_vars

Bounds ==
    /\ Used <= Limit
    /\ answers \in [Threads -> 0..Turns]
    /\ \A t \in Threads : phase[t] = "draining" => answers[t] = 0

IsolatedStep ==
    /\ (main' # main => UNCHANGED <<phase, answers>>)
    /\ \A t \in Threads :
        /\ (answers'[t] < answers[t] => ChangeOwner)
        /\ (answers'[t] > answers[t] =>
             /\ phase[t] = "running" /\ phase'[t] = "idle"
             /\ answers'[t] = answers[t] + 1
             /\ \A s \in Threads \ {t} : UNCHANGED <<phase[s], answers[s]>>)

NoCrossDelivery == [][IsolatedStep]_vars
=============================================================================

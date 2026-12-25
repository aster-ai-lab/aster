------------------------- MODULE PromptPriority -------------------------
EXTENDS Naturals, Sequences, FiniteSets, TLC

\* A single session where IDs are admission indices. The receiver serializes
\* events, but submissions and cancellation can interleave with each model
\* call. An urgent submission reserves capacity before it preempts a run.
CONSTANTS Last, Capacity
Ids == 1..Last
VARIABLES next, pending, urgent, active, cancelled, retired, opened, turns,
          closed, service, phase, outcome
vars == <<next, pending, urgent, active, cancelled, retired, opened, turns,
          closed, service, phase, outcome>>

Present == IF active = 0 THEN {} ELSE {active}
Ahead == pending \cap urgent
Class == IF Ahead = {} THEN pending ELSE Ahead
First == CHOOSE i \in Class : \A j \in Class : i <= j
Init ==
    /\ next = 1 /\ pending = {} /\ urgent = {} /\ active = 0
    /\ cancelled = {} /\ retired = {} /\ opened = {}
    /\ turns = [i \in Ids |-> 0] /\ closed = [i \in Ids |-> 0]
    /\ service = <<>> /\ phase = "idle"
    /\ outcome = [i \in Ids |-> "unknown"]

Accept(priority) ==
    /\ next <= Last /\ Cardinality(pending) < Capacity
    /\ pending' = pending \cup {next}
    /\ urgent' = IF priority THEN urgent \cup {next} ELSE urgent
    /\ cancelled' = IF priority THEN cancelled \cup Ahead \cup Present ELSE cancelled
    /\ next' = next + 1
    /\ UNCHANGED <<active, retired, opened, turns, closed, service, phase, outcome>>

Stop ==
    /\ (Ahead \cup Present) \ cancelled # {}
    /\ cancelled' = cancelled \cup Ahead \cup Present
    /\ UNCHANGED <<next, pending, urgent, active, retired, opened, turns,
                   closed, service, phase, outcome>>

Promote ==
    /\ active = 0 /\ pending # {}
    /\ LET i == First IN
        /\ pending' = pending \ {i}
        /\ service' = Append(service, i)
        /\ IF i \in cancelled
           THEN /\ retired' = retired \cup {i}
                /\ outcome' = [outcome EXCEPT ![i] = "cancelled"]
                /\ UNCHANGED <<active, phase, opened>>
           ELSE /\ active' = i /\ opened' = opened \cup {i}
                /\ phase' = "open" /\ UNCHANGED <<retired, outcome>>
    /\ UNCHANGED <<next, urgent, cancelled, turns, closed>>

Call ==
    /\ active # 0 /\ phase = "open" /\ active \notin cancelled /\ turns[active] < 2
    /\ phase' = "inference" /\ turns' = [turns EXCEPT ![active] = @ + 1]
    /\ UNCHANGED <<next, pending, urgent, active, cancelled, retired,
                   opened, closed, service, outcome>>

EndCall ==
    /\ phase = "inference"
    /\ phase' = "open" /\ closed' = [closed EXCEPT ![active] = @ + 1]
    /\ UNCHANGED <<next, pending, urgent, active, cancelled, retired,
                   opened, turns, service, outcome>>

Finish ==
    /\ active # 0 /\ phase = "open"
    /\ (active \in cancelled \/ turns[active] > 0)
    /\ retired' = retired \cup Present
    /\ outcome' = [outcome EXCEPT ![active] =
                       IF active \in cancelled THEN "cancelled" ELSE "completed"]
    /\ active' = 0 /\ phase' = "idle"
    /\ UNCHANGED <<next, pending, urgent, cancelled, opened, turns, closed, service>>

Step == Promote \/ Call \/ EndCall \/ Finish
Next == (\E p \in BOOLEAN : Accept(p)) \/ Stop \/ Step
        \/ (retired = Ids /\ UNCHANGED vars)
Spec == Init /\ [][Next]_vars /\ WF_vars(Step)

Conservation == /\ (1..(next-1)) = pending \cup Present \cup retired
                /\ (pending \cap (Present \cup retired)) = {}
                /\ (Present \cap retired) = {} /\ Cardinality(pending) <= Capacity
                /\ Len(service) = Cardinality(retired \cup Present)
OrdinarySurvives == (pending \ cancelled) \cup urgent = pending \cup urgent
Stable == \A i,j \in 1..Len(service) :
            (i < j /\ (service[i] \in urgent) = (service[j] \in urgent)) => service[i] < service[j]
Balanced == \A i \in Ids : turns[i] = closed[i] + (IF active = i /\ phase = "inference" THEN 1 ELSE 0)
NoPhantom == \A i \in Ids : turns[i] > 0 => i \in opened
Terminal == \A i \in retired : /\ (outcome[i] = "cancelled") = (i \in cancelled)
                               /\ (outcome[i] = "completed") => (i \in opened /\ closed[i] > 0)
EventualResponse == \A i \in Ids : (next > i) ~> (i \in retired)
=============================================================================

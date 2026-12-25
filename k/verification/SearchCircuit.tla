---------------------------- MODULE SearchCircuit ----------------------------
EXTENDS Naturals, FiniteSets
\* One shared engine, two request slots. Each deadline is abstracted by a tick.
\* Fail is a threshold crossing or immediate ejection. Reject is local.
VARIABLES gen, mode, ticket, left
vars == <<gen, mode, ticket, left>>
Slots == {1, 2}
Live == {i \in Slots: ticket[i] = gen}
Init == /\ gen = 1 /\ mode = "closed" /\ left = 4
        /\ ticket = [i \in Slots |-> 0]
Admit(i) == /\ left > 0 /\ ticket[i] = 0 /\ mode \in {"closed","ready"}
            /\ ticket' = [ticket EXCEPT ![i] = gen]
            /\ mode' = IF mode = "ready" THEN "probe" ELSE mode
            /\ left' = left - 1 /\ UNCHANGED gen
Expire == /\ mode = "open" /\ mode' = "ready"
          /\ UNCHANGED <<gen,ticket,left>>
Release(i) == /\ ticket[i] # 0 /\ ticket' = [ticket EXCEPT ![i] = 0]
              /\ UNCHANGED left
Complete(i) ==
    /\ Release(i)
    /\ IF ticket[i] # gen THEN UNCHANGED <<gen,mode>>
       ELSE \/ /\ mode' = "open" /\ gen' = gen + 1
            \/ /\ mode' = "closed" /\ UNCHANGED gen
            \/ /\ mode' = IF mode = "probe" THEN "ready" ELSE mode
               /\ UNCHANGED gen
Done == left = 0 /\ \A i \in Slots : ticket[i] = 0
Next == Expire \/ (\E i \in Slots: Admit(i) \/ Complete(i)) \/ (Done /\ UNCHANGED vars)
Spec == Init /\ [][Next]_vars /\ WF_vars(Next)
TypeOK == /\ gen \in 1..5 /\ left \in 0..4 /\ ticket \in [Slots -> 0..gen]
          /\ mode \in {"closed","open","ready","probe"}
Exclusive == mode = "probe" => Cardinality(Live) = 1
ValidProbe == mode \in {"ready","open"} => Live = {}
OldResultIgnored == [][(\E i \in Slots: ticket[i] # 0 /\ ticket[i] # gen /\ ticket'[i] = 0)
                       => UNCHANGED <<gen,mode>>]_vars
Drain == <>Done
=============================================================================

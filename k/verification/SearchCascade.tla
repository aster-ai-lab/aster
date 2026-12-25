-------------------------- MODULE SearchCascade --------------------------
EXTENDS Naturals, Sequences
\* API, public HTTP and browser tiers without repeats. Structural sufficiency is
\* an abstract observation, independent of result semantics or relevance.
VARIABLES plan, initial, left, attempted, enough, cancelled, done, spent
vars == <<plan, initial, left, attempted, enough, cancelled, done, spent>>
Init == /\ plan \in {<<"api">>,
                       <<"http">>,
                       <<"browser">>,
                       <<"api","http">>,
                       <<"api","browser">>,
                       <<"http","api">>,
                       <<"http","browser">>,
                       <<"browser","api">>,
                       <<"browser","http">>,
                       <<"api","http","browser">>,
                       <<"api","browser","http">>,
                       <<"http","api","browser">>,
                       <<"http","browser","api">>,
                       <<"browser","api","http">>,
                       <<"browser","http","api">>}
        /\ initial \in 0..7 /\ left = initial
        /\ attempted = <<>> /\ spent = 0
        /\ enough = FALSE /\ cancelled = FALSE /\ done = FALSE
Remaining == Len(plan) - Len(attempted)
Quota == IF Remaining <= 1 THEN left
         ELSE IF left < Remaining THEN IF left = 0 THEN 0 ELSE 1
         ELSE left \div Remaining
Ready == ~done /\ ~enough /\ ~cancelled /\ left > 0 /\ Len(attempted) < Len(plan)
Attempt == /\ Ready
           /\ attempted' = Append(attempted, plan[Len(attempted)+1])
           /\ \E cost \in 0..Quota : left' = left - cost /\ spent' = spent + cost
           /\ enough' \in BOOLEAN
           /\ UNCHANGED <<plan, initial, cancelled, done>>
Cancel == /\ ~done /\ ~cancelled /\ cancelled' = TRUE
          /\ UNCHANGED <<plan, initial, left, attempted, enough, spent, done>>
Finish == /\ ~Ready /\ done' = TRUE
          /\ UNCHANGED <<plan, initial, left, attempted, enough, cancelled, spent>>
Next == Attempt \/ Cancel \/ Finish
Spec == Init /\ [][Next]_vars /\ WF_vars(Next)
Budget == /\ left + spent = initial /\ spent <= initial
          /\ Ready => (Quota \in 1..left)
          /\ (Ready /\ left >= 2 /\ Len(attempted)+1 < Len(plan)) => Quota < left
Order == /\ Len(attempted) <= Len(plan)
         /\ \A i,j \in 1..Len(attempted) : i # j => attempted[i] # attempted[j]
         /\ \A i \in 1..Len(attempted) : attempted[i] = plan[i]
Stop == done => (enough \/ cancelled \/ left = 0 \/ Len(attempted) = Len(plan))
Progress == <>done
=============================================================================

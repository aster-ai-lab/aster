--------------------------- MODULE WikiRetry ---------------------------
EXTENDS Naturals, Sequences, FiniteSets
CONSTANT Capacity, Mutation
Sessions == {1,2}
Queries == {1,2,3}
VARIABLES queue, ranks, correct
vars == <<queue,ranks,correct>>
Init == /\ queue = [s \in Sessions |-> <<>>]
        /\ ranks = [s \in Sessions |-> [q \in Queries |-> 0]]
        /\ correct = TRUE
\* A scope holds a FIFO of distinct pending query keys, oldest first.
Member(xs, q) == \E i \in 1..Len(xs): xs[i] = q
Save(xs, q) ==
    LET rest == SelectSeq(xs, LAMBDA x: x # q)
    IN Append(IF Len(rest) = Capacity THEN Tail(rest) ELSE rest, q)
Claim(xs, q) == IF Mutation = "reuse" THEN xs ELSE SelectSeq(xs, LAMBDA x: x # q)
\* Independent per-key age oracle. Rank 1 denotes the newest pending hit.
Update(r, q, hit) ==
    IF r[q] > 0 THEN [x \in Queries |-> IF x = q THEN 0 ELSE
                     IF r[x] > r[q] THEN r[x]-1 ELSE r[x]]
    ELSE IF hit THEN [x \in Queries |-> IF x = q THEN 1 ELSE
                     IF r[x] = Capacity \/ r[x] = 0 THEN 0 ELSE r[x]+1]
    ELSE r
Search(s,q,outcome) ==
    LET src == IF Mutation = "session" THEN 1 ELSE s
        claimed == Member(queue[src],q)
        retry == ranks[s][q] > 0
        fallback == outcome = "miss" \/ (Mutation = "failure" /\ outcome = "error")
        route == IF claimed \/ fallback THEN "web" ELSE outcome
        expected == IF retry \/ outcome = "miss" THEN "web" ELSE outcome
    IN /\ queue' = [queue EXCEPT ![src] = IF claimed THEN Claim(@,q)
                                 ELSE IF outcome = "hit" THEN Save(@,q) ELSE @]
       /\ ranks' = [ranks EXCEPT ![s] = Update(@,q,outcome = "hit")]
       /\ correct' = (route = expected /\ claimed = retry)
Reset(s) == /\ queue' = [queue EXCEPT ![s] = <<>>]
            /\ ranks' = [ranks EXCEPT ![s] = [q \in Queries |-> 0]]
            /\ UNCHANGED correct
Next == \E s \in Sessions: Reset(s) \/
    (\E q \in Queries, outcome \in {"hit","miss","error"}: Search(s,q,outcome))
Spec == Init /\ [][Next]_vars
Sound == correct /\ \A s \in Sessions:
    /\ Len(queue[s]) <= Capacity
    /\ \A q \in Queries: Member(queue[s],q) = (ranks[s][q] > 0)
    /\ \A i \in 1..Len(queue[s]): ranks[s][queue[s][i]] = Len(queue[s])+1-i
=======================================================================

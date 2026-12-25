------------------------ MODULE DiagnosticDelivery -------------------------
EXTENDS Naturals
\* One peer for a version-1 document. Two abstract ticks per budget.
\* A publish can arrive while the request is pending. The consumer checks
\* cancellation and expiry at the point it selects a cached notification.
CONSTANT CheckOnDelivery
VARIABLES single, now, deadline, phase, cancelled, cache, start
vars == <<single, now, deadline, phase, cancelled, cache, start>>
Accepted == {"current", "absent", "null"}
Notices == Accepted \cup {"old", "future", "wrongUri", "malformed"}
Active == phase \in {"startup", "query"}
Live == ~cancelled /\ now < deadline
Init == /\ single \in BOOLEAN /\ now = 0 /\ deadline = 2 /\ start = 0
        /\ phase = "startup" /\ cancelled = FALSE /\ cache = "none"
Tick == /\ Active /\ now < deadline /\ now' = now + 1
        /\ UNCHANGED <<single, deadline, phase, cancelled, cache, start>>
Cancel == /\ Active /\ ~cancelled /\ cancelled' = TRUE
          /\ UNCHANGED <<single, now, deadline, phase, cache, start>>
Begin == /\ phase = "startup" /\ Live
         /\ start' = now /\ deadline' = IF single THEN now + 2 ELSE deadline
         /\ phase' = "query" /\ UNCHANGED <<single, now, cancelled, cache>>
Publish(v) == /\ phase = "query" /\ Live
              /\ cache' = IF v \in Accepted THEN v ELSE cache
              /\ UNCHANGED <<single, now, deadline, phase, cancelled, start>>
Finish(result) == /\ phase' = result
                  /\ UNCHANGED <<single, now, deadline, cancelled, cache, start>>
Deliver == /\ phase = "query" /\ cache # "none"
           /\ (~CheckOnDelivery \/ Live) /\ Finish("sent")
Reject == /\ Active /\ ~Live /\ Finish("rejected")
Next == Tick \/ Cancel \/ Begin \/ (\E v \in Notices: Publish(v))
        \/ Deliver \/ Reject \/ (~Active /\ UNCHANGED vars)
Spec == Init /\ [][Next]_vars /\ WF_vars(Tick) /\ WF_vars(Reject)
ValidDelivery == phase = "sent" => Live /\ cache \in Accepted
Budget == start < 2 /\ deadline = (IF single THEN start + 2 ELSE 2)
CacheValid == cache = "none" \/ cache \in Accepted
EventuallySettled == <> (~Active)
=============================================================================

---------------------------- MODULE StreamEnd ----------------------------
EXTENDS Naturals
CONSTANTS Cap, Fault
VARIABLES phase, chunked, eof, room, budget, cancelled, waited, left,
          requests, text, reads, outcome
vars == <<phase, chunked, eof, room, budget, cancelled, waited, left,
          requests, text, reads, outcome>>

\* Start directly after an accepted terminal event. The caller owns the
\* cancellation token until the response is committed.
Init == /\ phase = "terminal"
        /\ chunked \in BOOLEAN /\ eof \in BOOLEAN /\ room \in BOOLEAN
        /\ budget \in 0..(Cap+1) /\ cancelled \in BOOLEAN
        /\ waited = 0 /\ left = 0 /\ requests = 1 /\ reads = 0
        /\ text = "original" /\ outcome = "pending"

Start ==
    /\ phase = "terminal"
    /\ IF chunked /\ ~eof /\ room /\ ~cancelled /\ budget > 0
       THEN /\ phase' = "reading" /\ reads' = 1
            /\ left' = IF Fault = "deadline" THEN Cap+1
                       ELSE IF budget < Cap THEN budget ELSE Cap
       ELSE /\ phase' = "settle" /\ reads' = 0 /\ left' = 0
    /\ UNCHANGED <<chunked, eof, room, budget, cancelled, waited, requests, text, outcome>>

Cancel ==
    /\ phase # "closed" /\ ~cancelled /\ cancelled' = TRUE
    /\ UNCHANGED <<phase, chunked, eof, room, budget, waited, left, requests, text, reads, outcome>>

Tick ==
    /\ phase = "reading" /\ left > 0 /\ ~cancelled
    /\ waited' = waited+1 /\ left' = left-1
    /\ UNCHANGED <<phase, chunked, eof, room, budget, cancelled, requests, text, reads, outcome>>

Read(kind) ==
    /\ phase = "reading"
    /\ CASE kind = "timeout" -> left = 0
          [] kind = "cancel" -> cancelled
          [] OTHER -> ~cancelled /\ left > 0
    /\ requests' = IF kind = "timeout" /\ Fault = "retry" THEN requests+1 ELSE requests
    /\ text' = IF kind = "extra" /\ Fault = "payload" THEN "changed" ELSE text
    /\ phase' = "settle" /\ left' = 0
    /\ UNCHANGED <<chunked, eof, room, budget, cancelled, waited, reads, outcome>>

Finish ==
    /\ phase = "settle" /\ phase' = "closed"
    /\ outcome' = IF cancelled /\ Fault # "cancel" THEN "cancelled" ELSE "success"
    /\ UNCHANGED <<chunked, eof, room, budget, cancelled, waited, left, requests, text, reads>>

Advance == Start \/ Tick \/ Finish \/
           (\E kind \in {"timeout","cancel","error","extra","eof"} : Read(kind))
Next == Advance \/ Cancel \/ (phase = "closed" /\ UNCHANGED vars)
Spec == Init /\ [][Next]_vars /\ WF_vars(Advance)
Budget == waited+left <= Cap /\ waited+left <= budget
Isolation == text = "original" /\ requests = 1 /\ reads <= 1
Eligible == reads = 0 \/ (chunked /\ ~eof /\ room /\ budget > 0)
Cancelled == phase # "closed" \/ ((outcome = "cancelled") = cancelled)
Settled == <>(phase = "closed")
=========================================================================

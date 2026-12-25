-------------------------- MODULE FrameDrain --------------------------
EXTENDS Naturals, Sequences, FiniteSets
CONSTANTS MaxBytes, Limit, FlushPartial
VARIABLES wire, pending, events, delivered, closed
vars == <<wire, pending, events, delivered, closed>>
\* One symbol represents one byte. Validating the JSON payload is downstream.
Init == /\ wire = <<>> /\ pending = 0 /\ events = <<>>
        /\ delivered = <<>> /\ closed = FALSE
Read(byte) ==
    /\ ~closed /\ Len(wire) < MaxBytes /\ Len(events) < 2
    /\ wire' = Append(wire,byte)
    /\ IF pending = Limit THEN
           /\ closed' = TRUE /\ UNCHANGED <<events,pending>>
       ELSE
           /\ closed' = FALSE
           /\ pending' = IF byte = "LF" THEN 0 ELSE pending+1
           /\ events' = IF byte = "LF" THEN Append(events,Len(wire')) ELSE events
    /\ UNCHANGED delivered
Close ==
    /\ ~closed /\ Len(events) < 2 /\ closed' = TRUE
    /\ events' = IF FlushPartial /\ pending > 0 THEN Append(events,Len(wire)) ELSE events
    /\ UNCHANGED <<wire, pending, delivered>>
Drain ==
    /\ events # <<>>
    /\ delivered' = Append(delivered,Head(events))
    /\ events' = Tail(events)
    /\ UNCHANGED <<wire,pending,closed>>
Next == Read("LF") \/ Read("data") \/ Close \/ Drain
        \/ (closed /\ events = <<>> /\ UNCHANGED vars)
Spec == Init /\ [][Next]_vars /\ WF_vars(Drain) /\ WF_vars(Close)
\* Independent oracle uses positions in the wire, not the parser counter.
Ends == {i \in 1..Len(wire) : wire[i] = "LF"}
Fits(i) == i <= Limit \/ (\E j \in Ends : j < i /\ i-j <= Limit)
Expected == {i \in Ends : Fits(i)}
All == delivered \o events
ExactlyOnce == /\ {All[i] : i \in 1..Len(All)} = Expected
               /\ Len(All) = Cardinality(Expected)
               /\ \A i \in 2..Len(All) : All[i-1] < All[i]
Bound == pending <= Limit /\ Len(events) <= 2
Finished == <>(closed /\ events = <<>>)
=======================================================================

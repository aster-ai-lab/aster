------------------------- MODULE DesktopRetry -------------------------
EXTENDS Naturals, Sequences
VARIABLES phase, attempt, rows, openRow, started
vars == <<phase, attempt, rows, openRow, started>>
\* Attempts 1..4 and the following notices share one ordered timeline.
Interrupted == 5
Retrying == 6
Diagnostic == 7
Init == /\ phase = "running" /\ attempt = 1 /\ rows = <<>>
        /\ openRow = 0 /\ started = FALSE
Chunk ==
    /\ phase = "running" /\ ~started
    /\ rows' = IF openRow = 0 THEN Append(rows, attempt)
               ELSE [rows EXCEPT ![openRow] = attempt]
    /\ openRow' = Len(rows') /\ started' = TRUE
    /\ UNCHANGED <<phase, attempt>>
Retry ==
    /\ phase = "running" /\ attempt < 4
    /\ rows' = Append(rows, IF started THEN Interrupted ELSE Retrying)
    /\ attempt' = attempt + 1 /\ openRow' = 0 /\ started' = FALSE
    /\ UNCHANGED phase
Next == Chunk \/ Retry
    \/ (/\ phase = "running" /\ phase' \in {"failed","done"}
        /\ rows' = IF phase' = "failed" THEN Append(rows, Diagnostic) ELSE rows
        /\ openRow' = 0 /\ UNCHANGED <<started, attempt>>)
    \/ (phase # "running" /\ UNCHANGED vars)
Spec == Init /\ [][Next]_vars
Safe ==
    /\ (phase = "failed" => rows[Len(rows)] = Diagnostic)
    /\ (phase # "running" => ~ENABLED Retry)
    /\ \A i \in 1..Len(rows) :
        /\ (rows[i] = Interrupted => i > 1 /\ rows[i-1] \in 1..4)
        /\ (rows[i] = Retrying => i = 1 \/ rows[i-1] \notin 1..4)
Immutable == [][\A i \in 1..Len(rows) : rows'[i] = rows[i]]_vars
=============================================================================

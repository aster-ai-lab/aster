------------------------- MODULE SearchPreview -------------------------
EXTENDS Naturals
VARIABLES original, live, phase, issued, seen, query, count
vars == <<original, live, phase, issued, seen, query, count>>
Init == /\ original \in BOOLEAN /\ live = original /\ phase = "editing"
        /\ issued = 0 /\ seen = 0 /\ query = "empty" /\ count = 0
Edit == /\ phase = "editing" /\ issued < 5
        /\ issued' = issued+1 /\ query' \in {"valid","empty","error"}
        /\ count' = IF query' = "valid" THEN count ELSE 0
        /\ UNCHANGED <<original,live,phase,seen>>
Poll == /\ phase # "closed" /\ seen < issued
        /\ seen' \in (seen+1)..issued
        /\ IF seen' = issued /\ query = "valid"
           THEN /\ count' \in 0..2 /\ live' = IF count'>0 THEN FALSE ELSE live
           ELSE UNCHANGED <<count,live>>
        /\ UNCHANGED <<original,phase,issued,query>>
Accept == /\ phase = "editing" /\ query # "empty" /\ phase' = "accepted"
          /\ UNCHANGED <<original,live,issued,seen,query,count>>
Cancel == /\ phase # "closed" /\ phase' = "closed"
          /\ live' = IF phase = "editing" /\ original THEN TRUE ELSE live
          /\ UNCHANGED <<original,issued,seen,query,count>>
Next == Edit \/ Poll \/ Accept \/ Cancel \/ (phase="closed" /\ UNCHANGED vars)
Counter == CASE query = "error" -> 3
             [] query = "empty" -> 4
             [] issued # seen -> 5
             [] OTHER -> count
CurrentOnly == /\ (Counter \in 0..2 => seen=issued /\ query="valid")
               /\ (~original => ~live)
CancelPolicy == [][Cancel => IF phase="editing" THEN live'=original ELSE live'=live]_vars
Spec == Init /\ [][Next]_vars
=========================================================================

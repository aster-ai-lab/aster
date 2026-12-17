----------------------- MODULE GoalResubmission -----------------------
EXTENDS Naturals

\* One already-bound session. Inputs model explicit user commands only.
VARIABLES state, remaining, ready, last, prior, priorBudget, advanced
vars == <<state, remaining, ready, last, prior, priorBudget, advanced>>
Terminal == {"completed", "cancelled"}
States == {"active", "waiting", "paused"} \cup Terminal
Init ==
    /\ state \in States
    /\ remaining \in 0..2
    /\ ready \in BOOLEAN
    /\ last = "initial"
    /\ prior = state
    /\ priorBudget = remaining
    /\ advanced = FALSE

Submit(command) ==
    LET resume == command \in {"same", "resume"}
        wake == resume /\ state \notin Terminal
    IN /\ last' = command
       /\ prior' = state
       /\ priorBudget' = remaining
       /\ state' = IF wake /\ state = "paused" THEN "active" ELSE state
       /\ advanced' = (wake /\ ready /\ remaining > 0 /\ state' = "active")
       /\ remaining' = IF advanced' THEN remaining - 1 ELSE remaining
       /\ ready' \in BOOLEAN

Next == \E cmd \in {"same", "different", "resume"} : Submit(cmd)
InvNoReplacement == last = "different" => state = prior /\ remaining = priorBudget /\ ~advanced
InvTerminal == prior \in Terminal => state = prior /\ ~advanced
InvBudget == remaining <= priorBudget /\ (advanced => priorBudget > 0)
InvSameResumes == last = "same" /\ prior = "paused" => state = "active"
InvGated == advanced => state = "active" /\ last \in {"same", "resume"}
=======================================================================

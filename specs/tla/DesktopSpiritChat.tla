------------------------ MODULE DesktopSpiritChat ------------------------
EXTENDS Naturals, FiniteSets
\* Zero means no binding. Retained origin outlives the visible job history.
VARIABLES candidates, runs, history, home, phase, choice
vars == <<candidates, runs, history, home, phase, choice>>
Ids == 1..3
Kinds == {"resumable", "otherHome", "otherAgent", "unavailable", "deleted"}
Init ==
  /\ candidates \in [Ids -> Kinds]
  /\ runs \in SUBSET Ids
  /\ history = runs
  /\ home = 0 /\ phase = "idle" /\ choice = 0
Eligible == {i \in Ids : candidates[i] = "resumable" /\ i \notin runs}
Pin ==
  /\ phase = "idle" /\ home' \in Eligible
  /\ UNCHANGED <<candidates, runs, history, phase, choice>>
Send ==
  /\ phase = "idle"
  /\ \E i \in Eligible : home' = IF home = 0 THEN i ELSE home
  /\ UNCHANGED <<candidates, runs, history, phase, choice>>
ForgetJob ==
  /\ phase = "idle" /\ history' \in SUBSET history
  /\ UNCHANGED <<candidates, runs, home, phase, choice>>
Delete ==
  /\ phase = "idle"
  /\ \E i \in Ids :
      /\ candidates[i] # "deleted"
      /\ candidates' = [candidates EXCEPT ![i] = "deleted"]
      /\ home' = IF i = home THEN 0 ELSE home
  /\ UNCHANGED <<runs, history, phase, choice>>
Invalidate ==
  /\ phase = "idle" /\ home # 0
  /\ \E kind \in Kinds \ {"deleted"} : candidates' = [candidates EXCEPT ![home] = kind]
  /\ UNCHANGED <<runs, history, home, phase, choice>>
Click ==
  /\ phase = "idle" /\ phase' = "checking"
  /\ UNCHANGED <<candidates, runs, history, home, choice>>
NavigateAway ==
  /\ phase = "checking" /\ phase' = "other"
  /\ UNCHANGED <<candidates, runs, history, home, choice>>
Complete ==
  /\ phase = "checking" /\ phase' = "open"
  /\ choice' = IF home \in Eligible THEN home ELSE 0
  /\ UNCHANGED <<candidates, runs, history, home>>
Next == Delete \/ Pin \/ Send \/ ForgetJob \/ Invalidate \/ Click \/ Complete \/ NavigateAway
        \/ (phase \in {"other", "open"} /\ UNCHANGED vars)
Spec == Init /\ [][Next]_vars
Safe ==
  /\ home \notin runs
  /\ (home # 0 => candidates[home] # "deleted")
  /\ history \subseteq runs
  /\ (choice # 0 => phase = "open" /\ candidates[choice] = "resumable" /\ choice \notin runs)
  /\ (phase = "open" => choice = IF home \in Eligible THEN home ELSE 0)
  /\ (phase = "other" => choice = 0)
=============================================================================

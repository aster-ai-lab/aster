------------------------ MODULE DesktopSpiritChat ------------------------
EXTENDS Naturals, FiniteSets
\* Zero means no binding. Retained origin outlives the visible job history.
VARIABLES candidates, runs, history, home, recent, phase, choice
vars == <<candidates, runs, history, home, recent, phase, choice>>
Ids == 1..3
Kinds == {"resumable", "otherHome", "otherAgent", "unavailable", "deleted"}
Init ==
  /\ candidates \in [Ids -> Kinds]
  /\ runs \in SUBSET Ids
  /\ history = runs
  /\ home = 0 /\ recent = 0 /\ phase = "idle" /\ choice = 0
Eligible == {i \in Ids : candidates[i] = "resumable" /\ i \notin runs}
Resume == IF recent \in Eligible THEN recent ELSE IF home \in Eligible THEN home ELSE 0
Visit ==
  /\ phase = "idle" /\ recent' \in Eligible
  /\ UNCHANGED <<candidates, runs, history, home, phase, choice>>
Pin ==
  /\ phase = "idle" /\ home' \in Eligible /\ recent' = home'
  /\ UNCHANGED <<candidates, runs, history, phase, choice>>
Send ==
  /\ phase = "idle"
  /\ recent' \in Eligible
  /\ home' = IF home \in Eligible THEN home ELSE recent'
  /\ UNCHANGED <<candidates, runs, history, phase, choice>>
ForgetJob ==
  /\ phase = "idle" /\ history' \in SUBSET history
  /\ UNCHANGED <<candidates, runs, home, recent, phase, choice>>
Delete ==
  /\ phase = "idle"
  /\ \E i \in Ids :
      /\ candidates[i] # "deleted"
      /\ candidates' = [candidates EXCEPT ![i] = "deleted"]
      /\ home' = IF i = home THEN 0 ELSE home
  /\ UNCHANGED <<runs, history, recent, phase, choice>>
Invalidate ==
  /\ phase = "idle"
  /\ \E i \in {home,recent} \cap Eligible :
       \E kind \in Kinds \ {"deleted"} : candidates' = [candidates EXCEPT ![i] = kind]
  /\ UNCHANGED <<runs, history, home, recent, phase, choice>>
Click ==
  /\ phase = "idle" /\ phase' = "checking"
  /\ UNCHANGED <<candidates, runs, history, home, recent, choice>>
NavigateAway ==
  /\ phase = "checking" /\ phase' = "other"
  /\ UNCHANGED <<candidates, runs, history, home, recent, choice>>
Complete ==
  /\ phase = "checking" /\ phase' = "open"
  /\ choice' = Resume
  /\ UNCHANGED <<candidates, runs, history, home, recent>>
Next == Visit \/ Delete \/ Pin \/ Send \/ ForgetJob \/ Invalidate \/ Click \/ Complete \/ NavigateAway
        \/ (phase \in {"other", "open"} /\ UNCHANGED vars)
Spec == Init /\ [][Next]_vars
Safe ==
  /\ home \notin runs
  /\ (home # 0 => candidates[home] # "deleted")
  /\ history \subseteq runs
  /\ (choice # 0 => phase = "open" /\ candidates[choice] = "resumable" /\ choice \notin runs)
  /\ recent \notin runs
  /\ (phase = "open" /\ recent \in Eligible => choice = recent)
  /\ (phase = "open" /\ recent \notin Eligible => choice = IF home \in Eligible THEN home ELSE 0)
  /\ (phase = "other" => choice = 0)
=============================================================================

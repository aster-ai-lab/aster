---------------------- MODULE DesktopOfficeSelection ----------------------
EXTENDS Naturals
\* Refines the choice of a reviewed batch in DesktopOffice. All offered IDs
\* have already passed the request, target and duplicate checks.
Targets == {1, 2, 3}
VARIABLES offered, excluded, manual, locked, phase, written
vars == <<offered, excluded, manual, locked, phase, written>>
Selected == offered \ excluded
Init == /\ offered \in (SUBSET Targets) \ {{}}
        /\ locked \in SUBSET Targets
        /\ excluded = {} /\ manual = {} /\ phase = "review" /\ written = {}
Toggle(t) == /\ phase = "review" /\ t \in offered /\ offered # {t}
             /\ excluded' = IF t \in excluded THEN excluded \ {t} ELSE excluded \cup {t}
             /\ UNCHANGED <<offered, manual, locked, phase, written>>
Edit(t) == /\ phase = "review" /\ manual' = manual \cup {t}
           /\ UNCHANGED <<offered, excluded, locked, phase, written>>
\* A stale workbook may conservatively reject even unrelated edits.
Commit == /\ phase = "review" /\ Selected # {}
          /\ IF manual # {} \/ Selected \cap locked # {}
                THEN /\ phase' = "conflict" /\ UNCHANGED written
                ELSE /\ phase' = "applied" /\ written' = Selected
          /\ UNCHANGED <<offered, excluded, manual, locked>>
Leave == /\ phase \in {"review", "conflict"} /\ phase' = "closed"
         /\ UNCHANGED <<offered, excluded, manual, locked, written>>
Next == (\E t \in Targets: Toggle(t) \/ Edit(t)) \/ Commit \/ Leave
        \/ (phase \in {"closed", "applied"} /\ UNCHANGED vars)
Scoped == excluded \subseteq offered /\ written \subseteq offered
Untouched == written \cap (excluded \cup manual \cup locked) = {}
EnabledExactly == (ENABLED Commit) <=> (phase = "review" /\ Selected # {})
Atomic == IF phase = "applied" THEN written = Selected /\ written # {} ELSE written = {}
AcceptValid == [][(phase = "review" /\ manual = {} /\ Selected # {} /\
                   Selected \cap locked = {} /\ phase' \in {"conflict", "applied"})
                   => written' = Selected]_vars
Terminal == [][(phase \in {"applied", "closed"} => UNCHANGED vars)]_vars
=============================================================================

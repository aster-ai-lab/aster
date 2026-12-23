------------------------ MODULE DesktopOfficeTextSave -------------------------
EXTENDS Naturals
\* Both tabs start with local edits. Confirmation can target one tab or both.
Tabs == {1, 2}
VARIABLES opened, dirty, saving, dialog, changed
vars == <<opened, dirty, saving, dialog, changed>>
Init == /\ opened = Tabs /\ dirty = Tabs /\ saving = {}
        /\ dialog = {} /\ changed = {}
Save(t) ==
    /\ dialog = {} /\ t \in dirty \ saving
    /\ saving' = saving \cup {t}
    /\ UNCHANGED <<opened, dirty, dialog, changed>>
External(t) ==
    /\ t \in dirty \ changed /\ changed' = changed \cup {t}
    /\ UNCHANGED <<opened, dirty, saving, dialog>>
Reply(t, ok) ==
    /\ t \in saving /\ saving' = saving \ {t}
    /\ dirty' = IF ok /\ t \notin changed THEN dirty \ {t} ELSE dirty
    /\ UNCHANGED <<opened, dialog, changed>>
Ask(group) ==
    /\ dialog = {} /\ group \subseteq opened /\ group \cap dirty # {}
    /\ dialog' = group /\ UNCHANGED <<opened, dirty, saving, changed>>
Confirm ==
    /\ dialog # {} /\ dialog' = {}
    /\ IF dialog \cap saving = {}
          THEN /\ opened' = opened \ dialog /\ dirty' = dirty \ dialog
          ELSE UNCHANGED <<opened, dirty>>
    /\ UNCHANGED <<saving, changed>>
Next == Confirm \/ (\E group \in SUBSET Tabs : Ask(group))
        \/ (\E t \in Tabs : Save(t) \/ External(t) \/ Reply(t, TRUE) \/ Reply(t, FALSE))
        \/ (dirty = {} /\ UNCHANGED vars)
KeepPending == saving \subseteq dirty /\ dirty \subseteq opened
NoPartialClose == [][(dialog \cap saving # {} => UNCHANGED opened)]_vars
ConflictKeepsDraft == [][(changed \cap saving \subseteq dirty')]_vars
CanDiscard == dialog # {} /\ dialog \cap saving = {} => ENABLED (Confirm /\ opened' # opened)
=============================================================================

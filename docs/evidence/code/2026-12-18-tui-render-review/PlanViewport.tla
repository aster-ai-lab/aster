-------------------------- MODULE PlanViewport --------------------------
EXTENDS Naturals, Sequences

\* Fixed rows account for status, shortcuts and any other rows below
\* the overlay. The prompt can scroll but always retains one row.
VARIABLES height, fixed, requested, width, keys
vars == <<height, fixed, requested, width, keys>>
Init ==
    /\ height \in 8..24
    /\ fixed \in 0..5
    /\ requested \in 1..(height \div 2)
    /\ width \in 8..40
    /\ keys \in {<<1,1,1,1,1>>, <<1,1,1>>, <<1,1>>, <<5,3,4>>}
Next == UNCHANGED vars

Sub(a,b) == IF a > b THEN a - b ELSE 0
Room == Sub(height, fixed)
Shortfall == Sub(7, Sub(Room, requested))
Prompt == IF requested > Shortfall THEN requested - Shortfall ELSE 1
KeepPrompt == Prompt \in 1..requested
KeepPlan == Room >= 8 => Room - Prompt >= 7
NoShrinkIfFits == Room >= 7 + requested => Prompt = requested

\* Worst case fallback when descriptive labels do not fit. Width
\* excludes the borders. Adjacent buttons need one blank cell.
RECURSIVE Pack(_)
Pack(n) ==
    IF n = 0 THEN [rows |-> 0, used |-> 0]
    ELSE LET prev == Pack(n-1)
             last == prev.used + 1 + keys[n]
         IN IF prev.rows = 0 \/ last > width
            THEN [rows |-> prev.rows + 1, used |-> keys[n]]
            ELSE [rows |-> prev.rows, used |-> last]
NoClip == \A n \in 1..Len(keys) : Pack(n).used <= width
KeepBody == Pack(Len(keys)).rows + 2 + 1 + 2 <= 7
===========================================================================

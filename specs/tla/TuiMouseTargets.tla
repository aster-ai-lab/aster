------------------------- MODULE TuiMouseTargets -------------------------
EXTENDS Naturals
CONSTANT Limit
VARIABLES width, pad, gap, rail, active, key, label, x
vars == <<width, pad, gap, rail, active, key, label, x>>
Inputs ==
    /\ width \in 1..Limit
    /\ pad \in 0..2
    /\ gap \in 0..2
    /\ rail \in BOOLEAN
    /\ active \in BOOLEAN
    /\ key \in 1..4
    /\ label \in 1..5
    /\ x \in 0..width
Next == UNCHANGED vars

\* AgentViewLayout and AgentView::draw. Coordinates start at the pane origin.
Min(a,b) == IF a < b THEN a ELSE b
Sub(a,b) == IF a > b THEN a - b ELSE 0
Track == Sub(width, gap + 1)
ContentEnd == Min(Sub(width, pad), Track)
Gutter == active /\ ~rail /\ Min(ContentEnd, Track) <= x /\ x < width
Disjoint == Gutter => x >= ContentEnd /\ x < width
AllGutterCells == (active /\ ~rail /\ ContentEnd <= x /\ x < width) => Gutter
TrackReachable == (active /\ ~rail /\ x = Track) => Gutter

\* ShortcutsBar::render. One single-key hint at the current paint origin.
Fits == key + 1 + label <= width
Hit == active /\ Fits /\ x < key + 1 + label
Complete == Hit => (x < width /\ key < width /\ width - key >= label + 1)
NoDeadLabel == (active /\ Fits /\ key < x /\ x <= key + label) => Hit
===========================================================================

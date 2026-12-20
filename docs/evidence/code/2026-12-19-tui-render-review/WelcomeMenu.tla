------------------------- MODULE WelcomeMenu -------------------------
EXTENDS Naturals, FiniteSets

\* Coordinates are relative to the menu after horizontal insets.
\* The optional import action occupies item 0. All other actions use
\* the entire painted row and keep their absolute index on every page.
VARIABLES width, rows, count, selected, hasImport
vars == <<width, rows, count, selected, hasImport>>
Init ==
    /\ width \in 1..120
    /\ rows \in 1..5
    /\ count \in 1..5
    /\ selected = 0
    /\ hasImport \in BOOLEAN

First(i) == (i \div rows) * rows
Visible(i) == First(i)..(First(i) + rows - 1) \cap (0..(count-1))
Down(i) == IF First(i) + rows < count THEN First(i) + rows ELSE i
Up(i) == IF First(i) > 0 THEN First(i) - 1 ELSE i
Next == /\ selected' \in {Down(selected), Up(selected), (selected+1) % count}
        /\ UNCHANGED <<width, rows, count, hasImport>>

SelectedVisible == selected \in Visible(selected)
CanScroll ==
    /\ (count-1 \notin Visible(selected) => First(Down(selected)) > First(selected))
    /\ (0 \notin Visible(selected) => First(Up(selected)) < First(selected))
Hit(y) == First(selected) + y
ExactIndex ==
    \A i \in Visible(selected) :
        LET y == i % rows IN y < rows /\ Hit(y) = i

\* The import shortcut is "ctrl+i  [x]" or just "[x]". At widths
\* below six the control is hidden to keep the label actionable.
KeyWidth == IF width >= 16 THEN 11 ELSE IF width >= 6 THEN 3 ELSE 0
LabelBudget == IF KeyWidth = 0 THEN width ELSE width - KeyWidth - 1
PaintedX == IF KeyWidth = 0 THEN {} ELSE (width-3)..(width-1)
Dismiss(i,x) == hasImport /\ i = 0 /\ width >= 6 /\ x + 3 >= width /\ x < width
Separated ==
    /\ LabelBudget >= 1
    /\ (KeyWidth > 0 => LabelBudget + 1 + KeyWidth <= width)
    /\ (width >= 6 => Cardinality(PaintedX) = 3)
    /\ \A i \in Visible(selected), x \in 0..width :
         Dismiss(Hit(i % rows),x) = (hasImport /\ i = 0 /\ x \in PaintedX)
======================================================================

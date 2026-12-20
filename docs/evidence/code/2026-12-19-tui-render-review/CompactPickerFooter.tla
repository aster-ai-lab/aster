-------------------------- MODULE CompactPickerFooter --------------------------
EXTENDS Naturals, Sequences
VARIABLES width, height, preview, consent, count
vars == <<width, height, preview, consent, count>>
Init == /\ width \in 20..66 /\ height \in 8..24
        /\ preview \in BOOLEAN /\ consent \in BOOLEAN /\ count \in 1..26
Next == UNCHANGED vars
\* Full hints include the non-clickable double-click help. Short ones omit it.
Long == (IF preview THEN <<5,5>> ELSE <<1,1>>) \o <<12,19,10>>
        \o (IF consent THEN <<>> ELSE <<7>>)
Short == <<1,1,5,3>> \o (IF consent THEN <<>> ELSE <<1>>)
RECURSIVE Rows(_,_,_)
Rows(keys,used,gap) ==
    IF Len(keys) = 0 THEN 1
    ELSE LET next == used + (IF used = 0 THEN 0 ELSE gap) + Head(keys)
         IN IF next <= width THEN Rows(Tail(keys),next,gap)
            ELSE 1 + Rows(Tail(keys),Head(keys),gap)
Full == Rows(Long,0,5)
Brief == Rows(Short,0,IF width < 25 THEN 3 ELSE 5)
UseShort == height < 2 + Full + 7 \/ (Full > 1 /\ 4 + Full + count > height)
Footer == IF UseShort THEN Brief ELSE Full
Body == height - 2 - Footer
Fits == /\ Body >= 4
        /\ Footer <= Full
        /\ (count + 2 > Body => Footer = Brief)
        /\ \A i \in 1..Len(Long) : Long[i] <= width
===============================================================================

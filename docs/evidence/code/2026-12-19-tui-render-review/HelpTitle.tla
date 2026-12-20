---------------------------- MODULE HelpTitle ----------------------------
EXTENDS Naturals
VARIABLES width, page
Init == /\ width \in 20..100
        /\ page = "browse"
Next == /\ width' \in 20..100
        /\ page' \in {"browse", "detail", "filtered", "empty"}
Modal == IF width < 44 THEN width ELSE 44
TitleLength == IF width - 12 >= 18 THEN 18 ELSE IF width - 12 >= 9 THEN 9 ELSE 4
Fits == TitleLength + 12 <= Modal
Longest == /\ (TitleLength < 18 => Modal < 30)
           /\ (TitleLength < 9 => Modal < 21)
=============================================================================

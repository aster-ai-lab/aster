--------------------------- MODULE PlanStrip ---------------------------
EXTENDS Integers, FiniteSets
VARIABLES top, height, focus
Init == /\ top \in 0..80
        /\ height \in 0..24
        /\ focus \in {"preview", "prompt", "comment"}
Next == UNCHANGED <<top, height, focus>>
Input == IF focus = "preview" THEN 0 ELSE 1
Bottom == top + height
Draft == IF Input = 1 /\ height > 0 THEN {Bottom-1} ELSE {}
Controls == IF height > Input THEN {Bottom-Input-1} ELSE {}
Title == IF height > Input+1 THEN {top} ELSE {}
Paint == Draft \cup Controls \cup Title
Fits == /\ Paint \subseteq top..(Bottom-1)
        /\ Cardinality(Paint) = Cardinality(Draft) + Cardinality(Controls) + Cardinality(Title)
        /\ (height > 0 /\ focus # "preview" => Bottom-1 \in Draft)
        /\ (height >= 2 => Controls # {})
        /\ (height >= 3 => top \in Title)
=============================================================================

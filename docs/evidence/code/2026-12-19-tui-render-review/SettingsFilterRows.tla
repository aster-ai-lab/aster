----------------------- MODULE SettingsFilterRows -----------------------
EXTENDS Integers
VARIABLES height, focused, populated, y, previous
Init == /\ height \in 0..50
        /\ previous \in 0..50
        /\ focused \in BOOLEAN
        /\ populated \in BOOLEAN
        /\ y \in -1..51
Next == UNCHANGED <<height, focused, populated, y, previous>>
Visible(h) == h >= 4 \/ (h >= 2 /\ (focused \/ populated))
Hit(h) == Visible(h) /\ y = 0
Divider(h) == h >= 5 /\ y = 1
Top(h) == IF h >= 5 THEN 2 ELSE IF Visible(h) THEN 1 ELSE 0
List(h) == y >= Top(h) /\ y < h
Partition ==
  /\ (Hit(height) => ~List(height) /\ ~Divider(height))
  /\ (Divider(height) => ~List(height))
  /\ ((Hit(height) \/ Divider(height) \/ List(height)) <=> (0 <= y /\ y < height))
  /\ (Hit(previous) /\ ~Visible(height) => ~Hit(height))
  /\ (height > 0 => Top(height) < height)
========================================================================

-------------------- MODULE PluginRow --------------------
EXTENDS Integers
VARIABLES width, name, retry
Init == /\ width \in 0..200
        /\ name \in 1..240
        /\ retry \in BOOLEAN
Next == UNCHANGED <<width, name, retry>>
Primary == IF retry THEN 7 ELSE 9
Buttons == Primary + 1 + 3
Hint == IF width - 1 > Buttons + 7 + 12 THEN 7 ELSE 0
ActionX == width - Buttons - Hint
Budget == IF ActionX > 2 THEN ActionX - 2 ELSE 0
Prefix == IF retry THEN 17 ELSE 8
Suffix == IF retry THEN 7 ELSE 8
Full == Prefix + name + Suffix
Label == IF Full <= Budget THEN Full
         ELSE IF Prefix + name <= Budget THEN Prefix + name
         ELSE IF name <= Budget THEN name ELSE Budget
Fits == width > Buttons =>
        /\ ActionX >= 1
        /\ ActionX + Primary + Hint + 1 = width - 3
        /\ Label > 0 => 1 + Label < ActionX
        /\ name <= Budget => Label >= name
        /\ Hint > 0 => Budget >= 12
==========================================================

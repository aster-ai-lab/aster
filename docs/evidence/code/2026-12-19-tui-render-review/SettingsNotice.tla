---- MODULE SettingsNotice ----
EXTENDS Integers
VARIABLE width, cells, tip
Init == /\ width \in 3..240
        /\ cells \in 0..(width - 2)
        /\ tip \in BOOLEAN
Next == UNCHANGED <<width, cells, tip>>
Left == (width - cells - 2) \div 2
Right == width - Left - cells - 2
Centered == Left >= 0 /\ Right >= 0 /\ Right - Left \in 0..1
OutsideShortcuts ==
    \A height \in 6..50, shortcuts \in 1..3 :
        LET border == height - 1
            first == border - shortcuts
            y == IF tip THEN first - 1 ELSE border
        IN y \in 1..border /\ y \notin first..(border - 1)
====

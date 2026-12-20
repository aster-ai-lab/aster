---- MODULE MediaButtonWidth ----
EXTENDS Integers
VARIABLES width, clock, duration
Init == /\ width \in 4..180
        /\ clock \in {0} \cup (4..11)
        /\ duration \in 4..11
Next == UNCHANGED <<width, clock, duration>>
Full == clock + 3 + duration
Primary == IF clock = 0 THEN 6 ELSE IF Full + 7 <= width THEN Full ELSE clock
Compact == Primary + 6 > width
LeftText == IF Compact /\ clock = 0 THEN 4 ELSE Primary
Right == IF Compact /\ width < 12 THEN 4 ELSE 6
Left == IF Compact /\ LeftText + 1 + Right > width THEN 0 ELSE LeftText
Available == width - Left - Right
Gap == IF Left = 0 THEN 0 ELSE IF Available < 3 THEN Available ELSE 3
X == (Available-Gap) \div 2
Y == X+Left+Gap
Fits == /\ X >= 0 /\ Y >= X+Left
        /\ Y+Right <= width
        /\ width-(Y+Right)-X \in {0,1}
        /\ width >= 12 => Right = 6
        /\ clock = 0 /\ width >= 9 => Left >= 4
        /\ clock > 0 /\ width >= clock+6 => Left >= clock
====

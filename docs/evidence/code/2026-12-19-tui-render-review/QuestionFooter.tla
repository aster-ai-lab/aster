-------------------- MODULE QuestionFooter --------------------
EXTENDS Integers
VARIABLES width, button, available, body
Init == /\ width \in 11..150
        /\ button \in {12, 14}
        /\ available \in 0..40
        /\ body \in 1..20
Next == UNCHANGED <<width, button, available, body>>
Fits == width >= button + 2
Pad == IF width >= button + 6 THEN 3 ELSE (width - button) \div 2
Left == width - Pad - button
EndHints == IF Fits THEN Left - 1 ELSE width - 1
Footer == IF available < body + 3 THEN 1 ELSE 3
Requested == IF available < body + Footer THEN body + Footer ELSE available
Safe == /\ Fits => (Left >= 1 /\ Left + button < width /\ EndHints < Left)
        /\ Requested - Footer >= body
        /\ Requested > available => (Footer = 1 /\ Requested = body + 1)
        /\ available >= body + 3 => Footer = 3
================================================================

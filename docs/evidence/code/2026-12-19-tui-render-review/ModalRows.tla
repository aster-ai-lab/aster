----------------------------- MODULE ModalRows -------------------------------
EXTENDS Naturals
VARIABLES body, lines, viewport, margin, notice
vars == <<body, lines, viewport, margin, notice>>
Min(a, b) == IF a < b THEN a ELSE b
Prompt == Min(body, lines)
ListRows == body - Prompt
Cap == IF notice THEN 12 ELSE 30
Outer == Min(viewport, Cap + 2 * margin)
Top == (viewport - Outer) \div 2
Init == /\ body \in 1..40
        /\ lines \in 1..20
        /\ viewport \in 12..60
        /\ margin \in 0..2
        /\ notice \in BOOLEAN
Next == /\ notice' = ~notice
        /\ UNCHANGED <<body, lines, viewport, margin>>
Spec == Init /\ [][Next]_vars
Fits == /\ Prompt > 0
        /\ Prompt + ListRows = body
        /\ (lines > body => Prompt - 1 \in 0..(lines-1) /\ ListRows = 0)
        /\ (lines < body => ListRows > 0 /\ Prompt = lines)
        /\ Outer - 2 * margin \in 1..Cap
        /\ viewport - Top - Outer \in Top..(Top + 1)
=============================================================================

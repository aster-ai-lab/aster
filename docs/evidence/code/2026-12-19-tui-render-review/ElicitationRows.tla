------------------------ MODULE ElicitationRows ------------------------
EXTENDS Integers
VARIABLES height, actions, title, message, banner, body
Init == /\ height \in 6..40 /\ actions \in 1..2 /\ title \in 1..8
        /\ message \in 0..3 /\ banner \in 0..2 /\ body \in 0..12
Next == UNCHANGED <<height, actions, title, message, banner, body>>
Min(a,b) == IF a < b THEN a ELSE b
Max(a,b) == IF a > b THEN a ELSE b
Flag(p) == IF p THEN 1 ELSE 0
Space == height - actions
Head == Space - Flag(body > 0)
TitleRows == IF title > Head - banner - Min(1,message) THEN 1 ELSE title
MessageRows == Min(message, Max(0, Head - TitleRows - banner))
Used == TitleRows + MessageRows + banner
Budget == Max(3, Space - Used - 2)
Extra == Max(0, Space - Used - Min(body,Budget))
Start == Used + Flag(Extra >= 4) + Flag(Extra >= 3) + Flag(Extra >= 2)
Buttons == Space - Flag(Extra >= 5)
Stop == Buttons - Flag(Extra >= 1)
Fits == /\ TitleRows >= 1 /\ Buttons + actions <= height
        /\ Start <= Stop /\ (body > 0 => Start < Stop)
        /\ (Space - Used >= body + 2 => Stop - Start >= body)
        /\ (Extra >= 5 => Stop - Start >= Min(body,3))
========================================================================

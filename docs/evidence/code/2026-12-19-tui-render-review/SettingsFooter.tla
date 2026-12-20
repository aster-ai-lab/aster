----------------------------- MODULE SettingsFooter -----------------------------
EXTENDS Naturals, Sequences
VARIABLES width, height, compact, locked, vim, toggle
vars == <<width, height, compact, locked, vim, toggle>>
Init == /\ width \in 18..106 /\ height \in 8..32
        /\ compact \in BOOLEAN /\ locked \in BOOLEAN
        /\ vim \in BOOLEAN /\ toggle \in BOOLEAN
Next == UNCHANGED vars
Min(a,b) == IF a < b THEN a ELSE b
Pad == IF compact THEN 0 ELSE 1
Buttons(short) ==
  LET nav == IF short THEN <<1,1,1,1>> ELSE <<3,3,5,5>>
      edit == IF locked THEN <<>> ELSE IF short THEN <<5,5>>
              ELSE <<12, IF toggle THEN 12 ELSE 10>>
      more == IF short THEN <<1,1>> ELSE <<8,8>>
      reset == IF locked THEN <<>> ELSE IF short THEN <<1>> ELSE <<7>>
      close == IF short THEN <<6>> ELSE <<12>>
      search == IF ~vim THEN <<>> ELSE IF short THEN <<1>> ELSE <<8>>
  IN nav \o edit \o more \o reset \o close \o search
RECURSIVE Rows(_, _, _)
Rows(keys, used, short) ==
  IF Len(keys) = 0 THEN 1
  ELSE LET n == used + (IF used = 0 THEN 0 ELSE IF short /\ width < 25 THEN 3 ELSE 5) + Head(keys)
       IN IF n <= width THEN Rows(Tail(keys), n, short)
          ELSE 1 + Rows(Tail(keys), Head(keys), short)
Short == height < 2 + Pad + Rows(Buttons(FALSE),0,FALSE) + 7
Lines == Rows(Buttons(Short),0,Short)
Tip == height >= 2 + Pad + Lines + 10
Footer == Lines + (IF Tip THEN 1 ELSE 0)
Top == IF height >= 2 + Footer + 5 THEN Pad ELSE 0
Margin == IF compact \/ height < 2 + Top + Footer + 7 THEN 0
          ELSE Min(3, (height - 2 - Top - Footer - 7) \div 2)
Body == height - 2 - Top - Footer - 2 * Margin
Fits == /\ height >= 2 + Top + Footer + 2 * Margin + 3
        /\ (Tip => Body >= 7)
        /\ \A i \in 1..Len(Buttons(Short)) : Buttons(Short)[i] <= width
===============================================================================

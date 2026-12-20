------------------------ MODULE SettingsStepper -------------------------
EXTENDS Integers
VARIABLES width, digits, before, after
Init == /\ width \in 8..240
        /\ digits \in 1..3
        /\ before \in 1..digits
        /\ after \in 1..digits
Next == UNCHANGED <<width,digits,before,after>>
Field(n) == IF n > digits THEN n ELSE digits
Gap(n) == IF width >= Field(n)+6 THEN 2 ELSE 1
Left(n) == (width - (2 + Field(n) + 2 * Gap(n))) \div 2
Start(n) == Left(n) + 1 + Gap(n) + (Field(n) - n) \div 2
Right(n) == Left(n) + 1 + 2 * Gap(n) + Field(n)
Stable == /\ Left(before) = Left(after)
          /\ Right(before) = Right(after)
          /\ 0 <= Left(after)
          /\ Right(after) < width
          /\ Start(after) >= Left(after) + 2
          /\ Start(after) + after < Right(after)
=========================================================================

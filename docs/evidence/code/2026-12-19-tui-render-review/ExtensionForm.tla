-------------------- MODULE ExtensionForm --------------------
EXTENDS Integers
VARIABLES fields, height, invalid
Init == /\ fields \in 1..2
        /\ height \in 4..200
        /\ invalid = FALSE
Next == /\ UNCHANGED <<fields,height>>
        /\ invalid' = ~invalid
Separators == fields - 1
FieldHeight == IF 4 * fields + Separators > height THEN 1 ELSE 3
Rows == fields * (FieldHeight + 1)
Gap == IF Rows + Separators <= height THEN 1 ELSE 0
Spare == height - Rows - Gap * Separators
Top == Spare \div 2
Label(i) == Top + i * (FieldHeight + 1 + Gap)
Bottom(i) == Label(i) + FieldHeight
After == Bottom(fields - 1) + 1
ErrorRow == IF ~invalid THEN -1 ELSE
              IF Spare = 0 THEN Label(0)
              ELSE IF After + 1 < height THEN After + 1 ELSE height - 1
Fits == /\ Spare >= 0
        /\ \A i \in 0..(fields - 1) :
              /\ 0 <= Label(i) /\ Label(i) < Bottom(i) /\ Bottom(i) < height
              /\ i > 0 => Label(i) > Bottom(i - 1)
        /\ invalid => (ErrorRow >= 0 /\ ErrorRow < height)
        /\ invalid => (ErrorRow = Label(0) \/ ErrorRow >= After)
Stable == [][UNCHANGED <<Top, FieldHeight, Gap>>]_<<fields, height, invalid>>
=================================================================

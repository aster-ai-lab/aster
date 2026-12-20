------------------------ MODULE CodeLineRanges ------------------------
EXTENDS Integers, Sequences
VARIABLES indent, body, eol
\* Two successive lines. The first ends in LF or CRLF. The final
\* terminator is optional. Each parser body is a verified byte suffix.
Init == /\ indent \in [1..2 -> 0..7]
        /\ body \in [1..2 -> 0..5]
        /\ eol \in [1..2 -> 0..2]
        /\ eol[1] > 0
        /\ body[2] + indent[2] + eol[2] > 0
Next == UNCHANGED <<indent, body, eol>>
Raw(i) == indent[i] + body[i] + eol[i]
Start(i) == IF i = 1 THEN 0 ELSE Raw(1)
First(i) == Start(i) + (Raw(i) - eol[i]) - body[i]
EndAt(i) == Start(i) + Raw(i)
Offsets(a,b) == [j \in 1..(b-a) |-> a+j-1]
Content(i) == Offsets(First(i),EndAt(i))
Source(i) == Offsets(Start(i),First(i)) \o Content(i)
Exact == /\ Source(1) \o Source(2) = Offsets(0,Raw(1)+Raw(2))
         /\ \A i \in 1..2 :
              /\ First(i) >= Start(i)
              /\ First(i) <= EndAt(i)
              /\ Len(Content(i)) = body[i] + eol[i]
              /\ \A j \in 1..Len(Content(i)) :
                    Content(i)[j] = Start(i) + indent[i] + j - 1
=======================================================================

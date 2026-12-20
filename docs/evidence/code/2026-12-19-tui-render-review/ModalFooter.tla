----------------------------- MODULE ModalFooter -----------------------------
EXTENDS Naturals, Sequences
VARIABLES width, labels, rows
vars == <<width, labels, rows>>
\* Cell widths of the signed integer controls, then commit, cancel and reset.
\* Also exercise the picker with and without a search control.
Cases == {<<4,4,4,4,12,10,7>>, <<4,4,5,5,12,10,7>>,
          <<1,1,12,9>>, <<1,1,12,9,8>>,
          <<1,1,12,8,9>>, <<1,1,12,8>>, <<8,9>>, <<8>>}
Gap == 5
RECURSIVE Span(_)
Span(s) == IF Len(s) = 1 THEN Head(s)
           ELSE Head(s) + Gap + Span(Tail(s))
Init == /\ width \in 12..160 /\ labels \in Cases /\ rows = << <<Head(labels)>> >>
RECURSIVE Flatten(_)
Flatten(rs) == IF rs = <<>> THEN <<>> ELSE Head(rs) \o Flatten(Tail(rs))
Step == LET i == Len(Flatten(rows)) + 1
            j == Len(rows)
        IN IF i > Len(labels) THEN UNCHANGED vars
           ELSE /\ UNCHANGED <<width, labels>>
                /\ rows' = IF Span(rows[j]) + Gap + labels[i] <= width
                           THEN [rows EXCEPT ![j] = Append(@,labels[i])]
                           ELSE Append(rows, <<labels[i]>>)
Spec == Init /\ [][Step]_vars
Start(s,i) == (width - Span(s)) \div 2 +
              (IF i = 1 THEN 0 ELSE Span(SubSeq(s,1,i-1)) + Gap)
Layout == /\ Flatten(rows) = SubSeq(labels,1,Len(Flatten(rows)))
          /\ \A j \in DOMAIN rows:
                LET s == rows[j] IN
                /\ Span(s) <= width
                /\ \A i \in DOMAIN s:
                    /\ Start(s,i) + s[i] <= width
                    /\ (i < Len(s) => Start(s,i) + s[i] + Gap = Start(s,i+1))
                /\ width - (Start(s,Len(s)) + s[Len(s)]) \in Start(s,1)..(Start(s,1)+1)
                /\ (j < Len(rows) => Span(s) + Gap + Head(rows[j+1]) > width)
=============================================================================

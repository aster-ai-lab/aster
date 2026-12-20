---- MODULE DiagramRow ----
EXTENDS Integers, Sequences
VARIABLES width, busy
Init == /\ width \in 0..240
        /\ busy \in BOOLEAN
Next == UNCHANGED <<width,busy>>
\* Prefix including space, button widths and inter-button space in cells.
Layouts == << <<12,12,17,13,3>>, <<10,12,17,13,1>>, <<0,12,17,13,1>>,
              <<0,6,11,13,1>>, <<0,6,6,8,1>>, <<0,6,6,8,0>>,
              <<0,3,6,5,1>>, <<0,3,6,5,0>>, <<0,3,6,4,0>> >>
EndOf(r) == r[1]+r[2]+r[3]+r[4]+2*r[5]
Eligible == {i \in DOMAIN Layouts : EndOf(Layouts[i]) <= width} \cup {Len(Layouts)}
Row == Layouts[CHOOSE i \in Eligible : \A j \in Eligible : i <= j]
Start == <<Row[1],Row[1]+Row[2]+Row[5],Row[1]+Row[2]+Row[3]+2*Row[5]>>
Stop(i) == Start[i]+Row[i+1]
Painted == {i \in 1..3 : Stop(i) <= width}
Hint == busy /\ Stop(3)+Row[5]+18 <= width
Fits == /\ \A i \in Painted : 0 <= Start[i] /\ Start[i] < Stop(i) /\ Stop(i) <= width
        /\ \A i,j \in Painted : i < j => Stop(i) <= Start[j]
        /\ width >= 13 => Painted = 1..3
        /\ width >= 9 => 2 \in Painted
        /\ width >= 3 => 1 \in Painted
        /\ width >= 22 => Row[5] >= 1
        /\ width >= 44 => Row[2] = 12 /\ Row[3] = 17 /\ Row[4] = 13
        /\ Hint => Painted = 1..3 /\ Row[5] >= 1
====

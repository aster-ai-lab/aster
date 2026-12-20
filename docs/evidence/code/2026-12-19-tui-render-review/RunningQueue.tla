---------------------------- MODULE RunningQueue ----------------------------
EXTENDS Integers
VARIABLES height, count, selected
Init == /\ height \in 7..16
        /\ count \in 1..8
        /\ selected \in 1..count
Next == UNCHANGED <<height, count, selected>>
Min(a,b) == IF a < b THEN a ELSE b
Deficit(n) == IF n > height THEN n-height ELSE 0
Queue == Min(3,count)
\* Header, top and bottom frame, stop, two prompt rows and one hint row.
Requested == 7 + 5 + Queue
HistoryCut == Min(4, Deficit(Requested))
QueueCut == Min(Queue-1, Deficit(Requested-HistoryCut))
InfoCut == Min(1, Deficit(Requested-HistoryCut-QueueCut))
HintCut == Min(1, Deficit(Requested-HistoryCut-QueueCut-InfoCut))
History == 5 - HistoryCut
Rows == Queue - QueueCut
First == IF selected > Rows THEN selected - Rows + 1 ELSE 1
Stop == 1 + History + 1 + Rows + 1
Prompt == Stop+1
Fits == /\ History >= 1
        /\ Rows >= 1
        /\ First <= selected /\ selected < First+Rows
        /\ Stop < Prompt /\ Prompt < height
        /\ Prompt + (2-InfoCut) + (1-HintCut) <= height
        /\ height >= 9 => (InfoCut = 0 /\ HintCut = 0)
=============================================================================

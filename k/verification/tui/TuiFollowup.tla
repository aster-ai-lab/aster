------------------------- MODULE TuiFollowup -------------------------
EXTENDS Naturals, Sequences
CONSTANT Bound
VARIABLES trace, left, right, queued, mode, focus
vars == <<trace, left, right, queued, mode, focus>>

\* Symbols are complete graphemes. The cursor separates left and right.
\* An active turn is held throughout, with no history or modal dialog.
Glyphs == {"A", "I", "G", "X"}
Keys == Glyphs \cup {"L", "R", "B", "D", "E", "U", "P", "S"}
Draft == left \o right
Init == /\ trace = <<>>
        /\ left = <<>>
        /\ right = <<>>
        /\ queued = <<>>
        /\ mode = "composer"
        /\ focus = 0

\* X is the literal e key. On a selected row it enters the editor.
Selecting(k) == k = "U" /\ mode # "editing" /\ Draft = <<>> /\ queued # <<>>
Starting(k) == mode = "selected" /\ k \in {"X", "E"}
Saving(k) == mode = "editing" /\ k = "E" /\ Draft # <<>>
Deleting(k) == mode = "selected" /\ k \in {"B", "D"}
NextMode(k) == CASE Selecting(k) \/ (Deleting(k) /\ Len(queued) > 1) -> "selected"
                 [] Starting(k) -> "editing"
                 [] Saving(k) -> "composer"
                 [] OTHER -> IF mode = "editing" THEN "editing" ELSE "composer"

NextFocus(k) == CASE NextMode(k) = "composer" -> 0
                  [] Selecting(k) /\ mode = "composer" -> Len(queued)
                  [] Selecting(k) /\ mode = "selected" -> IF focus > 1 THEN focus - 1 ELSE 1
                  [] Deleting(k) /\ focus = Len(queued) -> focus - 1
                  [] OTHER -> focus

Saved == [queued EXCEPT ![focus] = Draft]
Update(k) ==
        CASE Starting(k) -> <<queued[focus], <<>>, queued>>
          [] Deleting(k) -> <<<<>>, <<>>, SubSeq(queued, 1, focus-1) \o SubSeq(queued, focus+1, Len(queued))>>
          [] Saving(k) -> <<<<>>, <<>>, Saved>>
          [] k \in Glyphs /\ ~Starting(k) -> <<Append(left, k), right, queued>>
          [] k = "L" /\ left # <<>> ->
                <<SubSeq(left, 1, Len(left)-1), <<left[Len(left)]>> \o right, queued>>
          [] k = "R" /\ right # <<>> -> <<Append(left, Head(right)), Tail(right), queued>>
          \* P and S kill the prefix or suffix on this single logical line.
          [] k = "P" -> <<<<>>, right, queued>>
          [] k = "S" -> <<left, <<>>, queued>>
          [] k = "B" /\ left # <<>> -> <<SubSeq(left, 1, Len(left)-1), right, queued>>
          [] k = "D" /\ right # <<>> -> <<left, Tail(right), queued>>
          [] k = "E" /\ mode = "composer" /\ Draft # <<>> -> <<<<>>, <<>>, Append(queued, Draft)>>
          [] k = "U" /\ Draft # <<>> -> <<<<>>, Draft, queued>>
          [] OTHER -> <<left, right, queued>>

Step(k) ==
    /\ trace' = Append(trace, k)
    /\ left' = Update(k)[1]
    /\ right' = Update(k)[2]
    /\ queued' = Update(k)[3]
    /\ mode' = NextMode(k)
    /\ focus' = NextFocus(k)

Next == IF Len(trace) < Bound THEN \E k \in Keys : Step(k)
        ELSE UNCHANGED vars

OnlyTypedGlyphs == /\ \A i \in DOMAIN Draft : Draft[i] \in Glyphs
                   /\ \A j \in DOMAIN queued :
                         queued[j] # <<>> /\ \A i \in DOMAIN queued[j] : queued[j][i] \in Glyphs
ModeValid == /\ mode \in {"composer", "editing", "selected"}
             /\ (mode # "composer" => queued # <<>>)
             /\ (IF mode = "composer" THEN focus = 0 ELSE focus \in DOMAIN queued)
             /\ (mode = "selected" => Draft = <<>>)
\* Only the focused row becomes an undo snapshot. All other rows still count.
RECURSIVE QueueSize(_)
QueueSize(q) == IF q = <<>> THEN 0 ELSE Len(Head(q)) + QueueSize(Tail(q))
NoDuplication == Len(Draft) + QueueSize(queued) - (IF mode = "editing" THEN Len(queued[focus]) ELSE 0) <=
                   Len(SelectSeq(trace, LAMBDA k : k \in Glyphs))
======================================================================

----------------------- MODULE NotePreview ------------------------
EXTENDS Naturals
VARIABLES revision, viewport, top
vars == <<revision, viewport, top>>
Rows(r) == IF r = "raw" THEN 3 ELSE 12
Limit(r,v) == IF Rows(r) > v THEN Rows(r) - v ELSE 0
MaxScroll == Limit(revision,viewport)
Heights == {1,2,3,6,12}
Init == /\ revision = "raw" /\ viewport \in Heights /\ top = 0
Resize == /\ revision' = revision /\ viewport' \in Heights
          /\ top' = IF top > Limit(revision,viewport')
                    THEN Limit(revision,viewport') ELSE top
Toggle == /\ revision' = IF revision = "raw" THEN "enhanced" ELSE "raw"
          /\ viewport' \in Heights /\ top' = 0
Down == /\ top < MaxScroll /\ top' = top + 1
        /\ UNCHANGED <<revision,viewport>>
Up == /\ top > 0 /\ top' = top - 1 /\ UNCHANGED <<revision,viewport>>
Next == Resize \/ Toggle \/ Down \/ Up
Visible == /\ top <= MaxScroll /\ top < Rows(revision)
           /\ (viewport >= Rows(revision) => top = 0)
Navigation == (ENABLED Up \/ ENABLED Down) <=> (Rows(revision) > viewport)
===================================================================

----------------------------- MODULE ModelBody -----------------------------
EXTENDS Naturals
VARIABLES x, prefix, badge, suffix, editing, fresh
vars == <<x, prefix, badge, suffix, editing, fresh>>
Init == /\ x \in {0, 3, 27}
        /\ prefix \in 2..120
        /\ badge \in {0, 8, 9}
        /\ suffix \in {0, 1, 9, 10, 19}
        /\ editing = FALSE /\ fresh = FALSE
Next == \/ /\ fresh' = ~editing /\ UNCHANGED <<x,prefix,badge,suffix,editing>>
        \/ /\ fresh' = FALSE /\ editing' \in BOOLEAN
           /\ UNCHANGED <<x,prefix,badge,suffix>>
First == x + prefix
Last == First + badge
End == Last + suffix
Cells == IF editing \/ ~fresh THEN {} ELSE x..(End-1)
Fields == IF fresh THEN (x..(First-1)) \cup (Last..(End-1)) ELSE {}
Tools == IF fresh THEN First..(Last-1) ELSE {}
Disjoint == /\ Fields \cap Tools = {}
            /\ Fields \cup Tools = Cells
            /\ (editing => ~fresh)
            /\ (badge = 0 => Tools = {})
=============================================================================

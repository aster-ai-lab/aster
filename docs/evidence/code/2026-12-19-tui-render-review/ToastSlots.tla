---- MODULE ToastSlots ----
EXTENDS Integers
VARIABLE state
Init == state = 0
Next == UNCHANGED state
Fits(w,l,v) ==
    LET span == (IF l+1 > v THEN l+1 ELSE v) + 2
        x == w - span - 1
    IN (l+v+2 > w-4 /\ l+1 <= w-4 /\ v <= w-4) =>
       (x >= 1 /\ x+span < w /\ x+1+l+1 < x+span /\ x+1+v < x+span)
Free(h,occupied) ==
    LET slots == {y \in 1..(h-1) : y \notin occupied /\ y+1 \notin occupied}
    IN slots = {} \/
       (LET y == CHOOSE i \in slots : \A j \in slots : j <= i
        IN y >= 1 /\ y+1 <= h /\ {y,y+1} \cap occupied = {})
Bounds == (\A w \in 5..40, l \in 0..20, v \in 1..20 : Fits(w,l,v))
          /\ (\A h \in 1..4 : \A occ \in SUBSET (1..h) : Free(h,occ))
====

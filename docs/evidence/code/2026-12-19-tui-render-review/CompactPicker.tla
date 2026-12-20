----------------------- MODULE CompactPicker -----------------------
EXTENDS Integers
VARIABLES width, items, capacity, longest
Init == /\ width \in 4..100
        /\ items \in 1..12
        /\ capacity \in 1..8
        /\ longest \in {1, 8, 14, 40, 60}
Next == UNCHANGED <<width,items,capacity,longest>>
Min(a,b) == IF a < b THEN a ELSE b
Budget(n) == (3*n) \div 5
Small == width-4-Budget(width-4)-1 < 10
Labels(n) == IF Small THEN Min(n,40) ELSE Min(Min(longest,40),Budget(n))
Help(n) == n-Labels(n)-1
Rows == Min(items,capacity)
Fits == /\ \A n \in {width-2,width-4}:
            /\ Labels(n) \in 0..n
            /\ (Small => Help(n) <= 0)
            /\ (~Small => Help(n) >= 10)
        /\ (Small => /\ (items <= capacity => Rows = items)
                     /\ (items > capacity => Rows = capacity))
======================================================================

---------------------------- MODULE NestedTable ----------------------------
EXTENDS Integers
VARIABLES cols, available, floor, heading, words
\* available excludes the list or quote prefix. Model only the constrained
\* path for nonempty columns, with one cell of padding per side.
Init == /\ cols \in 1..6
        /\ available \in 1..36
        /\ floor \in cols..(2*cols)
        /\ heading \in floor..(floor+6)
        /\ words \in floor..(floor+12)
Padded == available - (3*cols + 1)
Compact == Padded + 2*cols
Records == \/ floor > Padded
           \/ /\ heading <= Padded /\ words > Compact /\ Padded < 2*cols
           \/ /\ heading > Compact /\ available \div cols < 5
Tight == heading > Padded \/ (words > Padded /\ words <= Compact)
Budget == IF Tight THEN Compact ELSE Padded
Safe == ~Records =>
          /\ floor <= Budget
          /\ Budget + cols + 1 <= available
          /\ (words <= Compact => words <= Budget)
          /\ (heading <= Compact => heading <= Budget)
          /\ (words <= Padded /\ heading <= Padded => ~Tight)
          /\ (words > Compact /\ heading <= Padded => Padded >= 2*cols)
Next == UNCHANGED <<cols, available, floor, heading, words>>
=============================================================================

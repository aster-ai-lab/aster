------------------------- MODULE MessageClock -------------------------
EXTENDS Integers
VARIABLES available, kind, enabled
Init == /\ available \in 0..200
        /\ kind \in {"prompt", "single", "multi", "btw", "other"}
        /\ enabled \in BOOLEAN
Next == UNCHANGED <<available, kind, enabled>>
Gutter == IF enabled /\ kind # "other" /\ available >= 20
             /\ (kind # "multi" \/ available >= 30)
          THEN 10 ELSE 0
Body == available - Gutter
Fits == /\ Body >= 0
        /\ (kind = "multi" => Body >= (IF available < 20 THEN available ELSE 20))
        /\ (available < 20 \/ ~enabled \/ kind = "other" => Body = available)
        /\ (enabled /\ available >= 30 /\ kind # "other" => Gutter = 10)
        /\ (enabled /\ available >= 20 /\ kind \in {"prompt","single","btw"} => Gutter = 10)
=======================================================================

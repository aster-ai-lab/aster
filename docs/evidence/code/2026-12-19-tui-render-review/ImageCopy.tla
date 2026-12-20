---- MODULE ImageCopy ----
EXTENDS Integers
VARIABLES awaiting, backend, toast, age, receipt, child
vars == <<awaiting,backend,toast,age,receipt,child>>
Outcomes == {"ok","failed","disconnected"}
Init == /\ awaiting = FALSE /\ backend = "empty" /\ toast = "idle"
        /\ age = 0 /\ receipt = "none" /\ child \in BOOLEAN
Click == /\ awaiting' = TRUE /\ age' = 90
         /\ toast' = IF awaiting THEN "busy" ELSE "copying"
         /\ receipt' = "none"
         /\ UNCHANGED <<backend,child>>
Finish == /\ awaiting /\ backend = "empty" /\ backend' \in Outcomes
          /\ UNCHANGED <<awaiting,toast,age,receipt,child>>
ParentTick == ~child /\ (awaiting \/ toast # "idle")
ChildTick == child /\ (awaiting \/ toast # "idle")
Deliver == /\ ParentTick \/ ChildTick
           /\ awaiting /\ backend \in Outcomes
           /\ receipt' = backend
           /\ toast' = IF backend = "ok" THEN "copied" ELSE "error"
           /\ age' = 90 /\ backend' = "empty"
           /\ awaiting' = FALSE /\ UNCHANGED child
Age == /\ backend = "empty" /\ toast # "idle"
       /\ toast' = IF age = 0 THEN "idle" ELSE toast
       /\ age' = IF age = 0 THEN 0 ELSE age-1
       /\ UNCHANGED <<backend,awaiting,receipt,child>>
Next == Click \/ Finish \/ Deliver \/ Age
Spec == Init /\ [][Next]_vars /\ WF_vars(Deliver)
Accurate == /\ toast = "copied" => receipt = "ok"
            /\ toast = "error" => receipt \in {"failed","disconnected"}
            /\ awaiting => (ParentTick \/ ChildTick)
Handled == (backend \in Outcomes) ~> ~awaiting
====

--------------------------- MODULE TurnQueue ---------------------------
EXTENDS Naturals, Sequences, FiniteSets, TLC

\* One session. Ids are issued sequentially so acceptance order is explicit.
\* A token is unique to its running turn. Delayed answers from retired turns
\* can arrive while a new permission dialog is open.
CONSTANTS Last, Capacity, Retries
VARIABLES next, pending, active, phase, retired, cancelled, granted, applied, retry
vars == <<next, pending, active, phase, retired, cancelled, granted, applied, retry>>

Init ==
    /\ next = 1 /\ pending = <<>> /\ active = 0 /\ phase = "idle"
    /\ retired = <<>> /\ cancelled = {} /\ granted = {} /\ applied = {}
    /\ retry = 0

Accept ==
    /\ next <= Last /\ Len(pending) < Capacity
    /\ pending' = Append(pending, next) /\ next' = next + 1
    /\ UNCHANGED <<active, phase, retired, cancelled, granted, applied, retry>>

Start ==
    /\ active = 0 /\ Len(pending) > 0
    /\ active' = Head(pending) /\ pending' = Tail(pending)
    /\ phase' = "inference" /\ retry' = 0
    /\ UNCHANGED <<next, retired, cancelled, granted, applied>>

Retry ==
    /\ phase = "inference" /\ retry < Retries /\ retry' = retry + 1
    /\ UNCHANGED <<next, pending, active, phase, retired, cancelled, granted, applied>>

Ask ==
    /\ phase = "inference" /\ phase' = "waiting"
    /\ UNCHANGED <<next, pending, active, retired, cancelled, granted, applied, retry>>

Reply(token, yes) ==
    /\ phase = "waiting" /\ token \in 1..Last
    /\ IF token = active
          THEN /\ phase' = IF yes THEN "authorized" ELSE "settling"
               /\ granted' = IF yes THEN granted \cup {token} ELSE granted
          ELSE UNCHANGED <<phase, granted>>
    /\ UNCHANGED <<next, pending, active, retired, cancelled, applied, retry>>

Apply ==
    /\ phase = "authorized" /\ applied' = applied \cup {active}
    /\ phase' = "settling"
    /\ UNCHANGED <<next, pending, active, retired, cancelled, granted, retry>>

Cancel(pin) ==
    /\ active # 0 /\ phase # "settling" /\ pin \in 0..Last
    /\ IF pin = 0 \/ pin = active
          THEN /\ cancelled' = cancelled \cup {active} /\ phase' = "settling"
          ELSE UNCHANGED <<cancelled, phase>>
    /\ UNCHANGED <<next, pending, active, retired, granted, applied, retry>>

Settle ==
    /\ active # 0
    /\ retired' = Append(retired, active) /\ active' = 0 /\ phase' = "idle" /\ retry' = 0
    /\ UNCHANGED <<next, pending, cancelled, granted, applied>>

Next == Accept \/ Start \/ Retry \/ Ask \/ Apply \/ Settle
        \/ (\E pin \in 0..Last : Cancel(pin))
        \/ (\E token \in 1..Last, yes \in BOOLEAN : Reply(token, yes))
        \/ (Len(retired) = Last /\ UNCHANGED vars)

Spec == Init /\ [][Next]_vars /\ WF_vars(Start) /\ WF_vars(Settle)

AllAccepted == retired \o (IF active = 0 THEN <<>> ELSE <<active>>) \o pending
FIFO == AllAccepted = [i \in 1..(next-1) |-> i]
SingleOwner == (active = 0) <=> (phase = "idle")
Bounded == Len(pending) <= Capacity /\ retry \in 0..Retries /\ next \in 1..(Last + 1)
NoLateEffect == applied \subseteq granted /\ applied \cap cancelled = {}
NoForeignGrant == phase = "authorized" => active \in granted
CancelOnlyActive == cancelled \subseteq (1..(Len(retired) + (IF active = 0 THEN 0 ELSE 1)))
Progress == \A i \in 1..Last : (next > i) ~> (Len(retired) >= i)
=============================================================================

-------------------------- MODULE DesktopSchedule --------------------------
EXTENDS Naturals, Sequences, FiniteSets

CONSTANTS Horizon, Periods, HistoryLimit
VARIABLES clock, period, due, paused, inFlight, seen, history, stopped, replayed

vars == <<clock,period,due,paused,inFlight,seen,history,stopped,replayed>>
Init == /\ clock = 0
        /\ period \in Periods
        /\ due = 1
        /\ paused = FALSE
        /\ inFlight = 0
        /\ seen = {}
        /\ history = <<>>
        /\ stopped = FALSE
        /\ replayed = FALSE

Record(kind) == IF Len(history) >= HistoryLimit THEN Append(Tail(history),kind)
                ELSE Append(history,kind)
Tick == /\ clock < Horizon
        /\ clock' = clock + 1
        /\ UNCHANGED <<period,due,paused,inFlight,seen,history,stopped,replayed>>
Toggle == /\ ~stopped
          /\ paused' = ~paused
          /\ UNCHANGED <<clock,period,due,inFlight,seen,history,stopped,replayed>>
Reserve == /\ ~stopped /\ ~paused /\ inFlight = 0
           /\ due > 0 /\ due <= clock
           /\ inFlight' = due
           /\ due' = IF period = 0 THEN 0
                     ELSE due + (((clock - due) \div period) + 1) * period
           /\ UNCHANGED <<clock,period,paused,seen,history,stopped,replayed>>
Launch == /\ ~stopped /\ inFlight # 0
          /\ seen' = seen \cup {inFlight}
          /\ replayed' = replayed \/ inFlight \in seen
          /\ inFlight' = 0
          /\ history' = Record("automatic")
          /\ UNCHANGED <<clock,period,due,paused,stopped>>
Manual == /\ ~stopped
          /\ history' = Record("manual")
          /\ UNCHANGED <<clock,period,due,paused,inFlight,seen,stopped,replayed>>
Restart == /\ stopped' = ~stopped
           /\ inFlight' = 0
           /\ UNCHANGED <<clock,period,due,paused,seen,history,replayed>>
Next == Tick \/ Toggle \/ Reserve \/ Launch \/ Manual \/ Restart

AtMostOnce == ~replayed
BoundedHistory == Len(history) <= HistoryLimit
ReservedNotDue == inFlight = 0 \/ due = 0 \/ due > inFlight
OneShot == period = 0 => Cardinality(seen) <= 1
Phase == period = 0 \/ (due > 0 /\ (due - 1) % period = 0)
OldLaunches == \A n \in seen : n <= clock /\ (due = 0 \/ n < due)
=============================================================================

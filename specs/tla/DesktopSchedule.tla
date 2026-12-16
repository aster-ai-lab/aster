-------------------------- MODULE DesktopSchedule --------------------------
EXTENDS Naturals, Sequences, FiniteSets

CONSTANTS Horizon, Periods, HistoryLimit
VARIABLES enabled, clock, period, due, paused, inFlight, seen, history, stopped, replayed

vars == <<enabled,clock,period,due,paused,inFlight,seen,history,stopped,replayed>>
Init == /\ enabled = TRUE
        /\ clock = 0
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
        /\ UNCHANGED <<enabled,period,due,paused,inFlight,seen,history,stopped,replayed>>
Toggle == /\ enabled /\ ~stopped
          /\ paused' = ~paused
          /\ UNCHANGED <<enabled,clock,period,due,inFlight,seen,history,stopped,replayed>>
Reserve == /\ ~stopped /\ ~paused /\ inFlight = 0
           /\ due > 0 /\ due <= clock
           /\ inFlight' = due
           /\ due' = IF period = 0 THEN 0
                     ELSE due + (((clock - due) \div period) + 1) * period
           /\ UNCHANGED <<enabled,clock,period,paused,seen,history,stopped,replayed>>
Launch == /\ enabled /\ ~stopped /\ inFlight # 0
          /\ seen' = seen \cup {inFlight}
          /\ replayed' = replayed \/ inFlight \in seen
          /\ inFlight' = 0
          /\ history' = Record("automatic")
          /\ UNCHANGED <<enabled,clock,period,due,paused,stopped>>
Manual == /\ enabled /\ ~stopped
          /\ history' = Record("manual")
          /\ UNCHANGED <<enabled,clock,period,due,paused,inFlight,seen,stopped,replayed>>
Restart == /\ stopped' = ~stopped
           /\ inFlight' = 0
           /\ UNCHANGED <<enabled,clock,period,due,paused,seen,history,replayed>>
SpiritToggle ==
  /\ ~stopped
  /\ enabled' = ~enabled
  /\ paused' = TRUE
  /\ UNCHANGED <<clock,period,due,inFlight,seen,history,stopped,replayed>>
DropDisabled ==
  /\ ~enabled /\ inFlight # 0
  /\ inFlight' = 0
  /\ UNCHANGED <<enabled,clock,period,due,paused,seen,history,stopped,replayed>>
DisabledPaused == ~enabled => paused /\ ~ENABLED Manual /\ ~ENABLED Launch /\ ~ENABLED Reserve
Next == SpiritToggle \/ DropDisabled \/ Tick \/ Toggle \/ Reserve \/ Launch \/ Manual \/ Restart

AtMostOnce == ~replayed
BoundedHistory == Len(history) <= HistoryLimit
ReservedNotDue == inFlight = 0 \/ due = 0 \/ due > inFlight
OneShot == period = 0 => Cardinality(seen) <= 1
Phase == period = 0 \/ (due > 0 /\ (due - 1) % period = 0)
OldLaunches == \A n \in seen : n <= clock /\ (due = 0 \/ n < due)
=============================================================================

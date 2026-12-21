---- MODULE DesktopBackgroundQuit ----
EXTENDS Naturals

(*
 * Models Issue #401: macOS default close-to-tray, live tray task counters,
 * and 3-way quit confirmation guard when running or awaiting tasks exist.
 *)

VARIABLES
    closeToTray,      \* BOOLEAN (TRUE by default on macOS)
    windowVisible,    \* BOOLEAN
    runningTasks,     \* 0..2
    awaitingTasks,    \* 0..2
    quitState,        \* "Running" | "Prompting" | "Exiting" | "Exited"
    quitConfirmed,    \* BOOLEAN
    trayRunning,      \* 0..2
    trayAwaiting      \* 0..2

vars == <<
    closeToTray, windowVisible, runningTasks, awaitingTasks,
    quitState, quitConfirmed, trayRunning, trayAwaiting
>>

ActiveTotal == runningTasks + awaitingTasks

TypeOK ==
    /\ closeToTray \in BOOLEAN
    /\ windowVisible \in BOOLEAN
    /\ runningTasks \in 0..2
    /\ awaitingTasks \in 0..2
    /\ quitState \in {"Running", "Prompting", "Exiting", "Exited"}
    /\ quitConfirmed \in BOOLEAN
    /\ trayRunning \in 0..2
    /\ trayAwaiting \in 0..2

Init ==
    /\ closeToTray = TRUE
    /\ windowVisible = TRUE
    /\ runningTasks = 0
    /\ awaitingTasks = 0
    /\ quitState = "Running"
    /\ quitConfirmed = FALSE
    /\ trayRunning = 0
    /\ trayAwaiting = 0

ToggleCloseToTray ==
    /\ quitState = "Running"
    /\ closeToTray' = ~closeToTray
    /\ UNCHANGED <<windowVisible, runningTasks, awaitingTasks, quitState, quitConfirmed, trayRunning, trayAwaiting>>

StartTask ==
    /\ quitState \in {"Running", "Prompting"}
    /\ runningTasks < 2
    /\ runningTasks' = runningTasks + 1
    /\ trayRunning' = runningTasks + 1
    /\ UNCHANGED <<closeToTray, windowVisible, awaitingTasks, quitState, quitConfirmed, trayAwaiting>>

TaskNeedsInput ==
    /\ quitState \in {"Running", "Prompting"}
    /\ runningTasks > 0
    /\ awaitingTasks < 2
    /\ runningTasks' = runningTasks - 1
    /\ awaitingTasks' = awaitingTasks + 1
    /\ trayRunning' = runningTasks - 1
    /\ trayAwaiting' = awaitingTasks + 1
    /\ UNCHANGED <<closeToTray, windowVisible, quitState, quitConfirmed>>

CompleteTask ==
    /\ quitState \in {"Running", "Prompting"}
    /\ \/ /\ runningTasks > 0
          /\ runningTasks' = runningTasks - 1
          /\ trayRunning' = runningTasks - 1
          /\ UNCHANGED <<awaitingTasks, trayAwaiting>>
       \/ /\ awaitingTasks > 0
          /\ awaitingTasks' = awaitingTasks - 1
          /\ trayAwaiting' = awaitingTasks - 1
          /\ UNCHANGED <<runningTasks, trayRunning>>
    /\ UNCHANGED <<closeToTray, windowVisible, quitState, quitConfirmed>>

ClickCloseButton ==
    /\ quitState = "Running"
    /\ windowVisible = TRUE
    /\ IF closeToTray
       THEN /\ windowVisible' = FALSE
            /\ UNCHANGED <<closeToTray, runningTasks, awaitingTasks, quitState, quitConfirmed, trayRunning, trayAwaiting>>
       ELSE IF ActiveTotal > 0
            THEN /\ quitState' = "Prompting"
                 /\ UNCHANGED <<closeToTray, windowVisible, runningTasks, awaitingTasks, quitConfirmed, trayRunning, trayAwaiting>>
            ELSE /\ quitState' = "Exiting"
                 /\ UNCHANGED <<closeToTray, windowVisible, runningTasks, awaitingTasks, quitConfirmed, trayRunning, trayAwaiting>>

ReopenFromDockOrTray ==
    /\ quitState = "Running"
    /\ windowVisible = FALSE
    /\ windowVisible' = TRUE
    /\ UNCHANGED <<closeToTray, runningTasks, awaitingTasks, quitState, quitConfirmed, trayRunning, trayAwaiting>>

RequestQuit ==
    /\ quitState = "Running"
    /\ IF ActiveTotal > 0 /\ ~quitConfirmed
       THEN /\ quitState' = "Prompting"
            /\ UNCHANGED <<closeToTray, windowVisible, runningTasks, awaitingTasks, quitConfirmed, trayRunning, trayAwaiting>>
       ELSE /\ quitState' = "Exiting"
            /\ UNCHANGED <<closeToTray, windowVisible, runningTasks, awaitingTasks, quitConfirmed, trayRunning, trayAwaiting>>

ChooseContinueInBackground ==
    /\ quitState = "Prompting"
    /\ quitState' = "Running"
    /\ windowVisible' = FALSE
    /\ UNCHANGED <<closeToTray, runningTasks, awaitingTasks, quitConfirmed, trayRunning, trayAwaiting>>

ChooseQuitAndStop ==
    /\ quitState = "Prompting"
    /\ quitConfirmed' = TRUE
    /\ quitState' = "Exiting"
    /\ UNCHANGED <<closeToTray, windowVisible, runningTasks, awaitingTasks, trayRunning, trayAwaiting>>

ChooseCancelQuit ==
    /\ quitState = "Prompting"
    /\ quitState' = "Running"
    /\ UNCHANGED <<closeToTray, windowVisible, runningTasks, awaitingTasks, quitConfirmed, trayRunning, trayAwaiting>>

FinishShutdown ==
    /\ quitState = "Exiting"
    /\ quitState' = "Exited"
    /\ runningTasks' = 0
    /\ awaitingTasks' = 0
    /\ trayRunning' = 0
    /\ trayAwaiting' = 0
    /\ UNCHANGED <<closeToTray, windowVisible, quitConfirmed>>

StutterWhenExited ==
    /\ quitState = "Exited"
    /\ UNCHANGED vars

Next ==
    \/ ToggleCloseToTray
    \/ StartTask
    \/ TaskNeedsInput
    \/ CompleteTask
    \/ ClickCloseButton
    \/ ReopenFromDockOrTray
    \/ RequestQuit
    \/ ChooseContinueInBackground
    \/ ChooseQuitAndStop
    \/ ChooseCancelQuit
    \/ FinishShutdown
    \/ StutterWhenExited

Spec == Init /\ [][Next]_vars

\* Safety invariants
NoUnpromptedQuitWithActiveTasks ==
    (quitState = "Exiting" /\ ActiveTotal > 0) => quitConfirmed

TrayMatchesLiveCounts ==
    (trayRunning = runningTasks) /\ (trayAwaiting = awaitingTasks)

PromptNeverDropsTasks ==
    (quitState = "Prompting") => (quitConfirmed = FALSE)

====

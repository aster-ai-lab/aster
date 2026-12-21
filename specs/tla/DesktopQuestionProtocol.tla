---- MODULE DesktopQuestionProtocol ----
EXTENDS Naturals

(*
 * Models Issue #399: ACP _meta.question handling in Desktop across default,
 * auto, and yolo postures, ensuring pure free-text questions never show a
 * placeholder button, never auto-approve, and always answer via
 * _meta.followup_message without cancelling the turn.
 *)

VARIABLES
    posture,          \* "default" | "auto" | "yolo"
    hasChoices,       \* BOOLEAN
    allowFreeText,    \* BOOLEAN
    bodyKind,         \* "None" | "Questions"
    renderedChoices,  \* 0 | 2
    freeTextVisible,  \* BOOLEAN
    turnState,        \* "Idle" | "AwaitingInput" | "Answered" | "Cancelled"
    replyWire         \* "None" | "SelectedChoice" | "FollowupMeta" | "Cancelled"

vars == <<
    posture, hasChoices, allowFreeText, bodyKind,
    renderedChoices, freeTextVisible, turnState, replyWire
>>

TypeOK ==
    /\ posture \in {"default", "auto", "yolo"}
    /\ hasChoices \in BOOLEAN
    /\ allowFreeText \in BOOLEAN
    /\ bodyKind \in {"None", "Questions"}
    /\ renderedChoices \in {0, 2}
    /\ freeTextVisible \in BOOLEAN
    /\ turnState \in {"Idle", "AwaitingInput", "Answered", "Cancelled"}
    /\ replyWire \in {"None", "SelectedChoice", "FollowupMeta", "Cancelled"}

Init ==
    /\ posture \in {"default", "auto", "yolo"}
    /\ hasChoices = FALSE
    /\ allowFreeText = FALSE
    /\ bodyKind = "None"
    /\ renderedChoices = 0
    /\ freeTextVisible = FALSE
    /\ turnState = "Idle"
    /\ replyWire = "None"

SwitchPosture(p) ==
    /\ p \in {"default", "auto", "yolo"}
    /\ p # posture
    /\ posture' = p
    /\ UNCHANGED <<hasChoices, allowFreeText, bodyKind, renderedChoices, freeTextVisible, turnState, replyWire>>

ReceiveQuestion(hc, ft) ==
    /\ turnState = "Idle"
    /\ hc \in BOOLEAN
    /\ ft \in BOOLEAN
    /\ (hc \/ ft) \* fail-closed rejects empty questions without choices or free text
    /\ hasChoices' = hc
    /\ allowFreeText' = ft
    /\ bodyKind' = "Questions"
    /\ renderedChoices' = IF hc THEN 2 ELSE 0
    /\ freeTextVisible' = ft
    /\ turnState' = "AwaitingInput"
    /\ replyWire' = "None"
    /\ UNCHANGED posture

SubmitFreeText ==
    /\ turnState = "AwaitingInput"
    /\ allowFreeText = TRUE
    /\ freeTextVisible = TRUE
    /\ replyWire' = "FollowupMeta"
    /\ turnState' = "Answered"
    /\ UNCHANGED <<posture, hasChoices, allowFreeText, bodyKind, renderedChoices, freeTextVisible>>

SubmitRealChoice ==
    /\ turnState = "AwaitingInput"
    /\ hasChoices = TRUE
    /\ renderedChoices > 0
    /\ replyWire' = "SelectedChoice"
    /\ turnState' = "Answered"
    /\ UNCHANGED <<posture, hasChoices, allowFreeText, bodyKind, renderedChoices, freeTextVisible>>

DismissQuestion ==
    /\ turnState = "AwaitingInput"
    /\ replyWire' = "Cancelled"
    /\ turnState' = "Cancelled"
    /\ UNCHANGED <<posture, hasChoices, allowFreeText, bodyKind, renderedChoices, freeTextVisible>>

FinishTurn ==
    /\ turnState \in {"Answered", "Cancelled"}
    /\ turnState' = "Idle"
    /\ bodyKind' = "None"
    /\ renderedChoices' = 0
    /\ freeTextVisible' = FALSE
    /\ replyWire' = "None"
    /\ hasChoices' = FALSE
    /\ allowFreeText' = FALSE
    /\ UNCHANGED posture

Next ==
    \/ \E p \in {"default", "auto", "yolo"}: SwitchPosture(p)
    \/ \E hc \in BOOLEAN, ft \in BOOLEAN: ReceiveQuestion(hc, ft)
    \/ SubmitFreeText
    \/ SubmitRealChoice
    \/ DismissQuestion
    \/ FinishTurn

Spec == Init /\ [][Next]_vars

\* Safety invariants
FreeTextOnlyNeverShowsPlaceholderChoice ==
    (turnState = "AwaitingInput" /\ ~hasChoices /\ allowFreeText)
        => (renderedChoices = 0 /\ freeTextVisible = TRUE)

FreeTextAnswerUsesFollowupAndKeepsTurnAlive ==
    (replyWire = "FollowupMeta") => (turnState = "Answered" /\ allowFreeText = TRUE)

NoPlaceholderSelectedWhenNoChoices ==
    (~hasChoices) => (replyWire # "SelectedChoice")

QuestionNeverAutoApprovedByPosture ==
    (bodyKind = "Questions" /\ replyWire = "None") => (turnState = "AwaitingInput")

====

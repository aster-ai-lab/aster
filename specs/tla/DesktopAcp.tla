---------------------------- MODULE DesktopAcp ----------------------------
EXTENDS TLC

\* One immutable installation and settings snapshot. Requests may arrive
\* in any order, including a catalog lookup before the first conversation.
VARIABLES packaged, executable, installed, custom, override, choices
Inputs == <<packaged, executable, installed, custom, override>>
vars == <<Inputs, choices>>
Clients == {"catalog", "chat", "connectors"}
Init == /\ packaged \in BOOLEAN
        /\ executable \in BOOLEAN
        /\ installed \in BOOLEAN
        /\ custom \in BOOLEAN
        /\ override \in BOOLEAN
        /\ choices = [c \in Clients |-> "pending"]

Preset == IF packaged /\ executable THEN "bundle"
          ELSE IF installed THEN "system" ELSE "unavailable"
Resolve(c) ==
    /\ choices[c] = "pending"
    /\ choices' = [choices EXCEPT ![c] =
        IF override THEN "explicit"
        ELSE IF custom THEN (IF c = "chat" THEN "custom" ELSE "unavailable")
        ELSE Preset]
    /\ UNCHANGED Inputs

Complete == \A c \in Clients : choices[c] # "pending"
Next == (\E c \in Clients : Resolve(c)) \/ (Complete /\ UNCHANGED vars)
Spec == Init /\ [][Next]_vars /\ WF_vars(Next)
EventuallyResolved == <>Complete

BundleFirst == (packaged /\ executable /\ ~override /\ ~custom)
               => \A c \in Clients : choices[c] \in {"pending", "bundle"}
ValidSource == \A c \in Clients :
    /\ choices[c] = "bundle" => (packaged /\ executable)
    /\ choices[c] = "system" => installed
UserSelection == \A c \in Clients :
    /\ override => choices[c] \in {"pending", "explicit"}
    /\ custom /\ ~override => choices[c] \in
        {"pending", IF c = "chat" THEN "custom" ELSE "unavailable"}
Agreement == Complete /\ ~custom => (\A c \in Clients : choices[c] = choices["chat"])
=============================================================================

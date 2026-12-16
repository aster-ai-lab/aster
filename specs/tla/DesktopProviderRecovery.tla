-------------------- MODULE DesktopProviderRecovery --------------------
EXTENDS TLC
VARIABLES acl, file, arg, previous, saved, credential, resumable, reason, effort, priorEffort
storage == <<acl, file, arg, previous, saved, credential>>
chat == <<resumable, reason, effort, priorEffort>>
vars == <<storage, chat>>
Init ==
  /\ acl = "user"
  /\ file \in {"legacy", "none"}
  /\ arg = file /\ previous = file /\ saved = "idle" /\ credential = "none"
  /\ resumable \in BOOLEAN /\ reason = "initial"
  /\ effort = "low" /\ priorEffort = effort

Save(key, writeOK, registerOK) ==
  LET valid == key # "missing" /\ writeOK /\ registerOK
      next == IF file = "a" THEN "b" ELSE "a"
  IN /\ previous' = file
     /\ saved' = IF valid THEN "committed" ELSE "failed"
     /\ file' = IF valid THEN next ELSE file
     /\ arg' = IF valid THEN next ELSE arg
     /\ credential' = IF valid THEN key ELSE credential
     /\ UNCHANGED <<acl, chat>>

Attempt(reply) ==
  /\ priorEffort' = effort
  /\ reason' = reply
  /\ resumable' = CASE reply = "missing" -> FALSE
                     [] reply = "persistentMetadata" -> TRUE
                     [] OTHER -> resumable
  /\ effort' = IF reply = "applied" /\ resumable
                THEN (IF effort = "low" THEN "high" ELSE "low") ELSE effort
  /\ UNCHANGED storage

Next ==
  \/ \E key \in {"none","named","vault","missing"}, w,r \in BOOLEAN : Save(key,w,r)
  \/ \E response \in {"unsupported","persistentMetadata","ephemeral","missing","applied"} : Attempt(response)
Spec == Init /\ [][Next]_vars
Consistent == /\ acl = "user" /\ file = arg /\ credential \in {"none","named","vault"}
              /\ (saved = "failed" => file = previous)
              /\ (saved = "committed" => file # previous)
              /\ (reason # "applied" => effort = priorEffort)
NoFalseLock == [][(resumable /\ ~resumable') => reason' = "missing"]_vars
NoFalseRecovery == [][(~resumable /\ resumable') => reason' = "persistentMetadata"]_vars
RetryPossible == [](resumable => ENABLED Attempt("applied"))
=============================================================================

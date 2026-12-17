------------------------ MODULE DesktopSpiritWork ------------------------
EXTENDS Naturals
VARIABLES phase, enabled, sent, revision, snapshot, approved, writes
vars == <<phase, enabled, sent, revision, snapshot, approved, writes>>
Init ==
  /\ phase = "planned" /\ enabled = TRUE /\ sent = FALSE
  /\ revision = 0 /\ snapshot = 0 /\ approved = FALSE /\ writes = 0
Toggle ==
  /\ enabled' = ~enabled
  /\ UNCHANGED <<phase, sent, revision, snapshot, approved, writes>>
Preview ==
  /\ enabled /\ phase = "planned" /\ phase' = "draft"
  /\ UNCHANGED <<enabled, sent, revision, snapshot, approved, writes>>
Send ==
  /\ enabled /\ phase = "draft" /\ phase' = "working" /\ sent' = TRUE
  /\ UNCHANGED <<enabled, revision, snapshot, approved, writes>>
Finish ==
  /\ phase = "working" /\ phase' = "needsYou"
  /\ UNCHANGED <<enabled, sent, revision, snapshot, approved, writes>>
Review ==
  /\ enabled /\ phase = "needsYou" /\ phase' = "review"
  /\ snapshot' = revision
  /\ UNCHANGED <<enabled, sent, revision, approved, writes>>
ExternalEdit ==
  /\ revision < 2 /\ revision' = revision + 1
  /\ UNCHANGED <<enabled, phase, sent, snapshot, approved, writes>>
Accept ==
  /\ enabled /\ phase = "review" /\ snapshot = revision
  /\ phase' = "accepted" /\ approved' = TRUE /\ writes' = writes + 1
  /\ revision' = revision + 1
  /\ UNCHANGED <<enabled, sent, snapshot>>
Cancel ==
  /\ phase \in {"draft", "review"}
  /\ phase' = IF phase = "draft" THEN "planned" ELSE "needsYou"
  /\ UNCHANGED <<enabled, sent, revision, snapshot, approved, writes>>
\* Opening Restore only stages the old text. The user reviews and confirms
\* again. A new revision between opening and saving invalidates the write.
RestorePreview ==
  /\ phase = "accepted" /\ revision = snapshot + 1
  /\ phase' = "restore"
  /\ UNCHANGED <<enabled,sent,revision,snapshot,approved,writes>>
RestoreCancel ==
  /\ phase = "restore" /\ phase' = "accepted"
  /\ UNCHANGED <<enabled,sent,revision,snapshot,approved,writes>>
RestoreConfirm ==
  /\ phase = "restore" /\ revision = snapshot + 1
  /\ phase' = "restored" /\ revision' = revision + 1
  /\ UNCHANGED <<enabled,sent,snapshot,approved,writes>>
Next == RestorePreview \/ RestoreCancel \/ RestoreConfirm \/ Toggle \/ Preview \/ Send \/ Finish \/ Review \/ ExternalEdit \/ Accept \/ Cancel
Spec == Init /\ [][Next]_vars
Safe ==
  /\ (sent <=> phase \notin {"planned", "draft"})
  /\ writes \in 0..1
  /\ (writes = 1 <=> approved)
  /\ (approved => phase \in {"accepted","restore","restored"} /\ sent /\ revision > snapshot)
NoStaleRestore == [][(phase' = "restored" /\ phase # "restored") =>
  (phase = "restore" /\ revision = snapshot + 1 /\ approved)]_vars
NoStaleWrite == [][writes' > writes => enabled /\ phase = "review" /\ snapshot = revision]_vars
=============================================================================

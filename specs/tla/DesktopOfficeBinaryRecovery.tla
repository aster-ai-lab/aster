--------------------- MODULE DesktopOfficeBinaryRecovery ----------------------
EXTENDS Naturals
\* Binary drafts can be restored for comparison even after an external edit.
\* Versions stand for distinct file contents. Zero denotes no draft.
Versions == 1..3
VARIABLES disk, expected, draft, base, content, phase
vars == <<disk, expected, draft, base, content, phase>>
durable == <<disk, draft, base>>
Init == /\ disk = 1 /\ expected = disk /\ content = disk
        /\ draft = 0 /\ base = 0 /\ phase = "editing"
Open == /\ phase' = IF draft = 0 THEN "editing" ELSE "review"
        /\ expected' = disk /\ content' = disk /\ UNCHANGED durable
Legacy == /\ phase' = "preview" /\ content' = disk /\ expected' = disk
          /\ UNCHANGED durable
Edit(v) == /\ phase = "editing" /\ content' = v
           /\ UNCHANGED <<disk, draft, base, expected, phase>>
External(v) == /\ disk' = v
               /\ UNCHANGED <<draft, base, content, expected, phase>>
Backup == /\ phase = "editing" /\ content # expected
          /\ draft' = content /\ base' = expected
          /\ UNCHANGED <<disk, content, expected, phase>>
Restore == /\ phase = "review" /\ phase' = "editing"
           /\ content' = draft /\ expected' = base /\ UNCHANGED durable
\* A successful replacement precedes cleanup. Restart may occur between them.
Commit == /\ phase = "editing" /\ expected = disk /\ content # disk
          /\ disk' = content /\ expected' = content
          /\ UNCHANGED <<draft, base, content, phase>>
Clear == /\ phase = "review" \/ (phase = "editing" /\ expected = content)
         /\ draft' = 0 /\ base' = 0 /\ phase' = "editing"
         /\ UNCHANGED <<disk, content, expected>>
Next == Open \/ Legacy \/ Backup \/ Restore \/ Commit \/ Clear
        \/ (\E v \in Versions: Edit(v) \/ External(v))
NoStaleWrite == expected # disk => ~ENABLED Commit
ReadOnly == phase # "editing" => ~(ENABLED Commit \/ ENABLED Backup)
CanRestore == phase = "review" => draft # 0 /\ ENABLED Restore
PreserveDraft == [][((Open \/ Legacy \/ Restore) => UNCHANGED durable)]_vars
KeepOriginalVersion == [][(Restore => expected' = base /\ content' = draft)]_vars
OfferDraft == [][((Open /\ draft # 0) => phase' = "review")]_vars
=============================================================================

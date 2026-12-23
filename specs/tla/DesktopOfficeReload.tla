-------------------------- MODULE DesktopOfficeReload --------------------------
EXTENDS Naturals
CONSTANT Bound
\* A conflict starts with an unsaved local draft and a different disk tag.
\* Generation numbers stand for distinct edits. Disk tags identify file bytes.
VARIABLES phase, generation, draft, disk, base, snapshot, readTag
vars == <<phase, generation, draft, disk, base, snapshot, readTag>>
Init == /\ phase = "notice" /\ generation = 1 /\ draft = 1
        /\ disk = 1 /\ base = 0 /\ snapshot = 0 /\ readTag = 0
Prompt == /\ phase = "notice" /\ phase' = "confirm"
          /\ UNCHANGED <<generation, draft, disk, base, snapshot, readTag>>
Accept == /\ phase = "confirm" /\ phase' = "loading" /\ snapshot' = generation
          /\ UNCHANGED <<generation, draft, disk, base, readTag>>
Read == /\ phase = "loading" /\ phase' = "parsed" /\ readTag' = disk
        /\ UNCHANGED <<generation, draft, disk, base, snapshot>>
\* Dismissal, read failure, or import failure leaves the draft intact.
Cancel == /\ phase \in {"confirm", "loading", "parsed"} /\ phase' = "notice"
          /\ UNCHANGED <<generation, draft, disk, base, snapshot, readTag>>
Edit == /\ phase # "installed" /\ generation < Bound
        /\ generation' = generation + 1 /\ draft' = generation'
        /\ UNCHANGED <<phase, disk, base, snapshot, readTag>>
External == /\ disk < Bound /\ disk' = disk + 1
            /\ UNCHANGED <<phase, generation, draft, base, snapshot, readTag>>
Finish == /\ phase = "parsed"
          /\ IF snapshot = generation
                THEN /\ phase' = "installed" /\ draft' = 0 /\ base' = readTag
                ELSE /\ phase' = "notice" /\ UNCHANGED <<draft, base>>
          /\ UNCHANGED <<generation, disk, snapshot, readTag>>
Next == Prompt \/ Accept \/ Read \/ Edit \/ External \/ Cancel \/ Finish
        \/ (phase = "installed" /\ UNCHANGED vars)
CurrentDraft == IF phase = "installed" THEN draft = 0 ELSE draft = generation
VersionBound == IF phase = "installed" THEN base = readTag /\ base <= disk ELSE base = 0
CanFinish == phase # "parsed" \/ ENABLED Finish
ConfirmedOnly == [][(draft' = 0 /\ draft # 0 =>
                    /\ phase = "parsed" /\ snapshot = generation
                    /\ phase' = "installed" /\ UNCHANGED disk)]_vars
PreserveNewEdits == [][(phase = "parsed" /\ generation # snapshot /\ phase' # phase =>
                       UNCHANGED <<draft, base, disk>>)]_vars
=============================================================================

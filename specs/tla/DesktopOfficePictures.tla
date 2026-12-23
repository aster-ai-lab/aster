----------------------- MODULE DesktopOfficePictures -----------------------
\* Each nonempty value represents a distinct ordered list of inline picture
\* extents in text-bearing paragraphs. Absence means there is no such picture.
Layouts == {"none", "small", "large"}
VARIABLES disk, baseline, draft, backup, candidate
vars == <<disk, baseline, draft, backup, candidate>>
Init == /\ disk \in Layouts /\ baseline = disk /\ draft = disk
        /\ backup = "empty" /\ candidate = "empty"
Edit == /\ draft' \in Layouts /\ UNCHANGED <<disk, baseline, backup, candidate>>
Backup == /\ backup' = draft /\ UNCHANGED <<disk, baseline, draft, candidate>>
Restore == /\ backup # "empty" /\ candidate = "empty"
           /\ draft' = backup /\ baseline' = disk
           /\ UNCHANGED <<disk, backup, candidate>>
Start == /\ candidate = "empty" /\ candidate' = draft
         /\ UNCHANGED <<disk, baseline, draft, backup>>
\* The host disk-version check is separate. A rejected export leaves the
\* editable document and backup available. Concurrent edits do not change
\* the already exported snapshot.
Finish == /\ candidate # "empty" /\ candidate' = "empty"
          /\ IF baseline = "none" \/ candidate = baseline
             THEN /\ disk' = candidate /\ baseline' = candidate
             ELSE UNCHANGED <<disk, baseline>>
          /\ UNCHANGED <<draft, backup>>
Next == Edit \/ Backup \/ Restore \/ Start \/ Finish
CanSave == candidate = "empty" \/ ENABLED Finish
KeepOriginal == [][(disk # "none" => disk' = disk)]_vars
PreserveRejected == [][((candidate # "empty" /\ candidate' = "empty" /\
                       disk # "none" /\ candidate # disk) =>
                       UNCHANGED <<disk, baseline, draft, backup>>)]_vars
WriteSnapshot == [][((candidate # "empty" /\ candidate' = "empty" /\
                   (disk = "none" \/ candidate = disk)) =>
                   disk' = candidate /\ baseline' = candidate /\ UNCHANGED draft)]_vars
=============================================================================

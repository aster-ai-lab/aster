----------------------------- MODULE DesktopOffice -----------------------------
EXTENDS Naturals
CONSTANT Bound
Files == {1,2}
Targets == {1,2}
VARIABLES dirty, persisted, file, canWrite, rev, disk, saved, request, committed, saving, seq
vars == <<dirty,persisted,file,canWrite,rev,disk,saved,request,committed,saving,seq>>
Init == /\ dirty={} /\ file=1 /\ canWrite=TRUE /\ seq=0
        /\ rev=[f \in Files |-> [t \in Targets |-> 0]]
        /\ persisted=rev
        /\ disk=[f \in Files |-> 0] /\ saved=disk
        /\ request=[empty |-> TRUE] /\ saving=[empty |-> TRUE] /\ committed={}
NextId == /\ seq<Bound /\ seq'=seq+1
Edit(t) == /\ dirty'=dirty \cup {file}
           /\ NextId /\ rev'=[rev EXCEPT ![file][t]=seq']
           /\ UNCHANGED <<persisted,file,canWrite,disk,saved,request,committed,saving>>
\* Batch is the nonempty set of reviewed edits, not every cell in the selection.
Ask(batch) == /\ request=[empty |-> TRUE] /\ canWrite /\ NextId
          /\ request'=[reply |-> 0, id |-> seq', f |-> file, batch |-> batch, before |-> rev[file]]
          /\ UNCHANGED <<dirty,persisted,file,canWrite,rev,disk,saved,committed,saving>>
\* A user explicitly sends the refreshed selection after reviewing a conflict.
Retry == /\ request # [empty |-> TRUE] /\ request.reply=request.id
         /\ request.f=file /\ canWrite /\ NextId
         /\ (\E t \in request.batch: request.before[t] # rev[file][t])
         /\ request'=[request EXCEPT !.id=seq', !.reply=0, !.before=rev[file]]
         /\ UNCHANGED <<dirty,persisted,file,canWrite,rev,disk,saved,committed,saving>>
\* Retrying after a timeout never rebases over an intervening manual edit.
Resend == /\ request # [empty |-> TRUE] /\ request.reply=0 /\ canWrite /\ NextId
          /\ request'=[request EXCEPT !.id=seq']
          /\ UNCHANGED <<dirty,persisted,file,canWrite,rev,disk,saved,committed,saving>>
\* A reply may arrive after cancellation, file switch or a subsequent request.
Reply(i) == /\ request # [empty |-> TRUE] /\ request.reply=0
            /\ request' = IF request.id=i THEN [request EXCEPT !.reply=i] ELSE request
            /\ UNCHANGED <<dirty,persisted,file,canWrite,rev,disk,saved,saving,committed,seq>>
Apply == /\ request # [empty |-> TRUE] /\ canWrite /\ NextId
         /\ request.reply=request.id /\ request.f=file /\ (\A t \in request.batch: request.before[t]=rev[file][t])
         /\ rev'=[rev EXCEPT ![file]=[t \in Targets |-> IF t \in request.batch THEN seq' ELSE rev[file][t]]]
         /\ dirty'=dirty \cup {file}
         /\ committed'=committed \cup {request.id} /\ request'=[empty |-> TRUE]
         /\ UNCHANGED <<persisted,file,canWrite,disk,saved,saving>>
Leave(f,w) == /\ file'=f /\ canWrite'=w /\ request'=[empty |-> TRUE]
              /\ UNCHANGED <<dirty,persisted,rev,disk,saved,saving,committed,seq>>
Save == /\ saving=[empty |-> TRUE] /\ canWrite
        /\ saving'=[f |-> file, expected |-> saved[file], snapshot |-> rev[file]]
        /\ UNCHANGED <<dirty,persisted,file,canWrite,rev,disk,saved,request,committed,seq>>
External == /\ NextId /\ disk'=[disk EXCEPT ![file]=seq']
            /\ UNCHANGED <<dirty,persisted,file,canWrite,rev,saved,request,committed,saving>>
Finish == /\ saving # [empty |-> TRUE] /\ saving'=[empty |-> TRUE]
          /\ IF disk[saving.f]=saving.expected /\ canWrite
                THEN /\ NextId /\ disk'=[disk EXCEPT ![saving.f]=seq']
                     /\ persisted'=[persisted EXCEPT ![saving.f]=saving.snapshot]
                     /\ saved'=[saved EXCEPT ![saving.f]=seq']
                     /\ dirty'=IF rev[saving.f]=saving.snapshot THEN dirty \ {saving.f} ELSE dirty
                ELSE UNCHANGED <<dirty,persisted,seq,disk,saved>>
          /\ UNCHANGED <<file,canWrite,rev,request,committed>>
Next == (\E t \in Targets: Edit(t))
        \/ (\E batch \in (SUBSET Targets) \ {{}}: Ask(batch)) \/ Retry \/ Resend \/ Apply \/ Save \/ Finish \/ External
        \/ (\E i \in 1..seq: Reply(i))
        \/ (\E f \in Files,w \in BOOLEAN:Leave(f,w))
OneShot == request=[empty |-> TRUE] \/ request.id \notin committed
Scope == request=[empty |-> TRUE] \/ (request.f=file /\ canWrite)
Conflict == request=[empty |-> TRUE] \/ ((\E t \in request.batch: request.before[t] # rev[file][t]) => ~ENABLED Apply)
Progress == request=[empty |-> TRUE] \/ (seq<Bound /\ (\A t \in request.batch: request.before[t]=rev[file][t]) =>
            IF request.reply=0 THEN ENABLED Reply(request.id) ELSE ENABLED Apply)
BoundReply == request=[empty |-> TRUE] \/ request.reply \in {0, request.id}
NoEarlyApply == request=[empty |-> TRUE] \/ (request.reply=0 => ~ENABLED Apply)
\* A new generation is assigned even if the user types the original text again.
DirtyTracksDraft == dirty = {f \in Files: rev[f] # persisted[f]}
SavedSnapshot == \A f \in Files,t \in Targets: persisted[f][t] <= rev[f][t]
NoOverwrite == [] [((saving # [empty |-> TRUE] /\ disk[saving.f] # saving.expected /\ saving' = [empty |-> TRUE]) => UNCHANGED <<disk,persisted,saved>>)]_vars
OnlyTarget == [] [(committed' # committed =>
    /\ canWrite /\ request # [empty |-> TRUE] /\ request.f = file
    /\ request.reply=request.id /\ request.id \notin committed
    /\ (\A f \in Files, t \in Targets:
          rev'[f][t] = IF f=file /\ t \in request.batch THEN seq' ELSE rev[f][t]))]_vars
FreshResend == [] [((request # [empty |-> TRUE] /\ request.reply=0 /\
                      request' # [empty |-> TRUE] /\ request'.reply=0 /\ request' # request) =>
    /\ request'.id > request.id /\ request'.before=request.before
    /\ request'.batch=request.batch /\ UNCHANGED <<rev,committed,persisted,disk,saved>>)]_vars
FreshRetry == [] [((request # [empty |-> TRUE] /\ request.reply # 0 /\
                     request' # [empty |-> TRUE] /\ request' # request) =>
    /\ request'.id > request.id /\ request'.reply=0
    /\ request'.before=rev[file] /\ request'.batch=request.batch
    /\ UNCHANGED <<rev,committed,persisted,disk,saved>>)]_vars
\* A completed write acknowledges exactly the file captured at Save.
SnapshotCommit == [] [((saved' # saved \/ persisted' # persisted) =>
    /\ canWrite /\ saving # [empty |-> TRUE]
    /\ saving'=[empty |-> TRUE] /\ disk[saving.f]=saving.expected
    /\ disk'=[disk EXCEPT ![saving.f]=seq']
    /\ saved'=[saved EXCEPT ![saving.f]=seq']
    /\ persisted' = [persisted EXCEPT ![saving.f] = saving.snapshot]
    /\ UNCHANGED rev)]_vars

=============================================================================

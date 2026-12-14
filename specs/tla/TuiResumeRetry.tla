---- MODULE TuiResumeRetry ----
\* sync: c678c052fd9ca13c8b00e5214a8fd3a7d951b541
\* Initial load of one local session through the history picker.
\* Failed models the local identity release in handle_session_load_failed.
EXTENDS Naturals
CONSTANT Picks

\* anchor binding: crates/terminal/crates/codegen/aster-pager/src/app/dispatch/session/load.rs:179-186@c678c052fd9ca13c8b00e5214a8fd3a7d951b541
\* anchor phase: crates/terminal/crates/codegen/aster-pager/src/app/dispatch/session/load.rs:1394-1423@c678c052fd9ca13c8b00e5214a8fd3a7d951b541
\* anchor remaining: model-only — finite input budget for picker selections
VARIABLES binding, phase, remaining
vars == <<binding, phase, remaining>>

Init == /\ binding = FALSE
        /\ phase = "idle"
        /\ remaining = Picks

\* anchor Begin: crates/terminal/crates/codegen/aster-pager/src/app/dispatch/session/load.rs:159-185@c678c052fd9ca13c8b00e5214a8fd3a7d951b541
Begin == /\ phase \in {"idle", "failed"} /\ ~binding /\ remaining > 0
         /\ binding' = TRUE
         /\ phase' = "loading"
         /\ remaining' = remaining - 1

\* anchor Focus: crates/terminal/crates/codegen/aster-pager/src/app/dispatch/session/load.rs:82-103@c678c052fd9ca13c8b00e5214a8fd3a7d951b541
Focus == /\ binding /\ remaining > 0
         /\ remaining' = remaining - 1
         /\ UNCHANGED <<phase, binding>>

\* anchor Failed: crates/terminal/crates/codegen/aster-pager/src/app/dispatch/session/load.rs:1394-1424@c678c052fd9ca13c8b00e5214a8fd3a7d951b541
Failed == /\ phase = "loading"
          /\ phase' = "failed"
          /\ binding' = FALSE
          /\ UNCHANGED remaining

\* anchor Loaded: crates/terminal/crates/codegen/aster-pager/src/app/dispatch/session/load.rs:1220-1248@c678c052fd9ca13c8b00e5214a8fd3a7d951b541
Loaded == /\ phase = "loading"
          /\ phase' = "loaded"
          /\ UNCHANGED <<binding, remaining>>

\* anchor Done: model-only — all picker selections have been handled
Done == /\ remaining = 0 /\ phase # "loading"
        /\ UNCHANGED vars

Next == Begin \/ Focus \/ Failed \/ Loaded \/ Done

FailedSessionIsRetryable == phase = "failed" => ~binding
====

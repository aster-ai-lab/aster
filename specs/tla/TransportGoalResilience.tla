----------------------- MODULE TransportGoalResilience -----------------------
EXTENDS Naturals

CONSTANTS
    MaxHttpRetries,
    MaxResetRetries,
    MaxOuterAttempts,
    MaxGoalRecoveries

VARIABLES
    phase,
    httpAttempt,
    resetUsed,
    authReloaded,
    outerAttempt,
    providerFailureRecorded,
    reconcileClean,
    goalCanAdvance,
    goalRecoveries,
    lastFailure,
    transportGeneration,
    retryNoticeEmitted,
    hasDistinctFallback,
    leg2Used

vars == <<phase, httpAttempt, resetUsed, authReloaded, outerAttempt,
          providerFailureRecorded, reconcileClean, goalCanAdvance,
          goalRecoveries, lastFailure, transportGeneration,
          retryNoticeEmitted, hasDistinctFallback, leg2Used>>

Phases == {
    "HttpAttempt", "SseStreaming", "OuterRetryWait",
    "GoalSliceSettling", "GoalRecoveryWait",
    "Completed", "FailedTerminal", "Cancelled"
}

FailureKinds == {
    "None", "Transient5xx", "TransientReset", "StreamDrop", "IdleTimeout",
    "Permanent401", "ContextOverflow", "PermanentRefused", "UnsettledTool"
}

Init ==
    /\ phase = "HttpAttempt"
    /\ httpAttempt = 0
    /\ resetUsed = 0
    /\ authReloaded = FALSE
    /\ outerAttempt = 1
    /\ providerFailureRecorded = FALSE
    /\ reconcileClean = TRUE
    /\ goalCanAdvance = TRUE
    /\ goalRecoveries = 0
    /\ lastFailure = "None"
    /\ transportGeneration = 0
    /\ retryNoticeEmitted = FALSE
    /\ hasDistinctFallback \in BOOLEAN
    /\ leg2Used = FALSE

HttpHeadersOk ==
    /\ phase = "HttpAttempt"
    /\ phase' = "SseStreaming"
    /\ UNCHANGED <<httpAttempt, resetUsed, authReloaded, outerAttempt,
                   providerFailureRecorded, reconcileClean, goalCanAdvance,
                   goalRecoveries, lastFailure, transportGeneration,
                   retryNoticeEmitted, hasDistinctFallback, leg2Used>>

HttpTransient5xxRetry ==
    /\ phase = "HttpAttempt"
    /\ httpAttempt < MaxHttpRetries
    /\ httpAttempt' = httpAttempt + 1
    /\ lastFailure' = "Transient5xx"
    /\ retryNoticeEmitted' = TRUE
    /\ UNCHANGED <<phase, resetUsed, authReloaded, outerAttempt,
                   providerFailureRecorded, reconcileClean, goalCanAdvance,
                   goalRecoveries, transportGeneration, hasDistinctFallback,
                   leg2Used>>

HttpTransient5xxExhaust ==
    /\ phase = "HttpAttempt"
    /\ httpAttempt = MaxHttpRetries
    /\ phase' = "GoalSliceSettling"
    /\ providerFailureRecorded' = TRUE
    /\ lastFailure' = "Transient5xx"
    /\ UNCHANGED <<httpAttempt, resetUsed, authReloaded, outerAttempt,
                   reconcileClean, goalCanAdvance, goalRecoveries,
                   transportGeneration, retryNoticeEmitted,
                   hasDistinctFallback, leg2Used>>

HttpTransientResetRetry ==
    /\ phase = "HttpAttempt"
    /\ resetUsed < MaxResetRetries
    /\ httpAttempt < MaxHttpRetries
    /\ resetUsed' = resetUsed + 1
    /\ httpAttempt' = httpAttempt + 1
    /\ lastFailure' = "TransientReset"
    /\ transportGeneration' = transportGeneration + 1
    /\ retryNoticeEmitted' = TRUE
    /\ UNCHANGED <<phase, authReloaded, outerAttempt,
                   providerFailureRecorded, reconcileClean, goalCanAdvance,
                   goalRecoveries, hasDistinctFallback, leg2Used>>

HttpTransientResetLeg2Fallback ==
    /\ phase = "HttpAttempt"
    /\ (resetUsed = MaxResetRetries \/ httpAttempt = MaxHttpRetries)
    /\ hasDistinctFallback
    /\ ~leg2Used
    /\ leg2Used' = TRUE
    /\ httpAttempt' = 0
    /\ resetUsed' = 0
    /\ lastFailure' = "TransientReset"
    /\ transportGeneration' = transportGeneration + 1
    /\ UNCHANGED <<phase, authReloaded, outerAttempt,
                   providerFailureRecorded, reconcileClean, goalCanAdvance,
                   goalRecoveries, retryNoticeEmitted, hasDistinctFallback>>

HttpTransientResetExhaustToOuter ==
    /\ phase = "HttpAttempt"
    /\ (resetUsed = MaxResetRetries \/ httpAttempt = MaxHttpRetries)
    /\ (~hasDistinctFallback \/ leg2Used)
    /\ outerAttempt < MaxOuterAttempts
    /\ phase' = "OuterRetryWait"
    /\ providerFailureRecorded' = TRUE
    /\ lastFailure' = "TransientReset"
    /\ transportGeneration' = transportGeneration + 1
    /\ UNCHANGED <<httpAttempt, resetUsed, authReloaded, outerAttempt,
                   reconcileClean, goalCanAdvance, goalRecoveries,
                   retryNoticeEmitted, hasDistinctFallback, leg2Used>>

HttpTransientResetExhaustToSettle ==
    /\ phase = "HttpAttempt"
    /\ (resetUsed = MaxResetRetries \/ httpAttempt = MaxHttpRetries)
    /\ (~hasDistinctFallback \/ leg2Used)
    /\ outerAttempt = MaxOuterAttempts
    /\ phase' = "GoalSliceSettling"
    /\ providerFailureRecorded' = TRUE
    /\ lastFailure' = "TransientReset"
    /\ transportGeneration' = transportGeneration + 1
    /\ UNCHANGED <<httpAttempt, resetUsed, authReloaded, outerAttempt,
                   reconcileClean, goalCanAdvance, goalRecoveries,
                   retryNoticeEmitted, hasDistinctFallback, leg2Used>>

Http401ReloadOnce ==
    /\ phase = "HttpAttempt"
    /\ ~authReloaded
    /\ httpAttempt < MaxHttpRetries
    /\ authReloaded' = TRUE
    /\ httpAttempt' = httpAttempt + 1
    /\ retryNoticeEmitted' = TRUE
    /\ UNCHANGED <<phase, resetUsed, outerAttempt, providerFailureRecorded,
                   reconcileClean, goalCanAdvance, goalRecoveries, lastFailure,
                   transportGeneration, hasDistinctFallback, leg2Used>>

Http401Permanent ==
    /\ phase = "HttpAttempt"
    /\ phase' = "GoalSliceSettling"
    /\ providerFailureRecorded' = FALSE
    /\ lastFailure' = "Permanent401"
    /\ UNCHANGED <<httpAttempt, resetUsed, authReloaded, outerAttempt,
                   reconcileClean, goalCanAdvance, goalRecoveries,
                   transportGeneration, retryNoticeEmitted,
                   hasDistinctFallback, leg2Used>>

HttpRefusedPermanent ==
    /\ phase = "HttpAttempt"
    /\ phase' = "GoalSliceSettling"
    /\ providerFailureRecorded' = FALSE
    /\ lastFailure' = "PermanentRefused"
    /\ UNCHANGED <<httpAttempt, resetUsed, authReloaded, outerAttempt,
                   reconcileClean, goalCanAdvance, goalRecoveries,
                   transportGeneration, retryNoticeEmitted,
                   hasDistinctFallback, leg2Used>>

SseDone ==
    /\ phase = "SseStreaming"
    /\ phase' = "Completed"
    /\ providerFailureRecorded' = FALSE
    /\ goalRecoveries' = 0
    /\ lastFailure' = "None"
    /\ UNCHANGED <<httpAttempt, resetUsed, authReloaded, outerAttempt,
                   reconcileClean, goalCanAdvance, transportGeneration,
                   retryNoticeEmitted, hasDistinctFallback, leg2Used>>

SseContextOverflow ==
    /\ phase = "SseStreaming"
    /\ phase' = "GoalSliceSettling"
    /\ providerFailureRecorded' = FALSE
    /\ lastFailure' = "ContextOverflow"
    /\ UNCHANGED <<httpAttempt, resetUsed, authReloaded, outerAttempt,
                   reconcileClean, goalCanAdvance, goalRecoveries,
                   transportGeneration, retryNoticeEmitted,
                   hasDistinctFallback, leg2Used>>

SseTransientDropOrTimeoutToOuter ==
    /\ phase = "SseStreaming"
    /\ outerAttempt < MaxOuterAttempts
    /\ phase' = "OuterRetryWait"
    /\ providerFailureRecorded' = TRUE
    /\ lastFailure' \in {"StreamDrop", "IdleTimeout"}
    /\ UNCHANGED <<httpAttempt, resetUsed, authReloaded, outerAttempt,
                   reconcileClean, goalCanAdvance, goalRecoveries,
                   transportGeneration, retryNoticeEmitted,
                   hasDistinctFallback, leg2Used>>

SseTransientDropOrTimeoutToSettle ==
    /\ phase = "SseStreaming"
    /\ outerAttempt = MaxOuterAttempts
    /\ phase' = "GoalSliceSettling"
    /\ providerFailureRecorded' = TRUE
    /\ lastFailure' \in {"StreamDrop", "IdleTimeout"}
    /\ UNCHANGED <<httpAttempt, resetUsed, authReloaded, outerAttempt,
                   reconcileClean, goalCanAdvance, goalRecoveries,
                   transportGeneration, retryNoticeEmitted,
                   hasDistinctFallback, leg2Used>>

OuterRetryStart ==
    /\ phase = "OuterRetryWait"
    /\ phase' = "HttpAttempt"
    /\ outerAttempt' = outerAttempt + 1
    /\ httpAttempt' = 0
    /\ resetUsed' = 0
    /\ authReloaded' = FALSE
    /\ leg2Used' = FALSE
    /\ UNCHANGED <<providerFailureRecorded, reconcileClean, goalCanAdvance,
                   goalRecoveries, lastFailure, transportGeneration,
                   retryNoticeEmitted, hasDistinctFallback>>

SliceSettleUnsettledTool ==
    /\ phase = "GoalSliceSettling"
    /\ reconcileClean' = FALSE
    /\ phase' = "FailedTerminal"
    /\ lastFailure' = "UnsettledTool"
    /\ UNCHANGED <<httpAttempt, resetUsed, authReloaded, outerAttempt,
                   providerFailureRecorded, goalCanAdvance, goalRecoveries,
                   transportGeneration, retryNoticeEmitted,
                   hasDistinctFallback, leg2Used>>

SliceSettleAutoRecover ==
    /\ phase = "GoalSliceSettling"
    /\ reconcileClean
    /\ providerFailureRecorded
    /\ goalCanAdvance
    /\ goalRecoveries < MaxGoalRecoveries
    /\ phase' = "GoalRecoveryWait"
    /\ goalRecoveries' = goalRecoveries + 1
    /\ UNCHANGED <<httpAttempt, resetUsed, authReloaded, outerAttempt,
                   providerFailureRecorded, reconcileClean, goalCanAdvance,
                   lastFailure, transportGeneration, retryNoticeEmitted,
                   hasDistinctFallback, leg2Used>>

SliceSettleFailClosed ==
    /\ phase = "GoalSliceSettling"
    /\ (~reconcileClean \/ ~providerFailureRecorded \/ ~goalCanAdvance \/ goalRecoveries = MaxGoalRecoveries)
    /\ phase' = "FailedTerminal"
    /\ UNCHANGED <<httpAttempt, resetUsed, authReloaded, outerAttempt,
                   providerFailureRecorded, reconcileClean, goalCanAdvance,
                   goalRecoveries, lastFailure, transportGeneration,
                   retryNoticeEmitted, hasDistinctFallback, leg2Used>>

HostPolicyStopsAdvance ==
    /\ phase = "GoalSliceSettling"
    /\ goalCanAdvance
    /\ goalCanAdvance' = FALSE
    /\ UNCHANGED <<phase, httpAttempt, resetUsed, authReloaded, outerAttempt,
                   providerFailureRecorded, reconcileClean, goalRecoveries,
                   lastFailure, transportGeneration, retryNoticeEmitted,
                   hasDistinctFallback, leg2Used>>

GoalRecoveryResume ==
    /\ phase = "GoalRecoveryWait"
    /\ phase' = "HttpAttempt"
    /\ httpAttempt' = 0
    /\ resetUsed' = 0
    /\ authReloaded' = FALSE
    /\ outerAttempt' = 1
    /\ providerFailureRecorded' = FALSE
    /\ lastFailure' = "None"
    /\ leg2Used' = FALSE
    /\ UNCHANGED <<reconcileClean, goalCanAdvance, goalRecoveries,
                   transportGeneration, retryNoticeEmitted, hasDistinctFallback>>

UserCancel ==
    /\ phase \in {"HttpAttempt", "SseStreaming", "OuterRetryWait", "GoalRecoveryWait"}
    /\ phase' = "Cancelled"
    /\ UNCHANGED <<httpAttempt, resetUsed, authReloaded, outerAttempt,
                   providerFailureRecorded, reconcileClean, goalCanAdvance,
                   goalRecoveries, lastFailure, transportGeneration,
                   retryNoticeEmitted, hasDistinctFallback, leg2Used>>

Next ==
    \/ HttpHeadersOk
    \/ HttpTransient5xxRetry
    \/ HttpTransient5xxExhaust
    \/ HttpTransientResetRetry
    \/ HttpTransientResetLeg2Fallback
    \/ HttpTransientResetExhaustToOuter
    \/ HttpTransientResetExhaustToSettle
    \/ Http401ReloadOnce
    \/ Http401Permanent
    \/ HttpRefusedPermanent
    \/ SseDone
    \/ SseContextOverflow
    \/ SseTransientDropOrTimeoutToOuter
    \/ SseTransientDropOrTimeoutToSettle
    \/ OuterRetryStart
    \/ SliceSettleUnsettledTool
    \/ SliceSettleAutoRecover
    \/ SliceSettleFailClosed
    \/ HostPolicyStopsAdvance
    \/ GoalRecoveryResume
    \/ UserCancel

TypeOK ==
    /\ phase \in Phases
    /\ httpAttempt \in 0..MaxHttpRetries
    /\ resetUsed \in 0..MaxResetRetries
    /\ authReloaded \in BOOLEAN
    /\ outerAttempt \in 1..MaxOuterAttempts
    /\ providerFailureRecorded \in BOOLEAN
    /\ reconcileClean \in BOOLEAN
    /\ goalCanAdvance \in BOOLEAN
    /\ goalRecoveries \in 0..MaxGoalRecoveries
    /\ lastFailure \in FailureKinds
    /\ transportGeneration \in Nat
    /\ retryNoticeEmitted \in BOOLEAN
    /\ hasDistinctFallback \in BOOLEAN
    /\ leg2Used \in BOOLEAN

InvBoundedResetRetries == resetUsed <= MaxResetRetries
InvBoundedHttpRetries == httpAttempt <= MaxHttpRetries
InvBoundedOuterAttempts == outerAttempt <= MaxOuterAttempts
InvBoundedGoalRecoveries == goalRecoveries <= MaxGoalRecoveries

InvNoStaleProviderFailure ==
    /\ (phase = "Completed" => ~providerFailureRecorded)
    /\ (lastFailure \in {"Permanent401", "ContextOverflow", "PermanentRefused"} => ~providerFailureRecorded)

InvUnsettledToolNeverRecovers ==
    ~reconcileClean => phase /= "GoalRecoveryWait"

InvGoalRecoveryRequiresTypedTransientAndPolicy ==
    phase = "GoalRecoveryWait" => (reconcileClean /\ providerFailureRecorded /\ goalCanAdvance /\ goalRecoveries >= 1)

InvTransportRefreshedOnReset ==
    (resetUsed > 0 \/ lastFailure = "TransientReset") => transportGeneration >= 1

InvRetryObservability ==
    httpAttempt > 0 => retryNoticeEmitted

InvNoRedundantSameProtocolFallback ==
    ~hasDistinctFallback => ~leg2Used

Spec == Init /\ [][Next]_vars

=============================================================================

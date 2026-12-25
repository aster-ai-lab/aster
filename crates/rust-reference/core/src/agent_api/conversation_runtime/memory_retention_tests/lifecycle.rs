#![cfg(test)]

use super::*;
use support::*;

mod support;

// Correct-contract regression: collect BOTH real adapters before asserting the
// main callback requirement. Current T7-GOV-01 is expected to make this red;
// an extractor-only record is not accepted as full main-call accounting.
#[tokio::test]
async fn blocking_send_awaits_original_extraction_and_accounts_usage_in_both_stores() {
    let mut observations = Vec::new();
    for kind in STORES {
        let capture = TraceCapture::default();
        let _trace = capture.install();
        let fixture = Fixture::new(
            kind,
            MainReply::Success,
            true,
            false,
            false,
            StoreOutcome::Ack,
            FixturePolicy {
                disabled: false,
                deny: false,
            },
        )
        .await;
        let call = start(&fixture, Route::Blocking);
        fixture.client.extraction.wait().await;
        assert_pending_ticket(&fixture.session).await;
        assert!(
            !call.is_finished(),
            "blocking send awaits the original extractor"
        );
        fixture.assert_calls(1, 1, 0);
        fixture.client.extraction.release.add_permits(1);
        let result = join(call).await;
        result.assert_success();
        fixture.drain().await;
        fixture.guard.assert_checks(1, 1);
        fixture.assert_calls(1, 1, 1);
        let items = fixture.canonical().await;
        assert_eq!(items.len(), 1);
        let trace = capture.last();
        field(&trace, "disposition", "stored");
        assert_eq!(canonical_ids(&trace), vec![items[0].id.clone()]);
        observations.push((kind, fixture.guard.records()));
        fixture.session.close().await;
    }
    assert_eq!(observations.len(), STORES.len());
    let expected = vec![
        (SESSION_ID.to_owned(), record_tuple(&main_usage())),
        (SESSION_ID.to_owned(), record_tuple(&extraction_usage())),
    ];
    for (kind, records) in &observations {
        eprintln!("original callback observations {kind:?}: {records:?}");
    }
    assert!(
        observations.iter().all(|(_, records)| records == &expected),
        "every successful main and extraction call must record its exact usage through the original guard; observations={observations:?}; expected={expected:?}"
    );
}

#[tokio::test]
async fn actual_session_extraction_budget_deny_has_no_provider_retry_in_both_stores() {
    for kind in STORES {
        for route in ROUTES {
            let capture = TraceCapture::default();
            let _trace = capture.install();
            let fixture = Fixture::new(
                kind,
                MainReply::Success,
                false,
                false,
                false,
                StoreOutcome::Ack,
                FixturePolicy {
                    disabled: false,
                    deny: true,
                },
            )
            .await;
            let result = join(start(&fixture, route)).await;
            result.assert_success();
            fixture.drain().await;
            fixture.assert_calls(1, 0, 0);
            fixture.guard.assert_checks(1, 1);
            let records = fixture.guard.records();
            assert!(
                records
                    .iter()
                    .all(|(id, usage)| id == SESSION_ID && *usage == record_tuple(&main_usage())),
                "Deny must add no extractor callback; main accounting remains separately blocked: {records:?}"
            );
            eprintln!(
                "all-stage deny observation {kind:?}/{route:?}: checks={:?}, records={records:?}",
                fixture.guard.checks.lock().unwrap()
            );
            assert!(fixture.canonical().await.is_empty());
            let trace = capture.last();
            field(&trace, "disposition", "refused");
            field(&trace, "refusal", "budget_denied");
            field(&trace, "entered_store_calls", "0");
            field(&trace, "unproved_write", "false");
            assert!(canonical_ids(&trace).is_empty());
            fixture.session.close().await;
        }
    }
}

#[tokio::test]
async fn actual_session_original_cancel_before_store_refuses_in_both_stores() {
    for kind in STORES {
        for route in ROUTES {
            let capture = TraceCapture::default();
            let _trace = capture.install();
            let fixture = Fixture::new(
                kind,
                MainReply::Success,
                false,
                true,
                false,
                StoreOutcome::Ack,
                FixturePolicy {
                    disabled: false,
                    deny: false,
                },
            )
            .await;
            let original = fixture.original_cancel();
            let call = start(&fixture, route);
            fixture.boundary.pre_store.wait().await;
            assert!(fixture.client.extraction_returned.load(Ordering::SeqCst));
            assert_pending_ticket(&fixture.session).await;
            fixture.assert_calls(1, 1, 0);
            assert!(!original.is_cancelled());
            original.cancel();
            fixture.assert_original_cancelled();
            fixture.boundary.pre_store.release.add_permits(1);
            join(call).await.assert_success();
            fixture.drain().await;
            fixture.assert_calls(1, 1, 0);
            fixture.guard.assert_checks(1, 1);
            assert_eq!(fixture.store.store.entered.load(Ordering::SeqCst), 0);
            assert!(fixture.canonical().await.is_empty());
            let trace = capture.last();
            field(&trace, "disposition", "refused");
            field(&trace, "refusal", "cancelled");
            field(&trace, "accepted_items", "1");
            field(&trace, "entered_store_calls", "0");
            field(&trace, "unproved_write", "false");
            assert!(canonical_ids(&trace).is_empty());
            fixture.session.close().await;
        }
    }
}

#[tokio::test]
async fn actual_session_entered_store_results_remain_truthful_in_both_stores() {
    for kind in STORES {
        for route in ROUTES {
            for outcome in [
                StoreOutcome::Ack,
                StoreOutcome::ErrBefore,
                StoreOutcome::CommitThenErr,
            ] {
                let capture = TraceCapture::default();
                let _trace = capture.install();
                let fixture = Fixture::new(
                    kind,
                    MainReply::Success,
                    false,
                    false,
                    true,
                    outcome,
                    FixturePolicy {
                        disabled: false,
                        deny: false,
                    },
                )
                .await;
                let original = fixture.original_cancel();
                let call = start(&fixture, route);
                fixture.boundary.entered_store.wait().await;
                assert_pending_ticket(&fixture.session).await;
                fixture.assert_calls(1, 1, 1);
                assert_eq!(fixture.store.store.entered.load(Ordering::SeqCst), 0);
                original.cancel();
                fixture.assert_original_cancelled();
                fixture.boundary.entered_store.release.add_permits(1);
                join(call).await.assert_success();
                fixture.drain().await;
                fixture.assert_calls(1, 1, 1);
                fixture.guard.assert_checks(1, 1);
                let items = fixture.canonical().await;
                let trace = capture.last();
                field(&trace, "accepted_items", "1");
                field(&trace, "entered_store_calls", "1");
                field(&trace, "abandoned", "false");
                match outcome {
                    StoreOutcome::Ack => {
                        assert_eq!(items.len(), 1);
                        assert_eq!(fixture.store.store.entered.load(Ordering::SeqCst), 1);
                        let committed = fixture.boundary.committed.lock().unwrap();
                        assert_eq!(committed.len(), 1);
                        assert_eq!(items[0].id, committed[0].id);
                        assert_eq!(canonical_ids(&trace), vec![items[0].id.clone()]);
                        field(&trace, "disposition", "stored");
                        field(&trace, "unproved_write", "false");
                        assert!(
                            !trace.contains_key("refusal"),
                            "None must be absent: {trace:?}"
                        );
                    }
                    StoreOutcome::ErrBefore => {
                        assert!(items.is_empty());
                        assert!(fixture.boundary.committed.lock().unwrap().is_empty());
                        assert_eq!(fixture.store.store.entered.load(Ordering::SeqCst), 0);
                        field(&trace, "disposition", "unproved");
                        field(&trace, "refusal", "store_failed");
                        field(&trace, "unproved_write", "true");
                        assert!(canonical_ids(&trace).is_empty());
                    }
                    StoreOutcome::CommitThenErr => {
                        assert_eq!(items.len(), 1);
                        assert_eq!(fixture.store.store.entered.load(Ordering::SeqCst), 1);
                        let committed = fixture.boundary.committed.lock().unwrap();
                        assert_eq!(committed.len(), 1);
                        assert_eq!(items[0].id, committed[0].id);
                        field(&trace, "disposition", "unproved");
                        field(&trace, "refusal", "store_failed");
                        field(&trace, "unproved_write", "true");
                        assert!(
                            canonical_ids(&trace).is_empty(),
                            "readback cannot forge a returned Ack"
                        );
                    }
                }
                fixture.session.close().await;
            }
        }
    }
}

// TraceCapture installs a thread-local tracing subscriber. Keep every task on
// the same thread so the memory-retention events are captured under CI load.
#[tokio::test(start_paused = true, flavor = "current_thread")]
async fn actual_session_close_timeout_uses_original_five_second_drain_in_both_stores() {
    // Real file setup/cleanup uses the real clock; only the original close
    // drain boundary is measured with the explicitly paused clock.
    tokio::time::resume();
    for kind in STORES {
        for route in ROUTES {
            let capture = TraceCapture::default();
            let _trace = capture.install();
            let fixture = Fixture::new(
                kind,
                MainReply::Success,
                true,
                false,
                false,
                StoreOutcome::Ack,
                FixturePolicy {
                    disabled: false,
                    deny: false,
                },
            )
            .await;
            let original = fixture.original_cancel();
            let mut call = Some(start(&fixture, route));
            fixture.client.extraction.wait().await;
            assert_pending_ticket(&fixture.session).await;
            fixture.assert_calls(1, 1, 0);
            assert!(!fixture.client.extraction_returned.load(Ordering::SeqCst));
            assert_eq!(fixture.client.extraction.release.available_permits(), 0);
            let original_close = &fixture.session.close_handle;
            assert!(original_close.command_queue.is_none());
            assert!(original_close.memory_maintenance.is_none());
            assert!(Arc::ptr_eq(
                &fixture.session.active_run_control,
                &original_close.active_run_control
            ));
            assert!(Arc::ptr_eq(
                &fixture.session.run_store,
                &original_close.run_store
            ));
            // Streaming publishes and joins its actual public guardian before
            // the retained memory tail finishes. Other routes still retain the
            // original execution while this extraction is blocked.
            let streamed = if matches!(route, Route::Stream) {
                let actual = join(call.take().unwrap()).await;
                actual.assert_success();
                assert!(fixture.session.active_run_control.lock().await.is_none());
                assert!(fixture.session.current_run_id.lock().await.is_none());
                Some(actual)
            } else {
                let control_slot = fixture.session.active_run_control.lock().await;
                let control = Arc::clone(control_slot.as_ref().unwrap());
                let control_snapshot = control.snapshot().await;
                assert_eq!(control_snapshot.session_id, SESSION_ID);
                assert_eq!(control_snapshot.run_id, control.snapshot_run_id());
                assert_eq!(control_snapshot.queued_controls, 0);
                assert_eq!(control_snapshot.last_sequence, 0);
                assert!(!control_snapshot.interrupt_requested);
                let run = fixture
                    .session
                    .run_store
                    .snapshot(&control_snapshot.run_id)
                    .await
                    .unwrap();
                assert_eq!(run.session_id, SESSION_ID);
                assert_eq!(run.id, control_snapshot.run_id);
                assert!(Arc::ptr_eq(control_slot.as_ref().unwrap(), &control));
                None
            };
            assert!(!original.is_cancelled());
            tokio::time::pause();
            let close = fixture.session.close();
            tokio::pin!(close);
            // Queue/maintenance are absent. The first actual close poll reaches
            // its original memory drain and registers this same waker; no
            // retained/cleared stream slot is used as a timer-boundary proxy.
            let wake = Arc::new(CloseWake::default());
            let registered_at = tokio::time::Instant::now();
            assert!(matches!(poll_close(close.as_mut(), &wake), Poll::Pending));
            assert!(fixture.session.is_closed());
            assert_eq!(wake.count(), 0);
            assert!(!original.is_cancelled());
            tokio::time::advance(Duration::from_secs(4)).await;
            assert!(matches!(poll_close(close.as_mut(), &wake), Poll::Pending));
            assert_eq!(wake.count(), 0);
            assert!(
                !original.is_cancelled(),
                "original five-second drain has not expired"
            );
            fixture.assert_calls(1, 1, 0);
            assert!(!fixture.client.extraction_returned.load(Ordering::SeqCst));
            tokio::time::advance(Duration::from_secs(1)).await;
            // advance does not guarantee timer-driver delivery. Wait for this
            // same close's actual wake, allowing only Tokio's upward 1ms tick
            // rounding, never a new production drain deadline or yield loop.
            let woke_at = wake.wait().await;
            let elapsed = woke_at.duration_since(registered_at);
            assert!(elapsed >= Duration::from_secs(5), "{elapsed:?}");
            assert!(
                elapsed <= Duration::from_secs(5) + Duration::from_millis(1),
                "{elapsed:?}"
            );
            eprintln!("original drain wake {kind:?}/{route:?}: {elapsed:?}");
            let close_finished = matches!(poll_close(close.as_mut(), &wake), Poll::Ready(()));
            assert!(
                original.is_cancelled(),
                "actual timer wake must reach original parent cancellation"
            );
            fixture.assert_original_cancelled();
            tokio::time::resume();
            let result = if let Some(actual) = streamed {
                if !close_finished {
                    (&mut close).await;
                }
                actual
            } else if close_finished {
                join(call.take().unwrap()).await
            } else {
                let ((), result) = tokio::join!(&mut close, join(call.take().unwrap()));
                result
            };
            result.assert_success();
            fixture.drain().await;
            fixture.assert_calls(1, 1, 0);
            fixture.guard.assert_checks(1, 1);
            assert!(fixture
                .client
                .extraction_dropped_pending
                .load(Ordering::SeqCst));
            assert!(!fixture.client.extraction_returned.load(Ordering::SeqCst));
            assert!(fixture.canonical().await.is_empty());
            let trace = capture.last();
            field(&trace, "disposition", "refused");
            field(&trace, "refusal", "cancelled");
            field(&trace, "entered_store_calls", "0");
            field(&trace, "unproved_write", "false");
            assert!(canonical_ids(&trace).is_empty());
            assert!(capture
                .events()
                .iter()
                .any(|event| event.get("message").map(String::as_str)
                    == Some(
                        "Completed-turn memory extraction did not drain before close timeout"
                    )));
        }
    }
}

#[tokio::test]
async fn actual_session_failed_empty_disabled_turns_admit_no_extraction_in_both_stores() {
    for kind in STORES {
        for route in ROUTES {
            for (main, disabled) in [
                (MainReply::Error, false),
                (MainReply::Empty, false),
                (MainReply::Success, true),
            ] {
                let capture = TraceCapture::default();
                let _trace = capture.install();
                let fixture = Fixture::new(
                    kind,
                    main,
                    false,
                    false,
                    false,
                    StoreOutcome::Ack,
                    FixturePolicy {
                        disabled,
                        deny: false,
                    },
                )
                .await;
                let result = join(start(&fixture, route)).await;
                fixture.drain().await;
                fixture.assert_calls(1, 0, 0);
                fixture.guard.assert_checks(1, 0);
                assert!(fixture
                    .guard
                    .records()
                    .iter()
                    .all(|(id, usage)| id == SESSION_ID && *usage == record_tuple(&main_usage())));
                assert!(fixture.canonical().await.is_empty());
                match main {
                    MainReply::Success => {
                        result.assert_success();
                        let trace = capture.last();
                        field(&trace, "disposition", "not_admitted");
                        field(&trace, "refusal", "disabled");
                    }
                    MainReply::Empty => {
                        result.assert_successful_publication("");
                        if let Some(value) = &result.result {
                            assert_eq!(value.as_ref().unwrap().text, "");
                        } else {
                            assert!(!result
                                .events
                                .iter()
                                .any(|event| matches!(event, AgentEvent::Error { .. })));
                            assert_eq!(result.events.iter().filter(|event| matches!(event, AgentEvent::End { text, .. } if text.is_empty())).count(), 1);
                        }
                        let trace = capture.last();
                        field(&trace, "disposition", "not_admitted");
                        field(&trace, "refusal", "empty_turn");
                    }
                    MainReply::Error => {
                        if let Some(value) = &result.result {
                            assert!(value.is_err());
                        } else {
                            assert!(result
                                .events
                                .iter()
                                .any(|event| matches!(event, AgentEvent::Error { .. })));
                        }
                        assert!(
                            capture
                                .events()
                                .iter()
                                .all(|event| event.get("disposition").is_none()),
                            "failed main turn has no eligible mapped result/ticket, not a fabricated completed turn"
                        );
                    }
                }
                fixture.session.close().await;
            }
        }
    }
}

#[tokio::test]
async fn supplemental_original_facade_parts_match_and_aux_keep_guard_usage_in_both_stores() {
    use crate::harness_evidence::{ModelCallObservation, ModelInputKindV1};
    for kind in STORES {
        for auxiliary in [false, true] {
            let fixture = Fixture::ordinary(kind).await;
            let original = fixture.original_cancel();
            let cancellation = original.child_token();
            let agent = crate::agent_api::agent_loop_runtime::build_agent_loop(&fixture.session);
            let (bound_tx, mut bound_rx) = mpsc::channel(8);
            let invocation = agent.invocation_context(
                "lifecycle-explicit-scope",
                Some(SESSION_ID),
                Some(bound_tx.clone()),
                cancellation.clone(),
            );
            assert_eq!(invocation.run_id(), "lifecycle-explicit-scope");
            assert_eq!(invocation.session_id(), fixture.session.session_id);
            let original_guard: Arc<dyn crate::budget::BudgetGuard> = fixture.guard.clone();
            assert!(Arc::ptr_eq(
                invocation.governance().budget_guard().unwrap(),
                &original_guard
            ));
            let agent = invocation.bind_agent_loop(&agent);
            let messages = [Message::user("Explicit facade identity probe.")];
            // Seed only evidence, not a provider call. Matched helpers must
            // continue the original sequence; auxiliary helpers start their
            // own sequence on the requested distinct channel. Snapshot wire
            // types expose no run/session ID or generated auxiliary UUID.
            let _seed = invocation
                .capture_model_evidence(ModelCallObservation::new(
                    ModelInputKindV1::Completion,
                    &messages,
                    None,
                    &[],
                    None,
                    crate::llm::estimate_prompt_tokens(&messages, None, &[]),
                ))
                .unwrap()
                .unwrap();
            let (other_tx, mut other_rx) = mpsc::channel(8);
            let event_tx = Some(if auxiliary { other_tx } else { bound_tx });
            let facade =
                agent.scoped_llm_client_for_parts(Some(SESSION_ID), &event_tx, &cancellation);
            let result = facade.complete(&messages, None, &[]).await.unwrap();
            assert_eq!(usage_tuple(&result.usage), usage_tuple(&extraction_usage()));
            let receiver = if auxiliary {
                &mut other_rx
            } else {
                &mut bound_rx
            };
            let mut events = Vec::new();
            while let Ok(event) = receiver.try_recv() {
                events.push(event);
            }
            assert_eq!(events.len(), 4);
            let capability = match &events[0] {
                AgentEvent::RunCapabilityBound { snapshot, .. } => snapshot,
                other => panic!("{other:?}"),
            };
            let presentation = match &events[1] {
                AgentEvent::ModelPresentationBound { snapshot } => snapshot,
                other => panic!("{other:?}"),
            };
            let input = match &events[2] {
                AgentEvent::ModelInputBound { snapshot } => snapshot,
                other => panic!("{other:?}"),
            };
            let usage = match &events[3] {
                AgentEvent::ModelUsageBound { snapshot } => snapshot,
                other => panic!("{other:?}"),
            };
            input.validate_against(capability).unwrap();
            presentation.validate_against(input).unwrap();
            usage.validate_against(input).unwrap();
            assert!(capability.policy.budget_guard_bound);
            assert_eq!(input.call_sequence, if auxiliary { 1 } else { 2 });
            assert_eq!(usage.call_sequence, input.call_sequence);
            assert_eq!(
                (
                    usage.reported_prompt_tokens,
                    usage.reported_completion_tokens,
                    usage.reported_total_tokens
                ),
                usage_tuple(&extraction_usage())
            );
            assert_eq!(
                fixture.guard.records(),
                vec![(SESSION_ID.to_owned(), record_tuple(&extraction_usage()))]
            );
            fixture.guard.assert_checks(1, 0);
            if auxiliary {
                assert!(bound_rx.try_recv().is_err());
            } else {
                assert!(other_rx.try_recv().is_err());
            }
            fixture.assert_calls(0, 1, 0);
            assert_no_ticket(&fixture.session).await;
            assert!(fixture.canonical().await.is_empty());
            // Same Session cancellation lineage, no new ungoverned token.
            original.cancel();
            assert!(invocation.cancellation().is_cancelled());
            assert!(facade.complete(&messages, None, &[]).await.is_err());
            fixture.assert_calls(0, 1, 0);
            assert_eq!(fixture.guard.records().len(), 1);
            fixture.session.close().await;
        }
    }
}

#[tokio::test]
async fn reported_main_and_late_extraction_usage_is_auto_saved_without_changing_run_usage() {
    for kind in STORES {
        for route in ROUTES {
            let fixture = Fixture::new(
                kind,
                MainReply::Success,
                false,
                false,
                false,
                StoreOutcome::Ack,
                FixturePolicy {
                    disabled: false,
                    deny: false,
                },
            )
            .await;
            join(start(&fixture, route)).await.assert_success();
            fixture.drain().await;
            assert_eq!(fixture.session.recorded_usage_tokens(), (28, 20, 48));
            assert_eq!(
                fixture.guard.records(),
                vec![
                    (SESSION_ID.to_owned(), record_tuple(&main_usage())),
                    (SESSION_ID.to_owned(), record_tuple(&extraction_usage())),
                ]
            );
            let reopened_store: Arc<dyn crate::store::SessionStore> = match kind {
                StoreKind::Memory => fixture.session.session_store.as_ref().unwrap().clone(),
                StoreKind::File => Arc::new(
                    crate::store::FileSessionStore::new(fixture.workspace.path().join("sessions"))
                        .await
                        .unwrap(),
                ),
            };
            let saved = reopened_store
                .load_snapshot(SESSION_ID)
                .await
                .unwrap()
                .unwrap();
            assert_eq!(
                record_tuple(&saved.session.total_usage),
                (28, 20, 48, None, None)
            );
            let ends: Vec<_> = saved.run_records[0]
                .events
                .iter()
                .filter_map(|record| {
                    if let AgentEvent::End { usage, .. } = &record.event {
                        Some(usage)
                    } else {
                        None
                    }
                })
                .collect();
            assert_eq!(ends.len(), 1);
            assert_eq!(record_tuple(ends[0]), record_tuple(&main_usage()));
            fixture.session.close().await;
            let next_agent = crate::Agent::from_config(crate::agent_api::tests::test_config())
                .await
                .unwrap();
            let resumed = next_agent
                .resume_session_async(
                    SESSION_ID,
                    crate::SessionOptions::new()
                        .with_session_store(reopened_store)
                        .with_llm_client(fixture.client.clone())
                        .with_memory(fixture.boundary.clone())
                        .with_budget_guard(fixture.guard.clone()),
                )
                .await
                .unwrap();
            assert_eq!(resumed.recorded_usage_tokens(), (28, 20, 48));
            assert_eq!(resumed.subscribe_usage().borrow().total_tokens, 48);
            fixture.assert_calls(1, 1, 1);
            resumed.close().await;
            next_agent.close().await;
        }
    }
}

#[tokio::test]
async fn usage_subscription_observes_late_memory_after_stream_end_without_retaining_events() {
    for kind in STORES {
        let fixture = Fixture::new(
            kind,
            MainReply::Success,
            true,
            false,
            false,
            StoreOutcome::Ack,
            FixturePolicy {
                disabled: false,
                deny: false,
            },
        )
        .await;
        let mut updates = fixture.session.subscribe_usage();
        assert_eq!(usage_tuple(&updates.borrow_and_update()), (0, 0, 0));
        join(start(&fixture, Route::Stream)).await.assert_success();
        fixture.client.extraction.wait().await;
        tokio::time::timeout(Duration::from_secs(1), updates.changed())
            .await
            .unwrap()
            .unwrap();
        assert_eq!(usage_tuple(&updates.borrow_and_update()), (17, 13, 30));
        fixture.client.extraction.release.add_permits(1);
        tokio::time::timeout(Duration::from_secs(1), updates.changed())
            .await
            .unwrap()
            .unwrap();
        assert_eq!(usage_tuple(&updates.borrow_and_update()), (28, 20, 48));
        fixture.drain().await;
        fixture.session.close().await;
    }
}

#[tokio::test]
async fn goal_slice_finishes_without_blocking_on_slow_memory_extraction_and_drains_on_close() {
    use crate::goal_control::{
        GoalCommandKindV1, GoalContinuationPolicyV1, GoalControlCommandV1, GoalDefinitionCommandV1,
        GoalPlanCommandV1,
    };

    let now_ms = std::time::SystemTime::now()
        .duration_since(std::time::UNIX_EPOCH)
        .unwrap()
        .as_millis() as u64;
    let policy = GoalContinuationPolicyV1 {
        automatic_enabled: true,
        max_slices: std::num::NonZeroU64::new(4).unwrap(),
        max_no_progress_slices: std::num::NonZeroU64::new(2).unwrap(),
        deadline_unix_ms: std::num::NonZeroU64::new(now_ms + 600_000).unwrap(),
    };
    let fixture = Fixture::with_goal_control(
        StoreKind::File,
        MainReply::Success,
        true, // gate extraction so we prove the goal slice never stalls waiting on it
        false,
        false,
        StoreOutcome::Ack,
        FixturePolicy {
            disabled: false,
            deny: false,
        },
        Some(policy),
    )
    .await;

    let created = fixture
        .session
        .apply_goal_definition(GoalDefinitionCommandV1 {
            kind: GoalCommandKindV1::Create,
            import_source: None,
            operation_id: "goal-create".into(),
            goal_id: "bg-memory-goal".into(),
            session_id: SESSION_ID.into(),
            workspace: fixture
                .session
                .tool_context
                .workspace_services
                .workspace_ref()
                .clone(),
            goal: crate::planning::AgentGoal::new("Keep memory extraction off the slice path")
                .with_criteria(vec!["Verify async retention".into()]),
            non_goals: vec![],
            scope_fact_sequences: vec![],
            work_policy_digest: None,
            expected_goal_revision: None,
            expected_plan_revision: None,
            expected_goal_sequence: None,
        })
        .unwrap();
    let mut plan =
        crate::planning::ExecutionPlan::new("Single step", crate::planning::Complexity::Simple);
    plan.upsert_step(
        crate::planning::Task::new("step-1", "Run slice")
            .with_success_criteria("Slice completes promptly"),
    );
    let mut plan_cmd = GoalPlanCommandV1 {
        kind: GoalCommandKindV1::ProposePlan,
        operation_id: "goal-plan".into(),
        goal_id: created.binding.goal_id.clone(),
        session_id: created.binding.session_id.clone(),
        workspace: created.binding.workspace.clone(),
        work_policy_digest: created.binding.work_policy_digest.clone(),
        expected_goal_revision: created.binding.goal_revision,
        expected_plan_revision: created.plan_revision,
        expected_goal_sequence: created.goal_sequence,
        plan: Some(plan),
        proposal_sequence: None,
    };
    let proposed = fixture.session.apply_goal_plan(plan_cmd.clone()).unwrap();
    plan_cmd.kind = GoalCommandKindV1::AcceptPlan;
    plan_cmd.operation_id = "goal-accept".into();
    plan_cmd.expected_plan_revision = proposed.plan_revision;
    plan_cmd.expected_goal_sequence = proposed.goal_sequence;
    plan_cmd.plan = None;
    plan_cmd.proposal_sequence = proposed.plan_fact_sequence;
    let accepted = fixture.session.apply_goal_plan(plan_cmd).unwrap();

    let tick = GoalControlCommandV1 {
        kind: GoalCommandKindV1::Tick,
        operation_id: "slice-1".into(),
        goal_id: accepted.binding.goal_id,
        session_id: accepted.binding.session_id,
        workspace: accepted.binding.workspace,
        work_policy_digest: accepted.binding.work_policy_digest,
        expected_goal_revision: accepted.binding.goal_revision,
        expected_plan_revision: accepted.plan_revision,
        expected_goal_sequence: accepted.goal_sequence,
    };
    let crate::agent_api::GoalTickStream::Started(mut stream) =
        fixture.session.stream_goal_tick(&tick).await.unwrap()
    else {
        panic!("ready goal must admit a streamed slice");
    };

    // The slice stream and worker must finish promptly while memory extraction is still gated.
    tokio::time::timeout(Duration::from_secs(2), async {
        while stream.events.recv().await.is_some() {}
        stream.worker.await.unwrap();
    })
    .await
    .expect("goal slice must not block on background memory_retention extraction");

    // Memory extraction IS running in the background and its ticket is tracked on AgentMemory.
    fixture.client.extraction.wait().await;
    assert_pending_ticket(&fixture.session).await;

    // Release the extractor and prove zero memory loss on drain/close.
    fixture.client.extraction.release.add_permits(1);
    fixture.drain().await;
    assert_eq!(fixture.canonical().await.len(), 1);
    fixture.session.close().await;
}

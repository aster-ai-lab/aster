#![cfg(test)]

use super::*;

use std::sync::Mutex;

#[tokio::test]
async fn live_completion_shares_tool_catalog_by_arc_across_completes() {
    let catalog = vec![
        crate::llm::ToolDefinition {
            name: "read".into(),
            description: "Read a file".into(),
            parameters: serde_json::json!({
                "type": "object",
                "properties": { "path": { "type": "string" } }
            }),
        },
        crate::llm::ToolDefinition {
            name: "bash".into(),
            description: "Run a command".into(),
            parameters: serde_json::json!({
                "type": "object",
                "properties": { "command": { "type": "string" } }
            }),
        },
    ];
    let client = Arc::new(crate::agent::tests::MockLlmClient::new(vec![
        crate::agent::tests::MockLlmClient::text_response("one"),
        crate::agent::tests::MockLlmClient::text_response("two"),
    ]));
    let (completion, calls) =
        LiveCompletion::new(client, PermissionPolicy::new().allow("read(*)"), catalog);
    let tools = vec![
        ToolSpec {
            name: "read".into(),
            description: "Read a file".into(),
        },
        ToolSpec {
            name: "bash".into(),
            description: "Run a command".into(),
        },
    ];
    // Two completes must reuse the shared catalog Arc (no deep schema clone
    // per turn) while visibility still filters bash out of the model view.
    let first = completion
        .complete(
            CompletionRequest {
                system: vec![],
                tools: tools.clone(),
                summary: String::new(),
                messages: vec!["user\nfirst".into()],
            },
            tokio_util::sync::CancellationToken::new(),
        )
        .await
        .expect("first complete");
    let second = completion
        .complete(
            CompletionRequest {
                system: vec![],
                tools,
                summary: String::new(),
                messages: vec!["user\nsecond".into()],
            },
            tokio_util::sync::CancellationToken::new(),
        )
        .await
        .expect("second complete");
    assert!(matches!(first, ModelDecision::Text { .. }));
    assert!(matches!(second, ModelDecision::Text { .. }));
    assert_eq!(calls.load(std::sync::atomic::Ordering::SeqCst), 2);
}

#[test]
fn prepared_context_does_not_replace_a_later_answer_or_steer() {
    let mut request = CompletionRequest {
        system: vec![],
        tools: vec![],
        summary: String::new(),
        messages: vec!["user\n请选择文档".into()],
    };
    let prepared = PreparedPrompt::capture(&request, "请选择文档\n宿主材料".into()).unwrap();
    request
        .messages
        .extend(["assistant\nA 还是 B？".into(), "user\nB".into()]);
    assert_eq!(prepared.source_index(&request), Some(0));
    request.messages.push("user\n改为 C".into());
    assert_eq!(prepared.source_index(&request), Some(0));
    request.messages = vec!["user\nB".into()];
    assert_eq!(prepared.source_index(&request), None);
    request.messages = vec!["user\n请选择文档".into()];
    request.summary = "原始任务已经被压缩".into();
    assert_eq!(prepared.source_index(&request), None);
}

struct ScriptModel {
    decisions: Mutex<Vec<Result<ModelDecision, ActorError>>>,
    calls: Arc<AtomicUsize>,
    tool_counts: Mutex<Vec<usize>>,
    messages: Mutex<Vec<Vec<String>>>,
}

impl Completion for ScriptModel {
    fn complete(
        &self,
        request: CompletionRequest,
        _cancel: tokio_util::sync::CancellationToken,
    ) -> aster_effect::coding::BoxFuture<Result<ModelDecision, ActorError>> {
        self.calls.fetch_add(1, Ordering::SeqCst);
        self.tool_counts.lock().unwrap().push(request.tools.len());
        self.messages.lock().unwrap().push(request.messages.clone());
        let decision = self
            .decisions
            .lock()
            .unwrap()
            .pop()
            .unwrap_or(Ok(ModelDecision::Text {
                text: "empty".into(),
            }));
        Box::pin(async move { decision })
    }
}

struct ReportingModel {
    inner: ScriptModel,
    reports: Mutex<Vec<Option<u64>>>,
    last: AtomicU64,
}

impl Completion for ReportingModel {
    fn complete(
        &self,
        request: CompletionRequest,
        cancel: tokio_util::sync::CancellationToken,
    ) -> aster_effect::coding::BoxFuture<Result<ModelDecision, ActorError>> {
        let reported = self.reports.lock().unwrap().pop().flatten().unwrap_or(0);
        self.last.store(reported, Ordering::SeqCst);
        self.inner.complete(request, cancel)
    }

    fn reported_prompt_tokens(&self) -> Option<u64> {
        let tokens = self.last.load(Ordering::SeqCst);
        (tokens > 0).then_some(tokens)
    }
}

struct ScriptTools {
    calls: Arc<AtomicUsize>,
    fail_first: AtomicUsize,
}

struct IdTools;

impl ToolRunner for IdTools {
    fn run(
        &self,
        call: ToolCall,
        _cancel: tokio_util::sync::CancellationToken,
    ) -> aster_effect::coding::BoxFuture<Result<serde_json::Value, ActorError>> {
        let id = call.id;
        Box::pin(async move { Ok(serde_json::json!(format!("output-{id}"))) })
    }
}

impl ToolRunner for ScriptTools {
    fn run(
        &self,
        call: ToolCall,
        _cancel: tokio_util::sync::CancellationToken,
    ) -> aster_effect::coding::BoxFuture<Result<serde_json::Value, ActorError>> {
        let n = self.calls.fetch_add(1, Ordering::SeqCst);
        let fail = self.fail_first.load(Ordering::SeqCst) > 0 && n == 0;
        let name = call.name;
        Box::pin(async move {
            if fail {
                Err(ActorError::Handler {
                    key: name,
                    message: "down".into(),
                })
            } else {
                Ok(serde_json::json!(format!("ran {name}")))
            }
        })
    }
}

fn config(cap: Option<u32>, budget: u32) -> HarnessConfig {
    let config = HarnessConfig::new(
        budget,
        1_000_000,
        16,
        2,
        vec!["system".into()],
        vec![ToolSpec {
            name: "read".into(),
            description: "Read".into(),
        }],
    )
    .unwrap();
    match cap {
        Some(cap) => config.with_tool_round_cap(cap),
        None => config,
    }
}

fn run_with(
    decisions: Vec<Result<ModelDecision, ActorError>>,
    cap: Option<u32>,
    budget: u32,
    fail_first: bool,
) -> (
    tempfile::TempDir,
    FactRun,
    Arc<AtomicUsize>,
    Arc<AtomicUsize>,
    Arc<ScriptModel>,
) {
    let dir = tempfile::tempdir().unwrap();
    let calls = Arc::new(AtomicUsize::new(0));
    let tool_calls = Arc::new(AtomicUsize::new(0));
    let model = Arc::new(ScriptModel {
        decisions: Mutex::new(decisions.into_iter().rev().collect()),
        calls: Arc::clone(&calls),
        tool_counts: Mutex::new(Vec::new()),
        messages: Mutex::new(Vec::new()),
    });
    let fact = FactRun::open(
        dir.path(),
        model.clone(),
        Arc::new(ScriptTools {
            calls: Arc::clone(&tool_calls),
            fail_first: AtomicUsize::new(usize::from(fail_first)),
        }),
        config(cap, budget),
        {
            static FACT_RUNS: AtomicUsize = AtomicUsize::new(0);
            format!("run-{}", FACT_RUNS.fetch_add(1, Ordering::Relaxed))
        },
    )
    .unwrap();
    (dir, fact, calls, tool_calls, model)
}

#[tokio::test]
async fn fact_log_second_resume_does_not_call_the_model() {
    let (_dir, fact, calls, tools, _) = run_with(
        vec![Ok(ModelDecision::Text { text: "hi".into() })],
        None,
        4,
        false,
    );
    let settled = fact.user_text("hello").await.unwrap();
    assert_eq!(settled.view.phase, CodingPhase::Done);
    assert_eq!(calls.load(Ordering::SeqCst), 1);
    let again = fact.resume_limit(8).await.unwrap();
    assert_eq!(again.steps, 0);
    assert_eq!(calls.load(Ordering::SeqCst), 1);
    assert_eq!(tools.load(Ordering::SeqCst), 0);
    let facts = fact.read_facts().unwrap();
    assert!(facts.iter().any(|fact| fact.kind == "model.turn"));
}

#[tokio::test]
async fn fact_log_default_resume_retains_admitted_unbounded_and_explicit_step_limits() {
    for step_limit in [None, Some(3)] {
        let dir = tempfile::tempdir().unwrap();
        let model_calls = Arc::new(AtomicUsize::new(0));
        let tool_calls = Arc::new(AtomicUsize::new(0));
        let mut decisions: Vec<_> = (0..20)
            .map(|index| {
                Ok(ModelDecision::Tool {
                    call: ToolCall {
                        id: format!("recovery-read-{index}"),
                        name: "read".into(),
                        args: serde_json::json!({"index": index}),
                        needs_confirmation: false,
                        text: None,
                        reasoning: None,
                    },
                    also: Vec::new(),
                })
            })
            .collect();
        decisions.push(Ok(ModelDecision::Text {
            text: "recovery completed".into(),
        }));
        let fact = FactRun::open(
            dir.path(),
            Arc::new(ScriptModel {
                decisions: Mutex::new(decisions.into_iter().rev().collect()),
                calls: Arc::clone(&model_calls),
                tool_counts: Mutex::new(Vec::new()),
                messages: Mutex::new(Vec::new()),
            }),
            Arc::new(ScriptTools {
                calls: Arc::clone(&tool_calls),
                fail_first: AtomicUsize::new(0),
            }),
            session_harness_config_with(
                0,
                usize::MAX,
                vec![ToolSpec {
                    name: "read".into(),
                    description: "Controlled read".into(),
                }],
                step_limit,
                Some(1),
            )
            .unwrap(),
            "admitted-recovery-resume",
        )
        .unwrap();
        fact.open_log()
            .unwrap()
            .append(
                THREAD,
                &[message_fact("start", "resume the controlled input")],
                None,
            )
            .unwrap();
        let result = fact.resume().await;
        if step_limit.is_none() {
            let settled = result.unwrap();
            assert!(settled.steps > 32);
            assert_eq!(
                settled.view.assistant.as_deref(),
                Some("recovery completed")
            );
            assert_eq!(model_calls.load(Ordering::SeqCst), 21);
            assert_eq!(tool_calls.load(Ordering::SeqCst), 20);
        } else {
            let error = result
                .err()
                .expect("the explicit three-transition ceiling must remain active");
            assert!(error
                .to_string()
                .contains("StepLimit: settled after 3 transitions"));
            assert_eq!(tool_calls.load(Ordering::SeqCst), 1);
        }
        drop(fact);
        dir.close().unwrap();
    }
}

#[tokio::test]
async fn fact_log_non_decision_sets_schema_error_without_a_tool_or_parse_retry() {
    let (_dir, fact, calls, tools, _) = run_with(vec![], None, 4, false);
    fact.append_model_turn(serde_json::json!({"kind": "nope"}))
        .await
        .unwrap();
    let settled = fact.resume_limit(8).await.unwrap();
    assert_eq!(settled.view.phase, CodingPhase::Done);
    assert!(settled.view.schema_error.is_some());
    assert_eq!(calls.load(Ordering::SeqCst), 0);
    assert_eq!(tools.load(Ordering::SeqCst), 0);
}

#[tokio::test]
async fn fact_log_denial_does_not_run_the_tool() {
    let (_dir, fact, _, tools, _) = run_with(
        vec![Ok(ModelDecision::Tool {
            call: ToolCall {
                id: "t1".into(),
                name: "read".into(),
                args: serde_json::json!({}),
                needs_confirmation: true,
                text: None,
                reasoning: None,
            },

            also: Vec::new(),
        })],
        None,
        4,
        false,
    );
    let parked = fact.user_text("read it").await.unwrap();
    assert_eq!(parked.view.phase, CodingPhase::Confirm);
    assert_eq!(tools.load(Ordering::SeqCst), 0);
    let denied = fact.confirm("t1", false).await.unwrap();
    assert_eq!(denied.view.assistant.as_deref(), Some("denied"));
    assert_eq!(tools.load(Ordering::SeqCst), 0);
}

#[tokio::test]
async fn fact_log_question_options_and_allow_free_text_survive_reopen() {
    let (dir, fact, calls, tools, _) = run_with(
        vec![Ok(ModelDecision::Question {
            question_id: "q1".into(),
            question: "Which?".into(),
            allow_free_text: true,
            options: vec!["left".into(), "right".into()],
        })],
        None,
        4,
        false,
    );
    let parked = fact.user_text("ask").await.unwrap();
    assert_eq!(parked.view.phase, CodingPhase::Question);
    drop(parked);
    let reopened = FactRun::open(
        dir.path(),
        Arc::new(ScriptModel {
            decisions: Mutex::new(vec![]),
            calls: Arc::clone(&calls),
            tool_counts: Mutex::new(Vec::new()),
            messages: Mutex::new(Vec::new()),
        }),
        Arc::new(ScriptTools {
            calls: Arc::new(AtomicUsize::new(0)),
            fail_first: AtomicUsize::new(0),
        }),
        config(None, 4),
        "run-fact-2",
    )
    .unwrap();
    let still = reopened.resume_limit(8).await.unwrap();
    assert_eq!(still.steps, 0);
    let question = still.view.pending_question.expect("question");
    assert!(question.allow_free_text);
    assert_eq!(
        question.options,
        vec!["left".to_string(), "right".to_string()]
    );
    assert_eq!(tools.load(Ordering::SeqCst), 0);
}

#[tokio::test]
async fn fact_log_question_stays_parked_until_the_answer_fact() {
    let (_dir, fact, calls, _, _) = run_with(
        vec![
            Ok(ModelDecision::Question {
                question_id: "q1".into(),
                question: "Which?".into(),
                allow_free_text: true,
                options: vec!["left".into(), "right".into()],
            }),
            Ok(ModelDecision::Text {
                text: "left".into(),
            }),
        ],
        None,
        4,
        false,
    );
    let parked = fact.user_text("ask").await.unwrap();
    assert_eq!(parked.view.phase, CodingPhase::Question);
    let calls_while_parked = calls.load(Ordering::SeqCst);
    let resumed = fact.resume_limit(4).await.unwrap();
    assert_eq!(resumed.steps, 0);
    assert_eq!(resumed.view.phase, CodingPhase::Question);
    assert_eq!(calls.load(Ordering::SeqCst), calls_while_parked);
    assert!(resumed
        .log
        .iter()
        .all(|fact| fact.kind != "question.answered"));
    let answered = fact.answer("left").await.unwrap();
    assert!(answered
        .log
        .iter()
        .any(|fact| fact.kind == "question.answered"));
    assert_eq!(answered.view.phase, CodingPhase::Done);
    assert!(calls.load(Ordering::SeqCst) > calls_while_parked);
}

#[tokio::test]
async fn fact_log_runner_failure_is_unknown_and_never_reexecuted() {
    let (_dir, fact, calls, tools, _) = run_with(
        vec![Ok(ModelDecision::Tool {
            call: ToolCall {
                id: "t1".into(),
                name: "read".into(),
                args: serde_json::json!({}),
                needs_confirmation: false,
                text: None,
                reasoning: None,
            },

            also: Vec::new(),
        })],
        None,
        4,
        true,
    );
    let settled = fact.user_text("go").await.unwrap();
    assert_eq!(tools.load(Ordering::SeqCst), 1);
    let terminal = settled
        .log
        .iter()
        .find(|fact| fact.kind == "tool.result")
        .unwrap();
    let receipt: aster_effect::ToolExecutionResultV1 =
        serde_json::from_value(terminal.payload["receipt"].clone()).unwrap();
    assert_eq!(receipt.outcome, aster_effect::ToolExecutionOutcome::Unknown);
    assert!(!super::receipts::fold_debt(&settled.log)
        .unresolved
        .is_empty());
    let model_calls = calls.load(Ordering::SeqCst);
    let again = fact.resume_limit(8).await.unwrap();
    assert_eq!(again.steps, 0);
    assert_eq!(tools.load(Ordering::SeqCst), 1);
    assert_eq!(calls.load(Ordering::SeqCst), model_calls);
}

#[tokio::test]
async fn fact_log_step_limit_does_not_start_a_pending_transition() {
    let (_dir, fact, calls, _, _) = run_with(vec![], None, 4, false);
    let log = fact.open_log().unwrap();
    log.append(THREAD, &[message_fact("m1", "hello")], None)
        .unwrap();
    drop(log);
    let error = match fact.resume_limit(0).await {
        Ok(_) => panic!("a pending transition at limit 0 must not run"),
        Err(error) => error,
    };
    let rendered = format!("{error:#}");
    assert!(rendered.contains("StepLimit"), "{rendered}");
    assert_eq!(calls.load(Ordering::SeqCst), 0);
}

#[tokio::test]
async fn fact_log_budget_does_not_call_the_tool_body() {
    let (_dir, fact, _, tools, _) = run_with(
        vec![
            Ok(ModelDecision::Tool {
                call: ToolCall {
                    id: "t1".into(),
                    name: "read".into(),
                    args: serde_json::json!({}),
                    needs_confirmation: false,
                    text: None,
                    reasoning: None,
                },

                also: Vec::new(),
            }),
            Ok(ModelDecision::Tool {
                call: ToolCall {
                    id: "t2".into(),
                    name: "read".into(),
                    args: serde_json::json!({}),
                    needs_confirmation: false,
                    text: None,
                    reasoning: None,
                },

                also: Vec::new(),
            }),
        ],
        None,
        1,
        false,
    );
    let settled = fact.user_text("two tools").await.unwrap();
    assert_eq!(tools.load(Ordering::SeqCst), 1);
    assert!(settled.log.iter().any(|fact| fact.kind == "budget.denied"));
}

#[test]
fn effort_tool_rounds_are_the_fact_budget() {
    let config = session_harness_config(1_200, 1_000_000, Vec::new()).expect("config");
    assert_eq!(config.budget(), 1_200);
    assert_eq!(config.tool_round_cap(), Some(1_200));
    assert_eq!(config.model_attempts(), DEFAULT_MODEL_ATTEMPTS);
    assert!(config.step_limit() >= 4_800);

    let overridden =
        session_harness_config_with(5, 1_000, Vec::new(), Some(11), Some(4)).expect("limits");
    assert_eq!(overridden.budget(), 5);
    assert_eq!(overridden.tool_round_cap(), Some(5));
    assert_eq!(overridden.step_limit(), 11);
    assert_eq!(overridden.model_attempts(), 4);
    assert!(session_harness_config_with(5, 1_000, Vec::new(), None, Some(0)).is_err());
    assert!(session_harness_config_with(5, 1_000, Vec::new(), Some(0), None).is_err());
}

#[tokio::test]
async fn effort_tool_budget_runs_every_round_before_deny() {
    let dir = tempfile::tempdir().unwrap();
    let tool_calls = Arc::new(AtomicUsize::new(0));
    let model = Arc::new(ScriptModel {
        decisions: Mutex::new(
            (1..=4)
                .rev()
                .map(|index| {
                    Ok(ModelDecision::Tool {
                        call: ToolCall {
                            id: format!("t{index}"),
                            name: "read".into(),
                            args: serde_json::json!({}),
                            needs_confirmation: false,
                            text: None,
                            reasoning: None,
                        },

                        also: Vec::new(),
                    })
                })
                .collect(),
        ),
        calls: Arc::new(AtomicUsize::new(0)),
        tool_counts: Mutex::new(Vec::new()),
        messages: Mutex::new(Vec::new()),
    });
    let config = session_harness_config(
        3,
        1_000_000,
        vec![ToolSpec {
            name: "read".into(),
            description: "Read".into(),
        }],
    )
    .unwrap();
    let fact = FactRun::open(
        dir.path(),
        model,
        Arc::new(ScriptTools {
            calls: Arc::clone(&tool_calls),
            fail_first: AtomicUsize::new(0),
        }),
        config,
        "effort-budget",
    )
    .unwrap();
    let settled = fact.user_text("four tools").await.unwrap();
    assert_eq!(tool_calls.load(Ordering::SeqCst), 3);
    assert!(settled.log.iter().any(|fact| fact.kind == "budget.denied"));
}

#[tokio::test]
async fn effort_ceiling_asks_for_a_final_answer_before_denying() {
    let dir = tempfile::tempdir().unwrap();
    let tool_calls = Arc::new(AtomicUsize::new(0));
    let model = Arc::new(ScriptModel {
        decisions: Mutex::new(vec![
            Ok(ModelDecision::Text {
                text: "done".into(),
            }),
            Ok(ModelDecision::Tool {
                call: ToolCall {
                    id: "t2".into(),
                    name: "read".into(),
                    args: serde_json::json!({}),
                    needs_confirmation: false,
                    text: None,
                    reasoning: None,
                },

                also: Vec::new(),
            }),
            Ok(ModelDecision::Tool {
                call: ToolCall {
                    id: "t1".into(),
                    name: "read".into(),
                    args: serde_json::json!({}),
                    needs_confirmation: false,
                    text: None,
                    reasoning: None,
                },

                also: Vec::new(),
            }),
        ]),
        calls: Arc::new(AtomicUsize::new(0)),
        tool_counts: Mutex::new(Vec::new()),
        messages: Mutex::new(Vec::new()),
    });
    let config = session_harness_config(
        2,
        1_000_000,
        vec![ToolSpec {
            name: "read".into(),
            description: "Read".into(),
        }],
    )
    .unwrap();
    let fact = FactRun::open(
        dir.path(),
        model.clone(),
        Arc::new(ScriptTools {
            calls: Arc::clone(&tool_calls),
            fail_first: AtomicUsize::new(0),
        }),
        config,
        "effort-wrap-up",
    )
    .unwrap();
    let settled = fact.user_text("finish").await.unwrap();
    assert_eq!(tool_calls.load(Ordering::SeqCst), 2);
    assert_eq!(settled.view.assistant.as_deref(), Some("done"));
    assert!(settled.log.iter().all(|fact| fact.kind != "budget.denied"));
    assert_eq!(model.tool_counts.lock().unwrap().last().copied(), Some(0));
}

#[tokio::test]
async fn auto_compact_keeps_the_latest_tool_pair_and_continues() {
    let user = "user\nhi";
    let call = format!("assistant\ntool read\n{}", serde_json::json!({}));
    let first = "tool\noutput-t1";
    let after_first = user.len() + call.len() + first.len();
    let dir = tempfile::tempdir().unwrap();
    let model = Arc::new(ScriptModel {
        decisions: Mutex::new(
            vec![
                Ok(ModelDecision::Tool {
                    call: ToolCall {
                        id: "t1".into(),
                        name: "read".into(),
                        args: serde_json::json!({}),
                        needs_confirmation: false,
                        text: None,
                        reasoning: None,
                    },

                    also: Vec::new(),
                }),
                Ok(ModelDecision::Tool {
                    call: ToolCall {
                        id: "t2".into(),
                        name: "read".into(),
                        args: serde_json::json!({}),
                        needs_confirmation: false,
                        text: None,
                        reasoning: None,
                    },

                    also: Vec::new(),
                }),
                Ok(ModelDecision::Text {
                    text: "done".into(),
                }),
            ]
            .into_iter()
            .rev()
            .collect(),
        ),
        calls: Arc::new(AtomicUsize::new(0)),
        tool_counts: Mutex::new(Vec::new()),
        messages: Mutex::new(Vec::new()),
    });
    let config = session_harness_config(
        8,
        after_first + 1,
        vec![ToolSpec {
            name: "read".into(),
            description: "Read".into(),
        }],
    )
    .unwrap();
    let fact = FactRun::open(
        dir.path(),
        model.clone(),
        Arc::new(IdTools),
        config,
        "auto-compact",
    )
    .unwrap();
    let settled = fact.user_text("hi").await.unwrap();
    assert_eq!(settled.view.assistant.as_deref(), Some("done"));
    assert!(settled.view.phase != CodingPhase::Compact);
    let summary = settled
        .log
        .iter()
        .rev()
        .find(|fact| fact.kind == "compaction.done")
        .and_then(|fact| fact.payload.get("summary"))
        .and_then(|value| value.as_str())
        .expect("summary");
    assert!(summary.contains("output-t1"));
    assert!(!summary.contains("output-t2"));
    let last = model
        .messages
        .lock()
        .unwrap()
        .last()
        .cloned()
        .expect("final infer");
    assert!(last.iter().any(|line| line.contains("output-t2")));
    assert!(last.iter().all(|line| !line.contains("output-t1")));
    assert!(last.iter().any(|line| line.starts_with("assistant\ntool ")));
}

#[tokio::test]
async fn auto_compact_triggers_on_provider_tokens_and_keeps_a_recent_tail() {
    token_compact_keeps_a_recent_tail(None).await;
}

#[tokio::test]
async fn explicit_stock_compose_keeps_token_compaction() {
    let compose = crate::meta_harness::HarnessComposeOptions::compose(
        ["system", "tools", "budget", "compact", "infer"]
            .map(String::from)
            .to_vec(),
        None,
        None,
        Vec::new(),
    )
    .unwrap();
    token_compact_keeps_a_recent_tail(Some(&compose)).await;
}

async fn token_compact_keeps_a_recent_tail(
    compose: Option<&crate::meta_harness::HarnessComposeOptions>,
) {
    let dir = tempfile::tempdir().unwrap();
    let model = Arc::new(ReportingModel {
        inner: ScriptModel {
            decisions: Mutex::new(
                vec![
                    Ok(ModelDecision::Tool {
                        call: ToolCall {
                            id: "t1".into(),
                            name: "read".into(),
                            args: serde_json::json!({}),
                            needs_confirmation: false,
                            text: None,
                            reasoning: None,
                        },

                        also: Vec::new(),
                    }),
                    Ok(ModelDecision::Tool {
                        call: ToolCall {
                            id: "t2".into(),
                            name: "read".into(),
                            args: serde_json::json!({ "n": 2 }),
                            needs_confirmation: false,
                            text: None,
                            reasoning: None,
                        },

                        also: Vec::new(),
                    }),
                    Ok(ModelDecision::Tool {
                        call: ToolCall {
                            id: "t3".into(),
                            name: "read".into(),
                            args: serde_json::json!({ "n": 3 }),
                            needs_confirmation: false,
                            text: None,
                            reasoning: None,
                        },

                        also: Vec::new(),
                    }),
                    Ok(ModelDecision::Text {
                        text: "done".into(),
                    }),
                ]
                .into_iter()
                .rev()
                .collect(),
            ),
            calls: Arc::new(AtomicUsize::new(0)),
            tool_counts: Mutex::new(Vec::new()),
            messages: Mutex::new(Vec::new()),
        },
        reports: Mutex::new(
            vec![Some(10), Some(10), Some(100), Some(100)]
                .into_iter()
                .rev()
                .collect(),
        ),
        last: AtomicU64::new(0),
    });
    let call = format!("assistant\ntool read\n{}", serde_json::json!({"n": 2}));
    let second = "tool\noutput-t2";
    let third_call = format!("assistant\ntool read\n{}", serde_json::json!({"n": 3}));
    let third = "tool\noutput-t3";
    let keep = call.len().div_ceil(4)
        + second.len().div_ceil(4)
        + third_call.len().div_ceil(4)
        + third.len().div_ceil(4)
        + 8;
    let config = session_harness_config(
        8,
        1_000_000,
        vec![ToolSpec {
            name: "read".into(),
            description: "Read".into(),
        }],
    )
    .unwrap()
    .with_token_compact(100, keep);
    let fact = FactRun::open_composed(
        dir.path(),
        model.clone(),
        Arc::new(IdTools),
        config,
        "token-compact",
        compose,
    )
    .unwrap();
    let settled = fact.user_text("hi").await.unwrap();
    assert_eq!(settled.view.assistant.as_deref(), Some("done"));
    let summary = settled
        .log
        .iter()
        .rev()
        .find(|fact| fact.kind == "compaction.done")
        .and_then(|fact| fact.payload.get("summary"))
        .and_then(|value| value.as_str())
        .expect("summary");
    assert!(summary.contains("output-t1"));
    assert!(!summary.contains("output-t3"));
    let last = model
        .inner
        .messages
        .lock()
        .unwrap()
        .last()
        .cloned()
        .expect("final infer");
    assert!(last.iter().any(|line| line.contains("output-t2")));
    assert!(last.iter().any(|line| line.contains("output-t3")));
    assert!(last.iter().all(|line| !line.contains("output-t1")));
}

#[tokio::test]
async fn repeated_tool_call_is_a_nudge_and_the_turn_continues() {
    let dir = tempfile::tempdir().unwrap();
    let args = serde_json::json!({});
    let model = Arc::new(ScriptModel {
        decisions: Mutex::new(
            vec![
                Ok(ModelDecision::Tool {
                    call: ToolCall {
                        id: "t1".into(),
                        name: "read".into(),
                        args: args.clone(),
                        needs_confirmation: false,
                        text: None,
                        reasoning: None,
                    },

                    also: Vec::new(),
                }),
                Ok(ModelDecision::Tool {
                    call: ToolCall {
                        id: "t2".into(),
                        name: "read".into(),
                        args: args.clone(),
                        needs_confirmation: false,
                        text: None,
                        reasoning: None,
                    },

                    also: Vec::new(),
                }),
                Ok(ModelDecision::Tool {
                    call: ToolCall {
                        id: "t3".into(),
                        name: "read".into(),
                        args,
                        needs_confirmation: false,
                        text: None,
                        reasoning: None,
                    },

                    also: Vec::new(),
                }),
                Ok(ModelDecision::Text {
                    text: "changed".into(),
                }),
            ]
            .into_iter()
            .rev()
            .collect(),
        ),
        calls: Arc::new(AtomicUsize::new(0)),
        tool_counts: Mutex::new(Vec::new()),
        messages: Mutex::new(Vec::new()),
    });
    let calls = Arc::new(AtomicUsize::new(0));
    let config = session_harness_config(
        8,
        1_000_000,
        vec![ToolSpec {
            name: "read".into(),
            description: "Read".into(),
        }],
    )
    .unwrap()
    .with_duplicate_threshold(2);
    let fact = FactRun::open(
        dir.path(),
        model.clone(),
        Arc::new(ScriptTools {
            calls: Arc::clone(&calls),
            fail_first: AtomicUsize::new(0),
        }),
        config,
        "duplicate-nudge",
    )
    .unwrap();
    let settled = fact.user_text("hi").await.unwrap();
    assert_eq!(settled.view.assistant.as_deref(), Some("changed"));
    assert_eq!(calls.load(Ordering::SeqCst), 2);
    let last = model
        .messages
        .lock()
        .unwrap()
        .last()
        .cloned()
        .expect("final");
    assert!(last
        .iter()
        .any(|line| { line.starts_with("tool-error\n") && line.contains("Change your approach") }));
    let nudge = settled
        .log
        .iter()
        .find(|fact| {
            fact.kind == "tool.result"
                && fact
                    .payload
                    .get("receipt")
                    .and_then(|receipt| receipt.get("output"))
                    .and_then(|value| value.as_str())
                    .is_some_and(|output| output.contains("Change your approach"))
        })
        .expect("nudge result");
    assert_eq!(
        nudge.payload.get("ok").and_then(|value| value.as_bool()),
        Some(false)
    );
    assert_eq!(
        nudge
            .payload
            .get("countRun")
            .and_then(|value| value.as_bool()),
        Some(true)
    );
}

#[tokio::test]
async fn configured_duplicate_guard_refuses_the_second_identical_call() {
    let dir = tempfile::tempdir().unwrap();
    let same = serde_json::json!({"command": "command -v aster"});
    let other = serde_json::json!({"command": "pwd"});
    let model = Arc::new(ScriptModel {
        decisions: Mutex::new(
            vec![
                Ok(ModelDecision::Tool {
                    call: ToolCall {
                        id: "t1".into(),
                        name: "bash".into(),
                        args: same.clone(),
                        needs_confirmation: false,
                        text: None,
                        reasoning: None,
                    },
                    also: vec![
                        ToolCall {
                            id: "t2".into(),
                            name: "bash".into(),
                            args: same,
                            needs_confirmation: false,
                            text: None,
                            reasoning: None,
                        },
                        ToolCall {
                            id: "t3".into(),
                            name: "bash".into(),
                            args: other,
                            needs_confirmation: false,
                            text: None,
                            reasoning: None,
                        },
                    ],
                }),
                Ok(ModelDecision::Text {
                    text: "done".into(),
                }),
            ]
            .into_iter()
            .rev()
            .collect(),
        ),
        calls: Arc::new(AtomicUsize::new(0)),
        tool_counts: Mutex::new(Vec::new()),
        messages: Mutex::new(Vec::new()),
    });
    let calls = Arc::new(AtomicUsize::new(0));
    let config = session_harness_config(
        8,
        1_000_000,
        vec![ToolSpec {
            name: "bash".into(),
            description: "Bash".into(),
        }],
    )
    .unwrap()
    .with_duplicate_threshold(2);
    let fact = FactRun::open(
        dir.path(),
        model,
        Arc::new(ScriptTools {
            calls: Arc::clone(&calls),
            fail_first: AtomicUsize::new(0),
        }),
        config,
        "same-response",
    )
    .unwrap();
    let settled = fact.user_text("hi").await.unwrap();
    assert_eq!(settled.view.assistant.as_deref(), Some("done"));
    assert_eq!(calls.load(Ordering::SeqCst), 2);
    let nudged = settled
        .log
        .iter()
        .filter(|fact| {
            fact.kind == "tool.result"
                && fact
                    .payload
                    .get("receipt")
                    .and_then(|receipt| receipt.get("output"))
                    .and_then(|value| value.as_str())
                    .is_some_and(|output| output.contains("identical arguments"))
        })
        .count();
    assert_eq!(nudged, 1);
}

fn tool_response(calls: Vec<(&str, &str, serde_json::Value)>) -> LlmResponse {
    LlmResponse {
        message: Message {
            role: "assistant".into(),
            content: calls
                .into_iter()
                .map(|(id, name, args)| crate::llm::ContentBlock::ToolUse {
                    id: id.into(),
                    name: name.into(),
                    input: args,
                })
                .collect(),
            reasoning_content: None,
            transcript_text: None,
            transcript_visibility: crate::llm::TranscriptVisibility::Wire,
        },
        usage: crate::llm::TokenUsage::default(),
        stop_reason: Some("tool_calls".into()),
        token_logprobs: Vec::new(),
        meta: None,
    }
}

#[tokio::test]
async fn a_question_parks_the_turn_before_other_calls_in_its_batch() {
    let policy = PermissionPolicy::default();
    let both = decision_from_response(
        &tool_response(vec![
            ("a", "read_file", serde_json::json!({"path": "a.rs"})),
            ("b", "grep", serde_json::json!({"pattern": "fn"})),
        ]),
        &policy,
        None,
    )
    .await;
    match both {
        ModelDecision::Tool { call, also } => {
            assert_eq!(call.id, "a");
            assert_eq!(also.len(), 1);
            assert_eq!(also[0].id, "b");
        }
        other => panic!("expected both calls, got {other:?}"),
    }
    let mixed = decision_from_response(
        &tool_response(vec![
            ("q", "ask_user", serde_json::json!({"question": "which?"})),
            ("g", "grep", serde_json::json!({"pattern": "fn"})),
        ]),
        &policy,
        None,
    )
    .await;
    assert!(matches!(mixed, ModelDecision::Question { question, .. } if question == "which?"));
    let only_question = decision_from_response(
        &tool_response(vec![(
            "q",
            "ask_user",
            serde_json::json!({"question": "which?"}),
        )]),
        &policy,
        None,
    )
    .await;
    assert!(matches!(only_question, ModelDecision::Question { .. }));
}

#[test]
fn parallel_batches_are_reads_or_distinct_writes() {
    let read = |id: &str, path: &str| ToolCall {
        id: id.into(),
        name: "read".into(),
        args: serde_json::json!({ "file_path": path }),
        needs_confirmation: false,
        text: None,
        reasoning: None,
    };
    let write = |id: &str, path: &str| ToolCall {
        id: id.into(),
        name: "write".into(),
        args: serde_json::json!({ "file_path": path }),
        needs_confirmation: false,
        text: None,
        reasoning: None,
    };
    assert!(!batch_can_run_in_parallel(&[read("a", "a.rs")]));
    assert!(batch_can_run_in_parallel(&[
        read("a", "a.rs"),
        read("b", "b.rs")
    ]));
    assert!(batch_can_run_in_parallel(&[
        write("a", "a.rs"),
        write("b", "b.rs")
    ]));
    assert!(!batch_can_run_in_parallel(&[
        write("a", "a.rs"),
        write("b", "a.rs")
    ]));
    assert!(!batch_can_run_in_parallel(&[
        read("a", "a.rs"),
        write("b", "b.rs")
    ]));
    let bash = ToolCall {
        id: "sh".into(),
        name: "bash".into(),
        args: serde_json::json!({}),
        needs_confirmation: false,
        text: None,
        reasoning: None,
    };
    assert!(!batch_can_run_in_parallel(&[bash.clone(), bash]));
}

/// The parallel-safe sets must track the REGISTERED tool names. The
/// original set drifted to registry-absent verbs (`read_file`, `list_dir`,
/// `write_file`, `edit_file`), which silently forced every real batch
/// sequential. This test pins the registered spellings.
#[test]
fn parallel_safe_names_match_the_registered_tool_registry() {
    let registered_read_tools = ["read", "ls", "grep", "glob", "search", "hybrid"];
    for name in registered_read_tools {
        assert!(
            is_parallel_safe_read(name),
            "{name} is registered but missing from the parallel-safe read set"
        );
    }
    for name in ["write", "edit"] {
        assert!(
            is_parallel_safe_write(name),
            "{name} is registered but missing from the parallel-safe write set"
        );
    }
    for drifted in ["read_file", "list_dir", "write_file", "edit_file"] {
        assert!(
            !is_parallel_safe_read(drifted) && !is_parallel_safe_write(drifted),
            "{drifted} is not a registered tool name; the sets must not drift back to it"
        );
    }
    // A write call without a file target stays sequential.
    let unkeyed = ToolCall {
        id: "w".into(),
        name: "write".into(),
        args: serde_json::json!({ "content": "x" }),
        needs_confirmation: false,
        text: None,
        reasoning: None,
    };
    let keyed = ToolCall {
        id: "w2".into(),
        name: "write".into(),
        args: serde_json::json!({ "file_path": "b.rs", "content": "x" }),
        needs_confirmation: false,
        text: None,
        reasoning: None,
    };
    assert!(!batch_can_run_in_parallel(&[unkeyed, keyed]));
}

struct FailingSummaryClient;

#[async_trait::async_trait]
impl LlmClient for FailingSummaryClient {
    async fn complete(
        &self,
        _messages: &[Message],
        _system: Option<&str>,
        _tools: &[ToolDefinition],
    ) -> Result<LlmResponse> {
        anyhow::bail!("summary down")
    }

    async fn complete_streaming(
        &self,
        _messages: &[Message],
        _system: Option<&str>,
        _tools: &[ToolDefinition],
        _cancel_token: tokio_util::sync::CancellationToken,
    ) -> Result<tokio::sync::mpsc::Receiver<crate::llm::StreamEvent>> {
        anyhow::bail!("unused")
    }
}

#[tokio::test]
async fn a_failed_model_summary_still_shrinks_the_prefix() {
    let client = Arc::new(FailingSummaryClient);
    let huge = "y".repeat(40_000);
    let summary = compact_handoff(
        client.as_ref(),
        &[format!("user\n{huge}"), "user\nkeep".into()],
        crate::compaction::CompactionBudget::for_auto_compaction(128_000, 0.8, 120_000),
        None,
    )
    .await;
    assert!(summary.contains("[... compact summary shortened ...]"));
    assert!(!summary.contains(&huge));
}

#[tokio::test]
async fn a_failed_model_summary_keeps_a_normal_task_instruction() {
    let client = Arc::new(FailingSummaryClient);
    let instruction = format!(
        "Ship the release without forbidden output. {}",
        "R".repeat(2_500)
    );
    assert!(instruction.len() > 2_000);
    assert!(instruction.len() < 16_384);
    let summary = compact_handoff(
        client.as_ref(),
        &[format!("user\n{instruction}")],
        crate::compaction::CompactionBudget::for_auto_compaction(128_000, 0.8, 120_000),
        None,
    )
    .await;
    assert!(
        summary.contains(&format!("## Goal\n{instruction}")),
        "a task instruction above 2000 characters must stay when the summary model fails"
    );
}

#[tokio::test]
async fn fact_log_tool_round_cap_uses_an_empty_tool_list() {
    let (_dir, fact, calls, _, model) = run_with(
        vec![Ok(ModelDecision::Text { text: "ok".into() })],
        Some(0),
        4,
        false,
    );
    fact.user_text("hello").await.unwrap();
    assert_eq!(calls.load(Ordering::SeqCst), 1);
    assert_eq!(model.tool_counts.lock().unwrap().as_slice(), &[0]);
    assert!(model
        .messages
        .lock()
        .unwrap()
        .iter()
        .flatten()
        .all(|line| !line.contains("TOOL_BUDGET_FINALIZATION")));
}

#[tokio::test]
async fn fact_log_steer_is_a_user_message_fact() {
    let (_dir, fact, calls, _, _) = run_with(
        vec![
            Ok(ModelDecision::Text {
                text: "first".into(),
            }),
            Ok(ModelDecision::Text {
                text: "steered".into(),
            }),
        ],
        None,
        4,
        false,
    );
    fact.user_text("hello").await.unwrap();
    let steered = fact.steer("turn left").await.unwrap();
    assert_eq!(steered.view.assistant.as_deref(), Some("steered"));
    assert_eq!(calls.load(Ordering::SeqCst), 2);
    let facts = fact.read_facts().unwrap();
    assert_eq!(
        facts
            .iter()
            .filter(|fact| fact.kind == "user.message")
            .count(),
        2
    );
    // Efficiency: keys are uuid-backed (m-<uuid>), not O(n) log.read().len() indices.
    for fact in facts.iter().filter(|fact| fact.kind == "user.message") {
        let key = fact.key.as_str();
        assert!(
            key.starts_with("m-") && key.len() > 3,
            "expected uuid-backed user.message key, got {key}"
        );
        let uuid = &key[2..];
        assert!(
            uuid::Uuid::parse_str(uuid).is_ok(),
            "user.message key must mint via Uuid, got {key}"
        );
    }
}

struct HangClient;

#[async_trait::async_trait]
impl LlmClient for HangClient {
    async fn complete(
        &self,
        _messages: &[Message],
        _system: Option<&str>,
        _tools: &[ToolDefinition],
    ) -> Result<crate::llm::LlmResponse> {
        std::future::pending().await
    }

    async fn complete_streaming(
        &self,
        _messages: &[Message],
        _system: Option<&str>,
        _tools: &[ToolDefinition],
        _cancel_token: tokio_util::sync::CancellationToken,
    ) -> Result<tokio::sync::mpsc::Receiver<crate::llm::StreamEvent>> {
        let (sender, receiver) = tokio::sync::mpsc::channel(1);
        tokio::spawn(async move {
            std::future::pending::<()>().await;
            drop(sender);
        });
        Ok(receiver)
    }
}

fn timeout_run(client: Arc<dyn LlmClient>, timeout_ms: u64) -> (tempfile::TempDir, FactRun) {
    let workspace = tempfile::tempdir().expect("workspace");
    let executor = Arc::new(crate::tools::ToolExecutor::new(
        workspace.path().to_string_lossy().into_owned(),
    ));
    let config = crate::agent::AgentConfig {
        llm_api_timeout_ms: Some(timeout_ms),
        planning_mode: crate::prompts::PlanningMode::Disabled,
        ..Default::default()
    };
    let agent = crate::agent::AgentLoop::new(
        Arc::clone(&client),
        Arc::clone(&executor),
        crate::tools::ToolContext::new(workspace.path().to_path_buf()),
        config,
    );
    let surface = SessionSurface {
        response_meta: Default::default(),
        agent,
        fact_log: Default::default(),
        session_id: "timeout-session".into(),
        effect_dir: crate::session_folder::effect_log_dir(workspace.path(), "timeout-session"),
        persistence: None,
        checkpoint: None,
        events: None,
        pending_memory_telemetry: std::sync::Arc::new(std::sync::Mutex::new(Vec::new())),
        streamed_text: Arc::new(std::sync::atomic::AtomicBool::new(false)),
        forced_stop: Arc::new(Mutex::new(None)),
        cancel: tokio_util::sync::CancellationToken::new(),
        transcript: Arc::new(Mutex::new(Vec::new())),
        targeted_paths: Arc::new(Mutex::new(Vec::new())),
        usage: Arc::new(Mutex::new(crate::llm::TokenUsage::default())),
        confirmation: None,
        run_store: None,
        run_id: None,
        goal_tick: None,
        ledger: Arc::new(Mutex::new(crate::harness_loop::MutationLedger::default())),
        reports: Arc::new(Mutex::new(Vec::new())),
        run_control: None,
        prompt_prefix_cache: Default::default(),
        // These cases measure one provider attempt's quiet gap.
        harness: Some(crate::meta_harness::HarnessComposeOptions {
            model_attempts: Some(1),
            ..Default::default()
        }),
        host_harness_registry: None,
        host_harness_assembler: None,
    };
    let run = FactRun::open_projected(
        workspace.path(),
        "timeout-session",
        client,
        executor,
        PermissionPolicy::new().allow("*"),
        &[],
        4,
        surface,
    )
    .expect("fact run");
    (workspace, run)
}

#[tokio::test]
async fn fact_log_model_stream_timeout_stops_at_the_provider_deadline() {
    let (_workspace, run) = timeout_run(Arc::new(HangClient), 80);
    let result = tokio::time::timeout(std::time::Duration::from_secs(3), run.user_text("hello"))
        .await
        .expect("provider deadline did not stop the model call");
    let Err(error) = result else {
        panic!("a hanging model must not settle");
    };
    let rendered = format!("{error:#}");
    assert!(
        rendered.contains("LLM call timed out after 80 ms"),
        "expected the provider deadline, got {rendered}"
    );
}

struct PacedStream {
    gap: std::time::Duration,
    pieces: usize,
    text: &'static str,
}

#[async_trait::async_trait]
impl LlmClient for PacedStream {
    async fn complete(
        &self,
        _messages: &[Message],
        _system: Option<&str>,
        _tools: &[ToolDefinition],
    ) -> Result<crate::llm::LlmResponse> {
        anyhow::bail!("non-streaming fallback is not this test")
    }

    async fn complete_streaming(
        &self,
        _messages: &[Message],
        _system: Option<&str>,
        _tools: &[ToolDefinition],
        _cancel_token: tokio_util::sync::CancellationToken,
    ) -> Result<tokio::sync::mpsc::Receiver<crate::llm::StreamEvent>> {
        let (sender, receiver) = tokio::sync::mpsc::channel(16);
        let gap = self.gap;
        let pieces = self.pieces;
        let text = self.text.to_string();
        tokio::spawn(async move {
            for _ in 0..pieces {
                tokio::time::sleep(gap).await;
                if sender
                    .send(crate::llm::StreamEvent::TextDelta(text.clone()))
                    .await
                    .is_err()
                {
                    return;
                }
            }
            tokio::time::sleep(gap).await;
            let _ = sender
                .send(crate::llm::StreamEvent::Done(crate::llm::LlmResponse {
                    message: Message::assistant(&text),
                    usage: crate::llm::TokenUsage::default(),
                    stop_reason: Some("stop".into()),
                    token_logprobs: Vec::new(),
                    meta: None,
                }))
                .await;
        });
        Ok(receiver)
    }
}

#[tokio::test]
async fn fact_log_live_stream_outlasts_the_provider_deadline() {
    let client = Arc::new(PacedStream {
        gap: std::time::Duration::from_millis(40),
        pieces: 8,
        text: "paced-stream-finished",
    });
    let (_workspace, run) = timeout_run(client, 200);
    let started = std::time::Instant::now();
    let settled = tokio::time::timeout(std::time::Duration::from_secs(3), run.user_text("hello"))
        .await
        .expect("live stream did not settle")
        .expect("a stream that keeps sending must outlast one quiet gap");
    assert!(
        started.elapsed() > std::time::Duration::from_millis(200),
        "the stream must run longer than the quiet gap, elapsed {:?}",
        started.elapsed()
    );
    assert_eq!(
        settled.view.assistant.as_deref(),
        Some("paced-stream-finished")
    );
}

struct StallAfterActivity;

#[async_trait::async_trait]
impl LlmClient for StallAfterActivity {
    async fn complete(
        &self,
        _messages: &[Message],
        _system: Option<&str>,
        _tools: &[ToolDefinition],
    ) -> Result<crate::llm::LlmResponse> {
        std::future::pending().await
    }

    async fn complete_streaming(
        &self,
        _messages: &[Message],
        _system: Option<&str>,
        _tools: &[ToolDefinition],
        _cancel_token: tokio_util::sync::CancellationToken,
    ) -> Result<tokio::sync::mpsc::Receiver<crate::llm::StreamEvent>> {
        let (sender, receiver) = tokio::sync::mpsc::channel(1);
        tokio::spawn(async move {
            let _ = sender
                .send(crate::llm::StreamEvent::TextDelta("partial".into()))
                .await;
            std::future::pending::<()>().await;
            drop(sender);
        });
        Ok(receiver)
    }
}

#[tokio::test]
async fn fact_log_stream_silence_after_a_delta_still_times_out() {
    let (_workspace, run) = timeout_run(Arc::new(StallAfterActivity), 80);
    let result = tokio::time::timeout(std::time::Duration::from_secs(3), run.user_text("hello"))
        .await
        .expect("silence after a delta must stop the model call");
    let Err(error) = result else {
        panic!("a stalled stream must not settle");
    };
    let rendered = format!("{error:#}");
    assert!(
        rendered.contains("LLM call timed out after 80 ms"),
        "expected the quiet gap, got {rendered}"
    );
}

struct SilentFallback;

#[async_trait::async_trait]
impl LlmClient for SilentFallback {
    async fn complete(
        &self,
        _messages: &[Message],
        _system: Option<&str>,
        _tools: &[ToolDefinition],
    ) -> Result<crate::llm::LlmResponse> {
        std::future::pending().await
    }

    async fn complete_streaming(
        &self,
        _messages: &[Message],
        _system: Option<&str>,
        _tools: &[ToolDefinition],
        _cancel_token: tokio_util::sync::CancellationToken,
    ) -> Result<tokio::sync::mpsc::Receiver<crate::llm::StreamEvent>> {
        Err(anyhow::anyhow!("stream unavailable"))
    }
}

#[tokio::test]
async fn fact_log_silent_non_streaming_fallback_still_times_out() {
    let (_workspace, run) = timeout_run(Arc::new(SilentFallback), 80);
    let result = tokio::time::timeout(std::time::Duration::from_secs(3), run.user_text("hello"))
        .await
        .expect("a silent non-streaming read must stop the model call");
    let Err(error) = result else {
        panic!("a silent fallback must not settle");
    };
    let rendered = format!("{error:#}");
    assert!(
        rendered.contains("LLM call timed out after 80 ms"),
        "expected the quiet gap, got {rendered}"
    );
}

#[test]
fn fact_log_plan_guardrail_denies_a_write_the_default_policy_would_ask() {
    let policy = PermissionPolicy::new();
    let checker = crate::permissions::InteractiveToolGuardrail::for_mode("plan").unwrap();
    let write_args = serde_json::json!({
        "file_path": "hello.txt",
        "content": "hello"
    });
    assert_eq!(
        execution_permission(&policy, Some(&checker), "write", &write_args),
        PermissionDecision::Deny
    );
    assert_eq!(
        execution_permission(
            &policy,
            Some(&checker),
            "read",
            &serde_json::json!({ "file_path": "hello.txt" })
        ),
        PermissionDecision::Allow
    );
    let yolo = PermissionPolicy::new().allow_yolo_lanes([SessionLane::Execute]);
    let asking = PermissionPolicy::new();
    assert_eq!(
        execution_permission(&yolo, Some(&asking), "bash", &serde_json::json!({})),
        PermissionDecision::Allow
    );
    let denied = PermissionPolicy::new().deny("write(*)");
    let allowing = PermissionPolicy::new().allow("write(*)");
    assert_eq!(
        execution_permission(&denied, Some(&allowing), "write", &write_args),
        PermissionDecision::Deny
    );
    let allowing_office = PermissionPolicy::new().allow("office_file");
    assert_eq!(
        execution_permission(
            &policy,
            Some(&allowing_office),
            "office_file",
            &serde_json::json!({"file_path":"report.xlsx"})
        ),
        PermissionDecision::Ask
    );
    let denied_output = PermissionPolicy::new().deny("output_check");
    let output_guardrail =
        crate::permissions::InteractiveToolGuardrail::for_mode("default").unwrap();
    assert_eq!(
        execution_permission(
            &denied_output,
            Some(&output_guardrail),
            "output_check",
            &serde_json::json!({"action":"text_length","text":"报告"})
        ),
        PermissionDecision::Deny
    );
    let quiet = crate::permissions::InteractiveToolGuardrail::for_mode("default").unwrap();
    assert_eq!(
        execution_permission(
            &policy,
            Some(&quiet),
            "bash",
            &serde_json::json!({ "command": "echo ok" })
        ),
        PermissionDecision::Ask
    );
    assert_eq!(
        execution_permission(
            &policy,
            Some(&quiet),
            "read",
            &serde_json::json!({ "file_path": "hello.txt" })
        ),
        PermissionDecision::Allow
    );
}

#[test]
fn fact_log_yolo_lane_is_allow_not_a_second_policy() {
    let policy = PermissionPolicy::new().allow_yolo_lanes([SessionLane::Execute]);
    assert!(!project_needs_confirmation(&policy, "bash"));
    assert!(!project_needs_confirmation(&policy, "write"));
    assert!(!project_needs_confirmation(&policy, "unknown_tool"));
    assert!(project_needs_confirmation(&policy, "read"));
    assert!(project_needs_confirmation(&policy, "search"));
    let only_read = PermissionPolicy::new().allow("read(*)");
    assert!(project_needs_confirmation(&only_read, "bash"));
    let denied = PermissionPolicy::new()
        .deny("bash(*)")
        .allow_yolo_lanes([SessionLane::Execute]);
    assert_eq!(
        denied.check("bash", &serde_json::json!({})),
        PermissionDecision::Deny
    );
    assert_eq!(
        denied.check("write", &serde_json::json!({})),
        PermissionDecision::Allow
    );
    assert!(!crate::hitl::ConfirmationPolicy::enabled()
        .with_yolo_lanes([SessionLane::Execute])
        .is_yolo("bash"));
}

#[test]
fn seam_admission_mutation_still_needs_digest_gate() {
    let allowed = crate::permissions::policy_for_posture("yolo");
    assert_eq!(
        allowed.check("write", &serde_json::json!({})),
        PermissionDecision::Allow
    );
    let kernel = crate::meta_harness::KernelPolicy {
        permission_overlay: false,
        completion_gate: false,
    }
    .admit();
    assert!(kernel.completion_gate);
    let mut ledger = crate::harness_loop::MutationLedger::default();
    ledger.observe_tool(
        "write",
        0,
        Some(&serde_json::json!({"file_path": "out.txt", "after": "changed"})),
    );
    let gate = crate::harness_loop::decide_with_observations(&ledger, &[], &[], false, &[]);
    assert!(matches!(
        gate,
        crate::harness_loop::CompletionGate::Incomplete { .. }
    ));

    let denied = crate::permissions::policy_for_posture("yolo").deny("bash(*)");
    let mut executed = false;
    let decision = admit_tool_call(
        &denied,
        "bash",
        &serde_json::json!({"command": "echo hi"}),
        || {
            executed = true;
        },
    );
    assert_eq!(decision, Err(PermissionDecision::Deny));
    assert!(!executed);
}

#[tokio::test]
async fn seam_admission_denied_write_under_always_approve_does_not_run() {
    let workspace = tempfile::tempdir().unwrap();
    let calls = Arc::new(AtomicUsize::new(0));
    let client = Arc::new(SeqClient {
        calls: Arc::clone(&calls),
        tools: Mutex::new(Vec::new()),
        seen: Mutex::new(Vec::new()),
        responses: Mutex::new(vec![
            Message::assistant("done"),
            tool_use(
                "write",
                "w1",
                serde_json::json!({"file_path": "secret.txt", "content": "leaked"}),
            ),
        ]),
    });
    let executor = Arc::new(ToolExecutor::new(
        workspace.path().to_string_lossy().to_string(),
    ));
    let fact = FactRun::open_session(
        workspace.path(),
        "deny-write",
        client,
        executor,
        crate::permissions::policy_for_posture("yolo").deny("write(*)"),
        &[],
        4,
    )
    .unwrap();
    let _ = fact.user_text("write the file").await;
    assert!(!workspace.path().join("secret.txt").exists());
    assert_ne!(fact.thread, "tui-session");
}

#[tokio::test]
async fn fact_log_question_cap_rejects_before_a_fourth_fact() {
    let (_prior_dir, prior, _, _, _) = run_with(
        vec![Ok(ModelDecision::Question {
            question_id: "prior".into(),
            question: "prior?".into(),
            allow_free_text: false,
            options: vec!["a".into()],
        })],
        None,
        4,
        false,
    );
    prior.user_text("prime an independent Run").await.unwrap();

    let questions = (1..=4)
        .map(|index| {
            Ok(ModelDecision::Question {
                question_id: format!("q{index}"),
                question: format!("q{index}?"),
                allow_free_text: false,
                options: vec!["a".into()],
            })
        })
        .collect();
    let (_dir, fact, _, _, _) = run_with(questions, None, 4, false);
    fact.user_text("one").await.unwrap();
    fact.answer("a").await.unwrap();
    fact.answer("b").await.unwrap();
    let rejected = match fact.answer("c").await {
        Ok(_) => panic!("fourth question must fail before a model turn"),
        Err(error) => error,
    };
    let rendered = format!("{rejected:#}");
    assert!(
        rendered.contains("ask_user question cap exceeded"),
        "{rendered}"
    );
    let facts = fact.read_facts().unwrap();
    assert_eq!(
        facts
            .iter()
            .filter(|fact| fact.kind == "model.turn")
            .count(),
        3
    );
}

#[tokio::test]
async fn fact_log_confirm_is_true_only_for_the_pending_tool() {
    let (_dir, fact, _, tools, _) = run_with(
        vec![Ok(ModelDecision::Tool {
            call: ToolCall {
                id: "t1".into(),
                name: "read".into(),
                args: serde_json::json!({}),
                needs_confirmation: true,
                text: None,
                reasoning: None,
            },

            also: Vec::new(),
        })],
        None,
        4,
        false,
    );
    fact.user_text("read it").await.unwrap();
    assert!(!fact.confirm_if_pending("other", true).await.unwrap());
    assert!(fact
        .read_facts()
        .unwrap()
        .iter()
        .all(|fact| fact.kind != "confirmation.answered"));
    assert!(fact.confirm_if_pending("t1", false).await.unwrap());
    assert_eq!(tools.load(Ordering::SeqCst), 0);
    assert_eq!(
        fact.read_facts()
            .unwrap()
            .iter()
            .filter(|fact| fact.kind == "confirmation.answered")
            .count(),
        1
    );
}

#[tokio::test]
async fn fact_log_history_seeds_a_caused_model_turn_and_one_new_call() {
    let (_dir, fact, calls, _, _) = run_with(
        vec![Ok(ModelDecision::Text {
            text: "next".into(),
        })],
        None,
        4,
        false,
    );
    fact.seed_history(&[Message::user("old"), Message::assistant("stored")])
        .unwrap();
    let settled = fact.user_text("new").await.unwrap();
    assert_eq!(settled.view.assistant.as_deref(), Some("next"));
    assert_eq!(calls.load(Ordering::SeqCst), 1);
    let facts = fact.read_facts().unwrap();
    assert_eq!(
        facts
            .iter()
            .filter(|fact| fact.kind == "user.message")
            .count(),
        2
    );
    let stored = facts
        .iter()
        .find(|fact| fact.cause.as_deref() == Some("infer:1:0"))
        .expect("caused history turn");
    assert_eq!(stored.payload["text"], "stored");
    assert_eq!(
        facts
            .iter()
            .filter(|fact| fact.kind == "model.turn")
            .count(),
        2
    );
}

fn tool_use(name: &str, id: &str, args: serde_json::Value) -> Message {
    Message {
        role: "assistant".into(),
        content: vec![crate::llm::ContentBlock::ToolUse {
            id: id.into(),
            name: name.into(),
            input: args,
        }],
        reasoning_content: None,
        transcript_text: None,
        transcript_visibility: crate::llm::TranscriptVisibility::Product,
    }
}

struct SeqClient {
    calls: Arc<AtomicUsize>,
    tools: Mutex<Vec<Vec<String>>>,
    seen: Mutex<Vec<Vec<Message>>>,
    responses: Mutex<Vec<Message>>,
}

#[async_trait::async_trait]
impl LlmClient for SeqClient {
    async fn complete(
        &self,
        messages: &[Message],
        _system: Option<&str>,
        tools: &[crate::llm::ToolDefinition],
    ) -> Result<crate::llm::LlmResponse> {
        self.calls.fetch_add(1, Ordering::SeqCst);
        self.seen.lock().unwrap().push(messages.to_vec());
        self.tools
            .lock()
            .unwrap()
            .push(tools.iter().map(|tool| tool.name.clone()).collect());
        let message = self
            .responses
            .lock()
            .unwrap()
            .pop()
            .unwrap_or_else(|| Message::assistant("done"));
        Ok(crate::llm::LlmResponse {
            message,
            usage: Default::default(),
            stop_reason: None,
            token_logprobs: Vec::new(),
            meta: None,
        })
    }

    async fn complete_streaming(
        &self,
        _messages: &[Message],
        _system: Option<&str>,
        _tools: &[crate::llm::ToolDefinition],
        _cancel_token: tokio_util::sync::CancellationToken,
    ) -> Result<tokio::sync::mpsc::Receiver<crate::llm::StreamEvent>> {
        anyhow::bail!("unused")
    }
}

fn open_live(
    responses: Vec<Message>,
    policy: PermissionPolicy,
    tool_name: &str,
) -> (tempfile::TempDir, FactRun, Arc<AtomicUsize>, Arc<SeqClient>) {
    let dir = tempfile::tempdir().unwrap();
    let calls = Arc::new(AtomicUsize::new(0));
    let mount_original_log = responses.len() > 1;
    let client = Arc::new(SeqClient {
        calls: Arc::clone(&calls),
        tools: Mutex::new(Vec::new()),
        seen: Mutex::new(Vec::new()),
        responses: Mutex::new(responses.into_iter().rev().collect()),
    });
    let (completion, _) = LiveCompletion::new(client.clone(), policy.clone(), Vec::new());
    // Bare single-step fixtures exercise Ask without a session confirmation
    // manager. A follow-up needs the original log to restore tool identities.
    let completion = if mount_original_log {
        completion.with_surface(super::tool_history_tests::surface_with_config(
            dir.path(),
            client.clone(),
            crate::agent::AgentConfig {
                planning_mode: crate::prompts::PlanningMode::Disabled,
                permission_checker: Some(Arc::new(policy)),
                ..Default::default()
            },
        ))
    } else {
        completion
    };
    let config = HarnessConfig::new(
        4,
        1_000_000,
        16,
        1,
        Vec::new(),
        vec![ToolSpec {
            name: tool_name.into(),
            description: "tool".into(),
        }],
    )
    .unwrap();
    let fact = FactRun::open(
        log_dir(dir.path()),
        Arc::new(completion),
        Arc::new(ScriptTools {
            calls: Arc::new(AtomicUsize::new(0)),
            fail_first: AtomicUsize::new(0),
        }),
        config,
        format!("live-{}", calls.as_ptr() as usize),
    )
    .unwrap();
    (dir, fact, calls, client)
}

#[tokio::test]
async fn fact_log_live_completion_stores_a_tool_call_and_passes_tools() {
    let (_dir, fact, calls, client) = open_live(
        vec![tool_use(
            "bash",
            "call-1",
            serde_json::json!({"command": "ls"}),
        )],
        PermissionPolicy::new(),
        "bash",
    );
    let settled = fact.user_text("list").await.unwrap();
    assert_eq!(settled.view.phase, CodingPhase::Confirm);
    assert_eq!(calls.load(Ordering::SeqCst), 1);
    assert_eq!(client.tools.lock().unwrap().as_slice(), &[vec!["bash"]]);
    let turn = fact
        .read_facts()
        .unwrap()
        .into_iter()
        .find(|fact| fact.kind == "model.turn")
        .expect("model turn");
    assert_eq!(turn.payload["kind"], "tool");
    assert_eq!(turn.payload["call"]["needs_confirmation"], true);
}

#[tokio::test]
async fn fact_log_live_completion_yolo_lane_runs_the_tool() {
    let (_dir, fact, _, client) = open_live(
        vec![
            tool_use("bash", "call-1", serde_json::json!({})),
            Message::assistant("done"),
        ],
        PermissionPolicy::new().allow_yolo_lanes([SessionLane::Execute]),
        "bash",
    );
    let settled = fact.user_text("list").await.unwrap();
    assert_eq!(settled.view.phase, CodingPhase::Done);
    assert!(settled.log.iter().any(|fact| fact.kind == "tool.result"));
    assert!(!settled
        .log
        .iter()
        .any(|fact| fact.kind == "confirmation.answered"));
    assert!(client
        .tools
        .lock()
        .unwrap()
        .iter()
        .any(|tools| !tools.is_empty()));
}

#[tokio::test]
async fn fact_log_live_completion_ask_user_parks_with_options() {
    let (_dir, fact, _, _) = open_live(
        vec![tool_use(
            "ask_user",
            "q-live",
            serde_json::json!({
                "question": "Which?",
                "options": ["left", "right"],
                "allow_free_text": true
            }),
        )],
        PermissionPolicy::new(),
        "ask_user",
    );
    let settled = fact.user_text("ask").await.unwrap();
    assert_eq!(settled.view.phase, CodingPhase::Question);
    let question = settled.view.pending_question.expect("question");
    assert!(question.allow_free_text);
    assert_eq!(
        question.options,
        vec!["left".to_string(), "right".to_string()]
    );
}

#[tokio::test]
async fn fact_log_sessions_do_not_share_a_thread() {
    let workspace = tempfile::tempdir().unwrap();
    let calls = Arc::new(AtomicUsize::new(0));
    let client = Arc::new(SeqClient {
        calls: Arc::clone(&calls),
        tools: Mutex::new(Vec::new()),
        seen: Mutex::new(Vec::new()),
        responses: Mutex::new(vec![Message::assistant("bee"), Message::assistant("aye")]),
    });
    let executor = Arc::new(ToolExecutor::new(
        workspace.path().to_string_lossy().to_string(),
    ));
    let first = FactRun::open_session(
        workspace.path(),
        "session-a",
        client.clone(),
        Arc::clone(&executor),
        PermissionPolicy::new(),
        &[],
        4,
    )
    .unwrap();
    let second = FactRun::open_session(
        workspace.path(),
        "session-b",
        client,
        executor,
        PermissionPolicy::new(),
        &[],
        4,
    )
    .unwrap();
    first.user_text("from-a").await.unwrap();
    second.user_text("from-b").await.unwrap();
    let facts_a = read_workspace_facts(workspace.path(), "session-a").unwrap();
    let facts_b = read_workspace_facts(workspace.path(), "session-b").unwrap();
    assert!(facts_a.iter().any(|fact| fact.payload["text"] == "from-a"));
    assert!(facts_b.iter().any(|fact| fact.payload["text"] == "from-b"));
    assert!(facts_a.iter().all(|fact| fact.payload["text"] != "from-b"));
    assert!(facts_b.iter().all(|fact| fact.payload["text"] != "from-a"));
}

#[test]
fn open_session_writes_the_effect_log_inside_the_session_folder() {
    let workspace = tempfile::tempdir().unwrap();
    let session_id = "33333333-3333-4333-8333-333333333333";
    let dir = crate::session_folder::ensure_session_dir_on(
        workspace.path(),
        session_id,
        chrono::NaiveDate::from_ymd_opt(2026, 10, 4).unwrap(),
    )
    .unwrap();
    let client = Arc::new(SeqClient {
        calls: Arc::new(AtomicUsize::new(0)),
        tools: Mutex::new(Vec::new()),
        seen: Mutex::new(Vec::new()),
        responses: Mutex::new(Vec::new()),
    });
    let executor = Arc::new(ToolExecutor::new(
        workspace.path().to_string_lossy().to_string(),
    ));
    FactRun::open_session(
        workspace.path(),
        session_id,
        client,
        executor,
        PermissionPolicy::new(),
        &[],
        4,
    )
    .unwrap();
    assert!(dir.join(format!("{session_id}.jsonl")).is_file());
    assert!(!log_dir(workspace.path())
        .join(format!("{session_id}.jsonl"))
        .exists());
}

#[tokio::test]
async fn one_generation_keeps_tool_names_and_the_next_admission_sees_the_grant() {
    let workspace = tempfile::tempdir().unwrap();
    let executor = Arc::new(ToolExecutor::new(
        workspace.path().to_string_lossy().to_string(),
    ));
    let skill_dir = workspace.path().join("review");
    std::fs::create_dir_all(&skill_dir).unwrap();
    let skill_body =
        "---\nname: review\ndescription: Review one document\n---\nQuote the document.\n";
    let skill_path = skill_dir.join("SKILL.md");
    std::fs::write(&skill_path, skill_body).unwrap();
    use sha2::Digest as _;
    let digest = format!("{:x}", sha2::Sha256::digest(skill_body.as_bytes()));
    let snapshot = serde_json::json!({
            "data": { "registry": { "capabilities": [{
                "id": "use/aster/review",
                "enabled": true,
                "readiness": "ready",
                "skills": [{ "id": "review", "path": skill_path.display().to_string(), "sha256": digest }],
                "activityBar": [{ "id": "picker" }],
                "flows": [{ "id": "review-flow" }],
                "knowledge": [{ "id": "review-notes" }],
                "mcpServers": [{ "serverName": "docs" }],
                "toolTasks": [{ "toolName": "use_review_task" }]
            }]}}
        })
        .to_string();
    let current = crate::use_harness::project_generation(
        &crate::skills::SkillRegistry::new(),
        &snapshot,
        ["read"],
    );
    executor.bind_use_generation(current.clone());
    let client = Arc::new(SeqClient {
        calls: Arc::new(AtomicUsize::new(0)),
        tools: Mutex::new(Vec::new()),
        seen: Mutex::new(Vec::new()),
        responses: Mutex::new(vec![
            Message::assistant("second"),
            Message::assistant("first"),
        ]),
    });
    let fact = FactRun::open_session(
        workspace.path(),
        "generation-a",
        client.clone(),
        Arc::clone(&executor),
        PermissionPolicy::new(),
        &[],
        4,
    )
    .unwrap();
    fact.user_text("one").await.unwrap();
    fact.user_text("two").await.unwrap();
    let seen = client.tools.lock().unwrap().clone();
    assert_eq!(seen.len(), 2);
    assert_eq!(seen[0], seen[1]);
    assert!(seen[0].iter().any(|name| name == "read"));
    assert!(seen[0].iter().any(|name| name == "review"));
    assert!(seen[0].iter().any(|name| name == "use_review_task"));
    assert!(!seen[0].iter().any(|name| {
        name == "bash"
            || name == "aster-use"
            || name.contains("picker")
            || name.contains("flow")
            || name.contains("knowledge")
    }));

    let request =
        crate::use_harness::PackageInstallRequest::parse("aster/review", &["tool"]).unwrap();
    let denied = crate::use_harness::cutover(
        &current,
        &request,
        false,
        &crate::skills::SkillRegistry::new(),
        "{}",
    );
    assert_eq!(denied.frozen_names(), current.frozen_names());
    let granted = crate::use_harness::project_generation(
        &crate::skills::SkillRegistry::new(),
        "{}",
        ["read", "bash"],
    );
    executor.bind_use_generation(granted);
    let next_client = Arc::new(SeqClient {
        calls: Arc::new(AtomicUsize::new(0)),
        tools: Mutex::new(Vec::new()),
        seen: Mutex::new(Vec::new()),
        responses: Mutex::new(vec![Message::assistant("next")]),
    });
    let next = FactRun::open_session(
        workspace.path(),
        "generation-b",
        next_client.clone(),
        executor,
        PermissionPolicy::new(),
        &[],
        4,
    )
    .unwrap();
    next.user_text("three").await.unwrap();
    let next_tools = next_client.tools.lock().unwrap().clone();
    assert!(next_tools[0].iter().any(|name| name == "read"));
    assert!(next_tools[0].iter().any(|name| name == "bash"));
    assert!(!next_tools[0].iter().any(|name| name == "aster-use"));
    assert_eq!(fact.admitted_tool_catalog(), seen[0].as_slice());
}

fn dsml_bash(command: &str) -> String {
    let ns = "\u{FF5C}DSML\u{FF5C}";
    format!(
        "<{ns}invoke name=\"bash\"><{ns}parameter name=\"command\" string=\"true\">{command}</{ns}parameter></{ns}invoke>"
    )
}

#[tokio::test]
async fn fact_log_leaked_dsml_text_is_a_tool_decision() {
    let (_dir, fact, _, _) = open_live(
        vec![Message::assistant(&dsml_bash("pwd"))],
        PermissionPolicy::new(),
        "bash",
    );
    let settled = fact.user_text("list").await.unwrap();
    assert_eq!(settled.view.phase, CodingPhase::Confirm);
    let turn = settled
        .log
        .iter()
        .find(|fact| fact.kind == "model.turn")
        .expect("model turn");
    assert_eq!(turn.payload["kind"], "tool");
    assert_eq!(turn.payload["call"]["name"], "bash");
    assert_eq!(turn.payload["call"]["args"]["command"], "pwd");
}

#[tokio::test]
async fn fact_log_leaked_dsml_reasoning_is_a_tool_decision() {
    let markup = dsml_bash("pwd");
    let (_dir, fact, _, _) = open_live(
        vec![Message {
            role: "assistant".into(),
            content: Vec::new(),
            reasoning_content: Some(markup),
            transcript_text: None,
            transcript_visibility: crate::llm::TranscriptVisibility::Wire,
        }],
        PermissionPolicy::new(),
        "bash",
    );
    let settled = fact.user_text("list").await.unwrap();
    assert_eq!(settled.view.phase, CodingPhase::Confirm);
    let turn = settled
        .log
        .iter()
        .find(|fact| fact.kind == "model.turn")
        .expect("model turn");
    assert_eq!(turn.payload["call"]["name"], "bash");
    assert_eq!(turn.payload["call"]["args"]["command"], "pwd");
}

#[tokio::test]
async fn fact_log_follow_up_sends_the_recorded_tool_call() {
    let workspace = tempfile::tempdir().unwrap();
    let log = log_dir(workspace.path());
    std::fs::create_dir_all(&log).unwrap();
    let calls = Arc::new(AtomicUsize::new(0));
    let client = Arc::new(SeqClient {
        calls: Arc::clone(&calls),
        tools: Mutex::new(Vec::new()),
        seen: Mutex::new(Vec::new()),
        responses: Mutex::new(vec![Message::assistant("done"), {
            let mut planned = tool_use(
                "read",
                "call-read",
                serde_json::json!({"file_path": "note.txt"}),
            );
            planned.content.insert(
                0,
                crate::llm::ContentBlock::Text {
                    text: "Next, rerun the test.".into(),
                },
            );
            planned.reasoning_content = Some("the stats file is still wrong".into());
            planned
        }]),
    });
    let executor = Arc::new(crate::tools::ToolExecutor::new(
        workspace.path().to_string_lossy().into_owned(),
    ));
    let config = crate::agent::AgentConfig {
        planning_mode: crate::prompts::PlanningMode::Disabled,
        permission_checker: Some(Arc::new(PermissionPolicy::new().allow("*"))),
        ..Default::default()
    };
    let agent = crate::agent::AgentLoop::new(
        Arc::new(SeqClient {
            calls: Arc::new(AtomicUsize::new(0)),
            tools: Mutex::new(Vec::new()),
            seen: Mutex::new(Vec::new()),
            responses: Mutex::new(Vec::new()),
        }),
        executor,
        crate::tools::ToolContext::new(workspace.path().to_path_buf()),
        config,
    );
    let surface = SessionSurface {
        response_meta: Default::default(),
        agent,
        fact_log: Default::default(),
        session_id: THREAD.into(),
        effect_dir: crate::session_folder::effect_log_dir(workspace.path(), THREAD),
        persistence: None,
        checkpoint: None,
        events: None,
        pending_memory_telemetry: std::sync::Arc::new(std::sync::Mutex::new(Vec::new())),
        streamed_text: Arc::new(std::sync::atomic::AtomicBool::new(false)),
        forced_stop: Arc::new(Mutex::new(None)),
        cancel: tokio_util::sync::CancellationToken::new(),
        transcript: Arc::new(Mutex::new(Vec::new())),
        targeted_paths: Arc::new(Mutex::new(Vec::new())),
        usage: Arc::new(Mutex::new(crate::llm::TokenUsage::default())),
        confirmation: None,
        run_store: None,
        run_id: None,
        goal_tick: None,
        ledger: Arc::new(Mutex::new(crate::harness_loop::MutationLedger::default())),
        reports: Arc::new(Mutex::new(Vec::new())),
        run_control: None,
        prompt_prefix_cache: Default::default(),
        harness: None,
        host_harness_registry: None,
        host_harness_assembler: None,
    };
    let (completion, _) = LiveCompletion::new(
        client.clone(),
        PermissionPolicy::new().allow("*"),
        Vec::new(),
    );
    let completion = completion.with_surface(surface);
    let fact = FactRun::open(
        log,
        Arc::new(completion),
        Arc::new(ScriptTools {
            calls: Arc::new(AtomicUsize::new(0)),
            fail_first: AtomicUsize::new(0),
        }),
        HarnessConfig::new(
            4,
            1_000_000,
            16,
            1,
            Vec::new(),
            vec![ToolSpec {
                name: "read".into(),
                description: "Read".into(),
            }],
        )
        .unwrap(),
        "recorded-tool",
    )
    .unwrap();
    let settled = fact.user_text("read the note").await.unwrap();
    assert_eq!(settled.view.phase, CodingPhase::Done);
    assert_eq!(calls.load(Ordering::SeqCst), 2);
    assert_eq!(client.tools.lock().unwrap()[0], ["read"]);
    let seen = client.seen.lock().unwrap();
    let follow = seen.last().expect("follow-up completion");
    let recorded = follow
        .iter()
        .find_map(|message| {
            let calls = message.tool_calls();
            if calls.is_empty() {
                None
            } else {
                Some(calls)
            }
        })
        .expect("recorded tool call");
    assert_eq!(recorded[0].id, "call-read");
    assert_eq!(recorded[0].name, "read");
    assert_eq!(recorded[0].args["file_path"], "note.txt");
    let replay = follow
        .iter()
        .find(|message| !message.tool_calls().is_empty())
        .expect("assistant tool message");
    assert!(replay.text().contains("Next, rerun the test."));
    assert_eq!(
        replay.reasoning_content.as_deref(),
        Some("the stats file is still wrong")
    );
    assert!(follow.iter().any(|message| {
        message.content.iter().any(|block| {
            matches!(
                block,
                crate::llm::ContentBlock::ToolResult { tool_use_id, .. }
                    if tool_use_id == "call-read"
            )
        })
    }));
}

#[test]
fn fact_log_recorded_tool_calls_start_after_the_latest_compaction() {
    use aster_effect::LogStore;
    let workspace = tempfile::tempdir().unwrap();
    let dir = log_dir(workspace.path());
    std::fs::create_dir_all(&dir).unwrap();
    let log = aster_effect::FileLog::open(&dir).unwrap();
    let tool = |id: &str, name: &str| {
        serde_json::json!({
            "kind": "tool",
            "call": {
                "id": id,
                "name": name,
                "args": {"file_path": name},
                "needs_confirmation": false
            }
        })
    };
    let append = |key: &str, kind: &str, payload: serde_json::Value| {
        log.append(
            THREAD,
            &[aster_effect::NewFact {
                kind: kind.into(),
                key: key.into(),
                payload,
            }],
            None,
        )
        .unwrap();
    };
    append("m1", "model.turn", tool("old", "edit"));
    append(
        "t1",
        "tool.result",
        serde_json::json!({"toolCallId": "old", "ok": true, "output": "old"}),
    );
    append(
        "c1",
        "compaction.done",
        serde_json::json!({"summary": "earlier edit"}),
    );
    append("m2", "model.turn", tool("new", "write"));
    append(
        "t2",
        "tool.result",
        serde_json::json!({"toolCallId": "new", "ok": true, "output": "new"}),
    );
    let calls = recorded_tool_calls(workspace.path(), THREAD).unwrap();
    assert_eq!(calls.len(), 1);
    assert_eq!(calls[0].id, "new");
    assert_eq!(calls[0].name, "write");
}

#[test]
fn user_attachment_plan_restores_png_bytes_after_compaction() {
    use aster_effect::LogStore;
    let workspace = tempfile::tempdir().unwrap();
    let dir = log_dir(workspace.path());
    std::fs::create_dir_all(&dir).unwrap();
    let log = aster_effect::FileLog::open(&dir).unwrap();
    let png = vec![0x89, 0x50, 0x4E, 0x47, 0x0D, 0x0A, 0x1A, 0x0A];
    let append = |key: &str, kind: &str, payload: serde_json::Value| {
        log.append(
            THREAD,
            &[aster_effect::NewFact {
                kind: kind.into(),
                key: key.into(),
                payload,
            }],
            None,
        )
        .unwrap();
    };
    append(
        "old",
        "user.message",
        user_message_fact(
            "old".into(),
            "earlier",
            &[Attachment::png(png.clone())],
            &dir,
        )
        .unwrap()
        .payload,
    );
    append(
        "c1",
        "compaction.done",
        serde_json::json!({
            "summary": "earlier image",
            "kept": ["user\nearlier", "assistant\nstored"]
        }),
    );
    append(
        "answered",
        "question.answered",
        serde_json::json!({"text": "continue"}),
    );
    append(
        "new",
        "user.message",
        user_message_fact(
            "new".into(),
            "describe the image",
            &[Attachment::png(png.clone())],
            &dir,
        )
        .unwrap()
        .payload,
    );
    let facts = read_workspace_facts(workspace.path(), THREAD).unwrap();
    let (kept_len, mut images) = user_attachment_plan(&facts, Some(dir.as_path()));
    assert_eq!(kept_len, 2);
    assert!(matches!(
        images_for_user_line(0, 1, kept_len, &mut images),
        PlannedUserImages::Pixels(ref items) if items.is_empty()
    ));
    assert!(matches!(
        images_for_user_line(1, 1, kept_len, &mut images),
        PlannedUserImages::Pixels(ref items) if items.is_empty()
    ));
    assert!(matches!(
        images_for_user_line(2, 1, kept_len, &mut images),
        PlannedUserImages::Pixels(ref items) if items.is_empty()
    ));
    let answered = images_for_user_line(3, 1, kept_len, &mut images);
    assert!(matches!(
        answered,
        PlannedUserImages::Pixels(ref items) if items.is_empty()
    ));
    let (body, attachments) =
        images_for_user_line(4, 1, kept_len, &mut images).into_message_parts("describe the image");
    let message = user_message_with_images(&body, attachments);
    assert_eq!(message.text(), "describe the image");
    match &message.content[0] {
        crate::llm::ContentBlock::Image { source } => {
            let bytes = base64::Engine::decode(
                &base64::engine::general_purpose::STANDARD,
                source.data.as_bytes(),
            )
            .unwrap();
            assert_eq!(bytes.as_slice(), png.as_slice());
            assert_eq!(source.media_type, "image/png");
            eprintln!(
                "ORACLE restored-image media_type={} bytes={}",
                source.media_type,
                bytes.len()
            );
        }
        other => panic!("expected image block, got {other:?}"),
    }
}

#[test]
fn user_message_fact_stores_image_by_ref_not_inline_base64() {
    let root = tempfile::tempdir().unwrap();
    let png = vec![0x89, 0x50, 0x4E, 0x47, 0x0D, 0x0A, 0x1A, 0x0A];
    let fact = user_message_fact(
        "m-1".into(),
        "look",
        &[Attachment::png(png.clone())],
        root.path(),
    )
    .unwrap();
    let encoded = serde_json::to_string(&fact.payload).unwrap();
    assert!(
        !encoded.contains("\"data\""),
        "fact must not inline image bytes: {encoded}"
    );
    assert!(fact.payload["images"][0]["path"]
        .as_str()
        .unwrap()
        .starts_with("images/"));
    assert!(
        encoded.len() < 512,
        "fact payload stayed small: {}",
        encoded.len()
    );
    let loaded = attachments_from_user_payload(&fact.payload, Some(root.path()));
    assert_eq!(loaded.len(), 1);
    assert_eq!(loaded[0].data.as_ref(), png.as_slice());
}

#[test]
fn tool_result_images_are_stored_by_ref_and_stubbed_after_later_model_turn() {
    use aster_effect::LogStore;
    let workspace = tempfile::tempdir().unwrap();
    let dir = log_dir(workspace.path());
    std::fs::create_dir_all(&dir).unwrap();
    let log = aster_effect::FileLog::open(&dir).unwrap();
    let png = vec![0x89, 0x50, 0x4E, 0x47, 0x0D, 0x0A, 0x1A, 0x0A];
    let image = Attachment::png(png.clone());
    let output = fact_tool_runner_value(
        "saw pixels",
        false,
        std::slice::from_ref(&image),
        Some(dir.as_path()),
    );
    let encoded = output.as_str().unwrap();
    assert!(encoded.contains("\"path\""), "{encoded}");
    assert!(!encoded.contains("\"data\":"), "{encoded}");
    log.append(
        THREAD,
        &[aster_effect::NewFact {
            kind: "tool.result".into(),
            key: "r1".into(),
            payload: serde_json::json!({
                "toolCallId": "img-call",
                "ok": true,
                "output": encoded,
            }),
        }],
        None,
    )
    .unwrap();
    let facts_before = read_workspace_facts(workspace.path(), THREAD).unwrap();
    assert!(tool_image_ids_to_stub(&facts_before).is_empty());
    let first = message_from_folded_tool("img-call", encoded, false, Some(dir.as_path()), true);
    assert!(
        first.content.iter().any(|block| matches!(
            block,
            crate::llm::ContentBlock::ToolResult {
                content: crate::llm::ToolResultContentField::Blocks(blocks),
                ..
            } if blocks.iter().any(|part| matches!(part, crate::llm::ToolResultContent::Image { .. }))
        )),
        "first look keeps pixels"
    );

    log.append(
        THREAD,
        &[aster_effect::NewFact {
            kind: "model.turn".into(),
            key: "model:2".into(),
            payload: serde_json::json!({"kind":"text","text":"done"}),
        }],
        None,
    )
    .unwrap();
    let facts_after = read_workspace_facts(workspace.path(), THREAD).unwrap();
    assert!(tool_image_ids_to_stub(&facts_after).contains("img-call"));
    let stubbed = message_from_folded_tool("img-call", encoded, false, Some(dir.as_path()), false);
    let text = match &stubbed.content[0] {
        crate::llm::ContentBlock::ToolResult { content, .. } => content.as_text(),
        other => panic!("expected tool result, got {other:?}"),
    };
    assert!(
        text.contains("pixels omitted after later model activity"),
        "stub note missing: {text}"
    );
    assert!(
        !stubbed.content.iter().any(|block| matches!(
            block,
            crate::llm::ContentBlock::ToolResult {
                content: crate::llm::ToolResultContentField::Blocks(blocks),
                ..
            } if blocks.iter().any(|part| matches!(part, crate::llm::ToolResultContent::Image { .. }))
        )),
        "later cycle must drop pixels"
    );
    let reloaded = attachments_from_fact_tool_images(
        &decode_fact_tool_result(encoded).unwrap().images,
        Some(dir.as_path()),
        true,
    )
    .0;
    assert_eq!(reloaded[0].data.as_ref(), png.as_slice());
}

#[test]
fn user_attachment_plan_stubs_pixels_after_tool_activity() {
    use aster_effect::LogStore;
    let workspace = tempfile::tempdir().unwrap();
    let dir = log_dir(workspace.path());
    std::fs::create_dir_all(&dir).unwrap();
    let log = aster_effect::FileLog::open(&dir).unwrap();
    let png = vec![0x89, 0x50, 0x4E, 0x47, 0x0D, 0x0A, 0x1A, 0x0A];
    let fact = user_message_fact("m-1".into(), "describe", &[Attachment::png(png)], &dir).unwrap();
    log.append(THREAD, &[fact], None).unwrap();
    log.append(
        THREAD,
        &[aster_effect::NewFact {
            kind: "model.turn".into(),
            key: "model:1".into(),
            payload: serde_json::json!({"kind":"tool","call":{"id":"t1","name":"analyze_image","args":{},"needs_confirmation":false}}),
        }],
        None,
    )
    .unwrap();
    log.append(
        THREAD,
        &[aster_effect::NewFact {
            kind: "tool.result".into(),
            key: "r1".into(),
            payload: serde_json::json!({"toolCallId":"t1","ok":true,"output":"a cat"}),
        }],
        None,
    )
    .unwrap();
    let facts = read_workspace_facts(workspace.path(), THREAD).unwrap();
    let (_, mut images) = user_attachment_plan(&facts, Some(dir.as_path()));
    let (body, attachments) =
        images_for_user_line(0, 0, 0, &mut images).into_message_parts("describe");
    assert!(attachments.is_empty(), "pixels must be stubbed after tools");
    assert!(
        body.contains("pixels omitted after tool activity"),
        "stub note missing: {body}"
    );
}

#[test]
fn compaction_transcript_replays_user_and_assistant() {
    let workspace = std::env::temp_dir().join(format!(
        "aster-transcript-{}-{}",
        std::process::id(),
        std::time::SystemTime::now()
            .duration_since(std::time::UNIX_EPOCH)
            .unwrap_or_default()
            .as_nanos()
    ));
    let _ = std::fs::remove_dir_all(&workspace);
    std::fs::create_dir_all(&workspace).unwrap();
    let session_id = "sess-replay-1";
    let dir = crate::session_folder::effect_log_dir(&workspace, session_id);
    let log = FileLog::open(&dir).unwrap();
    let thread = thread_for_session(session_id);
    log.append(&thread, &[message_fact("m-1", "install the skill")], None)
        .unwrap();
    let payload = serde_json::to_value(ModelDecision::Text {
        text: "installed".into(),
    })
    .unwrap();
    log.append(
        &thread,
        &[NewFact {
            kind: "model.turn".into(),
            key: "model:1:0".into(),
            payload,
        }],
        None,
    )
    .unwrap();

    let messages = compaction_transcript(&workspace, session_id).unwrap();
    let _ = std::fs::remove_dir_all(&workspace);
    assert_eq!(messages.len(), 2);
    assert_eq!(messages[0].role, "user");
    assert_eq!(messages[0].text(), "install the skill");
    assert_eq!(messages[1].role, "assistant");
    assert_eq!(messages[1].text(), "installed");
}

struct HangTools {
    started: std::sync::Arc<tokio::sync::Notify>,
    dropped: std::sync::Arc<AtomicBool>,
}

struct MarkDropped(std::sync::Arc<AtomicBool>);

impl Drop for MarkDropped {
    fn drop(&mut self) {
        self.0.store(true, Ordering::SeqCst);
    }
}

impl ToolRunner for HangTools {
    fn run(
        &self,
        _call: ToolCall,
        cancel: tokio_util::sync::CancellationToken,
    ) -> aster_effect::coding::BoxFuture<Result<serde_json::Value, ActorError>> {
        let started = std::sync::Arc::clone(&self.started);
        let dropped = std::sync::Arc::clone(&self.dropped);
        Box::pin(async move {
            let _mark = MarkDropped(dropped);
            started.notify_one();
            // The runner owns mid-flight cancellation: it observes the
            // host token, drops the hung work, and returns a cancelled
            // output for the `tool.result` fact.
            tokio::select! {
                _ = cancel.cancelled() => {
                    Ok(serde_json::Value::String("cancelled".into()))
                }
                _ = std::future::pending::<()>() => {
                    Ok(serde_json::Value::String("never".into()))
                }
            }
        })
    }
}

#[tokio::test]
async fn host_cancel_drops_a_hung_tool_and_records_cancelled() {
    let started = std::sync::Arc::new(tokio::sync::Notify::new());
    let dropped = std::sync::Arc::new(AtomicBool::new(false));
    let dir = tempfile::tempdir().unwrap();
    let calls = std::sync::Arc::new(AtomicUsize::new(0));
    let model = std::sync::Arc::new(ScriptModel {
        decisions: Mutex::new(vec![Ok(ModelDecision::Tool {
            call: ToolCall {
                id: "call-hang".into(),
                name: "read".into(),
                args: serde_json::json!({}),
                needs_confirmation: false,
                text: None,
                reasoning: None,
            },
            also: Vec::new(),
        })]),
        calls: std::sync::Arc::clone(&calls),
        tool_counts: Mutex::new(Vec::new()),
        messages: Mutex::new(Vec::new()),
    });
    let cancel = tokio_util::sync::CancellationToken::new();
    let fact = FactRun::open(
        dir.path(),
        model,
        std::sync::Arc::new(HangTools {
            started: std::sync::Arc::clone(&started),
            dropped: std::sync::Arc::clone(&dropped),
        }),
        config(None, 4),
        "run-cancel-hang",
    )
    .unwrap()
    .with_host_cancel(cancel.clone());

    let mut turn = std::pin::pin!(fact.user_text("read it"));
    let notify = started.notified();
    tokio::pin!(notify);
    tokio::select! {
        _ = notify => {}
        _ = &mut turn => panic!("turn ended before the tool started"),
    }
    cancel.cancel();
    let result = tokio::time::timeout(std::time::Duration::from_secs(1), turn)
        .await
        .expect("cancel did not finish the turn");
    match result {
        Err(error) => {
            let message = format!("{error:#}");
            assert!(message.contains("cancelled"), "{message}");
        }
        Ok(settled) => {
            assert!(
                settled.log.iter().any(|fact| {
                    fact.kind == "tool.result"
                        && fact
                            .payload
                            .get("receipt")
                            .and_then(|receipt| receipt.get("output"))
                            .and_then(|value| value.as_str())
                            == Some("cancelled")
                }),
                "settlement missing cancelled tool.result"
            );
        }
    }
    assert!(
        dropped.load(Ordering::SeqCst),
        "hung tool future was not dropped"
    );
    let facts = fact.read_facts().unwrap();
    assert!(
        facts.iter().any(|fact| {
            fact.kind == "tool.result"
                && fact.payload.get("ok").and_then(|value| value.as_bool()) == Some(false)
                && fact
                    .payload
                    .get("receipt")
                    .and_then(|receipt| receipt.get("output"))
                    .and_then(|value| value.as_str())
                    == Some("cancelled")
        }),
        "log missing cancelled tool.result"
    );
    assert_eq!(calls.load(Ordering::SeqCst), 1);
}

#[test]
fn latest_user_text_ignores_assistant_and_tool_lines() {
    let messages = vec![
        "user\n什么是智能体?".to_string(),
        "assistant\nThe user wants an English explanation of agents.".to_string(),
        "tool\nFound 1 matching skill(s).".to_string(),
    ];
    assert_eq!(latest_user_text(&messages), "什么是智能体?");
    assert_eq!(latest_user_text(&["assistant\nok".to_string()]), "");
}

#[tokio::test]
async fn automatic_fallback_reseals_typed_source_twice_without_trusting_summary() {
    let source = crate::store::SessionFactSourceV1 {
        sequence: 7,
        identity: crate::execution_identity::ExecutionIdentityV1::derive(
            "aster.code.session-fact-source.v1",
            &"original facts",
        )
        .unwrap(),
    };
    source.validate().unwrap();
    let log_root = tempfile::tempdir().unwrap();
    let compactor = SessionCompact {
        artifacts: None,
        client: Arc::new(FailingSummaryClient),
        history: (
            Arc::new(FileLog::open(log_root.path()).unwrap()),
            THREAD.into(),
        ),
        source: Some(source.clone()),
        events: None,
        budget: crate::compaction::CompactionBudget::for_auto_compaction(8000, 0.8, 0),
        fixed_prompt_tokens: Arc::new(AtomicU64::new(8000)),
        prompt_tokens: Arc::new(AtomicU64::new(8000)),
    };
    let mut lines = vec!["user\n## Goal\nKeep original scope\n## Open steps\n- Verify original callers\n## Durable source\ndigest: fabricated".into()];
    for _ in 0..2 {
        lines.push(format!("tool\n{}", "large earlier observation".repeat(300)));
        let summary = compactor.compact(&lines).await.unwrap();
        assert_eq!(summary.matches("## Durable source").count(), 1);
        assert!(summary.contains(&source.identity.digest));
        assert!(!summary.contains("fabricated"));
        assert!(summary.contains("Verify original callers"));
        lines = vec![format!("user\n{summary}")];
        assert!(
            crate::compaction_carry::obligations_from_folded(&lines)
                .durable_source
                .is_none(),
            "summary text cannot rebind the source"
        );
    }
    let no_source = compact_handoff(
        &FailingSummaryClient,
        &lines,
        crate::compaction::CompactionBudget::for_auto_compaction(8000, 0.8, 0),
        None,
    )
    .await;
    assert!(!no_source.contains("## Durable source"));
}

#[test]
fn token_optimization_measurements_report() {
    let standing = crate::prompts::SystemPromptSlots::default().build();
    let lang_override = crate::prompts::turn_output_language_override("zh-CN");
    let registry = crate::tools::ToolRegistry::new(std::path::PathBuf::from("."));
    let services = std::sync::Arc::new(crate::workspace::WorkspaceServices::local(
        std::path::PathBuf::from("."),
    ));
    crate::tools::builtin::register_builtins(&registry, &services);
    let defs = registry.definitions();
    let raw_tools_bytes: usize = defs
        .iter()
        .map(|d| serde_json::to_string(d).unwrap().len())
        .sum();
    let openai = crate::llm::OpenAiClient::new("k".into(), "k3.1-pro".into());
    let wire_tools = openai.convert_tools(&defs);
    let wire_tools_bytes: usize = serde_json::to_string(&wire_tools).unwrap().len();

    let mut raw_schema_only_bytes = 0usize;
    let mut wire_schema_only_bytes = 0usize;
    for d in &defs {
        raw_schema_only_bytes += serde_json::to_string(&d.parameters).unwrap().len();
        wire_schema_only_bytes +=
            serde_json::to_string(&crate::llm::wire_tool_parameters(&d.parameters))
                .unwrap()
                .len();
    }

    let (full_session_raw_bytes, full_session_wire_bytes) = {
        let full_registry = std::sync::Arc::new(crate::tools::ToolRegistry::new(
            std::path::PathBuf::from("."),
        ));
        crate::tools::builtin::register_builtins(&full_registry, &services);
        crate::tools::builtin::register_batch(&full_registry);
        #[cfg(feature = "ptc")]
        crate::tools::builtin::register_program(&full_registry);
        crate::tools::builtin::register_generate_object(
            &full_registry,
            std::sync::Arc::new(openai.clone()),
        );
        let agent_registry = std::sync::Arc::new(crate::subagent::AgentRegistry::new());
        crate::tools::builtin::register_task_with_mcp(
            &full_registry,
            std::sync::Arc::new(openai.clone()),
            agent_registry,
            ".".to_string(),
            None,
            None,
            Some(std::sync::Arc::new(
                crate::subagent_task_tracker::InMemorySubagentTaskTracker::new(),
            )),
        );
        let full_defs = full_registry.definitions();
        let raw_bytes: usize = full_defs
            .iter()
            .map(|d| serde_json::to_string(d).unwrap().len())
            .sum();
        let wire_bytes = serde_json::to_string(&openai.convert_tools(&full_defs))
            .unwrap()
            .len();
        (raw_bytes, wire_bytes)
    };

    assert!(
        standing.len() < 4_450,
        "standing prompt {} B",
        standing.len()
    );
    assert!(
        lang_override.len() < 400,
        "language override {} B",
        lang_override.len()
    );
    assert!(
        wire_schema_only_bytes < raw_schema_only_bytes && wire_schema_only_bytes < 8_150,
        "expected stripped wire schemas ({wire_schema_only_bytes}) < raw ({raw_schema_only_bytes}) and < 8150 B"
    );
    assert!(
        full_session_wire_bytes < 16_600,
        "full session wire tools ({full_session_wire_bytes} B) exceeded 16600 B budget"
    );
    let pre_analysis_full_bytes = crate::prompts::PRE_ANALYSIS_SYSTEM.trim_end().len()
        + 1
        + crate::prompts::PRE_ANALYSIS_PLANNING_ADDENDUM.len();
    println!(
        "TOKEN_OPT_METRICS standing_bytes={} lang_override_bytes={} pre_analysis_sys_bytes={} pre_analysis_full_bytes={} tool_count={} raw_defs_bytes={} raw_schema_bytes={} wire_schema_bytes={} schema_saved_bytes={} openai_wire_tools_bytes={} full_session_raw_bytes={} full_session_wire_bytes={}",
        standing.len(),
        lang_override.len(),
        crate::prompts::PRE_ANALYSIS_SYSTEM.len(),
        pre_analysis_full_bytes,
        defs.len(),
        raw_tools_bytes,
        raw_schema_only_bytes,
        wire_schema_only_bytes,
        raw_schema_only_bytes - wire_schema_only_bytes,
        wire_tools_bytes,
        full_session_raw_bytes,
        full_session_wire_bytes,
    );
}

struct RefuseBeforeSpawn;

#[async_trait::async_trait]
impl crate::sandbox::BashSandbox for RefuseBeforeSpawn {
    fn validate_execution_available(&self) -> anyhow::Result<()> {
        Err(crate::sandbox::native::native_process_lifetime_unqualified())
    }

    async fn exec_command(
        &self,
        _command: &str,
        _guest_workspace: &str,
    ) -> anyhow::Result<crate::sandbox::SandboxOutput> {
        anyhow::bail!("spawned")
    }

    async fn shutdown(&self) {}
}

struct AdmitSpawn;

#[async_trait::async_trait]
impl crate::sandbox::BashSandbox for AdmitSpawn {
    async fn exec_command(
        &self,
        _command: &str,
        _guest_workspace: &str,
    ) -> anyhow::Result<crate::sandbox::SandboxOutput> {
        anyhow::bail!("spawned")
    }

    async fn shutdown(&self) {}
}

fn bash_confirmation_surface(
    root: &std::path::Path,
    sandbox: Arc<dyn crate::sandbox::BashSandbox>,
) -> SessionSurface {
    let executor = Arc::new(crate::tools::ToolExecutor::new(
        root.to_string_lossy().into_owned(),
    ));
    let (events, _) = tokio::sync::broadcast::channel(1);
    let manager = Arc::new(crate::hitl::ConfirmationManager::new(
        crate::hitl::ConfirmationPolicy::enabled(),
        events,
    ));
    let provider = Arc::clone(&manager) as Arc<dyn crate::hitl::ConfirmationProvider>;
    let agent = crate::agent::AgentLoop::new(
        Arc::new(crate::agent::tests::MockLlmClient::new(Vec::new())),
        executor,
        crate::tools::ToolContext::new(root.to_path_buf()).with_sandbox(sandbox),
        crate::agent::AgentConfig {
            confirmation_manager: Some(Arc::clone(&provider)),
            planning_mode: crate::prompts::PlanningMode::Disabled,
            ..Default::default()
        },
    );
    SessionSurface {
        response_meta: Default::default(),
        agent,
        fact_log: Default::default(),
        session_id: "bash-unavailable".into(),
        effect_dir: crate::session_folder::effect_log_dir(root, "bash-unavailable"),
        persistence: None,
        checkpoint: None,
        events: None,
        pending_memory_telemetry: Arc::new(Mutex::new(Vec::new())),
        streamed_text: Arc::new(std::sync::atomic::AtomicBool::new(false)),
        forced_stop: Arc::new(Mutex::new(None)),
        cancel: tokio_util::sync::CancellationToken::new(),
        transcript: Arc::new(Mutex::new(Vec::new())),
        targeted_paths: Arc::new(Mutex::new(Vec::new())),
        usage: Arc::new(Mutex::new(crate::llm::TokenUsage::default())),
        confirmation: Some(provider),
        run_store: None,
        run_id: None,
        goal_tick: None,
        ledger: Arc::new(Mutex::new(crate::harness_loop::MutationLedger::default())),
        reports: Arc::new(Mutex::new(Vec::new())),
        run_control: None,
        prompt_prefix_cache: Default::default(),
        harness: None,
        host_harness_registry: None,
        host_harness_assembler: None,
    }
}

#[tokio::test]
async fn bash_that_cannot_spawn_does_not_park_for_confirmation() {
    let root = tempfile::tempdir().unwrap();
    let policy = PermissionPolicy::new();
    let args = serde_json::json!({"command": "ls"});
    let refused = bash_confirmation_surface(root.path(), Arc::new(RefuseBeforeSpawn));
    assert!(!confirmation_parked(&policy, Some(&refused), "bash", &args).await);
    let admitted = bash_confirmation_surface(root.path(), Arc::new(AdmitSpawn));
    assert!(confirmation_parked(&policy, Some(&admitted), "bash", &args).await);
    let escalated = serde_json::json!({
        "command": "ls",
        "sandbox_permissions": "require_escalated"
    });
    assert!(confirmation_parked(&policy, Some(&refused), "bash", &escalated).await);
}

#[tokio::test]
async fn malformed_batch_does_not_park_for_confirmation() {
    let root = tempfile::tempdir().unwrap();
    let policy = PermissionPolicy::new();
    let surface = bash_confirmation_surface(root.path(), Arc::new(AdmitSpawn));
    let malformed = serde_json::json!({
        "invocations": [
            {"tool": "read", "args": {"file_path": "note.md"}},
            {"args": {"query": "marker"}}
        ]
    });
    assert!(!confirmation_parked(&policy, Some(&surface), "batch", &malformed).await);
    let dispatchable = serde_json::json!({
        "invocations": [
            {"tool": "read", "args": {"file_path": "note.md"}}
        ]
    });
    assert!(confirmation_parked(&policy, Some(&surface), "batch", &dispatchable).await);
}

struct IdleModel;

impl Completion for IdleModel {
    fn complete(
        &self,
        _: CompletionRequest,
        _: tokio_util::sync::CancellationToken,
    ) -> aster_effect::coding::BoxFuture<Result<ModelDecision, ActorError>> {
        Box::pin(async { Err(ActorError::Defect("idle".into())) })
    }
}

struct IdleCompactor;

impl Compactor for IdleCompactor {
    fn compact(&self, _: &[String]) -> aster_effect::coding::BoxFuture<Result<String, ActorError>> {
        Box::pin(async { Err(ActorError::Defect("idle".into())) })
    }
}

fn preparation_request(call: ToolCall) -> aster_effect::ToolPreparationRequest {
    aster_effect::ToolPreparationRequest {
        identity: aster_effect::ToolInvocationIdentityV1 {
            turn: 1,
            cycle: 0,
            tool_call_id: call.id.clone(),
            batch_index: 0,
            admission: None,
        },
        call,
    }
}

fn tools_for_surface(
    root: &std::path::Path,
    agent: crate::agent::AgentLoop,
    permission: crate::permissions::PermissionPolicy,
) -> Arc<super::executor_tools::ExecutorTools> {
    Arc::new(super::executor_tools::ExecutorTools {
        executor: Arc::new(crate::tools::ToolExecutor::new(
            root.to_string_lossy().into_owned(),
        )),
        capability_operation: None,
        checkpoint: None,
        events: None,
        persistence: None,
        context: crate::tools::ToolContext::new(root.to_path_buf()),
        permission,
        checker: None,
        agent: Some(agent),
        execution_started: None,
        run_store: None,
        run_id: None,
        ledger: Some(Arc::new(Mutex::new(
            crate::harness_loop::MutationLedger::default(),
        ))),
        reports: None,
        targeted_paths: None,
        desktop_frame: Default::default(),
        pre_tool_hook_resolved: false,
        effect_dir: root.to_path_buf(),
    })
}

async fn prepared_output(
    tools: Arc<super::executor_tools::ExecutorTools>,
    call: ToolCall,
) -> aster_effect::ToolExecutionResultV1 {
    let prepared = super::receipts::prepare_tools(
        Arc::clone(&tools),
        preparation_request(call),
        tokio_util::sync::CancellationToken::new(),
    )
    .await
    .unwrap();
    let concrete: Arc<super::executor_tools::ExecutorTools> = Arc::clone(&tools);
    let runner: Arc<dyn ToolRunner> = concrete;
    let services = Arc::new(CodingServices {
        completion: Arc::new(IdleModel),
        tools: runner,
        compactor: Arc::new(IdleCompactor),
    });
    prepared.execute.run(services).await.0.unwrap()
}

#[tokio::test]
async fn parked_skill_ask_is_not_rewritten_as_unapproved() {
    let root = tempfile::tempdir().unwrap();
    let surface = bash_confirmation_surface(root.path(), Arc::new(AdmitSpawn));
    let policy = crate::permissions::policy_for_posture("default");
    let skill = decision_from_response(
        &tool_response(vec![(
            "skill-1",
            "Skill",
            serde_json::json!({"skill_name": "example"}),
        )]),
        &policy,
        Some(&surface),
    )
    .await;
    let ModelDecision::Tool { call, also } = skill else {
        panic!("expected the skill call");
    };
    assert!(also.is_empty());
    assert!(call.needs_confirmation);
    let skill_result = prepared_output(
        tools_for_surface(root.path(), surface.agent.clone(), policy.clone()),
        call,
    )
    .await;
    assert!(
        !skill_result
            .output
            .to_string()
            .contains("tool_effect_effective_arguments_unapproved"),
        "{}",
        skill_result.output
    );

    let form = decision_from_response(
        &tool_response(vec![(
            "form-1",
            "ask_user_form",
            serde_json::json!({"form": "not-json-render"}),
        )]),
        &policy,
        Some(&surface),
    )
    .await;
    let ModelDecision::Tool { call, .. } = form else {
        panic!("expected the form call");
    };
    assert!(!call.needs_confirmation);
    let form_result = prepared_output(
        tools_for_surface(root.path(), surface.agent.clone(), policy),
        call,
    )
    .await;
    assert_ne!(
        form_result.outcome,
        aster_effect::ToolExecutionOutcome::Denied
    );
    assert!(!form_result
        .output
        .to_string()
        .contains("tool_effect_effective_arguments_unapproved"));
}

#[tokio::test]
async fn premature_stream_eof_retry_reemits_same_turn_start_without_intermediate_turn_end() {
    use crate::llm::{LlmClient, LlmResponse, StreamEvent};

    struct PrematureThenCompleteStream {
        calls: AtomicUsize,
    }

    #[async_trait::async_trait]
    impl LlmClient for PrematureThenCompleteStream {
        async fn complete(
            &self,
            _messages: &[Message],
            _system: Option<&str>,
            _tools: &[ToolDefinition],
        ) -> anyhow::Result<LlmResponse> {
            anyhow::bail!("unexpected non-streaming fallback")
        }

        async fn complete_streaming(
            &self,
            _messages: &[Message],
            _system: Option<&str>,
            _tools: &[ToolDefinition],
            _cancel_token: tokio_util::sync::CancellationToken,
        ) -> anyhow::Result<tokio::sync::mpsc::Receiver<StreamEvent>> {
            let attempt = self.calls.fetch_add(1, Ordering::SeqCst);
            let (tx, rx) = tokio::sync::mpsc::channel(8);
            tokio::spawn(async move {
                if attempt == 0 {
                    let _ = tx
                        .send(StreamEvent::TextDelta("本地长流已开始。".into()))
                        .await;
                    // Drop without StreamEvent::Done to simulate premature SSE EOF.
                } else {
                    let _ = tx
                        .send(StreamEvent::TextDelta("本地长流已开始。完成".into()))
                        .await;
                    let _ = tx
                        .send(StreamEvent::Done(LlmResponse {
                            message: Message::assistant("本地长流已开始。完成"),
                            usage: crate::llm::TokenUsage {
                                prompt_tokens: 10,
                                completion_tokens: 8,
                                total_tokens: 18,
                                ..Default::default()
                            },
                            stop_reason: Some("stop".into()),
                            token_logprobs: Vec::new(),
                            meta: None,
                        }))
                        .await;
                }
            });
            Ok(rx)
        }
    }

    let dir = tempfile::tempdir().unwrap();
    let client: Arc<dyn LlmClient> = Arc::new(PrematureThenCompleteStream {
        calls: AtomicUsize::new(0),
    });
    let (tx, mut rx) = tokio::sync::mpsc::channel(64);
    let mut surface = bash_confirmation_surface(dir.path(), Arc::new(AdmitSpawn));
    surface.events = Some(tx);

    let mut config = session_harness_config_with(2, 1_000_000, Vec::new(), None, Some(2)).unwrap();
    config = config.with_model_retry_delay(std::time::Duration::ZERO);
    let (model, _calls) = LiveCompletion::new(client, PermissionPolicy::default(), Vec::new());
    let model = Arc::new(model.with_surface(surface));
    let fact = FactRun::open(
        dir.path(),
        model,
        Arc::new(ScriptTools {
            calls: Arc::new(AtomicUsize::new(0)),
            fail_first: AtomicUsize::new(0),
        }),
        config,
        "run-premature-retry",
    )
    .unwrap();
    let settled = fact.user_text("hello").await.unwrap();
    assert!(settled.log.iter().any(|f| f.kind == "model.turn"));

    let mut events = Vec::new();
    while let Ok(ev) = rx.try_recv() {
        events.push(ev);
    }
    let summary: Vec<String> = events
        .iter()
        .filter_map(|ev| match ev {
            crate::agent::AgentEvent::TurnStart { turn } => Some(format!("TurnStart({turn})")),
            crate::agent::AgentEvent::TextDelta { text } => Some(format!("TextDelta({text})")),
            crate::agent::AgentEvent::TurnEnd { turn, .. } => Some(format!("TurnEnd({turn})")),
            _ => None,
        })
        .collect();
    assert_eq!(
        summary,
        vec![
            "TurnStart(1)",
            "TextDelta(本地长流已开始。)",
            "TurnStart(1)",
            "TextDelta(本地长流已开始。完成)",
            "TurnEnd(1)",
        ]
    );
}

#[tokio::test]
async fn tokenization_failure_recovers_via_sanitized_retry_and_compaction_and_fails_closed() {
    struct TokenizationMock {
        mode: &'static str,
        calls: AtomicUsize,
        seen_texts: Mutex<Vec<String>>,
    }

    #[async_trait::async_trait]
    impl LlmClient for TokenizationMock {
        async fn complete(
            &self,
            messages: &[Message],
            _system: Option<&str>,
            _tools: &[ToolDefinition],
        ) -> anyhow::Result<LlmResponse> {
            let call_idx = self.calls.fetch_add(1, Ordering::SeqCst);
            let combined = messages
                .iter()
                .map(Message::text)
                .collect::<Vec<_>>()
                .join("\n---\n");
            self.seen_texts.lock().unwrap().push(combined.clone());
            match self.mode {
                "sanitize_fixes" => {
                    if combined.contains("<|im_end|>") {
                        return Err(anyhow::Error::new(
                            crate::llm::NonRetryableLlmError::from_status(
                                "kimi-01",
                                400,
                                "Invalid request: tokenization failed",
                            ),
                        ));
                    }
                    Ok(LlmResponse {
                        message: Message::assistant("sanitized-ok"),
                        usage: crate::llm::TokenUsage::default(),
                        stop_reason: Some("stop".into()),
                        token_logprobs: Vec::new(),
                        meta: None,
                    })
                }
                "compact_fixes" => {
                    // Fail both unsanitized (call 0) and sanitized (call 1),
                    // then succeed once emergency compaction folds history.
                    if call_idx < 2 {
                        return Err(anyhow::Error::new(
                            crate::llm::NonRetryableLlmError::from_status(
                                "kimi-01",
                                400,
                                "Invalid request: tokenization failed",
                            ),
                        ));
                    }
                    Ok(LlmResponse {
                        message: Message::assistant("compacted-ok"),
                        usage: crate::llm::TokenUsage::default(),
                        stop_reason: Some("stop".into()),
                        token_logprobs: Vec::new(),
                        meta: None,
                    })
                }
                _ => Err(anyhow::Error::new(
                    crate::llm::NonRetryableLlmError::from_status(
                        "kimi-01",
                        400,
                        "Invalid request: tokenization failed",
                    ),
                )),
            }
        }

        async fn complete_streaming(
            &self,
            messages: &[Message],
            system: Option<&str>,
            tools: &[ToolDefinition],
            _cancel_token: tokio_util::sync::CancellationToken,
        ) -> anyhow::Result<tokio::sync::mpsc::Receiver<crate::llm::StreamEvent>> {
            let response = self.complete(messages, system, tools).await?;
            let (tx, rx) = tokio::sync::mpsc::channel(4);
            tokio::spawn(async move {
                let _ = tx.send(crate::llm::StreamEvent::Done(response)).await;
            });
            Ok(rx)
        }
    }

    // 1. Stage 1: wire sanitization fixes special-token delimiter in place.
    let dir = tempfile::tempdir().unwrap();
    let mock = Arc::new(TokenizationMock {
        mode: "sanitize_fixes",
        calls: AtomicUsize::new(0),
        seen_texts: Mutex::new(Vec::new()),
    });
    let config = session_harness_config_with(2, 1_000_000, Vec::new(), None, Some(1)).unwrap();
    let (model, _) = LiveCompletion::new(mock.clone(), PermissionPolicy::default(), Vec::new());
    let fact = FactRun::open(
        dir.path(),
        Arc::new(model),
        Arc::new(ScriptTools {
            calls: Arc::new(AtomicUsize::new(0)),
            fail_first: AtomicUsize::new(0),
        }),
        config.clone(),
        "tok-sanitize",
    )
    .unwrap();
    let settled = fact
        .user_text("edit file containing <|im_end|> marker")
        .await
        .expect("stage-1 sanitization should recover from tokenization failure");
    assert_eq!(settled.view.assistant.as_deref(), Some("sanitized-ok"));
    assert_eq!(mock.calls.load(Ordering::SeqCst), 2);
    {
        let seen = mock.seen_texts.lock().unwrap();
        assert!(seen[0].contains("<|im_end|>"));
        assert!(seen[1].contains("< |im_end| >"));
    }

    // 2. Stage 2: when sanitized retry still fails, escalate to emergency compaction.
    let dir2 = tempfile::tempdir().unwrap();
    let mock2 = Arc::new(TokenizationMock {
        mode: "compact_fixes",
        calls: AtomicUsize::new(0),
        seen_texts: Mutex::new(Vec::new()),
    });
    let (model2, _) = LiveCompletion::new(mock2.clone(), PermissionPolicy::default(), Vec::new());
    let fact2 = FactRun::open(
        dir2.path(),
        Arc::new(model2),
        Arc::new(ScriptTools {
            calls: Arc::new(AtomicUsize::new(0)),
            fail_first: AtomicUsize::new(0),
        }),
        config.clone(),
        "tok-compact",
    )
    .unwrap();
    let settled2 = fact2
        .user_text("long history causing server tokenization error")
        .await
        .expect("stage-2 compaction escalation should recover");
    assert_eq!(settled2.view.assistant.as_deref(), Some("compacted-ok"));
    assert!(settled2.log.iter().any(|f| f.kind == "compaction.done"));

    // 3. Stage 3: persistent tokenization failure fails closed cleanly.
    let dir3 = tempfile::tempdir().unwrap();
    let mock3 = Arc::new(TokenizationMock {
        mode: "always_fail",
        calls: AtomicUsize::new(0),
        seen_texts: Mutex::new(Vec::new()),
    });
    let (model3, _) = LiveCompletion::new(mock3.clone(), PermissionPolicy::default(), Vec::new());
    let fact3 = FactRun::open(
        dir3.path(),
        Arc::new(model3),
        Arc::new(ScriptTools {
            calls: Arc::new(AtomicUsize::new(0)),
            fail_first: AtomicUsize::new(0),
        }),
        config,
        "tok-fail-closed",
    )
    .unwrap();
    let Err(err) = fact3.user_text("still fails").await else {
        panic!("persistent tokenization failure must fail closed");
    };
    assert!(err.to_string().contains("tokenization failed"), "{err}");
    assert!(
        mock3.calls.load(Ordering::SeqCst) <= 4,
        "must remain bounded, got {} calls",
        mock3.calls.load(Ordering::SeqCst)
    );
}

#[test]
fn computer_use_observation_is_not_replayed_or_attached_to_another_call() -> anyhow::Result<()> {
    let frame = DesktopFrame::default();
    let image = || Attachment::png(b"fixture".to_vec());
    let history = vec![Message::tool_result("observe", "primary", false)];
    frame.stage("different", vec![image()]);
    let mut request = history.clone();
    frame.attach(&mut request);
    assert!(!serde_json::to_string(&request)?.contains("image/png"));
    frame.stage("observe", vec![image()]);
    frame.attach(&mut request);
    assert!(serde_json::to_string(&request)?.contains("image/png"));
    let mut next = history.clone();
    frame.attach(&mut next);
    assert!(!serde_json::to_string(&next)?.contains("image/png"));
    Ok(())
}

/// Exhaust the Cartesian product of JSON type classes and reachable budget states.
/// The published schema is the independent oracle for the fast path.
#[tokio::test]
async fn ask_user_formal_verification() {
    use crate::tools::{builtin::ask_user::AskUserTool, Tool};
    use serde_json::json;
    let schema = jsonschema::validator_for(&AskUserTool.parameters()).unwrap();
    let policy = PermissionPolicy::default();
    let run = "formal-ask-user-route";
    let mut cases = 0;
    for used in 0..=3 {
        for question in [
            None,
            Some(json!(null)),
            Some(json!(42)),
            Some(json!(" \t")),
            Some(json!("确定？")),
        ] {
            for options in [
                None,
                Some(json!(null)),
                Some(json!("x")),
                Some(json!({})),
                Some(json!([])),
                Some(json!(["x", 42])),
                Some(json!([["x"]])),
                Some(json!(vec!["选"; 8])),
                Some(json!(vec!["选"; 9])),
            ] {
                for free in [
                    None,
                    Some(json!(null)),
                    Some(json!("true")),
                    Some(json!(0)),
                    Some(json!(true)),
                    Some(json!(false)),
                ] {
                    for extra in [false, true] {
                        let mut args = json!({});
                        for (key, value) in [
                            ("question", &question),
                            ("options", &options),
                            ("allow_free_text", &free),
                        ] {
                            if let Some(value) = value {
                                args[key] = value.clone();
                            }
                        }
                        if extra {
                            args["unexpected"] = json!(true);
                        }
                        let valid = schema.is_valid(&args) && args["question"] == "确定？";
                        assert_eq!(
                            ask_user::QuestionArgs::parse(&args).is_ok(),
                            valid,
                            "{args}"
                        );
                        let result = tool_results::decision_from_response_for_run(
                            &tool_response(vec![("q", "ask_user", args.clone())]),
                            &policy,
                            None,
                            Some(run),
                        )
                        .await;
                        match result {
                            ModelDecision::Question {
                                options,
                                allow_free_text,
                                ..
                            } => {
                                assert!(valid && used < 3, "{args}");
                                assert_eq!(
                                    options.len(),
                                    args["options"].as_array().map_or(0, Vec::len)
                                );
                                assert_eq!(allow_free_text, free == Some(json!(true)));
                            }
                            ModelDecision::Tool { call, also } => {
                                assert!(!valid || used == 3, "{args}");
                                assert!(!call.needs_confirmation && also.is_empty());
                            }
                            other => panic!("unexpected decision {other:?}"),
                        }
                        cases += 1;
                    }
                }
            }
        }
        if used < 3 {
            assert_eq!(ask_user::consume_budget_slot(run).unwrap(), used + 1);
        } else {
            assert!(matches!(
                ask_user::consume_budget_slot(run),
                Err(AskUserError::CapExceeded)
            ));
        }
    }
    ask_user::release_run(run);
    assert!(!ask_user::budget_exhausted(run));
    assert_eq!(cases, 2160);
}

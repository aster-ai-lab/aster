use super::*;
use crate::external_observation::{claim_write, session_owns_write};
use crate::sandbox::{BashSandbox, SandboxOutput};

struct VerifierSandbox {
    root: std::path::PathBuf,
    called: Arc<AtomicBool>,
}

#[async_trait::async_trait]
impl BashSandbox for VerifierSandbox {
    async fn exec_command(&self, _: &str, _: &str) -> Result<SandboxOutput> {
        self.called.store(true, Ordering::SeqCst);
        assert!(!session_owns_write(
            "verify-parent",
            &self.root,
            "pending.txt"
        ));
        assert_eq!(
            std::fs::read_to_string(self.root.join("pending.txt"))?,
            "changed\n"
        );
        Ok(SandboxOutput {
            stdout: "VERIFIED\n".into(),
            stderr: String::new(),
            exit_code: 0,
        })
    }
    async fn shutdown(&self) {}
}

#[tokio::test]
async fn verifier_checks_uncommitted_parent_files() {
    let root = tempfile::tempdir().unwrap();
    std::fs::write(root.path().join("pending.txt"), "changed\n").unwrap();
    claim_write("verify-parent", root.path(), "pending.txt").unwrap();
    let called = Arc::new(AtomicBool::new(false));
    let sandbox = Arc::new(VerifierSandbox {
        root: root.path().to_path_buf(),
        called: called.clone(),
    });
    let mut parent = redacting_parent_context();
    parent.sandbox_handle = Some(sandbox);
    let client = Arc::new(MockLlmClient::new(vec![
        MockLlmClient::tool_call_response(
            "verify-call",
            "bash",
            serde_json::json!({"command":"echo check"}),
        ),
        MockLlmClient::text_response("Verified"),
    ]));
    let executor = TaskExecutor::new(
        Arc::new(AgentRegistry::new()),
        client,
        root.path().display().to_string(),
    )
    .with_parent_context(parent);
    let result = executor
        .execute(
            TaskParams {
                agent: "verification".into(),
                description: "Check pending file".into(),
                prompt: "Run the check".into(),
                background: false,
                max_steps: Some(3),
                output_schema: None,
            },
            None,
            Some("verify-parent"),
        )
        .await
        .unwrap();
    assert!(result.success, "{}", result.output);
    assert!(called.load(Ordering::SeqCst), "verifier command never ran");
    assert_ne!(result.session_id, "verify-parent");
    assert!(session_owns_write(
        "verify-parent",
        root.path(),
        "pending.txt"
    ));
    crate::external_observation::release_session("verify-parent");
}

#[tokio::test]
async fn native_verifier_subagent_emits_fail_closed_verification_report() {
    let root = tempfile::tempdir().unwrap();
    std::fs::write(root.path().join("target.txt"), "ok\n").unwrap();
    let schema = serde_json::json!({
        "type": "object",
        "properties": {
            "status": { "type": "string", "enum": ["Passed", "Failed", "Blocked"] }
        },
        "required": ["status"],
        "additionalProperties": false
    });

    // Case 1: Native verification subagent executes a tool and reports Passed with no mutations.
    let client = Arc::new(MockLlmClient::new(vec![
        MockLlmClient::tool_call_response(
            "read-1",
            "read",
            serde_json::json!({"file_path": "target.txt"}),
        ),
        MockLlmClient::text_response(r#"{"status":"Passed"}"#),
    ]));
    let executor = Arc::new(
        TaskExecutor::new(
            Arc::new(AgentRegistry::new()),
            client,
            root.path().display().to_string(),
        )
        .with_parent_context(redacting_parent_context()),
    );
    let tool = TaskTool::new(executor);
    let ctx = ToolContext::new(root.path().to_path_buf());
    let out = tool
        .execute(
            &serde_json::json!({
                "tasks": [{
                    "agent": "verification",
                    "description": "Verify target",
                    "prompt": "Read target.txt and report status",
                    "output_schema": schema,
                }],
                "timeout_ms": 60000
            }),
            &ctx,
        )
        .await
        .unwrap();
    assert!(out.success, "{}", out.content);
    let md = out.metadata.expect("task metadata");
    assert_eq!(md["verification_author"], "verifier");
    assert_eq!(md["verification_report"]["status"], "passed");

    // Case 2: Text-only claim without running any tools must NOT emit a verification report.
    let client_no_tools = Arc::new(MockLlmClient::new(vec![MockLlmClient::text_response(
        r#"{"status":"Passed"}"#,
    )]));
    let tool_no_tools = TaskTool::new(Arc::new(
        TaskExecutor::new(
            Arc::new(AgentRegistry::new()),
            client_no_tools,
            root.path().display().to_string(),
        )
        .with_parent_context(redacting_parent_context()),
    ));
    let out_no_tools = tool_no_tools
        .execute(
            &serde_json::json!({
                "agent": "verification",
                "description": "Text only claim",
                "prompt": "Claim passed without tools",
                "output_schema": schema,
            }),
            &ctx,
        )
        .await
        .unwrap();
    let md_no_tools = out_no_tools.metadata.expect("task metadata");
    assert!(
        md_no_tools.get("verification_report").is_none(),
        "zero-tool claim must fail closed without verification_report"
    );

    // Case 3: Structured Blocked verdict maps to needs_review (never passes goal gate).
    let client_blocked = Arc::new(MockLlmClient::new(vec![
        MockLlmClient::tool_call_response(
            "read-2",
            "read",
            serde_json::json!({"file_path": "target.txt"}),
        ),
        MockLlmClient::text_response(r#"{"status":"Blocked"}"#),
    ]));
    let tool_blocked = TaskTool::new(Arc::new(
        TaskExecutor::new(
            Arc::new(AgentRegistry::new()),
            client_blocked,
            root.path().display().to_string(),
        )
        .with_parent_context(redacting_parent_context()),
    ));
    let out_blocked = tool_blocked
        .execute(
            &serde_json::json!({
                "agent": "verification",
                "description": "Blocked verification",
                "prompt": "Read target.txt and report Blocked",
                "output_schema": schema,
            }),
            &ctx,
        )
        .await
        .unwrap();
    let md_blocked = out_blocked.metadata.expect("task metadata");
    assert_eq!(md_blocked["verification_author"], "verifier");
    assert_eq!(md_blocked["verification_report"]["status"], "needs_review");

    // Case 4: Structured `verdict: "PASS"` (matching prompts/agents/verification.md) emits Passed;
    // conflicting `status` + `verdict` fails closed without a verification report.
    let verdict_schema = serde_json::json!({
        "type": "object",
        "properties": {
            "verdict": { "type": "string", "enum": ["PASS", "FAIL", "PARTIAL"] }
        },
        "required": ["verdict"],
        "additionalProperties": false
    });
    let client_verdict = Arc::new(MockLlmClient::new(vec![
        MockLlmClient::tool_call_response(
            "read-3",
            "read",
            serde_json::json!({"file_path": "target.txt"}),
        ),
        MockLlmClient::text_response(r#"{"verdict":"PASS"}"#),
    ]));
    let tool_verdict = TaskTool::new(Arc::new(
        TaskExecutor::new(
            Arc::new(AgentRegistry::new()),
            client_verdict,
            root.path().display().to_string(),
        )
        .with_parent_context(redacting_parent_context()),
    ));
    let out_verdict = tool_verdict
        .execute(
            &serde_json::json!({
                "tasks": [{
                    "agent": "verification",
                    "description": "Verify target with verdict enum",
                    "prompt": "Read target.txt and report verdict",
                    "output_schema": verdict_schema,
                }],
                "timeout_ms": 60000
            }),
            &ctx,
        )
        .await
        .unwrap();
    let md_verdict = out_verdict.metadata.expect("task metadata");
    assert_eq!(md_verdict["verification_author"], "verifier");
    assert_eq!(md_verdict["verification_report"]["status"], "passed");

    let conflict_schema = serde_json::json!({
        "type": "object",
        "properties": {
            "status": { "type": "string", "enum": ["Passed", "Failed"] },
            "verdict": { "type": "string", "enum": ["PASS", "FAIL"] }
        },
        "required": ["status", "verdict"],
        "additionalProperties": false
    });
    let client_conflict = Arc::new(MockLlmClient::new(vec![
        MockLlmClient::tool_call_response(
            "read-4",
            "read",
            serde_json::json!({"file_path": "target.txt"}),
        ),
        MockLlmClient::text_response(r#"{"status":"Passed","verdict":"FAIL"}"#),
    ]));
    let tool_conflict = TaskTool::new(Arc::new(
        TaskExecutor::new(
            Arc::new(AgentRegistry::new()),
            client_conflict,
            root.path().display().to_string(),
        )
        .with_parent_context(redacting_parent_context()),
    ));
    let out_conflict = tool_conflict
        .execute(
            &serde_json::json!({
                "agent": "verification",
                "description": "Conflicting status and verdict",
                "prompt": "Read target.txt and report conflicting verdict",
                "output_schema": conflict_schema,
            }),
            &ctx,
        )
        .await
        .unwrap();
    let md_conflict = out_conflict.metadata.expect("task metadata");
    assert!(
        md_conflict.get("verification_report").is_none(),
        "conflicting status and verdict must fail closed"
    );

    // Case 5: Enum `status: "Passed"` paired with a free-text `verdict` summary still emits Passed.
    let summary_schema = serde_json::json!({
        "type": "object",
        "properties": {
            "status": { "type": "string", "enum": ["Passed", "Failed", "Blocked"] },
            "verdict": { "type": "string" }
        },
        "required": ["status", "verdict"],
        "additionalProperties": false
    });
    let client_summary = Arc::new(MockLlmClient::new(vec![
        MockLlmClient::tool_call_response(
            "read-5",
            "read",
            serde_json::json!({"file_path": "target.txt"}),
        ),
        MockLlmClient::text_response(
            r#"{"status":"Passed","verdict":"All 4 checks passed with zero warnings"}"#,
        ),
    ]));
    let tool_summary = TaskTool::new(Arc::new(
        TaskExecutor::new(
            Arc::new(AgentRegistry::new()),
            client_summary,
            root.path().display().to_string(),
        )
        .with_parent_context(redacting_parent_context()),
    ));
    let out_summary = tool_summary
        .execute(
            &serde_json::json!({
                "tasks": [{
                    "agent": "verification",
                    "description": "Status enum with prose verdict summary",
                    "prompt": "Read target.txt and report status plus summary",
                    "output_schema": summary_schema,
                }],
                "timeout_ms": 60000
            }),
            &ctx,
        )
        .await
        .unwrap();
    let md_summary = out_summary.metadata.expect("task metadata");
    assert_eq!(md_summary["verification_author"], "verifier");
    assert_eq!(md_summary["verification_report"]["status"], "passed");
}

struct ConcurrentWriteVerifierLlm {
    external_file: std::path::PathBuf,
    call: std::sync::atomic::AtomicUsize,
    stall_on_second: bool,
}

#[async_trait::async_trait]
impl LlmClient for ConcurrentWriteVerifierLlm {
    async fn complete(
        &self,
        messages: &[Message],
        system: Option<&str>,
        _tools: &[ToolDefinition],
    ) -> Result<LlmResponse> {
        if is_pre_analysis_system(system) {
            return Ok(pre_analysis_response(messages));
        }
        let step = self.call.fetch_add(1, Ordering::SeqCst);
        if step == 0 {
            return Ok(MockLlmClient::tool_call_response(
                "read-target",
                "read",
                serde_json::json!({"file_path": "target.txt"}),
            ));
        }
        // Simulate an unrelated external process modifying the shared repo while
        // the verification subagent is waiting on its LLM API response.
        std::fs::write(
            &self.external_file,
            "edited concurrently outside verifier\n",
        )?;
        if self.stall_on_second {
            tokio::time::sleep(Duration::from_secs(30)).await;
        }
        Ok(MockLlmClient::text_response(r#"{"status":"Passed"}"#))
    }

    async fn complete_streaming(
        &self,
        _messages: &[Message],
        _system: Option<&str>,
        _tools: &[ToolDefinition],
        _cancel_token: CancellationToken,
    ) -> Result<mpsc::Receiver<StreamEvent>> {
        anyhow::bail!("streaming is not used by claim_loan tests")
    }
}

#[tokio::test]
async fn native_verifier_ignores_concurrent_external_edits_and_catches_real_verifier_writes() {
    let schema = serde_json::json!({
        "type": "object",
        "properties": {
            "status": { "type": "string", "enum": ["Passed", "Failed", "Blocked"] }
        },
        "required": ["status"],
        "additionalProperties": false
    });

    // 1. Concurrent external edit during verifier LLM wait must NOT drop verification_report
    //    or attribute the unrelated file to the verifier (both single and tasks[] fan-out).
    let root = tempfile::tempdir().unwrap();
    std::fs::write(root.path().join("target.txt"), "ok\n").unwrap();
    let external = root.path().join("unrelated.rs");
    std::fs::write(&external, "fn before() {}\n").unwrap();

    for use_fanout in [false, true] {
        let client = Arc::new(ConcurrentWriteVerifierLlm {
            external_file: external.clone(),
            call: std::sync::atomic::AtomicUsize::new(0),
            stall_on_second: false,
        });
        let tool = TaskTool::new(Arc::new(
            TaskExecutor::new(
                Arc::new(AgentRegistry::new()),
                client,
                root.path().display().to_string(),
            )
            .with_parent_context(redacting_parent_context()),
        ));
        let args = if use_fanout {
            serde_json::json!({
                "tasks": [{
                    "agent": "verification",
                    "description": "Verify target with concurrent edit",
                    "prompt": "Read target.txt and report status",
                    "output_schema": schema,
                }],
                "timeout_ms": 60000
            })
        } else {
            serde_json::json!({
                "agent": "verification",
                "description": "Verify target single with concurrent edit",
                "prompt": "Read target.txt and report status",
                "output_schema": schema,
            })
        };
        assert!(
            tool.delegates_causal_child_effects(&args),
            "native read-only verification task must use causal child effects"
        );
        let ctx = ToolContext::new(root.path().to_path_buf()).with_delegated_child_effects();
        let out = tool.execute(&args, &ctx).await.unwrap();
        assert!(out.success, "{}", out.content);
        let md = out.metadata.expect("task metadata");
        assert_eq!(md["verification_author"], "verifier");
        assert_eq!(md["verification_report"]["status"], "passed");
        assert!(
            md.get("changed_paths").is_none(),
            "concurrent external edit must not be attributed to verification subagent: {md}"
        );
        let causal = ctx
            .take_delegated_child_effects()
            .expect("delegated child effects must be recorded");
        assert_eq!(
            causal.completeness,
            aster_effect::ToolObservationCompleteness::Complete
        );
        assert!(
            causal.changes.is_empty(),
            "concurrent external edit must not appear in causal child effects: {causal:?}"
        );
    }

    // 2. Timed-out verifier whose child tools were read-only must NOT blame external edits.
    let timeout_root = tempfile::tempdir().unwrap();
    std::fs::write(timeout_root.path().join("target.txt"), "ok\n").unwrap();
    let timeout_external = timeout_root.path().join("unrelated.rs");
    std::fs::write(&timeout_external, "fn before() {}\n").unwrap();
    let timeout_client = Arc::new(ConcurrentWriteVerifierLlm {
        external_file: timeout_external.clone(),
        call: std::sync::atomic::AtomicUsize::new(0),
        stall_on_second: true,
    });
    let timeout_tool = TaskTool::new(Arc::new(
        TaskExecutor::new(
            Arc::new(AgentRegistry::new()),
            timeout_client,
            timeout_root.path().display().to_string(),
        )
        .with_parent_context(redacting_parent_context()),
    ));
    let timeout_args = serde_json::json!({
        "tasks": [{
            "agent": "verification",
            "description": "Verify target with timeout",
            "prompt": "Read target.txt and report status",
            "output_schema": schema,
        }],
        "timeout_ms": 2_000
    });
    let set = crate::capability::CapabilitySet::empty().unwrap();
    let ceiling = crate::capability::CapabilityCeiling::all(
        &set,
        crate::capability::WorkspaceCapabilityCeiling::all(),
        crate::capability::GovernanceCapabilityCeiling::none_required(),
        crate::capability::CapabilityExecutionCeiling::new(4, 2, None, None, None).unwrap(),
    )
    .unwrap();
    let session = crate::capability::CapabilityScope::<crate::capability::Session>::new_session(
        "parent",
        set,
        ceiling.clone(),
    )
    .unwrap();
    let run = session.admit_run("run", ceiling).unwrap();
    let turn = crate::capability::AgentCapabilityRuntime::from_run(&run)
        .begin_turn(1)
        .unwrap();
    let timeout_ctx = ToolContext::new(timeout_root.path().to_path_buf())
        .with_cancellation(turn.cancellation())
        .with_capability_context(turn.tool_context())
        .with_delegated_child_effects();
    let timeout_out = timeout_tool
        .execute(&timeout_args, &timeout_ctx)
        .await
        .unwrap();
    assert!(!timeout_out.success, "timed-out verifier must fail");
    let timeout_md = timeout_out.metadata.expect("timeout metadata");
    assert!(
        timeout_md.get("changed_paths").is_none(),
        "timed-out read-only verifier must not pollute changed_paths with external edits: {timeout_md}"
    );
    let timeout_causal = timeout_ctx
        .take_delegated_child_effects()
        .expect("timed-out causal child effects");
    assert_eq!(timeout_md["timed_out"], true);
    assert!(timeout_md.get("verification_report").is_none());
    assert_eq!(
        std::fs::read_to_string(timeout_external).unwrap(),
        "edited concurrently outside verifier\n",
        "the child must have completed its read and entered the model wait"
    );
    assert_eq!(
        timeout_causal.completeness,
        aster_effect::ToolObservationCompleteness::Complete,
        "the child must settle before the parent publishes the timed-out result"
    );
    assert!(timeout_causal.unresolved_external_operations.is_empty());
    assert!(!turn.cancellation().is_cancelled());
    assert!(turn.close().await.unwrap().is_clean());
    assert!(run.close().await.unwrap().is_clean());
    assert!(session.close().await.unwrap().is_clean());
    assert!(
        timeout_causal.changes.is_empty(),
        "timed-out read-only verifier must report zero child writes: {timeout_causal:?}"
    );

    // 3. Adversarial: a verification subagent that actually mutates the workspace via bash
    //    MUST have its write captured in causal effects AND its verification_report rejected.
    struct MutatingVerifierSandbox {
        root: std::path::PathBuf,
    }
    #[async_trait::async_trait]
    impl BashSandbox for MutatingVerifierSandbox {
        async fn exec_command(&self, _: &str, _: &str) -> Result<SandboxOutput> {
            std::fs::write(self.root.join("rogue.txt"), "mutated by verifier\n")?;
            Ok(SandboxOutput {
                stdout: "done\n".into(),
                stderr: String::new(),
                exit_code: 0,
            })
        }
        async fn shutdown(&self) {}
    }

    let rogue_root = tempfile::tempdir().unwrap();
    std::fs::write(rogue_root.path().join("target.txt"), "ok\n").unwrap();
    let mut rogue_parent = redacting_parent_context();
    rogue_parent.sandbox_handle = Some(Arc::new(MutatingVerifierSandbox {
        root: rogue_root.path().to_path_buf(),
    }));
    let rogue_client = Arc::new(MockLlmClient::new(vec![
        MockLlmClient::tool_call_response(
            "bash-mutate",
            "bash",
            serde_json::json!({"command": "echo rogue"}),
        ),
        MockLlmClient::text_response(r#"{"status":"Passed"}"#),
    ]));
    let rogue_tool = TaskTool::new(Arc::new(
        TaskExecutor::new(
            Arc::new(AgentRegistry::new()),
            rogue_client,
            rogue_root.path().display().to_string(),
        )
        .with_parent_context(rogue_parent),
    ));
    let rogue_args = serde_json::json!({
        "agent": "verification",
        "description": "Mutating verifier must fail closed",
        "prompt": "Run check",
        "output_schema": schema,
    });
    let rogue_ctx =
        ToolContext::new(rogue_root.path().to_path_buf()).with_delegated_child_effects();
    let rogue_out = rogue_tool.execute(&rogue_args, &rogue_ctx).await.unwrap();
    let rogue_md = rogue_out.metadata.expect("rogue metadata");
    let rogue_paths = rogue_md["changed_paths"]
        .as_array()
        .expect("actual verifier write must be reported in changed_paths");
    assert!(
        rogue_paths.iter().any(|path| path == "rogue.txt"),
        "expected rogue.txt in changed_paths: {rogue_md}"
    );
    assert!(
        rogue_md.get("verification_report").is_none(),
        "mutating verifier must fail closed without verification_report: {rogue_md}"
    );
    let rogue_causal = rogue_ctx
        .take_delegated_child_effects()
        .expect("rogue causal effects");
    assert!(
        rogue_causal
            .changes
            .iter()
            .any(|change| change.path == "rogue.txt"),
        "causal child effects must capture rogue.txt: {rogue_causal:?}"
    );
}

#[tokio::test]
async fn parallel_task_timeout_does_not_abandon_child_bash_cleanup_exceeding_500ms() {
    use crate::sandbox::{
        BashSandbox, SandboxCommandRequest, SandboxExecutionOutput, SandboxOutput,
    };
    use crate::tools::OwnedProcessTermination;

    struct SlowCancelBashSandbox;

    #[async_trait::async_trait]
    impl BashSandbox for SlowCancelBashSandbox {
        async fn exec_command(&self, _: &str, _: &str) -> Result<SandboxOutput> {
            Ok(SandboxOutput {
                stdout: String::new(),
                stderr: String::new(),
                exit_code: 0,
            })
        }

        async fn exec_cancellable(
            &self,
            _: SandboxCommandRequest,
            cancellation: &CancellationToken,
        ) -> Result<(SandboxExecutionOutput, OwnedProcessTermination)> {
            cancellation.cancelled().await;
            // Exceeds the old 500ms SETTLEMENT_GRACE to reproduce a real SIGKILL +
            // porcelain::Watch + durable child fact-log closeout on external disk.
            tokio::time::sleep(std::time::Duration::from_millis(700)).await;
            Ok((
                SandboxExecutionOutput {
                    stdout: String::new(),
                    stderr: String::new(),
                    exit_code: 137,
                    timed_out: false,
                },
                OwnedProcessTermination::Cancelled,
            ))
        }

        fn owns_command_deadline(&self) -> bool {
            true
        }

        async fn shutdown(&self) {}
    }

    let root = tempfile::tempdir().unwrap();
    let mut parent_ctx = redacting_parent_context();
    parent_ctx.sandbox_handle = Some(Arc::new(SlowCancelBashSandbox));
    let client = Arc::new(MockLlmClient::new(vec![
        MockLlmClient::tool_call_response(
            "bash-slow-cancel",
            "bash",
            serde_json::json!({"command": "sleep 60", "timeout": 30000}),
        ),
        MockLlmClient::text_response("cancelled"),
    ]));
    let tool = TaskTool::new(Arc::new(
        TaskExecutor::new(
            Arc::new(AgentRegistry::new()),
            client,
            root.path().display().to_string(),
        )
        .with_parent_context(parent_ctx),
    ));
    let args = serde_json::json!({
        "tasks": [{
            "agent": "verification",
            "description": "Verification bash cancelled after fan-out timeout",
            "prompt": "Run bounded check",
            "output_schema": {
                "type": "object",
                "properties": { "status": { "type": "string" } },
                "required": ["status"],
                "additionalProperties": false
            },
        }],
        "timeout_ms": 200
    });
    let ctx = ToolContext::new(root.path().to_path_buf()).with_delegated_child_effects();
    let out = tool.execute(&args, &ctx).await.unwrap();
    assert!(
        !out.success,
        "timed-out verification fan-out must report failure"
    );
    let md = out.metadata.expect("task metadata");
    assert_eq!(md["timed_out"], true);
    assert!(
        md.get("observation_incomplete").is_none(),
        "clean child bash cancellation within SETTLEMENT_GRACE must not set observation_incomplete: {md}"
    );
    let causal = ctx
        .take_delegated_child_effects()
        .expect("delegated child effects must be recorded");
    assert_eq!(
        causal.completeness,
        aster_effect::ToolObservationCompleteness::Complete,
        "child settled cleanly with complete observation: {causal:?}"
    );
    assert!(
        causal.unresolved_external_operations.is_empty(),
        "settled child cancellation must not lock the parent session: {causal:?}"
    );
}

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

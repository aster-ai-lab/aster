use super::*;
use crate::harness_loop::{CompletionPolicy, CompletionTerminal};
use serde_json::json;

// Exercise the real non-Git watch, Bash result, receipt replay and surface
// close in one run. No host attestor or external verifier is present.
#[tokio::test]
async fn large_workspace_cleanup_and_descendant_check_close_in_one_turn() {
    let workspace = tempfile::tempdir().unwrap();
    let root = workspace.path();
    std::fs::create_dir(root.join("output")).unwrap();
    std::fs::write(root.join("output/checked"), b"kept").unwrap();
    std::fs::create_dir(root.join("inputs")).unwrap();
    for i in 0..crate::porcelain::FILE_WALK_CAP {
        std::fs::write(root.join(format!("inputs/{i}")), b"x").unwrap();
    }
    let id = "directory-verification-large";
    let agent = crate::Agent::from_config(test_config()).await.unwrap();
    let session = session_for(
        &agent,
        root,
        id,
        Arc::new(ScriptedClient {
            seen: Arc::new(std::sync::Mutex::new(Vec::new())),
            responses: std::sync::Mutex::new(vec![
                tool_response(
                    "cleanup",
                    "bash",
                    json!({"command":"touch output/temp && rm output/temp"}),
                ),
                tool_response(
                    "verify",
                    "bash",
                    json!({"command":"test -f output/checked"}),
                ),
                text_response("done"),
                text_response("[]"),
            ]),
        }),
        &crate::SessionOptions::new()
            .with_permission_policy(crate::permissions::PermissionPolicy::new().allow("*"))
            .with_completion_policy(CompletionPolicy::ContractEnforced)
            .with_auto_delegation_enabled(false)
            .with_assistant_final_response(true)
            .with_continuation(false),
    );
    let result = session
        .send("Clean temporary files and verify the output.", None)
        .await
        .unwrap();
    let facts = read_workspace_facts(root, id).unwrap();
    session.close().await;
    agent.close().await;
    let receipts: Vec<aster_effect::ToolExecutionResultV1> = facts
        .iter()
        .filter(|fact| fact.kind == "tool.result")
        .map(|fact| serde_json::from_value(fact.payload["receipt"].clone()).unwrap())
        .collect();
    assert_eq!(receipts.len(), 2);
    assert_eq!(receipts[0].effects.changes.len(), 1);
    let change = &receipts[0].effects.changes[0];
    assert_eq!(change.path, "output");
    assert!(change.before.is_none());
    assert_eq!(change.after.kind, aster_effect::ToolFileKind::Directory);
    assert!(change.after.content_digest.is_none());
    assert!(receipts[1].effects.changes.is_empty());
    let CompletionTerminal::Verified { effect_digest } = result.completion else {
        panic!("must close with a live host verification");
    };
    assert!(result.verification_reports.iter().any(|report| {
        report.subject == crate::verification::directory_checks::SUBJECT
            && report.effect_digest.as_deref() == Some(effect_digest.as_str())
    }));
}

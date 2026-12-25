#![cfg(test)]

use super::*;

#[tokio::test]
async fn assistant_delivery_receives_current_disk_attestation_instead_of_an_extra_command() {
    for open_observation in [false, true] {
        let workspace = tempfile::tempdir().unwrap();
        let agent = crate::Agent::from_config(test_config()).await.unwrap();
        let seen = Arc::new(std::sync::Mutex::new(Vec::new()));
        let mut options = crate::SessionOptions::new()
            .with_assistant_final_response(true)
            .with_completion_attestor(Arc::new(
                crate::completion_attestor::DiskContentAttestor::new(workspace.path()),
            ))
            .with_permission_policy(crate::permissions::PermissionPolicy::new().allow("write(*)"))
            .with_auto_delegation_enabled(false)
            .with_auto_compact(false)
            .with_continuation(false);
        if open_observation {
            options = options.with_external_observations(vec![
                crate::external_observation::ExternalObservationV1::new(
                    "independent-check",
                    "current-task",
                    "observation-still-open",
                    "The independent check still requires a workspace correction.",
                    crate::external_observation::RequiredAction::WorkspaceChange,
                )
                .unwrap(),
            ]);
        }
        let session = session_for(
            &agent,
            workspace.path(),
            "disk-attested-assistant-delivery",
            Arc::new(ScriptedClient {
                seen: seen.clone(),
                responses: std::sync::Mutex::new(vec![
                    tool_response(
                        "delivered-file",
                        "write",
                        serde_json::json!({
                            "file_path":"result 乙.txt", "content":"exact requested bytes"
                        }),
                    ),
                    text_response("The requested file is ready."),
                    text_response("[]"),
                ]),
            }),
            &options,
        );
        let result = session
            .send("Write the requested file and deliver the answer.", None)
            .await;
        let facts = read_workspace_facts(workspace.path(), session.session_id()).unwrap();
        session.close().await;
        agent.close().await;
        if open_observation {
            assert!(result
                .unwrap_err()
                .to_string()
                .contains("external observation"));
        } else {
            let result = result.unwrap();
            assert_eq!(result.text, "The requested file is ready.");
            assert!(matches!(
                result.completion,
                crate::harness_loop::CompletionTerminal::Verified { .. }
            ));
        }
        assert_eq!(
            std::fs::read(workspace.path().join("result 乙.txt")).unwrap(),
            b"exact requested bytes"
        );
        let requests = seen.lock().unwrap();
        let delivery = requests.iter().find(|request| request.messages.iter().any(|message|
            message.content.iter().any(|block| matches!(block,
                crate::llm::ContentBlock::ToolResult { tool_use_id, .. } if tool_use_id == "delivered-file"
            ))
        )).unwrap();
        let delivered = request_text(&delivery.messages);
        if open_observation {
            assert!(!delivered.contains("current workspace changes are verified"));
            assert!(!delivered.contains("already read back the changed files"));
        } else {
            assert!(
                delivered.contains("current workspace changes are verified"),
                "the next real model input must include the host's current attestation"
            );
            assert!(
                delivered.contains("already read back the changed files"),
                "the assistant needs to know which check the host already performed"
            );
            assert!(
                delivered.contains("Run exact commands unchanged without adding other operations")
            );
            assert!(!delivered.contains("Next step: run one `bash`"));
        }
        assert_eq!(
            facts
                .iter()
                .filter(|fact| fact.kind == "tool.result")
                .count(),
            1
        );
        assert_eq!(
            facts
                .iter()
                .any(|fact| fact.kind == "turn.complete" && fact.payload["terminal"] == "verified"),
            !open_observation
        );
    }
}

#[tokio::test]
async fn interactive_delivery_calls_the_model_after_verification_without_replaying_tools() {
    let workspace = tempfile::tempdir().unwrap();
    let sandbox = Arc::new(
        crate::tools::builtin::background::test_backend::DeterministicBackgroundSandbox::new(
            workspace.path().to_path_buf(),
            "protocol-file-exists",
            0,
            false,
        ),
    );
    let coding_prompts = Arc::new(std::sync::Mutex::new(Vec::new()));
    let client = Arc::new(VerifiedThenTextClient {
        coding_prompts: Arc::clone(&coding_prompts),
        coding_calls: AtomicUsize::new(0),
    });
    let agent = crate::Agent::from_config(test_config()).await.unwrap();
    let session = agent
        .build_session(
            workspace.path().to_string_lossy().to_string(),
            Arc::clone(&client) as Arc<dyn LlmClient>,
            &crate::SessionOptions::new()
                .with_session_id("verified-assistant-delivery")
                .with_assistant_final_response(true)
                .with_sandbox_handle(Arc::clone(&sandbox) as Arc<dyn crate::sandbox::BashSandbox>)
                .with_permission_policy(crate::permissions::PermissionPolicy::new().allow("*"))
                .with_planning_mode(crate::prompts::PlanningMode::Disabled),
        )
        .unwrap();
    let result = session
        .send("write hello.txt, verify it, then answer", None)
        .await
        .unwrap();
    assert_eq!(
        result.text, "second-turn",
        "deliver the actual assistant reply, not synthesized completed"
    );
    assert!(matches!(
        result.completion,
        crate::harness_loop::CompletionTerminal::Verified { .. }
    ));
    assert_eq!(client.coding_calls.load(Ordering::SeqCst), 3);
    assert_eq!(
        sandbox.calls(),
        1,
        "verification is not repeated to obtain the reply"
    );
    assert_eq!(
        std::fs::read_to_string(workspace.path().join("hello.txt")).unwrap(),
        "hello"
    );
    assert!(coding_prompts
        .lock()
        .unwrap()
        .last()
        .unwrap()
        .contains("hello.txt"));
    let facts = read_workspace_facts(workspace.path(), "verified-assistant-delivery").unwrap();
    assert!(facts
        .iter()
        .any(|fact| fact.kind == "turn.complete" && fact.payload["terminal"] == "verified"));
}

#[tokio::test]
async fn assistant_delivery_cannot_replace_missing_verification() {
    let workspace = tempfile::tempdir().unwrap();
    let agent = crate::Agent::from_config(test_config()).await.unwrap();
    let session = session_for(
        &agent,
        workspace.path(),
        "unverified-assistant-delivery",
        Arc::new(ScriptedClient {
            seen: Arc::new(std::sync::Mutex::new(Vec::new())),
            responses: std::sync::Mutex::new(vec![
                tool_response(
                    "write",
                    "write",
                    serde_json::json!({"file_path":"hello.txt", "content":"hello"}),
                ),
                text_response("all checked"),
            ]),
        }),
        &crate::SessionOptions::new()
            .with_assistant_final_response(true)
            .with_max_tool_rounds(3)
            .with_permission_policy(crate::permissions::PermissionPolicy::new().allow("*")),
    );
    let error = session
        .send("write hello.txt", None)
        .await
        .expect_err("text cannot verify a mutation");
    assert!(
        error.to_string().contains("no bound Passed verification"),
        "{error}"
    );
    let facts = read_workspace_facts(workspace.path(), "unverified-assistant-delivery").unwrap();
    assert!(!facts
        .iter()
        .any(|fact| fact.kind == "turn.complete" && fact.payload["terminal"] == "verified"));
}

#[tokio::test]
async fn advisory_delivery_closes_unverified_honestly_and_clears_next_turn_debt() {
    let workspace = tempfile::tempdir().unwrap();
    std::fs::write(workspace.path().join("note.txt"), "readonly\n").unwrap();
    let agent = crate::Agent::from_config(test_config()).await.unwrap();
    let seen = Arc::new(std::sync::Mutex::new(Vec::new()));
    let session = session_for(
        &agent,
        workspace.path(),
        "advisory-unverified-delivery",
        Arc::new(ScriptedClient {
            seen: Arc::clone(&seen),
            responses: std::sync::Mutex::new(vec![
                tool_response(
                    "write-1",
                    "write",
                    serde_json::json!({"file_path": "hello.txt", "content": "hello"}),
                ),
                text_response("Wrote hello.txt without running tests."),
                tool_response(
                    "read-2",
                    "read",
                    serde_json::json!({"file_path": "note.txt"}),
                ),
                text_response("Read-only audit finished."),
            ]),
        }),
        &crate::SessionOptions::new()
            .with_assistant_final_response(true)
            .with_completion_policy(crate::harness_loop::CompletionPolicy::Advisory)
            .with_max_tool_rounds(4)
            .with_auto_delegation_enabled(false)
            .with_auto_compact(false)
            .with_continuation(false)
            .with_permission_policy(crate::permissions::PermissionPolicy::new().allow("*")),
    );

    let first = session.send("write hello.txt", None).await.unwrap();
    assert_eq!(first.text, "Wrote hello.txt without running tests.");
    let effect_digest = match &first.completion {
        crate::harness_loop::CompletionTerminal::Unverified { effect_digest } => {
            assert!(!effect_digest.is_empty());
            effect_digest.clone()
        }
        other => panic!("expected honest Unverified terminal, got {other:?}"),
    };
    assert!(
        seen.lock()
            .unwrap()
            .iter()
            .all(|req| !request_text(&req.messages).contains("Next step: run one `bash`")),
        "advisory turn must not inject test -f instructions into model input"
    );

    let second = session.send("inspect note.txt", None).await.unwrap();
    assert_eq!(second.text, "Read-only audit finished.");
    assert_eq!(
        second.completion,
        crate::harness_loop::CompletionTerminal::Narrative
    );

    let facts = read_workspace_facts(workspace.path(), "advisory-unverified-delivery").unwrap();
    let completes: Vec<_> = facts
        .iter()
        .filter(|fact| fact.kind == "turn.complete")
        .collect();
    assert_eq!(
        completes.len(),
        2,
        "both turns settle cleanly: {completes:?}"
    );
    assert_eq!(completes[0].payload["terminal"], "unverified");
    assert_eq!(completes[0].payload["effect_digest"], effect_digest);
    assert_eq!(completes[1].payload["terminal"], "narrative");

    session.close().await;
    agent.close().await;
}

#[tokio::test]
async fn advisory_policy_upgrades_to_contract_enforced_when_verification_contract_declared() {
    let workspace = tempfile::tempdir().unwrap();
    let agent = crate::Agent::from_config(test_config()).await.unwrap();
    let contract =
        crate::verification::VerificationContractV1::new("unit-check", "true", ["hello.txt"])
            .unwrap();
    let session = session_for(
        &agent,
        workspace.path(),
        "advisory-with-contract",
        Arc::new(ScriptedClient {
            seen: Arc::new(std::sync::Mutex::new(Vec::new())),
            responses: std::sync::Mutex::new(vec![
                tool_response(
                    "write-1",
                    "write",
                    serde_json::json!({"file_path": "hello.txt", "content": "hello"}),
                ),
                text_response("done"),
            ]),
        }),
        &crate::SessionOptions::new()
            .with_assistant_final_response(true)
            .with_completion_policy(crate::harness_loop::CompletionPolicy::Advisory)
            .with_verification_contracts(vec![contract])
            .with_max_tool_rounds(3)
            .with_auto_delegation_enabled(false)
            .with_auto_compact(false)
            .with_continuation(false)
            .with_permission_policy(crate::permissions::PermissionPolicy::new().allow("*")),
    );

    let error = session
        .send("write hello.txt", None)
        .await
        .expect_err("declared verification contract must upgrade Advisory to ContractEnforced");
    assert!(
        error.to_string().contains("no bound Passed verification"),
        "{error}"
    );
    let facts = read_workspace_facts(workspace.path(), "advisory-with-contract").unwrap();
    assert!(
        !facts.iter().any(|fact| fact.kind == "turn.complete"),
        "unverified contract turn must not append turn.complete"
    );

    session.close().await;
    agent.close().await;
}

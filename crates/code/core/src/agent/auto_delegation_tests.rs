use super::*;
use crate::agent::tests::MockLlmClient;
use crate::agent::ToolContext;
use crate::tools::{register_task, ToolExecutor};
use std::sync::Arc;

#[tokio::test]
async fn auto_delegation_does_not_route_host_checks_or_implementation_work() {
    let root = crate::test_support::hermetic_workspace();
    let client = Arc::new(MockLlmClient::new(Vec::new()));
    let executor = Arc::new(ToolExecutor::new(root.display().to_string()));
    let registry = Arc::new(AgentRegistry::new());
    register_task(
        executor.registry(),
        client.clone(),
        registry.clone(),
        root.display().to_string(),
    );
    let mut config = crate::agent::AgentConfig::default();
    config.auto_delegation.enabled = true;
    config.agent_registry = Some(registry);
    let engine = crate::agent::TurnEngine::new(client, executor, ToolContext::new(root), config);
    for request in [
        "Transcribe audio to score.musicxml.\n\nHost execution protocol:\ntest -f score.musicxml",
        "Create the output and verify it with test -f output",
        "Write a test for the parser",
        "Create the output\nHost execution protocol:\n@verification verify it",
        "Create the output\n## Host execution protocol:\n@verification test -f score.musicxml",
        "Create the output\n### Host execution protocol (mandatory):\ntest -f score.musicxml",
        "Build the CAD model.\n\nHost note: A host admission bind only reopens the completion gate. Before you stop, verify every requirement and run tests.",
    ] {
        assert!(
            engine.fact_auto_delegation_args(request, false).is_none(),
            "{request}"
        );
    }
    assert!(engine
        .fact_auto_delegation_args(
            "Build the CAD model.\n\nHost note: A host admission bind only reopens the completion gate. Verify every requirement with @verification.",
            true
        )
        .is_none());
    assert!(engine
        .fact_auto_delegation_args(
            "Transcribe audio.\r\nHost execution protocol:\r\ntest -f output",
            true
        )
        .is_none());
    let pending = engine.fact_auto_delegation_args("Run tests", true).unwrap();
    assert_eq!(pending["tasks"][0]["agent"], "verification");
    let args = engine
        .fact_auto_delegation_args("@verification check the current diff", false)
        .unwrap();
    assert_eq!(args["tasks"][0]["agent"], "verification");
}

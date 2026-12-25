use super::*;
use crate::hooks::PreToolUseEvent;

#[tokio::test]
async fn command_hook_deadline_covers_descendant_pipes_and_stops_late_work() {
    let workspace = tempfile::tempdir().unwrap();
    let hooks = workspace.path().join(".aster");
    std::fs::create_dir(&hooks).unwrap();
    std::fs::write(
        hooks.join("hooks.json"),
        serde_json::to_vec(&json!({"hooks": {"PreToolUse": [{"hooks": [{
            "type": "command",
            "command": "touch started.txt; (sleep 4; touch late.txt) & exit 0",
            "timeout": 1,
        }]}]}}))
        .unwrap(),
    )
    .unwrap();
    let executor =
        CommandHookExecutor::discover(workspace.path(), None, hooks.join("trust.json")).unwrap();
    executor.manage("trust all").unwrap();
    let event = HookEvent::PreToolUse(PreToolUseEvent {
        session_id: "hook-deadline".into(),
        tool: "fixture".into(),
        args: json!({}),
        working_directory: workspace.path().display().to_string(),
        recent_tools: Vec::new(),
    });
    let outcome = tokio::time::timeout(Duration::from_secs(3), executor.fire_outcome(&event))
        .await
        .expect("inherited output must settle at the hook deadline");
    assert!(workspace.path().join("started.txt").exists());
    assert!(
        matches!(outcome, HookOutcome::Block { reason } if reason.contains("timed out after 1s"))
    );
    tokio::time::sleep(Duration::from_secs(4)).await;
    assert!(!workspace.path().join("late.txt").exists());
}

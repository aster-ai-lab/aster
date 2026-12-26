#![cfg(test)]

use super::test_backend::DeterministicBackgroundSandbox;
use super::*;
use crate::capability::{
    AgentCapabilityRuntime, AgentCapabilityTurn, CapabilityCeiling, CapabilityExecutionCeiling,
    CapabilityScope, CapabilitySet, GovernanceCapabilityCeiling, Run, Session,
    WorkspaceCapabilityCeiling,
};
use crate::sandbox::{BashSandbox, SandboxCommandRequest, SandboxExecutionOutput, SandboxOutput};
use std::sync::atomic::{AtomicUsize, Ordering};

#[cfg(target_os = "macos")]
mod escape;

struct TestRun {
    workspace: tempfile::TempDir,
    session: CapabilityScope<Session>,
    run: CapabilityScope<Run>,
    turn: AgentCapabilityTurn,
    ctx: ToolContext,
}

impl TestRun {
    fn new(sandbox: Option<Arc<dyn BashSandbox>>) -> Self {
        let workspace = tempfile::tempdir().unwrap();
        Self::in_workspace(workspace, sandbox)
    }

    fn in_workspace(workspace: tempfile::TempDir, sandbox: Option<Arc<dyn BashSandbox>>) -> Self {
        let set = CapabilitySet::empty().unwrap();
        let ceiling = CapabilityCeiling::all(
            &set,
            WorkspaceCapabilityCeiling::all(),
            GovernanceCapabilityCeiling::none_required(),
            CapabilityExecutionCeiling::new(8, 2, None, None, None).unwrap(),
        )
        .unwrap();
        let identity = format!("bg-proof-{}", uuid::Uuid::new_v4());
        let session = CapabilityScope::new_session(&identity, set, ceiling.clone()).unwrap();
        let run = session.admit_run("run", ceiling).unwrap();
        let turn = AgentCapabilityRuntime::from_run(&run)
            .begin_turn(0)
            .unwrap();
        let log = Arc::new(
            FileLog::open(crate::session_folder::effect_log_dir(
                workspace.path(),
                &identity,
            ))
            .unwrap(),
        );
        let mut ctx = ToolContext::new(workspace.path().to_path_buf())
            .with_session_id(&identity)
            .with_run_id(format!("admitted-{identity}"))
            .with_fact_log(log)
            .with_capability_context(turn.tool_context());
        ctx.sandbox = sandbox;
        Self {
            workspace,
            session,
            run,
            turn,
            ctx,
        }
    }

    #[cfg(unix)]
    fn native() -> Self {
        let workspace = tempfile::tempdir().unwrap();
        let sandbox =
            Arc::new(crate::sandbox::native::NativeBashSandbox::new(workspace.path()).unwrap());
        Self::in_workspace(workspace, Some(sandbox))
    }

    async fn close(&self) {
        assert!(self.turn.close().await.unwrap().is_clean());
        assert!(self.run.close().await.unwrap().is_clean());
        assert!(self.session.close().await.unwrap().is_clean());
    }

    fn facts(&self) -> Vec<aster_effect::Fact> {
        self.ctx
            .fact_log
            .as_ref()
            .unwrap()
            .read(&crate::fact_control::thread_for_session(
                self.ctx.session_id.as_deref().unwrap(),
            ))
            .unwrap()
    }
}

async fn start(tool: &BackgroundTool, ctx: &ToolContext, name: &str, command: &str) -> ToolOutput {
    tool.execute(
        &serde_json::json!({ "action": "start", "name": name, "command": command }),
        ctx,
    )
    .await
    .unwrap()
}

fn task(tool: &BackgroundTool, ctx: &ToolContext, name: &str) -> Arc<BackgroundTask> {
    tool.runs
        .get(ctx.capability_run_instance_id().unwrap(), name)
        .unwrap()
}

async fn wait_settled(task: &BackgroundTask) {
    tokio::time::timeout(Duration::from_secs(10), async {
        loop {
            let notified = task.notify.notified();
            tokio::pin!(notified);
            notified.as_mut().enable();
            if task.status().is_some() {
                break;
            }
            notified.await;
        }
    })
    .await
    .expect("background task settles");
}

fn bare_task(workspace: &std::path::Path, name: &str) -> BackgroundTask {
    BackgroundTask::new(
        name.to_string(),
        format!("background-{}", uuid::Uuid::new_v4()),
        "admitted-bare-task".to_string(),
        uuid::Uuid::new_v4(),
        Arc::new(FileLog::open(workspace.join("facts")).unwrap()),
        "bg-evidence".to_string(),
        "bare-session".to_string(),
        "echo bare".to_string(),
        None,
        None,
        BG_EXECUTION_TIMEOUT_MS,
        BG_MAX_EXECUTION_TIMEOUT_MS,
    )
}

#[cfg(unix)]
async fn assert_native_start_is_unsupported(
    owned: &TestRun,
    tool: &BackgroundTool,
    output: &ToolOutput,
) {
    assert!(!output.success);
    assert!(matches!(
        output.error_kind,
        Some(ToolErrorKind::Unsupported { .. })
    ));
    assert!(!owned
        .ctx
        .sandbox
        .as_ref()
        .unwrap()
        .supports_background_execution());
    assert!(output
        .metadata
        .as_ref()
        .is_none_or(|metadata| metadata.get("workspace_child").is_none()));
    assert!(tool
        .runs
        .names_for(owned.ctx.capability_run_instance_id().unwrap())
        .is_empty());
    assert!(
        owned.facts().is_empty(),
        "unsupported admission must emit no background facts"
    );
    assert!(owned.turn.close().await.unwrap().is_clean());
    let report = owned.run.close().await.unwrap();
    assert!(report.is_clean());
    assert_eq!(report.tasks_completed + report.tasks_cancelled, 0);
    assert_eq!(report.effects_closed, 0);
    assert!(owned.session.close().await.unwrap().is_clean());
}

#[cfg(unix)]
#[tokio::test]
async fn native_local_background_runs_and_settles_cleanly() {
    let owned = TestRun::native();
    let tool = BackgroundTool::default();
    assert!(owned
        .ctx
        .sandbox
        .as_ref()
        .unwrap()
        .supports_background_execution());
    let output = start(&tool, &owned.ctx, "local-bg", "printf '%s' ok > sentinel").await;
    assert!(output.success, "{}", output.content);
    let task = task(&tool, &owned.ctx, "local-bg");
    wait_settled(&task).await;
    assert!(task.failure().is_none(), "{:?}", task.failure());
    assert_eq!(
        std::fs::read_to_string(owned.workspace.path().join("sentinel")).unwrap(),
        "ok"
    );
    owned.close().await;
}

#[tokio::test]
async fn typed_native_pre_spawn_refusal_closes_background_run_without_starting_command() {
    struct RefusingNativeSandbox;

    #[async_trait]
    impl BashSandbox for RefusingNativeSandbox {
        fn supports_background_execution(&self) -> bool {
            true
        }

        async fn exec_command(&self, _: &str, _: &str) -> anyhow::Result<SandboxOutput> {
            unreachable!("background tool uses exec()")
        }

        async fn exec(
            &self,
            _request: SandboxCommandRequest,
        ) -> anyhow::Result<SandboxExecutionOutput> {
            Err(crate::sandbox::native::native_pre_spawn_refused(
                anyhow::anyhow!("pre-spawn admission refused"),
            ))
        }

        async fn shutdown(&self) {}
    }

    let owned = TestRun::new(Some(Arc::new(RefusingNativeSandbox)));
    let workspace = owned.workspace.path();
    let tool = BackgroundTool::default();
    let result = start(
        &tool,
        &owned.ctx,
        "pre-spawn-refusal",
        "printf started > pre-spawn-refusal-sentinel",
    )
    .await;
    assert!(result.success, "{}", result.content);
    let task = task(&tool, &owned.ctx, "pre-spawn-refusal");
    wait_settled(&task).await;
    assert!(!workspace.join("pre-spawn-refusal-sentinel").exists());
    assert!(task.failure().is_none(), "{:?}", task.failure());
    let terminal = owned
        .facts()
        .into_iter()
        .find(|fact| fact.payload["event"] == "exited")
        .unwrap();
    assert_eq!(terminal.payload["disposition"], "failed");
    assert_eq!(
        terminal.payload["process_settlement_basis"],
        "admission_refused"
    );
    assert_eq!(terminal.payload["process_settled"], true);
    assert_eq!(terminal.payload["exit_code"], serde_json::Value::Null);
    assert_eq!(terminal.payload["observation_incomplete"], false);
    owned.close().await;
}

#[tokio::test]
async fn start_without_a_run_owner_is_refused() {
    let workspace = tempfile::tempdir().unwrap();
    let ctx = ToolContext::new(workspace.path().to_path_buf()).with_session_id("background-plain");
    let output = start(&BackgroundTool::default(), &ctx, "watch", "echo hi").await;
    assert!(!output.success);
    assert!(output
        .content
        .contains("requires a Run-owned capability context"));
}

#[tokio::test]
async fn unknown_action_names_the_closed_set() {
    let workspace = tempfile::tempdir().unwrap();
    let ctx = ToolContext::new(workspace.path().to_path_buf());
    let output = BackgroundTool::default()
        .execute(
            &serde_json::json!({ "action": "launch", "name": "watch" }),
            &ctx,
        )
        .await
        .unwrap();
    assert!(output
        .content
        .contains("the closed set is start, tail, extend, stop"));
}

#[test]
fn terminal_disposition_and_settlement_basis_parse_name_their_closed_sets() {
    for value in [
        "completed",
        "signalled",
        "cancelled",
        "failed",
        "timed_out",
        "unknown",
    ] {
        assert_eq!(BackgroundDisposition::parse(value).unwrap().as_str(), value);
    }
    for value in [
        "execution_returned",
        "backend_drop_contract",
        "unproven",
        "admission_refused",
    ] {
        assert_eq!(
            ProcessSettlementBasis::parse(value).unwrap().as_str(),
            value
        );
    }
    assert!(BackgroundDisposition::parse("done")
        .unwrap_err()
        .to_string()
        .contains("background disposition"));
    assert!(ProcessSettlementBasis::parse("terminated")
        .unwrap_err()
        .to_string()
        .contains("background process settlement basis"));
}

#[tokio::test]
async fn run_context_without_sandbox_never_spawns_on_host() {
    let owned = TestRun::new(None);
    let output = start(
        &BackgroundTool::default(),
        &owned.ctx,
        "host-leak",
        "echo leaked > sentinel",
    )
    .await;
    assert!(!output.success);
    assert!(matches!(
        output.error_kind,
        Some(ToolErrorKind::Unsupported { .. })
    ));
    assert!(!owned.workspace.path().join("sentinel").exists());
    owned.close().await;
}

#[tokio::test]
async fn missing_source_run_is_refused_before_backend_execution() {
    let calls = Arc::new(AtomicUsize::new(0));
    let owned = TestRun::new(Some(Arc::new(LegacySandbox(Arc::clone(&calls)))));
    let ctx = ToolContext::new(owned.workspace.path().to_path_buf())
        .with_session_id(owned.ctx.session_id.as_deref().unwrap())
        .with_fact_log(Arc::clone(owned.ctx.fact_log.as_ref().unwrap()))
        .with_capability_context(owned.turn.tool_context());
    let output = start(&BackgroundTool::default(), &ctx, "unbound", "anything").await;
    assert!(!output.success);
    assert!(output.content.contains("admitted source Run identity"));
    assert_eq!(calls.load(Ordering::SeqCst), 0);
    assert!(owned.facts().is_empty());
    owned.close().await;
}

struct LegacySandbox(Arc<AtomicUsize>);

#[async_trait]
impl BashSandbox for LegacySandbox {
    async fn exec_command(&self, _: &str, _: &str) -> anyhow::Result<SandboxOutput> {
        self.0.fetch_add(1, Ordering::SeqCst);
        anyhow::bail!("legacy adapter must never execute")
    }
    async fn shutdown(&self) {}
}

#[tokio::test]
async fn legacy_sandbox_is_refused_before_execution() {
    let calls = Arc::new(AtomicUsize::new(0));
    let owned = TestRun::new(Some(Arc::new(LegacySandbox(Arc::clone(&calls)))));
    let output = start(&BackgroundTool::default(), &owned.ctx, "legacy", "anything").await;
    assert!(!output.success);
    assert_eq!(calls.load(Ordering::SeqCst), 0);
    owned.close().await;
}

struct MissingAccountingSandbox;

#[async_trait]
impl BashSandbox for MissingAccountingSandbox {
    fn supports_background_execution(&self) -> bool {
        true
    }
    async fn exec_command(&self, _: &str, _: &str) -> anyhow::Result<SandboxOutput> {
        unreachable!("extended contract is required")
    }
    async fn exec(&self, request: SandboxCommandRequest) -> anyhow::Result<SandboxExecutionOutput> {
        request
            .output_observer
            .unwrap()
            .on_output_delta("unaccounted\n")
            .await;
        Ok(SandboxExecutionOutput {
            stdout: "unaccounted\n".to_string(),
            stderr: String::new(),
            exit_code: 0,
            timed_out: false,
        })
    }
    async fn shutdown(&self) {}
}

#[tokio::test]
async fn missing_capture_accounting_refuses_successful_run_close() {
    let owned = TestRun::new(Some(Arc::new(MissingAccountingSandbox)));
    let tool = BackgroundTool::default();
    assert!(
        start(&tool, &owned.ctx, "unaccounted", "anything")
            .await
            .success
    );
    let task = task(&tool, &owned.ctx, "unaccounted");
    wait_settled(&task).await;
    assert!(task.failure().unwrap().contains("capture accounting"));
    let terminal = owned
        .facts()
        .into_iter()
        .find(|fact| fact.payload["event"] == "exited")
        .unwrap();
    assert_eq!(terminal.payload["disposition"], "unknown");
    assert_eq!(terminal.payload["process_settled"], false);
    assert!(owned.turn.close().await.unwrap().is_clean());
    let report = owned.run.close().await.unwrap();
    assert_eq!(report.tasks_failed, 1);
    assert_eq!(report.effects_failed, 1);
    assert!(!report.is_clean());
    owned.session.close().await.unwrap();
}

struct PostCaptureOutcomeSandbox {
    fail_after_capture: bool,
    exit_code: i32,
    held_after_capture: Option<Arc<std::sync::atomic::AtomicBool>>,
}

#[async_trait]
impl BashSandbox for PostCaptureOutcomeSandbox {
    fn supports_background_execution(&self) -> bool {
        true
    }
    async fn exec_command(&self, _: &str, _: &str) -> anyhow::Result<SandboxOutput> {
        unreachable!("extended contract is required")
    }
    async fn exec(&self, request: SandboxCommandRequest) -> anyhow::Result<SandboxExecutionOutput> {
        let timed_out = !self.fail_after_capture && self.exit_code == 124;
        request
            .output_observer
            .unwrap()
            .on_output_complete(&CommandOutputSummary {
                total_bytes: 0,
                captured_bytes: 0,
                truncated: false,
                timed_out,
            })
            .await;
        if let Some(dropped) = &self.held_after_capture {
            struct ExecutionDropProof(Arc<std::sync::atomic::AtomicBool>);
            impl Drop for ExecutionDropProof {
                fn drop(&mut self) {
                    self.0.store(true, Ordering::SeqCst);
                }
            }
            let _drop_proof = ExecutionDropProof(Arc::clone(dropped));
            std::future::pending::<()>().await;
        }
        if self.fail_after_capture {
            anyhow::bail!("backend postcondition failed after output capture");
        }
        Ok(SandboxExecutionOutput {
            stdout: String::new(),
            stderr: String::new(),
            exit_code: self.exit_code,
            timed_out,
        })
    }
    async fn shutdown(&self) {}
}

struct PreSpawnRefusalSandbox;

#[async_trait]
impl BashSandbox for PreSpawnRefusalSandbox {
    fn supports_background_execution(&self) -> bool {
        true
    }

    async fn exec_command(&self, _: &str, _: &str) -> anyhow::Result<SandboxOutput> {
        Err(crate::sandbox::native::native_process_lifetime_unqualified())
    }

    async fn exec(&self, request: SandboxCommandRequest) -> anyhow::Result<SandboxExecutionOutput> {
        let _ = request;
        Err(crate::sandbox::native::native_process_lifetime_unqualified())
    }

    async fn shutdown(&self) {}
}

#[tokio::test]
async fn typed_pre_spawn_refusal_settles_without_a_process_or_exit_code() {
    let owned = TestRun::new(Some(Arc::new(PreSpawnRefusalSandbox)));
    let sentinel = owned.workspace.path().join("must-not-exist");
    let tool = BackgroundTool::default();
    assert!(
        start(
            &tool,
            &owned.ctx,
            "refused",
            &format!("printf started > {}", sentinel.display()),
        )
        .await
        .success
    );
    let task = task(&tool, &owned.ctx, "refused");
    wait_settled(&task).await;
    assert!(task.failure().is_none(), "{:?}", task.failure());
    let terminal = owned
        .facts()
        .into_iter()
        .find(|fact| fact.payload["event"] == "exited")
        .unwrap();
    assert_eq!(
        terminal.payload["disposition"].as_str(),
        Some(BackgroundDisposition::Failed.as_str())
    );
    assert_eq!(
        terminal.payload["process_settlement_basis"].as_str(),
        Some(ProcessSettlementBasis::AdmissionRefused.as_str())
    );
    assert_eq!(terminal.payload["process_settled"], true);
    assert_eq!(terminal.payload["exit_code"], serde_json::Value::Null);
    assert_eq!(terminal.payload["cancelled"], false);
    assert_eq!(terminal.payload["timed_out"], false);
    assert_eq!(terminal.payload["output_complete"], false);
    assert_eq!(terminal.payload["observation_incomplete"], false);
    assert_eq!(
        terminal.payload["line"].as_str(),
        Some(crate::sandbox::native::NATIVE_PROCESS_LIFETIME_UNQUALIFIED)
    );
    assert!(!sentinel.exists());
    owned.close().await;
}

#[tokio::test]
async fn execution_error_after_complete_capture_never_proves_process_settlement() {
    let owned = TestRun::new(Some(Arc::new(PostCaptureOutcomeSandbox {
        fail_after_capture: true,
        exit_code: 0,
        held_after_capture: None,
    })));
    let tool = BackgroundTool::default();
    assert!(
        start(&tool, &owned.ctx, "postcondition", "anything")
            .await
            .success
    );
    let task = task(&tool, &owned.ctx, "postcondition");
    wait_settled(&task).await;
    let terminal = owned
        .facts()
        .into_iter()
        .find(|fact| fact.payload["event"] == "exited")
        .unwrap();
    assert_eq!(terminal.payload["output_complete"], true);
    assert_eq!(terminal.payload["exit_code"], serde_json::Value::Null);
    assert_eq!(terminal.payload["disposition"], "failed");
    assert_eq!(terminal.payload["process_settled"], false);
    assert_eq!(terminal.payload["process_settlement_basis"], "unproven");
    assert!(owned.turn.close().await.unwrap().is_clean());
    assert!(!owned.run.close().await.unwrap().is_clean());
    owned.session.close().await.unwrap();
}

#[tokio::test]
async fn timeout_after_complete_capture_never_proves_process_settlement() {
    let owned = TestRun::new(Some(Arc::new(PostCaptureOutcomeSandbox {
        fail_after_capture: false,
        exit_code: 124,
        held_after_capture: None,
    })));
    let tool = BackgroundTool::default();
    assert!(
        start(&tool, &owned.ctx, "timeout", "anything")
            .await
            .success
    );
    let task = task(&tool, &owned.ctx, "timeout");
    wait_settled(&task).await;
    let terminal = owned
        .facts()
        .into_iter()
        .find(|fact| fact.payload["event"] == "exited")
        .unwrap();
    assert_eq!(terminal.payload["output_complete"], true);
    assert_eq!(terminal.payload["disposition"], "timed_out");
    assert_eq!(terminal.payload["timed_out"], true);
    assert_eq!(terminal.payload["exit_code"], 124);
    assert_eq!(terminal.payload["process_released"], false);
    assert_eq!(terminal.payload["process_settled"], false);
    assert_eq!(terminal.payload["process_settlement_basis"], "unproven");
    assert!(!crate::fact_control::background_terminal_settled(
        &terminal.payload
    ));
    assert!(task.failure().unwrap().contains(&task.task_id));
    assert!(owned.turn.close().await.unwrap().is_clean());
    let report = owned.run.close().await.unwrap();
    assert!(!report.is_clean());
    assert!(!report.resources_released());
    assert_eq!(owned.run.close().await.unwrap(), report);
    owned.session.close().await.unwrap();
}

#[cfg(unix)]
#[tokio::test]
async fn native_exit_124_without_a_timeout_settles_as_a_nonzero_exit() {
    let owned = TestRun::native();
    let tool = BackgroundTool::default();
    let output = start(&tool, &owned.ctx, "exit-124", "exit 124").await;
    assert!(output.success, "{}", output.content);
    let task = task(&tool, &owned.ctx, "exit-124");
    wait_settled(&task).await;
    let terminal = owned
        .facts()
        .into_iter()
        .find(|fact| fact.payload["event"] == "exited")
        .unwrap();
    assert_eq!(terminal.payload["exit_code"], 124);
    assert_eq!(terminal.payload["timed_out"], false);
    assert_eq!(terminal.payload["disposition"], "completed");
    assert_eq!(terminal.payload["process_released"], true);
    assert!(crate::fact_control::background_terminal_settled(
        &terminal.payload
    ));
    assert!(task.failure().is_none());
    owned.close().await;
}

#[tokio::test]
async fn signalled_exit_settles_distinctly_without_claiming_completed_or_global_lockout() {
    let owned = TestRun::new(Some(Arc::new(PostCaptureOutcomeSandbox {
        fail_after_capture: false,
        exit_code: -1,
        held_after_capture: None,
    })));
    let tool = BackgroundTool::default();
    assert!(
        start(&tool, &owned.ctx, "signalled-exit", "anything")
            .await
            .success
    );
    let task = task(&tool, &owned.ctx, "signalled-exit");
    wait_settled(&task).await;
    let terminal = owned
        .facts()
        .into_iter()
        .find(|fact| fact.payload["event"] == "exited")
        .unwrap();
    assert_eq!(terminal.payload["exit_code"], serde_json::Value::Null);
    assert_eq!(terminal.payload["disposition"], "signalled");
    assert_eq!(terminal.payload["process_settled"], true);
    assert_eq!(
        terminal.payload["process_settlement_basis"],
        "execution_returned"
    );
    assert!(owned.turn.close().await.unwrap().is_clean());
    assert!(owned.run.close().await.unwrap().is_clean());
    owned.session.close().await.unwrap();
}

#[tokio::test]
async fn unavailable_exit_code_never_claims_a_completed_process() {
    let owned = TestRun::new(Some(Arc::new(PostCaptureOutcomeSandbox {
        fail_after_capture: false,
        exit_code: -2,
        held_after_capture: None,
    })));
    let tool = BackgroundTool::default();
    assert!(
        start(&tool, &owned.ctx, "unknown-exit", "anything")
            .await
            .success
    );
    let task = task(&tool, &owned.ctx, "unknown-exit");
    wait_settled(&task).await;
    let terminal = owned
        .facts()
        .into_iter()
        .find(|fact| fact.payload["event"] == "exited")
        .unwrap();
    assert_eq!(terminal.payload["exit_code"], serde_json::Value::Null);
    assert_eq!(terminal.payload["disposition"], "unknown");
    assert_eq!(terminal.payload["process_settled"], false);
    assert_eq!(terminal.payload["process_released"], false);
    assert!(task.failure().unwrap().contains(&task.task_id));
    assert!(owned.turn.close().await.unwrap().is_clean());
    let report = owned.run.close().await.unwrap();
    assert!(!report.is_clean());
    assert!(!report.resources_released());
    assert_eq!(owned.run.close().await.unwrap(), report);
    owned.session.close().await.unwrap();
}

#[cfg(unix)]
#[tokio::test]
async fn background_observation_partial_walk_never_infers_deletion_or_changes_foreground() {
    let workspace = tempfile::tempdir().unwrap();
    let root = workspace.path();
    let ctx = ToolContext::new(root.to_path_buf());
    let hidden = root.join("original");
    std::fs::write(&hidden, b"before").unwrap();
    let background = super::super::bash::CommandSpan::begin_for_context(&ctx).await;
    let foreground = super::super::bash::CommandSpan::begin_for_context(&ctx).await;
    std::fs::remove_file(&hidden).unwrap();
    let _socket = std::os::unix::net::UnixDatagram::bind(&hidden).unwrap();
    std::fs::write(root.join("late.txt"), b"after").unwrap();

    let delta = background.finish_observed(&ctx).await;
    assert!(delta.incomplete);
    assert!(!delta.budget_exceeded);
    assert_eq!(delta.paths, ["late.txt"]);
    assert!(foreground.finish(&ctx).await.is_empty());
}

#[cfg(unix)]
#[tokio::test]
async fn background_observation_retries_the_original_baseline_after_a_transient_read_failure() {
    let workspace = tempfile::tempdir().unwrap();
    let root = workspace.path();
    let task = bare_task(root, "retry");
    let ctx = ToolContext::new(root.to_path_buf());
    let span = super::super::bash::CommandSpan::begin_for_context(&ctx).await;
    std::fs::write(root.join("late.txt"), b"last write").unwrap();
    // A socket cannot be represented by the workspace file index. Remove it
    // deterministically between the first incomplete read and the retry.
    let socket_path = root.join("x");
    let _socket = std::os::unix::net::UnixDatagram::bind(&socket_path).unwrap();
    let mut calls = 0;
    let observed = observe_background_workspace(&task, root, BG_OBSERVE_BUDGET, || {
        calls += 1;
        if calls == 2 {
            std::fs::remove_file(&socket_path).unwrap();
        }
        span.finish_observed(&ctx)
    })
    .await;
    assert_eq!(calls, 2);
    assert_eq!(observed.attempts, 2);
    assert!(!observed.incomplete());
    assert_eq!(observed.paths, ["late.txt"]);
    assert_eq!(observed.effects.changes[0].path, "late.txt");
    assert!(observed.effects.changes[0].after.content_digest.is_some());
}

#[tokio::test]
async fn background_observation_deadline_retains_partial_evidence() {
    let workspace = tempfile::tempdir().unwrap();
    std::fs::write(workspace.path().join("partial.txt"), "recorded").unwrap();
    let task = bare_task(workspace.path(), "deadline");
    let mut calls = 0;
    let observed =
        observe_background_workspace(&task, workspace.path(), Duration::from_millis(500), || {
            calls += 1;
            let attempt = calls;
            async move {
                if attempt > 1 {
                    std::future::pending::<()>().await;
                }
                crate::porcelain::PathDelta {
                    paths: vec!["partial.txt".to_string()],
                    incomplete: true,
                    ..Default::default()
                }
            }
        })
        .await;
    assert_eq!(calls, 2);
    assert!(observed.timed_out);
    assert!(observed.incomplete());
    assert_eq!(observed.effects.changes[0].path, "partial.txt");
    assert_eq!(
        observed.effects.completeness,
        aster_effect::ToolObservationCompleteness::Incomplete
    );
}

#[cfg(unix)]
#[tokio::test]
async fn background_observation_failure_releases_cancelled_process_without_settling_evidence() {
    let workspace = tempfile::tempdir().unwrap();
    let sandbox = Arc::new(
        DeterministicBackgroundSandbox::new(workspace.path().to_path_buf(), "ready", 0, true)
            .with_write("late.txt", b"last write", 0o600),
    );
    let owned = TestRun::in_workspace(workspace, Some(sandbox.clone()));
    let tool = BackgroundTool::default();
    assert!(start(&tool, &owned.ctx, "writer", "write").await.success);
    let task = task(&tool, &owned.ctx, "writer");
    let tail = tool
        .execute(
            &serde_json::json!({
                "action": "tail", "name": "writer", "wait_for": "ready", "timeout_ms": 3000
            }),
            &owned.ctx,
        )
        .await
        .unwrap();
    assert_eq!(tail.metadata.unwrap()["found"], true);
    let _socket = std::os::unix::net::UnixDatagram::bind(owned.workspace.path().join("x")).unwrap();
    assert!(owned.turn.close().await.unwrap().is_clean());
    let report = owned.run.close().await.unwrap();
    assert_eq!(report, owned.run.close().await.unwrap());
    assert!(!report.is_clean());
    assert!(report.resources_released(), "{report:?}");
    assert_eq!(report.tasks_settled_with_diagnostic, 1);
    assert_eq!(report.effects_settled_with_diagnostic, 1);
    assert_eq!(sandbox.calls(), 1);
    assert!(sandbox.was_released());
    let diagnostic = task.failure().unwrap();
    assert!(diagnostic.contains("background workspace observation is incomplete"));
    assert!(diagnostic.contains(&task.task_id));
    let terminals = owned
        .facts()
        .into_iter()
        .filter(|fact| fact.payload["event"] == "exited")
        .collect::<Vec<_>>();
    assert_eq!(terminals.len(), 1);
    let payload = &terminals[0].payload;
    assert_eq!(payload["observation_attempts"], BG_OBSERVE_ATTEMPTS);
    assert_eq!(payload["observation_timed_out"], false);
    assert_eq!(payload["observation_incomplete"], true);
    assert_eq!(payload["process_released"], true);
    assert_eq!(payload["process_settled"], false);
    assert_eq!(payload["disposition"], "unknown");
    assert_eq!(payload["cancelled"], true);
    assert_eq!(payload["output_complete"], false);
    assert!(owned.session.close().await.unwrap().resources_released());
}

#[tokio::test]
async fn cancelled_future_is_dropped_before_terminal_and_never_claims_complete_output() {
    let dropped = Arc::new(std::sync::atomic::AtomicBool::new(false));
    let owned = TestRun::new(Some(Arc::new(PostCaptureOutcomeSandbox {
        fail_after_capture: false,
        exit_code: 0,
        held_after_capture: Some(Arc::clone(&dropped)),
    })));
    let tool = BackgroundTool::default();
    assert!(
        start(&tool, &owned.ctx, "captured-then-held", "anything")
            .await
            .success
    );
    let task = task(&tool, &owned.ctx, "captured-then-held");
    tokio::time::timeout(Duration::from_secs(5), async {
        while task.output_summary.lock().unwrap().is_none() {
            tokio::task::yield_now().await;
        }
    })
    .await
    .unwrap();
    let stopped = tool.stop("captured-then-held", &owned.ctx).await.unwrap();
    assert!(stopped.success, "{}", stopped.content);
    assert!(dropped.load(Ordering::SeqCst));
    let terminal = owned
        .facts()
        .into_iter()
        .find(|fact| fact.payload["event"] == "exited")
        .unwrap();
    assert_eq!(terminal.payload["disposition"], "cancelled");
    assert_eq!(
        terminal.payload["process_settlement_basis"],
        "backend_drop_contract"
    );
    assert_eq!(terminal.payload["process_settled"], true);
    assert_eq!(terminal.payload["execution_future_released"], true);
    assert_eq!(terminal.payload["output_complete"], false);
    assert_ne!(terminal.payload["output"], serde_json::Value::Null);
    let effects: aster_effect::ToolEffectObservationV1 =
        serde_json::from_value(terminal.payload["effects"].clone()).unwrap();
    effects.validate().unwrap();
    assert_eq!(
        effects.completeness,
        aster_effect::ToolObservationCompleteness::Complete
    );
    owned.close().await;
}

#[test]
fn line_truncation_respects_char_boundaries() {
    let cut = truncate_utf8(&"标记".repeat(4096), BG_MAX_LINE_BYTES);
    assert!(cut.len() <= BG_MAX_LINE_BYTES + 3);
    assert!(cut.ends_with('…'));
}

#[test]
fn window_render_drops_from_the_front_under_the_cap() {
    let lines: Vec<String> = (0..50)
        .map(|index| format!("line-{index:04}-{}", "x".repeat(100)))
        .collect();
    let body = render_window(&lines, 1024);
    assert!(body.len() <= 1024 + 64);
    assert!(body.contains("line-0049"));
    assert!(!body.contains("line-0000"));
}

#[tokio::test]
async fn streaming_unterminated_lines_stay_bounded_and_flush_before_exit() {
    let workspace = tempfile::tempdir().unwrap();
    let task = bare_task(workspace.path(), "partial");
    task.on_output_delta(&"标记".repeat(100_000)).await;
    assert!(task.output_lines.lock().unwrap().pending.len() <= BG_MAX_LINE_BYTES);
    task.finish("exit status 0".to_string(), serde_json::json!({}))
        .await;
    let facts = task.log.read(&task.thread).unwrap();
    assert_eq!(facts.len(), 2);
    assert!(facts[0].payload["line"].as_str().unwrap().len() <= BG_MAX_LINE_BYTES + 3);
    assert_eq!(facts.last().unwrap().payload["event"], "exited");
}

#[tokio::test]
async fn stream_cap_records_one_truncation_fact_and_a_terminal_fact() {
    let workspace = tempfile::tempdir().unwrap();
    let task = bare_task(workspace.path(), "spew");
    for index in 0..(BG_FACT_LINES_PER_TASK + 20) {
        task.record_line(&format!("line-{index}"), None);
    }
    task.finish("exit status 0".to_string(), serde_json::json!({}))
        .await;
    let facts = task.log.read(&task.thread).unwrap();
    assert_eq!(facts.len() as u64, BG_FACT_LINES_PER_TASK + 2);
    assert_eq!(
        facts
            .iter()
            .filter(|fact| fact.payload["event"] == "truncated")
            .count(),
        1
    );
    assert_eq!(task.ring.lock().unwrap().len(), BG_RING_LINES);
    assert_eq!(facts.last().unwrap().payload["event"], "exited");
}

#[tokio::test]
async fn output_or_terminal_append_failure_refuses_settlement() {
    use crate::capability::CapabilityEffect;
    let workspace = tempfile::tempdir().unwrap();
    let task = Arc::new(bare_task(workspace.path(), "broken-log"));
    // A directory at the thread-file path deterministically breaks durable append.
    std::fs::create_dir(workspace.path().join("facts/bg-evidence.jsonl")).unwrap();
    task.record_line("output before exit", None);
    task.finish("exit status 0".to_string(), serde_json::json!({}))
        .await;
    assert!(task.failure().unwrap().contains("evidence append failed"));
    let runs = Arc::new(BackgroundRuns::default());
    runs.insert(task.run, Arc::clone(&task));
    let effect = BackgroundSettlementEffect {
        runs,
        run: task.run,
        task,
    };
    assert!(Box::new(effect).close().await.is_err());
}

#[tokio::test]
async fn recovered_terminal_append_retains_an_earlier_output_evidence_failure() {
    let workspace = tempfile::tempdir().unwrap();
    let tracker = Arc::new(crate::subagent_task_tracker::InMemorySubagentTaskTracker::new());
    let mut task = bare_task(workspace.path(), "transient-log-failure");
    task.tracker = Some(Arc::clone(&tracker));
    task.emit_start().await;
    let thread_path = workspace.path().join("facts/bg-evidence.jsonl");
    std::fs::create_dir(&thread_path).unwrap();
    task.record_line("cannot retain this output", None);
    std::fs::remove_dir(&thread_path).unwrap();
    task.finish(
        "exit status 0".to_string(),
        serde_json::json!({
            "disposition": "completed", "process_settled": true,
            "process_settlement_basis": "execution_returned", "output_complete": true,
            "exit_code": 0,
        }),
    )
    .await;
    let facts = task.log.read(&task.thread).unwrap();
    assert_eq!(facts.len(), 1);
    assert_eq!(facts[0].payload["event"], "exited");
    assert_eq!(facts[0].payload["disposition"], "unknown");
    assert_eq!(facts[0].payload["process_settled"], false);
    assert_eq!(facts[0].payload["output_facts_retained"], false);
    let snapshot = tracker.get(&task.task_id).await.unwrap();
    assert_eq!(
        snapshot.status,
        crate::subagent_task_tracker::SubagentStatus::Failed
    );
    assert_eq!(
        snapshot.progress.last().unwrap().metadata["disposition"],
        facts[0].payload["disposition"]
    );
    assert!(snapshot
        .output
        .as_deref()
        .is_some_and(|message| message.contains("background evidence append failed")));
}

#[tokio::test]
async fn failed_command_still_records_and_folds_workspace_changes() {
    let workspace = tempfile::tempdir().unwrap();
    let sandbox = Arc::new(
        DeterministicBackgroundSandbox::new(
            workspace.path().to_path_buf(),
            "writer-ready",
            7,
            false,
        )
        .with_write("changed.txt", b"changed", 0o600),
    );
    let owned = TestRun::in_workspace(workspace, Some(sandbox));
    let tool = BackgroundTool::default();
    let output = start(
        &tool,
        &owned.ctx,
        "writer",
        "printf changed > changed.txt; chmod 600 changed.txt; printf 'writer-ready\n'; exit 7",
    )
    .await;
    assert!(output.success, "{}", output.content);
    assert_eq!(
        output.metadata.as_ref().unwrap()["source_run"],
        owned.ctx.run_id().unwrap()
    );
    let effect_run = owned.ctx.capability_run_instance_id().unwrap().to_string();
    assert_eq!(output.metadata.as_ref().unwrap()["run"], effect_run);
    let mut ledger = crate::harness_loop::MutationLedger::default();
    ledger.observe_tool("background", 0, output.metadata.as_ref());
    let task = task(&tool, &owned.ctx, "writer");
    wait_settled(&task).await;
    assert!(task.failure().is_none(), "{:?}", task.failure());
    let facts = owned.facts();
    let terminal = facts
        .iter()
        .find(|fact| fact.payload["event"] == "exited")
        .unwrap();
    assert_eq!(terminal.payload["exit_code"], 7);
    assert_eq!(terminal.payload["disposition"], "completed");
    assert_eq!(terminal.payload["process_settled"], true);
    assert_eq!(
        terminal.payload["process_settlement_basis"],
        "execution_returned"
    );
    assert_eq!(terminal.payload["execution_future_released"], true);
    assert_eq!(terminal.payload["output_facts_retained"], true);
    assert!(facts.iter().all(|fact| {
        fact.payload["source_run"] == owned.ctx.run_id().unwrap()
            && fact.payload["run"] == effect_run
    }));
    let effects: aster_effect::ToolEffectObservationV1 =
        serde_json::from_value(terminal.payload["effects"].clone()).unwrap();
    effects.validate().unwrap();
    assert_eq!(
        effects.completeness,
        aster_effect::ToolObservationCompleteness::Complete
    );
    let changed = effects
        .changes
        .iter()
        .find(|change| change.path == "changed.txt")
        .unwrap();
    assert_eq!(changed.after.kind, aster_effect::ToolFileKind::File);
    assert_eq!(
        changed.after.content_digest.as_deref(),
        Some("sha256:d67e2e944994496c8d8ec76eed0cf9f09679448d584b532bebf941852a37f5ed")
    );
    #[cfg(unix)]
    assert_eq!(changed.after.mode.unwrap() & 0o777, 0o600);
    assert!(terminal.payload["changed_paths"]
        .as_array()
        .unwrap()
        .iter()
        .any(|path| path == "changed.txt"));
    assert!(terminal.payload["output"]["total_bytes"].as_u64().unwrap() > 0);
    assert_eq!(
        terminal.payload["output"]["discarded_bytes"]
            .as_u64()
            .unwrap(),
        crate::byte_budget::discarded_bytes(
            terminal.payload["output"]["total_bytes"].as_u64().unwrap() as usize,
            terminal.payload["output"]["captured_bytes"]
                .as_u64()
                .unwrap() as usize,
        ) as u64
    );
    assert!(
        !crate::harness_loop::absorb_open_workspace_children(
            &mut ledger,
            owned.workspace.path(),
            &tokio_util::sync::CancellationToken::new()
        )
        .await
    );
    assert!(ledger.paths().any(|path| path == "changed.txt"));
    assert!(!ledger.has_open_children());
    owned.close().await;
}

#[tokio::test]
async fn run_settlement_releases_background_future_after_the_turn_closes() {
    let workspace = tempfile::tempdir().unwrap();
    let sandbox = Arc::new(DeterministicBackgroundSandbox::new(
        workspace.path().to_path_buf(),
        "ready",
        0,
        true,
    ));
    let owned = TestRun::in_workspace(
        workspace,
        Some(Arc::clone(&sandbox) as Arc<dyn BashSandbox>),
    );
    let tool = BackgroundTool::default();
    assert!(
        start(
            &tool,
            &owned.ctx,
            "sleeper",
            "printf 'ready\n'; (sleep 0.8; printf leaked > descendant-leak) & wait"
        )
        .await
        .success
    );
    let task = task(&tool, &owned.ctx, "sleeper");
    let tail = tool.execute(&serde_json::json!({ "action": "tail", "name": "sleeper", "wait_for": "ready", "timeout_ms": 3000 }), &owned.ctx).await.unwrap();
    assert!(tail.metadata.unwrap()["found"].as_bool().unwrap());
    assert!(owned.turn.close().await.unwrap().is_clean());
    assert!(
        task.status().is_none(),
        "Turn close must not terminate Run-owned background work"
    );
    let report = owned.run.close().await.unwrap();
    assert!(report.is_clean(), "{report:?}");
    assert_eq!(task.status().as_deref(), Some("terminated by request"));
    let terminal = owned
        .facts()
        .into_iter()
        .find(|fact| fact.payload["event"] == "exited")
        .unwrap();
    assert_eq!(terminal.payload["cancelled"], true);
    assert_eq!(terminal.payload["disposition"], "cancelled");
    assert_eq!(terminal.payload["process_settled"], true);
    assert_eq!(
        terminal.payload["process_settlement_basis"],
        "backend_drop_contract"
    );
    assert_eq!(terminal.payload["execution_future_released"], true);
    assert_eq!(terminal.payload["output_facts_retained"], true);
    assert_eq!(terminal.payload["output_complete"], false);
    assert!(terminal.payload["output_observed_bytes"].as_u64().unwrap() > 0);
    assert_eq!(sandbox.calls(), 1);
    assert!(sandbox.was_released());
    assert!(owned.session.close().await.unwrap().is_clean());
}

#[tokio::test]
async fn completion_gate_settles_live_background_before_absorbing_its_changes() {
    let workspace = tempfile::tempdir().unwrap();
    let sandbox = Arc::new(
        DeterministicBackgroundSandbox::new(workspace.path().to_path_buf(), "ready", 0, true)
            .with_write("gate.txt", b"changed", 0o600),
    );
    let owned = TestRun::in_workspace(workspace, Some(sandbox));
    let tool = BackgroundTool::default();
    let output = start(
        &tool,
        &owned.ctx,
        "gate-writer",
        "printf changed > gate.txt; printf 'ready\n'; sleep 30",
    )
    .await;
    assert!(output.success, "{}", output.content);
    let task = task(&tool, &owned.ctx, "gate-writer");
    let tail = tool.execute(&serde_json::json!({ "action": "tail", "name": "gate-writer", "wait_for": "ready", "timeout_ms": 3000 }), &owned.ctx).await.unwrap();
    assert_eq!(tail.metadata.unwrap()["found"], true);
    let mut ledger = crate::harness_loop::MutationLedger::default();
    ledger.observe_tool("background", 0, output.metadata.as_ref());
    let incomplete = tokio::time::timeout(
        Duration::from_secs(3),
        crate::harness_loop::absorb_open_workspace_children(
            &mut ledger,
            owned.workspace.path(),
            &tokio_util::sync::CancellationToken::new(),
        ),
    )
    .await
    .expect("completion must not deadlock on a live background process");
    assert!(!incomplete);
    assert!(!ledger.has_open_children());
    assert!(ledger.paths().any(|path| path == "gate.txt"));
    assert_eq!(task.status().as_deref(), Some("terminated by request"));
    owned.close().await;
}

#[tokio::test]
async fn stop_releases_admission_without_reusing_fact_identity() {
    let workspace = tempfile::tempdir().unwrap();
    let sandbox = Arc::new(DeterministicBackgroundSandbox::new(
        workspace.path().to_path_buf(),
        "ready",
        0,
        false,
    ));
    let owned = TestRun::in_workspace(workspace, Some(sandbox));
    let tool = BackgroundTool::default();
    assert!(
        start(&tool, &owned.ctx, "reusable", "printf first")
            .await
            .success
    );
    let first = task(&tool, &owned.ctx, "reusable");
    wait_settled(&first).await;
    assert!(tool.stop("reusable", &owned.ctx).await.unwrap().success);
    assert!(
        start(&tool, &owned.ctx, "reusable", "printf second")
            .await
            .success
    );
    let second = task(&tool, &owned.ctx, "reusable");
    wait_settled(&second).await;
    assert_ne!(first.task_id, second.task_id);
    let facts = owned.facts();
    assert_eq!(
        facts
            .iter()
            .filter(|fact| fact.payload["event"] == "exited")
            .count(),
        2
    );
    assert!(facts.iter().any(|fact| fact.payload["line"] == "ready-1"));
    assert!(facts.iter().any(|fact| fact.payload["line"] == "ready-2"));
    owned.close().await;
}

#[tokio::test]
async fn registry_background_registration_retains_the_session_tracker() {
    use crate::subagent_task_tracker::{InMemorySubagentTaskTracker, SubagentStatus};

    let workspace = tempfile::tempdir().unwrap();
    let root = workspace.path().to_path_buf();
    let tracker = Arc::new(InMemorySubagentTaskTracker::new());
    let sandbox = Arc::new(DeterministicBackgroundSandbox::new(
        root.clone(),
        "tracked",
        0,
        false,
    ));
    let owned = TestRun::in_workspace(workspace, Some(sandbox.clone()));
    let executor = crate::tools::ToolExecutor::new_with_background_tracker(
        root.to_string_lossy().into_owned(),
        crate::workspace::WorkspaceServices::local(&root),
        crate::tools::ArtifactStoreLimits::default(),
        None,
        Arc::clone(&tracker),
    );
    let registry = executor.registry();
    assert!(!registry.contains("background"));
    registry.set_sandbox(sandbox);
    let result = registry
        .execute_with_context(
            "background",
            &serde_json::json!({"action":"start","name":"tracked","command":"printf tracked"}),
            &owned.ctx,
        )
        .await
        .unwrap();
    assert_eq!(result.exit_code, 0, "{result:?}");
    tokio::time::timeout(Duration::from_secs(2), async {
        loop {
            let tasks = tracker.list().await;
            if tasks.len() == 1 && tasks[0].status == SubagentStatus::Completed {
                return;
            }
            tokio::time::sleep(Duration::from_millis(10)).await;
        }
    })
    .await
    .expect("the actual registered tool must publish completion into its session tracker");
    owned.close().await;
}

#[tokio::test]
async fn parallel_background_tasks_publish_lifecycle_and_stop_independently() {
    use crate::subagent_task_tracker::{InMemorySubagentTaskTracker, SubagentStatus};

    let workspace = tempfile::tempdir().unwrap();
    let tracker = Arc::new(InMemorySubagentTaskTracker::new());
    let (events, mut event_rx) = tokio::sync::broadcast::channel(32);
    let long_sandbox = Arc::new(DeterministicBackgroundSandbox::new(
        workspace.path().to_path_buf(),
        "long",
        0,
        true,
    ));
    let quick_sandbox = Arc::new(DeterministicBackgroundSandbox::new(
        workspace.path().to_path_buf(),
        "quick",
        7,
        false,
    ));
    let owned = TestRun::in_workspace(workspace, Some(long_sandbox));
    let mut long_ctx = owned.ctx.clone();
    long_ctx.agent_event_tx = Some(events);
    let mut quick_ctx = long_ctx.clone();
    quick_ctx.sandbox = Some(quick_sandbox);
    let tool = BackgroundTool::with_subagent_tracker(Arc::clone(&tracker));

    assert!(start(&tool, &long_ctx, "long", "sleep 30").await.success);
    assert!(start(&tool, &quick_ctx, "quick", "exit 7").await.success);
    let long = task(&tool, &long_ctx, "long");
    let quick = task(&tool, &quick_ctx, "quick");
    assert_ne!(long.task_id, quick.task_id);
    wait_settled(&quick).await;
    assert!(tool.stop("long", &long_ctx).await.unwrap().success);
    wait_settled(&long).await;

    let long_snapshot = tracker.get(&long.task_id).await.unwrap();
    assert_eq!(long_snapshot.status, SubagentStatus::Cancelled);
    assert!(long_snapshot.finished_ms.is_some());
    assert!(long_snapshot
        .progress
        .iter()
        .any(|entry| entry.metadata["command"] == "sleep 30"));
    let quick_snapshot = tracker.get(&quick.task_id).await.unwrap();
    assert_eq!(quick_snapshot.status, SubagentStatus::Failed);
    assert!(quick_snapshot.finished_ms.is_some());
    assert!(quick_snapshot
        .progress
        .iter()
        .any(|entry| entry.metadata["command"] == "exit 7" && entry.metadata["exitCode"] == 7));

    let mut terminal = Vec::new();
    while terminal.len() < 2 {
        let event = tokio::time::timeout(Duration::from_secs(2), event_rx.recv())
            .await
            .expect("background lifecycle event")
            .unwrap();
        if let crate::agent::AgentEvent::SubagentEnd {
            task_id, success, ..
        } = event
        {
            terminal.push((task_id, success));
        }
    }
    assert!(terminal.contains(&(long.task_id.clone(), false)));
    assert!(terminal.contains(&(quick.task_id.clone(), false)));
    owned.close().await;
}

#[cfg(unix)]
#[tokio::test]
async fn host_access_sandbox_runs_and_settles_background_tasks_and_tail_waits_for_new_output() {
    let workspace = tempfile::tempdir().unwrap();
    let root = workspace.path().to_path_buf();
    let host_sandbox: Arc<dyn BashSandbox> =
        Arc::new(crate::sandbox::host_access::HostAccessSandbox {
            runner: Arc::new(crate::workspace::LocalWorkspaceBackend::new(root.clone())),
        });
    assert!(host_sandbox.supports_background_execution());

    let owned = TestRun::in_workspace(workspace, Some(host_sandbox));
    let tool = BackgroundTool::default();

    let started = start(
        &tool,
        &owned.ctx,
        "host-bg",
        "sleep 0.15; printf 'host-bg-ready\\n'",
    )
    .await;
    assert!(started.success, "{}", started.content);

    // tail without wait_for must wait up to explicit timeout_ms for new output/exit.
    let tail = tool
        .execute(
            &serde_json::json!({
                "action": "tail",
                "name": "host-bg",
                "timeout_ms": 3000
            }),
            &owned.ctx,
        )
        .await
        .unwrap();
    assert!(tail.success, "{}", tail.content);
    assert!(
        tail.content.contains("host-bg-ready"),
        "tail with timeout_ms must wait for new output without wait_for: {}",
        tail.content
    );
    let bg_task = task(&tool, &owned.ctx, "host-bg");
    wait_settled(&bg_task).await;
    assert!(bg_task.failure().is_none(), "{:?}", bg_task.failure());

    let sleeper = start(&tool, &owned.ctx, "host-sleeper", "sleep 30").await;
    assert!(sleeper.success, "{}", sleeper.content);
    let sleeper_task = task(&tool, &owned.ctx, "host-sleeper");
    let stopped = tool.stop("host-sleeper", &owned.ctx).await.unwrap();
    assert!(stopped.success, "{}", stopped.content);
    wait_settled(&sleeper_task).await;
    assert!(
        sleeper_task.failure().is_none(),
        "{:?}",
        sleeper_task.failure()
    );
    assert_eq!(
        sleeper_task.status().as_deref(),
        Some("terminated by request")
    );
    owned.close().await;
}

struct BulkWriteBackgroundSandbox {
    root: std::path::PathBuf,
    file_count: usize,
}

#[async_trait]
impl BashSandbox for BulkWriteBackgroundSandbox {
    fn supports_background_execution(&self) -> bool {
        true
    }

    async fn exec_command(
        &self,
        _command: &str,
        _guest_workspace: &str,
    ) -> anyhow::Result<SandboxOutput> {
        unreachable!("background tool uses exec()")
    }

    async fn exec(&self, request: SandboxCommandRequest) -> anyhow::Result<SandboxExecutionOutput> {
        let out_dir = self.root.join("bulk-out");
        std::fs::create_dir_all(&out_dir)?;
        for idx in 0..self.file_count {
            std::fs::write(out_dir.join(format!("f{idx:05}.txt")), b"x")?;
        }
        if let Some(observer) = request.output_observer.as_deref() {
            observer.on_output_delta("bulk build ok\n").await;
            observer
                .on_output_complete(&CommandOutputSummary {
                    total_bytes: 14,
                    captured_bytes: 14,
                    truncated: false,
                    timed_out: false,
                })
                .await;
        }
        Ok(SandboxExecutionOutput {
            stdout: "bulk build ok\n".into(),
            stderr: String::new(),
            exit_code: 0,
            timed_out: false,
        })
    }

    async fn shutdown(&self) {}
}

#[tokio::test]
async fn background_budget_exceeded_build_writes_aligned_changed_paths_and_settles() {
    let workspace = tempfile::tempdir().unwrap();
    let root = workspace.path().to_path_buf();
    let sandbox: Arc<dyn BashSandbox> = Arc::new(BulkWriteBackgroundSandbox {
        root,
        file_count: aster_effect::MAX_TOOL_EFFECT_PATHS + 16,
    });
    let owned = TestRun::in_workspace(workspace, Some(sandbox));
    let tool = BackgroundTool::default();

    let started = start(&tool, &owned.ctx, "bulk-build", "build").await;
    assert!(started.success, "{}", started.content);
    let bg_task = task(&tool, &owned.ctx, "bulk-build");
    wait_settled(&bg_task).await;
    assert!(bg_task.failure().is_none(), "{:?}", bg_task.failure());

    let facts = owned.facts();
    let terminal = facts
        .iter()
        .find(|fact| fact.kind == "background.output" && fact.payload["event"] == "exited")
        .expect("background exited fact");
    let effects: aster_effect::ToolEffectObservationV1 =
        serde_json::from_value(terminal.payload["effects"].clone()).unwrap();
    assert!(effects.budget_exceeded);
    assert!(effects.changes.is_empty());
    assert_eq!(
        terminal.payload["changed_paths"]
            .as_array()
            .expect("changed_paths array")
            .len(),
        0,
        "changed_paths must align with effects.changes on budget_exceeded instead of dumping >4096 raw paths"
    );
    assert_eq!(terminal.payload["observation_incomplete"], false);
    assert_eq!(terminal.payload["process_settled"], true);
    owned.close().await;
}

/// Hanging opted-in background sandbox whose `exec()` never finishes until
/// dropped, exercising the outer renewable deadline + `BackendDropContract`.
struct HangingDropContractSandbox {
    dropped: Arc<std::sync::atomic::AtomicBool>,
}

#[async_trait]
impl BashSandbox for HangingDropContractSandbox {
    fn supports_background_execution(&self) -> bool {
        true
    }

    async fn exec_command(
        &self,
        _command: &str,
        _workspace: &str,
    ) -> anyhow::Result<SandboxOutput> {
        unreachable!("background tool uses exec()")
    }

    async fn exec(&self, request: SandboxCommandRequest) -> anyhow::Result<SandboxExecutionOutput> {
        struct DropGuard(Arc<std::sync::atomic::AtomicBool>);
        impl Drop for DropGuard {
            fn drop(&mut self) {
                self.0.store(true, std::sync::atomic::Ordering::SeqCst);
            }
        }
        let _guard = DropGuard(Arc::clone(&self.dropped));
        if let Some(observer) = request.output_observer.as_deref() {
            observer.on_output_delta("server listening\n").await;
        }
        std::future::pending::<()>().await;
        unreachable!()
    }

    async fn shutdown(&self) {}
}

#[tokio::test]
async fn outer_execution_timeout_settles_via_backend_drop_contract_without_session_debt() {
    let dropped = Arc::new(std::sync::atomic::AtomicBool::new(false));
    let sandbox: Arc<dyn BashSandbox> = Arc::new(HangingDropContractSandbox {
        dropped: Arc::clone(&dropped),
    });
    let owned = TestRun::new(Some(sandbox));
    let tool = BackgroundTool::default();

    let started = tool
        .execute(
            &serde_json::json!({
                "action": "start",
                "name": "dev-server",
                "command": "sleep 3600",
                "execution_timeout_ms": 1_000
            }),
            &owned.ctx,
        )
        .await
        .unwrap();
    assert!(started.success, "{}", started.content);
    let task_id = started.metadata.as_ref().unwrap()["workspace_child"]
        .as_str()
        .unwrap()
        .to_string();
    let bg_task = task(&tool, &owned.ctx, "dev-server");
    wait_settled(&bg_task).await;

    assert!(
        dropped.load(std::sync::atomic::Ordering::SeqCst),
        "outer timeout must invoke BackendDropContract via drop(execution)"
    );
    assert!(
        bg_task.failure().is_none(),
        "clean outer timeout must not record evidence failure: {:?}",
        bg_task.failure()
    );

    let facts = owned.facts();
    let terminal = facts
        .iter()
        .find(|fact| {
            fact.kind == "background.output"
                && fact.payload["event"] == "exited"
                && fact.payload["task_id"] == task_id
        })
        .expect("background exited fact");
    assert_eq!(terminal.payload["disposition"], "timed_out");
    assert_eq!(
        terminal.payload["process_settlement_basis"],
        "backend_drop_contract"
    );
    assert_eq!(terminal.payload["process_settled"], true);
    assert_eq!(terminal.payload["process_released"], true);
    assert_eq!(terminal.payload["timed_out"], true);
    assert_eq!(terminal.payload["cancelled"], false);
    assert_eq!(terminal.payload["output_complete"], false);
    assert_eq!(terminal.payload["exit_code"], serde_json::Value::Null);
    assert!(
        crate::fact_control::background_terminal_settled(&terminal.payload),
        "outer deadline timeout under BackendDropContract must settle cleanly: {}",
        terminal.payload
    );

    // Folded session debt must contain neither `background-evidence:<id>` nor
    // `workspace-child:<id>` when bound to the spawning `tool.result` fact.
    let unresolved_raw = crate::fact_control::unresolved_obligations(&facts);
    assert!(
        !unresolved_raw.contains(&format!("background-evidence:{task_id}")),
        "timed-out background task must not leave background-evidence debt: {unresolved_raw:?}"
    );
    assert!(
        !unresolved_raw.contains(&format!("workspace-child:{task_id}")),
        "timed-out background task must not leave workspace-child debt: {unresolved_raw:?}"
    );

    // Restarting the same background task name after a clean timeout must succeed.
    let restarted = tool
        .execute(
            &serde_json::json!({
                "action": "start",
                "name": "dev-server",
                "command": "sleep 3600",
                "execution_timeout_ms": 5_000
            }),
            &owned.ctx,
        )
        .await
        .unwrap();
    assert!(
        restarted.success,
        "restarting same name after clean timeout must succeed: {}",
        restarted.content
    );
    let stopped = tool
        .execute(
            &serde_json::json!({ "action": "stop", "name": "dev-server" }),
            &owned.ctx,
        )
        .await
        .unwrap();
    assert!(stopped.success, "{}", stopped.content);
    owned.close().await;
}

#[tokio::test]
async fn background_tail_reports_remaining_time_and_extend_renews_deadline_live() {
    let dropped = Arc::new(std::sync::atomic::AtomicBool::new(false));
    let sandbox: Arc<dyn BashSandbox> = Arc::new(HangingDropContractSandbox {
        dropped: Arc::clone(&dropped),
    });
    let owned = TestRun::new(Some(sandbox));
    let tool = BackgroundTool::default();

    let started = tool
        .execute(
            &serde_json::json!({
                "action": "start",
                "name": "renewable",
                "command": "sleep 3600",
                "execution_timeout_ms": 1_200
            }),
            &owned.ctx,
        )
        .await
        .unwrap();
    assert!(started.success, "{}", started.content);

    // Tail should report remaining_ms and expiry warning (< 5 min).
    let tailed = tool
        .execute(
            &serde_json::json!({
                "action": "tail",
                "name": "renewable",
                "wait_for": "server listening",
                "timeout_ms": 1_000
            }),
            &owned.ctx,
        )
        .await
        .unwrap();
    assert!(tailed.success, "{}", tailed.content);
    assert!(tailed.content.contains("remaining:"));
    assert!(tailed.content.contains("call background extend"));
    let remaining_before = tailed.metadata.as_ref().unwrap()["remaining_ms"]
        .as_u64()
        .expect("remaining_ms");
    assert!(remaining_before <= 1_200);

    // Extend deadline by 4 seconds before the original 1.2s deadline fires.
    let extended = tool
        .execute(
            &serde_json::json!({
                "action": "extend",
                "name": "renewable",
                "execution_timeout_ms": 4_000
            }),
            &owned.ctx,
        )
        .await
        .unwrap();
    assert!(extended.success, "{}", extended.content);
    let remaining_after = extended.metadata.as_ref().unwrap()["remaining_ms"]
        .as_u64()
        .expect("remaining_ms after extend");
    assert!(
        remaining_after > 3_000,
        "extended remaining_ms should exceed 3000ms, got {remaining_after}"
    );

    // Wait past the original 1.2s deadline and confirm the task is STILL alive!
    tokio::time::sleep(Duration::from_millis(1_500)).await;
    let bg_task = task(&tool, &owned.ctx, "renewable");
    assert!(
        bg_task.status().is_none() && !dropped.load(std::sync::atomic::Ordering::SeqCst),
        "extended background task must still be running past original 1.2s deadline"
    );

    let stopped = tool
        .execute(
            &serde_json::json!({ "action": "stop", "name": "renewable" }),
            &owned.ctx,
        )
        .await
        .unwrap();
    assert!(stopped.success, "{}", stopped.content);
    owned.close().await;
}

#[tokio::test]
async fn invalid_execution_timeout_ms_is_rejected_before_spawn() {
    let dropped = Arc::new(std::sync::atomic::AtomicBool::new(false));
    let sandbox: Arc<dyn BashSandbox> = Arc::new(HangingDropContractSandbox { dropped });
    let owned = TestRun::new(Some(sandbox));
    let tool = BackgroundTool::default();

    for bad in [
        serde_json::json!(0),
        serde_json::json!(500),
        serde_json::json!(BG_MAX_EXECUTION_TIMEOUT_MS + 1),
        serde_json::json!("1000"),
    ] {
        let out = tool
            .execute(
                &serde_json::json!({
                    "action": "start",
                    "name": "bad-timeout",
                    "command": "echo hi",
                    "execution_timeout_ms": bad
                }),
                &owned.ctx,
            )
            .await
            .unwrap();
        assert!(!out.success, "expected rejection for timeout={bad}");
        assert!(out.content.contains("execution_timeout_ms"));
    }
    owned.close().await;
}

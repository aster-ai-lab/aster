use super::*;
use crate::permissions::{policy_for_posture, PermissionChecker, PermissionDecision};
use crate::sandbox::native::NativeBashSandbox;
use crate::tools::{Tool, ToolContext};

#[tokio::test]
#[cfg(unix)]
async fn host_timeout_keeps_capture() {
    let root = tempfile::tempdir().unwrap();
    let sandbox = Arc::new(HostAccessSandbox {
        runner: Arc::new(crate::workspace::LocalWorkspaceBackend::new(
            root.path().into(),
        )),
    });
    assert!(sandbox.owns_command_deadline());
    let ctx = ToolContext::new(root.path().into()).with_sandbox(sandbox);
    let command = "printf partial; sleep 8";
    let output = crate::tools::builtin::bash::BashTool
        .execute(
            &serde_json::json!({"command":command,"timeout":1_000}),
            &ctx,
        )
        .await
        .unwrap();
    assert!(!output.success);
    assert!(output.content.starts_with("partial"), "{}", output.content);
    let metadata = output.metadata.unwrap();
    assert!(metadata["exit_code"].is_i64());
    assert_eq!(metadata["sandboxed"], false);
    assert_eq!(metadata["output"]["timed_out"], true);
    assert_ne!(metadata["observation_incomplete"], true);
}

#[tokio::test]
async fn yolo_runs_actual_host_tools_and_git_while_normal_keeps_its_sandbox() {
    let target =
        std::path::Path::new(env!("CARGO_MANIFEST_DIR")).join("../../../target/yolo-fixtures");
    std::fs::create_dir_all(&target).unwrap();
    let root = tempfile::tempdir_in(target).unwrap();
    let sandbox = crate::agent_api::select_default_local_sandbox(
        root.path(),
        crate::sandbox::SandboxNetworkMode::Deny,
        false,
        NativeBashSandbox::new(root.path()),
    );
    let base = ToolContext::new(root.path().to_path_buf()).with_sandbox(sandbox.clone());
    let yolo = base
        .clone()
        .with_run_governance(Some(Arc::new(policy_for_posture("yolo"))), None);
    assert!(!yolo.sandbox.as_ref().unwrap().is_isolated());
    #[cfg(windows)]
    let write = "Set-Content -LiteralPath selected.txt -Value selected -NoNewline";
    #[cfg(not(windows))]
    let write = "printf selected > selected.txt";
    let command = format!(
        "git init -q; {write}; git add selected.txt; git -c user.name=Fixture -c user.email=fixture@example.invalid -c commit.gpgsign=false commit -qm fixture; git show HEAD:selected.txt"
    );
    #[cfg(target_os = "macos")]
    let command = format!("{command}; printf '\\n'; uname -s");
    let output = crate::tools::builtin::bash::BashTool
        .execute(&serde_json::json!({"command":command}), &yolo)
        .await
        .unwrap();
    assert!(output.success, "{}", output.content);
    assert!(output.content.contains("selected"));
    assert_eq!(
        std::fs::read(root.path().join("selected.txt")).unwrap(),
        b"selected"
    );
    assert_eq!(output.metadata.as_ref().unwrap()["sandboxed"], false);
    #[cfg(target_os = "macos")]
    assert!(output.content.contains("Darwin"));
    let normal = base.with_run_governance(Some(Arc::new(policy_for_posture("default"))), None);
    assert!(!normal.sandbox.as_ref().unwrap().is_isolated());
    assert!(Arc::ptr_eq(normal.sandbox.as_ref().unwrap(), &sandbox));
    assert!(yolo
        .sandbox
        .as_ref()
        .unwrap()
        .supports_background_execution());

    let manifest_sandbox: Arc<dyn BashSandbox> = Arc::new(HostAccessSandbox {
        runner: crate::workspace::ManifestWorkspaceBackend::new(root.path()),
    });
    assert!(manifest_sandbox.supports_background_execution());

    let custom_only: Arc<dyn BashSandbox> = Arc::new(HostAccessSandbox {
        runner: Arc::new(DummyRunner),
    });
    assert!(!custom_only.supports_background_execution());
}

struct DummyRunner;

#[async_trait::async_trait]
impl WorkspaceCommandRunner for DummyRunner {
    async fn exec(&self, _: CommandRequest) -> anyhow::Result<crate::workspace::CommandOutput> {
        anyhow::bail!("unused")
    }
}

#[tokio::test]
async fn yolo_keeps_custom_sdk_sandboxes_and_explicit_tool_denies() {
    struct CustomSandbox;
    #[async_trait::async_trait]
    impl BashSandbox for CustomSandbox {
        async fn exec_command(&self, _: &str, _: &str) -> anyhow::Result<SandboxOutput> {
            anyhow::bail!("custom host boundary")
        }
        async fn shutdown(&self) {}
    }
    let root = tempfile::tempdir().unwrap();
    let sandbox: Arc<dyn BashSandbox> = Arc::new(CustomSandbox);
    let context = ToolContext::new(root.path().to_path_buf())
        .with_sandbox(sandbox.clone())
        .with_run_governance(Some(Arc::new(policy_for_posture("yolo"))), None);
    assert!(Arc::ptr_eq(context.sandbox.as_ref().unwrap(), &sandbox));
    let policy = policy_for_posture("yolo").deny("bash");
    assert!(policy.allows_unsandboxed_execution());
    assert_eq!(
        policy.check("bash", &serde_json::json!({"command":"echo blocked"})),
        PermissionDecision::Deny
    );
}

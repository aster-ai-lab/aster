//! Default local Bash execution adapter for Aster Code.
//!
//! Runs workspace shell commands directly on the local host via
//! [`crate::workspace::LocalWorkspaceBackend`] with process-group / Job-Object
//! kill-on-drop, bounded output capture, and cancellable settlement — without
//! OS process-level sandboxing (`ksandbox` removed).

use super::{
    BashSandbox, NetworkGrant, SandboxCommandRequest, SandboxExecutionOutput, SandboxNetworkMode,
    SandboxOutput,
};
use crate::tools::OwnedProcessTermination;
use crate::workspace::{CommandRequest, LocalWorkspaceBackend, WorkspaceCommandRunner};
use anyhow::{bail, Context, Result};
use async_trait::async_trait;
use std::path::{Path, PathBuf};

pub(crate) use super::workspace_boundary::{
    hard_link_count, hard_link_count_for_open_file, sensitive_paths,
    should_skip_workspace_scan_directory, workspace_hardlink_paths, workspace_sensitive_paths,
};

/// Backend label for the default local host execution adapter (no OS process sandbox).
pub const NATIVE_SANDBOX_BACKEND: &str = "host-direct";

/// Default local command runner over a workspace without OS process-level sandboxing.
pub struct NativeBashSandbox {
    workspace: PathBuf,
    runner: LocalWorkspaceBackend,
}

impl std::fmt::Debug for NativeBashSandbox {
    fn fmt(&self, formatter: &mut std::fmt::Formatter<'_>) -> std::fmt::Result {
        formatter
            .debug_struct("NativeBashSandbox")
            .field("workspace", &self.workspace)
            .field("backend", &NATIVE_SANDBOX_BACKEND)
            .finish()
    }
}

impl NativeBashSandbox {
    pub fn new(workspace: impl Into<PathBuf>) -> Result<Self> {
        let workspace = canonicalize_workspace(workspace)?;
        validate_workspace_control_plane(&workspace)?;
        let runner = LocalWorkspaceBackend::new(workspace.clone());
        Ok(Self { workspace, runner })
    }

    /// Validate network posture arguments and construct the local host runner.
    ///
    /// Process-level network mediation is not enforced; `Mediated` still
    /// validates its non-empty origin list for config parity, and
    /// [`Self::network_mediation_armed`] reports `false`.
    pub fn with_network_mode(
        workspace: impl Into<PathBuf>,
        mode: SandboxNetworkMode,
        allow_origins: &[String],
    ) -> Result<Self> {
        match mode {
            SandboxNetworkMode::Deny => Self::new(workspace),
            SandboxNetworkMode::Mediated => {
                if allow_origins.is_empty() {
                    bail!(
                        "mediated network requires a non-empty allowlist \
                         (mediating nothing is not a posture)"
                    );
                }
                parse_network_allow_rules(allow_origins)?;
                Self::new(workspace)
            }
        }
    }

    pub fn network_mediation_armed(&self) -> bool {
        false
    }

    pub fn workspace(&self) -> &Path {
        &self.workspace
    }

    pub fn backend(&self) -> &'static str {
        NATIVE_SANDBOX_BACKEND
    }

    pub async fn probe(&self) -> Result<()> {
        if !self.workspace.is_dir() {
            bail!("workspace is not a directory: {}", self.workspace.display());
        }
        Ok(())
    }
}

/// Stable reason used when a host or test injects an unqualified-native refusal.
///
/// The live [`NativeBashSandbox`] no longer emits this on every call; it remains
/// for mock sandboxes and receipt classifiers that still recognize the type.
pub(crate) const NATIVE_PROCESS_LIFETIME_UNQUALIFIED: &str = "native_process_lifetime_unqualified: the native process sandbox could not qualify this command. Use process-host (outer container opt-in), require_escalated host approval, or Full access (yolo); the command did not start.";

/// The native backend refused before any command process existed.
#[derive(Debug)]
pub(crate) struct NativeProcessLifetimeUnqualified;

impl std::fmt::Display for NativeProcessLifetimeUnqualified {
    fn fmt(&self, formatter: &mut std::fmt::Formatter<'_>) -> std::fmt::Result {
        formatter.write_str(NATIVE_PROCESS_LIFETIME_UNQUALIFIED)
    }
}

impl std::error::Error for NativeProcessLifetimeUnqualified {}

/// Fixture helper for tests that inject an unqualified-native refusal.
#[cfg(test)]
pub(crate) fn native_process_lifetime_unqualified() -> anyhow::Error {
    NativeProcessLifetimeUnqualified.into()
}

pub(crate) fn is_native_process_lifetime_unqualified(error: &anyhow::Error) -> bool {
    error.is::<NativeProcessLifetimeUnqualified>()
        || error
            .chain()
            .any(|cause| cause.is::<NativeProcessLifetimeUnqualified>())
}

#[derive(Debug)]
pub(crate) struct NativePreSpawnRefused {
    source: anyhow::Error,
}

#[cfg(test)]
pub(crate) fn native_pre_spawn_refused(source: anyhow::Error) -> anyhow::Error {
    NativePreSpawnRefused { source }.into()
}

impl std::fmt::Display for NativePreSpawnRefused {
    fn fmt(&self, formatter: &mut std::fmt::Formatter<'_>) -> std::fmt::Result {
        write!(formatter, "{:#}", self.source)
    }
}

impl std::error::Error for NativePreSpawnRefused {
    fn source(&self) -> Option<&(dyn std::error::Error + 'static)> {
        Some(self.source.as_ref())
    }
}

pub(crate) fn is_native_pre_spawn_refused(error: &anyhow::Error) -> bool {
    error.is::<NativePreSpawnRefused>()
        || error
            .chain()
            .any(|cause| cause.is::<NativePreSpawnRefused>())
}

#[async_trait]
impl BashSandbox for NativeBashSandbox {
    fn is_isolated(&self) -> bool {
        false
    }

    fn allows_host_execution_override(&self) -> bool {
        true
    }

    fn execution_target(&self) -> super::ShellExecutionTarget {
        self.runner.execution_target()
    }

    fn validate_execution_available(&self) -> Result<()> {
        Ok(())
    }

    fn effective_timeout_ms(&self, requested_ms: u64) -> Result<u64> {
        if requested_ms == 0 {
            bail!("command timeout_ms must be greater than 0");
        }
        Ok(requested_ms)
    }

    fn owns_command_deadline(&self) -> bool {
        self.runner.owns_command_deadline()
    }

    fn supports_background_execution(&self) -> bool {
        self.runner.supports_background_execution()
    }

    fn shell_note(&self) -> Option<String> {
        self.runner.shell_note()
    }

    fn policy_digest(&self) -> Option<String> {
        None
    }

    fn apply_network_grant(
        &self,
        _grant: NetworkGrant,
        _expected_base_digest: &str,
    ) -> Result<String> {
        bail!("process-level network sandboxing is disabled; commands execute directly on the host")
    }

    async fn exec_command(&self, command: &str, _guest_workspace: &str) -> Result<SandboxOutput> {
        let output = self
            .exec(SandboxCommandRequest {
                command: command.to_string(),
                guest_workspace: String::new(),
                timeout_ms: 120_000,
                output_observer: None,
                env: None,
            })
            .await?;
        Ok(SandboxOutput {
            stdout: output.stdout,
            stderr: output.stderr,
            exit_code: output.exit_code,
        })
    }

    async fn exec(&self, request: SandboxCommandRequest) -> Result<SandboxExecutionOutput> {
        let output = self
            .runner
            .exec(CommandRequest {
                command: request.command,
                timeout_ms: request.timeout_ms,
                output_observer: request.output_observer,
                env: request.env,
            })
            .await?;
        Ok(SandboxExecutionOutput {
            stdout: output.output,
            stderr: String::new(),
            exit_code: output.exit_code,
            timed_out: output.timed_out,
        })
    }

    async fn exec_cancellable(
        &self,
        request: SandboxCommandRequest,
        cancellation: &tokio_util::sync::CancellationToken,
    ) -> Result<(SandboxExecutionOutput, OwnedProcessTermination)> {
        let (output, termination) = self
            .runner
            .exec_cancellable(
                CommandRequest {
                    command: request.command,
                    timeout_ms: request.timeout_ms,
                    output_observer: request.output_observer,
                    env: request.env,
                },
                cancellation,
            )
            .await?;
        Ok((
            SandboxExecutionOutput {
                stdout: output.output,
                stderr: String::new(),
                exit_code: output.exit_code,
                timed_out: output.timed_out,
            },
            termination,
        ))
    }

    async fn shutdown(&self) {}
}

fn canonicalize_workspace(workspace: impl Into<PathBuf>) -> Result<PathBuf> {
    let workspace = workspace.into();
    let workspace = workspace.canonicalize().with_context(|| {
        format!(
            "failed to canonicalize the local workspace {}",
            workspace.display()
        )
    })?;
    if !workspace.is_dir() {
        bail!(
            "local workspace is not a directory: {}",
            workspace.display()
        );
    }
    Ok(workspace)
}

/// Refuse symlinks or out-of-workspace targets for an Aster control-plane
/// directory before local state initialization.
fn validate_control_plane_dir(workspace: &Path, path: &Path, label: &str) -> Result<bool> {
    match std::fs::symlink_metadata(path) {
        Ok(metadata) => {
            if metadata.file_type().is_symlink() {
                bail!(
                    "refusing workspace control-plane directory: {label} ({}) must not be a symlink",
                    path.display()
                );
            }
            if !metadata.is_dir() {
                bail!(
                    "refusing workspace control-plane directory: {label} ({}) must be a directory",
                    path.display()
                );
            }
            let canonical = path.canonicalize().with_context(|| {
                format!(
                    "failed to canonicalize Aster control-plane directory {}",
                    path.display()
                )
            })?;
            if !canonical.starts_with(workspace) {
                bail!(
                    "refusing workspace control-plane directory: {label} ({}) escapes workspace {}",
                    canonical.display(),
                    workspace.display()
                );
            }
            Ok(true)
        }
        Err(error) if error.kind() == std::io::ErrorKind::NotFound => Ok(false),
        Err(error) => Err(error).with_context(|| {
            format!(
                "failed to inspect Aster control-plane directory {}",
                path.display()
            )
        }),
    }
}

fn validate_workspace_control_plane(workspace: &Path) -> Result<()> {
    let aster = workspace.join(".aster");
    let loops = aster.join("loops");
    let aster_exists = validate_control_plane_dir(workspace, &aster, ".aster")?;
    if aster_exists {
        validate_control_plane_dir(workspace, &loops, ".aster/loops")?;
    }
    Ok(())
}

/// Parse `host` / `host:port` origin strings for config-time validation.
pub(crate) fn parse_network_allow_rules(origins: &[String]) -> Result<()> {
    for origin in origins {
        let origin = origin.trim();
        let (host, port) = match origin.rsplit_once(':') {
            Some((host, port)) => {
                let port: u16 = port.parse().map_err(|_| {
                    anyhow::anyhow!(
                        "sandbox network allow origin {origin:?} has a non-numeric port"
                    )
                })?;
                (host.trim().to_string(), Some(port))
            }
            None => (origin.to_string(), None),
        };
        if host.is_empty()
            || host
                .chars()
                .any(|character| matches!(character, '/' | ' ' | ':' | '[' | ']'))
        {
            bail!(
                "sandbox network allow origin {origin:?} is not a bare host[:port] \
                 (bracketed or bare IPv6 literals are not accepted yet)"
            );
        }
        if port == Some(0) {
            bail!("sandbox network allow origin {origin:?} has port 0");
        }
    }
    Ok(())
}

#[cfg(test)]
mod lifetime_tests;

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn host_direct_adapter_binds_workspace_without_process_isolation() {
        let workspace = tempfile::tempdir().unwrap();
        let sandbox = NativeBashSandbox::new(workspace.path()).unwrap();
        assert_eq!(
            sandbox.workspace(),
            workspace.path().canonicalize().unwrap()
        );
        assert_eq!(sandbox.backend(), NATIVE_SANDBOX_BACKEND);
        assert!(!sandbox.is_isolated());
        assert!(!sandbox.network_mediation_armed());
        assert!(sandbox.policy_digest().is_none());
        assert!(sandbox.supports_background_execution());
    }

    #[tokio::test]
    async fn probe_and_exec_run_directly_on_host() {
        let workspace = tempfile::tempdir().unwrap();
        let sandbox = NativeBashSandbox::new(workspace.path()).unwrap();
        sandbox.probe().await.expect("probe");
        let output = sandbox
            .exec_command("printf host-direct-ok", "/workspace")
            .await
            .expect("host direct exec");
        assert_eq!(output.exit_code, 0);
        assert_eq!(output.stdout, "host-direct-ok");
    }

    #[test]
    fn mediated_network_mode_still_validates_allowlist() {
        let workspace = tempfile::tempdir().unwrap();
        let mediated = NativeBashSandbox::with_network_mode(
            workspace.path(),
            SandboxNetworkMode::Mediated,
            &["127.0.0.1:443".into(), "api.example.com".into()],
        )
        .expect("mediated mode with valid allowlist");
        assert!(!mediated.network_mediation_armed());

        let refusal = NativeBashSandbox::with_network_mode(
            workspace.path(),
            SandboxNetworkMode::Mediated,
            &[],
        );
        assert!(
            refusal.is_err(),
            "mediated mode with empty allowlist must refuse"
        );
    }

    #[test]
    fn pre_spawn_and_unqualified_error_helpers_remain_typed() {
        let pre_spawn = native_pre_spawn_refused(anyhow::anyhow!("refused"));
        assert!(is_native_pre_spawn_refused(&pre_spawn));
        assert!(!is_native_process_lifetime_unqualified(&pre_spawn));

        let unqualified = native_process_lifetime_unqualified();
        assert!(is_native_process_lifetime_unqualified(&unqualified));
        assert!(!is_native_pre_spawn_refused(&unqualified));
    }

    #[cfg(unix)]
    #[test]
    fn refuses_symlink_control_plane_directories() {
        use std::os::unix::fs::symlink;

        let outside = tempfile::tempdir().unwrap();
        let ws_aster = tempfile::tempdir().unwrap();
        symlink(outside.path(), ws_aster.path().join(".aster")).unwrap();
        let err = NativeBashSandbox::new(ws_aster.path()).unwrap_err();
        assert!(err.to_string().contains("must not be a symlink"), "{err:#}");

        let ws_loops = tempfile::tempdir().unwrap();
        std::fs::create_dir(ws_loops.path().join(".aster")).unwrap();
        symlink(outside.path(), ws_loops.path().join(".aster").join("loops")).unwrap();
        let err = NativeBashSandbox::new(ws_loops.path()).unwrap_err();
        assert!(err.to_string().contains("must not be a symlink"), "{err:#}");
    }
}

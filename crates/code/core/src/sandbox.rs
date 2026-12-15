//! Shell execution adapter integration for bash tool execution.
//!
//! Local Aster Code sessions install [`native::NativeBashSandbox`] automatically,
//! routing workspace shell commands directly through
//! [`crate::workspace::LocalWorkspaceBackend`] with process-group / Job-Object
//! kill-on-drop, bounded output capture, and cancellable settlement — without
//! OS process-level sandboxing. Hosts may still inject a custom [`BashSandbox`].
//!
//! Non-local workspace backends retain their explicit command-runner contract.
//!
//! **Execution authority** is this module's [`BashSandbox`] adapters (or an
//! explicitly injected host backend). The `aster-confine` crate is an
//! API-compatibility stub: its `apply`/`install`/profile functions are no-ops
//! and it never confines, mediates or authorizes a command. Do not consult it
//! for policy and do not revive it as a backend.
//!
//! [`permission_profile`] holds the pure profile intersection and the stable
//! `sandbox.violation.*` codes that refusals carry in tool metadata.

use async_trait::async_trait;
use std::collections::HashMap;
use std::sync::Arc;

use crate::workspace::CommandOutputObserver;

pub(crate) mod host_access;
pub mod native;
pub mod permission_profile;
pub mod process_host;
pub(crate) mod workspace_boundary;

pub use permission_profile::{
    intersect_permission_profiles, intersect_profile_with_request, violation_code,
    violation_code_of, PermissionProfile, ProfileIntersectError, SandboxViolation,
    SandboxViolationCode,
};
pub use process_host::ProcessHostBashSandbox;
pub use workspace_boundary::{
    is_protected_workspace_path, PROTECTED_WORKSPACE_DIRECTORIES, PROTECTED_WORKSPACE_FILES,
};

pub(crate) use native::parse_network_allow_rules;

/// Closed set of sandbox network postures the product exposes.
///
/// `Deny` (the fail-closed default) keeps the baseline: sandboxed commands
/// have no network. `Mediated` arms the sandbox crate's Gate 4 stack — the
/// deny-by-default platform profile plus a loopback-only CONNECT mediator,
/// with `HTTP_PROXY`/`HTTPS_PROXY` (and `NO_PROXY=""`) forced into the
/// child environment so egress routes through mediation decisions instead
/// of escaping outright. Arming is an explicit host opt-in: it widens a
/// previously denied surface to AVAILABLE-through-mediation.
#[derive(Debug, Clone, Copy, Default, PartialEq, Eq, serde::Serialize, serde::Deserialize)]
#[serde(rename_all = "lowercase")]
pub enum SandboxNetworkMode {
    /// No network in the sandbox (baseline, unchanged).
    #[default]
    Deny,
    /// Gate 4 mediated egress: forced proxy through the loopback mediator.
    Mediated,
}

impl SandboxNetworkMode {
    pub fn parse(value: &str) -> anyhow::Result<Self> {
        match value.trim().to_ascii_lowercase().as_str() {
            "deny" => Ok(Self::Deny),
            "mediated" => Ok(Self::Mediated),
            other => anyhow::bail!(
                "sandbox network mode must be one of the closed set \
                 [deny, mediated]; got {other:?}"
            ),
        }
    }

    pub fn as_str(&self) -> &'static str {
        match self {
            Self::Deny => "deny",
            Self::Mediated => "mediated",
        }
    }
}

/// One approved network subject: `host` plus an optional port pin.
///
/// Exact-string semantics only — grants must not alias `localhost` with
/// `127.0.0.1` or hostnames with literal IPs.
#[derive(Debug, Clone, PartialEq, Eq)]
pub struct NetworkGrant {
    pub host: String,
    pub port: Option<u16>,
}

impl NetworkGrant {
    pub fn new(host: impl Into<String>, port: Option<u16>) -> anyhow::Result<Self> {
        let host = host.into();
        if host.is_empty() || host.contains(['/', '\\', ' ', '*', '?']) {
            anyhow::bail!("invalid network grant host: {host:?}");
        }
        Ok(Self { host, port })
    }
}

/// Output from running a command inside a sandbox.
pub struct SandboxOutput {
    /// Standard output bytes decoded as UTF-8.
    pub stdout: String,
    /// Standard error bytes decoded as UTF-8.
    pub stderr: String,
    /// Process exit code (0 = success).
    pub exit_code: i32,
}

/// Complete request passed to sandbox implementations that support the
/// execution controls used by the built-in `bash` tool.
///
/// The legacy [`BashSandbox::exec_command`] method remains the minimum
/// compatibility contract. New implementations should override
/// [`BashSandbox::exec`] so command timeouts, streaming output, and explicit
/// host-provided environment values are preserved inside the sandbox.
#[derive(Clone)]
pub struct SandboxCommandRequest {
    pub command: String,
    pub guest_workspace: String,
    pub timeout_ms: u64,
    pub output_observer: Option<Arc<dyn CommandOutputObserver>>,
    pub env: Option<Arc<HashMap<String, String>>>,
}

impl std::fmt::Debug for SandboxCommandRequest {
    fn fmt(&self, f: &mut std::fmt::Formatter<'_>) -> std::fmt::Result {
        f.debug_struct("SandboxCommandRequest")
            .field("command", &self.command)
            .field("guest_workspace", &self.guest_workspace)
            .field("timeout_ms", &self.timeout_ms)
            .field("output_observer", &self.output_observer.is_some())
            .field("env", &self.env.as_ref().map(|env| env.len()))
            .finish()
    }
}

/// Output from the extended sandbox execution contract.
pub struct SandboxExecutionOutput {
    pub stdout: String,
    pub stderr: String,
    pub exit_code: i32,
    pub timed_out: bool,
}

impl From<SandboxOutput> for SandboxExecutionOutput {
    fn from(output: SandboxOutput) -> Self {
        Self {
            stdout: output.stdout,
            stderr: output.stderr,
            exit_code: output.exit_code,
            timed_out: false,
        }
    }
}

// ============================================================================
// BashSandbox trait
// ============================================================================

/// OS/shell selected by a bound command executor, without granting execution.
/// Custom executors that do not report this fact remain unknown.
#[derive(Debug, Clone, Copy, Default, PartialEq, Eq)]
#[non_exhaustive]
pub enum ShellExecutionTarget {
    #[default]
    Unknown,
    HostBash,
    HostPowerShell,
    LinuxGuestBash,
    LinuxGuestSh,
}

impl ShellExecutionTarget {
    pub fn parse(value: &str) -> anyhow::Result<Self> {
        match value {
            "unknown" => Ok(Self::Unknown),
            "host_bash" => Ok(Self::HostBash),
            "host_powershell" => Ok(Self::HostPowerShell),
            "linux_guest_bash" => Ok(Self::LinuxGuestBash),
            "linux_guest_sh" => Ok(Self::LinuxGuestSh),
            _ => anyhow::bail!(
                "shell execution target must be one of [unknown, host_bash, host_powershell, linux_guest_bash, linux_guest_sh]; got {value:?}"
            ),
        }
    }

    pub const fn as_str(self) -> &'static str {
        match self {
            Self::Unknown => "unknown",
            Self::HostBash => "host_bash",
            Self::HostPowerShell => "host_powershell",
            Self::LinuxGuestBash => "linux_guest_bash",
            Self::LinuxGuestSh => "linux_guest_sh",
        }
    }

    pub(crate) const fn local_host_shell() -> Self {
        if cfg!(windows) {
            Self::HostPowerShell
        } else {
            Self::HostBash
        }
    }
}

/// Abstraction over sandbox bash execution used by the `bash` built-in tool.
///
/// Implement this trait to replace the native sandbox with a custom backend.
/// The host application constructs the implementation and passes it to the
/// session via [`crate::SessionOptions::with_sandbox_handle`].
#[async_trait]
pub trait BashSandbox: Send + Sync {
    /// Product defaults may be replaced by the host's explicit YOLO mode.
    /// Custom SDK sandboxes remain authoritative unless they opt in.
    fn allows_host_execution_override(&self) -> bool {
        false
    }

    /// Whether execution is isolated from the host environment.
    fn is_isolated(&self) -> bool {
        true
    }

    /// Report the configured execution target without executing or probing it.
    /// This fact does not establish availability or permission to run a command.
    fn execution_target(&self) -> ShellExecutionTarget {
        ShellExecutionTarget::Unknown
    }

    /// Edition note for the already resolved launcher. The default is empty.
    /// Rendering this note must not start a process.
    fn shell_note(&self) -> Option<String> {
        None
    }

    /// Check whether this backend can admit command execution without starting
    /// a process or producing effects. A refusal is a known unexecuted call,
    /// rather than an execution whose terminal state is unknown. Implementations
    /// must still enforce the same boundary inside their execution methods.
    fn validate_execution_available(&self) -> anyhow::Result<()> {
        Ok(())
    }

    /// Resolve the backend's effective command timeout without starting execution.
    /// Backends with a stricter policy report that budget for timeout diagnostics.
    fn effective_timeout_ms(&self, requested_ms: u64) -> anyhow::Result<u64> {
        Ok(requested_ms)
    }

    /// Enforce the command deadline and finish owned cleanup before returning.
    /// Opting in keeps the caller's watchdog from dropping that cleanup future.
    fn owns_command_deadline(&self) -> bool {
        false
    }

    /// Execute a shell command inside the sandbox.
    ///
    /// * `command` — the shell command string (passed as `bash -c <command>`).
    /// * `guest_workspace` — the workspace path expected by a custom guest
    ///   backend (for example, `"/workspace"`). The Aster native backend uses its
    ///   canonical host workspace instead.
    async fn exec_command(
        &self,
        command: &str,
        guest_workspace: &str,
    ) -> anyhow::Result<SandboxOutput>;

    /// Execute a command with the complete host tool contract.
    ///
    /// Existing implementations inherit a compatibility adapter that delegates
    /// to [`Self::exec_command`]. Sandboxes that spawn a real process should
    /// override this method so timeout and output-stream semantics are not
    /// silently lost. Unless [`Self::owns_command_deadline`] opts in, the
    /// built-in `bash` tool enforces `timeout_ms` by dropping this future.
    /// Implementations must terminate or contain child processes when their
    /// execution future is cancelled.
    async fn exec(&self, request: SandboxCommandRequest) -> anyhow::Result<SandboxExecutionOutput> {
        self.exec_command(&request.command, &request.guest_workspace)
            .await
            .map(Into::into)
    }

    /// Return an original execution result during cooperative cancellation.
    /// `Cancelled` requires owned cleanup and an observed original exit code.
    /// The default preserves custom backends whose cancellation is drop-only.
    async fn exec_cancellable(
        &self,
        request: SandboxCommandRequest,
        _cancellation: &tokio_util::sync::CancellationToken,
    ) -> anyhow::Result<(
        SandboxExecutionOutput,
        crate::tools::OwnedProcessTermination,
    )> {
        let output = self.exec(request).await?;
        let termination = if output.timed_out {
            crate::tools::OwnedProcessTermination::TimedOut
        } else {
            crate::tools::OwnedProcessTermination::Completed
        };
        Ok((output, termination))
    }

    /// Additional time to settle an executor's startup and owned cleanup.
    fn execution_overhead_ms(&self) -> u64 {
        0
    }

    /// Whether [`Self::exec`] supports Run-owned background execution.
    ///
    /// Opting in promises streaming output, final capture accounting, and
    /// termination of the command and its descendants when the execution
    /// future is dropped. The legacy adapter cannot prove these guarantees
    /// and therefore refuses background execution by default.
    fn supports_background_execution(&self) -> bool {
        false
    }

    /// Shut down the sandbox (best-effort, infallible from caller's perspective).
    async fn shutdown(&self);

    /// Snapshot of the active policy digest for grant lineage, when the
    /// backend supports host-approved grants.
    fn policy_digest(&self) -> Option<String> {
        None
    }

    /// Apply a host-approved network grant: the only sanctioned broadening
    /// path. `expected_base_digest` pins the approval to the exact policy the
    /// user confirmed against. The default refuses: custom backends opt in
    /// explicitly.
    fn apply_network_grant(
        &self,
        _grant: NetworkGrant,
        _expected_base_digest: &str,
    ) -> anyhow::Result<String> {
        anyhow::bail!("this sandbox backend does not support policy grants")
    }
}

// ============================================================================
// Tests
// ============================================================================

#[cfg(test)]
mod tests {
    use super::*;
    use crate::agent_api::SessionOptions;
    use std::sync::Arc;

    struct MockSandbox {
        output: String,
        exit_code: i32,
    }

    #[async_trait]
    impl BashSandbox for MockSandbox {
        async fn exec_command(
            &self,
            _command: &str,
            _guest_workspace: &str,
        ) -> anyhow::Result<SandboxOutput> {
            Ok(SandboxOutput {
                stdout: self.output.clone(),
                stderr: String::new(),
                exit_code: self.exit_code,
            })
        }

        async fn shutdown(&self) {}
    }

    #[tokio::test]
    async fn test_mock_sandbox_success() {
        let sandbox = MockSandbox {
            output: "hello sandbox\n".into(),
            exit_code: 0,
        };
        let result = sandbox
            .exec_command("echo hello sandbox", "/workspace")
            .await
            .unwrap();
        assert_eq!(result.stdout, "hello sandbox\n");
        assert_eq!(result.exit_code, 0);
        assert!(result.stderr.is_empty());
    }

    #[tokio::test]
    async fn test_mock_sandbox_nonzero_exit() {
        let sandbox = MockSandbox {
            output: String::new(),
            exit_code: 127,
        };
        let result = sandbox
            .exec_command("nonexistent_cmd", "/workspace")
            .await
            .unwrap();
        assert_eq!(result.exit_code, 127);
    }

    #[tokio::test]
    async fn test_bash_sandbox_is_arc_send_sync() {
        let sandbox: Arc<dyn BashSandbox> = Arc::new(MockSandbox {
            output: "ok".into(),
            exit_code: 0,
        });
        let result = sandbox.exec_command("true", "/workspace").await.unwrap();
        assert_eq!(result.exit_code, 0);
    }

    #[test]
    fn protected_workspace_paths_cover_control_metadata_cross_platform() {
        for path in [
            ".git/config",
            "./.aster/permissions.acl",
            ".AGENTS/worker.acl",
            ".codex\\config",
            ".Claude/settings.json",
            ".vscode/tasks.json",
            ".idea/workspace.xml",
            ".gitmodules",
            ".MCP.JSON",
        ] {
            assert!(
                is_protected_workspace_path(path),
                "{path} should require explicit host authorization"
            );
        }
        for path in [
            "src/lib.rs",
            "nested/.git/config",
            "AGENTS.md",
            "../.git/config",
        ] {
            assert!(
                !is_protected_workspace_path(path),
                "{path} should be handled by another boundary or remain ordinary"
            );
        }
    }

    #[test]
    fn sandbox_network_mode_parse_names_the_closed_set() {
        assert_eq!(
            SandboxNetworkMode::parse("deny").unwrap(),
            SandboxNetworkMode::Deny
        );
        assert_eq!(
            SandboxNetworkMode::parse(" Mediated ").unwrap(),
            SandboxNetworkMode::Mediated
        );
        let error = SandboxNetworkMode::parse("open").unwrap_err();
        let message = error.to_string();
        assert!(message.contains("closed set"), "got: {message}");
        assert!(
            message.contains("deny") && message.contains("mediated"),
            "got: {message}"
        );
    }

    #[test]
    fn sandbox_network_mode_default_is_deny() {
        assert_eq!(
            SessionOptions::new().sandbox_network,
            SandboxNetworkMode::Deny
        );
        assert_eq!(
            SessionOptions::new()
                .with_sandbox_network_mode(SandboxNetworkMode::Mediated)
                .sandbox_network,
            SandboxNetworkMode::Mediated
        );
        assert_eq!(SandboxNetworkMode::Deny.as_str(), "deny");
        assert_eq!(SandboxNetworkMode::Mediated.as_str(), "mediated");
    }
}

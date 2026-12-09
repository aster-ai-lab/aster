//! Native bash sandbox adapter for Aster Code.
//!
//! Wraps [`ksandbox::NativeSandbox`] so local sessions get a real OS process
//! boundary (Seatbelt / namespaces / AppContainer) without depending on kbox
//! MicroVM. Construction fails closed when the platform backend cannot start;
//! callers then fall back to process-host (opt-in) or unavailable.

use super::{
    BashSandbox, NetworkGrant, SandboxCommandRequest, SandboxExecutionOutput, SandboxNetworkMode,
    SandboxOutput,
};
use crate::tools::OwnedProcessTermination;
use anyhow::{bail, Context, Result};
use async_trait::async_trait;
use ksandbox::{
    AccessDecision, AuditSurface, CommandRequest, NativeSandbox, NetworkAllowRule, OutputObserver,
    OutputSummary, PathRule, ReasonCode, ResolvedResourceBudget, SandboxPolicy,
};
use std::path::{Path, PathBuf};
use std::sync::Arc;

pub(crate) use super::workspace_boundary::{
    hard_link_count, hard_link_count_for_open_file, sensitive_paths,
    should_skip_workspace_scan_directory, workspace_hardlink_paths, workspace_sensitive_paths,
};

/// Backend label from the bound ksandbox platform (e.g. `macos-seatbelt`).
pub const NATIVE_SANDBOX_BACKEND: &str = ksandbox::NATIVE_SANDBOX_BACKEND;

/// Fail-closed native sandbox: ksandbox process isolation over a workspace.
#[derive(Debug)]
pub struct NativeBashSandbox {
    inner: NativeSandbox,
    mediated: bool,
    policy_compile: tokio::sync::Mutex<()>,
}

impl NativeBashSandbox {
    pub fn new(workspace: impl Into<PathBuf>) -> Result<Self> {
        let workspace = canonicalize_workspace(workspace)?;
        let policy = aster_bash_policy(&workspace)?;
        Ok(Self {
            inner: NativeSandbox::with_policy(workspace, policy)?,
            mediated: false,
            policy_compile: tokio::sync::Mutex::new(()),
        })
    }

    /// Deny baseline, or mediated egress with a non-empty allowlist.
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
                let workspace = canonicalize_workspace(workspace)?;
                let allow = parse_network_allow_rule_list(allow_origins)?;
                let mut policy = aster_bash_policy(&workspace)?;
                policy.features.mediated_network = true;
                policy.network.allow = allow;
                Ok(Self {
                    inner: NativeSandbox::with_policy(workspace, policy)?,
                    mediated: true,
                    policy_compile: tokio::sync::Mutex::new(()),
                })
            }
        }
    }

    pub fn network_mediation_armed(&self) -> bool {
        self.mediated && self.inner.policy().features.mediated_network
    }

    pub fn workspace(&self) -> &Path {
        self.inner.workspace()
    }

    pub fn backend(&self) -> &'static str {
        self.inner.backend()
    }

    pub async fn probe(&self) -> Result<()> {
        self.inner.probe().await
    }

    fn audit_snapshot_with_total(audit: &ksandbox::AuditLog) -> (Vec<ksandbox::AuditEvent>, u64) {
        for _ in 0..4 {
            let before = audit.dropped();
            let events = audit.snapshot();
            let after = audit.dropped();
            if before == after {
                let total = after.saturating_add(events.len() as u64);
                return (events, total);
            }
        }
        let dropped = audit.dropped();
        let events = audit.snapshot();
        let total = dropped.saturating_add(events.len() as u64);
        (events, total)
    }

    fn new_compile_decision(&self, cursor_total: u64) -> Option<AccessDecision> {
        let audit = self.inner.audit_log();
        let (events, current_total) = Self::audit_snapshot_with_total(audit);
        let added_count = current_total.saturating_sub(cursor_total);
        if added_count == 0 {
            return None;
        }
        // If more events arrived than the ring capacity, the initial PolicyCompile
        // event was already evicted — treat compile as past so we never hold
        // `policy_compile` for the command's full lifetime.
        if added_count > events.len() as u64 {
            return Some(AccessDecision::Allow);
        }
        let start = events
            .len()
            .saturating_sub(usize::try_from(added_count).unwrap_or(usize::MAX));
        let added = &events[start..];
        added.iter().rev().find_map(|event| {
            match (event.surface, event.decision, event.reason_code) {
                (AuditSurface::PolicyCompile, AccessDecision::Allow, ReasonCode::PolicyAllow) => {
                    Some(AccessDecision::Allow)
                }
                (
                    AuditSurface::PolicyCompile,
                    AccessDecision::Deny,
                    ReasonCode::CompileOverlayRejected,
                ) => Some(AccessDecision::Deny),
                _ => None,
            }
        })
    }

    async fn execute_native<T>(
        &self,
        execution: impl std::future::Future<Output = Result<T>>,
    ) -> Result<T> {
        self.execute_native_with_cancel(execution, None).await
    }

    async fn execute_native_with_cancel<T>(
        &self,
        execution: impl std::future::Future<Output = Result<T>>,
        cancellation: Option<&tokio_util::sync::CancellationToken>,
    ) -> Result<T> {
        // Only policy compilation is serialized. Allow waiting callers to cancel
        // cleanly and bound compile-lock retention to 2s so a missed/evicted
        // PolicyCompile event can never serialize concurrent commands for 1 hour.
        let mut compile_guard = match cancellation {
            Some(token) => tokio::select! {
                biased;
                _ = token.cancelled() => {
                    anyhow::bail!("sandbox command cancelled while awaiting policy compilation");
                }
                guard = self.policy_compile.lock() => Some(guard),
            },
            None => Some(self.policy_compile.lock().await),
        };
        let compile_lock_deadline = tokio::time::Instant::now() + std::time::Duration::from_secs(2);
        let (_, cursor_total) = Self::audit_snapshot_with_total(self.inner.audit_log());
        tokio::pin!(execution);
        loop {
            if compile_guard.is_some()
                && (self.new_compile_decision(cursor_total) == Some(AccessDecision::Allow)
                    || tokio::time::Instant::now() >= compile_lock_deadline)
            {
                compile_guard = None;
            }
            if compile_guard.is_none() {
                return execution.await;
            }
            tokio::select! {
                result = &mut execution => {
                    if self.new_compile_decision(cursor_total) == Some(AccessDecision::Deny) {
                        return result.map_err(|source| NativePreSpawnRefused { source }.into());
                    }
                    return result;
                }
                _ = tokio::time::sleep(std::time::Duration::from_millis(10)) => {}
            }
        }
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

struct BridgedOutputObserver {
    inner: Arc<dyn crate::workspace::CommandOutputObserver>,
}

#[async_trait]
impl OutputObserver for BridgedOutputObserver {
    async fn on_output_delta(&self, delta: &str) {
        self.inner.on_output_delta(delta).await;
    }

    async fn on_output_complete(&self, summary: &OutputSummary) {
        self.inner
            .on_output_complete(&crate::workspace::CommandOutputSummary {
                total_bytes: summary.total_bytes,
                captured_bytes: summary.captured_bytes,
                truncated: summary.truncated,
                timed_out: summary.timed_out,
            })
            .await;
    }
}

#[async_trait]
impl BashSandbox for NativeBashSandbox {
    fn allows_host_execution_override(&self) -> bool {
        true
    }

    fn execution_target(&self) -> super::ShellExecutionTarget {
        super::ShellExecutionTarget::local_host_shell()
    }

    fn validate_execution_available(&self) -> Result<()> {
        Ok(())
    }

    fn effective_timeout_ms(&self, requested_ms: u64) -> Result<u64> {
        ResolvedResourceBudget::resolve(&self.inner.policy().resources, requested_ms)
            .map(|budget| budget.timeout_ms)
    }

    fn owns_command_deadline(&self) -> bool {
        true
    }

    fn supports_background_execution(&self) -> bool {
        // Process-group kill-on-drop and bounded capture. macOS Seatbelt does
        // not reclaim setsid() descendants; escape suites record that gap
        // without withdrawing ordinary background admission.
        true
    }

    fn shell_note(&self) -> Option<String> {
        if cfg!(target_os = "macos") {
            Some(
                "macos-seatbelt: process-group kill-on-drop; setsid descendants are not reclaimed"
                    .into(),
            )
        } else {
            None
        }
    }

    fn policy_digest(&self) -> Option<String> {
        Some(self.inner.policy_digest())
    }

    fn apply_network_grant(
        &self,
        grant: NetworkGrant,
        expected_base_digest: &str,
    ) -> Result<String> {
        let grant = ksandbox::NetworkGrant::new(grant.host, grant.port)?;
        self.inner.apply_network_grant(grant, expected_base_digest)
    }

    async fn exec_command(&self, command: &str, _guest_workspace: &str) -> Result<SandboxOutput> {
        let output = self
            .execute_native(self.inner.exec_command(command))
            .await?;
        Ok(SandboxOutput {
            stdout: output.stdout,
            stderr: output.stderr,
            exit_code: output.exit_code,
        })
    }

    async fn exec(&self, request: SandboxCommandRequest) -> Result<SandboxExecutionOutput> {
        let output_observer = request.output_observer.map(|observer| {
            Arc::new(BridgedOutputObserver { inner: observer }) as Arc<dyn OutputObserver>
        });
        let output = self
            .execute_native(self.inner.execute(CommandRequest {
                command: request.command,
                timeout_ms: request.timeout_ms,
                output_observer,
                env: request.env,
            }))
            .await?;
        Ok(SandboxExecutionOutput {
            stdout: output.stdout,
            stderr: output.stderr,
            exit_code: output.exit_code,
            timed_out: output.timed_out,
        })
    }

    async fn exec_cancellable(
        &self,
        request: SandboxCommandRequest,
        cancellation: &tokio_util::sync::CancellationToken,
    ) -> Result<(SandboxExecutionOutput, OwnedProcessTermination)> {
        let output_observer = request.output_observer.map(|observer| {
            Arc::new(BridgedOutputObserver { inner: observer }) as Arc<dyn OutputObserver>
        });
        let (output, termination) = self
            .execute_native_with_cancel(
                self.inner.execute_cancellable(
                    CommandRequest {
                        command: request.command,
                        timeout_ms: request.timeout_ms,
                        output_observer,
                        env: request.env,
                    },
                    cancellation.cancelled(),
                ),
                Some(cancellation),
            )
            .await?;
        let termination = match termination {
            ksandbox::CommandTermination::Completed => OwnedProcessTermination::Completed,
            ksandbox::CommandTermination::TimedOut => OwnedProcessTermination::TimedOut,
            ksandbox::CommandTermination::Cancelled => OwnedProcessTermination::Cancelled,
        };
        Ok((
            SandboxExecutionOutput {
                stdout: output.stdout,
                stderr: output.stderr,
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
            "failed to canonicalize the native sandbox workspace {}",
            workspace.display()
        )
    })?;
    if !workspace.is_dir() {
        bail!(
            "native sandbox workspace is not a directory: {}",
            workspace.display()
        );
    }
    Ok(workspace)
}

/// Refuse symlinks or out-of-workspace targets for an Aster control-plane
/// directory before `create_dir_all` or adding a `write_exceptions` rule.
fn validate_control_plane_dir(workspace: &Path, path: &Path, label: &str) -> Result<bool> {
    match std::fs::symlink_metadata(path) {
        Ok(metadata) => {
            if metadata.file_type().is_symlink() {
                bail!(
                    "refusing native sandbox policy: {label} ({}) must not be a symlink",
                    path.display()
                );
            }
            if !metadata.is_dir() {
                bail!(
                    "refusing native sandbox policy: {label} ({}) must be a directory",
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
                    "refusing native sandbox policy: {label} ({}) escapes workspace {}",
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

/// Aster control-plane overlay on the ksandbox baseline.
///
/// ksandbox protects `.kbox`; Aster's durable control plane is `.aster`.
/// Existing Aster protected directories are write-denied when present; `.aster`
/// is materialised only when harness state belongs inside the workspace.
fn aster_bash_policy(workspace: &Path) -> Result<SandboxPolicy> {
    let workspace = canonicalize_workspace(workspace)?;
    let mut policy = SandboxPolicy::kbash_baseline();
    let aster = workspace.join(".aster");
    let loops = aster.join("loops");
    let mut aster_exists = validate_control_plane_dir(&workspace, &aster, ".aster")?;
    let local_state = crate::state_root::state_root_override().is_none();
    if local_state {
        if aster_exists {
            validate_control_plane_dir(&workspace, &loops, ".aster/loops")?;
        }
        std::fs::create_dir_all(&loops).with_context(|| {
            format!(
                "failed to create Aster control-plane carve-out {}",
                loops.display()
            )
        })?;
        aster_exists = validate_control_plane_dir(&workspace, &aster, ".aster")?;
        validate_control_plane_dir(&workspace, &loops, ".aster/loops")?;
        policy
            .filesystem
            .write_exceptions
            .push(PathRule::Exact(".aster/loops".into()));
    }
    if aster_exists {
        policy
            .filesystem
            .deny_write
            .push(PathRule::Exact(".aster".into()));
    }

    for name in super::PROTECTED_WORKSPACE_DIRECTORIES {
        if name.eq_ignore_ascii_case(".aster") {
            continue;
        }
        if workspace.join(name).exists() {
            policy
                .filesystem
                .deny_write
                .push(PathRule::Exact((*name).into()));
        }
    }
    for name in super::PROTECTED_WORKSPACE_FILES {
        if workspace.join(name).exists() {
            policy
                .filesystem
                .deny_write
                .push(PathRule::Exact((*name).into()));
        }
    }
    Ok(policy)
}

/// Parse `host` / `host:port` origin strings for config-time validation.
pub(crate) fn parse_network_allow_rules(origins: &[String]) -> Result<()> {
    parse_network_allow_rule_list(origins).map(|_| ())
}

fn parse_network_allow_rule_list(origins: &[String]) -> Result<Vec<NetworkAllowRule>> {
    let mut rules = Vec::with_capacity(origins.len());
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
        rules.push(NetworkAllowRule {
            host,
            port,
            path_prefix: None,
        });
    }
    Ok(rules)
}

#[cfg(test)]
mod lifetime_tests;

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn native_backend_constructs_and_exposes_workspace() {
        let workspace = tempfile::tempdir().unwrap();
        let sandbox = NativeBashSandbox::new(workspace.path()).unwrap();
        assert_eq!(
            sandbox.workspace(),
            workspace.path().canonicalize().unwrap()
        );
        assert_eq!(sandbox.backend(), NATIVE_SANDBOX_BACKEND);
        assert!(!sandbox.network_mediation_armed());
        assert!(sandbox.policy_digest().is_some());
        #[cfg(target_os = "macos")]
        assert!(sandbox
            .shell_note()
            .is_some_and(|note| note.contains("setsid")));
        #[cfg(not(target_os = "macos"))]
        assert!(sandbox.shell_note().is_none());
    }

    #[tokio::test]
    async fn probe_and_exec_run_inside_ksandbox() {
        let workspace = tempfile::tempdir().unwrap();
        let sandbox = NativeBashSandbox::new(workspace.path()).unwrap();
        sandbox.probe().await.expect("ksandbox probe");

        let output = sandbox
            .exec_command("printf ksandbox-ok", "/workspace")
            .await
            .expect("ksandbox exec");
        assert_eq!(output.exit_code, 0);
        assert_eq!(output.stdout, "ksandbox-ok");
    }

    #[tokio::test]
    async fn aster_control_plane_write_is_denied() {
        let workspace = tempfile::tempdir().unwrap();
        let sandbox = NativeBashSandbox::new(workspace.path()).unwrap();
        let output = sandbox
            .exec_command("printf leak > .aster/host-leak", "/workspace")
            .await
            .expect("command starts under ksandbox");
        assert_ne!(output.exit_code, 0, "stderr={}", output.stderr);
        assert!(!workspace.path().join(".aster/host-leak").exists());
    }

    #[test]
    fn mediated_mode_arms_allowlist() {
        let workspace = tempfile::tempdir().unwrap();
        let mediated = NativeBashSandbox::with_network_mode(
            workspace.path(),
            SandboxNetworkMode::Mediated,
            &[
                "registry.example".to_string(),
                "packages.internal:8443".to_string(),
            ],
        )
        .unwrap();
        assert!(mediated.network_mediation_armed());

        let refusal = NativeBashSandbox::with_network_mode(
            workspace.path(),
            SandboxNetworkMode::Mediated,
            &[],
        )
        .unwrap_err();
        assert!(
            format!("{refusal:#}").contains("allow"),
            "refusal names the allowlist: {refusal:#}"
        );
    }

    fn record_compile(sandbox: &NativeBashSandbox, decision: AccessDecision) {
        let reason_code = match decision {
            AccessDecision::Allow => ReasonCode::PolicyAllow,
            AccessDecision::Deny => ReasonCode::CompileOverlayRejected,
        };
        sandbox
            .inner
            .audit_log()
            .record(ksandbox::AuditEvent::from_parts(
                ksandbox::AuditEventParts {
                    session_id: sandbox.inner.session_id().into(),
                    command_id: "test-command".into(),
                    policy_digest: sandbox.inner.policy_digest(),
                    backend: sandbox.inner.backend().into(),
                    surface: AuditSurface::PolicyCompile,
                    decision,
                    reason_code,
                    target_redacted: "test".into(),
                },
            ));
    }

    #[tokio::test]
    async fn native_compile_gate_releases_after_allow_and_requires_a_new_denial() {
        let workspace = tempfile::tempdir().unwrap();
        let sandbox = NativeBashSandbox::new(workspace.path()).unwrap();
        let error = sandbox
            .execute_native(async { Err::<(), _>(anyhow::anyhow!("post-spawn capture failed")) })
            .await
            .unwrap_err();
        assert!(!is_native_pre_spawn_refused(&error));

        let (release_tx, release_rx) = tokio::sync::oneshot::channel();
        let running_sandbox = &sandbox;
        let running = sandbox.execute_native(async move {
            record_compile(running_sandbox, AccessDecision::Allow);
            release_rx.await.unwrap();
            Ok::<(), anyhow::Error>(())
        });
        tokio::pin!(running);
        let denied = sandbox.execute_native(async {
            record_compile(&sandbox, AccessDecision::Deny);
            Err::<(), _>(anyhow::anyhow!("failed to scan native sandbox workspace"))
        });
        let error = tokio::time::timeout(std::time::Duration::from_secs(2), async {
            tokio::select! {
                result = &mut running => panic!("the running command finished before release: {result:?}"),
                result = denied => result,
            }
        })
        .await
        .expect("a running post-compile command must not hold the compile gate")
        .unwrap_err();
        assert!(is_native_pre_spawn_refused(&error));
        assert!(error.to_string().contains("failed to scan"));
        release_tx.send(()).unwrap();
        tokio::time::timeout(std::time::Duration::from_secs(1), &mut running)
            .await
            .expect("released command must finish")
            .unwrap();
    }

    #[test]
    fn unqualified_helper_remains_recognizable() {
        let error = native_process_lifetime_unqualified();
        assert!(is_native_process_lifetime_unqualified(&error));
        assert_eq!(error.to_string(), NATIVE_PROCESS_LIFETIME_UNQUALIFIED);
    }

    #[cfg(unix)]
    #[test]
    fn refuses_symlink_aster_control_plane_directories() {
        use std::os::unix::fs::symlink;

        let outside = tempfile::tempdir().unwrap();

        let ws_aster = tempfile::tempdir().unwrap();
        symlink(outside.path(), ws_aster.path().join(".aster")).unwrap();
        let err = NativeBashSandbox::new(ws_aster.path()).unwrap_err();
        assert!(
            format!("{err:#}").contains("symlink"),
            "expected symlink refusal for .aster: {err:#}"
        );
        assert!(
            !outside.path().join("loops").exists(),
            ".aster symlink must not cause create_dir_all outside workspace"
        );

        let ws_loops = tempfile::tempdir().unwrap();
        std::fs::create_dir(ws_loops.path().join(".aster")).unwrap();
        symlink(outside.path(), ws_loops.path().join(".aster").join("loops")).unwrap();
        let err = NativeBashSandbox::new(ws_loops.path()).unwrap_err();
        assert!(
            format!("{err:#}").contains("symlink"),
            "expected symlink refusal for .aster/loops: {err:#}"
        );
    }

    #[tokio::test]
    async fn native_compile_gate_survives_audit_ring_buffer_wrap() {
        let workspace = tempfile::tempdir().unwrap();
        let sandbox = NativeBashSandbox::new(workspace.path()).unwrap();
        // Saturate past ksandbox's 1,024-entry AuditLog ring so `dropped() > 0`.
        for _ in 0..1_200 {
            record_compile(&sandbox, AccessDecision::Allow);
        }
        assert!(sandbox.inner.audit_log().dropped() > 0);

        let (release_tx, release_rx) = tokio::sync::oneshot::channel();
        let running_sandbox = &sandbox;
        let running = sandbox.execute_native(async move {
            record_compile(running_sandbox, AccessDecision::Allow);
            release_rx.await.unwrap();
            Ok::<(), anyhow::Error>(())
        });
        tokio::pin!(running);

        let denied = sandbox.execute_native(async {
            record_compile(&sandbox, AccessDecision::Deny);
            Err::<(), _>(anyhow::anyhow!("post-wrap overlay rejected"))
        });
        let error = tokio::time::timeout(std::time::Duration::from_secs(2), async {
            tokio::select! {
                result = &mut running => panic!("running command finished before release: {result:?}"),
                result = denied => result,
            }
        })
        .await
        .expect("compile gate must release promptly even after audit ring wraps")
        .unwrap_err();
        assert!(is_native_pre_spawn_refused(&error));
        release_tx.send(()).unwrap();
        tokio::time::timeout(std::time::Duration::from_secs(1), &mut running)
            .await
            .expect("released command must finish")
            .unwrap();
    }
}

//! Stdio ACP agent binary for Aster desktop hosts.

use std::path::PathBuf;
use std::rc::Rc;
use std::time::Duration;

use agent_client_protocol as acp;
use anyhow::{Context, Result};
use aster_acp::unattended::{Unattended, DEFAULT_EXECUTION_BUDGET_MS};
use aster_acp::{AccountImportPolicy, AsterCodeAgent, PluginSelectionHost};
use aster_core::config::AccountImport;
use tokio::sync::oneshot;
use tokio_util::compat::{TokioAsyncReadCompatExt, TokioAsyncWriteCompatExt};

#[path = "aster-acp/startup_error.rs"]
mod startup_error;
#[path = "aster-acp/stdio_output.rs"]
mod stdio_output;

struct Args {
    cwd: PathBuf,
    config: Option<PathBuf>,
    config_overlays: Vec<PathBuf>,
    model: Option<String>,
    import_accounts: Vec<AccountImport>,
    deny_account_imports: bool,
    plugin_store: Option<PathBuf>,
    studio_documents: bool,
    reasoning_effort: Option<String>,
    unattended: Option<Unattended>,
    desktop_catalog: bool,
    unavailable: Vec<String>,
    provider_file: Option<String>,
    list_provider_settings: bool,
    configured_models_only: bool,
    workspace_mcp: Option<WorkspaceMcpCommand>,
}

/// Review or trust the repository-declared MCP servers, then exit.
#[derive(Debug, PartialEq, Eq)]
enum WorkspaceMcpCommand {
    List,
    Trust(String),
}

fn parse_args() -> Result<Args> {
    parse_args_from(std::env::args().skip(1))
}

fn parse_args_from(mut args: impl Iterator<Item = String>) -> Result<Args> {
    let mut cwd = std::env::current_dir().context("current_dir")?;
    let mut config: Option<PathBuf> = None;
    let mut config_overlays = Vec::new();
    let mut model: Option<String> = None;
    let mut import_accounts = Vec::new();
    let mut deny_account_imports = false;
    let mut plugin_store = None;
    let mut studio_documents = false;
    let mut unattended = false;
    let mut max_execution_ms = None;
    let mut result_file = None;
    let mut reasoning_effort = None;
    let mut engineering_policy = None;
    let mut goal_continuation = None;
    let mut desktop_catalog = false;
    let mut unavailable = Vec::new();
    let mut provider_file = None;
    let mut list_provider_settings = false;
    let mut configured_models_only = false;
    let mut workspace_mcp = None;
    while let Some(arg) = args.next() {
        match arg.as_str() {
            "--unattended" => unattended = true,
            "--configured-models-only" => configured_models_only = true,
            "--desktop-catalog" => desktop_catalog = true,
            "--unavailable-provider" => {
                unavailable.push(args.next().context("missing unavailable provider")?)
            }
            "--provider-file" => {
                anyhow::ensure!(provider_file.is_none(), "duplicate provider file command");
                provider_file = Some(args.next().context("missing provider file action")?);
            }
            "--list-provider-settings" => list_provider_settings = true,
            "--list-workspace-mcp" => workspace_mcp = Some(WorkspaceMcpCommand::List),
            "--trust-workspace-mcp" => {
                workspace_mcp = Some(WorkspaceMcpCommand::Trust(
                    args.next()
                        .context("--trust-workspace-mcp requires an id prefix or `all`")?,
                ));
            }
            "--goal-continuation" => goal_continuation = Some(true),
            "--no-goal-continuation" => goal_continuation = Some(false),
            "--max-execution-ms" => {
                let value = args.next().context("--max-execution-ms requires a value")?;
                max_execution_ms = Some(
                    value
                        .parse::<u64>()
                        .context("--max-execution-ms must be an integer")?,
                );
            }
            "--reasoning-effort" => {
                reasoning_effort =
                    Some(args.next().context("--reasoning-effort requires a level")?);
            }
            "--engineering-policy" => {
                engineering_policy = Some(
                    args.next()
                        .context("--engineering-policy requires a policy name")?,
                );
            }
            "--result-file" => {
                result_file = Some(PathBuf::from(
                    args.next().context("--result-file requires a path")?,
                ));
            }
            // A launcher that still passes this does not exit. New Studio
            // sessions ask in `_meta.asterStudioDocuments` instead.
            "--studio-documents" => studio_documents = true,
            "--plugin-store" => {
                plugin_store = Some(PathBuf::from(
                    args.next().context("--plugin-store requires a path")?,
                ));
            }
            "--cwd" => {
                let value = args
                    .next()
                    .ok_or_else(|| anyhow::anyhow!("--cwd requires a path"))?;
                cwd = PathBuf::from(value);
            }
            "--config-overlay" => {
                config_overlays.push(PathBuf::from(
                    args.next().context("--config-overlay requires a path")?,
                ));
            }
            "--config" => {
                let value = args
                    .next()
                    .ok_or_else(|| anyhow::anyhow!("--config requires a path"))?;
                config = Some(PathBuf::from(value));
            }
            "--deny-account-imports" => deny_account_imports = true,
            "--import-accounts" => {
                let value = args
                    .next()
                    .context("--import-accounts requires a list such as cursor,grok")?;
                for import in AccountImport::parse_list(&value).map_err(anyhow::Error::msg)? {
                    if !import_accounts.contains(&import) {
                        import_accounts.push(import);
                    }
                }
            }
            "--model" | "-m" => {
                let value = args
                    .next()
                    .ok_or_else(|| anyhow::anyhow!("--model requires a value"))?;
                model = Some(value);
            }
            "--version" | "-V" => {
                println!("{}", env!("CARGO_PKG_VERSION"));
                std::process::exit(0);
            }
            "--help" | "-h" => {
                eprintln!(
                    "Usage: aster-acp [--configured-models-only] [--desktop-catalog] [--unavailable-provider ID] [--provider-file JSON] [--list-provider-settings] [--cwd DIR] [--config FILE] [--config-overlay FILE]... [--model provider/model] [--reasoning-effort LEVEL] [--deny-account-imports | --import-accounts grok,cursor,codex,quark] [--plugin-store DIR]\n\
                     \x20      aster-acp --list-workspace-mcp | --trust-workspace-mcp <ID|all> [--cwd DIR]\n\
                     \x20      aster-acp --unattended [--max-execution-ms MS] [--reasoning-effort LEVEL] [--engineering-policy engineering-v1|engineering-v2|engineering-v3|engineering-v4|none] [--goal-continuation|--no-goal-continuation] [--result-file FILE] [--cwd DIR] [--config FILE] [--model provider/model]\n\
                     New interactive sessions use engineering-v4. Unattended defaults to engineering-v1. Explicit goals use bounded continuation.\n\
                     Speaks Agent Client Protocol on stdio over aster-core {}.",
                    env!("CARGO_PKG_VERSION")
                );
                std::process::exit(0);
            }
            other => {
                return Err(anyhow::anyhow!("unknown argument: {other}"));
            }
        }
    }
    // The pager forwards the ACL as `ASTER_CONFIG`. `--config` still wins.
    if config.is_none() {
        if let Some(value) = std::env::var_os("ASTER_CONFIG").filter(|value| !value.is_empty()) {
            config = Some(PathBuf::from(value));
        }
    }
    let unattended = if unattended {
        if plugin_store.is_some() || studio_documents {
            anyhow::bail!("--unattended does not combine with Studio host flags");
        }
        let profile = Unattended::new(
            max_execution_ms.unwrap_or(DEFAULT_EXECUTION_BUDGET_MS),
            result_file,
        )?;
        let profile = match reasoning_effort.as_deref() {
            Some(level) => profile.with_reasoning_effort(level)?,
            None => profile,
        };
        let profile = match engineering_policy {
            Some(name) => profile.with_engineering_policy(&name)?,
            None => profile,
        };
        Some(match goal_continuation {
            Some(true) => profile.with_goal_continuation(),
            Some(false) => profile.without_goal_continuation(),
            None => profile,
        })
    } else {
        if max_execution_ms.is_some()
            || result_file.is_some()
            || engineering_policy.is_some()
            || goal_continuation.is_some()
        {
            anyhow::bail!(
                "--max-execution-ms, --engineering-policy, --goal-continuation, --no-goal-continuation and --result-file require --unattended"
            );
        }
        None
    };
    anyhow::ensure!(
        !deny_account_imports || import_accounts.is_empty(),
        "--deny-account-imports conflicts with --import-accounts"
    );
    Ok(Args {
        cwd,
        config,
        config_overlays,
        model,
        import_accounts,
        deny_account_imports,
        plugin_store,
        studio_documents,
        reasoning_effort,
        unattended,
        desktop_catalog,
        unavailable,
        provider_file,
        list_provider_settings,
        configured_models_only,
        workspace_mcp,
    })
}

// Settings still needs the complete provider catalog, including unconfigured presets.
// Session creation precedes session/set_model, so the launch default must also resolve.
fn select_configured_models(launch: &mut aster_acp::LaunchConfig, pinned: bool) -> Result<()> {
    let config = &mut launch.config;
    let mut ready = std::collections::BTreeSet::new();
    let mut first = None;
    for (provider, model) in config.list_models() {
        if provider
            .get_api_key(model)
            .is_some_and(|key| key.trim().is_empty())
            || config.llm_config(&provider.name, &model.id).is_none()
        {
            continue;
        }
        let id = format!("{}/{}", provider.name, model.id);
        first.get_or_insert_with(|| id.clone());
        ready.insert(id);
    }
    if !ready.contains(&launch.model_id) {
        anyhow::ensure!(
            !pinned,
            "The selected model requires a configured connection"
        );
        config.default_model = first;
        launch.model_id = config.default_model.clone().unwrap_or_default();
    }
    for provider in &mut config.providers {
        provider
            .models
            .retain(|model| ready.contains(&format!("{}/{}", provider.name, model.id)));
    }
    Ok(())
}

// The host edits a separate overlay. Never serialize the config or its credentials.
fn provider_settings(provider: &aster_core::config::ProviderConfig) -> Option<serde_json::Value> {
    use aster_core::config::ProviderProtocol;
    let protocol = provider.resolved_protocol();
    if matches!(protocol, ProviderProtocol::Cursor | ProviderProtocol::Codex) {
        return None;
    }
    if let Some(endpoint) = &provider.base_url {
        let url = url::Url::parse(endpoint).ok()?;
        if !matches!(url.scheme(), "http" | "https")
            || !url.username().is_empty()
            || url.password().is_some()
            || url.query().is_some()
            || url.fragment().is_some()
        {
            return None;
        }
    }
    Some(serde_json::json!({
        "id": provider.name,
        "protocol": protocol.as_str(),
        "endpoint": provider.base_url.as_deref().unwrap_or_default(),
        "hasKey": provider.api_key.as_ref().is_some_and(|s| !s.is_empty()),
        "hasHeaders": !provider.headers.is_empty(),
        "sessionHeader": provider.session_id_header,
        "models": provider.models.iter().map(|m| &m.id).collect::<Vec<_>>(),
    }))
}

fn run_workspace_mcp_command(args: &Args, command: &WorkspaceMcpCommand) -> Result<()> {
    let config = args.config.as_deref();
    let declarations = match command {
        WorkspaceMcpCommand::List => aster_acp::workspace_mcp_declarations(&args.cwd, config)?,
        WorkspaceMcpCommand::Trust(selector) => {
            aster_acp::trust_workspace_mcp(&args.cwd, config, selector)?
        }
    };
    if declarations.is_empty() {
        println!("No workspace MCP servers to review.");
    }
    for declaration in declarations {
        let state = match (command, declaration.trusted) {
            (WorkspaceMcpCommand::Trust(_), _) => "trusted",
            (_, true) => "trusted",
            (_, false) => "pending",
        };
        println!(
            "{}  {:8} {}  {}",
            declaration.short_id(),
            state,
            declaration.name,
            declaration.summary
        );
    }
    Ok(())
}

/// Windows gives the process entry thread 1 MB, and Tokio workers default to
/// 2 MB. `LocalSet::block_on` inlines the session and prompt state machines on
/// the calling stack; a debug build overflows that stack on the first prompt.
const RUNTIME_STACK_BYTES: usize = 8 * 1024 * 1024;
const STDIO_EOF_DRAIN_GRACE: Duration = Duration::from_millis(500);
const STDIO_EOF_DRAIN_MAX: Duration = Duration::from_secs(4);
const STDIO_WRITE_STALL_LIMIT: Duration = Duration::from_secs(15);
/// Strictly > Core session close ladder (`MEMORY_EXTRACTION_DRAIN_TIMEOUT` 5s +
/// `background_tasks.close` <=6s + `CONFIRMATION_CANCEL_ALL_TIMEOUT` 1s +
/// `QUEUE_DRAIN_TIMEOUT` 5s + `RUN_CANCEL_GRACE` 8s + `RUN_ABORT_GRACE` 3s = 28s),
/// so a graceful stdio EOF during an in-flight `never_replay` tool always finishes
/// process teardown and appends its durable `tool.result` instead of exiting with
/// an orphan `tool.prepared`.
const STDIO_CLOSE_TIMEOUT: Duration = Duration::from_secs(30);
const STDIO_RUNTIME_SHUTDOWN_GRACE: Duration = Duration::from_millis(500);

fn main() -> Result<()> {
    if let Some(arg) = std::env::args().nth(1) {
        if arg == "--build-id" {
            println!("{}", env!("ASTER_PAIR_BUILD_ID"));
            return Ok(());
        }
        if arg == "--version" || arg == "-V" {
            println!("{}", env!("CARGO_PKG_VERSION"));
            return Ok(());
        }
    }
    match std::thread::Builder::new()
        .name("aster".into())
        .stack_size(RUNTIME_STACK_BYTES)
        .spawn(run_runtime)
        .context("start aster runtime thread")?
        .join()
    {
        Ok(result) => result,
        Err(_) => Err(anyhow::anyhow!("aster runtime thread panicked")),
    }
}

fn run_runtime() -> Result<()> {
    // ACP requests stay on this LocalSet via spawn_local. The fact worker is
    // tokio::spawn on the pool. A tool poll that does not yield must not
    // freeze the task that reads session/cancel. Do not spawn_local from a
    // pool thread.
    let rt = tokio::runtime::Builder::new_multi_thread()
        .enable_all()
        .thread_stack_size(RUNTIME_STACK_BYTES)
        .build()
        .context("tokio runtime")?;
    let local = tokio::task::LocalSet::new();
    let result = local.block_on(&rt, run());
    drop(local);
    // A blocking stdio syscall can still be waiting for the disconnected
    // peer after the agent has completed its own shutdown.
    rt.shutdown_timeout(STDIO_RUNTIME_SHUTDOWN_GRACE);
    result
}

fn track_stdio_input(
    source: impl tokio::io::AsyncRead + Unpin + 'static,
) -> (aster_acp_lib::LineBufferedRead, oneshot::Receiver<()>) {
    let (finished, input_closed) = oneshot::channel();
    let source = aster_acp_lib::RetryTransientRead::new(source.compat());
    let input = aster_acp_lib::LineBufferedRead::new(source, |reader| {
        tokio::task::spawn_local(async move {
            reader.await;
            let _ = finished.send(());
        });
    });
    (input, input_closed)
}

async fn wait_for_stdio_with_progress(
    io_task: impl std::future::Future<Output = acp::Result<()>>,
    input_closed: oneshot::Receiver<()>,
    output_failed: impl std::future::Future<Output = std::io::Error>,
    write_progress: std::sync::Arc<std::sync::atomic::AtomicU64>,
) -> acp::Result<()> {
    use std::sync::atomic::Ordering;

    tokio::select! {
        biased;
        error = output_failed => Err(acp::Error::internal_error().data(error.to_string())),
        result = io_task => result,
        _ = async {
            let _ = input_closed.await;
            let hard_deadline = tokio::time::Instant::now() + STDIO_EOF_DRAIN_MAX;
            let mut last = write_progress.load(Ordering::Relaxed);
            loop {
                let next_check = (tokio::time::Instant::now() + STDIO_EOF_DRAIN_GRACE).min(hard_deadline);
                tokio::time::sleep_until(next_check).await;
                let current = write_progress.load(Ordering::Relaxed);
                if current == last || tokio::time::Instant::now() >= hard_deadline {
                    break;
                }
                last = current;
            }
        } => {
            // ACP awaits an outgoing write before polling its input again.
            tracing::warn!("ACP stdio did not finish after the input reader stopped");
            Ok(())
        }
    }
}

#[cfg(test)]
async fn wait_for_stdio(
    io_task: impl std::future::Future<Output = acp::Result<()>>,
    input_closed: oneshot::Receiver<()>,
    output_failed: impl std::future::Future<Output = std::io::Error>,
) -> acp::Result<()> {
    wait_for_stdio_with_progress(
        io_task,
        input_closed,
        output_failed,
        std::sync::Arc::new(std::sync::atomic::AtomicU64::new(0)),
    )
    .await
}

fn connect_stdio(
    agent: impl acp::Agent + 'static,
) -> (
    acp::AgentSideConnection,
    impl std::future::Future<Output = acp::Result<()>>,
) {
    // ACP races outgoing writes against read_line. Retain partial input lines
    // across polls so an outgoing frame cannot corrupt incoming UTF-8.
    let (stdin, input_closed) = track_stdio_input(tokio::io::stdin());
    let (stdout, flush_stdout, monitor_stdout, write_progress) =
        stdio_output::monitor_stdout(stdio_output::open_stdout(), STDIO_WRITE_STALL_LIMIT);
    let (connection, io_task) =
        acp::AgentSideConnection::new(agent, stdout.compat_write(), stdin, |fut| {
            tokio::task::spawn_local(fut);
        });
    let completion = wait_for_stdio_with_progress(
        async {
            io_task.await?;
            flush_stdout
                .await
                .map_err(|error| acp::Error::internal_error().data(error.to_string()))
        },
        input_closed,
        monitor_stdout,
        write_progress,
    );
    (connection, completion)
}

async fn run() -> Result<()> {
    let startup_started = std::time::Instant::now();
    use tracing_subscriber::layer::{Layer as _, SubscriberExt};
    use tracing_subscriber::util::SubscriberInitExt;
    // stderr stays at the quiet default (warn); the daily file layer runs at
    // info so hangs and failures leave an on-disk trail the terminal's
    // scrollback cannot keep. A failed file open degrades to stderr-only.
    let stderr_layer = tracing_subscriber::fmt::layer()
        .with_writer(std::io::stderr)
        .with_filter(
            tracing_subscriber::EnvFilter::try_from_default_env()
                .unwrap_or_else(|_| tracing_subscriber::EnvFilter::new("warn")),
        );
    let registry = tracing_subscriber::registry().with(stderr_layer);
    if aster_acp::log_file::file_logging_enabled() {
        registry
            .with(
                tracing_subscriber::fmt::layer()
                    .with_ansi(false)
                    .with_writer(aster_acp::log_file::DailyLogWriter::new())
                    .with_filter(
                        tracing_subscriber::EnvFilter::try_from_env("ASTER_LOG_FILE")
                            .unwrap_or_else(|_| tracing_subscriber::EnvFilter::new("info")),
                    ),
            )
            .init();
    } else {
        registry.init();
    }

    let args = parse_args()?;
    if let Some(action) = &args.provider_file {
        anyhow::ensure!(
            args.unattended.is_none()
                && args.workspace_mcp.is_none()
                && !args.list_provider_settings,
            "conflicting provider operation"
        );
        println!(
            "{}",
            aster_acp::provider_file(args.config.as_deref(), action)?
        );
        return Ok(());
    }
    anyhow::ensure!(
        !args.desktop_catalog || args.unattended.is_none(),
        "Desktop catalog requires interactive ACP"
    );
    if let Some(command) = &args.workspace_mcp {
        return run_workspace_mcp_command(&args, command);
    }
    if let Some(model) = &args.model {
        std::env::set_var("ASTER_DEFAULT_MODEL", model);
    }
    let policy = if args.deny_account_imports {
        AccountImportPolicy::Deny
    } else {
        AccountImportPolicy::Merge(&args.import_accounts)
    };
    if args.list_provider_settings {
        let providers = aster_acp::load_provider_settings_with_policy(
            &args.cwd,
            args.config.as_deref(),
            policy,
            &args.config_overlays,
        )?;
        for public in providers.iter().filter_map(provider_settings) {
            println!("{public}");
        }
        return Ok(());
    }
    let load_config = || {
        let started = std::time::Instant::now();
        let loaded = aster_acp::load_launch_with_policy(
            args.cwd.clone(),
            args.config.clone(),
            policy,
            &args.config_overlays,
            args.desktop_catalog.then_some(args.unavailable.as_slice()),
            args.desktop_catalog && args.configured_models_only,
        );
        tracing::info!(
            target: "aster_acp::retrieval_phase",
            phase = "config_load",
            elapsed_ms = started.elapsed().as_secs_f64() * 1_000.0,
            success = loaded.is_ok(),
            "ACP phase completed"
        );
        loaded
    };
    // Refuse an invalid workspace layer before a first-run template can mask it.
    let (mut launch, mut admission) = match load_config() {
        Ok(launch) => launch,
        Err(error) => return startup_error::report(error.context("load Aster ACL")).await,
    };
    let created_user_acl = if args.config.is_none() && args.unattended.is_none() {
        match aster_acp::ensure_user_acl() {
            Ok(created) => created,
            Err(error) => {
                return startup_error::report(error.context("create ~/.aster/config.acl")).await;
            }
        }
    } else {
        false
    };
    if created_user_acl {
        (launch, admission) = match load_config() {
            Ok(launch) => launch,
            Err(error) => return startup_error::report(error.context("load Aster ACL")).await,
        };
    }
    if args.configured_models_only {
        let pinned = args.model.is_some()
            || std::env::var_os("ASTER_DEFAULT_MODEL").is_some_and(|v| !v.is_empty());
        if let Err(error) = select_configured_models(&mut launch, pinned) {
            return startup_error::report(error).await;
        }
    }
    if launch.model_id.is_empty() && args.unattended.is_some() {
        return startup_error::report(anyhow::anyhow!(
            "Aster ACL configuration was not found; pass --config or create ~/.aster/config.acl"
        ))
        .await;
    }
    if args.plugin_store.is_some() || args.studio_documents {
        launch.workspace =
            std::path::absolute(&launch.workspace).context("bind native workspace")?;
    }
    // A goal launch fills `goal_control` only when the ACL declares none.
    if let (Some(unattended), None) = (&args.unattended, &launch.config.goal_control) {
        let now = std::time::SystemTime::now()
            .duration_since(std::time::UNIX_EPOCH)
            .context("host clock")?
            .as_millis();
        launch.config.goal_control =
            unattended.goal_control(u64::try_from(now).context("host clock")?)?;
    }
    let workspace = launch.workspace.clone();
    let mut agent = AsterCodeAgent::new(launch).with_workspace_admission(admission);
    if args.model.is_some() {
        agent = agent.with_launch_model_override();
    }
    if let Some(effort) = args.reasoning_effort.as_deref() {
        agent = agent.with_default_reasoning_effort(effort)?;
    }
    if created_user_acl {
        agent = agent.with_first_run_config();
    }
    if let Some(unattended) = args.unattended {
        let root = aster_acp::unattended::install_state_root_outside(&workspace)?;
        tracing::info!(state_root = %root.display(), "unattended launch");
        agent = agent.with_unattended(unattended);
    }
    if let Some(root) = args.plugin_store {
        let store =
            aster_use_reconcile::ReconcileStore::open(root).context("open native plugin store")?;
        agent = agent.with_plugin_selection(
            PluginSelectionHost::current(store, "studio-installed-plugins", &workspace).await?,
        );
    }
    if args.studio_documents {
        agent = agent.with_studio_documents();
    }
    let agent = Rc::new(agent);

    let (conn, io_task) = connect_stdio(agent.clone());
    agent.set_client(Rc::new(conn));
    tracing::info!(
        target: "aster_acp::retrieval_phase",
        phase = "stdio_ready",
        elapsed_ms = startup_started.elapsed().as_secs_f64() * 1_000.0,
        "ACP phase completed"
    );
    let result = io_task.await;
    match &result {
        Ok(()) => tracing::info!(
            target: "aster_acp::stdio",
            outcome = "ok",
            "ACP stdio I/O finished"
        ),
        Err(error) => tracing::error!(
            target: "aster_acp::stdio",
            outcome = "error",
            error_code = ?error.code,
            error_message = %error.message,
            error_data = ?error.data,
            "ACP stdio I/O finished with error"
        ),
    }
    if tokio::time::timeout(STDIO_CLOSE_TIMEOUT, agent.close())
        .await
        .is_err()
    {
        tracing::warn!(
            timeout_secs = STDIO_CLOSE_TIMEOUT.as_secs(),
            "ACP agent.close() timed out after stdio exit"
        );
    }
    result.context("ACP stdio I/O")?;
    Ok(())
}

#[cfg(test)]
#[path = "aster-acp/tests.rs"]
mod tests;

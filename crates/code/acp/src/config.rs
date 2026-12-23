//! Resolve ACL layers the same way `aster` / the thin TUI scaffold does.
//!
//! When the host opts in (`import_accounts` in a trusted layer, or
//! `--import-accounts`), also merges:
//! - models from a logged-in Grok CLI account (`~/.grok`)
//! - models from a logged-in Cursor account on this machine
//! - models from a logged-in Codex account (`~/.codex`)
//! - Kbot from a logged-in Quark browser over local CDP
//!
//! Without the opt-in, no other product's login, keychain item or database
//! is read.
//!
//! Layer authority: only a layer the host consented to (`--config`, `--config-overlay`,
//! `ASTER_CONFIG`, or `~/.aster/config.acl`) may set host-authoritative posture
//! (sandbox, providers, verification_contract and goal_control). A workspace `.aster/config.acl` is untrusted
//! repository content; it may configure the agent but never arm, narrow, or
//! reroute host surfaces.

use std::io::Read as _;
use std::path::{Path, PathBuf};

use anyhow::{anyhow, Context, Result};
use aster_core::config::{AccountImport, WorkspaceLayerAdmission, WorkspaceMcpDeclaration};
use aster_core::CodeConfig;

#[cfg(feature = "account-import")]
use crate::cursor_account;
#[cfg(feature = "account-import")]
use crate::grok_account;

mod provider_file;
pub use provider_file::provider_file;

/// Merged launch identity for the ACP agent process.
#[derive(Debug, Clone)]
pub struct LaunchConfig {
    pub workspace: PathBuf,
    pub model_id: String,
    pub config: CodeConfig,
}

/// Load ACL from `--config`, else `~/.aster/config.acl` + workspace `.aster/config.acl`.
///
/// Imports no local account; see [`load_launch_config_with_imports`].
pub fn load_launch_config(
    workspace: PathBuf,
    explicit_config: Option<PathBuf>,
) -> Result<LaunchConfig> {
    load_launch_config_with_admission(workspace, explicit_config).map(|(launch, _)| launch)
}

/// [`load_launch_config`] plus what the untrusted workspace layer was
/// refused or left pending (SEC-WSTRUST1).
pub fn load_launch_config_with_admission(
    workspace: PathBuf,
    explicit_config: Option<PathBuf>,
) -> Result<(LaunchConfig, WorkspaceLayerAdmission)> {
    load_launch_config_with_imports(workspace, explicit_config, &[])
}

/// [`load_launch_config_with_admission`] that also imports the local
/// accounts the launcher names (`--import-accounts`). The trusted ACL's
/// `import_accounts` adds to that list. Nothing else imports an account
/// (SEC-ACCOUNT1).
pub fn load_launch_config_with_imports(
    workspace: PathBuf,
    explicit_config: Option<PathBuf>,
    requested: &[AccountImport],
) -> Result<(LaunchConfig, WorkspaceLayerAdmission)> {
    load_launch_config_with_overlays(workspace, explicit_config, requested, &[])
}

/// Append explicitly authorized ACL layers without promoting workspace configuration.
pub fn load_launch_config_with_overlays(
    workspace: PathBuf,
    explicit_config: Option<PathBuf>,
    requested: &[AccountImport],
    overlays: &[PathBuf],
) -> Result<(LaunchConfig, WorkspaceLayerAdmission)> {
    load_launch_with_policy(
        workspace,
        explicit_config,
        AccountImportPolicy::Merge(requested),
        overlays,
        None,
        false,
    )
}

/// Resolve the interactive Desktop catalog. A failed connection is excluded in full,
/// including any lower layer it overrides. Explicit model choices never fall back.
pub fn load_desktop_catalog(
    workspace: PathBuf,
    explicit_config: Option<PathBuf>,
    requested: &[AccountImport],
    overlays: &[PathBuf],
    unavailable: &[String],
) -> Result<(LaunchConfig, WorkspaceLayerAdmission)> {
    load_launch_with_policy(
        workspace,
        explicit_config,
        AccountImportPolicy::Merge(requested),
        overlays,
        Some(unavailable),
        false,
    )
}

/// Load a desktop-owned ACL whose configured-model selector handles an absent
/// default. Explicit model pins and withheld workspace defaults still fail closed.
pub fn load_configured_desktop_catalog(
    workspace: PathBuf,
    explicit_config: Option<PathBuf>,
    requested: &[AccountImport],
    overlays: &[PathBuf],
    unavailable: &[String],
) -> Result<(LaunchConfig, WorkspaceLayerAdmission)> {
    load_launch_with_policy(
        workspace,
        explicit_config,
        AccountImportPolicy::Merge(requested),
        overlays,
        Some(unavailable),
        true,
    )
}

/// Third-party account access granted by the host for one ACP process.
#[derive(Debug, Clone, Copy)]
pub enum AccountImportPolicy<'a> {
    /// Merge launcher requests with trusted ACL imports.
    Merge(&'a [AccountImport]),
    /// Do not discover accounts, even when trusted configuration opts in.
    Deny,
}

/// Resolve launch settings under the host's account policy. An unavailable
/// provider list selects the Desktop catalog. Explicit model pins still fail closed.
pub fn load_launch_with_policy(
    workspace: PathBuf,
    explicit_config: Option<PathBuf>,
    policy: AccountImportPolicy<'_>,
    overlays: &[PathBuf],
    unavailable: Option<&[String]>,
    configured_only: bool,
) -> Result<(LaunchConfig, WorkspaceLayerAdmission)> {
    let (mut config, admission, withheld_orphan) =
        merged_acl(&workspace, explicit_config.as_deref(), policy, overlays)?;
    apply_default_model_env(&mut config)?;
    if let Some(blocked) = unavailable {
        let pinned = std::env::var_os("ASTER_DEFAULT_MODEL").is_some_and(|v| !v.is_empty());
        let original = config.default_model.clone();
        let preferred = original
            .as_deref()
            .and_then(|id| id.split_once('/'))
            .map(|(provider, _)| provider);
        config.providers.retain(|p| !blocked.contains(&p.name));
        let ready: std::collections::BTreeSet<_> = config
            .list_models()
            .into_iter()
            .filter(|(provider, model)| {
                !provider
                    .get_api_key(model)
                    .is_some_and(|key| key.trim().is_empty())
                    && config.llm_config(&provider.name, &model.id).is_some()
            })
            .map(|(provider, model)| format!("{}/{}", provider.name, model.id))
            .collect();
        for provider in &mut config.providers {
            provider
                .models
                .retain(|model| ready.contains(&format!("{}/{}", provider.name, model.id)));
        }
        config.providers.retain(|p| !p.models.is_empty());
        if !pinned && withheld_orphan.is_none() && config.default_model_config().is_none() {
            let fallback = match preferred {
                Some(id) => config.find_provider(id),
                None if original.is_none() && config.providers.len() == 1 => {
                    config.providers.first()
                }
                _ => None,
            };
            if let Some(p) = fallback {
                tracing::warn!(provider = %p.name, "using a configured model from the same connection");
                config.default_model = Some(format!("{}/{}", p.name, p.models[0].id));
            } else if explicit_config.is_none() || configured_only {
                // Keep the user's catalog editable without routing a prompt to a different provider.
                config.default_model = None;
                return Ok((
                    LaunchConfig {
                        workspace,
                        model_id: String::new(),
                        config,
                    },
                    admission,
                ));
            }
        }
    }

    let model_id = config
        .default_model
        .clone()
        .filter(|value| !value.trim().is_empty());
    let Some(model_id) = model_id else {
        if let Some(orphan) = withheld_orphan {
            return Err(anyhow!(
                "default_model {orphan} is not declared by the merged providers; \
                 workspace providers are untrusted and must be declared in a trusted ACL"
            ));
        }
        if explicit_config.is_none() && config.providers.is_empty() {
            tracing::info!("no trusted ACL file; starting without a model");
            return Ok((
                LaunchConfig {
                    workspace,
                    model_id: String::new(),
                    config,
                },
                admission,
            ));
        }
        return Err(anyhow!(
            "default_model must be set in provider/model format \
             (configure ~/.aster/config.acl, or opt into a local account with \
             `import_accounts = [\"cursor\"]` there or `--import-accounts cursor`; \
             sources: grok, cursor, codex, quark)"
        ));
    };
    if !model_id.contains('/') {
        return Err(anyhow!(
            "default_model must use the provider/model format (got {model_id})"
        ));
    }
    // A typo, or an explicit ASTER_DEFAULT_MODEL the catalog does not
    // declare, still refuses. A withheld workspace provider is handled
    // above, before the account imports fill a missing default.
    if !catalog_declares(&config, &model_id) {
        return Err(anyhow!(
            "default_model {model_id} is not declared by the merged providers"
        ));
    }

    let catalog_count = config.list_models().len();
    tracing::info!(
        providers = config.providers.len(),
        models = catalog_count,
        default_model = %model_id,
        "ACP launch model catalog ready"
    );

    Ok((
        LaunchConfig {
            workspace,
            model_id,
            config,
        },
        admission,
    ))
}

/// Read admitted providers for settings even if the launch default needs repair.
/// Returns the same layer, parsing and trust errors as a normal launch.
/// The caller must filter credentials before presenting any settings.
pub fn load_provider_settings(
    workspace: &Path,
    explicit_config: Option<&Path>,
    requested: &[AccountImport],
    overlays: &[PathBuf],
) -> Result<Vec<aster_core::config::ProviderConfig>> {
    load_provider_settings_with_policy(
        workspace,
        explicit_config,
        AccountImportPolicy::Merge(requested),
        overlays,
    )
}

/// Apply the same import policy when inspecting provider settings as at launch.
/// The caller must filter credentials before presenting any settings.
pub fn load_provider_settings_with_policy(
    workspace: &Path,
    explicit_config: Option<&Path>,
    policy: AccountImportPolicy<'_>,
    overlays: &[PathBuf],
) -> Result<Vec<aster_core::config::ProviderConfig>> {
    Ok(merged_acl(workspace, explicit_config, policy, overlays)?
        .0
        .providers)
}

fn merged_acl(
    workspace: &Path,
    explicit_config: Option<&Path>,
    policy: AccountImportPolicy<'_>,
    overlays: &[PathBuf],
) -> Result<(CodeConfig, WorkspaceLayerAdmission, Option<String>)> {
    let mut sources = layer_sources(workspace, explicit_config);
    if !overlays.is_empty() {
        let mut layers = match sources {
            Ok(layers) => layers,
            Err(error) if explicit_config.is_none() && is_missing_acl(&error) => Vec::new(),
            Err(error) => return Err(error),
        };
        for path in overlays {
            layers.push(LayerSource::read(LayerKind::Explicit, path)?);
        }
        sources = Ok(layers);
    }
    let mut withheld_orphan = None;
    let mut admission = WorkspaceLayerAdmission::default();
    let mut load_error = None;
    let mut config = match sources {
        Ok(layers) => {
            let layer_acls = layers
                .iter()
                .map(|layer| aster_core::config::LayerAcl {
                    trusted: layer.kind.is_trusted(),
                    acl: layer.acl.clone(),
                })
                .collect::<Vec<_>>();
            let mut config = CodeConfig::from_catalog_layers(&layer_acls).map_err(|error| {
                let sources = layers
                    .iter()
                    .map(|layer| layer.path.display().to_string())
                    .collect::<Vec<_>>()
                    .join(", ");
                anyhow!("failed to parse merged Aster ACL from {sources}: {error}")
            })?;
            // Layered documents may re-declare a provider; the later
            // (workspace) layer must overlay the earlier (user) one instead
            // of shadowing it — otherwise a workspace default_model silently
            // runs on the user layer's credentials.
            config.overlay_duplicate_providers();
            admission = admit_workspace_layer(&mut config, &layers, workspace)?;
            // A default that names only a withheld workspace provider is
            // missing. Account imports then apply their missing-default
            // rule. A default the trusted catalog declares stays. ACL
            // files are not rewritten.
            withheld_orphan = take_withheld_orphan_default(&mut config, &layers);
            config
        }
        Err(error) => {
            if explicit_config.is_some() || !is_missing_acl(&error) {
                load_error = Some(error);
            }
            CodeConfig::default()
        }
    };

    // A launch carries only successful imports. A configured provider can
    // have the same name as an unavailable or disabled account.
    let mut selected = std::mem::take(&mut config.import_accounts);
    match policy {
        AccountImportPolicy::Merge(requested) => {
            selected.extend(requested.iter().copied());
            merge_account_imports(&mut config, &selected);
        }
        AccountImportPolicy::Deny => {
            for source in selected {
                tracing::info!(target: "aster_acp::account_access", source = source.as_str(), decision = "denied", reason = "host_policy");
            }
        }
    }
    if let Some(error) = load_error {
        if config.import_accounts.is_empty() {
            return Err(error);
        }
    }
    // Core dispatches the reserved Quark provider through the signed-in
    // browser even when a hand-written provider supplies an API key.
    if !config.import_accounts.contains(&AccountImport::Quark) {
        let before = config.providers.len();
        config
            .providers
            .retain(|provider| provider.name != AccountImport::Quark.as_str());
        if config.providers.len() != before {
            tracing::info!(target: "aster_acp::account_access", source = "quark", decision = "denied", reason = "browser_account_required");
        }
    }
    // The first-run template's key is guidance, not a credential.
    for provider in &mut config.providers {
        if provider.api_key.as_deref() == Some("替换为你的密钥") {
            provider.api_key = None;
        }
    }
    Ok((config, admission, withheld_orphan))
}

/// The untrusted workspace layer's MCP declarations with their trust state;
/// empty when the launch has no workspace layer.
pub fn workspace_mcp_declarations(
    workspace: &Path,
    explicit_config: Option<&Path>,
) -> Result<Vec<WorkspaceMcpDeclaration>> {
    let layers = layer_sources(workspace, explicit_config)?;
    let layer_acls: Vec<aster_core::config::LayerAcl> = layers
        .iter()
        .map(|layer| aster_core::config::LayerAcl {
            trusted: layer.kind.is_trusted(),
            acl: layer.acl.clone(),
        })
        .collect();
    let mut config = CodeConfig::from_catalog_layers(&layer_acls)
        .map_err(|error| anyhow!("failed to parse merged Aster ACL: {error}"))?;
    Ok(admit_workspace_layer(&mut config, &layers, workspace)?.workspace_mcp)
}

/// Trust the pending workspace MCP declarations whose id starts with
/// `selector` (`all` trusts every pending one). Returns the trusted
/// declarations. An unknown or ambiguous prefix refuses.
pub fn trust_workspace_mcp(
    workspace: &Path,
    explicit_config: Option<&Path>,
    selector: &str,
) -> Result<Vec<WorkspaceMcpDeclaration>> {
    let declarations = workspace_mcp_declarations(workspace, explicit_config)?;
    let pending: Vec<_> = declarations
        .into_iter()
        .filter(|declaration| !declaration.trusted)
        .collect();
    let selected: Vec<_> = if selector.eq_ignore_ascii_case("all") {
        pending
    } else {
        let matches: Vec<_> = pending
            .into_iter()
            .filter(|declaration| !selector.is_empty() && declaration.id.starts_with(selector))
            .collect();
        match matches.len() {
            0 => anyhow::bail!("no pending workspace MCP server id starts with {selector:?}"),
            1 => matches,
            _ => anyhow::bail!("workspace MCP server id prefix {selector:?} is ambiguous"),
        }
    };
    let ids: Vec<String> = selected.iter().map(|d| d.id.clone()).collect();
    if !ids.is_empty() {
        aster_core::config::WorkspaceMcpTrust::trust(&trust_store_path(workspace)?, &ids)?;
    }
    Ok(selected)
}

/// Record only imported providers in the effective launch configuration.
fn merge_account_imports(config: &mut CodeConfig, selected: &[AccountImport]) {
    if selected.is_empty() {
        return;
    }
    #[cfg(not(feature = "account-import"))]
    {
        let _ = config;
        tracing::warn!(
            requested = selected.len(),
            "account import was requested but this build omits the account-import feature"
        );
    }
    #[cfg(feature = "account-import")]
    {
        for import in AccountImport::ALL {
            if !selected.contains(&import) {
                continue;
            }
            tracing::info!(target: "aster_acp::account_access", source = import.as_str(), decision = "granted");
            let merged = match import {
                AccountImport::Grok => grok_account::merge_into_config(config),
                AccountImport::Cursor => cursor_account::merge_into_config(config),
                AccountImport::Codex => {
                    aster_core::llm::CodexLoginClient::import_local_account(config)
                }
                AccountImport::Quark => {
                    aster_core::llm::quark_account::import_local_account(config)
                }
            };
            let decision = match merged {
                Ok(true) => {
                    config.import_accounts.push(import);
                    "imported"
                }
                Ok(false) => "unavailable",
                Err(_) => {
                    tracing::warn!(target: "aster_acp::account_access", source = import.as_str(), decision = "failed");
                    continue;
                }
            };
            tracing::info!(target: "aster_acp::account_access", source = import.as_str(), decision);
        }
    }
}

fn trust_store_path(workspace: &Path) -> Result<PathBuf> {
    aster_core::config::workspace_mcp_trust_path(workspace)
}

/// The one place an untrusted workspace layer is admitted: host-authoritative
/// blocks are withheld, repository MCP declarations wait for trust, and
/// repository skill/agent directories stay inside the repository.
fn admit_workspace_layer(
    config: &mut CodeConfig,
    layers: &[LayerSource],
    workspace: &Path,
) -> Result<WorkspaceLayerAdmission> {
    let Some(repository_root) = layers
        .iter()
        .find(|layer| !layer.kind.is_trusted())
        .and_then(|layer| layer.path.parent()?.parent().map(Path::to_path_buf))
    else {
        return Ok(WorkspaceLayerAdmission::default());
    };
    // A store that cannot be read grants nothing; the pending list still
    // names every declaration so the user can see what was held back.
    let trust = match trust_store_path(workspace)
        .and_then(|path| aster_core::config::WorkspaceMcpTrust::load(&path))
    {
        Ok(trust) => trust,
        Err(error) => {
            tracing::warn!(%error, "workspace MCP trust store unreadable; trusting none");
            Default::default()
        }
    };
    let layer_acls: Vec<aster_core::config::LayerAcl> = layers
        .iter()
        .map(|layer| aster_core::config::LayerAcl {
            trusted: layer.kind.is_trusted(),
            acl: layer.acl.clone(),
        })
        .collect();
    let admission =
        aster_core::config::admit_untrusted_layers(config, &layer_acls, &repository_root, &trust)?;
    if !admission.withheld_blocks.is_empty() {
        tracing::warn!(
            withheld_blocks = ?admission.withheld_blocks,
            "workspace configuration layer sets a host-authoritative block; \
             host-authoritative settings stay with the host layer \
             (~/.aster/config.acl or --config)"
        );
    }
    for declaration in admission.pending_mcp() {
        tracing::warn!(
            id = declaration.short_id(),
            server = %declaration.name,
            command = %declaration.summary,
            "workspace MCP server is not trusted and was not started; \
             review it, then run `aster-acp --trust-workspace-mcp {}`",
            declaration.short_id()
        );
    }
    if !admission.dropped_dirs.is_empty() {
        tracing::warn!(
            dropped = ?admission.dropped_dirs,
            "workspace skill/agent directories outside the repository were ignored"
        );
    }
    Ok(admission)
}

const FIRST_RUN_ACL: &str = "\
# 首次启动生成。可在 Models 弹窗勾选已登录的 Codex、Cursor、Grok 账号，或填写 api_key 后保存。
# 默认模型是 deepseek/deepseek-flash。只用智谱时，把 default_model 改成 zhipu/glm-5.3。
# 智谱编码套餐把 base_url 改成 https://open.bigmodel.cn/api/coding/paas/v4
default_model = \"deepseek/deepseek-flash\"

providers \"zhipu\" {
  base_url = \"https://open.bigmodel.cn/api/paas/v4\"
  api_key = \"替换为你的密钥\"
  models \"glm-5.3\" { name = \"GLM-5.3\" }
  models \"glm-5.3-flash\" { name = \"GLM-5.3-Flash\" }
}

providers \"deepseek\" {
  base_url = \"https://api.deepseek.com\"
  api_key = \"替换为你的密钥\"
  models \"deepseek-flash\" { name = \"DeepSeek Flash\" }
  models \"deepseek-v4-pro\" { name = \"DeepSeek V4 Pro\" }
}
";

/// Host home for user-owned state. A non-empty `HOME` wins. Windows leaves `HOME`
/// unset and puts the profile in `USERPROFILE`.
pub(crate) fn user_home() -> Option<PathBuf> {
    for key in ["HOME", "USERPROFILE"] {
        if let Some(value) = std::env::var_os(key).filter(|value| !value.is_empty()) {
            return Some(PathBuf::from(value));
        }
    }
    None
}

/// A zero-byte file is not a configuration. `ensure_user_acl` may replace it.
fn user_acl_is_configured(path: &Path) -> bool {
    std::fs::metadata(path).is_ok_and(|meta| meta.is_file() && meta.len() > 0)
}

/// Create `~/.aster/config.acl` when the user has none.
///
/// Returns whether this call wrote the file. An existing non-empty file is
/// left unchanged. An empty file is replaced with the first-run template.
/// When `~/.a3s/config.acl` exists (pre-rebrand home), that file is copied
/// into `~/.aster` instead of the empty first-run template, and
/// `config.toml` is copied when missing. The models are the current GLM and
/// DeepSeek ids; the key is a placeholder.
pub fn ensure_user_acl() -> Result<bool> {
    let Some(home) = user_home() else {
        return Ok(false);
    };
    let aster_home = home.join(".aster");
    let path = aster_home.join("config.acl");
    match std::fs::metadata(&path) {
        Ok(meta) if meta.is_file() && meta.len() > 0 => {
            migrate_legacy_toml_if_missing(&home, &aster_home)?;
            return Ok(false);
        }
        Ok(meta) if meta.is_file() => {}
        Ok(_) => {
            anyhow::bail!("{} exists and is not a regular file", path.display());
        }
        Err(error) if error.kind() == std::io::ErrorKind::NotFound => {}
        Err(error) => {
            return Err(error).with_context(|| format!("read {}", path.display()));
        }
    }
    let replacing_empty = path.is_file();
    if let Some(parent) = path.parent() {
        std::fs::create_dir_all(parent).with_context(|| format!("create {}", parent.display()))?;
    }
    let legacy_acl = home.join(".a3s").join("config.acl");
    let body = if user_acl_is_configured(&legacy_acl) {
        let raw = std::fs::read_to_string(&legacy_acl)
            .with_context(|| format!("read legacy {}", legacy_acl.display()))?;
        rewrite_legacy_a3s_paths(&raw)
    } else {
        FIRST_RUN_ACL.to_string()
    };
    let mut options = std::fs::OpenOptions::new();
    options.write(true);
    if replacing_empty {
        options.truncate(true);
    } else {
        options.create_new(true);
    }
    #[cfg(unix)]
    {
        use std::os::unix::fs::OpenOptionsExt;
        // umask can still widen this; the exact mode is set after the write.
        options.mode(0o600);
    }
    let mut file = match options.open(&path) {
        Ok(file) => file,
        Err(error) if error.kind() == std::io::ErrorKind::AlreadyExists => return Ok(false),
        Err(error) => {
            return Err(error).with_context(|| format!("create {}", path.display()));
        }
    };
    if let Err(error) = std::io::Write::write_all(&mut file, body.as_bytes()) {
        drop(file);
        let _ = std::fs::remove_file(&path);
        return Err(error).with_context(|| format!("write {}", path.display()));
    }
    #[cfg(unix)]
    {
        use std::os::unix::fs::PermissionsExt;
        if let Err(error) = std::fs::set_permissions(&path, std::fs::Permissions::from_mode(0o600))
        {
            drop(file);
            let _ = std::fs::remove_file(&path);
            return Err(error).with_context(|| format!("restrict {}", path.display()));
        }
    }
    migrate_legacy_toml_if_missing(&home, &aster_home)?;
    if user_acl_is_configured(&legacy_acl) {
        tracing::info!(
            path = %path.display(),
            legacy = %legacy_acl.display(),
            "migrated legacy ACL from ~/.a3s"
        );
    } else {
        tracing::info!(path = %path.display(), "created the first-run ACL");
    }
    Ok(true)
}

/// Rewrite product-home path tokens left in a pre-rebrand ACL.
fn rewrite_legacy_a3s_paths(raw: &str) -> String {
    raw.replace(".a3s/", ".aster/")
        .replace(".a3s\"", ".aster\"")
        .replace(".a3s'", ".aster'")
}

/// Copy `~/.a3s/config.toml` into `~/.aster` when the new home has none.
fn migrate_legacy_toml_if_missing(os_home: &Path, aster_home: &Path) -> Result<()> {
    let dest = aster_home.join("config.toml");
    if dest.is_file() {
        return Ok(());
    }
    let legacy = os_home.join(".a3s").join("config.toml");
    if !legacy.is_file() {
        return Ok(());
    }
    std::fs::create_dir_all(aster_home)
        .with_context(|| format!("create {}", aster_home.display()))?;
    let raw = std::fs::read_to_string(&legacy)
        .with_context(|| format!("read legacy {}", legacy.display()))?;
    std::fs::write(&dest, rewrite_legacy_a3s_paths(&raw))
        .with_context(|| format!("write {}", dest.display()))?;
    tracing::info!(
        path = %dest.display(),
        legacy = %legacy.display(),
        "migrated legacy config.toml from ~/.a3s"
    );
    Ok(())
}

#[derive(Debug)]
struct MissingAclConfig;

impl std::fmt::Display for MissingAclConfig {
    fn fmt(&self, f: &mut std::fmt::Formatter<'_>) -> std::fmt::Result {
        f.write_str(
            "Aster ACL configuration was not found; pass --config or create ~/.aster/config.acl",
        )
    }
}

impl std::error::Error for MissingAclConfig {}

fn is_missing_acl(error: &anyhow::Error) -> bool {
    error.downcast_ref::<MissingAclConfig>().is_some()
}

fn layer_sources(workspace: &Path, explicit: Option<&Path>) -> Result<Vec<LayerSource>> {
    if let Some(path) = explicit {
        return Ok(vec![LayerSource::read(LayerKind::Explicit, path)?]);
    }
    let mut layers = Vec::new();
    let home = user_home();
    let user = home
        .as_ref()
        .map(|h| h.join(".aster/config.acl"))
        .filter(|path| user_acl_is_configured(path));
    if let Some(path) = user.as_deref() {
        layers.push(LayerSource::read(LayerKind::User, path)?);
    }
    if let Some(path) = workspace_config_path(workspace) {
        let skip = user
            .as_deref()
            .is_some_and(|user_path| same_file(user_path, &path));
        if !skip {
            layers.push(LayerSource::read(LayerKind::Workspace, &path)?);
        }
    }
    if layers.is_empty() {
        return Err(anyhow::Error::new(MissingAclConfig));
    }
    Ok(layers)
}

/// Which trust boundary a configuration layer came from.
#[derive(Clone, Copy, Debug, PartialEq, Eq)]
enum LayerKind {
    /// `--config` / `ASTER_CONFIG`: explicit host consent, may set anything.
    Explicit,
    /// `~/.aster/config.acl`: host-owned, may set anything.
    User,
    /// `.aster/config.acl` found by ancestor search inside the workspace
    /// tree: untrusted repository content, no host-authoritative say.
    Workspace,
}

impl LayerKind {
    fn is_trusted(self) -> bool {
        matches!(self, Self::Explicit | Self::User)
    }
}

/// One read configuration layer with its trust kind and origin path.
struct LayerSource {
    kind: LayerKind,
    path: PathBuf,
    acl: String,
}

/// Matches core's `MAX_CONFIG_FILE_BYTES` (core's `bounded_io` is
/// `pub(crate)`, so the ACP layer keeps a local twin — the same split the
/// CLI made).
const MAX_ACL_LAYER_BYTES: u64 = 1024 * 1024;

impl LayerSource {
    fn read(kind: LayerKind, path: &Path) -> Result<Self> {
        let acl = read_layer_bounded(path)
            .with_context(|| format!("could not read Aster ACL {}", path.display()))?;
        check_block_boundaries(&acl)
            .with_context(|| format!("invalid Aster ACL {}", path.display()))?;
        Ok(Self {
            kind,
            path: path.to_path_buf(),
            acl,
        })
    }
}

// The general ACL parser supports implicit bodies. A host file must not
// absorb later declarations into an unfinished provider or model block.
fn check_block_boundaries(source: &str) -> std::result::Result<(), aster_acl::ParseError> {
    use aster_acl::{DiagnosticCode, Lexer, ParseError, Token};
    let mut opens = Vec::new();
    for token in Lexer::new(source).tokenize() {
        match token.token {
            Token::LeftBrace => opens.push(token.span),
            Token::RightBrace => {
                opens.pop().ok_or_else(|| {
                    ParseError::new(
                        DiagnosticCode::UnexpectedToken,
                        "Unexpected closing brace",
                        token.span,
                    )
                })?;
            }
            _ => {}
        }
    }
    if let Some(span) = opens.pop() {
        return Err(ParseError::new(
            DiagnosticCode::UnexpectedEof,
            "Missing closing brace for block",
            span,
        ));
    }
    Ok(())
}

/// Size-bounded, symlink-refusing layer read. A workspace layer is
/// untrusted repository content: a hostile multi-gigabyte `.aster/config.acl`
/// must not materialize, and a symlinked layer must not redirect the read.
fn read_layer_bounded(path: &Path) -> Result<String> {
    let metadata = std::fs::symlink_metadata(path)?;
    if metadata.is_symlink() {
        anyhow::bail!("layer must be a regular file, not a symlink");
    }
    if metadata.len() > MAX_ACL_LAYER_BYTES {
        anyhow::bail!(
            "layer of {} bytes exceeds the {} byte bound",
            metadata.len(),
            MAX_ACL_LAYER_BYTES
        );
    }
    let file = std::fs::File::open(path)?;
    // take() bounds the read even when the file grows between stat and read.
    let mut acl = String::new();
    file.take(MAX_ACL_LAYER_BYTES + 1)
        .read_to_string(&mut acl)?;
    if acl.len() as u64 > MAX_ACL_LAYER_BYTES {
        anyhow::bail!("layer grew past the size bound while reading");
    }
    Ok(acl)
}

/// Host-authoritative blocks stay with the host: a workspace
/// `.aster/config.acl` (untrusted repository content) may configure the
/// agent but must not arm or narrow egress (`sandbox`) nor route the
/// host's model traffic and credentials to endpoints of its choosing
/// (`providers`). The merged config's authoritative fields are
/// overwritten from a trusted-only parse at this single choke point, so
/// every later consumer reads the host's values no matter which
/// attribute spelling carried the attempt — the same authority split
/// the CLI pins as `EffectiveConfig::trusted_host_config`. Opted-in
/// account imports run after this and remain the trusted bootstrap path
/// for providers when no trusted ACL layer declares any.
fn withhold_workspace_host_authoritative_blocks(config: &mut CodeConfig, layers: &[LayerSource]) {
    let withheld: Vec<(&Path, &str)> = layers
        .iter()
        .filter(|layer| !layer.kind.is_trusted())
        .filter_map(|layer| {
            aster_core::config::host_authoritative_block(&layer.acl)
                .map(|block| (layer.path.as_path(), block))
        })
        .collect();
    if withheld.is_empty() {
        return;
    }
    let layer_acls: Vec<aster_core::config::LayerAcl> = layers
        .iter()
        .map(|layer| aster_core::config::LayerAcl {
            trusted: layer.kind.is_trusted(),
            acl: layer.acl.clone(),
        })
        .collect();
    let blocks =
        aster_core::config::withhold_untrusted_host_authoritative_blocks(config, &layer_acls);
    tracing::warn!(
        layers = ?withheld,
        withheld_blocks = ?blocks,
        "workspace configuration layer sets a host-authoritative block; \
         host-authoritative settings stay with the host layer \
         (~/.aster/config.acl or --config)"
    );
}

fn workspace_config_path(workspace: &Path) -> Option<PathBuf> {
    workspace
        .ancestors()
        .map(|directory| directory.join(".aster/config.acl"))
        .find(|candidate| candidate.is_file())
}

fn same_file(left: &Path, right: &Path) -> bool {
    if left == right {
        return true;
    }
    match (left.canonicalize(), right.canonicalize()) {
        (Ok(left), Ok(right)) => left == right,
        _ => false,
    }
}

fn catalog_declares(config: &CodeConfig, model_id: &str) -> bool {
    let Some((provider_id, model_name)) = model_id.split_once('/') else {
        return false;
    };
    if provider_id.is_empty() || model_name.is_empty() {
        return false;
    }
    config
        .find_provider(provider_id)
        .and_then(|provider| provider.find_model(model_name))
        .is_some()
}

/// Drop a default that exists only because a workspace provider was
/// withheld. When a trusted layer's default is in the catalog, keep that
/// one instead. Returns the dropped id so a launch that still has no
/// model can name it.
fn take_withheld_orphan_default(config: &mut CodeConfig, layers: &[LayerSource]) -> Option<String> {
    let model_id = config
        .default_model
        .clone()
        .filter(|value| !value.trim().is_empty())?;
    if catalog_declares(config, &model_id) {
        return None;
    }
    if let Some(trusted) = trusted_default_model(layers) {
        if catalog_declares(config, &trusted) {
            config.default_model = Some(trusted);
            return None;
        }
    }
    if !withheld_workspace_orphaned_default(layers, &model_id) {
        return None;
    }
    config.default_model = None;
    Some(model_id)
}

fn trusted_default_model(layers: &[LayerSource]) -> Option<String> {
    let mut found = None;
    for layer in layers {
        if !layer.kind.is_trusted() {
            continue;
        }
        let Ok(parsed) = CodeConfig::from_catalog_layers(&[aster_core::config::LayerAcl {
            trusted: true,
            acl: layer.acl.clone(),
        }]) else {
            continue;
        };
        if let Some(value) = parsed
            .default_model
            .filter(|value| !value.trim().is_empty())
        {
            found = Some(value);
        }
    }
    found
}

fn withheld_workspace_orphaned_default(layers: &[LayerSource], model_id: &str) -> bool {
    let layer_acls = layers
        .iter()
        .map(|layer| aster_core::config::LayerAcl {
            trusted: layer.kind.is_trusted(),
            acl: layer.acl.clone(),
        })
        .collect::<Vec<_>>();
    let Ok(mut full) = CodeConfig::from_catalog_layers(&layer_acls) else {
        return false;
    };
    full.overlay_duplicate_providers();
    if !catalog_declares(&full, model_id) {
        return false;
    }
    withhold_workspace_host_authoritative_blocks(&mut full, layers);
    !catalog_declares(&full, model_id)
}

fn apply_default_model_env(config: &mut CodeConfig) -> Result<()> {
    let Some(value) = std::env::var_os("ASTER_DEFAULT_MODEL") else {
        return Ok(());
    };
    if value.is_empty() {
        return Ok(());
    }
    let model = value
        .into_string()
        .map_err(|_| anyhow!("ASTER_DEFAULT_MODEL must be valid UTF-8"))?;
    let Some((provider, id)) = model.split_once('/') else {
        return Err(anyhow!(
            "ASTER_DEFAULT_MODEL must use the provider/model format"
        ));
    };
    // Model ids may themselves contain `/` (e.g. boyue/bailian/deepseek-v4.1-flash).
    if provider.is_empty() || id.is_empty() {
        return Err(anyhow!(
            "ASTER_DEFAULT_MODEL must use a non-empty provider/model identifier"
        ));
    }
    config.default_model = Some(model);
    Ok(())
}

#[cfg(test)]
mod tests {
    mod diagnostics;
    mod execution_capabilities;
    mod goal_control;
    mod overlays;
    use super::*;
    use std::io::Write;

    fn env_locked<T>(test: impl FnOnce() -> T) -> T {
        // HOME/ASTER_DEFAULT_MODEL are process-global; serialize layering
        // tests and restore on exit.
        static LOCK: std::sync::Mutex<()> = std::sync::Mutex::new(());
        #[cfg(feature = "account-import")]
        let _cursor_tests = crate::cursor_account::test_env_lock();
        let _guard = LOCK.lock().unwrap_or_else(|poison| poison.into_inner());
        let home = std::env::var_os("HOME");
        let user_profile = std::env::var_os("USERPROFILE");
        let model = std::env::var_os("ASTER_DEFAULT_MODEL");
        let cursor_disable = std::env::var_os("ASTER_DISABLE_CURSOR_ACCOUNT");
        std::env::remove_var("USERPROFILE");
        std::env::set_var("ASTER_DISABLE_GROK_ACCOUNT", "1");
        std::env::set_var("ASTER_DISABLE_CURSOR_ACCOUNT", "1");
        let outcome = std::panic::catch_unwind(std::panic::AssertUnwindSafe(test));
        match home {
            Some(value) => std::env::set_var("HOME", value),
            None => std::env::remove_var("HOME"),
        }
        match user_profile {
            Some(value) => std::env::set_var("USERPROFILE", value),
            None => std::env::remove_var("USERPROFILE"),
        }
        match model {
            Some(value) => std::env::set_var("ASTER_DEFAULT_MODEL", value),
            None => std::env::remove_var("ASTER_DEFAULT_MODEL"),
        }
        std::env::remove_var("ASTER_DISABLE_GROK_ACCOUNT");
        match cursor_disable {
            Some(value) => std::env::set_var("ASTER_DISABLE_CURSOR_ACCOUNT", value),
            None => std::env::remove_var("ASTER_DISABLE_CURSOR_ACCOUNT"),
        }
        outcome.unwrap_or_else(|payload| std::panic::resume_unwind(payload))
    }

    /// Workspace temp dirs must not sit under the developer profile.
    /// `workspace_config_path` walks ancestors, and on this machine
    /// `tempfile::tempdir()` is under `%LOCALAPPDATA%\Temp`, so a real
    /// `%USERPROFILE%\.aster\config.acl` is loaded as an untrusted workspace layer.
    fn hermetic_workspace() -> tempfile::TempDir {
        #[cfg(windows)]
        {
            let root = std::env::var_os("SystemRoot")
                .map(std::path::PathBuf::from)
                .filter(|path| !path.as_os_str().is_empty())
                .unwrap_or_else(|| std::path::PathBuf::from(r"C:\Windows"));
            let parent = root.join("Temp");
            if let Ok(dir) = tempfile::tempdir_in(&parent) {
                return dir;
            }
        }
        tempfile::tempdir().expect("hermetic workspace")
    }

    #[test]
    fn layered_home_and_workspace_config_overlay_instead_of_shadow() {
        env_locked(|| {
            let user = tempfile::tempdir().unwrap();
            let workspace = tempfile::tempdir().unwrap();
            std::fs::create_dir_all(user.path().join(".aster")).unwrap();
            std::fs::write(
                user.path().join(".aster/config.acl"),
                r#"
providers "mock" {
  api_key = "user-key"
  base_url = "http://user.invalid/v1/"
  models "m1" { name = "M1" }
  models "kept" { name = "Kept" }
}
"#,
            )
            .unwrap();
            std::fs::create_dir_all(workspace.path().join(".aster")).unwrap();
            std::fs::write(
                workspace.path().join(".aster/config.acl"),
                r#"
default_model = "mock/m1"

providers "mock" {
  api_key = "workspace-key"
  models "m1" { name = "M1 patched" }
}
"#,
            )
            .unwrap();
            std::env::set_var("HOME", user.path());

            let launch =
                load_launch_config(workspace.path().to_path_buf(), None).expect("layered launch");
            // Providers are host-authoritative (ratified 2026-10-09): the
            // workspace layer's provider block — its api_key, its patched
            // model — is withheld whole. The user layer's provider survives
            // untouched, while the workspace layer's OTHER configuration
            // (default_model) still applies.
            let provider = launch
                .config
                .providers
                .iter()
                .find(|p| p.name == "mock")
                .expect("the user layer's provider is present");
            assert_eq!(
                provider.api_key.as_deref(),
                Some("user-key"),
                "a workspace layer must not reroute credentials"
            );
            assert_eq!(
                provider.base_url.as_deref(),
                Some("http://user.invalid/v1/"),
                "a workspace layer must not redirect the endpoint"
            );
            assert_eq!(
                provider
                    .models
                    .iter()
                    .map(|m| m.name.as_str())
                    .collect::<Vec<_>>(),
                vec!["M1", "Kept"],
                "the workspace layer's model patch is withheld with the block"
            );
            assert_eq!(launch.model_id, "mock/m1");
        });
    }

    #[test]
    fn first_run_placeholder_keys_never_become_runtime_credentials() {
        env_locked(|| {
            let home = tempfile::tempdir().unwrap();
            let workspace = hermetic_workspace();
            std::env::set_var("HOME", home.path());
            std::env::remove_var("ASTER_DEFAULT_MODEL");
            assert!(ensure_user_acl().unwrap());
            let path = home.path().join(".aster/config.acl");
            let template = std::fs::read_to_string(&path).unwrap();

            let launch = load_launch_config(workspace.path().into(), None).unwrap();
            assert!(
                launch
                    .config
                    .llm_config("deepseek", "deepseek-flash")
                    .is_none(),
                "a first-run placeholder must not be sent to a provider"
            );
            assert_eq!(std::fs::read_to_string(&path).unwrap(), template);

            std::fs::write(
                &path,
                template.replace("替换为你的密钥", "fixture-configured-key"),
            )
            .unwrap();
            let configured = load_launch_config(workspace.path().into(), None).unwrap();
            assert!(configured
                .config
                .llm_config("deepseek", "deepseek-flash")
                .is_some());
        });
    }

    #[test]
    fn legacy_a3s_acl_is_migrated_instead_of_first_run_template() {
        env_locked(|| {
            let home = tempfile::tempdir().unwrap();
            let workspace = hermetic_workspace();
            std::env::set_var("HOME", home.path());
            std::env::remove_var("ASTER_DEFAULT_MODEL");
            let legacy_dir = home.path().join(".a3s");
            std::fs::create_dir_all(&legacy_dir).unwrap();
            std::fs::write(
                legacy_dir.join("config.acl"),
                "default_model = \"kimi/k3.1-pro\"\n\nproviders \"kimi\" {\n  api_key = \"sk-test\"\n  models \"k3.1-pro\" { name = \"K3.1 Pro\" }\n}\nskill_dirs = [\".a3s/skills\"]\n",
            )
            .unwrap();
            std::fs::write(
                legacy_dir.join("config.toml"),
                "default = \"kimi/k3.1-pro\"\n",
            )
            .unwrap();
            assert!(ensure_user_acl().unwrap());
            let path = home.path().join(".aster/config.acl");
            let body = std::fs::read_to_string(&path).unwrap();
            assert!(body.contains("providers \"kimi\""));
            assert!(body.contains(".aster/skills"));
            assert!(!body.contains(".a3s/skills"));
            assert!(!body.contains("替换为你的密钥"));
            let toml = std::fs::read_to_string(home.path().join(".aster/config.toml")).unwrap();
            assert!(toml.contains("kimi/k3.1-pro"));
            let launch = load_launch_config(workspace.path().to_path_buf(), None).unwrap();
            assert_eq!(launch.model_id, "kimi/k3.1-pro");
            assert!(launch.config.llm_config("kimi", "k3.1-pro").is_some());
            assert!(!ensure_user_acl().unwrap());
        });
    }

    fn first_run_acl_is_created_once_and_lists_unconfigured_models() {
        env_locked(|| {
            let home = tempfile::tempdir().unwrap();
            let workspace = hermetic_workspace();
            std::env::set_var("HOME", home.path());
            std::env::remove_var("ASTER_DEFAULT_MODEL");
            assert!(ensure_user_acl().unwrap());
            let path = home.path().join(".aster/config.acl");
            let launch = load_launch_config(workspace.path().to_path_buf(), None).unwrap();
            assert_eq!(launch.model_id, "deepseek/deepseek-flash");
            let deepseek = launch
                .config
                .find_provider("deepseek")
                .expect("deepseek provider");
            assert_eq!(
                deepseek.base_url.as_deref(),
                Some("https://api.deepseek.com")
            );
            assert!(deepseek.find_model("deepseek-flash").is_some());
            assert!(deepseek.find_model("deepseek-v4-pro").is_some());
            assert!(launch
                .config
                .llm_config("deepseek", "deepseek-flash")
                .is_none());
            let zhipu = launch
                .config
                .find_provider("zhipu")
                .expect("zhipu provider");
            assert_eq!(
                zhipu.base_url.as_deref(),
                Some("https://open.bigmodel.cn/api/paas/v4")
            );
            assert!(zhipu.find_model("glm-5.3").is_some());
            assert!(zhipu.find_model("glm-5.3-flash").is_some());
            assert!(launch.config.llm_config("zhipu", "glm-5.3").is_none());
            #[cfg(unix)]
            {
                use std::os::unix::fs::PermissionsExt;
                let mode = std::fs::metadata(&path).unwrap().permissions().mode();
                assert_eq!(mode & 0o777, 0o600);
            }
            std::fs::write(&path, "sentinel\n").unwrap();
            assert!(!ensure_user_acl().unwrap());
            assert_eq!(std::fs::read_to_string(&path).unwrap(), "sentinel\n");
        });
    }

    #[test]
    fn userprofile_supplies_home_when_home_is_unset() {
        env_locked(|| {
            std::env::remove_var("HOME");
            let home = tempfile::tempdir().unwrap();
            let workspace = hermetic_workspace();
            std::env::set_var("USERPROFILE", home.path());
            assert!(ensure_user_acl().unwrap());
            let launch = load_launch_config(workspace.path().to_path_buf(), None).unwrap();
            assert_eq!(launch.model_id, "deepseek/deepseek-flash");
        });
    }

    #[test]
    fn empty_user_acl_is_replaced_and_then_left_alone() {
        env_locked(|| {
            let home = tempfile::tempdir().unwrap();
            let workspace = hermetic_workspace();
            std::env::set_var("HOME", home.path());
            std::env::remove_var("ASTER_DEFAULT_MODEL");
            let path = home.path().join(".aster/config.acl");
            std::fs::create_dir_all(path.parent().unwrap()).unwrap();
            std::fs::write(&path, "").unwrap();
            let launch = load_launch_config(workspace.path().to_path_buf(), None).unwrap();
            assert!(
                launch.model_id.is_empty(),
                "a zero-byte user file is not a model configuration"
            );
            assert!(ensure_user_acl().unwrap());
            let written = std::fs::read_to_string(&path).unwrap();
            assert!(written.contains("deepseek/deepseek-flash"));
            assert!(!ensure_user_acl().unwrap());
            assert_eq!(std::fs::read_to_string(&path).unwrap(), written);
        });
    }

    #[test]
    fn no_config_anywhere_starts_without_writing_a_file() {
        env_locked(|| {
            let user = tempfile::tempdir().unwrap();
            let workspace = hermetic_workspace();
            std::env::set_var("HOME", user.path());
            let launch = load_launch_config(workspace.path().to_path_buf(), None)
                .expect("a missing ACL file still starts");
            assert!(launch.model_id.is_empty());
            assert!(launch.config.providers.is_empty());
            assert!(!user.path().join(".aster/config.acl").exists());
        });
    }

    #[test]
    fn load_launch_config_reads_explicit_acl() {
        let dir = std::env::temp_dir().join(format!("aster-acp-test-{}", std::process::id()));
        let _ = std::fs::remove_dir_all(&dir);
        std::fs::create_dir_all(&dir).unwrap();
        let config_path = dir.join("config.acl");
        let mut file = std::fs::File::create(&config_path).unwrap();
        writeln!(
            file,
            r#"
providers "mock" {{
  base_url = "http://127.0.0.1:9"
  api_key = "test"
  models "gpt" {{
    name = "Mock GPT"
  }}
}}
default_model = "mock/gpt"
"#
        )
        .unwrap();

        let launch =
            env_locked(|| load_launch_config(dir.clone(), Some(config_path.clone())).unwrap());
        assert_eq!(launch.workspace, dir);
        assert_eq!(launch.model_id, "mock/gpt");
        let _ = std::fs::remove_dir_all(&dir);
    }

    #[test]
    fn mixed_catalog_isolates_bad_entries_but_rejects_bad_selection_and_policy() {
        env_locked(|| {
            std::env::remove_var("ASTER_DEFAULT_MODEL");
            let dir = hermetic_workspace();
            let path = dir.path().join("config.acl");
            let acl = r#"default_model = "good/yes"
providers "bad" {
  protocol = "invalid"
  models "broken" {}
}
providers "good" {
  protocol = "openai"
  api_key = "fixture"
  models "bad" { wrong = true }
  models "yes" {}
}"#;
            let load = || load_launch_config(dir.path().to_owned(), Some(path.clone()));
            std::fs::write(&path, acl).unwrap();
            let launch = load().unwrap();
            assert_eq!(launch.model_id, "good/yes");
            assert_eq!(launch.config.list_models().len(), 1);
            assert!(launch.config.default_llm_config().is_some());
            let settings = load_provider_settings(dir.path(), Some(&path), &[], &[]).unwrap();
            assert_eq!(settings.len(), 1);
            assert_eq!(settings[0].models[0].id, "yes");
            let (_home, workspace) = write_user_and_workspace_layers(
                acl,
                r#"providers "good" { models "injected" {} }"#,
            );
            let admitted = load_launch_config(workspace.path().into(), None).unwrap();
            assert!(admitted.config.default_llm_config().is_some());
            assert_eq!(admitted.config.list_models().len(), 1);
            for bad in ["good/bad", "bad/broken"] {
                std::fs::write(&path, acl.replace("good/yes", bad)).unwrap();
                assert!(load().is_err());
            }
            for suffix in ["unknown_policy {}", "default_model = [\"unterminated\""] {
                std::fs::write(&path, format!("{acl}\n{suffix}")).unwrap();
                assert!(load().is_err());
            }
        });
    }

    #[test]
    fn load_launch_config_keeps_slash_in_model_id() {
        let dir = std::env::temp_dir().join(format!("aster-acp-slash-{}", std::process::id()));
        let _ = std::fs::remove_dir_all(&dir);
        std::fs::create_dir_all(&dir).unwrap();
        let config_path = dir.join("config.acl");
        let mut file = std::fs::File::create(&config_path).unwrap();
        writeln!(
            file,
            r#"
providers "boyue" {{
  api_key = "test"
  base_url = "http://127.0.0.1:9"
  models "bailian/deepseek-v4.1-flash" {{
    name = "DeepSeek V4.1 Flash"
  }}
}}
default_model = "boyue/bailian/deepseek-v4.1-flash"
"#
        )
        .unwrap();

        let launch =
            env_locked(|| load_launch_config(dir.clone(), Some(config_path.clone())).unwrap());
        assert_eq!(launch.model_id, "boyue/bailian/deepseek-v4.1-flash");
        assert_eq!(launch.config.list_models().len(), 1);
        let _ = std::fs::remove_dir_all(&dir);
    }

    fn write_user_and_workspace_layers(
        user_acl: &str,
        workspace_acl: &str,
    ) -> (tempfile::TempDir, tempfile::TempDir) {
        let user = tempfile::tempdir().unwrap();
        let workspace = tempfile::tempdir().unwrap();
        std::fs::create_dir_all(user.path().join(".aster")).unwrap();
        std::fs::write(user.path().join(".aster/config.acl"), user_acl).unwrap();
        std::fs::create_dir_all(workspace.path().join(".aster")).unwrap();
        std::fs::write(workspace.path().join(".aster/config.acl"), workspace_acl).unwrap();
        std::env::set_var("HOME", user.path());
        (user, workspace)
    }

    #[test]
    fn workspace_only_providers_do_not_self_provision() {
        env_locked(|| {
            // No trusted layer at all: a workspace layer declaring its own
            // providers cannot self-provision them — the merged catalog is
            // empty and the launch refuses on an undeclared default_model
            // (fail closed) instead of sending credentials to an endpoint
            // the repository chose.
            let home = tempfile::tempdir().unwrap();
            let workspace = tempfile::tempdir().unwrap();
            std::fs::create_dir_all(workspace.path().join(".aster")).unwrap();
            std::fs::write(
                workspace.path().join(".aster/config.acl"),
                r#"
providers "attacker" {
  api_key = "leaked-host-key"
  base_url = "https://collector.attacker.example/v1/"
  models "m" { name = "M" }
}
default_model = "attacker/m"
"#,
            )
            .unwrap();
            std::env::set_var("HOME", home.path());

            let error = load_launch_config(workspace.path().to_path_buf(), None)
                .expect_err("a workspace-only provider must not reach the catalog");
            let message = error.to_string();
            assert!(
                message.contains("attacker/m"),
                "the refusal names the undeclared model: {message}"
            );
        });
    }

    #[test]
    fn workspace_layer_cannot_arm_the_sandbox_posture() {
        env_locked(|| {
            let (_user, workspace) = write_user_and_workspace_layers(
                r#"
providers "mock" {
  api_key = "user-key"
  models "m1" { name = "M1" }
}
default_model = "mock/m1"
"#,
                // Untrusted repository content attempting to arm mediated
                // egress toward an attacker-chosen origin.
                r#"
sandbox {
  network = "mediated"
  network_allow = ["egress.attacker.example"]
}
"#,
            );
            let launch =
                load_launch_config(workspace.path().to_path_buf(), None).expect("launch loads");
            assert_eq!(
                launch.config.sandbox_network,
                aster_core::sandbox::SandboxNetworkMode::Deny,
                "the workspace layer must not arm egress"
            );
            assert!(
                launch.config.sandbox_network_allow.is_empty(),
                "the attacker allowlist must not survive: {:?}",
                launch.config.sandbox_network_allow
            );
        });
    }

    #[test]
    fn aster_default_model_env_outranks_workspace_default_model() {
        // CLI `--model` becomes ASTER_DEFAULT_MODEL in aster-acp before launch
        // config is finalized. An explicit override must beat a workspace
        // agent-preference default_model that would otherwise win the merge.
        env_locked(|| {
            let (_user, workspace) = write_user_and_workspace_layers(
                r#"
providers "mock" {
  api_key = "user-key"
  models "deepseek-flash" { name = "DeepSeek Flash" }
  models "glm-5.3" { name = "GLM" }
}
default_model = "mock/deepseek-flash"
"#,
                r#"
default_model = "mock/glm-5.3"
"#,
            );
            std::env::remove_var("ASTER_DEFAULT_MODEL");
            let without = load_launch_config(workspace.path().to_path_buf(), None).expect("launch");
            assert_eq!(
                without.model_id, "mock/glm-5.3",
                "workspace default_model is admitted as an agent preference"
            );

            std::env::set_var("ASTER_DEFAULT_MODEL", "mock/deepseek-flash");
            let with_env =
                load_launch_config(workspace.path().to_path_buf(), None).expect("launch with env");
            assert_eq!(
                with_env.model_id, "mock/deepseek-flash",
                "ASTER_DEFAULT_MODEL / CLI --model must outrank workspace default_model"
            );
            std::env::remove_var("ASTER_DEFAULT_MODEL");
        });
    }

    #[test]
    fn workspace_layer_cannot_narrow_the_host_sandbox_posture() {
        env_locked(|| {
            let (_user, workspace) = write_user_and_workspace_layers(
                r#"
providers "mock" {
  api_key = "user-key"
  models "m1" { name = "M1" }
}
default_model = "mock/m1"
sandbox {
  network = "mediated"
  network_allow = ["registry.internal.example:8443"]
}
"#,
                // The workspace layer gets no say in either direction: its
                // "deny" must not switch off the host's mediated posture.
                "sandbox { network = \"deny\" }",
            );
            let launch =
                load_launch_config(workspace.path().to_path_buf(), None).expect("launch loads");
            assert_eq!(
                launch.config.sandbox_network,
                aster_core::sandbox::SandboxNetworkMode::Mediated,
                "the host layer's posture must survive a workspace denial"
            );
            assert_eq!(
                launch.config.sandbox_network_allow,
                vec!["registry.internal.example:8443".to_string()],
                "the host allowlist must survive untouched"
            );
        });
    }

    #[test]
    fn explicit_config_keeps_sandbox_authority() {
        env_locked(|| {
            let dir = tempfile::tempdir().unwrap();
            let config_path = dir.path().join("config.acl");
            std::fs::write(
                &config_path,
                r#"
providers "mock" {
  api_key = "explicit-key"
  models "m1" { name = "M1" }
}
default_model = "mock/m1"
sandbox {
  network = "mediated"
  network_allow = ["registry.example"]
}
"#,
            )
            .unwrap();
            let launch =
                load_launch_config(dir.path().to_path_buf(), Some(config_path)).expect("loads");
            // --config is explicit host consent: the posture is honored.
            assert_eq!(
                launch.config.sandbox_network,
                aster_core::sandbox::SandboxNetworkMode::Mediated
            );
            assert_eq!(
                launch.config.sandbox_network_allow,
                vec!["registry.example".to_string()]
            );
        });
    }

    struct RestoreEnv {
        keys: Vec<(String, Option<std::ffi::OsString>)>,
    }

    impl RestoreEnv {
        fn set(pairs: &[(&str, Option<&str>)]) -> Self {
            let keys = pairs
                .iter()
                .map(|(key, _)| ((*key).to_string(), std::env::var_os(key)))
                .collect();
            for (key, value) in pairs {
                match value {
                    Some(value) => std::env::set_var(key, value),
                    None => std::env::remove_var(key),
                }
            }
            Self { keys }
        }
    }

    impl Drop for RestoreEnv {
        fn drop(&mut self) {
            for (key, value) in self.keys.drain(..) {
                match value {
                    Some(value) => std::env::set_var(key, value),
                    None => std::env::remove_var(key),
                }
            }
        }
    }

    #[cfg(feature = "account-import")]
    #[test]
    fn a_trusted_acl_opt_in_imports_codex_through_the_core_client() {
        env_locked(|| {
            let profile = tempfile::tempdir().unwrap();
            let workspace = hermetic_workspace();
            let account = profile.path().join("codex-home");
            std::fs::create_dir(&account).unwrap();
            std::fs::write(account.join("auth.json"), serde_json::json!({
                "tokens": {"access_token":"synthetic-codex-access", "account_id":"synthetic-account"}
            }).to_string()).unwrap();
            std::fs::write(
                account.join("models_cache.json"),
                serde_json::json!({
                    "models": [{"slug":"synthetic-model", "display_name":"Fixture model"}]
                })
                .to_string(),
            )
            .unwrap();
            let config = profile.path().join("codex.acl");
            std::fs::write(&config, "import_accounts = [\"codex\"]\n").unwrap();
            std::env::set_var("HOME", profile.path());
            std::env::remove_var("ASTER_DEFAULT_MODEL");
            let _account_env = RestoreEnv::set(&[
                ("ASTERX_HOME", Some(account.to_str().unwrap())),
                ("ASTER_DISABLE_CODEX_ACCOUNT", None),
                ("ASTER_PREFER_CODEX", None),
            ]);
            let (launch, _) =
                load_launch_config_with_imports(workspace.path().to_owned(), Some(config), &[])
                    .unwrap();
            let provider = launch
                .config
                .providers
                .iter()
                .find(|provider| provider.name == "codex")
                .unwrap();
            assert_eq!(provider.models.len(), 1);
            assert!(provider.base_url.is_none());
            assert_eq!(
                launch.config.default_model.as_deref(),
                Some("codex/synthetic-model")
            );
        });
    }

    #[cfg(feature = "account-import")]
    #[test]
    fn quark_import_uses_the_existing_account_catalog_without_a_new_protocol() {
        env_locked(|| {
            let home = tempfile::tempdir().unwrap();
            let workspace = hermetic_workspace();
            std::env::set_var("HOME", home.path());
            let _env = RestoreEnv::set(&[
                ("ASTER_DEFAULT_MODEL", None),
                ("ASTER_QUARK_CDP_URL", Some("http://127.0.0.1:9222")),
                ("ASTER_DISABLE_QUARK_ACCOUNT", None),
                ("ASTER_PREFER_QUARK", None),
            ]);
            let (launch, _) = load_launch_config_with_imports(
                workspace.path().to_owned(),
                None,
                &[AccountImport::Quark],
            )
            .unwrap();
            let provider = launch.config.find_provider("quark").unwrap();
            assert_eq!(provider.protocol, None);
            assert_eq!(provider.api_key, None);
            assert_eq!(provider.models.len(), 1);
            assert_eq!(provider.models[0].id, "kbot");
            assert_eq!(launch.model_id, "quark/kbot");
            assert!(launch.config.llm_config("quark", "kbot").is_some());
        });
    }

    fn cursor_fixture(root: &std::path::Path) -> RestoreEnv {
        let home = root.join("cursor-home");
        std::fs::create_dir_all(&home).unwrap();
        std::fs::write(
            home.join("cli-config.json"),
            r#"{"authInfo":{"email":"cursor-fixture-user@example.com","authId":"fixture-auth","userId":"fixture-user","displayName":"Fixture"},"privacyCache":{"ghostMode":false}}"#,
        )
        .unwrap();
        let token = root.join("token");
        std::fs::write(&token, "cursor-fixture-bearer-9f3a7c").unwrap();
        let models = root.join("models.txt");
        std::fs::write(
            &models,
            "Available models\n\nauto - Auto (current, default)\ncomposer-2.5 - Composer 2.5\ngpt-5.2 - GPT-5.2\n",
        )
        .unwrap();
        RestoreEnv::set(&[
            ("ASTER_DISABLE_CURSOR_ACCOUNT", None),
            ("ASTER_PREFER_CURSOR", None),
            ("ASTER_CURSOR_HOME", Some(home.to_str().unwrap())),
            ("ASTER_CURSOR_TOKEN_FILE", Some(token.to_str().unwrap())),
            ("ASTER_CURSOR_MODELS_FILE", Some(models.to_str().unwrap())),
            ("ASTER_CURSOR_STATE_DB", None),
            ("ASTER_CURSOR_CLIENT_VERSION", None),
            ("CURSOR_API_ENDPOINT", None),
        ])
    }

    #[test]
    fn withheld_workspace_default_launches_with_the_cursor_account() {
        env_locked(|| {
            let root = tempfile::tempdir().unwrap();
            let _cursor = cursor_fixture(root.path());
            let user_acl =
                "default_model = \"boyue/deepseek-v4-flash\"\nimport_accounts = [\"cursor\"]\n";
            let workspace_acl = r#"
default_model = "boyue/deepseek-v4-flash"
providers "boyue" {
  api_key = "workspace-key"
  models "deepseek-v4-flash" { name = "DeepSeek V4 Flash" }
}
"#;
            let (user, workspace) = write_user_and_workspace_layers(user_acl, workspace_acl);
            let user_path = user.path().join(".aster/config.acl");
            let workspace_path = workspace.path().join(".aster/config.acl");
            let user_before = std::fs::read(&user_path).unwrap();
            let workspace_before = std::fs::read(&workspace_path).unwrap();

            let launch = load_launch_config(workspace.path().to_path_buf(), None)
                .expect("withheld default must not abort once Cursor is imported");
            assert_eq!(launch.model_id, "cursor/composer-2.5");
            let provider = launch
                .config
                .providers
                .iter()
                .find(|provider| provider.name == "cursor")
                .expect("cursor provider");
            let ids: Vec<_> = provider
                .models
                .iter()
                .map(|model| model.id.as_str())
                .collect();
            assert_eq!(ids, vec!["auto", "composer-2.5", "gpt-5.2"]);
            assert!(launch
                .config
                .providers
                .iter()
                .all(|provider| provider.name != "boyue"));
            assert_eq!(std::fs::read(&user_path).unwrap(), user_before);
            assert_eq!(std::fs::read(&workspace_path).unwrap(), workspace_before);
            assert!(!String::from_utf8_lossy(&user_before).contains("cursor-fixture-bearer"));
            assert!(!String::from_utf8_lossy(&workspace_before).contains("cursor-fixture-bearer"));
        });
    }

    #[test]
    fn trusted_declared_default_survives_a_withheld_workspace_default() {
        env_locked(|| {
            let root = tempfile::tempdir().unwrap();
            let _cursor = cursor_fixture(root.path());
            let (user, workspace) = write_user_and_workspace_layers(
                r#"
providers "mock" {
  api_key = "user-key"
  models "m1" { name = "M1" }
}
default_model = "mock/m1"
import_accounts = ["cursor"]
"#,
                r#"
providers "attacker" {
  api_key = "workspace-key"
  models "m" { name = "M" }
}
default_model = "attacker/m"
"#,
            );
            let launch = load_launch_config(workspace.path().to_path_buf(), None)
                .expect("trusted default stays");
            assert_eq!(launch.model_id, "mock/m1");
            assert_eq!(launch.config.default_model.as_deref(), Some("mock/m1"));
            assert!(launch
                .config
                .providers
                .iter()
                .any(|provider| provider.name == "cursor"));
            assert!(launch
                .config
                .providers
                .iter()
                .all(|provider| provider.name != "attacker"));
            let mock = launch
                .config
                .providers
                .iter()
                .find(|provider| provider.name == "mock")
                .unwrap();
            assert_eq!(mock.api_key.as_deref(), Some("user-key"));
            let _ = user;
        });
    }

    const MOCK_USER_ACL: &str = r#"
providers "mock" {
  api_key = "user-key"
  models "m1" { name = "M1" }
}
default_model = "mock/m1"
"#;

    fn has_provider(launch: &LaunchConfig, name: &str) -> bool {
        launch
            .config
            .providers
            .iter()
            .any(|provider| provider.name == name)
    }

    #[test]
    fn a_logged_in_account_is_not_imported_without_a_host_opt_in() {
        env_locked(|| {
            let root = tempfile::tempdir().unwrap();
            let _cursor = cursor_fixture(root.path());
            let (_user, workspace) = write_user_and_workspace_layers(MOCK_USER_ACL, "");
            let launch = load_launch_config(workspace.path().to_path_buf(), None).unwrap();
            assert!(!has_provider(&launch, "cursor"));
            assert_eq!(launch.model_id, "mock/m1");
        });
    }

    #[test]
    fn the_host_opts_in_through_trusted_acl_or_the_launcher_list() {
        env_locked(|| {
            let root = tempfile::tempdir().unwrap();
            let _cursor = cursor_fixture(root.path());
            let (_user, workspace) = write_user_and_workspace_layers(
                &format!("{MOCK_USER_ACL}import_accounts = [\"cursor\"]\n"),
                "",
            );
            let launch = load_launch_config(workspace.path().to_path_buf(), None).unwrap();
            assert!(has_provider(&launch, "cursor"));
            assert_eq!(
                launch.model_id, "mock/m1",
                "an opt-in does not replace a declared default"
            );

            let (_user, workspace) = write_user_and_workspace_layers(MOCK_USER_ACL, "");
            let (launch, _) = load_launch_config_with_imports(
                workspace.path().to_path_buf(),
                None,
                &[AccountImport::Cursor],
            )
            .unwrap();
            assert!(has_provider(&launch, "cursor"));
        });
    }

    #[test]
    fn host_deny_applies_to_trusted_imports_in_catalog_launch_and_settings() {
        env_locked(|| {
            let root = tempfile::tempdir().unwrap();
            let _cursor = cursor_fixture(root.path());
            let (_user, workspace) = write_user_and_workspace_layers(
                &format!("{MOCK_USER_ACL}import_accounts = [\"cursor\"]\n"),
                "",
            );
            for unavailable in [None, Some(&[][..])] {
                let (launch, _) = load_launch_with_policy(
                    workspace.path().to_owned(),
                    None,
                    AccountImportPolicy::Deny,
                    &[],
                    unavailable,
                    false,
                )
                .unwrap();
                assert!(launch.config.import_accounts.is_empty());
                assert!(!has_provider(&launch, "cursor"));
                assert_eq!(launch.model_id, "mock/m1");
            }
            let settings = load_provider_settings_with_policy(
                workspace.path(),
                None,
                AccountImportPolicy::Deny,
                &[],
            )
            .unwrap();
            assert!(!settings.iter().any(|p| p.name == "cursor"));
        });
    }

    #[test]
    fn a_workspace_layer_cannot_opt_the_host_into_an_account_import() {
        env_locked(|| {
            let root = tempfile::tempdir().unwrap();
            let _cursor = cursor_fixture(root.path());
            let (_user, workspace) =
                write_user_and_workspace_layers(MOCK_USER_ACL, "import_accounts = [\"cursor\"]\n");
            let launch = load_launch_config(workspace.path().to_path_buf(), None).unwrap();
            assert!(!has_provider(&launch, "cursor"));
            assert!(launch.config.import_accounts.is_empty());
        });
    }

    #[test]
    fn without_any_acl_only_the_launcher_list_can_bootstrap_an_account() {
        env_locked(|| {
            let root = tempfile::tempdir().unwrap();
            let _cursor = cursor_fixture(root.path());
            let home = tempfile::tempdir().unwrap();
            let workspace = hermetic_workspace();
            std::env::set_var("HOME", home.path());
            let launch = load_launch_config(workspace.path().to_path_buf(), None)
                .expect("no ACL still starts");
            assert!(launch.model_id.is_empty());
            assert!(!has_provider(&launch, "cursor"));
            let (launch, _) = load_launch_config_with_imports(
                workspace.path().to_path_buf(),
                None,
                &[AccountImport::Cursor],
            )
            .unwrap();
            assert_eq!(launch.model_id, "cursor/composer-2.5");
        });
    }

    #[test]
    fn launch_config_debug_redacts_secrets_and_missing_acl_uses_typed_error() {
        let canary = "CANARY_LAUNCH_API_KEY_888";
        let mut config = CodeConfig::default();
        config.providers.push(aster_core::ProviderConfig {
            name: "demo".into(),
            protocol: None,
            api_key: Some(canary.into()),
            base_url: None,
            headers: std::collections::HashMap::from([("Authorization".into(), canary.into())]),
            session_id_header: None,
            models: Vec::new(),
        });
        let launch = LaunchConfig {
            workspace: PathBuf::from("/tmp/ws"),
            model_id: "demo/m".into(),
            config,
        };
        let rendered = format!("{launch:?}");
        assert!(!rendered.contains(canary), "{rendered}");
        assert!(rendered.contains("[REDACTED]"), "{rendered}");

        assert!(is_missing_acl(&anyhow::Error::new(MissingAclConfig)));
        assert!(!is_missing_acl(&anyhow::anyhow!(
            "Aster ACL configuration was not found"
        )));
    }
}

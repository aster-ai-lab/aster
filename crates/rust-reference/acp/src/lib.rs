//! ACP stdio agent over aster-core 9.5.1.
//!
//! Desktop hosts start this process for a session. The Aster terminal
//! binary links `aster-pager` and `aster-shell` in-process.
//!
//! Wire entities (Session, Prompt, Turn, Run) and queue semantics are pinned in
//! `PROTOCOL.md` next to this crate's manifest, with a golden fixture gate.

mod agent;
pub mod approval_learning;
#[cfg(feature = "svg-png")]
mod artifact_image;
mod computer_use;
mod config;
#[cfg(feature = "account-import")]
mod cursor_account;
mod document_read;
mod engineering;
pub mod form_request;
mod goal;
#[cfg(feature = "account-import")]
mod grok_account;
mod harness_assemble;
mod host_context;
mod knowledge_compile;
mod local_assets;
pub mod log_file;
mod memory_search;
mod office_file;
mod office_read;
mod output_check;
mod plugin_mcp;
mod plugin_selection;
mod plugin_tools;
mod plugin_workspace;
mod run_observation;
mod sampling_consent;
mod turn_cancel;
pub mod unattended;
mod unconfigured_model;
mod wiki_search;
mod workspace_browser;

pub use agent::AsterCodeAgent;
pub use config::{
    ensure_user_acl, load_configured_desktop_catalog, load_desktop_catalog, load_launch_config,
    load_launch_config_with_admission, load_launch_config_with_imports,
    load_launch_config_with_overlays, load_launch_with_policy, load_provider_settings,
    load_provider_settings_with_policy, provider_file, trust_workspace_mcp,
    workspace_mcp_declarations, AccountImportPolicy, LaunchConfig,
};
pub use plugin_selection::PluginSelectionHost;

/// Project one tool through the posture the next admission freezes.
///
/// `deny_rule` is part of that policy. Deny and ask do not call `execute`.
/// Always-approve adds execute-lane allows; a deny rule still wins.
pub fn check_admitted_tool<T>(
    posture: &str,
    deny_rule: &str,
    tool: &str,
    args: &serde_json::Value,
    execute: impl FnOnce() -> T,
) -> Result<T, &'static str> {
    let policy = aster_core::permissions::policy_for_posture(posture).deny(deny_rule);
    match aster_core::fact_control::admit_tool_call(&policy, tool, args, execute) {
        Ok(value) => Ok(value),
        Err(aster_core::permissions::PermissionDecision::Deny) => Err("deny"),
        Err(aster_core::permissions::PermissionDecision::Ask) => Err("ask"),
        Err(aster_core::permissions::PermissionDecision::Allow) => Err("allow"),
    }
}

#[cfg(test)]
mod test_support;

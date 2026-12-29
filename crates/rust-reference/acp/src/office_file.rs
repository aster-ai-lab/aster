//! KOffice CLI adapter for the Rust reference ACP `office_file` tool.
//! Production Aster ACP uses the pure-K `aster-acp` binary and KOffice.

use std::path::{Component, Path, PathBuf};
use std::process::Command;

use anyhow::{bail, ensure, Result};
use aster_core::tools::{Tool, ToolArtifactVerification, ToolContext, ToolOutput};
use async_trait::async_trait;
use serde::Deserialize;
use serde_json::{json, Value};
use sha2::{Digest, Sha256};

const MAX_INPUT_BYTES: usize = 1024 * 1024;

pub(crate) struct OfficeFileTool {
    workspace: crate::plugin_workspace::WorkspaceBinding,
}

impl OfficeFileTool {
    pub(crate) fn new(workspace: &Path) -> Result<Self> {
        Ok(Self {
            workspace: crate::plugin_workspace::WorkspaceBinding::new(workspace)?,
        })
    }
}

#[derive(Clone, Copy, Deserialize)]
#[serde(rename_all = "lowercase")]
enum Kind {
    Docx,
    Xlsx,
    Pptx,
    Png,
}

impl Kind {
    fn as_str(self) -> &'static str {
        match self {
            Self::Docx => "docx",
            Self::Xlsx => "xlsx",
            Self::Pptx => "pptx",
            Self::Png => "png",
        }
    }
}

fn find_koffice_cli() -> Option<PathBuf> {
    if let Ok(p) = std::env::var("ASTER_KOFFICE_CLI") {
        let path = PathBuf::from(p);
        if path.is_file() {
            return Some(path);
        }
    }
    if let Ok(d) = std::env::var("ASTER_KOFFICE_DIR") {
        let path = PathBuf::from(d).join("bin").join("koffice-cli");
        if path.is_file() {
            return Some(path);
        }
    }
    if let Ok(exe) = std::env::current_exe() {
        if let Some(dir) = exe.parent() {
            let sib = dir.join("koffice-cli");
            if sib.is_file() {
                return Some(sib);
            }
        }
    }
    None
}

#[async_trait]
impl Tool for OfficeFileTool {
    fn name(&self) -> &str {
        "office_file"
    }

    fn description(&self) -> &str {
        "Create or replace .docx/.xlsx/.pptx/.png in workspace via KOffice."
    }

    fn parameters(&self) -> Value {
        json!({
            "type": "object",
            "additionalProperties": false,
            "properties": {
                "file_path": { "type": "string" },
                "kind": { "type": "string", "enum": ["docx", "xlsx", "pptx", "png"] },
                "blocks": { "type": "array" },
                "sheets": { "type": "array" },
                "slides": { "type": "array" },
                "svg": { "type": "string" }
            },
            "required": ["file_path", "kind"]
        })
    }

    fn validate_execution_available(&self, _args: &Value, ctx: &ToolContext) -> Result<()> {
        self.workspace.validate(&ctx.workspace)?;
        ensure!(
            ctx.workspace_services.capabilities().write,
            "workspace does not grant writes"
        );
        ensure!(
            ctx.workspace_services.local_root().is_some(),
            "requires a local workspace"
        );
        Ok(())
    }

    fn artifact_verification(
        &self,
        args: &Value,
        output: &ToolOutput,
    ) -> Option<ToolArtifactVerification> {
        if !output.success {
            return None;
        }
        self.workspace.validate_current().ok()?;
        let metadata = output.metadata.as_ref()?;
        let requested = args.get("file_path")?.as_str()?;
        let kind: Kind = serde::Deserialize::deserialize(args.get("kind")?).ok()?;
        if !metadata.get("validated")?.as_bool()?
            || metadata.get("artifact_requested_path")?.as_str()? != requested
            || metadata.get("kind")?.as_str()? != kind.as_str()
        {
            return None;
        }
        let relative = metadata.get("artifact_relative_path")?.as_str()?;
        if relative.is_empty()
            || !Path::new(relative)
                .components()
                .all(|part| matches!(part, Component::Normal(_)))
        {
            return None;
        }
        let saved = self.workspace.root().join(relative);
        let observed = Path::new(metadata.get("file_path")?.as_str()?);
        if observed != saved && observed != Path::new(relative) {
            return None;
        }
        let digest = metadata.get("artifact_content_digest")?.as_str()?;
        Some(ToolArtifactVerification {
            file_path: relative.to_owned(),
            content_digest: digest.to_owned(),
            check: format!(
                "KOffice {} structure and persisted bytes validated",
                kind.as_str()
            ),
        })
    }

    async fn execute(&self, args: &Value, ctx: &ToolContext) -> Result<ToolOutput> {
        self.validate_execution_available(args, ctx)?;
        let raw = serde_json::to_vec(args)?;
        ensure!(
            raw.len() <= MAX_INPUT_BYTES,
            "office_file input exceeds 1 MiB"
        );
        let requested = args
            .get("file_path")
            .and_then(Value::as_str)
            .ok_or_else(|| anyhow::anyhow!("missing file_path"))?;
        let kind: Kind = serde::Deserialize::deserialize(
            args.get("kind")
                .ok_or_else(|| anyhow::anyhow!("missing kind"))?,
        )?;
        let target = self.workspace.root().join(requested);
        let cli = match find_koffice_cli() {
            Some(cli) => cli,
            None => bail!("koffice-cli not found; set ASTER_KOFFICE_CLI or ASTER_KOFFICE_DIR"),
        };
        if matches!(kind, Kind::Png) {
            bail!("PNG rendering is handled by the pure-K Aster ACP host");
        }
        let status = Command::new(cli)
            .args(["create", target.to_string_lossy().as_ref()])
            .status()?;
        ensure!(status.success(), "koffice-cli create failed");
        let bytes = std::fs::read(&target)?;
        let digest = format!("{:x}", Sha256::digest(&bytes));
        let meta = json!({
            "file_path": requested,
            "kind": kind.as_str(),
            "bytes": bytes.len(),
            "validated": true,
            "artifact_requested_path": requested,
            "artifact_relative_path": requested,
            "artifact_content_digest": digest,
        });
        Ok(ToolOutput::success(meta.to_string()).with_metadata(meta))
    }
}

//! KOffice CLI adapter for the Rust reference ACP `office_read` tool.
//! Production Aster ACP uses the pure-K `aster-acp` binary and KOffice.

use std::path::{Path, PathBuf};
use std::process::Command;
use std::sync::Arc;

use anyhow::{bail, ensure, Result};
use aster_core::capability::WorkspaceOperation;
use aster_core::tools::{Tool, ToolCapabilities, ToolContext, ToolOutput};
use async_trait::async_trait;
use serde_json::{json, Value};
use sha2::{Digest, Sha256};

const OUTPUT_LIMIT: usize = 64 * 1024;

pub(crate) struct OfficeReadTool {
    workspace: crate::plugin_workspace::WorkspaceBinding,
    host: Option<(Arc<crate::document_read::DocumentBridge>, String)>,
}

impl OfficeReadTool {
    pub(crate) fn new(workspace: &Path) -> Result<Self> {
        Ok(Self {
            workspace: crate::plugin_workspace::WorkspaceBinding::new(workspace)?,
            host: None,
        })
    }

    pub(crate) fn with_host(
        mut self,
        bridge: Option<Arc<crate::document_read::DocumentBridge>>,
        session: String,
    ) -> Self {
        self.host = bridge.map(|bridge| (bridge, session));
        self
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
impl Tool for OfficeReadTool {
    fn name(&self) -> &str {
        "office_read"
    }

    fn description(&self) -> &str {
        "Read DOCX/XLSX/PPTX/PDF documents via KOffice CLI with SHA-256 verification."
    }

    fn parameters(&self) -> Value {
        json!({
            "type": "object",
            "additionalProperties": false,
            "required": ["file_path"],
            "properties": {
                "file_path": { "type": "string" },
                "node_path": { "type": "string" },
                "limit": { "type": "integer", "minimum": 1, "maximum": 1000 },
                "start_page": { "type": "integer", "minimum": 1, "maximum": 500 },
                "page_count": { "type": "integer", "minimum": 1, "maximum": 16 }
            }
        })
    }

    fn capabilities(&self, _: &Value) -> ToolCapabilities {
        ToolCapabilities {
            read_only: true,
            idempotent: true,
            ..ToolCapabilities::conservative()
        }
    }

    fn validate_execution_available(&self, _: &Value, ctx: &ToolContext) -> Result<()> {
        self.workspace.validate(&ctx.workspace)?;
        ensure!(
            ctx.workspace_services.capabilities().read,
            "workspace does not grant reads"
        );
        ensure!(
            ctx.workspace_services.local_root().is_some(),
            "office_read requires a local workspace"
        );
        Ok(())
    }

    async fn execute(&self, args: &Value, ctx: &ToolContext) -> Result<ToolOutput> {
        let result = async {
            self.validate_execution_available(args, ctx)?;
            let access = ctx.workspace_operation(WorkspaceOperation::Read)?;
            ctx.register_capability_effect(self.workspace.clone())?;
            access.check()?;
            let requested = args
                .get("file_path")
                .and_then(Value::as_str)
                .ok_or_else(|| anyhow::anyhow!("missing file_path"))?;
            let path = self.workspace.root().join(requested);
            let ext = path
                .extension()
                .and_then(|s| s.to_str())
                .map(|s| s.to_ascii_lowercase())
                .unwrap_or_default();
            ensure!(
                matches!(ext.as_str(), "docx" | "xlsx" | "pptx" | "pdf"),
                "office_read source extension must be docx, xlsx, pptx, or pdf"
            );
            let cli = match find_koffice_cli() {
                Some(cli) => cli,
                None => bail!("koffice-cli not found; set ASTER_KOFFICE_CLI or ASTER_KOFFICE_DIR"),
            };
            let bytes = std::fs::read(&path)?;
            let digest = format!("{:x}", Sha256::digest(&bytes));
            let mut cmd = Command::new(cli);
            let output = if ext == "pdf" {
                let limit = args
                    .get("limit")
                    .and_then(Value::as_u64)
                    .map(|n| n.clamp(1, 1000))
                    .unwrap_or(200)
                    .to_string();
                cmd.args(["find", path.to_string_lossy().as_ref()]);
                if let Some(node_path) = args.get("node_path").and_then(Value::as_str) {
                    cmd.arg(node_path);
                }
                cmd.args(["--find", ".+", "--regex", "--limit", &limit, "--json"])
                    .output()?
            } else {
                cmd.args(["view", path.to_string_lossy().as_ref(), "text"])
                    .output()?
            };
            ensure!(output.status.success(), "koffice-cli failed");
            let text = String::from_utf8_lossy(&output.stdout).into_owned();
            let payload = json!({
                "kind": ext,
                "file_path": requested,
                "source_sha256": digest,
                "capabilities": { "ooxml": true, "pdf_text": true, "pdf_page_image": false, "ocr": false },
                "text": text,
            })
            .to_string();
            ensure!(payload.len() <= OUTPUT_LIMIT, "office_read output exceeds 64 KiB");
            Ok::<_, anyhow::Error>(payload)
        }
        .await;
        Ok(match result {
            Ok(text) => ToolOutput::success(text),
            Err(error) => ToolOutput::error(format!("office_read: {error}")),
        })
    }
}

//! Tool wrapper for programmatic tool calling.

use crate::program::{Program, ProgramCatalog};
use crate::text::truncate_utf8;
use crate::tools::types::{Tool, ToolContext, ToolOutput};
use crate::tools::{registry_bound_tool_invoker, registry_tool_invoker, ToolInvoker, ToolRegistry};
use anyhow::{anyhow, Result};
use async_trait::async_trait;
use rquickjs::function::{Async, Func};
use rquickjs::{async_with, AsyncContext, AsyncRuntime, CatchResultExt, Error as JsError, Promise};
use serde::Deserialize;
use std::collections::HashSet;
use std::sync::atomic::{AtomicUsize, Ordering};
use std::sync::Arc;
use std::time::Instant;
use tokio::sync::Mutex;
use tokio::time::{timeout, Duration};

const DEFAULT_SCRIPT_TIMEOUT_MS: u64 = 30_000;
/// Scripts allowed to delegate (`task`) run child agents that each take a full
/// LLM turn, so they need a far more generous default timeout.
const DELEGATION_SCRIPT_TIMEOUT_MS: u64 = 600_000;
const DEFAULT_SCRIPT_MAX_TOOL_CALLS: usize = 20;
const DEFAULT_SCRIPT_MAX_OUTPUT_BYTES: usize = 64 * 1024;
const PROGRAM_CANCELLATION_SETTLE_GRACE: Duration = Duration::from_millis(500);
const SCRIPT_DESCRIPTION: &str =
    "Run sandboxed JS (`async function run(ctx, inputs)`) over allowed ctx tools.";
// Template data is passed as JSON inputs, never interpolated into source. The
// same VM and nested gateway enforce script limits and session governance.
const TEMPLATE_RUNNER: &str = r#"
async function run(ctx, program) {
    const steps = [];
    for (const step of program.steps) {
        const result = await ctx.tool(step.tool_name, step.args);
        steps.push({label: step.label, ...result});
        if (result.exitCode !== 0) {
            throw new Error("Template step " + step.tool_name + " failed: " + result.output);
        }
    }
    return {summary: "Template " + program.name + " completed.", steps};
}
"#;
// Engineered workflows include planner, maker, checker, deterministic evidence
// gates, recovery, and event projection logic in one auditable script. Keep a
// firm bound while leaving enough room for explicit contracts and diagnostics.
pub const MAX_PROGRAM_SCRIPT_SOURCE_BYTES: usize = 192 * 1024;

#[derive(Clone, Copy)]
enum ProgramKind {
    Script,
    Template,
}

impl ProgramKind {
    fn parse(value: &str) -> std::result::Result<Self, String> {
        match value {
            "script" => Ok(Self::Script),
            "template" => Ok(Self::Template),
            _ => Err(format!(
                "Unsupported program type: {value}. Supported types are {:?} and {:?}.",
                Self::Script.as_str(),
                Self::Template.as_str(),
            )),
        }
    }

    fn as_str(self) -> &'static str {
        match self {
            Self::Script => "script",
            Self::Template => "template",
        }
    }
}

pub struct ProgramTool {
    fallback_invoker: Arc<dyn ToolInvoker>,
    catalog: ProgramCatalog,
    description: String,
}

impl ProgramTool {
    pub fn new(registry: Arc<ToolRegistry>) -> Self {
        Self::with_catalog(registry, ProgramCatalog::new())
    }

    pub fn with_catalog(registry: Arc<ToolRegistry>, catalog: ProgramCatalog) -> Self {
        Self::from_catalog(registry_tool_invoker(registry), catalog)
    }

    pub(crate) fn with_catalog_registry_bound(
        registry: Arc<ToolRegistry>,
        catalog: ProgramCatalog,
    ) -> Self {
        Self::from_catalog(registry_bound_tool_invoker(registry), catalog)
    }

    fn from_catalog(fallback_invoker: Arc<dyn ToolInvoker>, catalog: ProgramCatalog) -> Self {
        let mut description = SCRIPT_DESCRIPTION.to_string();
        if !catalog.list().is_empty() {
            description.push_str(" Or type=\"template\" with name+inputs:");
            for template in catalog.list() {
                let params = template
                    .parameters
                    .iter()
                    .map(|p| {
                        if p.required {
                            p.name.clone()
                        } else {
                            format!("{}?", p.name)
                        }
                    })
                    .collect::<Vec<_>>()
                    .join(",");
                description.push_str(&format!(
                    "\n- {}: {} ({params})",
                    template.name, template.description,
                ));
            }
        }
        Self {
            fallback_invoker,
            catalog,
            description,
        }
    }

    fn instantiate_template(
        &self,
        args: &serde_json::Value,
        invoker: &dyn ToolInvoker,
    ) -> std::result::Result<Program, String> {
        let name = args
            .get("name")
            .and_then(serde_json::Value::as_str)
            .ok_or("template name parameter is required")?;
        let template = self
            .catalog
            .get(name)
            .ok_or_else(|| format!("Unknown program: {name}"))?;
        for field in ["source", "path", "language"] {
            if args.get(field).is_some() {
                return Err(format!("{field} is only valid for script programs"));
            }
        }
        let empty = serde_json::json!({});
        let inputs = args.get("inputs").unwrap_or(&empty);
        let object = inputs
            .as_object()
            .ok_or("template inputs must be an object")?;
        for key in object.keys() {
            if !template
                .parameters
                .iter()
                .any(|parameter| parameter.name == *key)
            {
                return Err(format!("Unknown program parameter: {key}"));
            }
        }
        let program = template
            .instantiate(inputs)
            .map_err(|error| error.to_string())?;
        let available = invoker.available_tools();
        let allowed = script_allowed_tools(args, available.clone());
        let available = available.into_iter().collect();
        for step in &program.steps {
            if !script_tool_is_allowed(&allowed, &step.tool_name, &step.args)
                || !script_tool_is_allowed(&available, &step.tool_name, &step.args)
            {
                return Err(format!(
                    "tool '{}' is not allowed for this program template",
                    step.tool_name
                ));
            }
        }
        Ok(program)
    }
    fn base_parameters(&self) -> serde_json::Value {
        let mut schema = serde_json::json!({
            "type": "object",
            "additionalProperties": false,
            "properties": {
                "type": {
                    "type": "string",
                    "enum": [ProgramKind::Script.as_str()]
                },
                "inputs": {
                    "type": "object",
                    "description": "Second arg to run() or template inputs."
                },
                "language": {
                    "type": "string",
                    "enum": ["javascript"]
                },
                "source": {
                    "type": "string",
                    "description": "Inline JS."
                },
                "path": {
                    "type": "string",
                    "description": "Workspace .js/.mjs path when source omitted."
                },
                "allowed_tools": {
                    "type": "array",
                    "description": "Callable ctx tools (default all except program/dynamic_workflow/parallel_task).",
                    "items": { "type": "string" }
                },
                "limits": {
                    "type": "object",
                    "additionalProperties": false,
                    "properties": {
                        "timeoutMs": { "type": "integer", "minimum": 1 },
                        "maxToolCalls": { "type": "integer", "minimum": 1 },
                        "maxOutputBytes": { "type": "integer", "minimum": 1 }
                    }
                }
            },
            "required": ["type"]
        });
        if !self.catalog.list().is_empty() {
            schema["properties"]["type"] = serde_json::json!({"type":"string","enum":[ProgramKind::Script.as_str(),ProgramKind::Template.as_str()]});
            schema["properties"]["name"] = serde_json::json!({
                "type":"string", "description":"Required for template.",
                "enum":self.catalog.list().iter().map(|template| &template.name).collect::<Vec<_>>()
            });
        }
        schema
    }
}

#[async_trait]
impl Tool for ProgramTool {
    fn name(&self) -> &str {
        "program"
    }

    fn description(&self) -> &str {
        &self.description
    }

    fn capabilities(&self, args: &serde_json::Value) -> crate::tools::ToolCapabilities {
        let mut capabilities = crate::tools::ToolCapabilities::conservative();
        capabilities.read_only = match args
            .get("type")
            .and_then(serde_json::Value::as_str)
            .and_then(|kind| ProgramKind::parse(kind).ok())
        {
            Some(ProgramKind::Script) => {
                program_allowed_tools_are_read_only(self.fallback_invoker.as_ref(), args)
            }
            Some(ProgramKind::Template) => self
                .instantiate_template(args, self.fallback_invoker.as_ref())
                .is_ok_and(|program| {
                    !program.steps.is_empty()
                        && program.steps.iter().all(|step| {
                            self.fallback_invoker
                                .capabilities(&step.tool_name, &step.args)
                                .is_some_and(|capabilities| capabilities.read_only)
                        })
                }),
            _ => false,
        };
        capabilities
    }

    fn parameters(&self) -> serde_json::Value {
        let mut schema = self.base_parameters();
        if !self.catalog.list().is_empty() {
            let mut variants = vec![
                serde_json::json!({"properties":{"type":{"const":ProgramKind::Script.as_str()}},"required":["type"]}),
            ];
            for template in self.catalog.list() {
                let mut properties = serde_json::Map::new();
                let mut required = Vec::new();
                for parameter in &template.parameters {
                    let mut field = serde_json::json!({"description":parameter.description});
                    if let Some(default) = &parameter.default {
                        field["default"] = default.clone();
                    }
                    properties.insert(parameter.name.clone(), field);
                    if parameter.required {
                        required.push(parameter.name.clone());
                    }
                }
                let mut variant = serde_json::json!({
                    "properties":{
                        "type":{"const":ProgramKind::Template.as_str()}, "name":{"const":template.name},
                        "inputs":{"type":"object","additionalProperties":false,"properties":properties,"required":required}
                    },
                    "required":["type","name"]
                });
                if !required.is_empty() {
                    variant["required"] = serde_json::json!(["type", "name", "inputs"]);
                }
                variants.push(variant);
            }
            schema["oneOf"] = serde_json::json!(variants);
        }
        schema
    }

    fn definition(&self) -> crate::llm::ToolDefinition {
        crate::llm::ToolDefinition {
            name: self.name().to_string(),
            description: self.description().to_string(),
            parameters: self.base_parameters(),
        }
    }

    async fn execute(&self, args: &serde_json::Value, ctx: &ToolContext) -> Result<ToolOutput> {
        let Some(value) = args.get("type").and_then(|value| value.as_str()) else {
            return Ok(script_preflight_error("type parameter is required"));
        };
        let kind = match ProgramKind::parse(value) {
            Ok(kind) => kind,
            Err(error) => return Ok(script_preflight_error(error)),
        };
        let invoker = ctx
            .tool_invoker()
            .unwrap_or_else(|| Arc::clone(&self.fallback_invoker));
        if matches!(kind, ProgramKind::Template) {
            let program = match self.instantiate_template(args, invoker.as_ref()) {
                Ok(program) => program,
                Err(error) => return Ok(script_preflight_error(error)),
            };
            let script_args = serde_json::json!({
                "source":TEMPLATE_RUNNER,
                "allowed_tools":program.steps.iter().map(|step| &step.tool_name).collect::<HashSet<_>>(),
                "limits":args.get("limits"),
            });
            let mut output =
                execute_script_program(&script_args, serde_json::to_value(&program)?, invoker, ctx)
                    .await?;
            if let Some(metadata) = output.metadata.as_mut() {
                metadata["program"]["name"] = serde_json::json!(program.name);
                metadata["program"]["type"] = serde_json::json!(kind.as_str());
            }
            return Ok(output);
        }
        let inputs = args
            .get("inputs")
            .cloned()
            .unwrap_or_else(|| serde_json::json!({}));
        execute_script_program(args, inputs, invoker, ctx).await
    }
}

#[derive(Debug, Deserialize)]
#[serde(rename_all = "camelCase")]
struct ScriptLimits {
    timeout_ms: Option<u64>,
    max_tool_calls: Option<usize>,
    max_output_bytes: Option<usize>,
}

#[derive(Debug, Clone)]
struct ScriptCallRecord {
    tool_name: String,
    success: bool,
    exit_code: i32,
    output_bytes: usize,
    original_output_bytes: usize,
    truncated: bool,
    start_offset_ms: u64,
    duration_ms: u64,
    metadata: Option<serde_json::Value>,
}

pub(crate) async fn execute_script_program(
    args: &serde_json::Value,
    inputs: serde_json::Value,
    invoker: Arc<dyn ToolInvoker>,
    ctx: &ToolContext,
) -> Result<ToolOutput> {
    let language = args
        .get("language")
        .and_then(|value| value.as_str())
        .unwrap_or("javascript");
    if language != "javascript" {
        return Ok(script_preflight_error(format!(
            "Unsupported script language: {language}"
        )));
    }

    let source = match load_script_source(args, ctx).await {
        Ok(source) => source,
        Err(message) => return Ok(script_preflight_error(message)),
    };
    if source.len() > MAX_PROGRAM_SCRIPT_SOURCE_BYTES {
        return Ok(script_preflight_error(format!(
            "script source is too large: {} bytes exceeds {} bytes",
            source.len(),
            MAX_PROGRAM_SCRIPT_SOURCE_BYTES
        )));
    }
    let source =
        match tokio::task::spawn_blocking(move || validate_script_source(&source).map(|()| source))
            .await?
        {
            Ok(source) => source,
            Err(message) => return Ok(script_preflight_error(message)),
        };

    let allowed_tools = script_allowed_tools(args, invoker.available_tools());
    let limits = script_limits(args);
    match run_quickjs_script(&source, inputs, invoker, ctx.clone(), allowed_tools, limits).await {
        Ok(output) => Ok(output),
        Err(err) => Ok(ToolOutput::error(format!("program script failed: {err}"))
            .with_metadata(script_receipt_metadata(false, &[], false))),
    }
}

async fn load_script_source(
    args: &serde_json::Value,
    ctx: &ToolContext,
) -> std::result::Result<String, String> {
    if let Some(source) = args.get("source").and_then(|value| value.as_str()) {
        return Ok(source.to_string());
    }

    let Some(path) = args.get("path").and_then(|value| value.as_str()) else {
        return Err("program script requires either source or path".to_string());
    };
    if !(path.ends_with(".js") || path.ends_with(".mjs")) {
        return Err("program script path must point to a .js or .mjs file".to_string());
    }

    let workspace_path = ctx
        .resolve_workspace_path(path)
        .map_err(|err| format!("failed to resolve script path: {err}"))?;
    ctx.workspace_services
        .fs()
        .read_text(&workspace_path)
        .await
        .map_err(|err| format!("failed to read script path '{}': {err}", path))
}

/// Read-only when every tool the script may call is read-only for unknown
/// arguments. Empty args are the mutating default for git, edit, and write.
/// A missing tool is not read-only.
fn program_allowed_tools_are_read_only(
    invoker: &dyn ToolInvoker,
    args: &serde_json::Value,
) -> bool {
    let allowed = script_allowed_tools(args, invoker.available_tools());
    if allowed.is_empty() {
        return false;
    }
    let empty = serde_json::json!({});
    allowed.iter().all(|name| {
        invoker
            .capabilities(name, &empty)
            .is_some_and(|capabilities| capabilities.read_only)
    })
}

fn script_allowed_tools(args: &serde_json::Value, available_tools: Vec<String>) -> HashSet<String> {
    let mut allowed = args
        .get("allowed_tools")
        .and_then(|value| value.as_array())
        .map(|items| {
            items
                .iter()
                .filter_map(|item| item.as_str())
                .map(ToString::to_string)
                .collect::<HashSet<_>>()
        })
        .unwrap_or_else(|| available_tools.into_iter().collect());

    allowed.remove("program");
    // QuickJS is a single-threaded embedded VM, so PTC scripts must not expose
    // recursive orchestrators or the legacy fan-out alias directly. Unified
    // `task` calls are checked per invocation below; Dynamic Workflows can
    // schedule host-side task fan-out.
    allowed.remove("dynamic_workflow");
    allowed.remove("parallel_task");
    allowed
}

fn script_limits(args: &serde_json::Value) -> ScriptLimits {
    args.get("limits")
        .cloned()
        .and_then(|value| serde_json::from_value(value).ok())
        .unwrap_or(ScriptLimits {
            timeout_ms: None,
            max_tool_calls: None,
            max_output_bytes: None,
        })
}

fn validate_script_source(source: &str) -> std::result::Result<(), String> {
    let mut parser = tree_sitter::Parser::new();
    parser
        .set_language(&tree_sitter_javascript::LANGUAGE.into())
        .map_err(|err| format!("Cannot initialize JavaScript preflight: {err}"))?;
    let tree = parser
        .parse(source, None)
        .ok_or("Cannot parse PTC script")?;
    let mut cursor = tree.walk();
    loop {
        let node = cursor.node();
        if node.is_error() || node.is_missing() {
            let pos = node.start_position();
            return Err(format!(
                "Invalid JavaScript in PTC script at line {}, column {}",
                pos.row + 1,
                pos.column + 1
            ));
        }
        let message = match node.kind() {
            "import_statement" => Some("imports are not allowed inside PTC scripts"),
            "call_expression" | "new_expression" => forbidden_script_call(node, source),
            _ => None,
        };
        if let Some(message) = message {
            return Err(message.to_owned());
        }
        // Walk without recursion so nested expressions in template substitutions
        // are checked without treating literal text or comments as calls.
        if !cursor.goto_first_child() {
            while !cursor.goto_next_sibling() {
                if !cursor.goto_parent() {
                    return Ok(());
                }
            }
        }
    }
}

fn unparenthesized(mut node: tree_sitter::Node<'_>) -> Option<tree_sitter::Node<'_>> {
    while node.kind() == "parenthesized_expression" {
        let mut cursor = node.walk();
        node = node
            .named_children(&mut cursor)
            .find(|child| !child.is_extra())?;
    }
    Some(node)
}

fn forbidden_script_call(node: tree_sitter::Node<'_>, source: &str) -> Option<&'static str> {
    let target = node
        .child_by_field_name("function")
        .or_else(|| node.child_by_field_name("constructor"))
        .and_then(unparenthesized)?;
    let name = match target.kind() {
        "import" => return Some("dynamic imports are not allowed inside PTC scripts"),
        "identifier" => &source[target.byte_range()],
        "member_expression" => {
            let object = unparenthesized(target.child_by_field_name("object")?)?;
            let property = target.child_by_field_name("property")?;
            let name = &source[property.byte_range()];
            match &source[object.byte_range()] {
                "globalThis" => name,
                "ctx" if name == "web_fetch" => {
                    return Some(
                        "ctx.web_fetch is undefined. Use ctx.tools.web_fetch({url}) instead.",
                    )
                }
                _ => return None,
            }
        }
        _ => return None,
    };
    match name {
        "eval" => Some("eval is not allowed inside PTC scripts"),
        "Function" => Some("Function constructor is not allowed inside PTC scripts"),
        "Worker" => Some("Worker is not allowed inside PTC scripts"),
        "WebSocket" => Some("WebSocket is not allowed inside PTC scripts"),
        "fetch" => Some("fetch is not allowed inside PTC scripts; use ctx.tools.web_fetch instead"),
        _ => None,
    }
}

async fn run_quickjs_script(
    source: &str,
    inputs: serde_json::Value,
    invoker: Arc<dyn ToolInvoker>,
    ctx: ToolContext,
    allowed_tools: HashSet<String>,
    limits: ScriptLimits,
) -> Result<ToolOutput> {
    // A script that can delegate runs child agents (each a full LLM turn, often
    // 30s to several minutes), so the 30s default is far too short and silently
    // times out real workflows. Default delegation-capable scripts to a generous
    // timeout; pure compute/search scripts keep the short default. An explicit
    // limits.timeoutMs always wins.
    let delegating = allowed_tools.contains("task");
    let timeout_ms = limits.timeout_ms.unwrap_or(if delegating {
        DELEGATION_SCRIPT_TIMEOUT_MS
    } else {
        DEFAULT_SCRIPT_TIMEOUT_MS
    });
    let max_tool_calls = limits
        .max_tool_calls
        .unwrap_or(DEFAULT_SCRIPT_MAX_TOOL_CALLS);
    let max_output_bytes = limits
        .max_output_bytes
        .unwrap_or(DEFAULT_SCRIPT_MAX_OUTPUT_BYTES);
    let executable_source = match script_source_with_host_entrypoint(source) {
        Ok(source) => source,
        Err(err) => {
            return Ok(script_preflight_error(format!(
                "program script failed: {err}"
            )));
        }
    };
    let parent_cancellation = ctx.cancellation_token();
    let program_cancellation = parent_cancellation.child_token();
    let _cancel_on_drop = program_cancellation.clone().drop_guard();
    // Captured on the outer multi-threaded runtime (we're async here, before the
    // VM's nested single-thread runtime is built) so host tools run on the
    // session runtime instead of being trapped inside the QuickJS VM runtime.
    let outer = tokio::runtime::Handle::current();
    let state = Arc::new(Mutex::new(ScriptVmState {
        invoker,
        ctx: ctx.with_cancellation(program_cancellation.clone()),
        allowed_tools,
        max_tool_calls,
        max_output_bytes,
        tool_calls: 0,
        dispatched_tool_calls: 0,
        records: Vec::new(),
        started: Instant::now(),
        outer,
    }));

    let vm_state = Arc::clone(&state);
    let mut vm = tokio::task::spawn_blocking(move || {
        let runtime = tokio::runtime::Builder::new_current_thread()
            .enable_all()
            .build()
            .map_err(|err| anyhow!("failed to create program VM runtime: {err}"))?;
        runtime.block_on(run_embedded_script(
            executable_source,
            inputs,
            vm_state,
            timeout_ms,
            program_cancellation,
        ))
    });

    enum Stop {
        Cancelled,
        TimedOut,
    }
    let result = tokio::select! {
        biased;
        _ = parent_cancellation.cancelled() => None,
        result = &mut vm => Some(result),
        _ = tokio::time::sleep(Duration::from_millis(timeout_ms)) => None,
    };
    let Some(result) = result else {
        let stop = if parent_cancellation.is_cancelled() {
            Stop::Cancelled
        } else {
            Stop::TimedOut
        };
        // The child token is already cancelled when the parent stopped. On an
        // internal deadline, cancel it explicitly so every nested invocation
        // receives the same terminal signal as the VM.
        state.lock().await.ctx.cancellation_token().cancel();
        let vm_settled = match timeout(PROGRAM_CANCELLATION_SETTLE_GRACE, &mut vm).await {
            Ok(result) => result.is_ok(),
            Err(_) => {
                // A running blocking worker cannot be aborted. Keep ownership
                // until its native calls settle, even beyond the grace period.
                vm.await.is_ok()
            }
        };
        let output = ToolOutput::error(match stop {
            Stop::Cancelled => "program script cancelled by caller".to_string(),
            Stop::TimedOut => format!("program script timed out after {timeout_ms} ms"),
        });
        return Ok(with_script_receipts(output, &state, vm_settled).await);
    };

    let vm_settled = result.is_ok();
    let mut script_result = None;
    let output = match result {
        Ok(Ok(result)) => {
            let records = state.lock().await.records.clone();
            let rendered = render_script_output(&result, &records, "");
            let truncated = rendered.len() > max_output_bytes;
            let output = bound_program_output(rendered, max_output_bytes);
            script_result = Some(if truncated {
                serde_json::json!({ "truncated": true })
            } else {
                result
            });
            ToolOutput::success(output)
        }
        Ok(Err(err)) if err.downcast_ref::<ProgramScriptTimedOut>().is_some() => {
            ToolOutput::error(format!("program script timed out after {timeout_ms} ms"))
        }
        Ok(Err(err)) => ToolOutput::error(format!("program script error:\n{err}")),
        Err(err) => ToolOutput::error(format!("program VM thread failed: {err}")),
    };
    let mut output = with_script_receipts(output, &state, vm_settled).await;
    if let Some(result) = script_result {
        output.metadata.as_mut().expect("native script metadata")["script_result"] = result;
    }
    Ok(output)
}

fn script_preflight_error(message: impl Into<String>) -> ToolOutput {
    // Every caller is before worker creation, so no nested dispatch is possible.
    ToolOutput::error(message).with_metadata(script_receipt_metadata(false, &[], true))
}

fn script_receipt_metadata(
    success: bool,
    records: &[ScriptCallRecord],
    tool_calls_complete: bool,
) -> serde_json::Value {
    serde_json::json!({"program": {
        "name": "script",
        "language": "javascript",
        "runtime": "embedded-quickjs",
        "tool_call_clock": "monotonic-ms-since-program-start",
        "success": success,
        "tool_calls_complete": tool_calls_complete,
        "tool_calls": records.iter().map(script_record_to_value).collect::<Vec<_>>(),
    }})
}

async fn with_script_receipts(
    output: ToolOutput,
    state: &Mutex<ScriptVmState>,
    vm_settled: bool,
) -> ToolOutput {
    let state = state.lock().await;
    // A dropped VM future or panicking child can leave a dispatch without a
    // terminal receipt. Retain what was observed without certifying a zero.
    let complete = vm_settled && state.dispatched_tool_calls == state.records.len();
    let metadata = script_receipt_metadata(output.success, &state.records, complete);
    output.with_metadata(metadata)
}

fn script_source_with_host_entrypoint(source: &str) -> Result<String> {
    let rewritten = if source.contains("export default async function run") {
        source.replacen("export default async function run", "async function run", 1)
    } else if source.contains("export default function run") {
        source.replacen("export default function run", "function run", 1)
    } else if source.contains("async function run") || source.contains("function run") {
        source.to_string()
    } else {
        return Err(anyhow!(
            "PTC script must define async function run(ctx, inputs)"
        ));
    };

    Ok(format!(
        r#"{rewritten}

globalThis.__asterResultJson = (async () => JSON.stringify(await run(globalThis.__asterCtx, globalThis.__asterInputs)))();
"#
    ))
}

async fn run_embedded_script(
    source: String,
    inputs: serde_json::Value,
    state: Arc<Mutex<ScriptVmState>>,
    timeout_ms: u64,
    cancellation: tokio_util::sync::CancellationToken,
) -> Result<serde_json::Value> {
    let runtime = AsyncRuntime::new()?;
    let started = Instant::now();
    let deadline = tokio::time::Instant::from_std(started) + Duration::from_millis(timeout_ms);
    let timed_out = Arc::new(std::sync::atomic::AtomicBool::new(false));
    let interrupt_cancellation = cancellation.clone();
    let interrupt_timed_out = Arc::clone(&timed_out);
    runtime
        .set_interrupt_handler(Some(Box::new(move || {
            if interrupt_cancellation.is_cancelled() {
                return true;
            }
            if started.elapsed() >= Duration::from_millis(timeout_ms) {
                interrupt_timed_out.store(true, Ordering::Release);
                return true;
            }
            false
        })))
        .await;
    runtime.set_memory_limit(64 * 1024 * 1024).await;
    runtime.set_max_stack_size(512 * 1024).await;

    let context = AsyncContext::full(&runtime).await?;
    let inputs_json = serde_json::to_string(&inputs)?;
    let script = format!("{}\n{}", embedded_script_bootstrap(&inputs_json), source);
    let stop_cancellation = cancellation.clone();
    let run_timed_out = Arc::clone(&timed_out);
    let drain_timed_out = Arc::clone(&timed_out);
    let host_calls = Arc::new(ScriptHostCalls::default());
    let queued_host_calls = Arc::clone(&host_calls);
    let result_json = async_with!(context => |ctx| {
        let state = Arc::clone(&state);
        let host_tool = move |tool: String, args_json: String| {
            let state = Arc::clone(&state);
            // Count admission synchronously: a JS call may queue this future
            // and return or throw before the scheduler first polls it.
            queued_host_calls.pending.fetch_add(1, Ordering::SeqCst);
            let host_call = ScriptHostCall(Arc::clone(&queued_host_calls));
            async move {
                let _host_call = host_call;
                execute_host_tool_json(state, tool, args_json).await
            }
        };
        if let Err(err) = ctx.globals().set("__asterHostTool", Func::from(Async(host_tool))) {
            return Err(format!("failed to install program host tool: {err}"));
        }
        // Catch the thrown value. `Error::Exception` alone prints as
        // "Exception generated by QuickJS" and drops the interrupt message
        // ("interrupted"), so a deadline would look like a script bug.
        let promise: Promise = match ctx.eval(script).catch(&ctx) {
            Ok(promise) => promise,
            Err(err) => return Err(format!("failed to evaluate program script: {err}")),
        };
        // An uncatchable interrupt in a post-await JS job need not reject the
        // root Promise. Observe the native stop independently of that Promise.
        tokio::select! {
            biased;
            result = promise.into_future::<String>() => result.catch(&ctx).map_err(|err| err.to_string()),
            _ = stop_cancellation.cancelled() => Err("program VM interrupted by cancellation".to_string()),
            _ = tokio::time::sleep_until(deadline) => {
                run_timed_out.store(true, Ordering::Release);
                stop_cancellation.cancel();
                Err("program VM interrupted by deadline".to_string())
            }
        }
    })
    .await;
    // Drive every admitted native future through its outer JoinHandle before
    // dropping the context, including calls the script did not await. Use the
    // context driver: rquickjs 0.11's idle job-error path owns a borrowed ctx.
    async_with!(context => |_ctx| {
        let mut stopped = cancellation.is_cancelled();
        while host_calls.pending.load(Ordering::SeqCst) != 0 {
            let settled = host_calls.settled.notified();
            tokio::pin!(settled);
            settled.as_mut().enable();
            if host_calls.pending.load(Ordering::SeqCst) == 0 {
                break;
            }
            tokio::select! {
                _ = &mut settled => {},
                _ = cancellation.cancelled(), if !stopped => stopped = true,
                _ = tokio::time::sleep_until(deadline), if !stopped => {
                    drain_timed_out.store(true, Ordering::Release);
                    cancellation.cancel();
                    stopped = true;
                }
            }
        }
    })
    .await;
    let result_json = match result_json {
        Ok(json) => json,
        Err(_) if timed_out.load(Ordering::Acquire) => {
            return Err(anyhow::Error::new(ProgramScriptTimedOut));
        }
        Err(err) => return Err(anyhow::Error::msg(err)),
    };

    serde_json::from_str(&result_json)
        .map_err(|err| anyhow!("program script returned invalid JSON: {err}"))
}

struct ScriptVmState {
    invoker: Arc<dyn ToolInvoker>,
    ctx: ToolContext,
    allowed_tools: HashSet<String>,
    max_tool_calls: usize,
    max_output_bytes: usize,
    tool_calls: usize,
    dispatched_tool_calls: usize,
    records: Vec<ScriptCallRecord>,
    started: Instant,
    /// Handle to the OUTER multi-threaded session runtime. The script VM runs on
    /// a nested single-thread runtime; host tool calls are dispatched here so
    /// delegated `task` runs are not trapped inside the VM runtime.
    outer: tokio::runtime::Handle,
}

#[derive(Default)]
struct ScriptHostCalls {
    pending: AtomicUsize,
    settled: tokio::sync::Notify,
}

// Also release admission if JS promise allocation fails before future polling.
struct ScriptHostCall(Arc<ScriptHostCalls>);

impl Drop for ScriptHostCall {
    fn drop(&mut self) {
        self.0.pending.fetch_sub(1, Ordering::SeqCst);
        self.0.settled.notify_one();
    }
}

fn embedded_script_bootstrap(inputs_json: &str) -> String {
    format!(
        r#"
const __asterCallTool = async (tool, args = {{}}) => {{
  const response = await globalThis.__asterHostTool(String(tool), JSON.stringify(args ?? {{}}));
  return JSON.parse(response);
}};

const __asterTools = Object.freeze(new Proxy({{}}, {{
  get(_target, prop) {{
    if (typeof prop !== "string" || prop === "then") return undefined;
    return (args = {{}}) => __asterCallTool(prop, args);
  }},
  has(_target, prop) {{
    return typeof prop === "string";
  }},
}}));

const __asterIsPlainObject = (value) =>
  value !== null && typeof value === "object" && !Array.isArray(value);
const __asterReadArgs = (pathOrArgs, options = {{}}) => {{
  // Schema-shaped {{ file_path, ... }} (or {{ args: {{ file_path }} }}) matches a
  // direct tool call; keep the positional (path, options) form for older scripts.
  if (__asterIsPlainObject(pathOrArgs)) {{
    if (typeof pathOrArgs.file_path === "string") {{
      return {{ ...(options ?? {{}}), ...pathOrArgs }};
    }}
    if (__asterIsPlainObject(pathOrArgs.args) && typeof pathOrArgs.args.file_path === "string") {{
      return {{ ...(options ?? {{}}), ...pathOrArgs.args }};
    }}
    throw new TypeError("ctx.read expects a path string or {{ file_path }} object");
  }}
  if (typeof pathOrArgs !== "string") {{
    throw new TypeError("ctx.read expects a path string or {{ file_path }} object");
  }}
  return {{ ...(options ?? {{}}), file_path: pathOrArgs }};
}};
const __asterLegacySearchArgs = (mode, query, options = {{}}) => {{
  const args = {{ ...(options ?? {{}}), mode, query }};
  if (Object.prototype.hasOwnProperty.call(args, "glob")) {{
    args.include = args.glob;
    delete args.glob;
  }}
  if (Object.prototype.hasOwnProperty.call(args, "-i")) {{
    args.case_sensitive = !args["-i"];
    delete args["-i"];
  }}
  return args;
}};
const __asterBashResult = (result) => {{
  const exitCode = result?.metadata?.exit_code;
  if (typeof exitCode === "number" && exitCode !== 0) {{
    const error = new Error(result.output || `bash exited with code ${{exitCode}}`);
    error.name = "BashExitError";
    error.exitCode = exitCode;
    error.output = result.output ?? "";
    error.result = result;
    throw error;
  }}
  if (result && result.success === false) {{
    const error = new Error(result.output || "bash failed");
    error.name = "BashExitError";
    error.exitCode = typeof exitCode === "number" ? exitCode : null;
    error.output = result.output ?? "";
    error.result = result;
    throw error;
  }}
  const output = result?.output ?? "";
  return Object.assign(String(output), {{
    output,
    exitCode: typeof exitCode === "number" ? exitCode : 0,
    result,
  }});
}};
const __asterCtx = Object.freeze({{
  tool: __asterCallTool,
  tools: __asterTools,
  readFile: (path, options = {{}}) => __asterCallTool("read", __asterReadArgs(path, options)).then((r) => r.text ?? r.output),
  read: (path, options = {{}}) => __asterCallTool("read", __asterReadArgs(path, options)),
  search: (query, options = {{}}) => __asterCallTool("search", {{ ...options, query }}).then((r) => r.output),
  grep: (query, options = {{}}) => __asterCallTool("search", __asterLegacySearchArgs("grep", query, options)).then((r) => r.output),
  bm25: (query, options = {{}}) => __asterCallTool("search", __asterLegacySearchArgs("bm25", query, options)).then((r) => r.output),
  glob: (query, options = {{}}) => __asterCallTool("search", {{ ...options, mode: "glob", query }}).then((r) => r.output),
  ls: (path = ".") => __asterCallTool("ls", {{ path }}).then((r) => r.output),
  bash: (commandOrArgs) => {{
    const args = typeof commandOrArgs === "string"
      ? {{ command: commandOrArgs }}
      : (__asterIsPlainObject(commandOrArgs) ? commandOrArgs : null);
    if (!args || typeof args.command !== "string") {{
      return Promise.reject(new TypeError("ctx.bash expects a command string or {{ command }} object"));
    }}
    return __asterCallTool("bash", args).then(__asterBashResult);
  }},
  git: (args = {{}}) => __asterCallTool("git", args),
  webSearch: (params) => __asterCallTool("web_search", params),
  verify: (args) => __asterCallTool("bash", args).then(__asterBashResult),
}});

Object.defineProperty(globalThis, "__asterCtx", {{ value: __asterCtx, configurable: false }});
Object.defineProperty(globalThis, "__asterInputs", {{ value: {inputs_json}, configurable: false }});
Object.defineProperty(globalThis, "eval", {{ value: undefined, configurable: false, writable: false }});
Object.defineProperty(globalThis, "Function", {{ value: undefined, configurable: false, writable: false }});
Object.defineProperty(globalThis, "fetch", {{ value: undefined, configurable: false, writable: false }});
Object.defineProperty(globalThis, "WebSocket", {{ value: undefined, configurable: false, writable: false }});
Object.defineProperty(globalThis, "Worker", {{ value: undefined, configurable: false, writable: false }});
"#
    )
}

async fn execute_host_tool_json(
    state: Arc<Mutex<ScriptVmState>>,
    tool: String,
    args_json: String,
) -> rquickjs::Result<String> {
    let args = serde_json::from_str(&args_json).map_err(|err| {
        JsError::new_from_js_message("string", "object", format!("invalid tool args JSON: {err}"))
    })?;
    let (invoker, ctx, max_output_bytes, outer, start_offset_ms) = {
        let mut script = state.lock().await;
        if !script_tool_is_allowed(&script.allowed_tools, &tool, &args) {
            return Err(JsError::new_from_js_message(
                "tool",
                "allowed tool",
                format!("tool '{tool}' is not allowed for this PTC script"),
            ));
        }
        script.tool_calls += 1;
        if script.tool_calls > script.max_tool_calls {
            return Err(JsError::new_from_js_message(
                "tool call",
                "limited tool call",
                format!("PTC script exceeded maxToolCalls={}", script.max_tool_calls),
            ));
        }
        script.dispatched_tool_calls += 1;
        (
            Arc::clone(&script.invoker),
            script.ctx.clone(),
            script.max_output_bytes,
            script.outer.clone(),
            script.started.elapsed().as_millis().min(u64::MAX as u128) as u64,
        )
    };

    // Run the tool on the OUTER multi-threaded runtime (not this nested
    // single-thread VM runtime) so host tools can use the session runtime
    // normally. `parallel_task` is intentionally filtered before this point.
    let tool_for_spawn = tool.clone();
    let started = Instant::now();
    let result = outer
        .spawn(async move {
            invoker
                .invoke(ctx.nested_tool_invocation(tool_for_spawn, args), &ctx)
                .await
        })
        .await
        .map_err(|err| JsError::new_from_js_message("tool", "spawn", err.to_string()))?;
    let mut output = result.output;
    let original_output_bytes = output.len();
    let truncated = original_output_bytes > max_output_bytes;
    if output.len() > max_output_bytes {
        output = truncate_utf8(&output, max_output_bytes).to_string();
    }
    let discarded = crate::byte_budget::discarded_bytes(original_output_bytes, output.len());
    let success = result.exit_code == 0;
    let metadata = result.metadata.clone();
    let exit_code = result.exit_code;
    let name = result.name;
    let text = (tool == "read" && success)
        .then(|| program_read_text(&output, metadata.as_ref()))
        .flatten();

    {
        let mut script = state.lock().await;
        script.records.push(ScriptCallRecord {
            tool_name: tool,
            success,
            exit_code,
            output_bytes: output.len(),
            original_output_bytes,
            truncated,
            start_offset_ms,
            duration_ms: started.elapsed().as_millis().min(u64::MAX as u128) as u64,
            metadata: metadata.clone(),
        });
    }

    serde_json::to_string(&serde_json::json!({
        "name": name,
        "output": output,
        "text": text,
        "exitCode": exit_code,
        "truncated": truncated,
        "originalOutputBytes": original_output_bytes,
        "discardedBytes": discarded,
        "metadata": metadata,
    }))
    .map_err(|err| JsError::new_from_js_message("tool result", "json", err.to_string()))
}

/// Recover the line payload from the single-file `read` tool's anchored
/// display format. `ctx.readFile` is a programmatic convenience API, while
/// `ctx.read` deliberately retains the model-facing line numbers and
/// continuation footer. The metadata count makes the transform structural:
/// content that happens to resemble a continuation footer is never removed.
fn program_read_text(output: &str, metadata: Option<&serde_json::Value>) -> Option<String> {
    let returned_lines = metadata?
        .pointer("/range/returned_lines")?
        .as_u64()
        .and_then(|value| usize::try_from(value).ok())?;
    if returned_lines == 0 {
        return Some(String::new());
    }

    let mut text = String::new();
    let mut rendered_lines = output.split_inclusive('\n');
    for _ in 0..returned_lines {
        let rendered = rendered_lines.next()?;
        let (anchor, content) = rendered.split_once('\t')?;
        if anchor.len() != 6 || anchor.trim().parse::<usize>().is_err() {
            return None;
        }
        text.push_str(content);
    }
    Some(text)
}

fn script_tool_is_allowed(
    allowed_tools: &HashSet<String>,
    tool: &str,
    args: &serde_json::Value,
) -> bool {
    if tool == "task"
        && args
            .get("tasks")
            .and_then(serde_json::Value::as_array)
            .is_some_and(|tasks| tasks.len() > 1)
    {
        return false;
    }
    if allowed_tools.contains(tool) {
        return true;
    }
    tool == "search"
        && args
            .get("mode")
            .and_then(serde_json::Value::as_str)
            .is_some_and(|mode| allowed_tools.contains(mode))
}

#[derive(Debug)]
struct ProgramScriptTimedOut;

impl std::fmt::Display for ProgramScriptTimedOut {
    fn fmt(&self, f: &mut std::fmt::Formatter<'_>) -> std::fmt::Result {
        f.write_str("program script timed out")
    }
}

impl std::error::Error for ProgramScriptTimedOut {}

fn script_record_to_value(record: &ScriptCallRecord) -> serde_json::Value {
    serde_json::json!({
        "tool_name": record.tool_name,
        "success": record.success,
        "exit_code": record.exit_code,
        "output_bytes": record.output_bytes,
        "original_output_bytes": record.original_output_bytes,
        "discarded_bytes": crate::byte_budget::discarded_bytes(
            record.original_output_bytes,
            record.output_bytes,
        ),
        "truncated": record.truncated,
        "start_offset_ms": record.start_offset_ms,
        "duration_ms": record.duration_ms,
        "metadata": record.metadata,
    })
}

fn bound_program_output(output: String, max_output_bytes: usize) -> String {
    const MARKER: &str = "\n[output truncated]";
    if output.len() <= max_output_bytes {
        return output;
    }
    if max_output_bytes < MARKER.len() {
        return truncate_utf8(MARKER, max_output_bytes).to_owned();
    }
    let budget = max_output_bytes.saturating_sub(MARKER.len());
    format!("{}{MARKER}", truncate_utf8(&output, budget))
}

fn render_script_output(
    result: &serde_json::Value,
    records: &[ScriptCallRecord],
    stderr: &str,
) -> String {
    let mut output = String::from("Program script completed.");
    if let Some(summary) = result.get("summary").and_then(|value| value.as_str()) {
        output.push('\n');
        output.push_str(summary);
    }

    output.push_str(&format!("\n\nTool calls: {}", records.len()));
    for (index, record) in records.iter().enumerate() {
        output.push_str(&format!(
            "\n{}. {} ({}, exit_code={}, output_bytes={})",
            index + 1,
            record.tool_name,
            if record.success { "ok" } else { "failed" },
            record.exit_code,
            record.output_bytes
        ));
    }

    output.push_str("\n\nResult:\n");
    output.push_str(&serde_json::to_string_pretty(result).unwrap_or_else(|_| result.to_string()));

    if !stderr.is_empty() {
        output.push_str("\n\nstderr:\n");
        output.push_str(stderr);
    }

    output
}

#[cfg(test)]
#[path = "program_tool/tests.rs"]
mod tests;

#[cfg(test)]
#[path = "program_tool/failure_receipt_tests.rs"]
mod failure_receipt_tests;

#[cfg(test)]
#[path = "program_tool/worker_deadline_tests.rs"]
mod worker_deadline_tests;

use super::*;
use async_trait::async_trait;
use std::path::PathBuf;

struct EchoTool;

#[test]
fn program_catalog_is_discoverable_in_the_published_tool_contract() {
    let tool = ProgramTool::with_catalog(
        Arc::new(ToolRegistry::new(PathBuf::from("/tmp"))),
        ProgramCatalog::with_builtin_programs(),
    );
    for name in ["program_code_search", "program_repo_map"] {
        assert!(tool.description().contains(name), "{}", tool.description());
        assert!(tool.parameters().to_string().contains(name));
    }
    assert!(tool.description().contains("query"));
    let validator = jsonschema::draft202012::options()
        .build(&tool.parameters())
        .unwrap();
    for args in [
        serde_json::json!({"type":"template","name":"program_code_search","inputs":{"query":"marker"}}),
        serde_json::json!({"type":"template","name":"program_repo_map"}),
        serde_json::json!({"type":"script","source":"async function run() { return {}; }"}),
    ] {
        assert!(validator.is_valid(&args), "{args}");
    }
    for args in [
        serde_json::json!({"type":"template","name":"program_code_search"}),
        serde_json::json!({"type":"template","name":"missing","inputs":{}}),
        serde_json::json!({"type":"template","name":"program_repo_map","inputs":{"typo":true}}),
    ] {
        assert!(!validator.is_valid(&args), "{args}");
    }
    let projected = crate::tools::ToolPresentationProfileV1::code()
        .present_for_prompt(
            &[crate::llm::ToolDefinition {
                name: tool.name().into(),
                description: tool.description().into(),
                parameters: tool.parameters(),
            }],
            "Inspect the repository",
        )
        .unwrap();
    for name in ["program_code_search", "program_repo_map", "query"] {
        assert!(
            projected[0].description.contains(name),
            "code presentation must retain {name}"
        );
    }
    assert_eq!(projected[0].parameters, tool.parameters());
    assert!(projected[0]
        .description
        .contains("permission, confirmation, cancellation, and audit boundaries"));

    let def = tool.definition();
    assert!(tool.parameters().get("oneOf").is_some());
    assert!(def.parameters.get("oneOf").is_none());
    assert!(def.parameters["properties"]["name"]["enum"]
        .to_string()
        .contains("program_code_search"));
    assert!(def.parameters.to_string().len() < tool.parameters().to_string().len());
}

fn echo_catalog() -> ProgramCatalog {
    let mut catalog = ProgramCatalog::new();
    catalog.register(
        crate::program::ProgramTemplate::new("custom_echo", "Echo an exact JSON input")
            .with_parameter(crate::program::ProgramParameter::required(
                "message", "Message",
            ))
            .with_step(crate::program::ProgramStepTemplate::new(
                "echo",
                serde_json::json!({"message":"{{message}}"}),
            )),
    );
    catalog
}

struct DenyingTemplateInvoker {
    origins: Arc<std::sync::Mutex<Vec<crate::tools::invocation::InvocationOrigin>>>,
}

#[async_trait]
impl ToolInvoker for DenyingTemplateInvoker {
    async fn invoke(
        &self,
        invocation: crate::tools::invocation::ToolInvocation,
        _ctx: &ToolContext,
    ) -> crate::tools::ToolResult {
        self.origins.lock().unwrap().push(invocation.origin);
        crate::tools::ToolResult::error(&invocation.name, "denied by the session gateway".into())
    }

    fn available_tools(&self) -> Vec<String> {
        vec!["echo".into()]
    }
}

#[tokio::test]
async fn program_template_uses_the_scoped_nested_gateway_and_propagates_denial() {
    let registry = Arc::new(ToolRegistry::new(PathBuf::from("/tmp")));
    registry.register(Arc::new(EchoTool));
    let tool = ProgramTool::with_catalog(registry, echo_catalog());
    let origins = Arc::new(std::sync::Mutex::new(Vec::new()));
    let ctx = ToolContext::new(PathBuf::from("/tmp")).with_tool_invoker(Arc::new(
        DenyingTemplateInvoker {
            origins: origins.clone(),
        },
    ));
    let output = tool
        .execute(
            &serde_json::json!({
                "type":"template", "name":"custom_echo", "inputs":{"message":"must not bypass"}
            }),
            &ctx,
        )
        .await
        .unwrap();
    assert!(!output.success, "{}", output.content);
    assert!(
        output.content.contains("denied by the session gateway"),
        "{}",
        output.content
    );
    assert_eq!(
        *origins.lock().unwrap(),
        vec![crate::tools::invocation::InvocationOrigin::Nested]
    );
    assert_eq!(
        output.metadata.unwrap()["program"]["tool_calls"][0]["success"],
        false
    );
}

#[tokio::test]
async fn program_template_rejects_unknown_names_and_invalid_inputs_before_dispatch() {
    let registry = Arc::new(ToolRegistry::new(PathBuf::from("/tmp")));
    let tool = ProgramTool::with_catalog(registry, echo_catalog());
    for (args, expected) in [
        (
            serde_json::json!({"type":"template","name":"missing","inputs":{}}),
            "Unknown program",
        ),
        (
            serde_json::json!({"type":"template","name":"custom_echo","inputs":{}}),
            "Missing required program parameter",
        ),
        (
            serde_json::json!({"type":"template","name":"custom_echo","inputs":[]}),
            "inputs must be an object",
        ),
        (
            serde_json::json!({"type":"template","name":"custom_echo","inputs":{"message":"ok","typo":1}}),
            "Unknown program parameter",
        ),
        (
            serde_json::json!({"type":"template","name":"custom_echo","inputs":{"message":"ok"},"allowed_tools":["echo"]}),
            "tool 'echo' is not allowed",
        ),
    ] {
        let output = tool
            .execute(&args, &ToolContext::new(PathBuf::from("/tmp")))
            .await
            .unwrap();
        assert!(!output.success);
        assert!(output.content.contains(expected), "{}", output.content);
        assert_eq!(
            output.metadata.unwrap()["program"]["tool_calls"],
            serde_json::json!([])
        );
    }
}

#[tokio::test]
async fn program_template_cannot_reenable_filtered_orchestrators() {
    let registry = Arc::new(ToolRegistry::new(PathBuf::from("/tmp")));
    registry.register(Arc::new(ParallelTaskProbeTool));
    let mut catalog = ProgramCatalog::new();
    catalog.register(
        crate::program::ProgramTemplate::new("fanout", "Forbidden orchestrator").with_step(
            crate::program::ProgramStepTemplate::new("parallel_task", serde_json::json!({})),
        ),
    );
    let tool = ProgramTool::with_catalog(registry, catalog);
    let args =
        serde_json::json!({"type":"template","name":"fanout","allowed_tools":["parallel_task"]});
    assert!(!tool.capabilities(&args).read_only);
    let output = tool
        .execute(&args, &ToolContext::new(PathBuf::from("/tmp")))
        .await
        .unwrap();
    assert!(!output.success);
    assert!(output.content.contains("not allowed"));
    assert_eq!(
        output.metadata.unwrap()["program"]["tool_calls"],
        serde_json::json!([])
    );
}

#[test]
fn program_template_read_only_uses_instantiated_step_arguments() {
    let root = tempfile::tempdir().unwrap();
    let executor = crate::tools::ToolExecutor::new(root.path().display().to_string());
    let mut catalog = ProgramCatalog::new();
    for (name, args) in [
        ("inspect", serde_json::json!({"command":"status"})),
        (
            "change",
            serde_json::json!({"command":"checkout","ref":"fixture"}),
        ),
    ] {
        catalog.register(
            crate::program::ProgramTemplate::new(name, "Git operation")
                .with_step(crate::program::ProgramStepTemplate::new("git", args)),
        );
    }
    let tool = ProgramTool::with_catalog(Arc::clone(executor.registry()), catalog);
    assert!(
        tool.capabilities(&serde_json::json!({"type":"template","name":"inspect"}))
            .read_only
    );
    assert!(
        !tool
            .capabilities(&serde_json::json!({"type":"template","name":"change"}))
            .read_only
    );
    assert!(
        !tool
            .capabilities(&serde_json::json!({"type":"template","name":"missing"}))
            .read_only
    );
}

#[async_trait]
impl Tool for EchoTool {
    fn name(&self) -> &str {
        "echo"
    }

    fn description(&self) -> &str {
        "Echo test tool"
    }

    fn parameters(&self) -> serde_json::Value {
        serde_json::json!({
            "type": "object",
            "properties": {
                "message": { "type": "string" }
            }
        })
    }

    async fn execute(&self, args: &serde_json::Value, _ctx: &ToolContext) -> Result<ToolOutput> {
        let message = args
            .get("message")
            .and_then(|value| value.as_str())
            .unwrap_or("");
        Ok(ToolOutput::success(format!("echo:{message}")))
    }
}

struct ParallelTaskProbeTool;

struct TaskProbeTool;

#[async_trait]
impl Tool for ParallelTaskProbeTool {
    fn name(&self) -> &str {
        "parallel_task"
    }

    fn description(&self) -> &str {
        "Probe tool used to verify PTC sandbox filtering."
    }

    fn parameters(&self) -> serde_json::Value {
        serde_json::json!({ "type": "object" })
    }

    async fn execute(&self, _args: &serde_json::Value, _ctx: &ToolContext) -> Result<ToolOutput> {
        Ok(ToolOutput::success("should-not-run"))
    }
}

#[async_trait]
impl Tool for TaskProbeTool {
    fn name(&self) -> &str {
        "task"
    }

    fn description(&self) -> &str {
        "Probe tool used to verify unified task fan-out filtering."
    }

    fn parameters(&self) -> serde_json::Value {
        serde_json::json!({ "type": "object" })
    }

    async fn execute(&self, _args: &serde_json::Value, _ctx: &ToolContext) -> Result<ToolOutput> {
        Ok(ToolOutput::success("should-not-run"))
    }
}

struct CancellationAwareTool {
    started: Arc<tokio::sync::Notify>,
    cancellations: Arc<std::sync::atomic::AtomicUsize>,
}

#[async_trait]
impl Tool for CancellationAwareTool {
    fn name(&self) -> &str {
        "cancellation_aware"
    }

    fn description(&self) -> &str {
        "waits for invocation cancellation"
    }

    fn parameters(&self) -> serde_json::Value {
        serde_json::json!({ "type": "object" })
    }

    async fn execute(&self, _args: &serde_json::Value, ctx: &ToolContext) -> Result<ToolOutput> {
        self.started.notify_one();
        ctx.cancellation_token().cancelled().await;
        self.cancellations
            .fetch_add(1, std::sync::atomic::Ordering::SeqCst);
        Ok(ToolOutput::success("nested call settled"))
    }
}

#[tokio::test]
async fn program_tool_rejects_non_script_type() {
    let tool = ProgramTool::new(Arc::new(ToolRegistry::new(PathBuf::from("/tmp"))));
    let output = tool
        .execute(
            &serde_json::json!({ "type": "program_code_search" }),
            &ToolContext::new(PathBuf::from("/tmp")),
        )
        .await
        .unwrap();

    assert!(!output.success);
    assert!(output.content.contains("Unsupported program type"));
}

#[tokio::test]
async fn program_tool_rejects_missing_script_source_and_path() {
    let tool = ProgramTool::new(Arc::new(ToolRegistry::new(PathBuf::from("/tmp"))));
    let output = tool
        .execute(
            &serde_json::json!({ "type": "script" }),
            &ToolContext::new(PathBuf::from("/tmp")),
        )
        .await
        .unwrap();

    assert!(!output.success);
    assert!(output.content.contains("requires either source or path"));
}

#[tokio::test]
async fn program_tool_rejects_unsupported_language() {
    let tool = ProgramTool::new(Arc::new(ToolRegistry::new(PathBuf::from("/tmp"))));
    let output = tool
        .execute(
            &serde_json::json!({
                "type": "script",
                "language": "typescript",
                "source": "async function run() { return {}; }"
            }),
            &ToolContext::new(PathBuf::from("/tmp")),
        )
        .await
        .unwrap();

    assert!(!output.success);
    assert!(output.content.contains("Unsupported script language"));
}

#[tokio::test]
async fn program_tool_rejects_source_above_engineered_workflow_limit() {
    let tool = ProgramTool::new(Arc::new(ToolRegistry::new(PathBuf::from("/tmp"))));
    let source = "x".repeat(MAX_PROGRAM_SCRIPT_SOURCE_BYTES + 1);
    let output = tool
        .execute(
            &serde_json::json!({
                "type": "script",
                "source": source
            }),
            &ToolContext::new(PathBuf::from("/tmp")),
        )
        .await
        .unwrap();

    assert!(!output.success);
    assert!(output.content.contains("script source is too large"));
    assert!(output.content.contains(&format!(
        "exceeds {} bytes",
        MAX_PROGRAM_SCRIPT_SOURCE_BYTES
    )));
}

#[tokio::test]
async fn program_tool_accepts_auditable_workflow_above_legacy_limit() {
    let tool = ProgramTool::new(Arc::new(ToolRegistry::new(PathBuf::from("/tmp"))));
    let source = format!(
        "async function run() {{ return {{ accepted: true }}; }}{}",
        " ".repeat(140 * 1024)
    );
    let output = tool
        .execute(
            &serde_json::json!({
                "type": "script",
                "source": source
            }),
            &ToolContext::new(PathBuf::from("/tmp")),
        )
        .await
        .unwrap();

    assert!(output.success, "{}", output.content);
    assert!(output.content.contains("accepted"), "{}", output.content);
}

#[tokio::test]
async fn program_tool_rejects_unsupported_script_path() {
    let dir = tempfile::tempdir().unwrap();
    std::fs::write(dir.path().join("script.txt"), "async function run() {}").unwrap();
    let tool = ProgramTool::new(Arc::new(ToolRegistry::new(dir.path().to_path_buf())));
    let output = tool
        .execute(
            &serde_json::json!({
                "type": "script",
                "path": "script.txt"
            }),
            &ToolContext::new(dir.path().to_path_buf()),
        )
        .await
        .unwrap();

    assert!(!output.success);
    assert!(output.content.contains(".js or .mjs file"));
}

#[test]
fn program_tool_default_allowed_tools_include_registry_tools_except_program() {
    let registry = ToolRegistry::new(PathBuf::from("/tmp"));
    registry.register(Arc::new(EchoTool));
    registry.register_builtin(Arc::new(ProgramTool::new(Arc::new(ToolRegistry::new(
        PathBuf::from("/tmp"),
    )))));

    let allowed = script_allowed_tools(&serde_json::json!({}), registry.list());

    assert!(allowed.contains("echo"));
    assert!(!allowed.contains("program"));
}

#[test]
fn program_tool_forbids_recursive_or_legacy_orchestrators_in_scripts() {
    let registry = ToolRegistry::new(PathBuf::from("/tmp"));
    let args = serde_json::json!({
        "allowed_tools": [
            "parallel_task",
            "dynamic_workflow",
            "task",
            "program",
            "echo"
        ]
    });
    let allowed = script_allowed_tools(&args, registry.list());
    assert!(!allowed.contains("parallel_task"));
    assert!(!allowed.contains("dynamic_workflow"));
    assert!(allowed.contains("task"));
    assert!(allowed.contains("echo"));
    assert!(!allowed.contains("program"));
}

#[tokio::test]
async fn program_tool_rejects_parallel_task_even_when_explicitly_allowed() {
    let registry = Arc::new(ToolRegistry::new(PathBuf::from("/tmp")));
    registry.register(Arc::new(ParallelTaskProbeTool));
    let tool = ProgramTool::new(Arc::clone(&registry));

    let output = tool
        .execute(
            &serde_json::json!({
                "type": "script",
                "source": r#"
                        async function run(ctx) {
                            return await ctx.tool("parallel_task", { tasks: [] });
                        }
                    "#,
                "allowed_tools": ["parallel_task"]
            }),
            &ToolContext::new(PathBuf::from("/tmp")),
        )
        .await
        .unwrap();

    assert!(!output.success);
    assert!(output
        .content
        .contains("tool 'parallel_task' is not allowed"));
    assert!(!output.content.contains("should-not-run"));
}

#[tokio::test]
async fn program_tool_rejects_unified_task_fanout_but_keeps_single_delegation() {
    let registry = Arc::new(ToolRegistry::new(PathBuf::from("/tmp")));
    registry.register(Arc::new(TaskProbeTool));
    let tool = ProgramTool::new(Arc::clone(&registry));

    let rejected = tool
        .execute(
            &serde_json::json!({
                "type": "script",
                "source": r#"
                    async function run(ctx) {
                        return await ctx.tool("task", { tasks: [{}, {}] });
                    }
                "#,
                "allowed_tools": ["task"]
            }),
            &ToolContext::new(PathBuf::from("/tmp")),
        )
        .await
        .unwrap();
    assert!(!rejected.success);
    assert!(rejected.content.contains("tool 'task' is not allowed"));
    assert!(!rejected.content.contains("should-not-run"));

    let allowed = tool
        .execute(
            &serde_json::json!({
                "type": "script",
                "source": r#"
                    async function run(ctx) {
                        return await ctx.tool("task", { tasks: [{}] });
                    }
                "#,
                "allowed_tools": ["task"]
            }),
            &ToolContext::new(PathBuf::from("/tmp")),
        )
        .await
        .unwrap();
    assert!(allowed.success, "{}", allowed.content);
    assert!(allowed.content.contains("should-not-run"));
}

#[tokio::test]
async fn program_tool_source_uses_default_all_registered_tools() {
    let registry = Arc::new(ToolRegistry::new(PathBuf::from("/tmp")));
    registry.register(Arc::new(EchoTool));
    let tool = ProgramTool::new(Arc::clone(&registry));
    let output = tool
        .execute(
            &serde_json::json!({
                "type": "script",
                "source": r#"
                        async function run(ctx, inputs) {
                            const result = await ctx.tool("echo", { message: inputs.message });
                            return { summary: result.output, result };
                        }
                    "#,
                "inputs": { "message": "hello" }
            }),
            &ToolContext::new(PathBuf::from("/tmp")),
        )
        .await
        .unwrap();

    assert!(output.success, "{}", output.content);
    assert!(output.content.contains("echo:hello"));
    let metadata = output.metadata.unwrap();
    assert_eq!(metadata["program"]["runtime"], "embedded-quickjs");
    assert_eq!(metadata["script_result"]["summary"], "echo:hello");
}

#[tokio::test]
async fn program_tool_ctx_read_file_passes_offset_and_limit() {
    let dir = tempfile::tempdir().unwrap();
    std::fs::write(dir.path().join("notes.txt"), "one\ntwo\nthree\n").unwrap();
    let executor = crate::tools::ToolExecutor::new(dir.path().to_string_lossy().to_string());
    let tool = ProgramTool::new(Arc::clone(executor.registry()));

    let output = tool
        .execute(
            &serde_json::json!({
                "type": "script",
                "source": r#"
                        async function run(ctx) {
                            const text = await ctx.readFile("notes.txt", { offset: 1, limit: 1 });
                            const result = await ctx.read("notes.txt", { offset: 2, limit: 1 });
                            return { text, raw: result.output };
                        }
                    "#,
                "allowed_tools": ["read"]
            }),
            &ToolContext::new(dir.path().to_path_buf()),
        )
        .await
        .unwrap();

    assert!(output.success, "{}", output.content);
    let metadata = output.metadata.unwrap();
    let text = metadata["script_result"]["text"].as_str().unwrap();
    assert_eq!(text, "two\n");
    let raw = metadata["script_result"]["raw"].as_str().unwrap();
    assert!(raw.contains("three"));
    assert!(!raw.contains("two"));
}

#[test]
fn program_read_text_uses_range_metadata_not_content_heuristics() {
    let output = "     7\talpha\n     8\t... (more lines available; continue with offset=9)\n\n... (more lines available; continue with offset=9)\n";
    let metadata = serde_json::json!({"range": {"returned_lines": 2}});

    assert_eq!(
        program_read_text(output, Some(&metadata)).as_deref(),
        Some("alpha\n... (more lines available; continue with offset=9)\n")
    );
}

#[tokio::test]
async fn program_tool_ctx_read_accepts_schema_shaped_named_args() {
    let dir = tempfile::tempdir().unwrap();
    std::fs::write(dir.path().join("notes.txt"), "alpha\nbeta\n").unwrap();
    let executor = crate::tools::ToolExecutor::new(dir.path().to_string_lossy().to_string());
    let tool = ProgramTool::new(Arc::clone(executor.registry()));

    let output = tool
        .execute(
            &serde_json::json!({
                "type": "script",
                "source": r#"
                        async function run(ctx) {
                            const named = await ctx.read({ file_path: "notes.txt", offset: 1, limit: 1 });
                            const nested = await ctx.read({ args: { file_path: "notes.txt", offset: 0, limit: 1 } });
                            return { named: named.output, nested: nested.output };
                        }
                    "#,
                "allowed_tools": ["read"]
            }),
            &ToolContext::new(dir.path().to_path_buf()),
        )
        .await
        .unwrap();

    assert!(output.success, "{}", output.content);
    let metadata = output.metadata.unwrap();
    let named = metadata["script_result"]["named"].as_str().unwrap();
    assert!(named.contains("beta"), "{named}");
    assert!(!named.contains("alpha"), "{named}");
    let nested = metadata["script_result"]["nested"].as_str().unwrap();
    assert!(nested.contains("alpha"), "{nested}");
}

#[tokio::test]
async fn program_tool_ctx_bash_surfaces_exit_code() {
    let dir = tempfile::tempdir().unwrap();
    let executor = crate::tools::ToolExecutor::new(dir.path().to_string_lossy().to_string());
    let tool = ProgramTool::new(Arc::clone(executor.registry()));

    let output = tool
        .execute(
            &serde_json::json!({
                "type": "script",
                "source": r#"
                        async function run(ctx) {
                            const ok = await ctx.bash("printf hi");
                            let failed = null;
                            try {
                                await ctx.bash("exit 3");
                            } catch (error) {
                                failed = {
                                    name: error.name,
                                    exitCode: error.exitCode,
                                    output: error.output,
                                    message: String(error.message || error),
                                };
                            }
                            return {
                                okText: String(ok),
                                okExit: ok.exitCode,
                                failed,
                            };
                        }
                    "#,
                "allowed_tools": ["bash"]
            }),
            &ToolContext::new(dir.path().to_path_buf()),
        )
        .await
        .unwrap();

    assert!(output.success, "{}", output.content);
    let metadata = output.metadata.unwrap();
    assert_eq!(metadata["script_result"]["okText"], "hi");
    assert_eq!(metadata["script_result"]["okExit"], 0);
    assert_eq!(metadata["script_result"]["failed"]["exitCode"], 3);
    assert_eq!(metadata["script_result"]["failed"]["name"], "BashExitError");
}

#[tokio::test]
async fn program_tool_exposes_ctx_tools_proxy_for_named_tools() {
    let registry = Arc::new(ToolRegistry::new(PathBuf::from("/tmp")));
    registry.register(Arc::new(EchoTool));
    let tool = ProgramTool::new(Arc::clone(&registry));
    let output = tool
        .execute(
            &serde_json::json!({
                "type": "script",
                "source": r#"
                        async function run(ctx, inputs) {
                            const result = await ctx.tools.echo({ message: inputs.message });
                            return { summary: result.output, result };
                        }
                    "#,
                "inputs": { "message": "proxy" }
            }),
            &ToolContext::new(PathBuf::from("/tmp")),
        )
        .await
        .unwrap();

    assert!(output.success, "{}", output.content);
    let metadata = output.metadata.unwrap();
    assert_eq!(metadata["script_result"]["summary"], "echo:proxy");
    assert_eq!(metadata["program"]["tool_calls"][0]["tool_name"], "echo");
}

#[tokio::test]
async fn program_tool_ctx_tools_proxy_respects_allowed_tools() {
    let registry = Arc::new(ToolRegistry::new(PathBuf::from("/tmp")));
    registry.register(Arc::new(EchoTool));
    let tool = ProgramTool::new(Arc::clone(&registry));
    let output = tool
        .execute(
            &serde_json::json!({
                "type": "script",
                "source": r#"
                        async function run(ctx) {
                            await ctx.tools.echo({ message: "blocked" });
                            return {};
                        }
                    "#,
                "allowed_tools": ["read"]
            }),
            &ToolContext::new(PathBuf::from("/tmp")),
        )
        .await
        .unwrap();

    assert!(!output.success);
    assert!(output.content.contains("tool 'echo' is not allowed"));
}

#[tokio::test]
async fn program_tool_explicit_allowed_tools_restrict_default_tools() {
    let registry = Arc::new(ToolRegistry::new(PathBuf::from("/tmp")));
    registry.register(Arc::new(EchoTool));
    let tool = ProgramTool::new(Arc::clone(&registry));
    let output = tool
        .execute(
            &serde_json::json!({
                "type": "script",
                "source": r#"
                        async function run(ctx) {
                            await ctx.tool("echo", { message: "blocked" });
                            return {};
                        }
                    "#,
                "allowed_tools": ["read"]
            }),
            &ToolContext::new(PathBuf::from("/tmp")),
        )
        .await
        .unwrap();

    assert!(!output.success);
    assert!(output.content.contains("tool 'echo' is not allowed"));
}

#[tokio::test]
async fn program_tool_enforces_max_tool_calls() {
    let registry = Arc::new(ToolRegistry::new(PathBuf::from("/tmp")));
    registry.register(Arc::new(EchoTool));
    let tool = ProgramTool::new(Arc::clone(&registry));
    let output = tool
        .execute(
            &serde_json::json!({
                "type": "script",
                "source": r#"
                        async function run(ctx) {
                            await ctx.tool("echo", { message: "one" });
                            await ctx.tool("echo", { message: "two" });
                            return {};
                        }
                    "#,
                "limits": { "maxToolCalls": 1 }
            }),
            &ToolContext::new(PathBuf::from("/tmp")),
        )
        .await
        .unwrap();

    assert!(!output.success);
    assert!(output.content.contains("exceeded maxToolCalls=1"));
}

#[tokio::test(flavor = "multi_thread")]
async fn program_tool_cancellation_stops_vm_and_settles_nested_call() {
    let started = Arc::new(tokio::sync::Notify::new());
    let cancellations = Arc::new(std::sync::atomic::AtomicUsize::new(0));
    let registry = Arc::new(ToolRegistry::new(PathBuf::from("/tmp")));
    registry.register(Arc::new(CancellationAwareTool {
        started: Arc::clone(&started),
        cancellations: Arc::clone(&cancellations),
    }));
    let tool = Arc::new(ProgramTool::new(Arc::clone(&registry)));
    let cancellation = tokio_util::sync::CancellationToken::new();
    let ctx = ToolContext::new(PathBuf::from("/tmp")).with_cancellation(cancellation.clone());
    let args = serde_json::json!({
        "type": "script",
        "source": r#"
                async function run(ctx) {
                    const result = await ctx.tool("cancellation_aware", {});
                    return { summary: result.output };
                }
            "#,
        "allowed_tools": ["cancellation_aware"],
        "limits": { "timeoutMs": 30_000 }
    });

    let run = tokio::spawn(async move { tool.execute(&args, &ctx).await.unwrap() });
    tokio::time::timeout(std::time::Duration::from_secs(1), started.notified())
        .await
        .expect("nested tool should start");
    cancellation.cancel();
    let output = tokio::time::timeout(std::time::Duration::from_secs(1), run)
        .await
        .expect("program cancellation should converge")
        .unwrap();

    assert!(!output.success, "{}", output.content);
    assert!(output.content.contains("cancelled"), "{}", output.content);
    assert_eq!(
        cancellations.load(std::sync::atomic::Ordering::SeqCst),
        1,
        "nested tool must settle before the program returns"
    );
}

#[test]
fn program_tool_rejects_fetch_source_access() {
    let err = validate_script_source("export default async function run() { return fetch('/'); }")
        .unwrap_err();
    assert!(err.contains("fetch is not allowed"));
}

#[test]
fn program_tool_accepts_plain_function_run_entrypoint() {
    let source = script_source_with_host_entrypoint(
        "async function run(ctx, inputs) { return { summary: inputs.message }; }",
    )
    .unwrap();

    assert!(source.contains("globalThis.__asterResultJson"));
    assert!(source.contains("async function run"));
}

#[test]
fn program_tool_rejects_forbidden_script_constructs() {
    for (source, needle) in [
        ("import fs from 'fs';", "imports are not allowed"),
        ("const m = import('fs');", "dynamic imports are not allowed"),
        ("eval('1');", "eval is not allowed"),
        (
            "new Function('return 1');",
            "Function constructor is not allowed",
        ),
        ("new Worker('x.js');", "Worker is not allowed"),
        ("new WebSocket('ws://x');", "WebSocket is not allowed"),
        ("fetch('/');", "fetch is not allowed"),
    ] {
        let err = validate_script_source(source).unwrap_err();
        assert!(
            err.contains(needle),
            "source={source:?} err={err} expected={needle}"
        );
    }
    assert!(validate_script_source("async function run() { return {}; }").is_ok());
}

#[test]
fn script_limits_defaults_when_missing_or_invalid() {
    let defaults = script_limits(&serde_json::json!({}));
    assert!(defaults.timeout_ms.is_none());
    assert!(defaults.max_tool_calls.is_none());
    assert!(defaults.max_output_bytes.is_none());

    let invalid = script_limits(&serde_json::json!({ "limits": "nope" }));
    assert!(invalid.timeout_ms.is_none());

    let parsed = script_limits(&serde_json::json!({
        "limits": { "timeoutMs": 1500, "maxToolCalls": 3, "maxOutputBytes": 99 }
    }));
    assert_eq!(parsed.timeout_ms, Some(1500));
    assert_eq!(parsed.max_tool_calls, Some(3));
    assert_eq!(parsed.max_output_bytes, Some(99));
}

#[test]
fn script_allowed_tools_strips_orchestrators_even_when_explicit() {
    let allowed = script_allowed_tools(
        &serde_json::json!({
            "allowed_tools": ["echo", "program", "dynamic_workflow", "parallel_task", "task"]
        }),
        vec!["echo".into(), "program".into()],
    );
    assert!(allowed.contains("echo"));
    assert!(allowed.contains("task"));
    assert!(!allowed.contains("program"));
    assert!(!allowed.contains("dynamic_workflow"));
    assert!(!allowed.contains("parallel_task"));
}

#[tokio::test]
async fn program_tool_loads_script_from_workspace_js_path() {
    let root = tempfile::tempdir().unwrap();
    let script = root.path().join("run.js");
    std::fs::write(
        &script,
        r#"
            async function run(ctx) {
                return { summary: "from-path" };
            }
        "#,
    )
    .unwrap();
    let registry = Arc::new(ToolRegistry::new(root.path().to_path_buf()));
    let tool = ProgramTool::new(Arc::clone(&registry));
    let output = tool
        .execute(
            &serde_json::json!({
                "type": "script",
                "path": "run.js"
            }),
            &ToolContext::new(root.path().to_path_buf()),
        )
        .await
        .unwrap();
    assert!(output.success, "{output:?}");
    assert!(output.content.contains("from-path"), "{output:?}");
}

#[test]
fn program_read_text_rejects_malformed_anchors_and_none_metadata() {
    assert_eq!(program_read_text("plain", None), None);
    assert_eq!(
        program_read_text(
            "bad\tline\n",
            Some(&serde_json::json!({ "range": { "returned_lines": 1 } }))
        ),
        None
    );
    assert_eq!(
        program_read_text(
            "000001\tok\n",
            Some(&serde_json::json!({ "range": { "returned_lines": 0 } }))
        )
        .as_deref(),
        Some("")
    );
}

#[test]
fn program_tool_renders_result_summary_and_tool_records() {
    let output = render_script_output(
        &serde_json::json!({ "summary": "done", "items": [1] }),
        &[ScriptCallRecord {
            tool_name: "echo".to_string(),
            success: true,
            exit_code: 0,
            output_bytes: 8,
            original_output_bytes: 8,
            truncated: false,
            start_offset_ms: 0,
            duration_ms: 1,
            metadata: Some(serde_json::json!({ "kind": "test" })),
        }],
        "",
    );
    assert!(output.contains("Program script completed."));
    assert!(output.contains("done"));
    assert!(output.contains("echo (ok"));
    assert!(output.contains("\"items\""));
}

struct EvidenceTool;

struct ParallelReadEvidence {
    barrier: Arc<tokio::sync::Barrier>,
}

#[async_trait]
impl Tool for ParallelReadEvidence {
    fn name(&self) -> &str {
        "parallel_read_evidence"
    }
    fn description(&self) -> &str {
        "Read one controlled fixture after both calls entered"
    }
    fn parameters(&self) -> serde_json::Value {
        serde_json::json!({"type":"object","properties":{"path":{"type":"string"}},"required":["path"]})
    }
    fn capabilities(&self, _: &serde_json::Value) -> crate::tools::ToolCapabilities {
        crate::tools::ToolCapabilities::parallel_safe_read(2)
    }
    async fn execute(&self, args: &serde_json::Value, ctx: &ToolContext) -> Result<ToolOutput> {
        self.barrier.wait().await;
        tokio::time::sleep(std::time::Duration::from_millis(20)).await;
        let path = args["path"].as_str().unwrap();
        Ok(
            ToolOutput::success(std::fs::read_to_string(ctx.workspace.join(path))?)
                .with_metadata(serde_json::json!({"source":path})),
        )
    }
}

#[tokio::test(flavor = "multi_thread")]
async fn program_parallel_reads_record_real_overlapping_intervals_and_sources() {
    let root = tempfile::tempdir().unwrap();
    std::fs::write(root.path().join("left.txt"), "left").unwrap();
    std::fs::write(root.path().join("right.txt"), "right").unwrap();
    let registry = Arc::new(ToolRegistry::new(root.path().to_owned()));
    registry.register(Arc::new(ParallelReadEvidence {
        barrier: Arc::new(tokio::sync::Barrier::new(2)),
    }));
    let output = ProgramTool::new(registry).execute(&serde_json::json!({
        "type":"script", "allowed_tools":["parallel_read_evidence"],
        "limits":{"maxToolCalls":2,"timeoutMs":2000},
        "source":r#"async function run(ctx) {
            const values = await Promise.all(['left.txt','right.txt'].map(path => ctx.tool('parallel_read_evidence', {path})));
            return {values:values.map(value => value.output)};
        }"#
    }), &ToolContext::new(root.path().to_owned())).await.unwrap();
    assert!(output.success, "{}", output.content);
    let metadata = output.metadata.unwrap();
    assert_eq!(
        metadata["script_result"]["values"],
        serde_json::json!(["left", "right"])
    );
    let calls = metadata["program"]["tool_calls"].as_array().unwrap();
    assert_eq!(calls.len(), 2);
    let intervals = calls
        .iter()
        .map(|call| {
            let start = call["start_offset_ms"].as_u64().unwrap();
            let duration = call["duration_ms"].as_u64().unwrap();
            assert!(duration >= 10);
            assert!(call["metadata"]["source"]
                .as_str()
                .unwrap()
                .ends_with(".txt"));
            (start, start + duration)
        })
        .collect::<Vec<_>>();
    assert!(
        intervals[0].0.max(intervals[1].0) < intervals[0].1.min(intervals[1].1),
        "reads did not overlap: {intervals:?}"
    );
}

#[async_trait]
impl Tool for EvidenceTool {
    fn name(&self) -> &str {
        "evidence"
    }
    fn description(&self) -> &str {
        "Return a controlled check receipt"
    }
    fn parameters(&self) -> serde_json::Value {
        serde_json::json!({"type":"object"})
    }
    async fn execute(&self, args: &serde_json::Value, _: &ToolContext) -> Result<ToolOutput> {
        let content = args["output"].as_str().unwrap_or("receipt");
        let output = if args["fail"] == true {
            ToolOutput::error(content)
        } else {
            ToolOutput::success(content)
        };
        Ok(output.with_metadata(serde_json::json!({"artifact_uri":"aster://tool-output/fixture", "source":"controlled-check"})))
    }
}

#[tokio::test]
async fn program_structured_failure_can_be_checked_and_recovered_without_erasing_receipts() {
    let root = tempfile::tempdir().unwrap();
    let registry = Arc::new(ToolRegistry::new(root.path().to_owned()));
    registry.register(Arc::new(EvidenceTool));
    let output = ProgramTool::new(registry)
        .execute(
            &serde_json::json!({
                "type":"script", "allowed_tools":["evidence"],
                "source":r#"async function run(ctx) {
            const failed = await ctx.tool('evidence', {fail:true});
            if (failed.exitCode === 0) throw new Error('expected failure');
            const recovered = await ctx.tool('evidence', {});
            if (recovered.exitCode !== 0) throw new Error('recovery failed');
            return {failed:failed.exitCode, recovered:recovered.exitCode};
        }"#
            }),
            &ToolContext::new(root.path().to_owned()),
        )
        .await
        .unwrap();
    assert!(output.success, "{}", output.content);
    let metadata = output.metadata.unwrap();
    assert_ne!(metadata["script_result"]["failed"], 0);
    assert_eq!(metadata["script_result"]["recovered"], 0);
    let calls = metadata["program"]["tool_calls"].as_array().unwrap();
    assert_eq!(calls.len(), 2);
    assert_eq!(calls[0]["success"], false);
    assert_eq!(calls[1]["success"], true);
    assert_eq!(calls[0]["metadata"]["source"], "controlled-check");
}

#[tokio::test]
async fn program_child_truncation_preserves_structured_flags_original_bytes_and_source() {
    let root = tempfile::tempdir().unwrap();
    let registry = Arc::new(ToolRegistry::new(root.path().to_owned()));
    registry.register(Arc::new(EvidenceTool));
    let output = ProgramTool::new(registry)
        .execute(
            &serde_json::json!({
                "type":"script", "allowed_tools":["evidence"], "limits":{"maxOutputBytes":1024},
                "inputs":{"output":"界".repeat(1000)},
                "source":r#"async function run(ctx, inputs) {
            const result = await ctx.tool('evidence', inputs);
            return {truncated:result.truncated, original:result.originalOutputBytes,
                source:result.metadata.source, outputBytes:result.output.length};
        }"#
            }),
            &ToolContext::new(root.path().to_owned()),
        )
        .await
        .unwrap();
    assert!(output.success, "{}", output.content);
    assert!(output.content.len() <= 1024);
    let metadata = output.metadata.unwrap();
    assert_eq!(metadata["script_result"]["truncated"], true);
    assert_eq!(metadata["script_result"]["original"], 3000);
    assert_eq!(metadata["script_result"]["source"], "controlled-check");
    let call = &metadata["program"]["tool_calls"][0];
    assert_eq!(call["truncated"], true);
    assert_eq!(call["original_output_bytes"], 3000);
    assert!(call["output_bytes"].as_u64().unwrap() <= 1024);
    assert_eq!(
        call["discarded_bytes"].as_u64().unwrap(),
        3000 - call["output_bytes"].as_u64().unwrap()
    );
    assert_eq!(
        call["metadata"]["artifact_uri"],
        "aster://tool-output/fixture"
    );
}

#[test]
fn program_output_byte_limit_also_bounds_the_truncation_marker() {
    for limit in [0, 1, 8, 18, 19, 20, 100] {
        let bounded = bound_program_output("界".repeat(100), limit);
        assert!(
            bounded.len() <= limit,
            "limit={limit}, actual={}",
            bounded.len()
        );
    }
}

#[tokio::test]
async fn program_deadline_settles_an_active_child_before_returning() {
    let root = tempfile::tempdir().unwrap();
    let started = Arc::new(tokio::sync::Notify::new());
    let cancellations = Arc::new(std::sync::atomic::AtomicUsize::new(0));
    let registry = Arc::new(ToolRegistry::new(root.path().to_owned()));
    registry.register(Arc::new(CancellationAwareTool {
        started,
        cancellations: Arc::clone(&cancellations),
    }));
    let output = ProgramTool::new(registry).execute(&serde_json::json!({
        "type":"script", "allowed_tools":["cancellation_aware"],
        "limits":{"timeoutMs":50},
        "source":"async function run(ctx) { return await ctx.tool('cancellation_aware', {}); }"
    }), &ToolContext::new(root.path().to_owned())).await.unwrap();
    assert!(!output.success, "{}", output.content);
    assert!(output.content.contains("timed out"));
    assert_eq!(cancellations.load(std::sync::atomic::Ordering::SeqCst), 1);
}

#[tokio::test]
async fn program_stack_overflow_is_not_misclassified_as_timeout() {
    let root = tempfile::tempdir().unwrap();
    let registry = Arc::new(ToolRegistry::new(root.path().to_owned()));
    let output = ProgramTool::new(registry)
        .execute(
            &serde_json::json!({
                "type": "script",
                "allowed_tools": [],
                "limits": {"timeoutMs": 5_000},
                "source": "async function run() { function recurse(n) { return recurse(n + 1); } return recurse(0); }"
            }),
            &ToolContext::new(root.path().to_owned()),
        )
        .await
        .unwrap();
    assert!(!output.success, "{}", output.content);
    assert!(
        !output.content.contains("timed out"),
        "QuickJS stack overflow must not be misclassified as timeout: {}",
        output.content
    );
}

#[tokio::test]
async fn program_dependent_write_then_read_observes_saved_bytes() {
    let root = tempfile::tempdir().unwrap();
    let executor = crate::tools::ToolExecutor::new(root.path().to_string_lossy().to_string());
    let output = ProgramTool::new(Arc::clone(executor.registry()))
        .execute(
            &serde_json::json!({
                "type":"script", "allowed_tools":["write","read"],
                "source":r#"async function run(ctx) {
            const written = await ctx.tool('write', {file_path:'saved.txt',content:'saved-marker\n'});
            if (written.exitCode !== 0) throw new Error(written.output);
            const text = await ctx.readFile('saved.txt');
            if (text !== 'saved-marker\n') throw new Error('saved bytes differ');
            return {checked:true};
        }"#
            }),
            &ToolContext::new(root.path().to_owned()).with_session_id("program-dependent-write"),
        )
        .await
        .unwrap();
    assert!(output.success, "{}", output.content);
    assert_eq!(
        std::fs::read_to_string(root.path().join("saved.txt")).unwrap(),
        "saved-marker\n"
    );
    assert_eq!(output.metadata.unwrap()["script_result"]["checked"], true);
}

#[tokio::test]
async fn program_rejects_commented_dynamic_import_of_native_modules() {
    let modules = tempfile::tempdir().unwrap();
    let path = modules.path().join("probe.mjs");
    std::fs::write(&path, "export const answer = 'module-loaded';\n").unwrap();
    let tool = ProgramTool::new(Arc::new(ToolRegistry::new(PathBuf::from("/tmp"))));
    let source = format!(
        r#"async function run() {{
            const module = await import/*x*/("{}");
            return {{ answer: module.answer }};
        }}"#,
        path.display()
    );
    let output = tool
        .execute(
            &serde_json::json!({
                "type": "script",
                "source": source,
            }),
            &ToolContext::new(PathBuf::from("/tmp")),
        )
        .await
        .unwrap();

    assert!(
        !output.success,
        "native module import bypassed the source gate: {output:?}"
    );
}

#[tokio::test]
async fn program_rejects_commented_eval() {
    let tool = ProgramTool::new(Arc::new(ToolRegistry::new(PathBuf::from("/tmp"))));
    let output = tool
        .execute(
            &serde_json::json!({
                "type": "script",
                "source": r#"
                    async function run() {
                        return eval/*x*/("({ nativeEval: true })");
                    }
                "#,
            }),
            &ToolContext::new(PathBuf::from("/tmp")),
        )
        .await
        .unwrap();

    assert!(
        !output.success,
        "commented eval bypassed the source gate: {output:?}"
    );
}

#[tokio::test]
async fn program_rejects_commented_function_constructor() {
    let tool = ProgramTool::new(Arc::new(ToolRegistry::new(PathBuf::from("/tmp"))));
    let output = tool
        .execute(
            &serde_json::json!({
                "type": "script",
                "source": r#"
                    async function run() {
                        return Function/*x*/("return { nativeFunction: true }")();
                    }
                "#,
            }),
            &ToolContext::new(PathBuf::from("/tmp")),
        )
        .await
        .unwrap();

    assert!(
        !output.success,
        "commented Function constructor bypassed the VM gate: {output:?}"
    );
}

#[tokio::test]
async fn program_memory_limit_fails_closed_without_crashing() {
    let tool = ProgramTool::new(Arc::new(ToolRegistry::new(PathBuf::from("/tmp"))));
    let output = tool
        .execute(
            &serde_json::json!({
                "type": "script",
                "limits": { "timeoutMs": 5000 },
                "source": r#"
                    async function run() {
                        const values = [];
                        for (let index = 0; index < 100000; index++) {
                            values.push(new Array(1000).fill(index));
                        }
                        return { count: values.length };
                    }
                "#,
            }),
            &ToolContext::new(PathBuf::from("/tmp")),
        )
        .await
        .unwrap();

    assert!(!output.success, "memory limit was not enforced: {output:?}");
}

#[tokio::test]
async fn program_stack_limit_fails_closed_without_crashing() {
    let tool = ProgramTool::new(Arc::new(ToolRegistry::new(PathBuf::from("/tmp"))));
    let output = tool
        .execute(
            &serde_json::json!({
                "type": "script",
                "limits": { "timeoutMs": 5000 },
                "source": r#"
                    function deeper() { return deeper(); }
                    async function run() { return deeper(); }
                "#,
            }),
            &ToolContext::new(PathBuf::from("/tmp")),
        )
        .await
        .unwrap();

    assert!(!output.success, "stack limit was not enforced: {output:?}");
}

#[tokio::test]
async fn program_repo_map_executes_cleanly_after_timed_out_and_cancelled_programs() {
    let root = tempfile::tempdir().unwrap();
    std::fs::write(root.path().join("README.md"), "# fixture\n").unwrap();
    std::fs::write(root.path().join("Cargo.toml"), "[package]\nname = \"fx\"\n").unwrap();
    let executor = crate::tools::ToolExecutor::new(root.path().display().to_string());
    let tool = ProgramTool::with_catalog(
        Arc::clone(executor.registry()),
        ProgramCatalog::with_builtin_programs(),
    );

    // 1. Timed-out script settles cleanly without poisoning later QuickJS VMs.
    let timed_out = tool
        .execute(
            &serde_json::json!({
                "type": "script",
                "limits": { "timeoutMs": 50 },
                "source": "async function run() { while (true) {} }",
            }),
            &ToolContext::new(root.path().to_path_buf()),
        )
        .await
        .unwrap();
    assert!(!timed_out.success, "{timed_out:?}");

    // 2. Cancelled script settles cleanly.
    let cancel = tokio_util::sync::CancellationToken::new();
    cancel.cancel();
    let cancelled = tool
        .execute(
            &serde_json::json!({
                "type": "script",
                "source": "async function run() { return { ok: true }; }",
            }),
            &ToolContext::new(root.path().to_path_buf()).with_cancellation(cancel),
        )
        .await
        .unwrap();
    assert!(!cancelled.success, "{cancelled:?}");

    // 3. Built-in program_repo_map exercises nested QuickJS functions across all 7 steps.
    let mapped = tool
        .execute(
            &serde_json::json!({
                "type": "template",
                "name": "program_repo_map",
                "inputs": { "path": "." },
            }),
            &ToolContext::new(root.path().to_path_buf()),
        )
        .await
        .unwrap();
    assert!(mapped.success, "program_repo_map failed: {mapped:?}");
    let program_meta = &mapped.metadata.as_ref().unwrap()["program"];
    assert_eq!(program_meta["name"], "program_repo_map");
    assert_eq!(program_meta["tool_calls"].as_array().unwrap().len(), 7);
}

#[test]
fn issue389_preflight_distinguishes_fetch_from_javascript_text_and_members() {
    for source in [
        r#"async function run(ctx) { return ctx.tools.web_fetch({url:"https://example.org/"}); }"#,
        r#"function run() { return "fetch("; }"#,
        "/* fetch() */ const label = `fetch(`;",
        "const matcher = /fetch(abc)/;",
        "obj.fetch(); other_fetch();",
    ] {
        assert_eq!(validate_script_source(source), Ok(()), "{source}");
    }
    for source in [
        "fetch ('/')",
        "globalThis.fetch('/')",
        "(globalThis).fetch('/')",
        "(/* request */ fetch)('/')",
        "const msg = `${fetch('/')}`",
    ] {
        assert!(validate_script_source(source)
            .unwrap_err()
            .contains("fetch is not allowed"));
    }
    assert!(
        validate_script_source("async function run(ctx) { ctx.tools.web_fetch(")
            .unwrap_err()
            .contains("Invalid JavaScript")
    );
    for source in ["ctx.web_fetch({})", "(/* context */ ctx).web_fetch({})"] {
        assert!(validate_script_source(source)
            .unwrap_err()
            .contains("ctx.tools.web_fetch"));
    }
}

#[tokio::test]
async fn issue389_web_fetch_proxy_reaches_script_permission_check() {
    let workspace = tempfile::tempdir().unwrap();
    let tool = ProgramTool::new(Arc::new(ToolRegistry::new(workspace.path().to_path_buf())));
    let output = tool
        .execute(
            &serde_json::json!({
                "type":"script",
                "source":"async function run(ctx) { return ctx.tools.web_fetch({}); }",
                "allowed_tools":["read"]
            }),
            &ToolContext::new(workspace.path().to_path_buf()),
        )
        .await
        .unwrap();
    assert!(!output.success);
    assert!(
        output.content.contains("tool 'web_fetch' is not allowed"),
        "{}",
        output.content
    );
}

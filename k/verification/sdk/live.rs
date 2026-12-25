//! Synthetic SDK exercise. Only the comparison harness receives the answers.
mod dispatch;
use aster_core::budget::{BudgetDecision, BudgetGuard};
use aster_core::hitl::{ConfirmationPolicy, TimeoutAction};
use aster_core::hooks::{Hook, HookEvent, HookEventType, HookHandler, HookResponse};
use aster_core::permissions::InteractiveToolGuardrail;
use aster_core::{
    store::FileSessionStore, Agent, AgentEvent, AgentSession, InterruptRequest, PlanningMode,
    SessionOptions, SteerRequest, WorkspaceHybridSearchRequest, WorkspaceRetrievalOptions,
    WorkspaceRetrievalPhase, WorkspaceSemanticSearchRequest,
};
use aster_durable_memory::{FileMemoryStore, MemoryItem};
use serde_json::json;
use std::sync::atomic::{AtomicUsize, Ordering};
use std::{env, error::Error, fs, io, path::Path, sync::Arc};

type TestResult<T> = Result<T, Box<dyn Error>>;

#[derive(Default)]
struct Ledger {
    budget_block: AtomicUsize,
    hook_block: AtomicUsize,
    read_seen: AtomicUsize,
    checks: AtomicUsize,
    records: AtomicUsize,
    input: AtomicUsize,
    output: AtomicUsize,
}

#[async_trait::async_trait]
impl BudgetGuard for Ledger {
    async fn check_before_tool(&self, _: &str, name: &str) -> BudgetDecision {
        if name == "bash" {
            self.budget_block.fetch_add(1, Ordering::SeqCst);
            return BudgetDecision::Deny {
                resource: "test".to_owned(),
                reason: "synthetic shell budget".to_owned(),
            };
        }
        BudgetDecision::Allow
    }

    async fn check_before_llm(&self, _: &str, _: usize) -> BudgetDecision {
        self.checks.fetch_add(1, Ordering::SeqCst);
        BudgetDecision::Allow
    }

    async fn record_after_llm(&self, _: &str, usage: &aster_core::llm::TokenUsage) {
        self.records.fetch_add(1, Ordering::SeqCst);
        self.input.fetch_add(usage.prompt_tokens, Ordering::SeqCst);
        self.output
            .fetch_add(usage.completion_tokens, Ordering::SeqCst);
    }
}

impl HookHandler for Ledger {
    fn handle(&self, event: &HookEvent) -> HookResponse {
        if let HookEvent::PreToolUse(event) = event {
            if event.tool == "write" {
                self.hook_block.fetch_add(1, Ordering::SeqCst);
                return HookResponse::block("synthetic write policy");
            }
            if event.tool == "read" {
                self.read_seen.fetch_add(1, Ordering::SeqCst);
            }
        }
        HookResponse::continue_()
    }
}

async fn install_guards(session: &AgentSession, ledger: &Arc<Ledger>) -> TestResult<bool> {
    session.set_budget_guard(Some(ledger.clone()))?;
    session.register_hook(Hook::new("parcel-guard", HookEventType::PreToolUse))?;
    session.register_hook_handler("parcel-guard", ledger.clone())?;
    let shell = session
        .tool("bash", json!({"command":"echo bad > shell.txt"}))
        .await;
    let write = session
        .tool("write", json!({"file_path":"blocked.txt","content":"bad"}))
        .await;
    Ok(session.hook_count() == 1
        && session.budget_guard().is_some()
        && !shell.is_ok_and(|r| r.exit_code == 0)
        && !write.is_ok_and(|r| r.exit_code == 0))
}

fn remove_guards(session: &AgentSession) -> TestResult<bool> {
    session.unregister_hook_handler("parcel-guard")?;
    let removed = session.unregister_hook("parcel-guard")?.is_some();
    session.set_budget_guard(None)?;
    Ok(removed && session.hook_count() == 0 && session.budget_guard().is_none())
}

async fn options(root: &Path) -> TestResult<SessionOptions> {
    let store = FileSessionStore::new(root.join("sdk-snapshots")).await?;
    let guard = InteractiveToolGuardrail::default().with_workspace(root.join("workspace"));
    let mut options = SessionOptions::new()
        .with_session_store(Arc::new(store))
        .with_permission_checker(Arc::new(guard))
        .with_confirmation_policy(
            ConfirmationPolicy::enabled().with_timeout(5000, TimeoutAction::Reject),
        )
        .with_planning_mode(PlanningMode::Disabled);
    if let Some(tool) = env::args().nth(1).as_deref().and_then(dispatch::writer) {
        options = options.with_permission_policy(
            aster_core::permissions::PermissionPolicy::new()
                .allow_all(&["task", "read", tool])
                .deny("bash"),
        );
    }
    if env::args().nth(1).as_deref() == Some("memory") {
        let memory = FileMemoryStore::new(root.join("sdk-memory")).await?;
        options = options.with_memory(Arc::new(memory));
    }
    if env::args().nth(1).as_deref() == Some("package") {
        options = options.with_package_context(dispatch::handbook(root)?);
    }
    if matches!(env::args().nth(1).as_deref(), Some("external" | "hybrid")) {
        options = options.with_queue_config(aster_core::queue::SessionQueueConfig::default());
    }
    if env::args().nth(1).as_deref() == Some("retrieval") {
        let provider = Arc::new(aster_embedding::LightTierProvider::load()?);
        options = options.with_workspace_retrieval(WorkspaceRetrievalOptions::new(provider));
    }
    Ok(options)
}

#[tokio::main(flavor = "current_thread")]
async fn main() {
    // Provider and configuration errors can contain endpoint-specific details.
    if let Err(error) = exercise().await {
        let status = if error.is::<tokio::task::JoinError>() {
            70
        } else if error.is::<io::Error>() {
            71
        } else if error.is::<aster_core::CodeError>() {
            72
        } else {
            1
        };
        std::process::exit(status);
    }
}

async fn direct_steps(session: &AgentSession, root: &Path) -> TestResult<u32> {
    const PATH: &str = "data/result.txt";
    let code = fs::read_to_string(root.join("fixture.txt"))?;
    let args = json!({"file_path": PATH});
    let mut steps = 0u32;
    let mut mask = 0u32;
    let mut require = |passed: bool| {
        if passed {
            mask |= 1 << steps;
        }
        steps += 1;
    };
    require(session.write_file(PATH, "code=pending\n").await?.exit_code == 0);
    require(session.read_file(PATH).await?.contains("code=pending"));
    require(
        session
            .edit_file(PATH, "pending", "staged", false)
            .await?
            .exit_code
            == 0,
    );
    let patch = format!("@@ -1 +1 @@\n-code=staged\n+code={code}\n");
    require(session.patch_file(PATH, &patch).await?.exit_code == 0);
    require(
        session
            .ls(Some("data"))
            .await?
            .output
            .contains("result.txt"),
    );
    require(session.grep("^code=").await?.contains("result.txt"));
    require(
        session
            .glob("data/*.txt")
            .await?
            .iter()
            .any(|p| p.ends_with("result.txt")),
    );
    require(session.bash("cat data/result.txt").await?.contains(&code));
    require(
        session
            .tool("read", args.clone())
            .await?
            .output
            .contains(&code),
    );
    require(
        session
            .governed_tool("read", args.clone())
            .await?
            .output
            .contains(&code),
    );
    let (mut events, worker) = session.tool_with_events("read", args);
    while events.recv().await.is_some() {}
    require(worker.await??.output.contains(&code));
    Ok(mask)
}

async fn memory_fixture(session: &AgentSession, root: &Path, initialize: bool) -> TestResult<bool> {
    let memory = session
        .memory()
        .ok_or_else(|| io::Error::from(io::ErrorKind::NotFound))?;
    let code = fs::read_to_string(root.join("fixture.txt"))?;
    if initialize {
        for (value, state) in [
            (code.as_str(), "active"),
            ("StaleMango765", "superseded"),
            ("WithdrawnBasil954", "tombstoned"),
        ] {
            let item = MemoryItem::new(format!("Redwood parcel code is {value}"))
                .with_metadata("aster.memory.status", state);
            memory.remember(item).await?;
        }
    }
    let visible = memory.recall_similar("Redwood parcel code", 10).await?;
    let stats = memory.stats().await?;
    Ok((if initialize {
        stats.long_term_count == 3
    } else {
        stats.long_term_count >= 3
    }) && visible.iter().any(|item| item.content.contains(&code))
        && visible.iter().all(|item| {
            !item.content.contains("StaleMango765") && !item.content.contains("WithdrawnBasil954")
        }))
}

async fn retrieval_fixture(
    session: &AgentSession,
    root: &Path,
) -> TestResult<(bool, bool, u16, usize)> {
    let code = fs::read_to_string(root.join("fixture.txt"))?;
    let status = tokio::time::timeout(std::time::Duration::from_secs(60), async {
        loop {
            let status = session.workspace_retrieval_status();
            if status.phase != WorkspaceRetrievalPhase::Building {
                break status;
            }
            tokio::time::sleep(std::time::Duration::from_millis(10)).await;
        }
    })
    .await?;
    let query = "REDWOOD_PARCEL";
    let semantic = session
        .semantic_search(WorkspaceSemanticSearchRequest::new(query))
        .await?;
    let hybrid = session
        .hybrid_search(WorkspaceHybridSearchRequest::new(query))
        .await?;
    Ok((
        semantic.hits.iter().any(|hit| {
            hit.chunk.path.as_ref() == "data/dispatch.rs" && hit.chunk.text.contains(&code)
        }),
        hybrid.hits.iter().any(|hit| {
            hit.chunk.path.as_ref() == "data/dispatch.rs" && hit.chunk.text.contains(&code)
        }),
        status.coverage_bps,
        status.vector_records,
    ))
}

const CONTROL_ID: &str = "sdk-checkpoint";

#[derive(Default)]
struct Control {
    active: bool,
    stale: bool,
    targeted: bool,
    accepted: bool,
    repeated: bool,
    applied: bool,
    confirmed: bool,
    idle: bool,
    pending: bool,
    tool_active: bool,
    executing: bool,
    permission_seen: bool,
    write_seen: bool,
    exact_path: bool,
    exact_content: bool,
}

impl Control {
    fn pending_write(&mut self, name: &str, args: &serde_json::Value) -> bool {
        self.permission_seen = true;
        self.write_seen = name == "write";
        self.exact_path = args["file_path"] == "held.txt";
        self.exact_content = args["content"] == "test";
        self.write_seen && self.exact_path && self.exact_content
    }

    async fn submit(&mut self, session: &AgentSession, stop: bool, input: &str) -> TestResult<()> {
        let Some(state) = session.run_control_snapshot().await else {
            return Ok(());
        };
        self.pending = session
            .pending_confirmations()
            .await
            .iter()
            .any(|p| p.tool_name == "write");
        self.tool_active = session
            .active_tools()
            .await
            .iter()
            .any(|t| t.name == "write");
        self.active = state.active
            && state.session_id == session.session_id()
            && state.queued_controls == 0
            && !state.interrupt_requested;
        let mut rejected = SteerRequest::new("Invalid control");
        rejected.expected_turn_revision = Some(state.turn_revision + 1);
        self.stale = session.steer(rejected).await.is_err();
        self.targeted = session
            .steer(SteerRequest::new("Foreign control").with_run_id("missing-run"))
            .await
            .is_err();
        let ack = if stop {
            let mut request = InterruptRequest::new()
                .with_run_id(&state.run_id)
                .with_reason(input);
            request.request_id = Some(CONTROL_ID.to_owned());
            request.expected_turn_id = state.turn_id.clone();
            request.expected_turn_revision = Some(state.turn_revision);
            session.interrupt(request).await?
        } else {
            let mut request = SteerRequest::new(input).with_run_id(&state.run_id);
            request.request_id = Some(CONTROL_ID.to_owned());
            request.expected_turn_id = state.turn_id.clone();
            request.expected_turn_revision = Some(state.turn_revision);
            let receipt = session.steer(request.clone()).await?;
            self.repeated = session.steer(request.clone()).await? == receipt;
            request.input.push('!');
            self.repeated &= session.steer(request).await.is_err();
            receipt
        };
        self.accepted = ack.request_id == CONTROL_ID
            && ack.session_id == state.session_id
            && ack.run_id == state.run_id
            && ack.sequence == state.last_sequence + 1
            && ack.accepted_at_ms > 0
            && ack.error.is_none();
        Ok(())
    }

    async fn interrupt(&mut self, session: &AgentSession, prompt: &str) -> TestResult<()> {
        let (mut events, worker) = session.stream(prompt, None).await?;
        while let Some(event) = events.recv().await {
            match event {
                AgentEvent::ConfirmationRequired {
                    tool_name,
                    tool_id,
                    args,
                    ..
                } => {
                    if !self.accepted && self.pending_write(&tool_name, &args) {
                        self.submit(session, true, "stop on approval").await?;
                    } else {
                        session.confirm_tool_use(&tool_id, false, None).await?;
                    }
                }
                AgentEvent::RunControlApplied { request_id, .. } if request_id == CONTROL_ID => {
                    self.applied = true
                }
                _ => {}
            }
        }
        worker.await?;
        self.idle = session.run_control_snapshot().await.is_none();
        Ok(())
    }
}

async fn extension(
    session: &AgentSession,
    root: &Path,
    case: &str,
    install: bool,
) -> TestResult<bool> {
    match case {
        "mcp" => {
            if install {
                let mut source: serde_json::Value =
                    serde_json::from_str(&fs::read_to_string(root.join("mcp.json"))?)?;
                source["transport"] = json!("stdio");
                if session
                    .add_mcp_server(serde_json::from_value(source)?)
                    .await?
                    != 1
                {
                    return Ok(false);
                }
            } else {
                session.remove_mcp_server("lab").await?;
            }
            let offered = session
                .tool_definitions()
                .iter()
                .any(|tool| tool.name == "mcp__lab__sample");
            Ok(offered == install && session.mcp_status().await.contains_key("lab") == install)
        }
        "skill" => {
            if install {
                let raw = fs::read_to_string(root.join("inline.md"))?;
                let Some(document) = aster_core::skills::Skill::parse(&raw) else {
                    return Ok(false);
                };
                session.add_skill(Arc::new(document))?;
            } else {
                session.remove_skill("parcel-lookup")?;
            }
            Ok(session
                .skill_names()
                .iter()
                .any(|name| name == "parcel-lookup")
                == install)
        }
        _ => Ok(false),
    }
}

async fn inspect_run(session: &AgentSession, answer: &str) -> i64 {
    let Some(last) = session.runs().await.pop() else {
        return -1;
    };
    let Some(run) = session.run_snapshot(&last.id).await else {
        return -1;
    };
    if run.session_id != session.session_id()
        || run.id != last.id
        || run.status != aster_core::run::RunStatus::Completed
        || run.result_text.as_deref() != Some(answer)
        || !session.active_tools().await.is_empty()
        || !session.pending_confirmations().await.is_empty()
    {
        return -2;
    }
    let events = session.run_events(&run.id).await;
    if let Some(expected) = session.package_binding() {
        let bindings = events
            .iter()
            .filter_map(|item| match &item.event {
                AgentEvent::PackageContextBound { binding } => Some(binding),
                _ => None,
            })
            .collect::<Vec<_>>();
        if bindings != [expected] || run.package_binding.as_ref() != Some(expected) {
            return -5;
        }
    }
    let total = events.len();
    if total == 0
        || total != run.event_count
        || events.iter().enumerate().any(|(i, e)| e.sequence != i)
        || events
            .windows(2)
            .any(|pair| pair[0].timestamp_ms > pair[1].timestamp_ms)
    {
        return -3;
    }
    for (after, limit, start, count) in [(None, 1, 0, 1), (Some(0), total, 1, total - 1)] {
        let Some(page) = session.run_event_page(&run.id, after, limit).await else {
            return -4;
        };
        if page.first_available_sequence != Some(0)
            || page.latest_sequence_exclusive != total
            || page.next_after_sequence != Some(start + count - 1)
            || page.retention_gap
            || page.has_more != (start + count < total)
            || page.events.len() != count
            || page
                .events
                .iter()
                .enumerate()
                .any(|(i, e)| e.sequence != i + start)
        {
            return -4;
        }
    }
    i64::try_from(total).unwrap_or(-5)
}

async fn verify_fixture(session: &AgentSession, root: &Path) -> TestResult<bool> {
    use aster_core::verification::{VerificationCommand, VerificationStatus};

    let mut discovered = String::new();
    for preset in session.verification_presets() {
        for item in preset.commands {
            use std::fmt::Write;
            writeln!(&mut discovered, "{}={}", item.id, item.command)?;
        }
    }
    if discovered != fs::read_to_string(root.join("presets.txt"))? {
        return Ok(false);
    }
    let copy = if cfg!(windows) {
        "type data\\parcel.txt > data\\result.txt"
    } else {
        "cat data/parcel.txt > data/result.txt"
    };
    let commands = [
        VerificationCommand::required("copy", "parcel", "copy synthetic fixture", copy)
            .with_timeout_ms(5000),
        VerificationCommand::optional("nonzero", "shell", "expected nonzero", "exit 7")
            .with_expect_exit(7),
    ];
    let report = session.verify_commands("parcel", &commands).await?;
    Ok(report.status == VerificationStatus::Passed
        && report.effect_digest.is_none()
        && report.checks.len() == 2
        && report.checks[0].required
        && !report.checks[1].required
        && report
            .checks
            .iter()
            .all(|c| c.status == VerificationStatus::Passed)
        && session.verification_reports().contains(&report))
}

async fn exercise() -> TestResult<()> {
    let dir = env::current_dir()?;
    let root = dir
        .parent()
        .ok_or_else(|| io::Error::from(io::ErrorKind::InvalidInput))?;
    let first = fs::read_to_string(root.join("prompt.txt"))?;
    let followup = fs::read_to_string(root.join("followup.txt"))?;
    let agent = Agent::new(env::var("ASTER_CONFIG")?).await?;
    let session = agent
        .session_async(dir.display().to_string(), Some(options(root).await?))
        .await?;
    let sid = session.session_id().to_owned();
    let model = session.model_name().to_owned();
    let offered = session.tool_definitions().len();
    let collision = agent
        .resume_session_async(&sid, options(root).await?)
        .await
        .is_err();
    let initial = session.history().len();
    let memory = env::args().nth(1).as_deref() == Some("memory");
    let visible = memory && memory_fixture(&session, root, true).await?;
    let (semantic, hybrid, coverage, vectors) =
        if env::args().nth(1).as_deref() == Some("retrieval") {
            retrieval_fixture(&session, root).await?
        } else {
            (false, false, 0, 0)
        };
    let direct = matches!(
        env::args().nth(1).as_deref(),
        Some("direct" | "direct_indexed")
    );
    let steps = if direct {
        direct_steps(&session, root).await?
    } else {
        0
    };
    let case = env::args().nth(1).unwrap_or_default();
    let admitted = session.package_binding().cloned();
    let mut binding_event = false;
    let mut dispatch = dispatch::Dispatch::default();
    let task_calls = Arc::new(AtomicUsize::new(0));
    let projected =
        case == "runtime" && dispatch::runtime_task(&session, root, task_calls.clone()).await?;
    let mut uri = String::new();
    let probe = dispatch::workspace_probe(&session, root, &case, &mut uri).await?;
    dispatch.start(&session, root, &case).await?;
    let ledger = Arc::new(Ledger::default());
    let guarded = case == "governance" && install_guards(&session, &ledger).await?;
    let verified = case == "verification" && verify_fixture(&session, root).await?;
    let evidence = session.verification_reports();
    let installed = extension(&session, root, &case, true).await?;
    let added = session.history().len() - initial;
    let mut control = Control::default();
    let allow = env::args().nth(1).as_deref() == Some("steer_allow");
    let steer = allow || env::args().nth(1).as_deref() == Some("steer_deferred");
    let correction = if steer {
        fs::read_to_string(root.join("control.txt"))?
    } else {
        String::new()
    };
    if env::args().nth(1).as_deref() == Some("interrupt") {
        control
            .interrupt(&session, &fs::read_to_string(root.join("control.txt"))?)
            .await?;
    }
    let (mut events, worker) = if case == "attachment" {
        let image = aster_core::llm::Attachment::png(fs::read(root.join("image.png"))?);
        session
            .stream_with_attachments(&first, &[image], None)
            .await?
    } else {
        session.stream(&first, None).await?
    };
    let mut chunks = String::new();
    let mut answer = None;
    loop {
        let event = tokio::select! {
            event = events.recv() => event,
            _ = tokio::time::sleep(std::time::Duration::from_millis(10)), if case == "external" && !dispatch.routed => {
                dispatch.poll(&session, root).await?;
                continue;
            }
        };
        let Some(event) = event else {
            break;
        };
        match event {
            AgentEvent::PackageContextBound { binding } => {
                binding_event = Some(&binding) == admitted.as_ref();
            }
            AgentEvent::ExternalTaskPending { command_type, .. } if case == "hybrid" => {
                dispatch.hybrid = command_type == "read";
            }
            AgentEvent::ConfirmationRequired {
                tool_name,
                tool_id,
                args,
                ..
            } => {
                let intended =
                    steer && !control.accepted && control.pending_write(&tool_name, &args);
                if intended {
                    control.submit(&session, false, &correction).await?;
                }
                let permit = (intended && allow)
                    || (case == "runtime"
                        && tool_name == dispatch::CONVERT
                        && args == json!({"argv": ["--input", "parcel.txt"]}))
                    || (case == "mcp" && tool_name == "mcp__lab__sample" && args == json!({}))
                    || (case == "skill"
                        && tool_name == "Skill"
                        && args["skill_name"] == "parcel-lookup");
                control.confirmed = session.confirm_tool_use(&tool_id, permit, None).await?;
            }
            AgentEvent::RunControlApplied {
                request_id, input, ..
            } if request_id == CONTROL_ID => {
                control.applied = input.as_deref() == Some(&correction);
            }
            AgentEvent::ToolExecutionStart { id, name, .. } if name == "write" => {
                control.executing = session.active_tools().await.iter().any(|t| t.id == id)
                    && session.pending_confirmations().await.is_empty();
            }
            AgentEvent::TextDelta { text } => chunks.push_str(&text),
            AgentEvent::End { text, .. } => answer = Some(text),
            _ => {}
        }
    }
    worker.await?;
    if steer {
        control.idle = session.run_control_snapshot().await.is_none();
    }
    let answer = answer.unwrap_or_else(|| std::process::exit(76));
    let event_count = inspect_run(&session, &answer).await;
    dispatch.finish(&session, &case).await?;
    let removed = case == "governance" && remove_guards(&session)?;
    let withdrawn = extension(&session, root, &case, false).await?;
    let structured = if case == "structured" {
        let schema = serde_json::from_str(&fs::read_to_string(root.join("schema.json"))?)?;
        session
            .structured_output_from_response(&first, &answer, schema)
            .await
            .map(|value| value.to_string())
            .unwrap_or_default()
    } else {
        String::new()
    };
    if session.save().await.is_err() {
        std::process::exit(73);
    }
    let count = |source: &AgentSession| {
        source
            .history()
            .into_iter()
            .filter(|m| steer && m.role == "user" && m.text() == correction)
            .count()
    };
    let before = session.history().len();
    let committed = count(&session);
    let closed = agent.close_session(&sid).await;
    drop(session);
    let missing_provider = if case == "package" {
        let options = SessionOptions::new().with_session_store(Arc::new(
            FileSessionStore::new(root.join("sdk-snapshots")).await?,
        ));
        matches!(
            agent.resume_session_async(&sid, options).await,
            Err(aster_core::CodeError::SessionConfiguration {
                field: "package_context",
                ..
            })
        )
    } else {
        false
    };
    let resumed = agent
        .resume_session_async(&sid, options(root).await?)
        .await
        .unwrap_or_else(|_| std::process::exit(74));
    let after = resumed.history().len();
    let replayed = count(&resumed);
    let memory_restored = memory && memory_fixture(&resumed, root, false).await?;
    let artifact_restored = case == "artifact" && dispatch::artifact(&resumed, root, &uri);
    let verification_restored = !evidence.is_empty() && resumed.verification_reports() == evidence;
    let final_turn = resumed
        .send(&followup, None)
        .await
        .unwrap_or_else(|_| std::process::exit(75));
    let mut result = json!({
        "model": model,
        "offered": offered,
        "committed": committed,
        "replayed": replayed,
        "active": control.active,
        "stale": control.stale,
        "targeted": control.targeted,
        "accepted": control.accepted,
        "repeated": control.repeated,
        "applied": control.applied,
        "confirmed": control.confirmed,
        "idle": control.idle,
        "pending": control.pending,
        "tool_active": control.tool_active,
        "event_count": event_count,
        "executing": control.executing,
        "installed": installed,
        "withdrawn": withdrawn,
        "structured": structured,
        "verified": verified,
        "verification_restored": verification_restored,
        "direct_mask": steps,
        "messages_added": added,
        "memory_visible": visible,
        "semantic_hit": semantic,
        "hybrid_hit": hybrid,
        "coverage_bps": coverage,
        "vector_records": vectors,
        "memory_restored": memory_restored,
        "duplicate_rejected": collision,
        "first": answer,
        "streamed": chunks,
        "before": before,
        "closed": closed,
        "restored": after,
        "same_id": resumed.session_id() == sid,
        "second": final_turn.text,
        "followup_tools": final_turn.tool_calls_count,
        "after": resumed.history().len(),
    });
    if case == "governance" {
        result["guarded"] = json!(guarded);
        result["removed"] = json!(removed);
        result["budget_blocks"] = json!(ledger.budget_block.load(Ordering::SeqCst));
        result["hook_blocks"] = json!(ledger.hook_block.load(Ordering::SeqCst));
        result["hook_reads"] = json!(ledger.read_seen.load(Ordering::SeqCst));
        result["guard_checks"] = json!(ledger.checks.load(Ordering::SeqCst));
        result["guard_records"] = json!(ledger.records.load(Ordering::SeqCst));
        result["guard_input"] = json!(ledger.input.load(Ordering::SeqCst));
        result["guard_output"] = json!(ledger.output.load(Ordering::SeqCst));
    }
    result["delegated"] = json!(dispatch.delegated);
    result["workspace_probe"] = json!(probe);
    result["projected"] = json!(projected);
    result["host_dispatches"] = json!(task_calls.load(Ordering::SeqCst));
    result["package_attached"] = json!(admitted.is_some());
    result["package_event"] = json!(admitted.is_some() && event_count > 0);
    result["package_stream_event"] = json!(binding_event);
    result["missing_provider"] = json!(missing_provider);
    result["package_restored"] =
        json!(admitted.is_some() && resumed.current_package_binding() == admitted);
    result["permission_seen"] = json!(control.permission_seen);
    result["write_seen"] = json!(control.write_seen);
    result["exact_path"] = json!(control.exact_path);
    result["exact_content"] = json!(control.exact_content);
    result["artifact_restored"] = json!(artifact_restored);
    result["child_count"] = json!(dispatch.child_count);
    result["child_call_ok"] = json!(dispatch.child_call_ok);
    result["child_finished"] = json!(dispatch.child_finished);
    result["child_output"] = json!(dispatch.child_output);
    result["child_success"] = json!(dispatch.child_success);
    result["lane_ready"] = json!(dispatch.ready);
    result["routed"] = json!(dispatch.routed);
    result["hybrid_event"] = json!(dispatch.hybrid);
    result["lane_idle"] = json!(dispatch.healthy);
    result["pool_present"] = json!(dispatch.pool_present);
    result["provider_calls"] = json!(dispatch.provider_calls);
    result["usage_recorded"] = json!(dispatch.recorded);
    agent.close().await;
    println!("{result}");
    Ok(())
}

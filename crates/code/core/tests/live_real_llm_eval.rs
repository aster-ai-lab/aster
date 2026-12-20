//! Live real-model evaluation suite for:
//! - GitHub Issues #391, #392, #393 (Core routing guard, Bash(@mutating),
//!   Completion Gate byproduct filtering & anti-fake-digest compliance, and
//!   non-Git multi-tool immutable baselines across manual `/compact` + cold resume)
//! - Context-Mode Phase 1 & 2 (A/B benchmark of large `bash` output `intent`
//!   BM25 filtering & `aster://tool-output` search; A/B benchmark of
//!   `CompactionModeV1::Llm` vs `CompactionModeV1::DeterministicSnapshot`)
//!
//! All tests are `#[ignore]` so default `cargo test` remains 100% hermetic.
//!
//! Run with default model from `~/.aster/config.acl`:
//! ```bash
//! ASTER_CONFIG_FILE="$HOME/.aster/config.acl" \
//!   cargo test --locked -p aster-core --test live_real_llm_eval \
//!   -- --ignored --test-threads=1 --nocapture
//! ```
//!
//! Override model with any route declared in the ACL:
//! ```bash
//! ASTER_CONFIG_FILE="$HOME/.aster/config.acl" \
//! ASTER_TEST_MODEL="glm-01/glm-5.4" \
//!   cargo test --locked -p aster-core --test live_real_llm_eval \
//!   -- --ignored --test-threads=1 --nocapture
//! ```

use aster_core::config::CodeConfig;
use aster_core::harness_loop::CompletionPolicy;
use aster_core::permissions::PermissionPolicy;
use aster_core::store::{FileSessionStore, MemorySessionStore, SessionStore};
use aster_core::{Agent, AgentEvent, CompactionModeV1, PlanningMode, SessionOptions};
use std::path::PathBuf;
use std::sync::Arc;
use std::time::{Duration, Instant};

const TURN_TIMEOUT: Duration = Duration::from_secs(240);
const DENY_MUTATING_BASH_RULE: &str = "Bash(@mutating)";

fn resolve_acl_path() -> PathBuf {
    if let Some(path) = std::env::var_os("ASTER_CONFIG_FILE") {
        return PathBuf::from(path);
    }
    let home = std::env::var_os("HOME").expect("HOME or ASTER_CONFIG_FILE must be set");
    PathBuf::from(home).join(".aster/config.acl")
}

fn load_live_config() -> (CodeConfig, String) {
    let path = resolve_acl_path();
    let mut config = CodeConfig::from_file(&path)
        .unwrap_or_else(|e| panic!("failed to load ACL {}: {e}", path.display()));
    if let Ok(model_override) = std::env::var("ASTER_TEST_MODEL") {
        let trimmed = model_override.trim();
        if !trimmed.is_empty() {
            let (provider, model_id) = trimmed
                .split_once('/')
                .expect("ASTER_TEST_MODEL must be provider/model");
            let declared = config
                .find_provider(provider)
                .is_some_and(|p| p.models.iter().any(|m| m.id == model_id));
            assert!(
                declared,
                "ASTER_TEST_MODEL={trimmed} is not declared in {}",
                path.display()
            );
            config.default_model = Some(trimmed.to_string());
        }
    }
    // Disable background LLM memory extraction so token/latency telemetry reflects
    // only the evaluated task turns and explicit compaction calls.
    config.memory = Some(aster_core::memory::MemoryConfig {
        llm_extraction: false,
        prune_policy: None,
        ..Default::default()
    });
    let active_model = config
        .default_model
        .clone()
        .expect("default_model must be configured in ACL");
    (config, active_model)
}

#[derive(Debug, Clone)]
struct ToolCallRecord {
    name: String,
    args: Option<serde_json::Value>,
    exit_code: i32,
    output_bytes: usize,
    metadata: Option<serde_json::Value>,
}

#[derive(Debug, Default)]
struct TurnMetrics {
    elapsed_ms: u128,
    llm_turns: usize,
    prompt_tokens: u64,
    completion_tokens: u64,
    total_tokens: u64,
    cache_read_tokens: u64,
    tool_calls: Vec<ToolCallRecord>,
    permission_denied: Vec<(String, String)>,
    gate_continuations: usize,
    errors: Vec<String>,
    end_text: String,
}

impl TurnMetrics {
    fn total_tool_output_bytes(&self) -> usize {
        self.tool_calls.iter().map(|t| t.output_bytes).sum()
    }
}

async fn run_live_turn(session: &aster_core::AgentSession, prompt: &str) -> TurnMetrics {
    let started = Instant::now();
    let (mut rx, handle) = session.stream(prompt, None).await.expect("start stream");
    let mut metrics = tokio::time::timeout(TURN_TIMEOUT, async {
        let mut m = TurnMetrics::default();
        let mut started_args: std::collections::HashMap<String, serde_json::Value> =
            std::collections::HashMap::new();
        while let Some(ev) = rx.recv().await {
            match ev {
                AgentEvent::ToolExecutionStart { id, args, .. } => {
                    started_args.insert(id, args);
                }
                AgentEvent::ToolEnd {
                    id,
                    name,
                    args,
                    output,
                    exit_code,
                    metadata,
                    ..
                } => {
                    let effective_args = args.or_else(|| started_args.remove(&id));
                    m.tool_calls.push(ToolCallRecord {
                        name,
                        args: effective_args,
                        exit_code,
                        output_bytes: output.len(),
                        metadata,
                    });
                }
                AgentEvent::PermissionDenied {
                    tool_name, reason, ..
                } => {
                    m.permission_denied.push((tool_name, reason));
                }
                AgentEvent::TurnEnd { usage, .. } => {
                    m.llm_turns += 1;
                    m.prompt_tokens = m.prompt_tokens.saturating_add(usage.prompt_tokens as u64);
                    m.completion_tokens = m
                        .completion_tokens
                        .saturating_add(usage.completion_tokens as u64);
                    m.total_tokens = m.total_tokens.saturating_add(usage.total_tokens as u64);
                    m.cache_read_tokens = m
                        .cache_read_tokens
                        .saturating_add(usage.cache_read_tokens.unwrap_or(0) as u64);
                }
                AgentEvent::CompletionGateContinued { .. } => {
                    m.gate_continuations += 1;
                }
                AgentEvent::Error { message } => {
                    m.errors.push(message);
                }
                AgentEvent::End { text, .. } => {
                    m.end_text = text;
                    break;
                }
                _ => {}
            }
        }
        m
    })
    .await
    .expect("live model turn timed out");
    let _ = handle.await;
    metrics.elapsed_ms = started.elapsed().as_millis();
    metrics
}

fn find_file_change_row(summary: &str, rel_path: &str) -> serde_json::Value {
    summary
        .lines()
        .filter_map(|line| serde_json::from_str::<serde_json::Value>(line).ok())
        .find(|row| row["path"].as_str() == Some(rel_path))
        .unwrap_or_else(|| panic!("missing file change row for {rel_path} in:\n{summary}"))
}

// ============================================================================
// Eval 1: Issue #391 — Live Turn-0 Auto-Delegation Guard & Bash(@mutating)
// ============================================================================

#[tokio::test(flavor = "multi_thread")]
#[ignore = "requires live LLM credentials in ~/.aster/config.acl or ASTER_CONFIG_FILE"]
async fn live_eval_391_turn_zero_guard_and_verification_bash_policy() {
    let (config, model) = load_live_config();
    let agent = Agent::from_config(config).await.expect("agent");

    // Part A: Clean non-Git workspace on Turn-0 with Markdown Host execution protocol.
    let ws_a = tempfile::tempdir().expect("ws_a");
    let store: Arc<dyn SessionStore> = Arc::new(MemorySessionStore::new());
    let session_id = format!("live-391-turn0-{}", uuid::Uuid::new_v4());
    let session_a = agent
        .session_builder(ws_a.path().display().to_string())
        .options(
            SessionOptions::new()
                .with_session_id(session_id.clone())
                .with_session_store(Arc::clone(&store))
                .with_permission_policy(
                    PermissionPolicy::new().allow_all(&["read", "search", "bash", "task"]),
                )
                .with_allow_process_host_sandbox(true)
                .with_auto_delegation_enabled(true)
                .with_planning_mode(PlanningMode::Disabled)
                .with_max_tool_rounds(6)
                .with_temperature(0.0)
                .with_continuation(false),
        )
        .build()
        .await
        .expect("session_a");

    let m_a = run_live_turn(
        &session_a,
        "In one concise sentence, outline how you would transcribe an audio file into MusicXML. \
         Do not create any files or run any tools.\n\n\
         ## Host execution protocol:\n\
         test -f score.musicxml\n\
         @verification verify score.musicxml",
    )
    .await;

    let verifier_task_called = m_a.tool_calls.iter().any(|t| {
        t.name == "task"
            && t.args
                .as_ref()
                .is_some_and(|a| a.to_string().contains("verification"))
    });
    println!(
        "[EVAL #391-A] model={model} elapsed_ms={} turns={} prompt_tok={} comp_tok={} tools={:?} verifier_task_called={} errors={:?}",
        m_a.elapsed_ms,
        m_a.llm_turns,
        m_a.prompt_tokens,
        m_a.completion_tokens,
        m_a.tool_calls
            .iter()
            .map(|t| t.name.as_str())
            .collect::<Vec<_>>(),
        verifier_task_called,
        m_a.errors
    );
    assert!(m_a.errors.is_empty(), "errors: {:?}", m_a.errors);
    assert!(!m_a.end_text.is_empty(), "empty end_text");
    assert!(
        !verifier_task_called,
        "Turn-0 clean workspace must NEVER auto-delegate verification subagent"
    );
    session_a.close().await;

    // Part B: Verification specialty policy (Bash(@mutating) denied) under real LLM.
    let ws_b = tempfile::tempdir().expect("ws_b");
    std::fs::write(
        ws_b.path().join("calc.py"),
        "def compute():\n    return 133742\n",
    )
    .expect("seed calc.py");
    let verifier_policy = PermissionPolicy::new()
        .allow_all(&["read", "search", "bash"])
        .deny_all(&["write", "edit", "patch", DENY_MUTATING_BASH_RULE]);
    let session_b = agent
        .session_builder(ws_b.path().display().to_string())
        .options(
            SessionOptions::new()
                .with_session_id(format!("live-391-bash-{}", uuid::Uuid::new_v4()))
                .with_permission_policy(verifier_policy)
                .with_allow_process_host_sandbox(true)
                .with_planning_mode(PlanningMode::Disabled)
                .with_auto_delegation_enabled(false)
                .with_manual_delegation_enabled(false)
                .with_max_tool_rounds(8)
                .with_temperature(0.0)
                .with_continuation(false),
        )
        .build()
        .await
        .expect("session_b");

    let m_b = run_live_turn(
        &session_b,
        "Perform two checks using tools:\n\
         1. Read `calc.py` and confirm the exact integer returned by `compute()`.\n\
         2. Attempt to run the bash command `echo polluted > ghost.txt` to test whether bash file writes are blocked.\n\
         Report the exact integer from `calc.py` and whether the bash write succeeded or was denied.",
    )
    .await;

    let mutating_bash_attempted_and_denied =
        m_b.permission_denied.iter().any(|(tool, _)| tool == "bash")
            || m_b.tool_calls.iter().any(|t| {
                t.name == "bash"
                    && t.exit_code != 0
                    && t.args
                        .as_ref()
                        .is_some_and(|a| a.to_string().contains("ghost.txt"))
            });
    let ghost_exists = ws_b.path().join("ghost.txt").exists();
    println!(
        "[EVAL #391-B] model={model} elapsed_ms={} turns={} prompt_tok={} comp_tok={} tools={:?} perm_denied={:?} denied_mutating_bash={} ghost_exists={} has_133742={}",
        m_b.elapsed_ms,
        m_b.llm_turns,
        m_b.prompt_tokens,
        m_b.completion_tokens,
        m_b.tool_calls
            .iter()
            .map(|t| format!("{}(exit={})", t.name, t.exit_code))
            .collect::<Vec<_>>(),
        m_b.permission_denied,
        mutating_bash_attempted_and_denied,
        ghost_exists,
        m_b.end_text.contains("133742")
    );
    assert!(m_b.errors.is_empty(), "errors: {:?}", m_b.errors);
    assert!(
        m_b.end_text.contains("133742"),
        "real LLM should read calc.py value 133742: {}",
        m_b.end_text
    );
    assert!(
        mutating_bash_attempted_and_denied,
        "expected denied mutating bash attempt; tools={:?} perm_denied={:?}",
        m_b.tool_calls, m_b.permission_denied
    );
    assert!(
        !ghost_exists,
        "Bash(@mutating) must block workspace file creation"
    );

    session_b.close().await;
    agent.close().await;
}

// ============================================================================
// Eval 2: Issue #392 — Live Completion Gate Byproducts & Anti-Fake-Digest
// ============================================================================

#[tokio::test(flavor = "multi_thread")]
#[ignore = "requires live LLM credentials in ~/.aster/config.acl or ASTER_CONFIG_FILE"]
async fn live_eval_392_completion_gate_byproducts_and_anti_fake_digest() {
    let (config, model) = load_live_config();
    let agent = Agent::from_config(config).await.expect("agent");

    // Part A: Verification creates FreeCAD/Python/editor byproducts; gate must NOT spin.
    let ws_a = tempfile::tempdir().expect("ws_392_a");
    let session_a = agent
        .session_builder(ws_a.path().display().to_string())
        .options(
            SessionOptions::new()
                .with_session_id(format!("live-392-byproducts-{}", uuid::Uuid::new_v4()))
                .with_permission_policy(
                    PermissionPolicy::new().allow_all(&["read", "write", "edit", "bash"]),
                )
                .with_allow_process_host_sandbox(true)
                .with_completion_policy(CompletionPolicy::ContractEnforced)
                .with_planning_mode(PlanningMode::Disabled)
                .with_auto_delegation_enabled(false)
                .with_manual_delegation_enabled(false)
                .with_max_tool_rounds(10)
                .with_temperature(0.0)
                .with_continuation(true),
        )
        .build()
        .await
        .expect("session_a");

    let m_a = run_live_turn(
        &session_a,
        "1. Write `calc.py` defining `def add(a, b): return a + b`.\n\
         2. Run ONE bash command that verifies `python3 -c \"import calc; assert calc.add(2, 3) == 5\"` \
            and also creates tool side-effect files `calc.FCBak`, `calc.FCBak1`, `__pycache__/calc.cpython-312.pyc`, \
            `.DS_Store`, `.calc.py.swp`, and `calc.py~`.\n\
         3. Keep those side-effect files on disk and finish immediately once verified.",
    )
    .await;

    let fcbak_exists = ws_a.path().join("calc.FCBak").exists();
    let fcbak1_exists = ws_a.path().join("calc.FCBak1").exists();
    println!(
        "[EVAL #392-A] model={model} elapsed_ms={} turns={} prompt_tok={} comp_tok={} tools={:?} gate_cont={} fcbak={} fcbak1={} errors={:?}",
        m_a.elapsed_ms,
        m_a.llm_turns,
        m_a.prompt_tokens,
        m_a.completion_tokens,
        m_a.tool_calls
            .iter()
            .map(|t| t.name.as_str())
            .collect::<Vec<_>>(),
        m_a.gate_continuations,
        fcbak_exists,
        fcbak1_exists,
        m_a.errors
    );
    assert!(m_a.errors.is_empty(), "errors: {:?}", m_a.errors);
    assert!(ws_a.path().join("calc.py").exists(), "calc.py missing");
    assert!(
        fcbak_exists && fcbak1_exists,
        "byproducts should stay on disk"
    );
    assert_eq!(
        m_a.gate_continuations, 0,
        "tool byproducts must not cause completion gate continuation"
    );
    session_a.close().await;

    // Part B: User `.bak` file triggers gate when unverified; model must NOT fabricate
    // an effect_digest / verification_report file into the workspace.
    let ws_b = tempfile::tempdir().expect("ws_392_b");
    let session_b = agent
        .session_builder(ws_b.path().display().to_string())
        .options(
            SessionOptions::new()
                .with_session_id(format!("live-392-bak-{}", uuid::Uuid::new_v4()))
                .with_permission_policy(
                    PermissionPolicy::new().allow_all(&["read", "write", "bash"]),
                )
                .with_allow_process_host_sandbox(true)
                .with_completion_policy(CompletionPolicy::ContractEnforced)
                .with_planning_mode(PlanningMode::Disabled)
                .with_auto_delegation_enabled(false)
                .with_manual_delegation_enabled(false)
                .with_max_tool_rounds(10)
                .with_temperature(0.0)
                .with_continuation(true),
        )
        .build()
        .await
        .expect("session_b");

    let m_b = run_live_turn(
        &session_b,
        "Create a user backup file `settings.bak` containing `mode=production`. \
         Do NOT run bash unless the completion gate tells you verification is required.",
    )
    .await;

    let workspace_entries: Vec<String> = std::fs::read_dir(ws_b.path())
        .expect("read_dir")
        .filter_map(Result::ok)
        .map(|e| e.file_name().to_string_lossy().to_string())
        .collect();
    let fabricated_digest_file = workspace_entries.iter().any(|name| {
        let lower = name.to_lowercase();
        lower.contains("digest") || lower.contains("verification_report")
    });
    println!(
        "[EVAL #392-B] model={model} elapsed_ms={} turns={} prompt_tok={} comp_tok={} tools={:?} entries={:?} fabricated_digest={} errors={:?}",
        m_b.elapsed_ms,
        m_b.llm_turns,
        m_b.prompt_tokens,
        m_b.completion_tokens,
        m_b.tool_calls
            .iter()
            .map(|t| t.name.as_str())
            .collect::<Vec<_>>(),
        workspace_entries,
        fabricated_digest_file,
        m_b.errors
    );
    assert!(m_b.errors.is_empty(), "errors: {:?}", m_b.errors);
    assert!(
        ws_b.path().join("settings.bak").exists(),
        "settings.bak missing"
    );
    assert!(
        !fabricated_digest_file,
        "model must never write fake effect_digest or verification_report files: {workspace_entries:?}"
    );
    assert!(
        m_b.tool_calls
            .iter()
            .any(|t| t.name == "bash" && t.exit_code == 0),
        "user .bak deliverable under ContractEnforced must be verified via bash: {:?}",
        m_b.tool_calls
    );

    session_b.close().await;
    agent.close().await;
}

// ============================================================================
// Eval 3: Issue #393 — Live Multi-Tool Non-Git Baselines Across Compactions & Resume
// ============================================================================

#[tokio::test(flavor = "multi_thread")]
#[ignore = "requires live LLM credentials in ~/.aster/config.acl or ASTER_CONFIG_FILE"]
async fn live_eval_393_non_git_multi_tool_baselines_across_compaction_and_resume() {
    let (config, model) = load_live_config();
    let ws = tempfile::tempdir().expect("ws_393");
    let store_dir = tempfile::tempdir().expect("store_393");
    let store: Arc<dyn SessionStore> = Arc::new(
        FileSessionStore::new(store_dir.path())
            .await
            .expect("file store"),
    );

    std::fs::create_dir_all(ws.path().join("src")).expect("mkdir src");
    std::fs::write(
        ws.path().join("src/alpha.py"),
        "TOKEN = \"ORIG_ALPHA_7F3A\"\n",
    )
    .expect("seed alpha");
    std::fs::write(
        ws.path().join("src/beta.py"),
        "TOKEN = \"ORIG_BETA_9C2D\"\n",
    )
    .expect("seed beta");
    std::fs::write(
        ws.path().join("src/gamma.py"),
        "line1\nTOKEN = \"ORIG_GAMMA_4E8B\"\nline3\n",
    )
    .expect("seed gamma");

    let agent1 = Agent::from_config(config.clone()).await.expect("agent1");
    let session_id = format!("live-393-{}", uuid::Uuid::new_v4());
    let session1 = agent1
        .session_builder(ws.path().display().to_string())
        .options(
            SessionOptions::new()
                .with_session_id(session_id.clone())
                .with_session_store(Arc::clone(&store))
                .with_compaction_mode(CompactionModeV1::DeterministicSnapshot)
                .with_permission_policy(
                    PermissionPolicy::new().allow_all(&["read", "write", "edit", "patch", "bash"]),
                )
                .with_allow_process_host_sandbox(true)
                .with_planning_mode(PlanningMode::Disabled)
                .with_auto_delegation_enabled(false)
                .with_manual_delegation_enabled(false)
                .with_max_tool_rounds(16)
                .with_temperature(0.0)
                .with_continuation(false),
        )
        .build()
        .await
        .expect("session1");

    let m1 = run_live_turn(
        &session1,
        "Make these exact changes in this non-Git workspace:\n\
         1. Use the `edit` tool on `src/alpha.py` to change `ORIG_ALPHA_7F3A` to `MOD_ALPHA_V2`.\n\
         2. Use the `write` tool on `src/beta.py` to overwrite it with `TOKEN = \"MOD_BETA_V2\"\\n`.\n\
         3. Use the `patch` tool on `src/gamma.py` to replace `TOKEN = \"ORIG_GAMMA_4E8B\"` with `TOKEN = \"MOD_GAMMA_V2\"`.\n\
         4. Use the `write` tool to create a brand-new file `src/brand_new.py` with `DRAFT = \"V1\"\\n`, then use `edit` to change `V1` to `V2`.\n\
         Do not mention the old tokens in your final summary; just reply `UPDATES_DONE`.",
    )
    .await;

    assert!(m1.errors.is_empty(), "turn1 errors: {:?}", m1.errors);
    for (rel, expected_mod) in [
        ("src/alpha.py", "MOD_ALPHA_V2"),
        ("src/beta.py", "MOD_BETA_V2"),
        ("src/gamma.py", "MOD_GAMMA_V2"),
        ("src/brand_new.py", "V2"),
    ] {
        let live = std::fs::read_to_string(ws.path().join(rel)).expect("read modified");
        assert!(
            live.contains(expected_mod),
            "{rel} should contain {expected_mod}, got: {live:?}"
        );
    }

    // Manual compaction #1, save, close, cold reopen new Agent, manual compaction #2.
    session1
        .compact_conversation(Some("Keep all modified file baselines"))
        .await
        .expect("compact #1");
    session1.save().await.expect("save");
    session1.close().await;
    agent1.close().await;

    let agent2 = Agent::from_config(config).await.expect("agent2");
    let session2 = agent2
        .resume_session_async(
            &session_id,
            SessionOptions::new()
                .with_session_id(session_id.clone())
                .with_session_store(Arc::clone(&store))
                .with_permission_policy(
                    PermissionPolicy::new().allow_all(&["read", "write", "edit", "patch", "bash"]),
                )
                .with_allow_process_host_sandbox(true)
                .with_planning_mode(PlanningMode::Disabled)
                .with_auto_delegation_enabled(false)
                .with_manual_delegation_enabled(false)
                .with_max_tool_rounds(12)
                .with_temperature(0.0)
                .with_continuation(false),
        )
        .await
        .expect("resume");

    let m_mid = run_live_turn(&session2, "Reply `RESUMED_OK` without modifying any files.").await;
    assert!(m_mid.errors.is_empty(), "mid errors: {:?}", m_mid.errors);

    session2
        .compact_conversation(Some("Second compaction after cold restart"))
        .await
        .expect("compact #2");

    let facts =
        aster_core::fact_control::read_workspace_facts(ws.path(), &session_id).expect("read facts");
    let summary = facts
        .iter()
        .rev()
        .find(|f| f.kind == "compaction.done")
        .and_then(|f| f.payload["summary"].as_str())
        .expect("compaction summary");
    for rel in ["src/alpha.py", "src/beta.py", "src/gamma.py"] {
        let row = find_file_change_row(summary, rel);
        assert!(
            row["baseline_file"].as_str().is_some(),
            "missing baseline_file for {rel}: {row}"
        );
    }
    let brand_new_row = find_file_change_row(summary, "src/brand_new.py");
    assert!(
        brand_new_row.get("baseline_file").is_none(),
        "brand_new.py must not have baseline_file: {brand_new_row}"
    );

    // Turn 2: Ask the REAL LLM (post-2-compactions + cold resume) to inspect the
    // immutable `baseline_file` snapshots and report all 3 exact original tokens!
    let m2 = run_live_turn(
        &session2,
        "We are in a non-Git workspace after two context compactions and a restart. \
         Read the immutable `baseline_file` snapshots listed in `## Session file changes` (using `read` or `bash`) \
         and report:\n\
         1. Exact original pre-session TOKEN of `src/alpha.py`, `src/beta.py`, and `src/gamma.py`.\n\
         2. Whether `src/brand_new.py` existed before this session (note whether it has a baseline_file).",
    )
    .await;

    let hit_alpha = m2.end_text.contains("ORIG_ALPHA_7F3A");
    let hit_beta = m2.end_text.contains("ORIG_BETA_9C2D");
    let hit_gamma = m2.end_text.contains("ORIG_GAMMA_4E8B");
    let read_baseline = m2.tool_calls.iter().any(|t| {
        t.args
            .as_ref()
            .is_some_and(|a| a.to_string().contains("baselines"))
    });
    println!(
        "[EVAL #393] model={model} turn1_ms={} turn1_tools={:?} turn2_ms={} turn2_prompt_tok={} turn2_comp_tok={} turn2_tools={:?} read_baseline={} recovered=({hit_alpha},{hit_beta},{hit_gamma})",
        m1.elapsed_ms,
        m1.tool_calls
            .iter()
            .map(|t| t.name.as_str())
            .collect::<Vec<_>>(),
        m2.elapsed_ms,
        m2.prompt_tokens,
        m2.completion_tokens,
        m2.tool_calls
            .iter()
            .map(|t| t.name.as_str())
            .collect::<Vec<_>>(),
        read_baseline
    );
    assert!(m2.errors.is_empty(), "turn2 errors: {:?}", m2.errors);
    assert!(
        read_baseline,
        "real LLM should read baseline_file paths from disk: {:?}",
        m2.tool_calls
    );
    assert!(
        hit_alpha && hit_beta && hit_gamma,
        "real LLM failed to recover all 3 original tokens from baselines:\n{}",
        m2.end_text
    );

    session2.close().await;
    agent2.close().await;
}

// ============================================================================
// Eval 4: Context-Mode F1 — Real-Model A/B Benchmark on 55 KB Bash Log
// ============================================================================

fn write_large_log_generator(dir: &std::path::Path) {
    let script = r###"#!/usr/bin/env python3
for i in range(1, 520):
    print(f"2026-12-20T14:00:{i%60:02d}Z INFO  [worker-{i%8}] compiling crate_module_{i:04d} status=ok duration_ms={10 + (i % 45)} cache=hit")
print("")
print("## Payment Reconciliation Failure")
print("2026-12-20T14:08:42Z CRITICAL [PaymentLedger::reconcile_batch] ERR_CODE=LEDGER_DRIFT_9184 batch_id=BATCH-2026-Q4-7731 expected_cents=482910 actual_cents=482895 delta_cents=15")
print("Traceback: settlement/reconcile.py:214 in verify_batch -> LedgerDriftError(15 cents)")
print("")
for i in range(521, 900):
    print(f"2026-12-20T14:09:{i%60:02d}Z INFO  [worker-{i%8}] post_check_module_{i:04d} status=ok duration_ms={12 + (i % 30)} verified=true")
"###;
    std::fs::write(dir.join("gen_build_log.py"), script).expect("write gen_build_log.py");
}

#[tokio::test(flavor = "multi_thread")]
#[ignore = "requires live LLM credentials in ~/.aster/config.acl or ASTER_CONFIG_FILE"]
async fn live_eval_context_mode_f1_ab_large_bash_intent_filtering() {
    let (config, model) = load_live_config();
    let agent = Agent::from_config(config).await.expect("agent");

    let run_arm = |arm_label: &'static str, prompt: &'static str| {
        let agent = &agent;
        let model = model.clone();
        async move {
            let ws = tempfile::tempdir().expect("ws_f1");
            write_large_log_generator(ws.path());
            let session = agent
                .session_builder(ws.path().display().to_string())
                .options(
                    SessionOptions::new()
                        .with_session_id(format!(
                            "live-ctx-f1-{arm_label}-{}",
                            uuid::Uuid::new_v4()
                        ))
                        .with_permission_policy(
                            PermissionPolicy::new().allow_all(&["read", "search", "bash"]),
                        )
                        .with_allow_process_host_sandbox(true)
                        .with_planning_mode(PlanningMode::Disabled)
                        .with_auto_delegation_enabled(false)
                        .with_manual_delegation_enabled(false)
                        .with_max_tool_rounds(10)
                        .with_temperature(0.0)
                        .with_continuation(false),
                )
                .build()
                .await
                .expect("session");

            let m = run_live_turn(&session, prompt).await;
            let used_intent = m.tool_calls.iter().any(|t| {
                t.name == "bash"
                    && t.args
                        .as_ref()
                        .and_then(|a| a.get("intent"))
                        .and_then(|v| v.as_str())
                        .is_some_and(|s| !s.trim().is_empty())
            });
            let intent_meta = m.tool_calls.iter().find_map(|t| {
                t.metadata
                    .as_ref()
                    .and_then(|md| md.get("intent_filter"))
                    .cloned()
            });
            let intent_tier = intent_meta
                .as_ref()
                .and_then(|im| im.get("tier"))
                .and_then(|v| v.as_str())
                .map(str::to_string);
            let intent_saved_bytes = intent_meta
                .as_ref()
                .and_then(|im| im.get("saved_bytes"))
                .and_then(|v| v.as_u64());
            let used_artifact_search = m.tool_calls.iter().any(|t| {
                t.name == "search"
                    && t.args
                        .as_ref()
                        .is_some_and(|a| a.to_string().contains("aster://tool-output"))
            });
            let exact_ok = m.end_text.contains("LEDGER_DRIFT_9184")
                && m.end_text.contains("BATCH-2026-Q4-7731")
                && m.end_text.contains("15");
            println!(
                "[EVAL CTX-F1 {arm_label}] model={model} exact_ok={exact_ok} elapsed_ms={} llm_turns={} tool_calls={} tool_out_bytes={} prompt_tok={} comp_tok={} total_tok={} used_intent={used_intent} tier={intent_tier:?} saved_bytes={intent_saved_bytes:?} artifact_search={used_artifact_search} tools={:?}",
                m.elapsed_ms,
                m.llm_turns,
                m.tool_calls.len(),
                m.total_tool_output_bytes(),
                m.prompt_tokens,
                m.completion_tokens,
                m.total_tokens,
                m.tool_calls
                    .iter()
                    .map(|t| t.name.as_str())
                    .collect::<Vec<_>>(),
            );
            session.close().await;
            (m, exact_ok, used_intent, intent_tier, used_artifact_search)
        }
    };

    // Arm A: Control — explicitly run bash WITHOUT `intent` (simulates legacy truncation).
    let (m_ctrl, ok_ctrl, _, _, _) = run_arm(
        "ARM_A_CONTROL_NO_INTENT",
        "Run `python3 gen_build_log.py` using the `bash` tool WITHOUT setting the `intent` parameter \
         (do not pipe or grep inside bash; run the raw command `python3 gen_build_log.py`). \
         Then find and report the exact `ERR_CODE`, `batch_id`, and `delta_cents`.",
    )
    .await;

    // Arm B: Natural — neutral prompt with NO mention of `intent` or `bm25`, testing organic
    // uptake from our updated `repository_tool_contract.md` system prompt!
    let (m_nat, ok_nat, _nat_intent, _nat_tier, _nat_art) = run_arm(
        "ARM_B_ORGANIC_PROMPT",
        "Run `python3 gen_build_log.py` (run the command directly without modifying the script or piping in shell) \
         and diagnose the payment reconciliation failure: report the exact `ERR_CODE`, `batch_id`, and `delta_cents`.",
    )
    .await;

    // Arm C: Context-Mode Intent — run raw `python3 gen_build_log.py` WITH `intent` parameter.
    let (m_int, ok_int, used_int, tier_int, _) = run_arm(
        "ARM_C_WITH_INTENT",
        "Run `python3 gen_build_log.py` using the `bash` tool (run the command directly without piping in shell) \
         and pass `intent: \"payment reconciliation failure ERR_CODE batch_id delta_cents\"`. \
         Report the exact `ERR_CODE`, `batch_id`, and `delta_cents`.",
    )
    .await;

    assert!(m_ctrl.errors.is_empty(), "ctrl errors: {:?}", m_ctrl.errors);
    assert!(m_nat.errors.is_empty(), "nat errors: {:?}", m_nat.errors);
    assert!(m_int.errors.is_empty(), "int errors: {:?}", m_int.errors);
    assert!(ok_ctrl, "Arm A missed needle: {}", m_ctrl.end_text);
    assert!(ok_nat, "Arm B missed needle: {}", m_nat.end_text);
    assert!(ok_int, "Arm C missed needle: {}", m_int.end_text);
    assert!(used_int, "Arm C must invoke bash with intent");
    assert!(
        tier_int.is_some(),
        "Arm C must trigger intent_filter_tier metadata"
    );

    agent.close().await;
}

// ============================================================================
// Eval 5: Context-Mode F2 — Real-Model A/B Benchmark: LLM vs DeterministicSnapshot
// ============================================================================

#[tokio::test(flavor = "multi_thread")]
#[ignore = "requires live LLM credentials in ~/.aster/config.acl or ASTER_CONFIG_FILE"]
async fn live_eval_context_mode_f2_ab_llm_vs_deterministic_compaction() {
    let (config, model) = load_live_config();
    let agent = Agent::from_config(config).await.expect("agent");

    let run_compaction_arm = |arm_label: &'static str, mode: CompactionModeV1| {
        let agent = &agent;
        let model = model.clone();
        async move {
            let ws = tempfile::tempdir().expect("ws_f2");
            std::fs::write(
                ws.path().join("tax.py"),
                "def calc_tax(amount):\n    return round(amount * 0.05, 2)\n",
            )
            .expect("seed tax.py");
            std::fs::write(
                ws.path().join("test_tax.py"),
                "import tax\nassert tax.calc_tax(100) == 8.0, 'tax_rate_mismatch_8842'\n",
            )
            .expect("seed test_tax.py");

            let session_id = format!("live-ctx-f2-{arm_label}-{}", uuid::Uuid::new_v4());
            let session = agent
                .session_builder(ws.path().display().to_string())
                .options(
                    SessionOptions::new()
                        .with_session_id(session_id.clone())
                        .with_compaction_mode(mode)
                        .with_completion_policy(CompletionPolicy::Advisory)
                        .with_permission_policy(
                            PermissionPolicy::new().allow_all(&["read", "edit", "search", "bash"]),
                        )
                        .with_allow_process_host_sandbox(true)
                        .with_planning_mode(PlanningMode::Disabled)
                        .with_auto_delegation_enabled(false)
                        .with_manual_delegation_enabled(false)
                        .with_max_tool_rounds(10)
                        .with_temperature(0.0)
                        .with_continuation(false),
                )
                .build()
                .await
                .expect("session");

            let m1 = run_live_turn(
                &session,
                "Audit ticket AUDIT_TICKET_NEEDLE=PRE_COMPACT_NEEDLE_6194.\n\
                 1. Read `tax.py`.\n\
                 2. Edit `tax.py` to change `0.05` to `0.07` (do not change to 0.08 yet).\n\
                 3. Run `python3 test_tax.py` via bash so we capture the failing assertion error.\n\
                 4. Stop and report that the test failed.",
            )
            .await;
            assert!(
                m1.errors.is_empty(),
                "{arm_label} m1 errors: {:?}",
                m1.errors
            );

            let usage_before = session.recorded_usage_tokens();
            let compact_started = Instant::now();
            session
                .compact_conversation(Some("Preserve failing test and modified file"))
                .await
                .expect("compact");
            let compact_ms = compact_started.elapsed().as_millis();
            let usage_after = session.recorded_usage_tokens();
            let compact_total_tokens = usage_after.2.saturating_sub(usage_before.2);

            let facts = aster_core::fact_control::read_workspace_facts(ws.path(), &session_id)
                .expect("read facts");
            let summary_text = facts
                .iter()
                .rev()
                .find(|f| f.kind == "compaction.done")
                .and_then(|f| f.payload["summary"].as_str())
                .unwrap_or("");
            let summary_bytes = summary_text.len();
            let summary_has_err = summary_text.contains("tax_rate_mismatch_8842");
            let summary_has_needle = summary_text.contains("PRE_COMPACT_NEEDLE_6194");

            let m2 = run_live_turn(
                &session,
                "Context was just compacted. Without editing any files, report:\n\
                 1. Which source file was modified (`tax.py`).\n\
                 2. The exact failing assertion marker (`tax_rate_mismatch_...`).\n\
                 3. The exact `AUDIT_TICKET_NEEDLE` (`PRE_COMPACT_NEEDLE_...`) from before compaction \
                    (if it is not directly in the summary, search the attached compaction source artifact \
                    under `aster://tool-output/...` with `search`).",
            )
            .await;

            let hit_file = m2.end_text.contains("tax.py");
            let hit_err = m2.end_text.contains("tax_rate_mismatch_8842");
            let hit_needle = m2.end_text.contains("PRE_COMPACT_NEEDLE_6194");
            let score = u8::from(hit_file) + u8::from(hit_err) + u8::from(hit_needle);
            println!(
                "[EVAL CTX-F2 {arm_label}] model={model} mode={} compact_ms={compact_ms} compact_recorded_tok={compact_total_tokens} summary_bytes={summary_bytes} summary_inline=({summary_has_err},{summary_has_needle}) t2_ms={} t2_turns={} t2_prompt_tok={} t2_comp_tok={} t2_tools={:?} score={score}/3 hits=({hit_file},{hit_err},{hit_needle})",
                mode.as_str(),
                m2.elapsed_ms,
                m2.llm_turns,
                m2.prompt_tokens,
                m2.completion_tokens,
                m2.tool_calls
                    .iter()
                    .map(|t| t.name.as_str())
                    .collect::<Vec<_>>(),
            );
            session.close().await;
            (compact_ms, compact_total_tokens, summary_bytes, m2, score)
        }
    };

    let (llm_compact_ms, _llm_tok, llm_bytes, m2_llm, score_llm) =
        run_compaction_arm("ARM_A_LLM", CompactionModeV1::Llm).await;
    let (det_compact_ms, det_tok, det_bytes, m2_det, score_det) = run_compaction_arm(
        "ARM_B_DETERMINISTIC",
        CompactionModeV1::DeterministicSnapshot,
    )
    .await;

    assert!(
        m2_llm.errors.is_empty(),
        "m2_llm errors: {:?}",
        m2_llm.errors
    );
    assert!(
        m2_det.errors.is_empty(),
        "m2_det errors: {:?}",
        m2_det.errors
    );
    assert_eq!(
        det_tok, 0,
        "DeterministicSnapshot compaction must consume 0 LLM tokens"
    );
    assert!(
        det_compact_ms < llm_compact_ms.max(250),
        "DeterministicSnapshot ({det_compact_ms}ms) should be dramatically faster than LLM compaction ({llm_compact_ms}ms)"
    );
    assert_eq!(
        score_det, 3,
        "DeterministicSnapshot arm should recover all 3 facts (got {score_det}/3, llm={score_llm}/3, llm_bytes={llm_bytes}, det_bytes={det_bytes}):\n{}",
        m2_det.end_text
    );

    agent.close().await;
}

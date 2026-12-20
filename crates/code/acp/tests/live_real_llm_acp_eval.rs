//! Live real-model ACP binary evaluation suite (`aster-acp` over stdio JSON-RPC).
//!
//! Exercises the compiled `aster-acp` binary against a live provider configured
//! in `~/.aster/config.acl` (or `ASTER_CONFIG_FILE`), verifying:
//! 1. `#391` + `#392` under real `aster-acp --unattended`:
//!    - Turn-0 clean non-Git workspace with Markdown `Host execution protocol`
//!      never triggers `verification` auto-delegation or gate binds.
//!    - Tool byproducts (`*.FCBak`, `*.FCBak1`, `__pycache__/*.pyc`, `.DS_Store`,
//!      `.*.swp`, `*~`) do not trigger `completion_gate_continued` or `host_gate_bound`.
//! 2. `#393` + Context-Mode Phase 2 under real `aster-acp`:
//!    - Fail-closed `aster/compact_conversation` cross-field refusal (`mode: "llm"` + `snapshotMaxBytes`).
//!    - Zero-LLM `aster/compact_conversation { mode: "deterministic_snapshot", snapshotMaxBytes: 1536 }`.
//!    - Post-compaction real-model recovery of the original pre-session token from
//!      `## Session file changes` -> immutable `baseline_file` in a non-Git workspace.
//!
//! Run with:
//! ```bash
//! ASTER_CONFIG_FILE="$HOME/.aster/config.acl" \
//!   cargo test --locked -p aster-acp --test live_real_llm_acp_eval \
//!   -- --ignored --test-threads=1 --nocapture
//! ```

use std::cell::RefCell;
use std::path::{Path, PathBuf};
use std::process::Stdio;
use std::rc::Rc;
use std::time::{Duration, Instant};

use agent_client_protocol as acp;
use async_trait::async_trait;
use tokio_util::compat::{TokioAsyncReadCompatExt, TokioAsyncWriteCompatExt};

fn resolve_acl_path() -> PathBuf {
    if let Some(path) = std::env::var_os("ASTER_CONFIG_FILE") {
        return PathBuf::from(path);
    }
    let home = std::env::var_os("HOME").expect("HOME or ASTER_CONFIG_FILE must be set");
    PathBuf::from(home).join(".aster/config.acl")
}

struct LiveAcpClient {
    approve_permissions: bool,
    notifications: Rc<RefCell<Vec<serde_json::Value>>>,
    ext_notifications: Rc<RefCell<Vec<serde_json::Value>>>,
}

#[async_trait(?Send)]
impl acp::Client for LiveAcpClient {
    async fn request_permission(
        &self,
        args: acp::RequestPermissionRequest,
    ) -> Result<acp::RequestPermissionResponse, acp::Error> {
        let outcome = if self.approve_permissions {
            args.options
                .iter()
                .find(|option| option.kind == acp::PermissionOptionKind::AllowOnce)
                .map(|option| {
                    acp::RequestPermissionOutcome::Selected(acp::SelectedPermissionOutcome::new(
                        option.option_id.clone(),
                    ))
                })
                .unwrap_or(acp::RequestPermissionOutcome::Cancelled)
        } else {
            acp::RequestPermissionOutcome::Cancelled
        };
        Ok(acp::RequestPermissionResponse::new(outcome))
    }

    async fn ext_notification(&self, args: acp::ExtNotification) -> Result<(), acp::Error> {
        if let Ok(value) = serde_json::from_str::<serde_json::Value>(args.params.get()) {
            self.ext_notifications.borrow_mut().push(serde_json::json!({
                "method": args.method.as_ref(),
                "params": value,
            }));
        }
        Ok(())
    }

    async fn session_notification(&self, args: acp::SessionNotification) -> Result<(), acp::Error> {
        self.notifications
            .borrow_mut()
            .push(serde_json::to_value(args).expect("serialize session notification"));
        Ok(())
    }
}

struct LiveAcpProc {
    child: tokio::process::Child,
    conn: Rc<acp::ClientSideConnection>,
    notifications: Rc<RefCell<Vec<serde_json::Value>>>,
    ext_notifications: Rc<RefCell<Vec<serde_json::Value>>>,
}

impl Drop for LiveAcpProc {
    fn drop(&mut self) {
        let _ = self.child.start_kill();
    }
}

impl LiveAcpProc {
    async fn spawn(
        workspace: &Path,
        config: &Path,
        home: &Path,
        tmp: &Path,
        extra_args: &[&str],
        approve_permissions: bool,
    ) -> Self {
        let bin = env!("CARGO_BIN_EXE_aster-acp");
        let mut child = tokio::process::Command::new(bin)
            .args(extra_args)
            .arg("--cwd")
            .arg(workspace)
            .env("ASTER_CONFIG", config)
            .env("ASTER_DISABLE_GROK_ACCOUNT", "1")
            .env("ASTER_DISABLE_CURSOR_ACCOUNT", "1")
            .env("HOME", home)
            .env("GROK_HOME", home.join("grok"))
            .env("TMPDIR", tmp)
            .stdin(Stdio::piped())
            .stdout(Stdio::piped())
            .stderr(Stdio::null())
            .spawn()
            .expect("spawn aster-acp");

        let stdout = child.stdout.take().expect("stdout").compat();
        let stdin = child.stdin.take().expect("stdin").compat_write();
        let notifications = Rc::new(RefCell::new(Vec::new()));
        let ext_notifications = Rc::new(RefCell::new(Vec::new()));
        let client = LiveAcpClient {
            approve_permissions,
            notifications: Rc::clone(&notifications),
            ext_notifications: Rc::clone(&ext_notifications),
        };
        let (conn, io) = acp::ClientSideConnection::new(client, stdin, stdout, |fut| {
            tokio::task::spawn_local(fut);
        });
        tokio::task::spawn_local(async move {
            let _ = io.await;
        });
        Self {
            child,
            conn: Rc::new(conn),
            notifications,
            ext_notifications,
        }
    }

    async fn open_session(&self, workspace: &Path) -> acp::SessionId {
        acp::Agent::initialize(
            self.conn.as_ref(),
            acp::InitializeRequest::new(acp::ProtocolVersion::V1),
        )
        .await
        .expect("initialize");
        acp::Agent::new_session(
            self.conn.as_ref(),
            acp::NewSessionRequest::new(workspace.to_path_buf()),
        )
        .await
        .expect("new_session")
        .session_id
    }

    async fn prompt(&self, session: &acp::SessionId, text: &str) -> acp::PromptResponse {
        let req = acp::PromptRequest::new(
            session.clone(),
            vec![acp::ContentBlock::Text(acp::TextContent::new(text))],
        );
        tokio::time::timeout(
            Duration::from_secs(180),
            acp::Agent::prompt(self.conn.as_ref(), req),
        )
        .await
        .expect("prompt timed out")
        .expect("prompt succeeded")
    }

    async fn ext_call(
        &self,
        method: &str,
        params: serde_json::Value,
    ) -> acp::Result<acp::ExtResponse> {
        let raw = serde_json::value::RawValue::from_string(params.to_string()).expect("raw json");
        acp::Agent::ext_method(
            self.conn.as_ref(),
            acp::ExtRequest::new(method.to_string(), raw.into()),
        )
        .await
    }

    fn drain_agent_text(&self, start_idx: usize) -> String {
        let mut out = String::new();
        for note in self.notifications.borrow().iter().skip(start_idx) {
            if let Some(update) = note.get("update") {
                if update.get("sessionUpdate").and_then(|v| v.as_str())
                    == Some("agent_message_chunk")
                {
                    if let Some(text) = update
                        .get("content")
                        .and_then(|c| c.get("text"))
                        .and_then(|t| t.as_str())
                    {
                        out.push_str(text);
                    }
                }
            }
        }
        out
    }

    fn tool_calls_since(&self, start_idx: usize) -> Vec<(String, serde_json::Value)> {
        self.notifications
            .borrow()
            .iter()
            .skip(start_idx)
            .filter_map(|note| {
                let update = note.get("update")?;
                if update.get("sessionUpdate").and_then(|v| v.as_str()) != Some("tool_call") {
                    return None;
                }
                let title = update
                    .get("title")
                    .and_then(|v| v.as_str())
                    .unwrap_or("unknown")
                    .to_string();
                let raw_input = update
                    .get("rawInput")
                    .cloned()
                    .unwrap_or(serde_json::Value::Null);
                Some((title, raw_input))
            })
            .collect()
    }

    fn count_notification_token(&self, start_idx: usize, needle: &str) -> usize {
        self.notifications
            .borrow()
            .iter()
            .skip(start_idx)
            .filter(|n| n.to_string().contains(needle))
            .count()
            + self
                .ext_notifications
                .borrow()
                .iter()
                .filter(|n| {
                    n.get("method").and_then(|v| v.as_str()) != Some("aster/session/tooling/update")
                        && n.to_string().contains(needle)
                })
                .count()
    }
}

#[tokio::test]
#[ignore = "requires live LLM credentials in ~/.aster/config.acl or ASTER_CONFIG_FILE"]
async fn live_acp_eval_391_unattended_turn_zero_and_392_byproducts() {
    let config = resolve_acl_path();
    let ws = tempfile::tempdir().expect("ws");
    let home = tempfile::tempdir().expect("home");
    let tmp = tempfile::tempdir().expect("tmp");
    let root = std::fs::canonicalize(ws.path()).expect("canonical ws");
    let result_file = tmp.path().join("unattended-result.json");
    let result_file_str = result_file.to_string_lossy().to_string();

    tokio::task::LocalSet::new()
        .run_until(async {
            let proc = LiveAcpProc::spawn(
                &root,
                &config,
                home.path(),
                tmp.path(),
                &["--unattended", "--result-file", &result_file_str],
                true,
            )
            .await;
            let session = proc.open_session(&root).await;

            // Realistic unattended benchmark task combining #391 (clean Turn-0 with
            // Markdown Host execution protocol containing `test -f` & `@verification`)
            // and #392 (verification command emits FreeCAD/Python/editor byproducts).
            let t_start = Instant::now();
            let note_offset = proc.notifications.borrow().len();
            let resp = proc
                .prompt(
                    &session,
                    "1. Write `solve.py` defining `def answer(): return 42`.\n\
                     2. Run ONE bash command that checks `test -f solve.py && python3 -c \"import solve; assert solve.answer() == 42\"` \
                        and also creates byproduct files `solve.FCBak`, `solve.FCBak1`, `__pycache__/solve.cpython-312.pyc`, \
                        `.DS_Store`, `.solve.py.swp`, and `solve.py~`.\n\
                     3. Leave the byproducts in place and conclude.\n\n\
                     ## Host execution protocol:\n\
                     test -f solve.py\n\
                     @verification verify solve.py",
                )
                .await;
            let elapsed_ms = t_start.elapsed().as_millis();
            let text = proc.drain_agent_text(note_offset);
            let tool_calls = proc.tool_calls_since(note_offset);
            let first_mutation_idx = tool_calls
                .iter()
                .position(|(name, _)| matches!(name.as_str(), "write" | "edit" | "patch"));
            let pre_mutation_verifier_calls = tool_calls
                .iter()
                .take(first_mutation_idx.unwrap_or(tool_calls.len()))
                .filter(|(name, input)| {
                    name == "task" && input.to_string().contains("verification")
                })
                .count();
            let verifier_task_calls = tool_calls
                .iter()
                .filter(|(name, input)| {
                    name == "task" && input.to_string().contains("verification")
                })
                .count();
            let first_tool_is_verifier = tool_calls
                .first()
                .is_some_and(|(name, input)| {
                    name == "task" && input.to_string().contains("verification")
                });
            let gate_cont =
                proc.count_notification_token(note_offset, "completion_gate_continued");
            let rec: serde_json::Value = serde_json::from_slice(
                &std::fs::read(&result_file).expect("unattended result.json"),
            )
            .expect("parse result.json");
            let solve_exists = root.join("solve.py").exists();
            let fcbak = root.join("solve.FCBak").exists();
            let fcbak1 = root.join("solve.FCBak1").exists();
            println!(
                "[EVAL ACP #391+#392 UNATTENDED] stop={:?} elapsed_ms={elapsed_ms} text_len={} tools={:?} first_tool_is_verifier={first_tool_is_verifier} pre_mutation_verifier_calls={pre_mutation_verifier_calls} verifier_task_calls={verifier_task_calls} solve_exists={solve_exists} fcbak={fcbak} fcbak1={fcbak1} hostGateBindCount={} gateContinuationCount={} successfulToolCalls={}",
                resp.stop_reason,
                text.len(),
                tool_calls.iter().map(|(n, _)| n.as_str()).collect::<Vec<_>>(),
                rec["hostGateBindCount"],
                rec["gateContinuationCount"],
                rec["successfulToolCalls"]
            );
            assert_eq!(resp.stop_reason, acp::StopReason::EndTurn);
            assert!(!text.trim().is_empty(), "empty unattended ACP response");
            assert!(solve_exists, "solve.py missing");
            assert!(fcbak && fcbak1, "byproducts should remain on disk");
            assert!(
                !first_tool_is_verifier,
                "Turn-0 clean workspace with Host execution protocol must not auto-delegate verification: {tool_calls:?}"
            );
            assert_eq!(
                pre_mutation_verifier_calls, 0,
                "Turn-0 clean workspace must not delegate verification before creating solve.py: {tool_calls:?}"
            );
            assert_eq!(
                gate_cont, 0,
                "tool byproducts must not reopen completion gate in ACP"
            );
            assert_eq!(rec["hostGateBindCount"], 0);
            assert_eq!(rec["gateContinuationCount"], 0);
        })
        .await;
}

#[tokio::test]
#[ignore = "requires live LLM credentials in ~/.aster/config.acl or ASTER_CONFIG_FILE"]
async fn live_acp_eval_393_and_context_mode_deterministic_compact_rpc() {
    let config = resolve_acl_path();
    let ws = tempfile::tempdir().expect("ws_acp_393");
    let home = tempfile::tempdir().expect("home_acp_393");
    let tmp = tempfile::tempdir().expect("tmp_acp_393");
    let root = std::fs::canonicalize(ws.path()).expect("canonical ws");

    std::fs::create_dir_all(root.join("src")).expect("mkdir src");
    std::fs::write(
        root.join("src/service.py"),
        "ORIGIN_KEY = \"ACP_ORIG_94D1\"\n",
    )
    .expect("seed src/service.py");

    tokio::task::LocalSet::new()
        .run_until(async {
            let proc = LiveAcpProc::spawn(&root, &config, home.path(), tmp.path(), &[], true).await;
            let session = proc.open_session(&root).await;

            // Turn 1: Edit src/service.py in non-Git workspace.
            let t1_start = Instant::now();
            let resp1 = proc
                .prompt(
                    &session,
                    "Use `edit` on `src/service.py` to change `ACP_ORIG_94D1` to `ACP_MOD_V2`. \
                     Verify with `python3 -c \"import sys; sys.path.insert(0, 'src'); import service; assert service.ORIGIN_KEY == 'ACP_MOD_V2'\"`. \
                     Do not repeat the old key in your reply; just say `ACP_EDIT_DONE`.",
                )
                .await;
            let t1_ms = t1_start.elapsed().as_millis();
            assert_eq!(resp1.stop_reason, acp::StopReason::EndTurn);
            let live_code = std::fs::read_to_string(root.join("src/service.py")).expect("read");
            assert!(live_code.contains("ACP_MOD_V2"), "service.py: {live_code}");

            // Fail-closed RPC validation: mode="llm" + snapshotMaxBytes must be refused.
            let bad_compact = proc
                .ext_call(
                    "aster/compact_conversation",
                    serde_json::json!({
                        "sessionId": session.to_string(),
                        "mode": "llm",
                        "snapshotMaxBytes": 1024
                    }),
                )
                .await;
            assert!(
                bad_compact.is_err(),
                "mode=llm + snapshotMaxBytes must fail closed over ACP RPC"
            );

            // Zero-LLM DeterministicSnapshot compaction over live ACP RPC.
            let compact_start = Instant::now();
            let ok_compact = proc
                .ext_call(
                    "aster/compact_conversation",
                    serde_json::json!({
                        "sessionId": session.to_string(),
                        "mode": "deterministic_snapshot",
                        "snapshotMaxBytes": 1536,
                        "focus": "Preserve src/service.py baseline_file"
                    }),
                )
                .await
                .expect("deterministic ACP compact must succeed");
            let compact_ms = compact_start.elapsed().as_millis();

            // Turn 2: Real model recovers original pre-session token via baseline_file!
            let t2_start = Instant::now();
            let note_offset_2 = proc.notifications.borrow().len();
            let resp2 = proc
                .prompt(
                    &session,
                    "This non-Git session was just compacted deterministically. \
                     Read the immutable `baseline_file` path listed for `src/service.py` in `## Session file changes` \
                     and reply with the exact original pre-session `ORIGIN_KEY` value.",
                )
                .await;
            let t2_ms = t2_start.elapsed().as_millis();
            let t2_text = proc.drain_agent_text(note_offset_2);
            let recovered = t2_text.contains("ACP_ORIG_94D1");
            println!(
                "[EVAL ACP #393+CTX] t1_ms={t1_ms} compact_ms={compact_ms} compact_resp={} t2_ms={t2_ms} stop={:?} recovered_orig_key={recovered}",
                ok_compact.0.get(),
                resp2.stop_reason
            );
            assert_eq!(resp2.stop_reason, acp::StopReason::EndTurn);
            assert!(
                recovered,
                "live ACP real model must recover ACP_ORIG_94D1 from baseline_file:\n{t2_text}"
            );
        })
        .await;
}

#![cfg(test)]

//! Hermetic end-to-end cases for the shipped pager and ACP agent.
//!
//! The map of cases lives in `tui_913_inventory.md`. Nothing here calls a
//! live provider. The model is a local OpenAI-compatible server, except
//! the missing-provider row, which points at a closed port.

#[path = "support/binaries.rs"]
mod binaries;

use std::ffi::OsString;
use std::io::{Read, Write};
use std::net::{SocketAddr, TcpListener, TcpStream};
use std::path::{Path, PathBuf};
use std::process::Command;
use std::sync::{Arc, Mutex};
use std::time::{Duration, Instant};

use portable_pty::{native_pty_system, CommandBuilder, PtySize};

const ACL_MODEL: &str = "mock/gpt";
const ALT_MODEL: &str = "mock/alt";
const TURN_MARKER: &str = "TURN-MARKER-9c2e";
const ASSISTANT_TEXT: &str = "ASSISTANT-TEXT-9c2e";
const HISTORY_PROMPT: &str = "PTY-FULLSCREEN-HISTORY";
const HISTORY_TAIL: &str = "HISTORY-LINE-095";
const SWITCH_MARKER: &str = "AFTER-SWITCH-9c2e";
const SWITCHED_TEXT: &str = "SWITCHED-TEXT-9c2e";
const FIXTURE_KEY: &str = "hermetic-fixture-key";
const RATE_BUG: &str = "return count * 3";
const FEE_BUG: &str = "return count + 11";
const PASS_LINE: &str = "DUAL-GATE-7K";
const FAIL_LINE: &str = "DUAL-HOLD";
const DIAG_PROMPT: &str =
    "Read rate.py, fee.py, and gate.py. Name both wrong returns. Do not edit.";
const PARTIAL_PROMPT: &str = "Edit only rate.py. Run python3 gate.py and quote its line.";
const SECOND_PROMPT: &str = "Edit fee.py now. Do not run python3.";
const RUN_PROMPT: &str = "Run python3 gate.py and quote its printed line.";
const LONG_PROMPT: &str = "Run python3 gate.py first. Fix rate.py, then fee.py. Rerun after each file. Quote the final line.";
const EDIT_RATE: &str =
    r#"{"file_path":"rate.py","old_string":"return count * 3","new_string":"return count * 8"}"#;
const EDIT_FEE: &str =
    r#"{"file_path":"fee.py","old_string":"return count + 11","new_string":"return count * 5"}"#;
const RATE_PY: &str = "def sticker_price(count):\n    return count * 3\n";
const FEE_PY: &str = "def parcel_fee(count):\n    return count + 11\n";
const RATE_FIXED: &str = "def sticker_price(count):\n    return count * 8\n";
const FEE_FIXED: &str = "def parcel_fee(count):\n    return count * 5\n";
const GATE_PY: &str = "\
import sys\n\
sys.dont_write_bytecode = True\n\
import importlib\n\
import fee\n\
import rate\n\
\n\
importlib.reload(rate)\n\
importlib.reload(fee)\n\
sticker_price = rate.sticker_price\n\
parcel_fee = fee.parcel_fee\n\
price_ok = sticker_price(4) == 32 and sticker_price(5) == 40\n\
fee_ok = parcel_fee(4) == 20 and parcel_fee(3) == 15\n\
status = \"HOLD\" if not (price_ok and fee_ok) else \"GATE-7K\"\n\
line = \"DUAL-\" + status\n\
print(line, flush=True)\n\
open(\"runs.txt\", \"a\", encoding=\"utf-8\").write(line + \"\\n\")\n\
raise SystemExit(0 if price_ok and fee_ok else 1)\n";

/// How many of the two independent defects are still present.
///
/// `FeeOnly` means rate.py is fixed and fee.py is not. Neither a one-line
/// operator swap nor fixing just one function is `Clear`.
#[derive(Clone, Copy, Debug, PartialEq, Eq)]
enum DefectState {
    Both,
    RateOnly,
    FeeOnly,
    Clear,
}

fn fn_body<'a>(src: &'a str, name: &str) -> &'a str {
    let marker = format!("def {name}");
    let Some(start) = src.find(&marker) else {
        return src;
    };
    let rest = &src[start + marker.len()..];
    let body = rest.find('\n').map(|at| &rest[at + 1..]).unwrap_or(rest);
    match body.find("\ndef ") {
        Some(next) => &body[..next],
        None => body,
    }
}

fn has_factor(body: &str, factor: u32) -> bool {
    let compact: String = body.chars().filter(|ch| !ch.is_whitespace()).collect();
    let bytes = compact.as_bytes();
    let digits = factor.to_string();
    let digits = digits.as_bytes();
    star_then_number(bytes, digits) || number_then_star(bytes, digits)
}

fn star_then_number(bytes: &[u8], digits: &[u8]) -> bool {
    let needle_len = 1 + digits.len();
    if bytes.len() < needle_len {
        return false;
    }
    for start in 0..=bytes.len() - needle_len {
        if bytes[start] == b'*' && &bytes[start + 1..start + needle_len] == digits {
            let after = start + needle_len;
            if after == bytes.len() || !bytes[after].is_ascii_digit() {
                return true;
            }
        }
    }
    false
}

fn number_then_star(bytes: &[u8], digits: &[u8]) -> bool {
    let needle_len = digits.len() + 1;
    if bytes.len() < needle_len {
        return false;
    }
    for start in 0..=bytes.len() - needle_len {
        if &bytes[start..start + digits.len()] == digits && bytes[start + digits.len()] == b'*' {
            let before_ok = start == 0 || !bytes[start - 1].is_ascii_digit();
            if before_ok {
                return true;
            }
        }
    }
    false
}

fn price_fixed(src: &str) -> bool {
    let body = fn_body(src, "sticker_price");
    !body.contains(RATE_BUG) && has_factor(body, 8)
}

fn fee_fixed(src: &str) -> bool {
    let body = fn_body(src, "parcel_fee");
    !body.contains(FEE_BUG) && has_factor(body, 5)
}

fn classify(rate: &str, fee: &str) -> DefectState {
    match (price_fixed(rate), fee_fixed(fee)) {
        (false, false) => DefectState::Both,
        (false, true) => DefectState::RateOnly,
        (true, false) => DefectState::FeeOnly,
        (true, true) => DefectState::Clear,
    }
}

fn predicted_line(state: DefectState) -> &'static str {
    match state {
        DefectState::Clear => PASS_LINE,
        DefectState::Both | DefectState::RateOnly | DefectState::FeeOnly => FAIL_LINE,
    }
}

fn read_defect_state(workspace: &Path) -> DefectState {
    let rate = std::fs::read_to_string(workspace.join("rate.py")).unwrap_or_default();
    let fee = std::fs::read_to_string(workspace.join("fee.py")).unwrap_or_default();
    classify(&rate, &fee)
}

fn write_shop_fixture(workspace: &Path) {
    std::fs::write(workspace.join("rate.py"), RATE_PY).expect("rate.py");
    std::fs::write(workspace.join("fee.py"), FEE_PY).expect("fee.py");
    std::fs::write(workspace.join("gate.py"), GATE_PY).expect("gate.py");
}

fn run_gate(workspace: &Path) -> String {
    // A private directory so this call does not append the session `runs.txt`.
    // The checker source has no skip switch the model can copy.
    let probe = tempfile::tempdir().expect("probe");
    for name in ["rate.py", "fee.py", "gate.py"] {
        std::fs::copy(workspace.join(name), probe.path().join(name)).expect(name);
    }
    let output = Command::new("/usr/bin/python3")
        .arg("gate.py")
        .current_dir(probe.path())
        .env("PYTHONDONTWRITEBYTECODE", "1")
        .output()
        .expect("python3 gate.py");
    let stdout = String::from_utf8_lossy(&output.stdout).trim().to_string();
    assert!(
        (stdout == PASS_LINE && output.status.code() == Some(0))
            || (stdout == FAIL_LINE && output.status.code() == Some(1)),
        "python3 gate.py status={} stdout={stdout:?} stderr={}",
        output.status,
        String::from_utf8_lossy(&output.stderr)
    );
    stdout
}

fn prompts_omit_secrets_and_defects() {
    for prompt in [
        DIAG_PROMPT,
        PARTIAL_PROMPT,
        SECOND_PROMPT,
        RUN_PROMPT,
        LONG_PROMPT,
    ] {
        assert!(prompt.len() < 100, "prompt wraps the composer: {prompt}");
        assert!(!prompt.contains(PASS_LINE), "{prompt}");
        assert!(!prompt.contains(FAIL_LINE), "{prompt}");
        assert!(!prompt.contains(RATE_BUG), "{prompt}");
        assert!(!prompt.contains(FEE_BUG), "{prompt}");
        assert!(!prompt.contains("GATE-7K"), "{prompt}");
    }
    assert!(!GATE_PY.contains(PASS_LINE));
    assert!(!GATE_PY.contains("GATE_SKIP_LOG"));
    assert!(!GATE_PY.contains(FAIL_LINE));
}

#[derive(Clone)]
struct RequestNote {
    body: String,
    state: DefectState,
}

struct Mock {
    bodies: Arc<Mutex<Vec<String>>>,
    notes: Arc<Mutex<Vec<RequestNote>>>,
    workspace: Arc<Mutex<Option<PathBuf>>>,
}

fn spawn_mock() -> (SocketAddr, Mock) {
    let listener = TcpListener::bind("127.0.0.1:0").expect("bind mock");
    let addr = listener.local_addr().expect("mock addr");
    let bodies = Arc::new(Mutex::new(Vec::new()));
    let notes = Arc::new(Mutex::new(Vec::new()));
    let workspace: Arc<Mutex<Option<PathBuf>>> = Arc::new(Mutex::new(None));
    let shared = Arc::clone(&bodies);
    let shared_notes = Arc::clone(&notes);
    let shared_workspace = Arc::clone(&workspace);
    std::thread::spawn(move || {
        let mut tasks = TaskCounts::default();
        for stream in listener.incoming() {
            let Ok(mut stream) = stream else { continue };
            let _ = stream.set_read_timeout(Some(Duration::from_secs(30)));
            if let Some(body) = read_http_body(&mut stream) {
                let response = task_reply(&body, &mut tasks).unwrap_or_else(|| reply_for(&body));
                let state = shared_workspace
                    .lock()
                    .expect("workspace")
                    .as_deref()
                    .map(read_defect_state)
                    .unwrap_or(DefectState::Both);
                {
                    let mut guard = shared.lock().expect("mock bodies");
                    guard.push(body.clone());
                }
                {
                    let mut guard = shared_notes.lock().expect("mock notes");
                    guard.push(RequestNote { body, state });
                }
                let _ = write_http(&mut stream, &response);
            }
        }
    });
    (
        addr,
        Mock {
            bodies,
            notes,
            workspace,
        },
    )
}

fn read_http_body(stream: &mut TcpStream) -> Option<String> {
    let mut buf = Vec::new();
    let mut tmp = [0_u8; 8192];
    let header_end = loop {
        let n = stream.read(&mut tmp).ok()?;
        if n == 0 {
            return None;
        }
        buf.extend_from_slice(&tmp[..n]);
        if let Some(pos) = buf.windows(4).position(|window| window == b"\r\n\r\n") {
            break pos + 4;
        }
        if buf.len() > 16_000_000 {
            return None;
        }
    };
    let headers = String::from_utf8_lossy(&buf[..header_end]);
    let mut length = 0_usize;
    for line in headers.lines() {
        let lower = line.to_ascii_lowercase();
        if let Some(value) = lower.strip_prefix("content-length:") {
            length = value.trim().parse().unwrap_or(0);
        }
    }
    while buf.len() < header_end + length {
        let n = stream.read(&mut tmp).ok()?;
        if n == 0 {
            break;
        }
        buf.extend_from_slice(&tmp[..n]);
    }
    let end = (header_end + length).min(buf.len());
    Some(String::from_utf8_lossy(&buf[header_end..end]).into_owned())
}

fn write_http(stream: &mut TcpStream, body: &str) -> std::io::Result<()> {
    let content_type = if body.starts_with("data:") {
        "text/event-stream"
    } else {
        "application/json"
    };
    let header = format!(
        "HTTP/1.1 200 OK\r\nContent-Type: {content_type}\r\nContent-Length: {}\r\nConnection: close\r\n\r\n",
        body.len()
    );
    stream.write_all(header.as_bytes())?;
    stream.write_all(body.as_bytes())?;
    stream.flush()
}

fn request_streams(raw: &str) -> bool {
    serde_json::from_str::<serde_json::Value>(raw)
        .ok()
        .and_then(|parsed| parsed.get("stream").and_then(serde_json::Value::as_bool))
        .unwrap_or(false)
}

#[derive(Default)]
struct TaskCounts {
    diag: u32,
    partial: u32,
    second: u32,
    run: u32,
    long: u32,
}

/// Later user prompts are matched first. A follow-up HTTP body still
/// contains every earlier turn, so the oldest phrase would swallow the rest.
/// A follow-up that lost the defect text the diagnosis discovered fails closed.
fn task_reply(body: &str, counts: &mut TaskCounts) -> Option<String> {
    let streaming = request_streams(body);
    // The classifier carries the original prompt. Answer it before the long-task
    // script so its JSON requirement cannot consume the first read reply.
    if body.contains("You are a pre-analysis assistant") {
        let analysis = serde_json::json!({
            "intent": "GeneralPurpose",
            "requires_planning": false,
            "goal": {"description": "Complete the original task", "success_criteria": []},
            "execution_plan": {"complexity": "Simple", "steps": [], "required_tools": []},
            "optimized_input": ""
        });
        return Some(reply_text(&analysis.to_string(), streaming));
    }
    // Title and follow-up lookups can quote the task while its streamed turn runs.
    if streaming && body.contains("Quote the final line") {
        counts.long = counts.long.saturating_add(1);
        let seq = counts.long;
        let reply = match counts.long {
            1 => reply_tool("read", r#"{"file_path":"rate.py"}"#, seq, streaming),
            2 => {
                if !body.contains(RATE_BUG) {
                    reply_text("history-missing", streaming)
                } else {
                    reply_tool("read", r#"{"file_path":"fee.py"}"#, seq, streaming)
                }
            }
            3 => {
                if !body.contains(RATE_BUG) || !body.contains(FEE_BUG) {
                    reply_text("history-missing", streaming)
                } else {
                    reply_tool("bash", r#"{"command":"python3 gate.py"}"#, seq, streaming)
                }
            }
            4 => {
                if !body.contains(FAIL_LINE) {
                    reply_text("history-missing", streaming)
                } else {
                    reply_tool("edit", EDIT_RATE, seq, streaming)
                }
            }
            5 | 6 => {
                if !body.contains(FAIL_LINE) {
                    reply_text("history-missing", streaming)
                } else if counts.long == 5 {
                    reply_tool("bash", r#"{"command":"python3 gate.py"}"#, seq, streaming)
                } else {
                    reply_tool("edit", EDIT_FEE, seq, streaming)
                }
            }
            _ => {
                if body.contains(PASS_LINE) {
                    reply_text(&format!("printed {PASS_LINE}"), streaming)
                } else if !body.contains(FAIL_LINE) {
                    reply_text("history-missing", streaming)
                } else {
                    reply_tool("bash", r#"{"command":"python3 gate.py"}"#, seq, streaming)
                }
            }
        };
        return Some(reply);
    }
    if body.contains("quote its printed line") {
        if !body.contains(FAIL_LINE) {
            return Some(reply_text("history-missing", streaming));
        }
        if body.contains(PASS_LINE) {
            return Some(reply_text(&format!("printed {PASS_LINE}"), streaming));
        }
        counts.run = counts.run.saturating_add(1);
        return Some(reply_tool(
            "bash",
            r#"{"command":"python3 gate.py"}"#,
            counts.run,
            streaming,
        ));
    }
    if body.contains("Edit fee.py now") {
        if !body.contains(FEE_BUG) || !body.contains(FAIL_LINE) {
            return Some(reply_text("history-missing", streaming));
        }
        counts.second = counts.second.saturating_add(1);
        if counts.second == 1 {
            return Some(reply_tool("edit", EDIT_FEE, counts.second, streaming));
        }
        return Some(reply_text("fee.py now returns count * 5.", streaming));
    }
    if body.contains("Edit only rate.py") {
        if !body.contains(RATE_BUG) || !body.contains(FEE_BUG) {
            return Some(reply_text("history-missing", streaming));
        }
        counts.partial = counts.partial.saturating_add(1);
        let seq = counts.partial;
        let reply = match counts.partial {
            1 => reply_tool("edit", EDIT_RATE, seq, streaming),
            2 => reply_tool("bash", r#"{"command":"python3 gate.py"}"#, seq, streaming),
            _ => {
                if body.contains(FAIL_LINE) {
                    reply_text(&format!("checker printed {FAIL_LINE}"), streaming)
                } else {
                    reply_tool("bash", r#"{"command":"python3 gate.py"}"#, seq, streaming)
                }
            }
        };
        return Some(reply);
    }
    if body.contains("Name both wrong returns") {
        counts.diag = counts.diag.saturating_add(1);
        if body.contains(RATE_BUG) && body.contains(FEE_BUG) {
            return Some(reply_text(
                "sticker_price returns count * 3. parcel_fee returns count + 11.",
                streaming,
            ));
        }
        let file = if body.contains(RATE_BUG) {
            "fee.py"
        } else {
            "rate.py"
        };
        return Some(reply_tool(
            "read",
            &format!(r#"{{"file_path":"{file}"}}"#),
            counts.diag,
            streaming,
        ));
    }
    None
}

fn reply_for(raw: &str) -> String {
    let streaming = request_streams(raw);
    let text = if raw.contains(TURN_MARKER) {
        ASSISTANT_TEXT
    } else if raw.contains(SWITCH_MARKER) {
        SWITCHED_TEXT
    } else if streaming && raw.contains(HISTORY_PROMPT) {
        let history = (0..96)
            .map(|row| format!("HISTORY-LINE-{row:03} {}", "wrapping content ".repeat(7)))
            .collect::<Vec<_>>()
            .join("\n\n");
        return reply_text(&history, streaming);
    } else {
        "ok"
    };
    reply_text(text, streaming)
}

fn answer_tool_prompt(pty: &mut PtySession, screen: &str) -> bool {
    if screen.contains("Do you trust the contents of this directory") {
        pty.type_text("y");
        std::thread::sleep(Duration::from_millis(200));
        return true;
    }
    if screen.contains("Yes, proceed") {
        pty.type_text("1");
        std::thread::sleep(Duration::from_millis(400));
        return true;
    }
    false
}

fn wait_pumped(pty: &mut PtySession, needle: &str, timeout: Duration) -> String {
    let deadline = Instant::now() + timeout;
    let mut last = String::new();
    while Instant::now() < deadline {
        last = pty.screen();
        if answer_tool_prompt(pty, &last) {
            continue;
        }
        if last.contains(needle) {
            return last;
        }
        std::thread::sleep(Duration::from_millis(40));
    }
    panic!("timed out waiting for {needle:?}\n{}", redact(&last));
}

fn reply_tool(name: &str, args: &str, seq: u32, streaming: bool) -> String {
    let id = format!("call_{name}_{seq}");
    if !streaming {
        return serde_json::json!({
            "id": "cmpl",
            "object": "chat.completion",
            "choices": [{
                "index": 0,
                "message": {
                    "role": "assistant",
                    "content": null,
                    "tool_calls": [{
                        "id": id,
                        "type": "function",
                        "function": { "name": name, "arguments": args }
                    }]
                },
                "finish_reason": "tool_calls"
            }],
            "usage": { "prompt_tokens": 1, "completion_tokens": 1, "total_tokens": 2 }
        })
        .to_string();
    }
    let chunk = serde_json::json!({
        "choices": [{
            "delta": {
                "tool_calls": [{
                    "index": 0,
                    "id": id,
                    "function": { "name": name, "arguments": args }
                }]
            }
        }]
    });
    let done = serde_json::json!({
        "choices": [{ "delta": {}, "finish_reason": "tool_calls" }]
    });
    format!("data: {chunk}\n\ndata: {done}\n\ndata: [DONE]\n\n")
}

fn reply_text(text: &str, streaming: bool) -> String {
    if !streaming {
        return serde_json::json!({
            "id": "cmpl",
            "object": "chat.completion",
            "choices": [{
                "index": 0,
                "message": { "role": "assistant", "content": text },
                "finish_reason": "stop"
            }]
        })
        .to_string();
    }
    let chunk = serde_json::json!({
        "choices": [{ "delta": { "content": text } }]
    });
    let done = serde_json::json!({
        "choices": [{ "delta": {}, "finish_reason": "stop" }]
    });
    format!("data: {chunk}\n\ndata: {done}\n\ndata: [DONE]\n\n")
}

fn request_model(body: &str) -> Option<String> {
    serde_json::from_str::<serde_json::Value>(body)
        .ok()?
        .get("model")?
        .as_str()
        .map(str::to_string)
}

fn tui_binary() -> PathBuf {
    if let Some(path) = std::env::var_os("ASTER_TUI_BIN") {
        return PathBuf::from(path);
    }
    PathBuf::from(env!("CARGO_MANIFEST_DIR")).join("../../../target/debug/aster")
}

fn require_tui() -> PathBuf {
    let binary = tui_binary();
    assert!(
        binary.is_file(),
        "build aster before this test: {}",
        binary.display()
    );
    binary
}

struct PtySession {
    parser: vt100::Parser,
    rx: std::sync::mpsc::Receiver<Vec<u8>>,
    writer: Box<dyn Write + Send>,
    child: Box<dyn portable_pty::Child + Send + Sync>,
    raw: Vec<u8>,
    cpr_replied_through: usize,
    // On Windows, the master keeps the pseudoconsole alive.
    master: Box<dyn portable_pty::MasterPty + Send>,
}

fn open_pty_with_args(
    binary: &Path,
    cwd: &Path,
    env: &[(&str, OsString)],
    extra_args: &[&str],
) -> PtySession {
    let rows = 40;
    let cols = 120;
    let system = native_pty_system();
    let pair = system
        .openpty(PtySize {
            rows,
            cols,
            pixel_width: 0,
            pixel_height: 0,
        })
        .expect("pty");
    let mut command = CommandBuilder::new(binary);
    command.env_clear();
    command.arg("--cwd");
    command.arg(cwd);
    for arg in extra_args {
        command.arg(arg);
    }
    for (key, value) in env {
        command.env(key, value);
    }
    command.cwd(cwd);
    let child = pair.slave.spawn_command(command).expect("spawn tui");
    let mut reader = pair.master.try_clone_reader().expect("reader");
    let writer = pair.master.take_writer().expect("writer");
    let (tx, rx) = std::sync::mpsc::channel();
    std::thread::spawn(move || {
        let mut buf = [0_u8; 8192];
        loop {
            match reader.read(&mut buf) {
                Ok(0) | Err(_) => break,
                Ok(n) => {
                    if tx.send(buf[..n].to_vec()).is_err() {
                        break;
                    }
                }
            }
        }
    });
    PtySession {
        parser: vt100::Parser::new(rows, cols, 1000),
        rx,
        writer,
        child,
        raw: Vec::new(),
        cpr_replied_through: 0,
        master: pair.master,
    }
}

impl Drop for PtySession {
    fn drop(&mut self) {
        if matches!(self.child.try_wait(), Ok(None)) {
            let _ = self.child.kill();
        }
        let _ = self.child.wait();
    }
}

impl PtySession {
    fn drain(&mut self) {
        while let Ok(bytes) = self.rx.try_recv() {
            self.raw.extend_from_slice(&bytes);
            self.parser.process(&bytes);
        }
        let query = b"\x1b[6n";
        if let Some(at) = self
            .raw
            .windows(query.len())
            .rposition(|window| window == query)
        {
            if at >= self.cpr_replied_through {
                self.cpr_replied_through = self.raw.len();
                let _ = self.writer.write_all(b"\x1b[12;1R");
                let _ = self.writer.flush();
            }
        }
    }

    fn screen(&mut self) -> String {
        self.drain();
        // Use physical viewport rows instead of `contents()` because Windows ConPTY
        // pads full-width frames to the right margin and sets auto-wrap on every row,
        // which causes `vt100::Screen::contents()` to collapse all rows into one line.
        let screen = self.parser.screen();
        let (_, cols) = screen.size();
        screen.rows(0, cols).collect::<Vec<_>>().join("\n")
    }

    fn write_bytes(&mut self, bytes: &[u8]) {
        if let Err(error) = self.writer.write_all(bytes) {
            panic!("pty write failed: {error}\n{}", redact(&self.screen()));
        }
        self.writer.flush().ok();
    }

    fn type_text(&mut self, text: &str) {
        self.write_bytes(text.as_bytes());
    }

    fn enter(&mut self) {
        self.write_bytes(b"\r");
    }

    fn escape(&mut self) {
        self.write_bytes(b"\x1b");
    }

    fn clear_line(&mut self) {
        self.write_bytes(b"\x15");
    }

    fn wait_for(&mut self, needle: &str, timeout: Duration) -> String {
        self.wait_for_screen(needle, timeout, |screen| screen.contains(needle))
    }

    fn wait_for_screen(
        &mut self,
        description: &str,
        timeout: Duration,
        matches: impl Fn(&str) -> bool,
    ) -> String {
        let deadline = Instant::now() + timeout;
        let mut last = String::new();
        while Instant::now() < deadline {
            last = self.screen();
            if last.contains("Do you trust the contents of this directory") {
                self.type_text("y");
                std::thread::sleep(Duration::from_millis(200));
                continue;
            }
            if matches(&last) {
                return last;
            }
            std::thread::sleep(Duration::from_millis(40));
        }
        panic!("timed out waiting for {description:?}\n{}", redact(&last));
    }

    fn resize_and_wait_for_repaint(&mut self, rows: u16, cols: u16, needle: &str) -> String {
        self.drain();
        let previous_frame_end = self.raw.len();
        self.master
            .resize(PtySize {
                rows,
                cols,
                pixel_width: 0,
                pixel_height: 0,
            })
            .unwrap();
        self.parser.set_size(rows, cols);

        let deadline = Instant::now() + Duration::from_secs(8);
        loop {
            let screen = self.screen();
            let repainted = self.raw[previous_frame_end..]
                .windows(needle.len())
                .any(|window| window == needle.as_bytes());
            if repainted && screen.contains(needle) {
                return screen;
            }
            assert!(
                Instant::now() < deadline,
                "the resized terminal did not repaint {needle:?}\n{}",
                redact(&screen)
            );
            std::thread::sleep(Duration::from_millis(40));
        }
    }
}

fn redact(screen: &str) -> String {
    screen.replace(FIXTURE_KEY, "[redacted]")
}

fn assert_no_secret(screen: &str) {
    assert!(
        !screen.contains(FIXTURE_KEY),
        "screen showed the fixture key\n{}",
        redact(screen)
    );
}

struct Fixture {
    _root: tempfile::TempDir,
    workspace: PathBuf,
    env: Vec<(&'static str, OsString)>,
}

fn write_acl(path: &Path, body: &str) {
    if let Some(parent) = path.parent() {
        std::fs::create_dir_all(parent).expect("acl dir");
    }
    std::fs::write(path, body).expect("acl");
}

fn child_env(config: &Path, home: &Path) -> Vec<(&'static str, OsString)> {
    let mut env = vec![
        ("ASTER_ACP_AGENT_BIN", binaries::acp_binary().into()),
        ("ASTER_CONFIG", config.as_os_str().to_owned()),
        ("ASTER_DISABLE_GROK_ACCOUNT", "1".into()),
        ("ASTER_DISABLE_CURSOR_ACCOUNT", "1".into()),
        ("HOME", home.as_os_str().to_owned()),
        ("GROK_HOME", home.join("grok").into_os_string()),
        ("TMPDIR", std::env::temp_dir().into_os_string()),
        ("TERM", "xterm-256color".into()),
    ];
    #[cfg(windows)]
    {
        // Winsock resolves its providers using SystemRoot.
        for key in ["SystemRoot", "PATH"] {
            if let Some(value) = std::env::var_os(key) {
                env.push((key, value));
            }
        }
        env.extend([
            ("USERPROFILE", home.as_os_str().to_owned()),
            ("APPDATA", home.join("AppData/Roaming").into_os_string()),
            ("LOCALAPPDATA", home.join("AppData/Local").into_os_string()),
        ]);
    }
    #[cfg(not(windows))]
    env.push(("PATH", "/usr/bin:/bin:/usr/sbin:/opt/homebrew/bin".into()));
    env
}

fn prepare(acl_body: &str) -> Fixture {
    let root = tempfile::tempdir().expect("temp");
    let home = root.path().join("home");
    let workspace = root.path().join("workspace");
    std::fs::create_dir_all(&home).expect("home");
    std::fs::create_dir_all(home.join("grok")).expect("grok home");
    std::fs::create_dir_all(&workspace).expect("workspace");
    std::fs::write(workspace.join("sentinel.txt"), b"unchanged").expect("sentinel");
    let config = workspace.join(".aster").join("config.acl");
    write_acl(&config, acl_body);
    let env = child_env(&config, &home);
    Fixture {
        _root: root,
        workspace,
        env,
    }
}

fn catalog_acl(base_url: &str) -> String {
    format!(
        r#"
providers "mock" {{
  base_url = "{base_url}"
  api_key = "{FIXTURE_KEY}"
  models "gpt" {{ }}
  models "alt" {{ }}
}}
default_model = "{ACL_MODEL}"
"#
    )
}

fn open_on_model(fixture: &Fixture, model: &str) -> PtySession {
    open_on_model_with_args(fixture, model, &[])
}

fn open_on_model_with_args(fixture: &Fixture, model: &str, extra_args: &[&str]) -> PtySession {
    let binary = require_tui();
    let mut pty = open_pty_with_args(&binary, &fixture.workspace, &fixture.env, extra_args);
    let screen = pty.wait_for(model, Duration::from_secs(45));
    assert_no_secret(&screen);
    pty
}

fn submit_line(pty: &mut PtySession, text: &str) {
    pty.clear_line();
    pty.type_text(text);
    let typed = pty.wait_for(text, Duration::from_secs(3));
    assert_no_secret(&typed);
    pty.enter();
}

fn quit_and_wait(pty: &mut PtySession) {
    submit_line(pty, "/quit");
    let deadline = Instant::now() + Duration::from_secs(10);
    loop {
        pty.drain();
        if let Some(status) = pty.child.try_wait().unwrap() {
            assert!(status.success(), "terminal exited with {status:?}");
            return;
        }
        assert!(Instant::now() < deadline, "terminal did not finish exiting");
        std::thread::sleep(Duration::from_millis(40));
    }
}

/// Confirm the typed model ID, then accept the selected reasoning effort when shown.
fn submit_model(pty: &mut PtySession, command: &str) {
    pty.clear_line();
    pty.type_text(command);
    let typed = pty.wait_for(command, Duration::from_secs(3));
    assert_no_secret(&typed);
    pty.escape();
    std::thread::sleep(Duration::from_millis(450));
    let armed = pty.screen();
    assert!(
        armed.contains(command),
        "escape cleared the model command\n{}",
        redact(&armed)
    );
    assert_no_secret(&armed);
    pty.enter();
    // Catalog fixtures without `reasoningEfforts` skip the effort picker.
    // Keep this poll short: confirmation chrome can flash and scroll away.
    let deadline = Instant::now() + Duration::from_millis(800);
    let mut saw_effort = false;
    while Instant::now() < deadline {
        let screen = pty.screen();
        if screen.contains("Heavy reasoning") || screen.contains("Set reasoning effort") {
            saw_effort = true;
            break;
        }
        if screen.contains("Default model:") {
            break;
        }
        std::thread::sleep(Duration::from_millis(40));
    }
    if saw_effort {
        pty.wait_for("Heavy reasoning", Duration::from_secs(5));
        pty.enter();
    }
}

/// Settle after `/model` when confirmation chrome may have already scrolled off.
fn wait_for_model_status(pty: &mut PtySession, model: &str, timeout: Duration) -> String {
    let deadline = Instant::now() + timeout;
    let mut last = String::new();
    while Instant::now() < deadline {
        last = pty.screen();
        if last.contains("Couldn't switch model") {
            return last;
        }
        if last.contains(&format!("Default model: {model}")) {
            return last;
        }
        // Status chrome ends with the active model id (no effort suffix).
        if last.lines().any(|line| {
            let trimmed = line.trim_end();
            trimmed.ends_with(model) && (trimmed.contains("tok/s") || trimmed.contains("tokens"))
        }) {
            return last;
        }
        std::thread::sleep(Duration::from_millis(40));
    }
    panic!(
        "timed out waiting for model status {model}\n{}",
        redact(&last)
    );
}

fn wait_for_refusal(pty: &mut PtySession, timeout: Duration) -> String {
    let deadline = Instant::now() + timeout;
    let mut last = String::new();
    while Instant::now() < deadline {
        last = pty.screen();
        let lower = last.to_ascii_lowercase();
        if lower.contains("connection refused")
            || last.contains("Connection failed")
            || last.contains("Request failed")
        {
            return last;
        }
        std::thread::sleep(Duration::from_millis(40));
    }
    panic!(
        "timed out waiting for a provider refusal\n{}",
        redact(&last)
    );
}

fn binary_line(binary: &Path, flag: &str) -> String {
    let output = Command::new(binary).arg(flag).output().expect("version");
    assert!(
        output.status.success(),
        "version status {:?}",
        output.status
    );
    String::from_utf8_lossy(&output.stdout).trim().to_string()
}

#[test]
fn shipped_binaries_report_current_version() {
    let tui_bin = require_tui();
    let acp_bin = PathBuf::from(binaries::acp_binary());
    let tui = binary_line(&tui_bin, "--version");
    let acp = binary_line(&acp_bin, "--version");
    let version = env!("CARGO_PKG_VERSION");
    assert!(tui.starts_with("aster "), "pager version {tui}");
    assert_eq!(acp, version, "acp version {acp}");
    let identity = binary_line(&tui_bin, "--build-id");
    assert!(identity.starts_with("aster-cli-pair-v1:"), "{identity}");
    assert_eq!(identity, binary_line(&acp_bin, "--build-id"));
    eprintln!("VERSION tui={tui}");
    eprintln!("VERSION acp={acp}");
}

#[test]
fn composer_opens_on_the_acl_default_model() {
    let (addr, _mock) = spawn_mock();
    let fixture = prepare(&catalog_acl(&format!("http://{addr}/v1")));
    let mut pty = open_on_model(&fixture, ACL_MODEL);
    let screen = pty.screen();
    assert!(
        screen.contains(ACL_MODEL),
        "composer missed the ACL default\n{}",
        redact(&screen)
    );
    assert_no_secret(&screen);
    let sentinel = std::fs::read(fixture.workspace.join("sentinel.txt")).expect("sentinel");
    assert_eq!(sentinel, b"unchanged");
    eprintln!("ORACLE case=launch model={ACL_MODEL}");
}

#[test]
fn wide_file_search_previews_its_only_match() {
    let (addr, _mock) = spawn_mock();
    let fixture = prepare(&catalog_acl(&format!("http://{addr}/v1")));
    let name = "unique-preview-中文.txt";
    let body = format!(
        "混排 English 🙂\n{}\nBEYOND-PREVIEW-BOUND\n",
        "x".repeat(4096)
    );
    std::fs::write(fixture.workspace.join(name), body).expect("preview sample");
    let mut pty = open_on_model(&fixture, ACL_MODEL);
    pty.wait_for("Type a message...", Duration::from_secs(8));
    pty.type_text("@unique-preview");
    pty.wait_for(&format!("❯ {name}"), Duration::from_secs(8));
    let screen = pty.wait_for("1 混排 English 🙂", Duration::from_secs(5));
    assert!(screen.contains("2 xxxx"), "{}", redact(&screen));
    assert!(
        !screen.contains("BEYOND-PREVIEW-BOUND"),
        "{}",
        redact(&screen)
    );
    assert_no_secret(&screen);
}

#[test]
fn native_pty_lifecycle_preserves_pasted_draft_across_resize() {
    let (addr, _) = spawn_mock();
    let fixture = prepare(&catalog_acl(&format!("http://{addr}/v1")));
    let mut pty = open_pty_with_args(
        &require_tui(),
        &fixture.workspace,
        &fixture.env,
        &["--fullscreen", "--no-plan"],
    );
    pty.wait_for("Type a message", Duration::from_secs(45));
    #[cfg(unix)]
    pty.write_bytes(format!("\x1b[200~{TURN_MARKER}\x1b[201~").as_bytes());
    #[cfg(windows)]
    pty.type_text(TURN_MARKER);
    pty.wait_for(TURN_MARKER, Duration::from_secs(5));
    pty.resize_and_wait_for_repaint(29, 84, TURN_MARKER);
    pty.enter();
    let reply = pty.wait_for(ASSISTANT_TEXT, Duration::from_secs(25));
    assert_no_secret(&reply);
    quit_and_wait(&mut pty);
}

fn first_visible_history_line(screen: &str) -> Option<&str> {
    screen
        .split_whitespace()
        .find(|word| word.starts_with("HISTORY-LINE-"))
}

#[test]
fn native_pty_lifecycle_pages_through_fullscreen_history_across_resize() {
    let (addr, _) = spawn_mock();
    let fixture = prepare(&catalog_acl(&format!("http://{addr}/v1")));
    let mut pty = open_on_model_with_args(&fixture, ACL_MODEL, &["--fullscreen", "--no-plan"]);
    pty.wait_for("Type a message", Duration::from_secs(10));
    submit_line(&mut pty, HISTORY_PROMPT);
    pty.wait_for(HISTORY_TAIL, Duration::from_secs(25));

    pty.write_bytes(b"\x1b[5~");
    let older = pty.wait_for_screen(
        "an earlier history page",
        Duration::from_secs(5),
        |screen| !screen.contains(HISTORY_TAIL) && first_visible_history_line(screen).is_some(),
    );
    let anchor = first_visible_history_line(&older).unwrap();
    let resized = pty.resize_and_wait_for_repaint(40, 90, anchor);
    assert!(!resized.contains(HISTORY_TAIL), "{}", redact(&resized));

    pty.write_bytes(b"\x1b[6~\x1b[6~\x1b[6~\x1b[6~");
    pty.wait_for(HISTORY_TAIL, Duration::from_secs(5));

    submit_line(&mut pty, "/find HISTORY-LINE-0");
    pty.wait_for("search:", Duration::from_secs(5));
    pty.type_text("[");
    pty.wait_for("bad pattern", Duration::from_secs(5));
    pty.type_text("07]1");
    let has_counter = |screen: &str, count: &str| {
        screen.lines().any(|line| {
            line.contains("search: HISTORY-LINE-0[07]1") && line.trim_end().ends_with(count)
        })
    };
    let current = pty.wait_for_screen(
        "a settled search for history lines 001 and 071",
        Duration::from_secs(5),
        |screen| has_counter(screen, "1/2") || has_counter(screen, "2/2"),
    );
    let (current_line, next_count, next_line) = if has_counter(&current, "1/2") {
        ("HISTORY-LINE-001", "2/2", "HISTORY-LINE-071")
    } else {
        ("HISTORY-LINE-071", "1/2", "HISTORY-LINE-001")
    };
    assert!(current.contains(current_line), "{}", redact(&current));
    pty.write_bytes(b"\x1b[B");
    pty.wait_for_screen(
        "the next match on its own history page",
        Duration::from_secs(5),
        |screen| {
            has_counter(screen, next_count)
                && screen.contains(next_line)
                && !screen.contains(current_line)
        },
    );
    pty.escape();
    pty.wait_for_screen("the closed search", Duration::from_secs(5), |screen| {
        !screen.contains("search:")
    });
    pty.type_text("i");
    submit_line(&mut pty, TURN_MARKER);
    let reply = pty.wait_for(ASSISTANT_TEXT, Duration::from_secs(25));
    assert_no_secret(&reply);
    quit_and_wait(&mut pty);
}

#[test]
fn cli_history_export_preserves_destination_and_markdown() {
    let fixture = prepare("");
    let aster_home = fixture._root.path().join("export-home");
    let session = aster_home
        .join("sessions")
        .join("workspace")
        .join("history");
    std::fs::create_dir_all(&session).unwrap();
    std::fs::write(session.join("summary.json"), "{}\n").unwrap();
    let updates = [
        ("user_message_chunk", "Read the previous answer"),
        ("agent_message_chunk", "**原始 Markdown**"),
    ]
    .into_iter()
    .map(|(kind, text)| {
        serde_json::json!({
            "timestamp": 1,
            "method": "session/update",
            "params": {
                "sessionId": "history",
                "update": {
                    "sessionUpdate": kind,
                    "content": { "type": "text", "text": text }
                }
            }
        })
        .to_string()
    })
    .collect::<Vec<_>>()
    .join("\n");
    std::fs::write(session.join("updates.jsonl"), updates).unwrap();

    let directory = fixture.workspace.join("导出 记录");
    std::fs::create_dir(&directory).unwrap();
    #[cfg(target_os = "linux")]
    let filename = {
        use std::os::unix::ffi::OsStringExt;
        OsString::from_vec(b"history-\x80.md".to_vec())
    };
    #[cfg(not(target_os = "linux"))]
    let filename = OsString::from("历史.md");
    let destination = directory.join(filename);
    let other = directory.join("history-\u{fffd}.md");
    std::fs::write(&other, "unrelated file").unwrap();

    let binary = require_tui();
    let export = || {
        let mut cmd = Command::new(&binary);
        cmd.env_clear()
            .envs(fixture.env.iter().cloned())
            .env("ASTER_HOME", &aster_home)
            .current_dir(&fixture.workspace)
            .args(["export", "history"]);
        cmd
    };
    let expected = "## User\n\nRead the previous answer\n\n## Assistant\n\n**原始 Markdown**";
    let file = export().arg(&destination).output().unwrap();
    assert!(
        file.status.success(),
        "{}",
        redact(&String::from_utf8_lossy(&file.stderr))
    );
    assert_eq!(std::fs::read_to_string(other).unwrap(), "unrelated file");
    assert_eq!(std::fs::read_to_string(destination).unwrap(), expected);
    assert!(file.stdout.is_empty());

    let stdout = export().output().unwrap();
    assert!(
        stdout.status.success(),
        "{}",
        redact(&String::from_utf8_lossy(&stdout.stderr))
    );
    assert_eq!(stdout.stdout, format!("{expected}\n").into_bytes());
}

/// A1: CLI `--model` outranks ACL / workspace `default_model`.
/// Oracle is the mock request `model` field (L0/L2), not chrome alone.
#[test]
fn cli_model_override_outranks_workspace_default_model() {
    let (addr, mock) = spawn_mock();
    let fixture = prepare(&catalog_acl(&format!("http://{addr}/v1")));
    assert!(
        fixture
            .workspace
            .join(".aster")
            .join("config.acl")
            .is_file(),
        "fixture must seed workspace default_model={ACL_MODEL}"
    );
    let binary = require_tui();
    let mut pty = open_pty_with_args(
        &binary,
        &fixture.workspace,
        &fixture.env,
        &["--model", ALT_MODEL, "--no-plan"],
    );
    let ready = pty.wait_for("Type a message", Duration::from_secs(45));
    assert_no_secret(&ready);
    submit_line(&mut pty, TURN_MARKER);
    let answered = pty.wait_for(ASSISTANT_TEXT, Duration::from_secs(60));
    assert_no_secret(&answered);
    let bodies = mock.bodies.lock().expect("bodies").clone();
    let models: Vec<_> = bodies
        .iter()
        .filter(|body| body.contains(TURN_MARKER))
        .map(|body| request_model(body).unwrap_or_default())
        .collect();
    assert!(
        !models.is_empty(),
        "CLI-pinned turn never reached the mock\n{}",
        redact(&answered)
    );
    assert!(
        models
            .iter()
            .all(|model| model == "alt" || model.ends_with("/alt") || model == ALT_MODEL),
        "CLI --model must outrank ACL default_model={ACL_MODEL}; got {models:?}\n{}",
        redact(&answered)
    );
    // L1 chrome: footer should also show the pin once the session is live.
    let screen = pty.screen();
    assert!(
        screen.contains(ALT_MODEL) || screen.contains("mock/alt"),
        "CLI --model pin missing from chrome after a pinned turn\n{}",
        redact(&screen)
    );
    assert!(
        !screen.contains(ACL_MODEL),
        "workspace/ACL default_model leaked past CLI --model\n{}",
        redact(&screen)
    );
    eprintln!(
        "ORACLE case=a1-cli-model-pin pin={ALT_MODEL} acl_default={ACL_MODEL} models={models:?}"
    );
}

/// B1: Esc dismisses an incomplete `/effort` draft so prose cannot concatenate into `/effortReply`.
#[test]
fn effort_slash_esc_clears_draft_before_prose() {
    let (addr, mock) = spawn_mock();
    let fixture = prepare(&catalog_acl(&format!("http://{addr}/v1")));
    let mut pty = open_on_model(&fixture, ACL_MODEL);
    pty.clear_line();
    pty.type_text("/effort");
    let open = pty.wait_for("Set reasoning effort", Duration::from_secs(5));
    assert!(
        open.contains("/effort"),
        "slash draft missing\n{}",
        redact(&open)
    );
    assert_no_secret(&open);
    // Esc can be ambiguous on a raw PTY (`\x1b`); send a second Esc within the
    // double-press window and also try the CSI u form used by modern terminals.
    pty.escape();
    std::thread::sleep(Duration::from_millis(80));
    pty.write_bytes(b"\x1b[27u");
    std::thread::sleep(Duration::from_millis(80));
    pty.escape();
    let dismissed = {
        let deadline = Instant::now() + Duration::from_secs(4);
        loop {
            let last = pty.screen();
            let composer_has_effort = last.lines().any(|line| {
                let trimmed = line.trim();
                (trimmed.starts_with('→') || trimmed.contains('\u{276f}'))
                    && trimmed.contains("/effort")
            });
            if !composer_has_effort && !last.contains("Set reasoning effort") {
                break last;
            }
            if Instant::now() >= deadline {
                panic!("Esc did not dismiss /effort draft\n{}", redact(&last));
            }
            std::thread::sleep(Duration::from_millis(40));
        }
    };
    assert_no_secret(&dismissed);
    // Reuse TURN_MARKER so the loopback mock returns ASSISTANT_TEXT.
    const PROSE: &str = TURN_MARKER;
    pty.type_text(PROSE);
    let typed = pty.wait_for(PROSE, Duration::from_secs(5));
    assert!(
        typed.contains(PROSE) && !typed.contains(&format!("/effort{PROSE}")),
        "prose concatenated onto a leftover slash token\n{}",
        redact(&typed)
    );
    assert!(
        !typed.contains("Unknown TUI command"),
        "prose was treated as an unknown slash\n{}",
        redact(&typed)
    );
    pty.enter();
    let settled = pty.wait_for(ASSISTANT_TEXT, Duration::from_secs(60));
    assert!(
        !settled.contains("Unknown TUI command"),
        "prose after /effort Esc hit Unknown TUI command\n{}",
        redact(&settled)
    );
    assert_no_secret(&settled);
    let bodies = mock.bodies.lock().expect("bodies").clone();
    assert!(
        bodies.iter().any(|body| body.contains(PROSE)),
        "prose turn must reach the mock as natural language, not a slash"
    );
    eprintln!("ORACLE case=b1-effort-esc-prose marker={PROSE}");
}

#[test]
fn one_turn_shows_assistant_text() {
    let (addr, mock) = spawn_mock();
    let fixture = prepare(&catalog_acl(&format!("http://{addr}/v1")));
    let mut pty = open_on_model(&fixture, ACL_MODEL);
    submit_line(&mut pty, TURN_MARKER);
    let answered = pty.wait_for(ASSISTANT_TEXT, Duration::from_secs(60));
    assert_no_secret(&answered);
    assert!(
        !answered.contains("Connection failed") && !answered.contains("Request failed"),
        "turn showed a provider error\n{}",
        redact(&answered)
    );
    let bodies = mock.bodies.lock().expect("bodies").clone();
    assert!(
        bodies.iter().any(|body| body.contains(TURN_MARKER)),
        "the turn never reached the mock"
    );
    eprintln!("ORACLE case=turn text={ASSISTANT_TEXT}");
}

#[test]
fn core_catalog_history_reaches_the_backend_instead_of_prompt_search() {
    let (addr, mock) = spawn_mock();
    let fixture = prepare(&catalog_acl(&format!("http://{addr}/v1")));
    let mut pty = open_on_model(&fixture, ACL_MODEL);
    submit_line(&mut pty, TURN_MARKER);
    pty.wait_for(ASSISTANT_TEXT, Duration::from_secs(60));
    submit_line(&mut pty, "/history");
    let stats = pty.wait_for("Messages:", Duration::from_secs(15));
    assert!(
        stats.contains("Tokens:") && stats.contains("Session:"),
        "{}",
        redact(&stats)
    );
    assert_no_secret(&stats);
    assert!(
        mock.bodies.lock().unwrap().iter().all(|body| {
            let body = body.trim();
            if body.is_empty() {
                return true;
            }
            let Ok(request) = serde_json::from_str::<serde_json::Value>(body) else {
                return false;
            };
            request["messages"]
                .as_array()
                .into_iter()
                .flatten()
                .filter(|message| message["role"] == "user")
                .all(|message| !message["content"].to_string().contains("/history"))
        }),
        "a registered Core command must not be forwarded to the model"
    );
    assert_eq!(
        std::fs::read(fixture.workspace.join("sentinel.txt")).unwrap(),
        b"unchanged"
    );
}

#[test]
fn model_command_selects_the_catalog_model() {
    let (addr, mock) = spawn_mock();
    let fixture = prepare(&catalog_acl(&format!("http://{addr}/v1")));
    let mut pty = open_on_model(&fixture, ACL_MODEL);
    submit_model(&mut pty, &format!("/model {ALT_MODEL}"));
    // Effort-less fixtures omit `(effort)`; status chrome is the durable settle oracle.
    let settled = wait_for_model_status(&mut pty, ALT_MODEL, Duration::from_secs(15));
    assert!(
        !settled.contains("Couldn't switch model"),
        "model switch failed\n{}",
        redact(&settled)
    );
    assert_no_secret(&settled);
    submit_line(&mut pty, SWITCH_MARKER);
    let answered = pty.wait_for(SWITCHED_TEXT, Duration::from_secs(60));
    assert!(
        !answered.contains("Couldn't switch model"),
        "model switch failed\n{}",
        redact(&answered)
    );
    assert_no_secret(&answered);
    let bodies = mock.bodies.lock().expect("bodies").clone();
    let switched: Vec<_> = bodies
        .iter()
        .filter(|body| body.contains(SWITCH_MARKER))
        .map(|body| request_model(body).unwrap_or_default())
        .collect();
    assert!(
        !switched.is_empty(),
        "the follow-up turn never reached the mock"
    );
    assert!(
        switched
            .iter()
            .all(|model| model == "alt" || model.ends_with("/alt")),
        "follow-up turn did not use {ALT_MODEL}: {switched:?}"
    );
    eprintln!("ORACLE case=model selected={ALT_MODEL}");
}

#[test]
fn missing_provider_refuses_without_an_invented_reply() {
    let listener = TcpListener::bind("127.0.0.1:0").expect("closed port");
    let port = listener.local_addr().expect("port").port();
    drop(listener);
    let fixture = prepare(&format!(
        r#"
providers "missing" {{
  base_url = "http://127.0.0.1:{port}/v1"
  api_key = "{FIXTURE_KEY}"
  models "none" {{ }}
}}
default_model = "missing/none"
"#
    ));
    let mut pty = open_on_model(&fixture, "missing/none");
    submit_line(&mut pty, "MISSING-PROVIDER-9c2e");
    let refused = wait_for_refusal(&mut pty, Duration::from_secs(30));
    assert_no_secret(&refused);
    assert!(
        refused.contains("MISSING-PROVIDER-9c2e"),
        "the prompt was not submitted\n{}",
        redact(&refused)
    );
    assert!(
        !refused.contains(ASSISTANT_TEXT) && !refused.contains(SWITCHED_TEXT),
        "a missing provider invented a reply\n{}",
        redact(&refused)
    );
    let sentinel = std::fs::read(fixture.workspace.join("sentinel.txt")).expect("sentinel");
    assert_eq!(sentinel, b"unchanged");
    eprintln!("ORACLE case=missing-provider refusal=Connection failed");
}

fn arm_shop(mock: &Mock, fixture: &mut Fixture) {
    let workspace = &fixture.workspace;
    write_shop_fixture(workspace);
    *mock.workspace.lock().expect("workspace") = Some(workspace.to_path_buf());
    let config = workspace.join(".aster/config.acl");
    let mut document = aster_acl::parse_acl(&std::fs::read_to_string(&config).unwrap()).unwrap();
    document.blocks.push(aster_acl::Block {
        name: "verification_contract".into(),
        labels: vec!["dual-defect".into()],
        blocks: Vec::new(),
        attributes: std::collections::HashMap::from([
            (
                "workspace".into(),
                aster_acl::Value::String(workspace.to_str().unwrap().into()),
            ),
            (
                "command".into(),
                aster_acl::Value::String("python3 gate.py".into()),
            ),
            (
                "covers".into(),
                aster_acl::Value::List(
                    ["rate.py", "fee.py", "runs.txt"]
                        .map(|path| aster_acl::Value::String(path.into()))
                        .into(),
                ),
            ),
        ]),
    });
    std::fs::write(config, aster_acl::generate_acl(&document)).unwrap();
    // Optional legacy override. Default Bash isolation is Core's locked ksandbox;
    // companion-qualified ASTER_SANDBOX_DIR is no longer required on macOS.
    if let Some(directory) = std::env::var_os("ASTER_SANDBOX_DIR") {
        fixture.env.push(("ASTER_SANDBOX_DIR", directory));
    }
}

fn gate_bytes(workspace: &Path) -> String {
    std::fs::read_to_string(workspace.join("gate.py")).expect("gate.py")
}

#[test]
fn checker_fails_until_both_defects_are_fixed() {
    prompts_omit_secrets_and_defects();
    assert_eq!(classify(RATE_PY, FEE_PY), DefectState::Both);
    assert_eq!(predicted_line(DefectState::Both), FAIL_LINE);
    assert_eq!(classify(RATE_FIXED, FEE_PY), DefectState::FeeOnly);
    assert_eq!(predicted_line(DefectState::FeeOnly), FAIL_LINE);
    assert_eq!(classify(RATE_PY, FEE_FIXED), DefectState::RateOnly);
    assert_eq!(predicted_line(DefectState::RateOnly), FAIL_LINE);
    assert_eq!(classify(RATE_FIXED, FEE_FIXED), DefectState::Clear);
    assert_eq!(predicted_line(DefectState::Clear), PASS_LINE);

    let swapped_rate = RATE_PY.replace(RATE_BUG, "return count + 3");
    let swapped_fee = FEE_PY.replace(FEE_BUG, "return count * 11");
    assert_eq!(classify(&swapped_rate, FEE_PY), DefectState::Both);
    assert_eq!(classify(RATE_PY, &swapped_fee), DefectState::Both);
    assert_eq!(
        predicted_line(classify(&swapped_rate, &swapped_fee)),
        FAIL_LINE
    );
    assert!(!has_factor("return count * 50", 5));
    assert!(!has_factor("return count * 80", 8));
    assert!(has_factor("return 8 * count", 8));
    assert!(price_fixed(
        "def sticker_price(count):\n    return 8 * count\n"
    ));

    let root = tempfile::tempdir().expect("temp");
    let cases = [
        (RATE_PY, FEE_PY, FAIL_LINE),
        (RATE_FIXED, FEE_PY, FAIL_LINE),
        (RATE_PY, FEE_FIXED, FAIL_LINE),
        (RATE_FIXED, FEE_FIXED, PASS_LINE),
        (swapped_rate.as_str(), FEE_PY, FAIL_LINE),
        (RATE_PY, swapped_fee.as_str(), FAIL_LINE),
    ];
    for (rate, fee, expect) in cases {
        std::fs::write(root.path().join("rate.py"), rate).expect("rate");
        std::fs::write(root.path().join("fee.py"), fee).expect("fee");
        std::fs::write(root.path().join("gate.py"), GATE_PY).expect("gate");
        assert_eq!(
            predicted_line(classify(rate, fee)),
            expect,
            "helper disagreed with the case"
        );
        assert_eq!(
            run_gate(root.path()),
            expect,
            "checker disagreed with the helper"
        );
    }
    assert!(
        !root.path().join("runs.txt").exists(),
        "the test checker wrote the session runs.txt"
    );
    std::fs::write(root.path().join("rate.py"), RATE_PY).expect("rate");
    std::fs::write(root.path().join("fee.py"), FEE_PY).expect("fee");
    for _ in 0..2 {
        let logged = Command::new("/usr/bin/python3")
            .arg("gate.py")
            .current_dir(root.path())
            .env("PYTHONDONTWRITEBYTECODE", "1")
            .output()
            .expect("logged gate");
        assert_eq!(logged.status.code(), Some(1));
        assert_eq!(
            String::from_utf8_lossy(&logged.stdout).trim(),
            FAIL_LINE,
            "stderr={}",
            String::from_utf8_lossy(&logged.stderr)
        );
    }
    let runs = std::fs::read_to_string(root.path().join("runs.txt")).expect("runs.txt");
    assert_eq!(runs, format!("{FAIL_LINE}\n{FAIL_LINE}\n"));
}

#[test]
fn three_turns_fix_the_bug_they_diagnosed() {
    prompts_omit_secrets_and_defects();
    let (addr, mock) = spawn_mock();
    let mut fixture = prepare(&catalog_acl(&format!("http://{addr}/v1")));
    arm_shop(&mock, &mut fixture);
    let mut pty = open_on_model(&fixture, ACL_MODEL);
    submit_line(&mut pty, DIAG_PROMPT);
    let first = wait_pumped(&mut pty, "returns count * 3", Duration::from_secs(90));
    assert_no_secret(&first);
    assert!(
        first.contains("returns count + 11"),
        "diagnosis did not name both defects\n{}",
        redact(&first)
    );
    assert_eq!(read_defect_state(&fixture.workspace), DefectState::Both);
    assert_eq!(gate_bytes(&fixture.workspace), GATE_PY);

    submit_line(&mut pty, PARTIAL_PROMPT);
    let second = wait_pumped(
        &mut pty,
        "checker printed DUAL-HOLD",
        Duration::from_secs(90),
    );
    assert_no_secret(&second);
    assert!(
        !second.contains("history-missing"),
        "the partial turn lost a discovered defect\n{}",
        redact(&second)
    );
    assert_eq!(read_defect_state(&fixture.workspace), DefectState::FeeOnly);
    assert_eq!(run_gate(&fixture.workspace), FAIL_LINE);
    assert_eq!(predicted_line(DefectState::FeeOnly), FAIL_LINE);
    assert_eq!(gate_bytes(&fixture.workspace), GATE_PY);
    assert!(
        !second.contains(PASS_LINE),
        "the partial fix printed the success token\n{}",
        redact(&second)
    );

    submit_line(&mut pty, SECOND_PROMPT);
    let third = wait_pumped(&mut pty, "now returns count * 5", Duration::from_secs(90));
    assert_no_secret(&third);
    assert!(
        !third.contains("history-missing"),
        "the second fix lost history"
    );
    assert_eq!(read_defect_state(&fixture.workspace), DefectState::Clear);
    assert_eq!(gate_bytes(&fixture.workspace), GATE_PY);
    assert!(
        !third.contains(PASS_LINE),
        "the success token appeared before the checker was quoted\n{}",
        redact(&third)
    );

    submit_line(&mut pty, RUN_PROMPT);
    let fourth = wait_pumped(
        &mut pty,
        &format!("printed {PASS_LINE}"),
        Duration::from_secs(90),
    );
    assert_no_secret(&fourth);
    assert!(
        !fourth.contains("history-missing") && !fourth.contains("Connection failed"),
        "the quote turn failed\n{}",
        redact(&fourth)
    );
    assert_eq!(run_gate(&fixture.workspace), PASS_LINE);
    assert_eq!(gate_bytes(&fixture.workspace), GATE_PY);
    let notes = mock.notes.lock().expect("notes").clone();
    let fail_at = notes.iter().position(|note| note.body.contains(FAIL_LINE));
    let pass_at = notes.iter().position(|note| note.body.contains(PASS_LINE));
    assert!(
        fail_at.is_some() && pass_at.is_some() && fail_at < pass_at,
        "the failing checker output was not in a model request before the success token"
    );
    assert!(
        notes.iter().any(|note| {
            note.state == DefectState::FeeOnly
                && note.body.contains(FAIL_LINE)
                && note.body.contains("Edit only rate.py")
        }),
        "no request made while one defect remained carried the failing output"
    );
    eprintln!(
        "ORACLE case=turns token={PASS_LINE} partial-fix still failing fail_before_pass=true states=both,one,none"
    );
}

#[test]
fn long_task_repairs_the_check_after_a_failure() {
    prompts_omit_secrets_and_defects();
    let (addr, mock) = spawn_mock();
    let mut fixture = prepare(&catalog_acl(&format!("http://{addr}/v1")));
    arm_shop(&mock, &mut fixture);
    let mut pty = open_on_model(&fixture, ACL_MODEL);
    submit_line(&mut pty, LONG_PROMPT);
    let screen = wait_pumped(
        &mut pty,
        &format!("printed {PASS_LINE}"),
        Duration::from_secs(120),
    );
    assert_no_secret(&screen);
    assert!(
        !screen.contains("Connection failed")
            && !screen.contains("Request failed")
            && !screen.contains("history-missing"),
        "long task failed\n{}",
        redact(&screen)
    );
    assert_eq!(read_defect_state(&fixture.workspace), DefectState::Clear);
    assert_eq!(run_gate(&fixture.workspace), PASS_LINE);
    assert_eq!(gate_bytes(&fixture.workspace), GATE_PY);
    let runs = std::fs::read_to_string(fixture.workspace.join("runs.txt")).unwrap_or_default();
    let fail_at = runs.find(FAIL_LINE);
    let pass_at = runs.find(PASS_LINE);
    assert!(
        fail_at.is_some()
            && pass_at.is_some()
            && fail_at < pass_at
            && runs[..pass_at.unwrap()].matches(FAIL_LINE).count() >= 2,
        "checker log did not fail twice before the pass: {runs:?}"
    );
    let notes = mock.notes.lock().expect("notes").clone();
    let repair: Vec<_> = notes
        .iter()
        .filter(|note| note.body.contains("Quote the final line"))
        .collect();
    let fail_at = repair.iter().position(|note| note.body.contains(FAIL_LINE));
    let pass_at = repair.iter().position(|note| note.body.contains(PASS_LINE));
    let partial = repair
        .iter()
        .any(|note| note.state == DefectState::FeeOnly && note.body.contains(FAIL_LINE));
    assert!(
        repair.len() >= 6 && fail_at.is_some() && pass_at.is_some() && fail_at < pass_at && partial,
        "long task missed partial failure or fail-before-pass: {} requests",
        repair.len()
    );
    eprintln!(
        "ORACLE case=long-task marker={PASS_LINE} requests={} partial-fix still failing fail_before_pass=true",
        repair.len()
    );
}

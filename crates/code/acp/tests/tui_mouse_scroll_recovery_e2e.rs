#![cfg(all(test, unix))]

//! Hermetic end-to-end PTY verification for TUI history scrolling, interactive
//! component button clicks, in-place fullscreen clears (no `\x1b[2J` scrollback
//! pollution), split-pane edge/negative SGR mouse coordinates, focus-loss drag
//! latch cleanup, resize mouse-capture reassertion, and Unix `SIGCONT` recovery.

#[path = "support/binaries.rs"]
mod binaries;

use std::ffi::OsString;
use std::io::{Read, Write};
use std::net::{SocketAddr, TcpListener, TcpStream};
use std::path::{Path, PathBuf};
use std::time::{Duration, Instant};

use portable_pty::{native_pty_system, CommandBuilder, PtySize};

const ACL_MODEL: &str = "mock/gpt";
const ALT_MODEL: &str = "mock/alt";
const FIXTURE_KEY: &str = "hermetic-mouse-scroll-e2e-key";

fn spawn_mock() -> SocketAddr {
    let listener = TcpListener::bind("127.0.0.1:0").expect("bind mock");
    let addr = listener.local_addr().expect("addr");
    std::thread::spawn(move || {
        for stream in listener.incoming().flatten() {
            std::thread::spawn(move || handle_http(stream));
        }
    });
    addr
}

fn handle_http(mut stream: TcpStream) {
    let _ = stream.set_read_timeout(Some(Duration::from_secs(5)));
    let mut buf = Vec::new();
    let mut chunk = [0_u8; 4096];
    let mut header_end = None;
    let mut content_len = 0_usize;
    loop {
        match stream.read(&mut chunk) {
            Ok(0) | Err(_) => break,
            Ok(n) => {
                buf.extend_from_slice(&chunk[..n]);
                if header_end.is_none() {
                    if let Some(pos) = buf.windows(4).position(|w| w == b"\r\n\r\n") {
                        header_end = Some(pos + 4);
                        let headers = String::from_utf8_lossy(&buf[..pos]);
                        for line in headers.lines() {
                            if let Some((k, v)) = line.split_once(':') {
                                if k.trim().eq_ignore_ascii_case("content-length") {
                                    content_len = v.trim().parse().unwrap_or(0);
                                }
                            }
                        }
                    }
                }
                if let Some(end) = header_end {
                    if buf.len() >= end + content_len {
                        break;
                    }
                }
            }
        }
    }
    let lines = if String::from_utf8_lossy(&buf).contains("CHECK-CONTINUOUS-HISTORY") {
        "SECOND-REPLY".to_owned()
    } else {
        (1..=95)
            .map(|i| format!("HISTORY-LINE-{i:03} content for mouse scroll and click verification"))
            .collect::<Vec<_>>()
            .join("\n")
    };
    let chunk1 = serde_json::json!({
        "id": "chatcmpl-mouse-recovery-1",
        "object": "chat.completion.chunk",
        "choices": [{
            "index": 0,
            "delta": { "role": "assistant", "content": lines },
            "finish_reason": null
        }],
        "usage": {
            "prompt_tokens": 1200,
            "completion_tokens": 800,
            "total_tokens": 2000
        }
    });
    let chunk2 = serde_json::json!({
        "id": "chatcmpl-mouse-recovery-1",
        "object": "chat.completion.chunk",
        "choices": [{
            "index": 0,
            "delta": {},
            "finish_reason": "stop"
        }],
        "usage": {
            "prompt_tokens": 1200,
            "completion_tokens": 800,
            "total_tokens": 2000
        }
    });
    let body = format!("data: {chunk1}\n\ndata: {chunk2}\n\ndata: [DONE]\n\n");
    let resp = format!(
        "HTTP/1.1 200 OK\r\nContent-Type: text/event-stream\r\nContent-Length: {}\r\nConnection: close\r\n\r\n{}",
        body.len(),
        body
    );
    let _ = stream.write_all(resp.as_bytes());
    let _ = stream.flush();
}

fn tui_binary() -> PathBuf {
    if let Some(path) = std::env::var_os("ASTER_TUI_BIN") {
        return PathBuf::from(path);
    }
    PathBuf::from(env!("CARGO_MANIFEST_DIR")).join("../../../target/debug/aster")
}

struct PtySession {
    parser: vt100::Parser,
    rx: std::sync::mpsc::Receiver<Vec<u8>>,
    writer: Box<dyn Write + Send>,
    child: Box<dyn portable_pty::Child + Send + Sync>,
    raw: Vec<u8>,
    cpr_replied_through: usize,
    kkp_replied_through: usize,
    xt_replied_through: usize,
    master: Box<dyn portable_pty::MasterPty + Send>,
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
    fn open(binary: &Path, cwd: &Path, env: &[(&str, OsString)], rows: u16, cols: u16) -> Self {
        let system = native_pty_system();
        let pair = system
            .openpty(PtySize {
                rows,
                cols,
                pixel_width: 0,
                pixel_height: 0,
            })
            .expect("openpty");
        let mut cmd = CommandBuilder::new(binary);
        cmd.env_clear();
        cmd.arg("--cwd");
        cmd.arg(cwd);
        for (k, v) in env {
            cmd.env(k, v);
        }
        cmd.cwd(cwd);
        let child = pair.slave.spawn_command(cmd).expect("spawn tui");
        let mut reader = pair.master.try_clone_reader().expect("reader");
        let writer = pair.master.take_writer().expect("writer");
        let (tx, rx) = std::sync::mpsc::channel();
        std::thread::spawn(move || {
            let mut buf = [0_u8; 8192];
            while let Ok(n) = reader.read(&mut buf) {
                if n == 0 {
                    break;
                }
                if tx.send(buf[..n].to_vec()).is_err() {
                    break;
                }
            }
        });
        Self {
            parser: vt100::Parser::new(rows, cols, 0),
            rx,
            writer,
            child,
            raw: Vec::new(),
            cpr_replied_through: 0,
            kkp_replied_through: 0,
            xt_replied_through: 0,
            master: pair.master,
        }
    }

    fn drain(&mut self) {
        while let Ok(chunk) = self.rx.try_recv() {
            self.raw.extend_from_slice(&chunk);
            self.parser.process(&chunk);
            self.reply_terminal_queries();
        }
    }

    fn pump(&mut self, wait: Duration) {
        if let Ok(chunk) = self.rx.recv_timeout(wait) {
            self.raw.extend_from_slice(&chunk);
            self.parser.process(&chunk);
            self.reply_terminal_queries();
        }
        self.drain();
    }

    fn reply_terminal_queries(&mut self) {
        let tail = &self.raw[self.cpr_replied_through..];
        let cpr_count = tail.windows(4).filter(|w| *w == b"\x1b[6n").count();
        if cpr_count > 0 {
            self.cpr_replied_through = self.raw.len();
            let (r, c) = self.parser.screen().cursor_position();
            for _ in 0..cpr_count {
                let _ = write!(self.writer, "\x1b[{};{}R", r + 1, c + 1);
            }
            let _ = self.writer.flush();
        }
        let kkp_tail = &self.raw[self.kkp_replied_through..];
        if kkp_tail.windows(4).any(|w| w == b"\x1b[?u") {
            self.kkp_replied_through = self.raw.len();
            let _ = self.writer.write_all(b"\x1b[?0u\x1b[?1;2c");
            let _ = self.writer.flush();
        }
        let xt_tail = &self.raw[self.xt_replied_through..];
        if xt_tail.windows(5).any(|w| w == b"\x1b[>0q") {
            self.xt_replied_through = self.raw.len();
            let _ = self.writer.write_all(b"\x1bP>|iTerm2 3.7.7\x1b\\");
            let _ = self.writer.flush();
        }
    }

    fn send(&mut self, bytes: &[u8]) {
        self.writer.write_all(bytes).expect("write pty");
        self.writer.flush().expect("flush pty");
    }

    fn sgr_click(&mut self, col_1: u16, row_1: u16) {
        let down = format!("\x1b[<0;{col_1};{row_1}M");
        let up = format!("\x1b[<0;{col_1};{row_1}m");
        self.send(down.as_bytes());
        self.pump(Duration::from_millis(30));
        self.send(up.as_bytes());
    }

    fn sgr_wheel_up(&mut self, col_1: u16, row_1: u16, notches: usize) {
        let seq = format!("\x1b[<64;{col_1};{row_1}M");
        for _ in 0..notches {
            self.send(seq.as_bytes());
            self.pump(Duration::from_millis(12));
        }
    }

    fn sgr_wheel_down(&mut self, col_1: u16, row_1: u16, notches: usize) {
        let seq = format!("\x1b[<65;{col_1};{row_1}M");
        for _ in 0..notches {
            self.send(seq.as_bytes());
            self.pump(Duration::from_millis(12));
        }
    }

    fn resize(&mut self, rows: u16, cols: u16) {
        self.master
            .resize(PtySize {
                rows,
                cols,
                pixel_width: 0,
                pixel_height: 0,
            })
            .expect("resize pty");
        self.parser.set_size(rows, cols);
    }

    fn screen(&self) -> String {
        self.parser.screen().contents()
    }

    fn find_needle_1based(&self, needle: &str) -> Option<(u16, u16)> {
        let screen = self.parser.screen();
        let (rows, cols) = screen.size();
        for r in 0..rows {
            let mut line = String::new();
            let mut byte_to_col = Vec::new();
            for c in 0..cols {
                if let Some(cell) = screen.cell(r, c) {
                    if cell.is_wide_continuation() {
                        continue;
                    }
                    let txt = cell.contents();
                    let s = if txt.is_empty() { " " } else { txt.as_str() };
                    for _ in s.bytes() {
                        byte_to_col.push(c);
                    }
                    line.push_str(s);
                }
            }
            if let Some(idx) = line.find(needle) {
                if let Some(&col) = byte_to_col.get(idx) {
                    return Some((col + 1, r + 1));
                }
            }
        }
        None
    }

    fn wait_for(&mut self, needle: &str, timeout: Duration) {
        let deadline = Instant::now() + timeout;
        while Instant::now() < deadline {
            self.pump(Duration::from_millis(40));
            if self.screen().contains(needle) {
                return;
            }
        }
        panic!(
            "timed out waiting for {needle:?}\nscreen:\n{}",
            self.screen()
        );
    }

    fn wait_until<F: FnMut(&Self) -> bool>(&mut self, mut pred: F, desc: &str, timeout: Duration) {
        let deadline = Instant::now() + timeout;
        while Instant::now() < deadline {
            self.pump(Duration::from_millis(40));
            if pred(self) {
                return;
            }
        }
        panic!("timed out waiting for {desc}\nscreen:\n{}", self.screen());
    }

    fn wait_for_raw_since(&mut self, offset: usize, needle: &[u8], timeout: Duration) {
        let deadline = Instant::now() + timeout;
        while Instant::now() < deadline {
            self.pump(Duration::from_millis(40));
            if self.raw[offset..]
                .windows(needle.len())
                .any(|w| w == needle)
            {
                return;
            }
        }
        panic!(
            "timed out waiting for raw sequence {:?} after offset {offset}",
            String::from_utf8_lossy(needle)
        );
    }
}

fn write_acl(home: &Path, workspace: &Path, endpoint: &str) -> PathBuf {
    let dir = home.join(".aster");
    std::fs::create_dir_all(&dir).expect("create .aster");
    std::fs::write(
        dir.join("config.toml"),
        "[ui]\ncompact_mode = true\nmax_thoughts_width = 120\n",
    )
    .expect("write config.toml");
    let config = dir.join("config.acl");
    let content = format!(
        r#"providers "mock" {{
  base_url = "{endpoint}"
  api_key = "{FIXTURE_KEY}"
  models "gpt" {{
    limit = {{ context = 128000, output = 4096 }}
  }}
  models "alt" {{
    limit = {{ context = 128000, output = 4096 }}
  }}
}}
default_model = "{ACL_MODEL}"
"#,
    );
    std::fs::write(&config, content).expect("write config.acl");
    let _ = workspace;
    config
}

#[test]
fn fullscreen_mouse_scroll_clicks_clear_resize_and_sigcont_recover_end_to_end() {
    let tui_bin = tui_binary();
    if !tui_bin.is_file() {
        panic!(
            "missing aster binary at {}; run `cargo build --locked -p aster` first",
            tui_bin.display()
        );
    }

    let root = tempfile::tempdir().expect("tempdir");
    let workspace = root.path().join("workspace");
    let home = root.path().join("home");
    std::fs::create_dir_all(&workspace).expect("ws");
    std::fs::create_dir_all(&home).expect("home");
    let addr = spawn_mock();
    let config = write_acl(&home, &workspace, &format!("http://{addr}/v1"));
    let env = vec![
        ("HOME", home.as_os_str().to_os_string()),
        ("ASTER_HOME", home.join(".aster").into_os_string()),
        ("ASTER_CONFIG", config.into_os_string()),
        ("ASTER_ACP_BIN", OsString::from(binaries::acp_binary())),
        ("ASTER_DISABLE_CODEX_ACCOUNT", OsString::from("1")),
        ("TERM", OsString::from("xterm-256color")),
        ("TERM_PROGRAM", OsString::from("iTerm.app")),
        ("TERM_PROGRAM_VERSION", OsString::from("3.7.7")),
        ("TMPDIR", root.path().as_os_str().to_os_string()),
        ("PATH", std::env::var_os("PATH").unwrap_or_default()),
    ];

    let mut pty = PtySession::open(&tui_bin, &workspace, &env, 34, 88);
    pty.wait_for("Type a message...", Duration::from_secs(30));

    // Startup must enter alternate screen and enable full SGR mouse capture.
    assert!(pty.raw.windows(8).any(|w| w == b"\x1b[?1049h"));
    assert!(pty.raw.windows(8).any(|w| w == b"\x1b[?1000h"));
    assert!(pty.raw.windows(8).any(|w| w == b"\x1b[?1006h"));

    // Generate a 95-line assistant turn so scrollback overflows a 34-row split pane.
    pty.send(b"scroll recovery test\r");
    pty.wait_for("HISTORY-LINE-095", Duration::from_secs(20));

    pty.wait_for(":commands", Duration::from_secs(5));
    let (col, row) = pty.find_needle_1based(":commands").expect("command hint");
    assert_eq!(row, 34);
    assert_eq!(pty.find_needle_1based("Σ").unwrap().1, row - 1);
    pty.sgr_click(col + 1, row);
    pty.wait_for("Commands", Duration::from_secs(5));
    pty.send(b"\x1b");
    pty.wait_until(
        |p| !p.screen().contains("Commands"),
        "palette closed",
        Duration::from_secs(5),
    );

    // Drag from the inside edge of the scrollbar gutter, then release over content.
    pty.send(b"\x1b[<0;87;20M");
    pty.pump(Duration::from_millis(100));
    pty.send(b"\x1b[<32;86;2M\x1b[<0;86;2m");
    // PTY reads can split a repaint between the first history row and the footer.
    pty.wait_until(
        |p| p.screen().contains("HISTORY-LINE-001") && p.find_needle_1based("▼").is_some(),
        "first history line and follow pill after drag",
        Duration::from_secs(5),
    );
    let (_, follow_row) = pty.find_needle_1based("▼").expect("follow pill after drag");
    pty.sgr_click(88, follow_row - 1);
    pty.wait_for("HISTORY-LINE-095", Duration::from_secs(5));

    // 1. SGR wheel UP scrolls off tail; edge-coordinate (0,0) wheel also scrolls cleanly.
    pty.sgr_wheel_up(44, 14, 10);
    pty.wait_until(
        |p| !p.screen().contains("HISTORY-LINE-095") && p.screen().contains("▼"),
        "SGR wheel UP to scroll history off tail",
        Duration::from_secs(5),
    );
    let before_zero_wheel = pty.screen();
    pty.send(b"\x1b[<64;0;0M");
    pty.send(b"\x1b[<64;0;0M");
    pty.wait_until(
        |p| p.screen() != before_zero_wheel,
        "edge (0,0) SGR wheel UP to keep scrolling",
        Duration::from_secs(5),
    );
    let before_down_wheel = pty.screen();
    pty.sgr_wheel_down(44, 14, 4);
    pty.wait_until(
        |p| p.screen() != before_down_wheel,
        "SGR wheel DOWN to scroll back toward tail",
        Duration::from_secs(5),
    );

    // 2. Click follow pill `▼` returns to tail.
    let (pill_col, pill_row) = pty.find_needle_1based("▼").expect("follow pill");
    // A wheel event leaves the pointer on the previously clicked track.
    let after_scroll = pty.raw.len();
    pty.send(b"\x1b[<35;1;1M");
    pty.wait_for_raw_since(after_scroll, b"\x1b]22;default", Duration::from_secs(4));
    let before_hover = pty.raw.len();
    pty.send(format!("\x1b[<35;{pill_col};{pill_row}M").as_bytes());
    pty.wait_for_raw_since(before_hover, b"\x1b]22;pointer", Duration::from_secs(4));
    let before_leave = pty.raw.len();
    pty.send(b"\x1b[<35;1;1M");
    pty.wait_for_raw_since(before_leave, b"\x1b]22;default", Duration::from_secs(4));
    pty.sgr_click(pill_col, pill_row);
    pty.wait_for("HISTORY-LINE-095", Duration::from_secs(5));

    // 3. Header button click (Context meter `1.2K / 128K` in <100-col pane) opens modal.
    let (ctx_col, ctx_row) = pty
        .find_needle_1based("1.2K / 128K")
        .or_else(|| pty.find_needle_1based("128K"))
        .expect("header context button");
    pty.sgr_click(ctx_col, ctx_row);
    pty.wait_for("Context", Duration::from_secs(5));
    pty.send(b"\x1b");
    pty.wait_until(
        |p| p.screen().contains("HISTORY-LINE-095"),
        "Context modal closed",
        Duration::from_secs(5),
    );

    // 4. Split-pane drag release with negative coordinate + FocusLost must NOT wedge clicks/scroll.
    pty.send(b"\x1b[<0;20;14M");
    pty.pump(Duration::from_millis(30));
    pty.send(b"\x1b[<0;-2;14m");
    pty.pump(Duration::from_millis(30));
    pty.send(b"\x1b[O");
    pty.pump(Duration::from_millis(50));
    pty.send(b"\x1b[I");
    pty.pump(Duration::from_millis(50));

    // 5. Resize must re-assert mouse capture and use in-place clear (NEVER `\x1b[2J` ED 2).
    let before_resize = pty.raw.len();
    pty.resize(30, 84);
    pty.wait_for_raw_since(before_resize, b"\x1b[?1006h", Duration::from_secs(5));
    pty.pump(Duration::from_millis(120));
    let resize_bytes = &pty.raw[before_resize..];
    assert!(
        !resize_bytes.windows(4).any(|w| w == b"\x1b[2J"),
        "fullscreen resize must not emit ED 2 (\\x1b[2J), which pushes frames into iTerm2 scrollback"
    );

    // 6. Unix SIGCONT must re-assert alternate screen + SGR mouse capture and keep scroll/clicks alive.
    let before_sigcont = pty.raw.len();
    let pid = pty.child.process_id().expect("child pid");
    let status = std::process::Command::new("kill")
        .args(["-CONT", &pid.to_string()])
        .status()
        .expect("spawn kill -CONT");
    assert!(status.success(), "kill -CONT must succeed");
    pty.wait_for_raw_since(before_sigcont, b"\x1b[?1049h", Duration::from_secs(5));
    pty.wait_for_raw_since(before_sigcont, b"\x1b[?1006h", Duration::from_secs(5));
    let sigcont_bytes = &pty.raw[before_sigcont..];
    assert!(
        !sigcont_bytes.windows(4).any(|w| w == b"\x1b[2J"),
        "SIGCONT repaint must not emit ED 2 (\\x1b[2J)"
    );

    // Verify scrolling and component clicks still work after Resize + FocusLost + SIGCONT.
    pty.sgr_wheel_up(40, 12, 10);
    pty.wait_until(
        |p| !p.screen().contains("HISTORY-LINE-095") && p.screen().contains("▼"),
        "SGR wheel UP after SIGCONT",
        Duration::from_secs(5),
    );
    let (pill_col, pill_row) = pty.find_needle_1based("▼").expect("pill after SIGCONT");
    pty.sgr_click(pill_col, pill_row);
    pty.wait_for("HISTORY-LINE-095", Duration::from_secs(5));

    // A short new turn must leave the preceding answer visible and scrollable.
    pty.send(b"CHECK-CONTINUOUS-HISTORY\r");
    pty.wait_for("SECOND-REPLY", Duration::from_secs(20));
    assert!(
        pty.screen().contains("HISTORY-LINE-095"),
        "{}",
        pty.screen()
    );
    pty.sgr_wheel_up(40, 12, 120);
    pty.wait_for("scroll recovery test", Duration::from_secs(5));
    pty.wait_for("HISTORY-LINE-001", Duration::from_secs(5));
    pty.sgr_wheel_down(40, 12, 120);
    pty.wait_for("SECOND-REPLY", Duration::from_secs(5));
    assert_eq!(
        pty.find_needle_1based(":commands").unwrap().1,
        pty.parser.screen().size().0
    );

    // Slash completions fill the prompt. Only Enter changes the active model.
    pty.send(b"/model");
    pty.wait_for("Switch the active model", Duration::from_secs(5));
    let (slash_col, slash_row) = pty
        .find_needle_1based("/model")
        .expect("slash /model popup row");
    pty.sgr_click(slash_col, slash_row);
    pty.wait_for(ALT_MODEL, Duration::from_secs(5));
    let (alt_col, alt_row) = pty.find_needle_1based(ALT_MODEL).expect("alt model row");
    pty.sgr_click(alt_col, alt_row);
    let timeout = Duration::from_secs(5);
    pty.wait_for(&format!("/model {ALT_MODEL}"), timeout);
    pty.send(b"\r");
    pty.wait_until(
        |p| {
            let screen = p.screen();
            screen
                .lines()
                .any(|line| line.contains('Σ') && line.contains(ALT_MODEL))
                && !screen.contains("/model mock/alt")
                && !screen.contains("Select model")
        },
        "confirmed model appears in the status bar and the completion closes",
        timeout,
    );

    // A one-line dashboard must not skip fields or lose its tab controls.
    pty.send(b"/session-info\r");
    pty.wait_for("click or drag to copy", timeout);
    pty.resize(8, 24);
    pty.wait_for("↑  Session info", timeout);
    pty.wait_for("Title:", timeout);
    let (col, row) = pty.find_needle_1based("Title:").expect("first field");
    pty.sgr_wheel_down(col, row, 1);
    pty.wait_for("Shell version:", timeout);
    pty.sgr_wheel_up(col, row, 1);
    pty.wait_for("Title:", timeout);
    let (col, row) = pty.find_needle_1based("Tab").expect("compact footer");
    pty.sgr_click(col, row);
    pty.wait_for("↓  Context usage", timeout);
    let (col, row) = pty.find_needle_1based("↓  Context usage").unwrap();
    pty.sgr_click(col, row);
    pty.wait_for("Usage limit", timeout);

    pty.send(b"\x1b");
    pty.wait_until(
        |p| !p.screen().contains("Usage limit"),
        "usage closed",
        timeout,
    );
    pty.resize(34, 88);
    pty.wait_for(":commands", timeout);
    pty.send(b"/settings\r");
    pty.wait_for("Default screen mode", timeout);
    pty.resize(8, 24);
    pty.wait_for("F2/Esc", timeout);
    pty.wait_for("Compact mode", timeout);
    let (x, y) = pty.find_needle_1based("↓").expect("next setting");
    pty.sgr_click(x, y);
    pty.wait_for("Fullscreen", timeout);
    let (x, y) = pty.find_needle_1based("Fullscreen").expect("wrapped value");
    pty.sgr_wheel_up(x, y, 1);
    pty.wait_for("Compact mode", timeout);
    let (x, y) = pty.find_needle_1based("F2/Esc").expect("settings close");
    pty.sgr_click(x, y);
    pty.wait_until(
        |p| !p.screen().contains("Settings"),
        "settings closed",
        timeout,
    );
}

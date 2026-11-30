//! Hermetic MCP CLI regressions. Every network request stays on loopback.

use std::collections::HashMap;
use std::io::{Read, Write};
use std::net::{Shutdown, TcpListener, TcpStream};
use std::path::{Path, PathBuf};
use std::process::{Command, ExitStatus, Stdio};
use std::sync::atomic::{AtomicBool, Ordering};
use std::sync::{Arc, Mutex};
use std::thread::JoinHandle;
use std::time::{Duration, Instant};

const REQUEST_TIMEOUT: Duration = Duration::from_secs(20);

struct Isolated {
    _root: tempfile::TempDir,
    home: PathBuf,
    grok_home: PathBuf,
    workspace: PathBuf,
}

impl Isolated {
    fn new() -> Self {
        let root = tempfile::tempdir().expect("temporary CLI root");
        let home = root.path().join("home");
        let grok_home = home.join(".grok");
        let workspace = root.path().join("project 空格");
        std::fs::create_dir_all(&grok_home).expect("isolated home");
        std::fs::create_dir_all(&workspace).expect("isolated workspace");
        Self {
            _root: root,
            home,
            grok_home,
            workspace,
        }
    }
}

struct Captured {
    status: ExitStatus,
    stdout: String,
    stderr: String,
}

impl Captured {
    fn combined(&self) -> String {
        format!("{}\n{}", self.stdout, self.stderr)
    }

    fn assert_success(&self) {
        assert!(self.status.success(), "CLI failed:\n{}", self.combined());
    }

    fn json(&self) -> serde_json::Value {
        serde_json::from_str(&self.stdout)
            .unwrap_or_else(|error| panic!("invalid CLI JSON ({error}):\n{}", self.combined()))
    }
}

fn aster() -> PathBuf {
    std::env::var_os("ASTER_TUI_BIN")
        .map(PathBuf::from)
        .unwrap_or_else(|| PathBuf::from(env!("CARGO_BIN_EXE_aster")))
}

fn run_aster(isolated: &Isolated, args: &[&str]) -> Captured {
    let mut command = Command::new(aster());
    command
        .args(args)
        .current_dir(&isolated.workspace)
        .env_clear()
        .env("HOME", &isolated.home)
        .env("USERPROFILE", &isolated.home)
        .env("GROK_HOME", &isolated.grok_home)
        .env("ASTER_HOME", &isolated.grok_home)
        .env("ASTER_DISABLE_GROK_ACCOUNT", "1")
        .env("ASTER_DISABLE_CURSOR_ACCOUNT", "1")
        .env("GROK_MANAGED_CONFIG", "0")
        .env("PATH", std::env::var_os("PATH").unwrap_or_default())
        .env("TERM", "xterm-256color")
        .stdin(Stdio::null())
        .stdout(Stdio::piped())
        .stderr(Stdio::piped());
    if let Some(path) = std::env::var_os("TMPDIR") {
        command.env("TMPDIR", path);
    }

    let mut child = command.spawn().expect("spawn aster");
    let deadline = Instant::now() + REQUEST_TIMEOUT;
    let status = loop {
        match child.try_wait().expect("poll aster") {
            Some(status) => break status,
            None if Instant::now() < deadline => {
                std::thread::sleep(Duration::from_millis(20));
            }
            None => {
                child.kill().expect("kill timed-out aster");
                panic!("aster {args:?} exceeded {REQUEST_TIMEOUT:?}");
            }
        }
    };
    let output = child.wait_with_output().expect("collect aster output");
    Captured {
        status,
        stdout: String::from_utf8(output.stdout).expect("UTF-8 stdout"),
        stderr: String::from_utf8(output.stderr).expect("UTF-8 stderr"),
    }
}

#[derive(Clone, Debug)]
struct RecordedRequest {
    method: String,
    target: String,
    headers: HashMap<String, String>,
    body: String,
}

#[derive(Clone, Copy)]
enum FixtureKind {
    LegacySse,
    StreamableHttp,
}

struct Fixture {
    address: std::net::SocketAddr,
    requests: Arc<Mutex<Vec<RecordedRequest>>>,
    events: Arc<Mutex<Option<TcpStream>>>,
    stop: Arc<AtomicBool>,
    accept_thread: Option<JoinHandle<()>>,
}

impl Fixture {
    fn spawn(kind: FixtureKind) -> Self {
        let listener = TcpListener::bind("127.0.0.1:0").expect("bind loopback fixture");
        listener
            .set_nonblocking(true)
            .expect("nonblocking fixture listener");
        let address = listener.local_addr().expect("fixture address");
        let requests = Arc::new(Mutex::new(Vec::new()));
        let events = Arc::new(Mutex::new(None));
        let stop = Arc::new(AtomicBool::new(false));
        let accept_thread = {
            let requests = Arc::clone(&requests);
            let events = Arc::clone(&events);
            let stop = Arc::clone(&stop);
            std::thread::spawn(move || {
                while !stop.load(Ordering::SeqCst) {
                    match listener.accept() {
                        Ok((stream, _)) => {
                            let requests = Arc::clone(&requests);
                            let events = Arc::clone(&events);
                            let stop = Arc::clone(&stop);
                            std::thread::spawn(move || {
                                handle_connection(stream, kind, requests, events, stop);
                            });
                        }
                        Err(error) if error.kind() == std::io::ErrorKind::WouldBlock => {
                            std::thread::sleep(Duration::from_millis(5));
                        }
                        Err(_) => break,
                    }
                }
            })
        };
        Self {
            address,
            requests,
            events,
            stop,
            accept_thread: Some(accept_thread),
        }
    }

    fn url(&self, target: &str) -> String {
        format!("http://{}{target}", self.address)
    }

    fn requests(&self) -> Vec<RecordedRequest> {
        self.requests
            .lock()
            .unwrap_or_else(std::sync::PoisonError::into_inner)
            .clone()
    }
}

impl Drop for Fixture {
    fn drop(&mut self) {
        self.stop.store(true, Ordering::SeqCst);
        if let Some(stream) = self
            .events
            .lock()
            .unwrap_or_else(std::sync::PoisonError::into_inner)
            .take()
        {
            let _ = stream.shutdown(Shutdown::Both);
        }
        if let Some(thread) = self.accept_thread.take() {
            thread.join().expect("join fixture listener");
        }
    }
}

fn handle_connection(
    mut stream: TcpStream,
    kind: FixtureKind,
    requests: Arc<Mutex<Vec<RecordedRequest>>>,
    events: Arc<Mutex<Option<TcpStream>>>,
    stop: Arc<AtomicBool>,
) {
    stream
        .set_read_timeout(Some(Duration::from_secs(5)))
        .expect("fixture read timeout");
    let Some(request) = read_request(&mut stream) else {
        return;
    };
    requests
        .lock()
        .unwrap_or_else(std::sync::PoisonError::into_inner)
        .push(request.clone());

    match kind {
        FixtureKind::LegacySse
            if request.method == "GET" && request.target == "/legacy/events?exact=1" =>
        {
            write_bytes(
                &mut stream,
                b"HTTP/1.1 200 OK\r\nContent-Type: text/event-stream\r\nCache-Control: no-cache\r\nConnection: keep-alive\r\n\r\nevent: endpoint\ndata: /legacy/messages?sessionId=fixture\r\n\r\n",
            );
            let event_writer = stream.try_clone().expect("clone SSE stream");
            *events
                .lock()
                .unwrap_or_else(std::sync::PoisonError::into_inner) = Some(event_writer);
            while !stop.load(Ordering::SeqCst) {
                std::thread::sleep(Duration::from_millis(10));
            }
        }
        FixtureKind::LegacySse
            if request.method == "POST"
                && request.target == "/legacy/messages?sessionId=fixture" =>
        {
            write_response(&mut stream, "202 Accepted", None, "");
            if let Some(response) = rpc_response(&request.body, false) {
                let event = format!("event: message\ndata: {response}\n\n");
                if let Some(mut event_stream) = events
                    .lock()
                    .unwrap_or_else(std::sync::PoisonError::into_inner)
                    .as_ref()
                    .and_then(|stream| stream.try_clone().ok())
                {
                    write_bytes(&mut event_stream, event.as_bytes());
                }
            }
        }
        FixtureKind::StreamableHttp
            if request.method == "POST" && request.target == "/streamable/mcp?exact=1" =>
        {
            match rpc_response(&request.body, true) {
                Some(response) => {
                    write_response(&mut stream, "200 OK", Some("application/json"), &response)
                }
                None => write_response(&mut stream, "202 Accepted", None, ""),
            }
        }
        _ => write_response(&mut stream, "405 Method Not Allowed", None, ""),
    }
}

fn rpc_response(body: &str, discover_is_error: bool) -> Option<String> {
    let request: serde_json::Value = serde_json::from_str(body).ok()?;
    let method = request.get("method")?.as_str()?;
    let id = request.get("id").cloned()?;
    let response = match method {
        "server/discover" if discover_is_error => serde_json::json!({
            "jsonrpc": "2.0",
            "id": id,
            "error": { "code": -32601, "message": "method not found" }
        }),
        "initialize" => {
            let protocol_version = request
                .pointer("/params/protocolVersion")
                .and_then(serde_json::Value::as_str)
                .unwrap_or("2024-11-05");
            serde_json::json!({
                "jsonrpc": "2.0",
                "id": id,
                "result": {
                    "protocolVersion": protocol_version,
                    "capabilities": { "tools": {} },
                    "serverInfo": { "name": "cli-fixture", "version": "1.0.0" }
                }
            })
        }
        "tools/list" => serde_json::json!({
            "jsonrpc": "2.0",
            "id": id,
            "result": {
                "tools": [{
                    "name": "fixture_echo",
                    "description": "Hermetic fixture tool",
                    "inputSchema": { "type": "object", "properties": {} }
                }]
            }
        }),
        _ => serde_json::json!({
            "jsonrpc": "2.0",
            "id": id,
            "error": { "code": -32601, "message": "method not found" }
        }),
    };
    Some(response.to_string())
}

fn read_request(stream: &mut TcpStream) -> Option<RecordedRequest> {
    let mut bytes = Vec::new();
    let mut chunk = [0_u8; 4096];
    let header_end = loop {
        let count = stream.read(&mut chunk).ok()?;
        if count == 0 {
            return None;
        }
        bytes.extend_from_slice(&chunk[..count]);
        if let Some(position) = bytes.windows(4).position(|window| window == b"\r\n\r\n") {
            break position + 4;
        }
        if bytes.len() > 64 * 1024 {
            return None;
        }
    };
    let head = String::from_utf8(bytes.get(..header_end)?.to_vec()).ok()?;
    let mut lines = head.split("\r\n");
    let request_line = lines.next()?;
    let mut request_parts = request_line.split_whitespace();
    let method = request_parts.next()?.to_owned();
    let target = request_parts.next()?.to_owned();
    let mut headers = HashMap::new();
    for line in lines {
        if let Some((name, value)) = line.split_once(':') {
            headers.insert(name.to_ascii_lowercase(), value.trim().to_owned());
        }
    }
    let content_length = headers
        .get("content-length")
        .and_then(|value| value.parse::<usize>().ok())
        .unwrap_or(0);
    if content_length > 1024 * 1024 {
        return None;
    }
    while bytes.len() < header_end + content_length {
        let count = stream.read(&mut chunk).ok()?;
        if count == 0 {
            return None;
        }
        bytes.extend_from_slice(&chunk[..count]);
    }
    let body = String::from_utf8(bytes.get(header_end..header_end + content_length)?.to_vec())
        .expect("JSON request body is UTF-8");
    Some(RecordedRequest {
        method,
        target,
        headers,
        body,
    })
}

fn write_response(stream: &mut TcpStream, status: &str, content_type: Option<&str>, body: &str) {
    let content_type = content_type
        .map(|value| format!("Content-Type: {value}\r\n"))
        .unwrap_or_default();
    let response = format!(
        "HTTP/1.1 {status}\r\n{content_type}Content-Length: {}\r\nConnection: close\r\n\r\n{body}",
        body.len()
    );
    write_bytes(stream, response.as_bytes());
}

fn write_bytes(stream: &mut TcpStream, bytes: &[u8]) {
    let _ = stream.write_all(bytes);
    let _ = stream.flush();
}

fn request_methods(requests: &[RecordedRequest], target: &str) -> Vec<String> {
    requests
        .iter()
        .filter(|request| request.target == target && !request.body.is_empty())
        .filter_map(|request| {
            serde_json::from_str::<serde_json::Value>(&request.body)
                .ok()?
                .get("method")?
                .as_str()
                .map(str::to_owned)
        })
        .collect()
}

#[test]
fn project_add_help_output_and_written_path_agree() {
    let isolated = Isolated::new();
    let help = run_aster(&isolated, &["mcp", "add", "--help"]);
    help.assert_success();
    assert!(
        help.stdout.contains("./.aster/config.toml"),
        "{}",
        help.stdout
    );
    assert!(
        !help.stdout.contains(".grok/config.toml"),
        "{}",
        help.stdout
    );

    let add = run_aster(
        &isolated,
        &[
            "mcp",
            "add",
            "--transport",
            "http",
            "--scope",
            "project",
            "sample",
            "http://127.0.0.1:9999/mcp",
        ],
    );
    add.assert_success();
    let config = isolated.workspace.join(".aster/config.toml");
    assert!(config.is_file(), "missing {}", config.display());
    assert!(!isolated.workspace.join(".grok/config.toml").exists());
    let reported = add
        .stdout
        .lines()
        .find_map(|line| line.strip_prefix("File modified: "))
        .unwrap_or_else(|| panic!("missing modified path: {}", add.stdout));
    assert_eq!(
        Path::new(reported).canonicalize().expect("reported config"),
        config.canonicalize().expect("canonical config")
    );
    let saved = std::fs::read_to_string(config).expect("read project config");
    assert!(saved.contains("[mcp_servers.sample]"), "{saved}");
    assert!(saved.contains("http://127.0.0.1:9999/mcp"), "{saved}");

    let listed = run_aster(&isolated, &["mcp", "list", "--json"]);
    listed.assert_success();
    let entries = listed.json();
    let sample = entries
        .as_array()
        .and_then(|entries| entries.iter().find(|entry| entry["name"] == "sample"))
        .expect("new process reloads project server");
    assert_eq!(sample["scope"], "project");
    assert_eq!(sample["url"], "http://127.0.0.1:9999/mcp");
}

#[test]
fn doctor_saved_sse_uses_legacy_get_endpoint_post_handshake() {
    let isolated = Isolated::new();
    let fixture = Fixture::spawn(FixtureKind::LegacySse);
    let url = fixture.url("/legacy/events?exact=1");
    let add = run_aster(
        &isolated,
        &[
            "mcp",
            "add",
            "--transport",
            "sse",
            "sample",
            &url,
            "--header",
            "X-Fixture: legacy-header",
        ],
    );
    add.assert_success();

    let listed = run_aster(&isolated, &["mcp", "list", "--json"]);
    listed.assert_success();
    let entries = listed.json();
    let sample = entries
        .as_array()
        .and_then(|entries| entries.iter().find(|entry| entry["name"] == "sample"))
        .expect("saved SSE server");
    assert_eq!(sample["type"], "sse");
    assert_eq!(sample["url"], url);
    assert_eq!(sample["headers"]["X-Fixture"], "legacy-header");

    let doctor = run_aster(&isolated, &["mcp", "doctor", "sample", "--json"]);
    doctor.assert_success();
    let report = doctor.json();
    assert_eq!(report["healthy_count"], 1);
    assert_eq!(report["failing_count"], 0);
    assert_eq!(report["servers"][0]["transport"], "sse");

    let requests = fixture.requests();
    assert_eq!(
        request_methods(&requests, "/legacy/messages?sessionId=fixture"),
        ["initialize", "notifications/initialized", "tools/list"]
    );
    assert_eq!(
        requests
            .iter()
            .filter(|request| request.target == "/legacy/events?exact=1")
            .map(|request| request.method.as_str())
            .collect::<Vec<_>>(),
        ["GET"]
    );
    assert!(
        requests
            .iter()
            .all(|request| request.target != "/legacy/events?exact=1" || request.method == "GET"),
        "legacy event URL must never receive Streamable HTTP POST: {requests:?}"
    );
    assert!(
        requests
            .iter()
            .filter(|request| {
                request.target == "/legacy/events?exact=1"
                    || request.target == "/legacy/messages?sessionId=fixture"
            })
            .all(|request| {
                request.headers.get("x-fixture").map(String::as_str) == Some("legacy-header")
            }),
        "saved headers must reach both SSE GET and message POST: {requests:?}"
    );
}

#[test]
fn doctor_streamable_http_control_keeps_post_handshake() {
    let isolated = Isolated::new();
    let fixture = Fixture::spawn(FixtureKind::StreamableHttp);
    let url = fixture.url("/streamable/mcp?exact=1");
    let add = run_aster(
        &isolated,
        &["mcp", "add", "--transport", "http", "sample", &url],
    );
    add.assert_success();

    let doctor = run_aster(&isolated, &["mcp", "doctor", "sample", "--json"]);
    doctor.assert_success();
    let report = doctor.json();
    assert_eq!(report["healthy_count"], 1);
    assert_eq!(report["servers"][0]["transport"], "http");

    let requests = fixture.requests();
    assert_eq!(
        request_methods(&requests, "/streamable/mcp?exact=1"),
        [
            "server/discover",
            "initialize",
            "notifications/initialized",
            "tools/list"
        ]
    );
    // Streamable HTTP may legally open a server-event GET. The legacy-only
    // `endpoint` event and separate message URL are covered by the SSE test.
}

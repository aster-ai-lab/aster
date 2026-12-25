"""Real-model qualification. Pin the configured connection, never the account cache.

The optional loopback meter passes the exact JSON request upstream and returns
the exact response bytes. It keeps timing, identity, status, usage and digests.
The ACL, credentials, reasoning deltas and headers are never evidence files.
"""
import hashlib
import hmac
import http.client
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer
import json
import os
from pathlib import Path
import re
import secrets
import ssl
import threading
import time
from urllib.parse import urlsplit

PROVIDER = "kimi-03"
MODEL = "k3.2-flash"
SELECTED = f"{PROVIDER}/{MODEL}"
DEFAULT_ACL = Path.home() / ".aster/config.acl"
MAX_BYTES = 64 * 1024 * 1024


def digest(data):
    return hashlib.sha256(data).hexdigest()


def trusted_connection(source=DEFAULT_ACL):
    if not source.is_file() or source.is_symlink() or source.stat().st_size > 8 * 1024 * 1024:
        raise ValueError("Missing or unsafe user model configuration")
    acl = source.read_text(encoding="utf-8")
    # Only the reviewed literal schema is supported by the meter. A different
    # ACL shape needs review, never an implicit route or a fallback model.
    block = (r'(?m)^\s*providers\s+"kimi-03"\s*\{([^{}]*)models\s+"k3\.2-flash"'
             r'\s*\{([^{}]*)\}\s*\}')
    matches = re.findall(block, acl)
    if len(matches) != 1 or len(re.findall(r'(?m)^\s*providers\s+"kimi-03"', acl)) != 1:
        raise ValueError("Expected a single trusted kimi-03/k3.2-flash declaration")
    props, settings = matches[0]
    if re.sub(r'(?m)^\s*name\s*=\s*"[^"\n]*"\s*$', '', settings).strip():
        raise ValueError("Unrecognized model settings")
    fields = {}
    for line in props.splitlines():
        if not line.strip():
            continue
        found = re.fullmatch(r'\s*(api_key|base_url)\s*=\s*"([^"\r\n\\]+)"\s*', line)
        if not found or found[1] in fields:
            raise ValueError("Unrecognized or duplicate model field")
        fields[found[1]] = found[2]
    if set(fields) != {"api_key", "base_url"}:
        raise ValueError("Incomplete model settings")
    url = urlsplit(fields["base_url"])
    if (url.scheme != "https" or not url.hostname or url.username or url.password or url.query
            or url.fragment or not url.path.rstrip("/").endswith("/v1")):
        raise ValueError("Expected provider's configured HTTPS v1 endpoint")
    if not all(32 < ord(c) < 127 for c in fields["api_key"]):
        raise ValueError("Invalid bearer format")
    return url, fields["api_key"]


def isolated(root):
    work, home, temp = [root / x for x in ("workspace", "home", "tmp")]
    for folder in (work, home, temp):
        folder.mkdir(mode=0o700)
    env = {k: os.environ[k] for k in ("PATH", "SystemRoot", "WINDIR", "COMSPEC") if k in os.environ}
    env.update(HOME=str(home), USERPROFILE=str(home), ASTER_HOME=str(home / ".aster"),
               TMPDIR=str(temp), TMP=str(temp), TEMP=str(temp), ASTER_STATE_HOME=str(home / "state"),
               ASTER_CONFIG=str(DEFAULT_ACL), ASTER_DEFAULT_MODEL=SELECTED, LANG="en_US.UTF-8",
               ASTER_DISABLE_GROK_ACCOUNT="1", ASTER_DISABLE_CURSOR_ACCOUNT="1",
               ASTER_DISABLE_CODEX_ACCOUNT="1", ASTER_DISABLE_QUARK_ACCOUNT="1",
               ASTER_PERMISSION_ASK_TIMEOUT_SECS="15")
    return work, env


def observe(value, row):
    if not isinstance(value, dict):
        return
    model = value.get("model")
    if model is not None:
        if model != MODEL:
            row["model_changed"] = True
        if isinstance(model, str) and re.fullmatch(r"[\w:./-]{1,100}", model):
            row["returned_model"] = model
    for choice in value.get("choices", []):
        if choice.get("finish_reason"):
            row["finish"] = choice["finish_reason"]
    usage = value.get("usage")
    if not isinstance(usage, dict):
        return
    for field, key in (("prompt_tokens", "input_tokens"), ("completion_tokens", "output_tokens")):
        n = usage.get(field)
        if type(n) is int and n >= 0:
            row[key] = n
    details = usage.get("prompt_tokens_details") or {}
    hit = details.get("cached_tokens", usage.get("cached_tokens", usage.get("prompt_cache_hit_tokens")))
    if type(hit) is int and hit >= 0:
        row["cached_tokens"] = hit
    thought = (usage.get("completion_tokens_details") or {}).get("reasoning_tokens")
    if type(thought) is int and thought >= 0:
        row["reasoning_tokens"] = thought
    if isinstance(usage.get("cost"), (int, float)):
        row["provider_reported_cost"] = usage["cost"]


class Handler(BaseHTTPRequestHandler):
    protocol_version = "HTTP/1.1"

    def log_message(self, *_):
        pass

    def send_chunk(self, row, frame):
        # A client may terminate at the last delta or cancel its request.
        # Read through the provider's usage trailer even after that close.
        if row.get("disconnected"):
            return
        try:
            self.wfile.write(b"%x\r\n" % len(frame) + frame + b"\r\n")
            self.wfile.flush()
        except OSError:
            row["disconnected"] = True
            row["failed_write_at"] = ("end_chunk" if not frame else
                                      "after_usage" if row.get("sent_usage") else
                                      "after_finish" if row.get("sent_finish") else "body")

    def forward(self, response, ctype, row, started):
        size = 0
        checksum = hashlib.sha256()
        visible = hashlib.sha256()
        has_text = False
        while True:
            if time.monotonic_ns() - started > 180_000_000_000:
                raise TimeoutError("Provider deadline exceeded")
            frame = (response.readline(MAX_BYTES + 1) if ctype == "text/event-stream"
                     else response.read(MAX_BYTES + 1))
            if not frame:
                break
            size += len(frame)
            if size > MAX_BYTES:
                raise ValueError("Oversized provider response")
            checksum.update(frame)
            row.setdefault("first_byte_ms", round((time.monotonic_ns() - started) / 1e6, 3))
            payload = frame[5:].strip() if frame.startswith(b"data:") else frame.strip()
            if payload.startswith(b"{"):
                packet = json.loads(payload)
                observe(packet, row)
                # Bind the transcript to model-visible content across arbitrary
                # SSE boundaries. Never retain text or mix in reasoning fields.
                for choice in packet.get("choices", []):
                    if choice.get("index", 0) == 0:
                        text = (choice.get("delta") or choice.get("message") or {}).get("content")
                        if isinstance(text, str) and text:
                            visible.update(text.encode("utf-8"))
                            has_text = True
            self.send_chunk(row, frame)
            # Successful writes are observable, reading by the client is not.
            if not row.get("disconnected"):
                if row.get("finish"):
                    row["sent_finish"] = True
                if "input_tokens" in row and "output_tokens" in row:
                    row["sent_usage"] = True
        self.send_chunk(row, b"")
        row["response_sha256"] = checksum.hexdigest()
        row["response_bytes"] = size
        if has_text:
            row["visible_sha256"] = visible.hexdigest()

    def do_POST(self):
        server = self.server
        started = time.monotonic_ns()
        self.close_connection = True
        if not hmac.compare_digest(self.headers.get("Authorization", "").encode(),
                                   ("Bearer " + server.token).encode()):
            return self.send_error(403)
        if self.path != "/v1/chat/completions":
            return self.send_error(400)
        try:
            size = int(self.headers.get("Content-Length", "-1"))
            if not 0 < size <= MAX_BYTES:
                raise ValueError()
            raw = self.rfile.read(size)
            data = json.loads(raw)
            if len(raw) != size or data.get("model") != MODEL or not isinstance(data.get("messages"), list):
                raise ValueError()
        except (TypeError, ValueError, AttributeError):
            return self.send_error(400)
        stream = data.get("stream") is True
        row = dict(stream=stream, bytes=size, request_sha256=digest(raw), model=MODEL,
                   tools=len(data.get("tools") or []),
                   has_prompt=any(server.prompt in str(m.get("content"))
                                  for m in data["messages"] if m.get("role") == "user"))
        if stream and server.tool_witness:
            # A synthetic, per-trial value known only to the fixture. Retain no
            # tool output. Distinguish a tool receipt from an answer in a prompt.
            row["witness_visible"] = server.tool_witness.encode() in raw
            row["witness_in_tool"] = any(server.tool_witness in str(m.get("content"))
                                          for m in data["messages"] if m.get("role") == "tool")
        if stream and server.memory_witness:
            row["recall_present"] = server.memory_witness.encode() in raw
            row["excluded_present"] = b"StaleMango765" in raw or b"WithdrawnBasil954" in raw
        # Test-only field names and values. No arbitrary client headers are
        # recorded or forwarded to the upstream provider.
        if server.connection_probe and row["has_prompt"] and stream:
            row["model_header"] = self.headers.get_all("X-Aster-Probe") == ["model"]
            row["inherited_header"] = self.headers.get_all("X-Aster-Base") == ["base"]
            row["session_header"] = self.headers.get("X-Aster-Session") == server.connection_probe
        with server.lock:
            index = len(server.rows)
            server.rows.append(row)
        if index >= server.request_limit:
            row["error"] = "request_budget"
            return self.send_error(400)
        api = server.api
        upstream = http.client.HTTPSConnection(api.hostname, api.port or 443, timeout=120,
                                               context=server.tls)
        responded = False
        try:
            upstream.request("POST", api.path.rstrip("/") + "/chat/completions", body=raw, headers={
                "Content-Type": "application/json", "Accept": "text/event-stream" if stream else "application/json",
                "Authorization": "Bearer " + server.credential, "Accept-Encoding": "identity",
            })
            response = upstream.getresponse()
            row["headers_ms"] = round((time.monotonic_ns() - started) / 1e6, 3)
            row["status"] = response.status
            ctype = response.headers.get_content_type()
            if response.status != 200 or ctype not in ("application/json", "text/event-stream"):
                row["error"] = "provider_http" if response.status != 200 else "provider_content_type"
                self.send_response(response.status if response.status != 200 else 502)
                delay = response.headers.get("Retry-After")
                if delay and re.fullmatch(r"[0-9.]{1,8}", delay):
                    self.send_header("Retry-After", delay)
                self.send_header("Content-Length", "0")
                self.send_header("Connection", "close")
                self.end_headers()
                return
            self.send_response(200)
            self.send_header("Connection", "close")
            self.send_header("Content-Type", ctype)
            self.send_header("Transfer-Encoding", "chunked")
            try:
                self.end_headers()
            except OSError:
                row["disconnected"] = True
                row["failed_write_at"] = "headers"
            responded = True
            self.forward(response, ctype, row, started)
        except Exception as error:
            row["error"] = type(error).__name__
            if not responded:
                try:
                    self.send_error(502)
                except OSError:
                    row["disconnected"] = True
        finally:
            upstream.close()
            row["model_ms"] = round((time.monotonic_ns() - started) / 1e6, 3)


class Meter(ThreadingHTTPServer):
    daemon_threads = False
    block_on_close = True

    def __init__(self, *, request_limit=10):
        # One measured exercise can span ten real PTY turns. Keep the
        # single-task default small and enforce an absolute per-run ceiling.
        if type(request_limit) is not int or not 0 < request_limit <= 96:
            raise ValueError("Invalid per-trial request limit")
        self.request_limit = request_limit
        self.tool_witness = ""
        self.memory_witness = ""
        self.connection_probe = None
        self.api, self.credential = trusted_connection()
        self.tls = ssl.create_default_context()
        super().__init__(("127.0.0.1", 0), Handler)
        self.rows = []
        self.lock = threading.Lock()
        self.token = secrets.token_hex(32)

    def handle_error(self, request, client_address):
        # Never echo an HTTP request or a provider error to logs.
        with self.lock:
            self.rows.append(dict(error="transport_error"))

    def get_request(self):
        sock, addr = super().get_request()
        sock.settimeout(20)
        return sock, addr

    def overlay(self, root):
        cfg = root / "meter.acl"
        # Only a disposable circuit capability appears here, never the user's
        # upstream API key. The provider strips this capability at the boundary.
        cfg.write_text('providers "kimi-03" {\n  base_url = "http://127.0.0.1:%d/v1"\n'
                       '  api_key = "%s"\n  models "k3.2-flash" {}\n}\n' % (self.server_port, self.token))
        cfg.chmod(0o600)
        return cfg

    def start(self, task):
        self.prompt = task["prompt"]
        self.tool_witness = task.get("tool_witness", "")
        self.memory_witness = task.get("memory_witness", "")
        self.worker = threading.Thread(target=self.serve_forever, args=(.01,), daemon=True)
        self.worker.start()

    def stop(self):
        self.shutdown()
        self.worker.join(timeout=30)
        self.server_close()
        return self.rows


def spec():
    api, _ = trusted_connection()
    return dict(provider=PROVIDER, id=MODEL, identifier=SELECTED, source="~/.aster/config.acl",
                endpoint_sha256=digest(api.geturl().encode()), mechanism="live_https_streaming_meter",
                request_body="unaltered", tls_verification=True, provider_seeded=False)

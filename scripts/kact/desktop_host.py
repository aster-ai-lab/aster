"""Build and smoke-test the K Desktop Host transport entry point."""

from __future__ import annotations

import argparse
import base64
import io
import json
import os
from pathlib import Path
import socket
import struct
import subprocess
import shutil
import sys
import tempfile
import time
import urllib.error
import urllib.request
import wave

# Xcode's system Python on macOS can be older than the K build tooling.
if sys.version_info < (3, 11):
    raise SystemExit("K Desktop Host builds require Python 3.11 or newer")

from kasr import build_kasr
from toolchain import ROOT, TARGET, install


SOURCE = ROOT / "k/apps/aster-desktop/main.k"
OUTPUT = ROOT / "target/k-desktop-host" / ("aster-desktop-host.exe" if TARGET.startswith("win32") else "aster-desktop-host")
BUILD_ID = "unpaired-k-desktop-development"


def build() -> Path:
    OUTPUT.parent.mkdir(parents=True, exist_ok=True)
    compiler = install()
    with tempfile.TemporaryDirectory(dir=OUTPUT.parent) as temp:
        candidate = Path(temp) / OUTPUT.name
        subprocess.run([str(compiler), "build", str(SOURCE), "-o", str(candidate), "--offline"],
                       cwd=ROOT, check=True)
        probe = subprocess.check_output([str(candidate), "--build-id"], cwd=ROOT, text=True).strip()
        if probe != BUILD_ID:
            raise RuntimeError(f"unexpected K Desktop Host build id: {probe!r}")
        build_kasr(compiler, TARGET, OUTPUT.parent)
        os.replace(candidate, OUTPUT)
    return OUTPUT


def smoke(binary: Path) -> None:
    port: int
    token = "desktop-host-smoke-token"
    product = os.environ.get("ASTER_DESKTOP_PRODUCT", "Aster")
    with socket.socket() as probe:
        probe.bind(("127.0.0.1", 0))
        port = probe.getsockname()[1]
    environment = os.environ.copy()
    environment["ASTER_DESKTOP_TOKEN"] = token
    environment["ASTER_DESKTOP_PRODUCT"] = product
    state_dir = tempfile.mkdtemp(prefix="k-desktop-state-")
    claude_home = tempfile.mkdtemp(prefix="k-desktop-claude-")
    codex_home = tempfile.mkdtemp(prefix="k-desktop-codex-")
    environment["ASTER_DESKTOP_STATE"] = state_dir
    environment["ASTER_ACP_BIN"] = "none"
    environment["CLAUDE_CONFIG_DIR"] = claude_home
    environment["CODEX_HOME"] = codex_home
    write_native_history_fixtures(claude_home, codex_home)
    web_root = ROOT / "apps" / ("work" if product == "ToWork" else "desktop") / "apps/web/dist"
    if (web_root / "index.html").is_file():
        environment["ASTER_WEB_ROOT"] = str(web_root)
    process = subprocess.Popen([str(binary), "--port", str(port)], cwd=ROOT, env=environment,
                               stdout=subprocess.DEVNULL)
    try:
        deadline = time.monotonic() + 5
        while time.monotonic() < deadline:
            try:
                with urllib.request.urlopen(f"http://127.0.0.1:{port}/api/health", timeout=0.5) as response:
                    body = response.read().decode()
                if '"ok":true' not in body or BUILD_ID not in body:
                    raise RuntimeError(f"unexpected health response: {body}")
                local = urllib.request.Request(
                    f"http://127.0.0.1:{port}/api/auth/local",
                    data=(f'{{"token":"{token}"}}').encode(),
                    headers={"Content-Type": "application/json"}, method="POST")
                with urllib.request.urlopen(local, timeout=0.5) as response:
                    if response.status != 200 or token not in response.read().decode():
                        raise RuntimeError("K local authentication failed")
                session = urllib.request.Request(
                    f"http://127.0.0.1:{port}/api/auth/session",
                    headers={"Authorization": "Bearer " + token})
                with urllib.request.urlopen(session, timeout=0.5) as response:
                    if response.status != 200:
                        raise RuntimeError("K session authentication failed")
                if environment.get("ASTER_WEB_ROOT"):
                    with urllib.request.urlopen(f"http://127.0.0.1:{port}/", timeout=0.5) as response:
                        if b"<!doctype html" not in response.read(4096).lower():
                            raise RuntimeError("K static UI fallback failed")
                break
            except (OSError, urllib.error.URLError):
                time.sleep(0.05)
        else:
            code = process.poll()
            detail = "startup timed out" if code is None else f"exit status {code}"
            raise RuntimeError(f"K Desktop Host did not become ready: {detail}")
        # Retrying the entire WebSocket sequence can repeat completed writes.
        websocket_smoke(port, token, product)
    finally:
        process.terminate()
        try:
            process.wait(timeout=2)
        except subprocess.TimeoutExpired:
            process.kill()
            process.wait()
        shutil.rmtree(state_dir, ignore_errors=True)
        shutil.rmtree(claude_home, ignore_errors=True)
        shutil.rmtree(codex_home, ignore_errors=True)


CLAUDE_SMOKE_ID = "123e4567-e89b-12d3-a456-426614174000"
CODEX_SMOKE_ID = "123e4567-e89b-12d3-a456-426614174001"


def write_native_history_fixtures(claude_home: str, codex_home: str) -> None:
    claude_dir = Path(claude_home) / "projects" / "k-desktop-smoke"
    claude_dir.mkdir(parents=True)
    (claude_dir / f"{CLAUDE_SMOKE_ID}.jsonl").write_text(
        json.dumps({
            "type": "user",
            "cwd": str(ROOT),
            "message": {"role": "user", "content": "K Claude native history"},
        }) + "\n" + json.dumps({
            "type": "assistant",
            "message": {"role": "assistant", "content": [{"type": "text", "text": "noted"}]},
        }) + "\n",
        encoding="utf-8",
    )
    rollout_dir = Path(codex_home) / "sessions" / "2026" / "12" / "30"
    rollout_dir.mkdir(parents=True)
    (rollout_dir / f"rollout-2026-12-30T00-00-00-{CODEX_SMOKE_ID}.jsonl").write_text(
        json.dumps({
            "type": "session_meta",
            "payload": {"id": CODEX_SMOKE_ID, "cwd": str(ROOT)},
        }) + "\n" + json.dumps({
            "type": "event_msg",
            "payload": {"type": "user_message", "message": "K Codex native history"},
        }) + "\n",
        encoding="utf-8",
    )


def websocket_smoke(port: int, token: str, product: str) -> None:
    with socket.create_connection(("127.0.0.1", port), timeout=2) as connection:
        connection.sendall((
            f"GET /api/ws HTTP/1.1\r\nHost: 127.0.0.1:{port}\r\n"
            "Upgrade: websocket\r\nConnection: Upgrade\r\n"
            "Sec-WebSocket-Version: 13\r\nSec-WebSocket-Key: dGhlIHNhbXBsZSBub25jZQ==\r\n"
            "\r\n"
        ).encode())
        header = b""
        while b"\r\n\r\n" not in header:
            header += connection.recv(4096)
        if b"101 Switching Protocols" not in header:
            raise RuntimeError(f"unexpected WebSocket upgrade: {header!r}")
        mask = b"abcd"
        payload = b'{"id":0,"method":"app.ping","params":{}}'
        masked = bytes(byte ^ mask[index % 4] for index, byte in enumerate(payload))
        connection.sendall(bytes((0x81, 0x80 | len(payload))) + mask + masked)
        frame = connection.recv(2)
        body = read_frame_body(connection, frame).decode()
        if '"code":"bad_request"' not in body:
            raise RuntimeError(f"unauthenticated RPC was accepted: {body}")
        payload = f'{{"id":1,"method":"app.hello","params":{{"protocolVersion":1,"clientName":"k-host-smoke","session":"{token}"}}}}'.encode()
        masked = bytes(byte ^ mask[index % 4] for index, byte in enumerate(payload))
        connection.sendall(bytes((0x81, 0x80 | len(payload))) + mask + masked)
        frame = connection.recv(2)
        if len(frame) != 2 or frame[0] != 0x81:
            raise RuntimeError(f"unexpected WebSocket reply header: {frame!r}")
        body = read_frame_body(connection, frame).decode()
        if f'"product":"{product}"' not in body or '"core":"k"' not in body:
            raise RuntimeError(f"unexpected app.hello response: {body}")
        hello = json.loads(body)
        builtin_ids = set(hello.get("result", {}).get("builtinAgentIds", []))
        if not {"aster", "claude", "codex", "gemini"}.issubset(builtin_ids):
            raise RuntimeError(f"K host did not advertise the built-in harness set: {builtin_ids}")
        payload = b'{"id":2,"method":"threads.list","params":{}}'
        masked = bytes(byte ^ mask[index % 4] for index, byte in enumerate(payload))
        connection.sendall(bytes((0x81, 0x80 | len(payload))) + mask + masked)
        frame = connection.recv(2)
        if len(frame) != 2 or frame[0] != 0x81:
            raise RuntimeError(f"unexpected threads.list reply header: {frame!r}")
        body = read_frame_body(connection, frame).decode()
        if '"threads"' not in body:
            raise RuntimeError(f"unexpected threads.list response: {body}")
        listed = json.loads(body).get("result", {}).get("threads", [])
        listed_ids = {thread.get("id") for thread in listed}
        if "claude:123e4567-e89b-12d3-a456-426614174000" not in listed_ids:
            raise RuntimeError(f"K host did not list Claude native history: {listed_ids}")
        if "codex:123e4567-e89b-12d3-a456-426614174001" not in listed_ids:
            raise RuntimeError(f"K host did not list Codex native history: {listed_ids}")
        opened = send_rpc(connection, mask, 31, json.dumps({
            "id": 31, "method": "threads.open",
            "params": {"threadId": "claude:123e4567-e89b-12d3-a456-426614174000"},
        }, separators=(",", ":")).encode())
        items = (opened.get("result") or {}).get("items") or []
        if isinstance(items, dict):
            items = items.get("items") or []
        texts = [((item.get("content") or [{}])[0].get("text") if item.get("type") == "user_message" else item.get("text")) for item in items]
        if "K Claude native history" not in texts:
            raise RuntimeError(f"Claude native history did not open read-only: {opened}")
        opened = send_rpc(connection, mask, 32, json.dumps({
            "id": 32, "method": "threads.open",
            "params": {"threadId": "codex:123e4567-e89b-12d3-a456-426614174001"},
        }, separators=(",", ":")).encode())
        items = (opened.get("result") or {}).get("items") or []
        if isinstance(items, dict):
            items = items.get("items") or []
        texts = [((item.get("content") or [{}])[0].get("text") if item.get("type") == "user_message" else item.get("text")) for item in items]
        if "K Codex native history" not in texts:
            raise RuntimeError(f"Codex native history did not open read-only: {opened}")
        missing_open = send_rpc(connection, mask, 33, json.dumps({
            "id": 33, "method": "workspace.openExternal",
            "params": {"cwd": str(ROOT), "target": "folder", "path": "k-desktop-missing-open-target"},
        }, separators=(",", ":")).encode())
        if (missing_open.get("error") or {}).get("code") != "bad_request":
            raise RuntimeError(f"workspace.openExternal did not fail visibly for a missing path: {missing_open}")
        for request_id, method, marker in (
            (3, "agents.list", '"agents"'),
            (4, "projects.list", '"projects"'),
            (5, "settings.get", '"idleReleaseMinutes"'),
            (6, "fs.list", '"entries"'),
            (7, "workspace.readFile", '"kind":"text"'),
            (8, "threads.open", '"queuePaused"'),
            (9, "threads.items", '"hasMore"'),
            (10, "threads.turns", '"turns"'),
        ):
            params = "{}"
            if method == "workspace.readFile":
                params = '{"path":"k/apps/aster-desktop/main.k"}'
            elif method == "threads.open":
                params = '{"threadId":"aster:smoke"}'
            elif method in {"threads.items", "threads.turns"}:
                params = '{"threadId":"aster:smoke"}'
            payload = f'{{"id":{request_id},"method":"{method}","params":{params}}}'.encode()
            masked = bytes(byte ^ mask[index % 4] for index, byte in enumerate(payload))
            connection.sendall(bytes((0x81, 0x80 | len(payload))) + mask + masked)
            frame = connection.recv(2)
            if len(frame) != 2 or frame[0] != 0x81:
                raise RuntimeError(f"unexpected {method} reply header: {frame!r}")
            body = read_frame_body(connection, frame).decode()
            if marker not in body:
                raise RuntimeError(f"unexpected {method} response: {body}")
        agents = send_rpc(connection, mask, 28, b'{"id":28,"method":"agents.list","params":{}}').get("result", {}).get("agents", [])
        discovered = {agent.get("id"): agent for agent in agents}
        if not {"aster", "claude", "codex", "gemini"}.issubset(discovered):
            raise RuntimeError(f"K host did not return the built-in harness set: {discovered.keys()}")
        for agent_id in ("claude", "codex", "gemini"):
            agent = discovered[agent_id]
            if not agent.get("kind") or "installed" not in agent:
                raise RuntimeError(f"invalid {agent_id} discovery record: {agent}")
            caps = agent.get("capabilities") or {}
            if caps.get("sideQuestion"):
                raise RuntimeError(f"{agent_id} advertised unimplemented session capabilities: {caps}")
            if agent_id in {"claude", "codex"} and (not caps.get("listSessions") or not caps.get("resume") or not caps.get("fork", {}).get("whole")):
                raise RuntimeError(f"{agent_id} did not advertise native history capabilities: {caps}")
            if agent_id == "gemini" and (caps.get("listSessions") or caps.get("resume") or caps.get("fork", {}).get("whole")):
                raise RuntimeError(f"{agent_id} advertised unimplemented session listing: {caps}")
        auth = send_rpc(connection, mask, 43, json.dumps({
            "id": 43, "method": "agents.authenticate", "params": {"agentId": "claude", "methodId": "native"},
        }, separators=(",", ":")).encode())
        if (auth.get("error") or {}).get("code") != "auth_required":
            raise RuntimeError(f"agents.authenticate did not fail visibly: {auth}")
        options = send_rpc(connection, mask, 45, json.dumps({
            "id": 45, "method": "agents.options", "params": {"agentId": "claude"},
        }, separators=(",", ":")).encode())
        if not (options.get("result") or {}).get("needsSession"):
            raise RuntimeError(f"agents.options hid the session requirement: {options}")
        for method in ("voice.status", "voice.install", "voice.uninstall", "voice.cleanup", "voice.warmup"):
            request = json.dumps({"id": 42, "method": method, "params": {}}).encode()
            if "error" not in send_rpc(connection, mask, 42, request):
                raise RuntimeError(f"Retired voice method accepted: {method}")
        with io.BytesIO() as buffer:
            with wave.open(buffer, "wb") as audio:
                audio.setparams((1, 2, 16000, 0, "NONE", "NONE"))
                audio.writeframes(bytes(32000))
            encoded = base64.b64encode(buffer.getvalue()).decode("ascii")
        request = json.dumps({"id": 42, "method": "voice.transcribe", "params": {"audioBase64": encoded}}).encode()
        connection.settimeout(30)
        reply = send_rpc(connection, mask, 42, request).get("result", {})
        if reply.get("text") != "" or not isinstance(reply.get("durationMs"), int):
            raise RuntimeError(f"KAsr failed to transcribe silence: {reply}")
        if sample := os.environ.get("KASR_PUBLIC_WAV"):
            encoded = base64.b64encode(Path(sample).read_bytes()).decode("ascii")
            request = json.dumps({"id": 52, "method": "voice.transcribe", "params": {"audioBase64": encoded}}).encode()
            reply = send_rpc(connection, mask, 52, request).get("result", {})
            if reply.get("text") != "欢迎大家来体验达摩院推出的语音识别模型。":
                raise RuntimeError("KAsr Mandarin fixture mismatch")
        connection.settimeout(2)
        transcribe = send_rpc(connection, mask, 46, b'{"id":46,"method":"voice.transcribe","params":{}}')
        if (transcribe.get("error") or {}).get("code") != "bad_request":
            raise RuntimeError(f"voice.transcribe did not fail visibly: {transcribe}")
        spirits = send_rpc(connection, mask, 44, b'{"id":44,"method":"spirits","params":{"action":"list"}}')
        if not isinstance(spirits.get("result"), list):
            raise RuntimeError(f"spirits list failed: {spirits}")
        skills = send_rpc(connection, mask, 47, b'{"id":47,"method":"skills","params":{"path":""}}')
        if "targets" not in (skills.get("result") or {}):
            raise RuntimeError(f"skills list failed: {skills}")
        pairing = send_rpc(connection, mask, 48, b'{"id":48,"method":"remote.createPairing","params":{}}')
        if (pairing.get("error") or {}).get("code") != "bad_request":
            raise RuntimeError(f"remote.createPairing did not fail visibly: {pairing}")
        notify = send_rpc(connection, mask, 49, b'{"id":49,"method":"app.notify","params":{"title":"K","body":"smoke"}}')
        if "error" in notify:
            raise RuntimeError(f"app.notify failed: {notify}")
        terminal = send_rpc(connection, mask, 50, b'{"id":50,"method":"workspace.terminal","params":{}}')
        if (terminal.get("error") or {}).get("code") != "unsupported_method":
            raise RuntimeError(f"workspace.terminal did not fail visibly: {terminal}")
        save_path = ROOT / "target/k-desktop-host/smoke-save.txt"
        save_path.parent.mkdir(parents=True, exist_ok=True)
        original = "K save original\n"
        save_path.write_text(original, encoding="utf-8")
        request = json.dumps({"id": 11, "method": "workspace.saveFile", "params": {
            "cwd": str(ROOT), "path": "target/k-desktop-host/smoke-save.txt", "original": original, "text": "K save updated\n",
        }}, separators=(",", ":")).encode()
        reply = send_rpc(connection, mask, 11, request)
        if "error" in reply or save_path.read_text(encoding="utf-8") != "K save updated\n":
            raise RuntimeError(f"unexpected workspace.saveFile response: {reply}")
        save_path.unlink()
        request = b'{"id":12,"method":"fs.find","params":{"cwd":"' + str(ROOT).encode() + b'","query":"AGENTS.md","limit":30}}'
        reply = send_rpc(connection, mask, 12, request)
        if not any(path.endswith("AGENTS.md") for path in reply.get("result", {}).get("paths", [])):
            raise RuntimeError(f"unexpected fs.find response: {reply}")
        entry_a = "target/k-desktop-host/smoke-entry-a.txt"
        entry_b = "target/k-desktop-host/smoke-entry-b.txt"
        for p in (ROOT / entry_a, ROOT / entry_b):
            if p.exists():
                p.unlink()
        for rid, params in (
            (120, {"action": "create", "cwd": str(ROOT), "path": entry_a, "directory": False}),
            (121, {"action": "move", "cwd": str(ROOT), "path": entry_a, "destination": entry_b}),
            (122, {"action": "trash", "cwd": str(ROOT), "path": entry_b}),
        ):
            req = json.dumps({"id": rid, "method": "workspace.entry", "params": params}, separators=(",", ":")).encode()
            rep = send_rpc(connection, mask, rid, req)
            if "error" in rep:
                raise RuntimeError(f"unexpected workspace.entry response: {rep}")
        if (ROOT / entry_a).exists() or (ROOT / entry_b).exists():
            raise RuntimeError("workspace.entry did not clean up moved/trashed file")
        request = json.dumps({"id": 11, "method": "threads.start", "params": {
            "agentId": "aster", "cwd": str(ROOT), "content": [{"type": "text", "text": "K desktop persistence smoke"}], "options": {},
        }}, separators=(",", ":")).encode()
        reply = send_rpc(connection, mask, 11, request)
        result = reply.get("result", {})
        thread = result.get("thread", {})
        if not thread.get("id", "").startswith("aster:") or not result.get("items", {}).get("items"):
            raise RuntimeError(f"unexpected threads.start response: {reply}")
        if thread.get("title") != "K desktop persistence smoke":
            raise RuntimeError(f"threads.start did not set default title: {thread}")
        # Verify concurrent HTTP still responds while the WebSocket is open.
        with urllib.request.urlopen(f"http://127.0.0.1:{port}/api/health", timeout=1.0) as health_resp:
            if health_resp.status != 200 or BUILD_ID not in health_resp.read().decode():
                raise RuntimeError("concurrent HTTP failed while WebSocket was open")
        request = json.dumps({"id": 12, "method": "threads.send", "params": {
            "threadId": thread["id"], "content": [{"type": "text", "text": "second K message"}],
        }}, separators=(",", ":")).encode()
        reply = send_rpc(connection, mask, 12, request)
        if "error" in reply:
            raise RuntimeError(f"unexpected threads.send response: {reply}")
        request = json.dumps({"id": 13, "method": "threads.items", "params": {"threadId": thread["id"]}}, separators=(",", ":")).encode()
        reply = send_rpc(connection, mask, 13, request)
        items = reply.get("result", {}).get("items", [])
        if len(items) != 2 or items[-1].get("content", [{}])[0].get("text") != "second K message":
            raise RuntimeError(f"unexpected persisted items: {reply}")
        request = json.dumps({"id": 14, "method": "threads.find", "params": {"threadId": thread["id"], "query": "second"}}, separators=(",", ":")).encode()
        reply = send_rpc(connection, mask, 14, request)
        matches = reply.get("result", {}).get("matches", [])
        if len(matches) != 1 or matches[0].get("count") != 1:
            raise RuntimeError(f"unexpected thread search: {reply}")
        request = json.dumps({"id": 15, "method": "threads.raw", "params": {"threadId": thread["id"], "limit": 2000}}, separators=(",", ":")).encode()
        reply = send_rpc(connection, mask, 15, request)
        entries = reply.get("result", {}).get("entries", [])
        if len(entries) != 2 or entries[-1].get("direction") != "sent":
            raise RuntimeError(f"unexpected raw thread log: {reply}")
        request = json.dumps({"id": 16, "method": "threads.update", "params": {"threadId": thread["id"], "title": "K smoke title", "archived": True, "pinned": True}}, separators=(",", ":")).encode()
        reply = send_rpc(connection, mask, 16, request)
        updated = reply.get("result", {}).get("thread", {})
        if updated.get("title") != "K smoke title" or not updated.get("archived") or not updated.get("pinned"):
            raise RuntimeError(f"unexpected threads.update response: {reply}")
        request = json.dumps({"id": 17, "method": "threads.update", "params": {"threadId": thread["id"], "archived": False}}, separators=(",", ":")).encode()
        reply = send_rpc(connection, mask, 17, request)
        updated = reply.get("result", {}).get("thread", {})
        if updated.get("title") != "K smoke title" or updated.get("archived"):
            raise RuntimeError(f"threads.update lost title or archive state: {reply}")
        request = json.dumps({"id": 18, "method": "threads.delete", "params": {"threadId": thread["id"], "childIds": []}}, separators=(",", ":")).encode()
        reply = send_rpc(connection, mask, 18, request)
        if "error" in reply:
            raise RuntimeError(f"unexpected threads.delete response: {reply}")
        request = json.dumps({"id": 19, "method": "threads.items", "params": {"threadId": thread["id"]}}, separators=(",", ":")).encode()
        reply = send_rpc(connection, mask, 19, request)
        if reply.get("result", {}).get("items") != []:
            raise RuntimeError(f"deleted thread still has items: {reply}")
        request = json.dumps({"id": 20, "method": "settings.update", "params": {"patch": {"idleReleaseMinutes": 7, "closeToTray": False}}}, separators=(",", ":")).encode()
        reply = send_rpc(connection, mask, 20, request)
        settings = reply.get("result", {})
        if settings.get("idleReleaseMinutes") != 7 or settings.get("closeToTray") is not False or "voice" in settings:
            raise RuntimeError(f"unexpected settings.update response: {reply}")
        request = b'{"id":21,"method":"settings.get","params":{}}'
        reply = send_rpc(connection, mask, 21, request)
        settings = reply.get("result", {})
        if settings.get("idleReleaseMinutes") != 7 or "voice" in settings:
            raise RuntimeError(f"settings did not persist: {reply}")
        notifications = settings.get("notifications", {})
        if notifications.get("mode") != "notifications" or notifications.get("backgroundOnly") is not True:
            raise RuntimeError(f"unexpected notification defaults: {notifications}")
        request = b'{"id":71,"method":"settings.update","params":{"patch":{"notifications":{"onInput":false}}}}'
        reply = send_rpc(connection, mask, 71, request)
        if reply.get("result", {}).get("notifications") != notifications | {"onInput": False}:
            raise RuntimeError(f"notification settings did not merge: {reply}")
        request = b'{"id":22,"method":"settings.update","params":{"patch":{"notificationsEnabled":false}}}'
        reply = send_rpc(connection, mask, 22, request)
        settings = reply.get("result", {})
        if settings.get("idleReleaseMinutes") != 7 or settings.get("notificationsEnabled") is not False:
            raise RuntimeError(f"settings patches did not merge: {reply}")
        if settings.get("notifications") != notifications | {"mode": "off", "onInput": False}:
            raise RuntimeError(f"notification opt-out did not persist: {reply}")
        storage_probe = Path(tempfile.mkdtemp(prefix="k-storage-probe-")).resolve()
        try:
            storage_request = json.dumps({"id": 29, "method": "storage.set", "params": {
                "kind": "quick_chats", "path": str(storage_probe),
            }}, separators=(",", ":")).encode()
            storage_reply = send_rpc(connection, mask, 29, storage_request)
            storage = storage_reply.get("result", {})
            if "error" in storage_reply or storage.get("quickChats", {}).get("path") != str(storage_probe) or not storage.get("quickChats", {}).get("custom"):
                raise RuntimeError(f"storage.set quick_chats failed: {storage_reply}")
            quick_request = json.dumps({"id": 33, "method": "threads.start", "params": {
                "agentId": "aster", "cwd": str(ROOT), "content": [{"type": "text", "text": "K quick storage smoke"}], "options": {},
            }}, separators=(",", ":")).encode()
            quick_reply = send_rpc(connection, mask, 33, quick_request)
            quick_thread = quick_reply.get("result", {}).get("thread", {})
            if "error" in quick_reply or not quick_thread.get("id", "").startswith("aster:"):
                raise RuntimeError(f"threads.start did not use the configured quick-chat root: {quick_reply}")
            session_files = list((storage_probe / "sessions").glob("*/*/session.json"))
            if len(session_files) != 1:
                raise RuntimeError(f"quick-chat session was not persisted under the configured root: {session_files}")
            delete_request = json.dumps({"id": 34, "method": "threads.delete", "params": {
                "threadId": quick_thread["id"], "childIds": [],
            }}, separators=(",", ":")).encode()
            delete_reply = send_rpc(connection, mask, 34, delete_request)
            if "error" in delete_reply or list((storage_probe / "sessions").glob("*/*/session.json")):
                raise RuntimeError(f"quick-chat session cleanup failed: {delete_reply}")
            if "voice" in storage:
                raise RuntimeError("Retired model folder still present")
            for request_id, method, params in (
                (30, "storage.set", {"kind": "voice"}),
                (31, "settings.update", {"patch": {"voice": {"modelId": "legacy"}}}),
            ):
                request = json.dumps({"id": request_id, "method": method, "params": params}).encode()
                if "error" not in send_rpc(connection, mask, request_id, request):
                    raise RuntimeError(f"Retired voice setting accepted by {method}")
            reset = send_rpc(connection, mask, 32, b'{"id":32,"method":"storage.set","params":{"kind":"quick_chats"}}')
            if "error" in reset:
                raise RuntimeError(f"storage reset failed: {reset}")
        finally:
            shutil.rmtree(storage_probe, ignore_errors=True)
        # Verify KOffice status & live embedded session open/render/edit/close when staged.
        reply = send_rpc(connection, mask, 23, b'{"id":23,"method":"koffice.status","params":{}}')
        ko_status = reply.get("result", {})
        if ko_status.get("available"):
            ko_md = ROOT / "target/k-desktop-host/smoke-koffice.md"
            ko_md.write_text("# KOffice Smoke\n\nInitial paragraph.\n", encoding="utf-8")
            try:
                open_req = json.dumps({"id": 24, "method": "koffice.open", "params": {
                    "cwd": str(ROOT), "path": "target/k-desktop-host/smoke-koffice.md",
                    "width": 720, "height": 480, "dark": True, "english": True,
                }}, separators=(",", ":")).encode()
                opened = send_rpc(connection, mask, 24, open_req).get("result", {})
                sid = opened.get("sessionId")
                if not sid or opened.get("kind") != "md" or not opened.get("frameSeq"):
                    raise RuntimeError(f"unexpected koffice.open response: {opened}")
                frame_req = urllib.request.Request(
                    f"http://127.0.0.1:{port}/api/koffice/frame?session={sid}&v={opened['frameSeq']}",
                    headers={"Authorization": f"Bearer {token}"},
                )
                with urllib.request.urlopen(frame_req, timeout=2.0) as frame_resp:
                    png = frame_resp.read()
                    if frame_resp.status != 200 or png[:8] != b"\x89PNG\r\n\x1a\n":
                        raise RuntimeError(f"invalid koffice frame PNG ({frame_resp.status}, {len(png)} bytes)")
                exec_req = json.dumps({"id": 25, "method": "koffice.execute", "params": {
                    "sessionId": sid, "expected": 0, "command": {"action": "type_text", "text": "Smoke line 2"},
                }}, separators=(",", ":")).encode()
                edited = send_rpc(connection, mask, 25, exec_req).get("result", {})
                if edited.get("revision") != 1 or not edited.get("dirty"):
                    raise RuntimeError(f"unexpected koffice.execute response: {edited}")
                save_req = json.dumps({"id": 26, "method": "koffice.save", "params": {
                    "sessionId": sid, "expected": 1,
                }}, separators=(",", ":")).encode()
                saved = send_rpc(connection, mask, 26, save_req).get("result", {})
                if not saved.get("saved") or saved.get("conflict"):
                    raise RuntimeError(f"unexpected koffice.save response: {saved}")
                if "Smoke line 2" not in ko_md.read_text(encoding="utf-8"):
                    raise RuntimeError("koffice.save did not persist edited Markdown")
                close_req = json.dumps({"id": 27, "method": "koffice.close", "params": {"sessionId": sid, "discard": True}}, separators=(",", ":")).encode()
                send_rpc(connection, mask, 27, close_req)
            finally:
                if ko_md.exists():
                    ko_md.unlink()


def send_rpc(connection: socket.socket, mask: bytes, expected_id: int, request: bytes) -> dict:
    connection.sendall(masked_frame(request, mask))
    while True:
        frame = connection.recv(2)
        if len(frame) != 2 or frame[0] != 0x81:
            raise RuntimeError(f"unexpected WebSocket reply header for id {expected_id}: {frame!r}")
        reply = json.loads(read_frame_body(connection, frame))
        if "event" in reply and "id" not in reply:
            continue
        if reply.get("id") != expected_id:
            raise RuntimeError(f"unexpected RPC id {reply.get('id')} (wanted {expected_id}): {reply}")
        return reply


def masked_frame(payload: bytes, mask: bytes) -> bytes:
    size = len(payload)
    if size < 126:
        header = bytes((0x81, 0x80 | size))
    elif size < 65536:
        header = bytes((0x81, 0xFE)) + struct.pack("!H", size)
    else:
        header = bytes((0x81, 0xFF)) + struct.pack("!Q", size)
    masked = bytes(byte ^ mask[index % 4] for index, byte in enumerate(payload))
    return header + mask + masked


def read_frame_body(connection: socket.socket, frame: bytes) -> bytes:
    size = frame[1] & 0x7F
    if size == 126:
        size = struct.unpack("!H", connection.recv(2))[0]
    elif size == 127:
        size = struct.unpack("!Q", connection.recv(8))[0]
    data = b""
    while len(data) < size:
        data += connection.recv(size - len(data))
    return data


def main() -> None:
    parser = argparse.ArgumentParser()
    parser.add_argument("action", choices=("build", "smoke"))
    args = parser.parse_args()
    binary = build()
    if args.action == "smoke":
        smoke(binary)
    print(binary)


if __name__ == "__main__":
    main()

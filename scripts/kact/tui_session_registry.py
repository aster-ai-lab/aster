"""Run local+remote session search with a loopback-only HTTP registry.

Compare the two clients' exact output and check the request method, encoded
URL, selected credential class and timeout. No credential or raw payload is
recorded. All sessions, prompts and credentials are synthetic.
"""
import argparse
from concurrent.futures import ThreadPoolExecutor
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer
import hashlib
import json
from pathlib import Path
import secrets
import subprocess
import tempfile
import threading
import time
import urllib.parse

from candidate import dump
from live_cli import require
import replay
from toolchain import EXE, sha
from tui_doctor import identify
from tui_sessions import populate

QUERY = "汉字 a+b&!~*  "
CASES = {
    "anon": {},
    "deployment": dict(deployment=True),
    "zero": dict(limit=0),
    "limit": dict(limit=1),
    "remote-only-limit": dict(limit=1, query="qzxunmatchedremote"),
    "large-limit": dict(limit=37),
    "combined": dict(local=True, limit=2),
    "local-full": dict(local=True, limit=1),
    "empty": dict(response="empty"),
    "malformed": dict(response="malformed"),
    "partial": dict(response="partial"),
    "unauthorized": dict(status=401),
    "deployment-invalid": dict(status=401, deployment=True),
    "forbidden": dict(status=403),
    "server-error": dict(status=500),
    "socket-closed": dict(response="disconnect"),
    "timeout": dict(response="timeout"),
}


def record(identifier, title):
    return dict(sessionId=identifier, summary=title, firstPrompt="a👋" * 42, lastTurnNumber=3,
                createdAt="2024-07-02T12:30:00Z", updatedAt="2024-07-02T12:30:00Z",
                cwd="/synthetic", status="active", gcsTracePrefix="x", gcsBucket="y")


class Registry(BaseHTTPRequestHandler):
    def log_message(self, *_):
        pass

    def do_CONNECT(self):
        self.server.violations.append("unexpected tunnel")
        self.send_error(403)

    def do_GET(self):
        server = self.server
        auth = self.headers.get("Authorization")
        server.requests.append(dict(url_ok=self.path == server.expected_url,
                                    authorization_ok=auth == server.expected_auth,
                                    token_header_absent="X-Aster-Token-Auth" not in self.headers,
                                    absent_model_key=server.model_key not in self.headers.as_string()))
        if server.mode == "disconnect":
            self.close_connection = True
            return
        if server.mode == "timeout":
            time.sleep(7)
            return
        self.send_response(server.status)
        self.send_header("Content-Type", "application/json")
        self.send_header("Content-Length", str(len(server.payload)))
        self.end_headers()
        self.wfile.write(server.payload)


def execute(client, local_id, work, env, *, response="normal", deployment=False, status=200, limit=20, local=False, query=QUERY):
    query = local_id if local else query
    with ThreadingHTTPServer(("127.0.0.1", 0), Registry) as server:
        endpoint = f"http://127.0.0.1:{server.server_port}"
        env = env | dict(GROK_CLI_CHAT_PROXY_BASE_URL=endpoint + "/v1", HTTP_PROXY=endpoint,
                         HTTPS_PROXY=endpoint, ALL_PROXY=endpoint, NO_PROXY="127.0.0.1")
        server.model_key = secrets.token_hex(24)
        env["ASTER_API_KEY"] = server.model_key
        key = secrets.token_hex(24)
        if deployment:
            env["GROK_DEPLOYMENT_KEY"] = key
        server.expected_auth = "Bearer " + key if deployment else None
        encoded = urllib.parse.quote_plus(query, safe="*").replace("~", "%7E")
        server.expected_url = f"/v1/sessions/search?limit={max(100, 3 * limit)}&query={encoded}"
        server.requests, server.violations = [], []
        server.mode, server.status = response, status
        rows = [record("remote-1", "  "), record("remote-2", "Title 示例")]
        if local:
            rows.insert(0, record(local_id, "Should be omitted"))
        if response == "empty":
            rows.clear()
        if response == "partial":
            rows.append({"sessionId": "invalid"})
        server.payload = b"{" if response == "malformed" else json.dumps(dict(sessions=rows)).encode()
        threading.Thread(target=server.serve_forever, args=(.02,), daemon=True).start()
        started = time.monotonic()
        try:
            run = subprocess.run([client, "sessions", "search", query, "--limit", str(limit)],
                                 cwd=work, env=env, stdin=subprocess.DEVNULL, capture_output=True, timeout=15)
        finally:
            server.shutdown()
        elapsed = time.monotonic() - started
        if any(value.encode() in run.stdout + run.stderr for value in (key, server.model_key)):
            server.violations.append("credential_echo")
        if run.returncode != 0:
            server.violations.append("search_status")
        if len(server.requests) != 1 or not all(all(row.values()) for row in server.requests):
            server.violations.append("registry_request")
        if response == "timeout" and (elapsed < 4.8 or b"timed out" not in run.stderr):
            server.violations.append("deadline")
        if response == "normal" and status == 200:
            if local and (run.stdout.count(local_id.encode()) != 1 or b"Should be omitted" in run.stdout):
                server.violations.append("local_priority")
            # The prefix "a" in QUERY matches both "Earlier activity" and
            # "Aster" in the shared local history. Those hits take priority.
            expected_local = 1 if local else 2 if query == QUERY else 0
            if run.stdout.count(b" (score: ") != min(limit, expected_local):
                server.violations.append("local_count")
            expected_remote = min(2, max(0, limit - expected_local))
            if run.stdout.count(b" (remote)") != expected_remote:
                server.violations.append("remote_count")
            if expected_remote and b"remote-1 (remote)" not in run.stdout:
                server.violations.append("remote_order")
        return dict(status=run.returncode, stdout=hashlib.sha256(run.stdout).hexdigest(),
                    stderr=hashlib.sha256(run.stderr).hexdigest(), elapsed_ms=round(elapsed * 1000),
                    requests=server.requests, faults=server.violations)


def check(clients, log):
    rows = []
    with tempfile.TemporaryDirectory(prefix="Aster search 中文 ") as temp, \
            ThreadingHTTPServer(("127.0.0.1", 0), replay.Model) as model:
        root = Path(temp).resolve()
        work = root / "临时 目录"
        work.mkdir()
        origin = f"http://127.0.0.1:{model.server_port}"
        env = replay.test_environment(root, model.server_port)
        env.update(GROK_HOME=str(root / ".aster"), GROK_MANAGED_CONFIG="0", ASTER_DISABLE_CODEX_ACCOUNT="1",
                   HTTP_PROXY=origin, HTTPS_PROXY=origin, ALL_PROXY=origin, NO_PROXY="127.0.0.1")
        model.requests = []
        threading.Thread(target=model.serve_forever, args=(.02,), daemon=True).start()
        try:
            local_id = populate(root, work, env, clients["A"])
        finally:
            model.shutdown()
        with ThreadPoolExecutor(max_workers=2) as pool:
            for case, config in CASES.items():
                # The clients share the read-only input history. Only the
                # reference may maintain a private FTS cache outside it.
                calls = {arm: pool.submit(execute, path, local_id, work, env, **config)
                         for arm, path in clients.items()}
                result = {arm: job.result() for arm, job in calls.items()}
                diff = [key for key in ("status", "stdout", "stderr", "requests")
                        if result["A"][key] != result["B"][key]]
                diff.extend(arm + "-contract" for arm, row in result.items() if row["faults"])
                row = dict(case=case, **result, differences=diff, equal=not diff)
                rows.append(row)
                log.write(json.dumps(row, ensure_ascii=False) + "\n")
                log.flush()
                print(case, diff or "ok", flush=True)
    return rows


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    for name in ("baseline", "candidate", "out"):
        parser.add_argument("--" + name, required=True, type=Path)
    args = parser.parse_args()
    clients = {arm: (folder / ("aster" + EXE)).resolve(strict=True)
               for arm, folder in (("A", args.baseline), ("B", args.candidate))}
    inputs = {arm: identify(client) for arm, client in clients.items()}
    args.out.mkdir(parents=True, mode=0o700)
    dump(args.out / "manifest.json", dict(schema="aster.k.tui-registry.v1", arms=inputs, cases=CASES,
         script=sha(Path(__file__)), comparison=__doc__, release_eligible=False))
    with (args.out / "trials.jsonl").open("x", encoding="utf-8", newline="\n") as log:
        rows = check(clients, log)
    require(inputs == {arm: identify(client) for arm, client in clients.items()}, "pair changed during test")
    failures = [row["case"] for row in rows if not row["equal"]]
    dump(args.out / "report.json", dict(manifest=sha(args.out / "manifest.json"),
         trials=sha(args.out / "trials.jsonl"), total=len(rows), passed=len(rows) - len(failures),
         failed=failures, same_pair=inputs["A"] == inputs["B"], release_eligible=False))
    if failures:
        raise SystemExit(1)


if __name__ == "__main__":
    main()

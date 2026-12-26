"""Verify that unsupported registry settings keep session search local."""
import argparse
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer
import json
from pathlib import Path
import secrets
import subprocess
import sys
import tempfile
import threading

sys.path.insert(0, str(Path(__file__).resolve().parents[3] / "scripts/kact"))
from replay import test_environment


CASES = ("GROK_CONFIG", "GROK_CONFIG_PATH", "auth.json", "managed_config.toml",
         "config.toml", "requirements.toml", "managed_config.sig.json",
         "endpoint-with-query", "unsupported-proxy")
WARNING = b"warning: remote session search unavailable; searched local sessions only.\n"


class Server(ThreadingHTTPServer):
    connections = 0

    def verify_request(self, request, client_address):
        # Catch attempts even if the client never writes an HTTP request.
        self.connections += 1
        return True


class Registry(BaseHTTPRequestHandler):
    def log_message(self, *_):
        pass

    def do_GET(self):
        if self.path != "/v1/sessions/search?limit=100&query=keyword":
            self.send_error(400)
            return
        body = b'{"sessions":[]}'
        self.send_response(200)
        self.send_header("Content-Type", "application/json")
        self.send_header("Content-Length", str(len(body)))
        self.end_headers()
        self.wfile.write(body)


def check(client, case):
    with tempfile.TemporaryDirectory(prefix="Aster 查询 ") as temp, \
            Server(("127.0.0.1", 0), Registry) as server:
        root = Path(temp).resolve()
        work, home = root / "working directory", root / ".aster"
        work.mkdir()
        home.mkdir()
        origin = f"http://127.0.0.1:{server.server_port}"
        env = test_environment(root, server.server_port)
        env.update(GROK_HOME=str(home), GROK_CLI_CHAT_PROXY_BASE_URL=origin + "/v1",
                   HTTP_PROXY=origin, HTTPS_PROXY=origin, ALL_PROXY=origin,
                   NO_PROXY="127.0.0.1", GROK_MANAGED_CONFIG="0", ASTER_DISABLE_CODEX_ACCOUNT="1")
        marker = secrets.token_hex(24)
        overlay = json.dumps({"marker": marker})
        if case == "GROK_CONFIG":
            env[case] = overlay
        elif case == "GROK_CONFIG_PATH":
            path = root / "extra settings.json"
            path.write_text(overlay, encoding="utf-8")
            env[case] = str(path)
        elif case == "endpoint-with-query":
            env["GROK_CLI_CHAT_PROXY_BASE_URL"] += "?unexpected=" + marker
        elif case == "unsupported-proxy":
            env.update(HTTP_PROXY=f"socks5://127.0.0.1:{server.server_port}", NO_PROXY="localhost")
        elif case != "control":
            contents = overlay if case.endswith(".json") else f'marker = "{marker}"\n'
            (home / case).write_text(contents, encoding="utf-8")

        thread = threading.Thread(target=server.serve_forever, args=(.02,), daemon=True)
        thread.start()
        try:
            run = subprocess.run([client, "sessions", "search", "keyword"], cwd=work, env=env,
                                 stdin=subprocess.DEVNULL, capture_output=True, timeout=12)
        finally:
            server.shutdown()
            thread.join()
        if marker.encode() in run.stdout + run.stderr:
            raise AssertionError(f"{case} exposed a configuration value")
        control = case == "control"
        if server.connections != int(control):
            raise AssertionError(f"{case} opened {server.connections} registry connections")
        if run.returncode != 0 or run.stdout != b"\nTotal: 0\n" or run.stderr != (b"" if control else WARNING):
            raise AssertionError(f"{case} returned unexpected status or output")


if __name__ == "__main__":
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("client", type=Path)
    binary = parser.parse_args().client.resolve(strict=True)
    check(binary, "control")
    print("Loopback control passed", flush=True)
    for name in CASES:
        check(binary, name)
        print(name, "passed", flush=True)

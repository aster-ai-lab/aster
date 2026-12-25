"""Test-side loopback listener for a Docker container with networking disabled.

Only the isolated meter credential crosses stdin. Frames contain request and
response bytes, never the user's upstream endpoint or credentials.
"""
from base64 import b64encode, b64decode, urlsafe_b64encode
import hashlib
import hmac
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer
import json
import os
from pathlib import Path
from queue import Queue
import socket
import ssl
import subprocess
import sys
import threading
import time


# Valid only inside a private, networkless container. Neither a user profile
# nor a host trust store is mounted. Discard the CA and server keys before ACP.
def account_site(account, root, token, ip, check):
    if check not in ("trusted", "wrong_name", "untrusted"):
        raise ValueError("unknown certificate fixture")
    routes = Path("/proc/net/route").read_text().splitlines()[1:]
    if (any(row.split()[1] == "00000000" for row in routes) or
            {iface for _, iface in socket.if_nameindex()} != {"lo", "eth0"} or
            not ip.startswith("192.0.2.") or socket.gethostbyname(socket.gethostname()) != ip):
        raise ValueError("unexpected interface")
    host = {"codex":"chatgpt.com", "grok":"cli-chat-proxy.grok.com"}[account]
    if socket.gethostbyname_ex(host)[2] != [ip]:
        raise ValueError("unisolated fixture")
    ssl_dir = root / "tls"
    ssl_dir.mkdir(mode=0o700)
    os.umask(0o077)

    def openssl(*args):
        subprocess.run(["openssl", *args], cwd=ssl_dir, check=True, stdin=subprocess.DEVNULL,
                       stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL, timeout=20)

    openssl("req", "-x509", "-newkey", "rsa:2048", "-noenc", "-days", "1", "-subj", "/CN=Aster Fixture CA",
            "-addext", "basicConstraints=critical,CA:true,pathlen:0", "-addext", "keyUsage=critical,keyCertSign",
            "-keyout", "ca.key", "-out", "ca.pem")
    identity = "unrelated.invalid" if check == "wrong_name" else host
    openssl("req", "-newkey", "rsa:2048", "-noenc", "-subj", "/CN=" + identity,
            "-keyout", "server.key", "-out", "server.csr")
    (ssl_dir/"ext").write_text("basicConstraints=CA:FALSE\nextendedKeyUsage=serverAuth\nsubjectAltName=DNS:"+identity+"\n")
    openssl("x509", "-req", "-in", "server.csr", "-CA", "ca.pem", "-CAkey", "ca.key", "-CAcreateserial",
            "-extfile", "ext", "-days", "1", "-out", "server.pem")
    context = ssl.SSLContext(ssl.PROTOCOL_TLS_SERVER)
    context.load_cert_chain(ssl_dir/"server.pem", ssl_dir/"server.key")
    for file in ssl_dir.iterdir():
        if file.name != "ca.pem" or check == "untrusted":
            file.unlink()
    if check == "untrusted":
        # An unrelated valid root, with identical permissions and location.
        openssl("req", "-x509", "-newkey", "rsa:2048", "-noenc", "-days", "1", "-subj", "/CN=Other CA",
                "-addext", "basicConstraints=critical,CA:true", "-keyout", "other.key", "-out", "ca.pem")
        (ssl_dir/"other.key").unlink()
    model = "k3.2-flash"
    alias = account + "/" + model
    if account == "codex":
        expiry = json.dumps({"exp":int(time.time()) + 900}).encode()
        token = "fixture." + urlsafe_b64encode(expiry).decode().rstrip("=") + "." + token
        auth = dict(tokens=dict(access_token=token, account_id="fixture-only"))
        cache = dict(models=[dict(slug=model, display_name="Synthetic model", context_window=65536)])
        path = "/backend-api/codex/responses"
        headers = {"chatgpt-account-id":"fixture-only", "openai-beta":"responses=experimental",
                   "originator":"codex_cli_rs"}
    else:
        auth = dict(default=dict(key=token))
        cache = dict(grok_version="0.1.202", models={model:dict(info=dict(name="Synthetic model"))})
        path = "/v1/chat/completions"
        headers = {"x-xai-token-auth":"xai-grok-cli", "x-grok-client-version":"0.1.202"}
    profile = root/"home"/("."+account)
    profile.mkdir(mode=0o700)
    (profile/"auth.json").write_text(json.dumps(auth))
    (profile/"models_cache.json").write_text(json.dumps(cache))
    (root/"config.acl").write_text('default_model="'+alias+'"\nmemory { llm_extraction=false }\n')
    return context, path, {"Host":host, **headers}, token


def send(item):
    with writing:
        print(json.dumps(item, separators=(",", ":")), flush=True)


class Listener(ThreadingHTTPServer):
    def get_request(self):
        try:
            client = super().get_request()
        except ssl.SSLError as exc:
            self.alerts.append(exc.reason or "unknown")
            raise
        self.accepted += 1
        return client


class Relay(BaseHTTPRequestHandler):
    def log_message(self, *args):
        pass

    def do_POST(self):
        if check != "trusted":
            return self.send_error(403)
        if (self.path != endpoint or any(self.headers.get(k) != v for k,v in required.items())
                or not hmac.compare_digest(self.headers.get("Authorization", "").encode(),
                                           ("Bearer " + token).encode())):
            return self.send_error(403)
        size = int(self.headers.get("Content-Length", "-1"))
        if not 0 < size <= 64 * 1024 * 1024:
            return self.send_error(413)
        raw = self.rfile.read(size)
        if len(raw) != size:
            return self.send_error(400)
        q = Queue()
        with admission:
            index = len(waiters)
            if index >= 10:
                return self.send_error(429)
            waiters.append(q)
        send([index, b64encode(raw).decode("ascii")])
        code, media = q.get(timeout=145)
        self.send_response(code)
        self.send_header("Content-Type", media)
        self.send_header("Connection", "close")
        self.end_headers()
        while True:
            part = q.get(timeout=145)
            if not part:
                return
            self.wfile.write(b64decode(part, validate=True))
            self.wfile.flush()


if __name__ == "__main__":
    writing, admission = threading.Lock(), threading.Lock()
    waiters = []
    token, files = json.loads(sys.stdin.readline())
    root = Path("/tmp/case")
    workspace = root / "workspace"
    workspace.mkdir(parents=True)
    (root / "home").mkdir()
    for name, data in files.items():
        path = (workspace / name).resolve()
        if not path.is_relative_to(workspace):
            raise ValueError("invalid fixture")
        path.parent.mkdir(parents=True, exist_ok=True)
        path.write_text(data, encoding="utf-8")
    tls, endpoint, required = None, "/v1/chat/completions", {}
    address = ("127.0.0.1", 0)
    check = "trusted"
    if sys.argv[1:]:
        check = sys.argv[3]
        tls, endpoint, required, token = account_site(sys.argv[1], root, token, sys.argv[2], check)
        address = (sys.argv[2], 443)
    with Listener(address, Relay) as server:
        server.alerts = []
        server.accepted = 0
        if tls:
            server.socket = tls.wrap_socket(server.socket, server_side=True)
        else:
            config = root / "config.acl"
            config.write_text('providers "kimi-03" {\n  base_url = "http://127.0.0.1:%d/v1"\n'
                              '  api_key = "%s"\n  models "k3.2-flash" {}\n}\n' % (server.server_port, token))
            config.chmod(0o600)
        worker = threading.Thread(target=server.serve_forever, args=(.02,), daemon=True)
        worker.start()
        agents = [path for path in (Path("/opt/aster-acp"), Path("/opt/aster-acp.exe")) if path.is_file()]
        if len(agents) != 1:
            raise ValueError("ambiguous probe")
        with agents[0].open("rb") as agent:
            send(["ready", hashlib.file_digest(agent, "sha256").hexdigest()])
        for line in sys.stdin:
            index, part = json.loads(line)
            waiters[index].put(part)
        server.shutdown()
        worker.join()
        if check != "trusted":
            send([-1, dict(alerts=server.alerts, accepted=server.accepted)])
    if any((workspace / name).read_text(encoding="utf-8") != data for name, data in files.items()):
        raise SystemExit(1)

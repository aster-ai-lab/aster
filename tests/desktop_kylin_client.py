"""Check the standalone Desktop browser client without an installed agent."""

import http.client
import json
from pathlib import Path
import select
import subprocess
import sys
import tempfile
from urllib.parse import urlsplit

from acp_musl import MACHINES, check_elf, check_no_ubsan


def smoke(binary, dist):
    image = binary.read_bytes()
    check_elf(image, MACHINES["x86_64"])
    check_no_ubsan(image)
    with tempfile.TemporaryDirectory() as home, subprocess.Popen(
        [binary.resolve(), "serve", "--port", "0"],
        cwd=home,
        env={"HOME": home, "ASTER_HOME": home, "PATH": home},
        stdout=subprocess.PIPE,
        stderr=subprocess.DEVNULL,
    ) as process:
        try:
            if not select.select([process.stdout], [], [], 30)[0]:
                raise TimeoutError("Desktop did not report a local address")
            url = urlsplit(process.stdout.readline(512).decode("utf-8").strip())
            if url.hostname != "127.0.0.1" or not url.port or not url.fragment.startswith("token="):
                raise ValueError("Expected a local Desktop authentication URL")
            check_server(url, dist)
        finally:
            process.kill()
    print("Verified static x86_64 Desktop client, embedded UI and local login")


def check_server(url, dist):
    conn = http.client.HTTPConnection(url.hostname, url.port, timeout=10)
    try:
        entry, = (dist / "assets").glob("index-*.js")
        for route, path in [("/", dist / "index.html"), ("/assets/" + entry.name, entry)]:
            conn.request("GET", route)
            reply = conn.getresponse()
            if reply.status != 200 or not path.stat().st_size or reply.read() != path.read_bytes():
                raise ValueError(f"Missing or stale embedded Desktop resource at {route}")
        conn.request("GET", "/api/auth/session")
        if conn.getresponse().status != 401:
            raise ValueError("Expected an unauthenticated session to be rejected")
        conn.close()
        conn.request("POST", "/api/auth/local", json.dumps({"token": url.fragment[6:]}),
                     {"Content-Type": "application/json"})
        login = conn.getresponse()
        if login.status != 200:
            raise ValueError("Local login failed")
        session = json.load(login)["session"]
        conn.request("GET", "/api/auth/session", headers={"Authorization": f"Bearer {session}"})
        reply = conn.getresponse()
        if reply.status != 200 or json.load(reply) != {"authenticated": True, "remoteClient": False}:
            raise ValueError("Expected an authenticated local session")
    finally:
        conn.close()


if __name__ == "__main__":
    smoke(Path(sys.argv[1]), Path(sys.argv[2]))

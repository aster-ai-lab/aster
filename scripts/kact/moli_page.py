"""Loopback-only JavaScript challenge, served to the verified local renderer."""
from contextlib import contextmanager
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer
import json
from pathlib import Path
import threading

from moli_archive import MANIFEST, member_hash
from toolchain import ARCH, EXE, SYSTEM, sha


def extract_binary(archive, destination):
    import tarfile
    import zipfile
    from pathlib import PurePosixPath
    import shutil
    manifest = json.loads(MANIFEST.read_bytes())
    target = {"arm64": "aarch64", "x64": "x86_64"}[ARCH] + "-" + {
        "darwin": "apple-darwin", "linux": "unknown-linux-gnu", "win32": "pc-windows-msvc"}[SYSTEM]
    if archive.stat().st_size > 134217728 or sha(archive) != manifest["assets"][target]["sha256"]:
        raise ValueError("Unpinned Moli release")
    digest, _ = member_hash(archive)
    with (zipfile.ZipFile(archive) if EXE else tarfile.open(archive)) as package:
        names = package.namelist() if EXE else package.getnames()
        name, = [s for s in names if PurePosixPath(s).name == "moli"+EXE]
        with (package.open(name) if EXE else package.extractfile(name)) as src, destination.open("xb") as out:
            shutil.copyfileobj(src, out)
    if sha(destination) != digest:
        raise ValueError("Moli binary changed")
    destination.chmod(0o700)
    return digest


@contextmanager
def serve(code):
    if not code.isascii() or not code.isalnum():
        raise ValueError("Invalid challenge")
    body = ('<!doctype html><html><body><p id="result">waiting</p><script>'
            'document.getElementById("result").textContent=String.fromCharCode('
            + ','.join(str(ord(c)) for c in code) + ');</script></body></html>').encode()
    hits = []

    class Page(BaseHTTPRequestHandler):
        def log_message(self, *args):
            pass

        def do_GET(self):
            if self.path != "/fixture":
                self.send_error(404)
                return
            hits.append(True)
            self.send_response(200)
            self.send_header("Content-Type", "text/html; charset=utf-8")
            self.send_header("Content-Length", str(len(body)))
            self.end_headers()
            self.wfile.write(body)

    with ThreadingHTTPServer(("127.0.0.1", 0), Page) as server:
        thread = threading.Thread(target=server.serve_forever, kwargs={"poll_interval": 0.05}, daemon=True)
        thread.start()
        try:
            yield f"http://127.0.0.1:{server.server_port}/fixture", hits
        finally:
            server.shutdown()
            thread.join()

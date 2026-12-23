"""Run on an unlocked Mac with Accessibility access and Simplified Pinyin selected."""
import json
import runpy
import subprocess
import sys
import tempfile
import threading
import time
from http.server import ThreadingHTTPServer
from pathlib import Path

relay = runpy.run_path(str(Path(__file__).resolve().parents[1] / "2026-12-23-e2e-interaction/run.py"))
binary, helper = map(lambda p: Path(p).resolve(), sys.argv[1:])
release = threading.Event()


class Handler(relay["Relay"]):
    def do_POST(self):
        if not release.wait(120):
            self.send_error(504)
            return
        super().do_POST()


def exercise(proc, mode):
    def ax(*args):
        result = subprocess.check_output([helper, str(proc.pid), *args], text=True).strip()
        if args[0] in ("AXPress", "setfocus"):
            assert result == "0", args
        return result

    def wait(term, visible=True):
        end = time.monotonic() + 22
        while time.monotonic() < end:
            assert proc.poll() is None, term
            tree = " ".join(ax("tree").split())
            if (term in tree) == visible:
                return tree
            time.sleep(.2)
        raise RuntimeError(term)

    tray = "AXMenuBarItem AXMenuExtra"
    wait(tray)
    ax("active")
    wait("AXTextArea")
    if mode == "idle":
        ax("setfocus", "AXTextArea")
        assert "SCIM.ITABC" in ax("ime", "current")
        ax("input", "37", "34", "45", "5", "13", "0", "34")
        time.sleep(.8)
        ax("input", "49")
        time.sleep(.4)
        ax("input", *(["123", "124"] * 5))
        assert ax("value", "AXTextArea") == "另外"
        ax("key", "51", "51")
        time.sleep(.5)
        assert ax("value", "AXTextArea") == ""
        ax("text", "/")
        time.sleep(.6)
        wait("AXStaticText Commands")
        ax("text", "tmp/demo.py")
        wait("AXStaticText Commands", False)
        assert ax("value", "AXTextArea") == "/tmp/demo.py"
        ax("AXPress", "AXButton Settings")
        time.sleep(.8)
        before = " ".join(ax("tree").split())
        assert "Settings" in before
        ax("input", "51")
        time.sleep(.4)
        after = " ".join(ax("tree").split())
        if after != before:
            import difflib
            print([line for line in difflib.ndiff(before.split(), after.split()) if not line.startswith(" ")][:25])
        assert after == before
        ax("key", "53")
        wait("Idle")
        ax("AXPress", "AXButton AXCloseButton")
        wait("AXWindow", False)
        ax("left", tray)
        wait("AXWindow")
        ax("cmd", "12")
    else:
        wait("1 task running")
        if mode == "waiting":
            release.set()
            wait("1 awaiting confirmation")
        ax("cmd", "12")
        assert "AXSheet" in wait("AXButton Cancel")
        ax("AXPress", "AXButton Cancel")
        wait("AXSheet", False)
        if mode == "running":
            wait("1 task running")
            ax("cmd", "12")
            wait("AXButton Continue in background")
            ax("AXPress", "AXButton Continue in background")
            wait("AXWindow", False)
            wait("1 task running")
            ax("right", tray)
            wait("AXMenuItem Quit")
            ax("left", "AXMenuItem Quit")
            wait("AXButton Quit and stop tasks")
            ax("AXPress", "AXButton Quit and stop tasks")
        else:
            wait("1 awaiting confirmation")
            ax("cmd", "12")
            wait("AXButton Quit and stop tasks")
            ax("AXPress", "AXButton Quit and stop tasks")
    assert proc.wait(timeout=12) == 0
    print(mode, "passed", flush=True)


def run(home, mode, port):
    project = home / "项目 desktop"
    project.mkdir()
    is_work = binary.name == "ToWork"
    client = home / (".towork/client" if is_work else ".aster/client")
    client.mkdir(parents=True)
    acl = client / "towork.acl" if is_work else home / ".aster/config.acl"
    acl.write_text(f'''default_model = "mock/previous"
memory {{ llm_extraction = false }}
providers "mock" {{
 protocol = "openai"
 base_url = "http://127.0.0.1:{port}/v1"
 api_key = "local-fixture"
 models "previous" {{}}
}}
''', encoding="utf-8")
    state = {"prefs": {"local": {"language": "en"}}}
    if mode != "idle":
        task = dict(id="task1", title="Background check", agentId="aster", cwd=str(project),
                    prompt="ask399", nextRun=int(time.time()*1000)-500, repeat="once",
                    paused=False, failed=False)
        state["scheduledTasks"] = {"task1": task}
    (client / "state.json").write_text(json.dumps(state), encoding="utf-8")
    env = dict(PATH="/usr/bin:/bin:/usr/sbin", HOME=str(home),
               ASTER_LOG_DIR=str(home/"logs"), ASTER_STATE_HOME=str(home/"state"),
               ASTER_MULTI_INSTANCE="1", TMPDIR=str(home))
    env["TOWORK_HOME" if is_work else "ASTER_HOME"] = str(client)
    with subprocess.Popen([binary], cwd=project, env=env, stdout=subprocess.DEVNULL,
                          stderr=subprocess.DEVNULL) as proc:
        try:
            exercise(proc, mode)
        finally:
            if proc.poll() is None:
                proc.terminate()


for mode in ("idle", "waiting", "running"):
    release.clear()
    with tempfile.TemporaryDirectory() as tmp, ThreadingHTTPServer(("127.0.0.1", 0), Handler) as server:
        threading.Thread(target=server.serve_forever, daemon=True).start()
        try:
            run(Path(tmp), mode, server.server_port)
        finally:
            server.shutdown()

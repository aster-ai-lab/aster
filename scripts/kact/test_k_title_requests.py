"""Run with ASTER_K_PAIR=/path/to/bin python3 -B scripts/kact/test_k_title_requests.py."""
import json
import os
from http.server import ThreadingHTTPServer
from pathlib import Path
import subprocess
import tempfile
import threading
import unittest

from k_bombadil_terminal import Provider, check, sha


TITLE = "Inspect the local sample file"
PROMPT = "Read sample.txt and report the marker."


class TitleProvider(Provider):
    def do_POST(self):
        server = self.server
        try:
            size = int(self.headers["Content-Length"])
            check(self.path == "/v1/chat/completions" and 0 < size < 4194304, "unexpected route")
            request = json.loads(self.rfile.read(size))
            check(request["model"] == server.model, "unexpected model")
            messages = request["messages"]
            if request["stream"]:
                check("read" in [t["function"]["name"] for t in request["tools"]], "read unavailable")
                server.main.append(messages[-1]["role"])
                self.send_response(200)
                self.send_header("Content-Type", "text/event-stream")
                self.end_headers()
                if messages[-1]["role"] == "user":
                    self.call("read", file_path="sample.txt")
                    return self.event({}, "tool_calls")
                call, = messages[-2]["tool_calls"]
                check(call["function"]["name"] == "read" and call["id"] == messages[-1]["tool_call_id"]
                      and "Cedar736" in messages[-1]["content"], "missing read result")
                self.event(dict(content="Cedar736"))
                return self.event({}, "stop")

            system = messages[0]["content"]
            check("session_title" in system and PROMPT in messages[-1]["content"]
                  and request["max_tokens"] == 512, "unexpected auxiliary request")
            content = json.dumps(dict(session_title=TITLE))
            if "tools" in request:
                tool, = request["tools"]
                check(tool["type"] == "function" and tool["function"]["name"] == "session_title"
                      and tool["function"]["parameters"]["required"] == ["session_title"] and request["tool_choice"] ==
                      dict(type="function", function=dict(name="session_title")), "wrong title tool")
                server.titles.append(("forced", server.status))
                if server.status != 200:
                    self.send_response(server.status)
                    self.send_header("Content-Length", "0")
                    return self.end_headers()
                call = dict(id="title-1", type="function", function=dict(name="session_title", arguments=content))
                message, finish = dict(role="assistant", tool_calls=[call]), "tool_calls"
            else:
                check("tool_choice" not in request and "No tools." in system
                      and json.loads(system.splitlines()[-1])["required"] == ["session_title"],
                      "missing JSON title schema")
                server.titles.append(("json", 200))
                message, finish = dict(role="assistant", content=content), "stop"
            data = json.dumps(dict(choices=[dict(index=0, message=message, finish_reason=finish)])).encode()
            self.send_response(200)
            self.send_header("Content-Type", "application/json")
            self.send_header("Content-Length", str(len(data)))
            self.end_headers()
            self.wfile.write(data)
        except Exception as exc:
            server.errors.append(str(exc))


@unittest.skipUnless(os.environ.get("ASTER_K_PAIR"), "set ASTER_K_PAIR to the K pair bin directory")
class TitleRequests(unittest.TestCase):
    @classmethod
    def setUpClass(cls):
        cls.pair = Path(os.environ["ASTER_K_PAIR"]).resolve(strict=True)
        meta = json.loads((cls.pair.parent / "pair.json").read_bytes())
        check(meta["schema"] == "aster.k.tui-pair.v1" and meta["binaries"] ==
              {name: sha(cls.pair / name) for name in ("aster", "aster-acp")}, "expected a matched K pair")
        print(meta["build_id"], flush=True)

    def exercise(self, provider, model, status):
        with tempfile.TemporaryDirectory() as tmp, ThreadingHTTPServer(("127.0.0.1", 0), TitleProvider) as server:
            root = Path(tmp).resolve()
            work = root / "workspace"
            work.mkdir()
            (work / "sample.txt").write_text("Cedar736")
            config = root / "fixture.acl"
            config.write_text('import_accounts = []\nproject_doc_max_bytes = 0\nmemory { llm_extraction = false }\n'
                              f'providers "{provider}" {{ api_key="synthetic" base_url="http://127.0.0.1:{server.server_port}/v1" '
                              f'models "{model}" {{}} }}\ndefault_model="{provider}/{model}"\n')
            env = dict(HOME=tmp, USERPROFILE=tmp, TMPDIR=tmp, GIT_CEILING_DIRECTORIES=tmp,
                       ASTER_HOME=str(root / ".aster"), ASTER_STATE_HOME=str(root / "state"), ASTER_CONFIG=str(config),
                       PATH=os.pathsep.join((str(self.pair), "/usr/bin", "/bin")), ASTER_DISABLE_GROK_ACCOUNT="1",
                       ASTER_DISABLE_CURSOR_ACCOUNT="1", ASTER_DISABLE_QUARK_ACCOUNT="1", ASTER_DISABLE_CODEX_ACCOUNT="1")
            server.model, server.status = model, status
            server.main, server.titles, server.errors = [], [], []
            worker = threading.Thread(target=server.serve_forever, args=(.02,), daemon=True)
            worker.start()
            try:
                proc = subprocess.run([self.pair / "aster", "--model", f"{provider}/{model}", "-p", PROMPT],
                                      cwd=work, env=env, stdin=subprocess.DEVNULL, capture_output=True, timeout=45)
            finally:
                server.shutdown()
                worker.join()
            self.assertEqual(server.errors, [])
            self.assertEqual((proc.returncode, proc.stdout.strip(), proc.stderr), (0, b"Cedar736", b""))
            self.assertEqual(server.main, ["user", "tool"])
            summary, = (root / ".aster/sessions").glob("*/*/summary.json")
            row = json.loads(summary.read_bytes())
            self.assertEqual(row["generated_title"], row["current_model_id"] if status == 403 else TITLE)
            print(provider, model, server.titles, "read and session summary verified", flush=True)
            return server.titles

    def test_flash_uses_json_for_title(self):
        for provider in ("kimi-03", "compatible"):
            with self.subTest(provider=provider):
                self.assertEqual(self.exercise(provider, "k3.2-flash", 400), [("json", 200)])

    def test_other_model_keeps_forced_title(self):
        self.assertEqual(self.exercise("kimi-03", "k3.2-flash-plus", 200), [("forced", 200)])

    def test_other_model_recovers_after_rejection(self):
        for status in (400, 422):
            with self.subTest(status=status):
                self.assertEqual(self.exercise("compatible", "generic", status), [("forced", status), ("json", 200)])

    def test_forbidden_title_is_not_retried(self):
        self.assertEqual(self.exercise("compatible", "generic", 403), [("forced", 403)])


if __name__ == "__main__":
    unittest.main()

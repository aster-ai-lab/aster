"""Replay strict account isolation through the native K ACP boundary."""
import base64
import json
import os
from pathlib import Path
import subprocess
import tempfile
import unittest

import replay
from test_k_cli_agent import rpc
from toolchain import EXE


@unittest.skipUnless(os.environ.get("ASTER_K_PAIR"), "requires a native K pair")
class AcpIsolation(unittest.TestCase):
    def initialize(self, root, env, *flags, open_session=False):
        binary = Path(os.environ["ASTER_K_PAIR"]).resolve(strict=True) / ("aster-acp" + EXE)
        requests = [rpc(1, "initialize", protocolVersion=1, clientCapabilities={})]
        if open_session:
            requests.append(rpc(2, "session/new", cwd=str(root), mcpServers=[]))
        proc = subprocess.run([binary, "--cwd", str(root), *flags], cwd=root, env=env,
                              input=b"\n".join(requests) + b"\n", capture_output=True, timeout=20, check=True)
        replies = [json.loads(line) for line in proc.stdout.splitlines()]
        results = {reply["id"]: reply["result"] for reply in replies if "id" in reply}
        if open_session:
            self.assertTrue(results[2]["sessionId"])
        return results[1]

    def test_cursor_import_reports_the_failed_step(self):
        with tempfile.TemporaryDirectory(prefix="Aster 账号 ") as temporary:
            root = Path(temporary).resolve()
            env = replay.test_environment(root, 9)
            cursor = root / ".cursor"
            cursor.mkdir()
            token = cursor / "token"
            catalog = cursor / "models"
            env.update(ASTER_DISABLE_CURSOR_ACCOUNT="0", ASTER_CURSOR_HOME=str(cursor),
                       ASTER_CURSOR_TOKEN_FILE=str(token), PATH=str(cursor))

            def state(*flags):
                reply = self.initialize(root, env, *flags)
                self.assertNotIn("dummy-cursor-sentinel", json.dumps(reply))
                self.assertNotIn("dummy@example.invalid", json.dumps(reply))
                return reply["_meta"]["modelState"]

            args = ("--import-accounts", "cursor")
            self.assertNotIn("accountImportErrors", state())
            self.assertEqual(state(*args)["accountImportErrors"], {"cursor": "credentials_unavailable"})
            (cursor / "cli-config.json").write_text('{"authInfo":{"email":"dummy@example.invalid"}}', encoding="utf-8")
            token.write_text("dummy-cursor-sentinel", encoding="utf-8")
            self.assertEqual(state(*args)["accountImportErrors"], {"cursor": "client_unavailable"})
            env["ASTER_CURSOR_MODELS_FILE"] = str(catalog)
            self.assertEqual(state(*args)["accountImportErrors"], {"cursor": "models_unavailable"})
            catalog.write_text("Available models\n\nsample - Sample\n", encoding="utf-8")
            ready = state(*args)
            self.assertNotIn("accountImportErrors", ready)
            self.assertIn("cursor/sample", [m["modelId"] for m in ready["availableModels"]])

    def test_codex_model_selection_is_scoped_to_version_and_import_policy(self):
        with tempfile.TemporaryDirectory(prefix="Aster 多版本 ") as temporary:
            root = Path(temporary).resolve()
            env = replay.test_environment(root, 9)
            home = root / ".codex"
            home.mkdir()
            payload = base64.urlsafe_b64encode(b'{"exp":4102444800}').decode().rstrip("=")
            (home / "auth.json").write_text(json.dumps({"tokens": {
                "account_id": "fixture", "access_token": f"fixture.{payload}.synthetic",
            }}), encoding="utf-8")
            with Path(env["ASTER_CONFIG"]).open("a", encoding="utf-8") as config:
                config.write('import_accounts = ["codex"]\n')

            def models(version, count, *flags):
                catalog = home / "models_cache.json"
                raw = json.dumps({
                    "client_version": version,
                    "models": [{"slug": f"m{i}", "private": "never-copy"} for i in range(count)]
                              + [{"slug": "hidden", "hidden": True}],
                })
                catalog.write_text(raw, encoding="utf-8")
                reply = self.initialize(root, env, *flags)
                self.assertEqual(catalog.read_text(encoding="utf-8"), raw)
                self.assertNotIn("synthetic", json.dumps(reply))
                options = reply["_meta"]["modelState"]["availableModels"]
                return {m["modelId"] for m in options if m["modelId"].startswith("codex/")}

            new, old = "0.180.0-alpha.5.1", "0.144.5"
            self.assertEqual(models(new, 9, "--strict-isolation"), set())
            self.assertFalse((root / ".aster" / "codex-models").exists())
            full = {f"codex/m{i}" for i in range(9)}
            self.assertEqual(models(new, 9), full)
            self.assertEqual(models(old, 1), full)
            self.assertEqual(models(new, 9), full)
            env["ASTER_CODEX_MODEL_VERSION"] = old
            self.assertEqual(models(new, 9), {"codex/m0"})
            env["ASTER_CODEX_MODEL_VERSION"] = new
            self.assertEqual(models(old, 1), full)
            env["ASTER_CODEX_MODEL_VERSION"] = "0.100.0"
            self.assertEqual(models(old, 1), set())
            del env["ASTER_CODEX_MODEL_VERSION"]
            login = home / "auth.json"
            auth = json.loads(login.read_text(encoding="utf-8"))
            auth["tokens"]["account_id"] = "second-account"
            login.write_text(json.dumps(auth), encoding="utf-8")
            self.assertEqual(models(old, 1), {"codex/m0"})
            files = list((root / ".aster" / "codex-models").glob("*.json"))
            self.assertEqual(len(files), 3)
            for file in files:
                self.assertNotRegex(file.read_text(encoding="utf-8"), "synthetic|fixture|never-copy|second-account|hidden")

    def test_strict_isolation_clears_account_imports_and_redacts_environment(self):
        with tempfile.TemporaryDirectory(prefix="Aster ACP isolation ") as temporary:
            root = Path(temporary).resolve()
            workspace = root / "workspace"
            workspace.mkdir()
            env = replay.test_environment(root, 9)
            env.update(
                OPENAI_API_KEY="synthetic-isolation-secret",
                ASTER_CURSOR_HOME=str(root / "cursor-home"),
                ASTER_GROK_HOME=str(root / "grok-home"),
                ASTER_HOME=str(root / "aster-home"),
            )
            initialized = self.initialize(workspace, env, "--strict-isolation", open_session=True)
            self.assertEqual(initialized["_meta"]["modelState"]["accountImportPolicy"], "isolated")
            encoded = json.dumps(initialized, ensure_ascii=False)
            self.assertNotIn("synthetic-isolation-secret", encoded)
            self.assertNotIn(str(root / "cursor-home"), encoded)
            self.assertNotIn(str(root / "grok-home"), encoded)


if __name__ == "__main__":
    unittest.main()

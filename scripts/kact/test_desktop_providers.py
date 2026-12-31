"""Verify the Desktop connections RPC through a real K host, ACP and loopback provider."""
from contextlib import ExitStack
import json
import os
from pathlib import Path
import socketserver
import tempfile
import threading
import unittest

import replay
import test_k_desktop_history as harness
from toolchain import EXE
from tool_contracts import Playback, Spec


class ProviderCase(harness.DesktopHostCase):
    def setUp(self):
        self.root = Path(self.enterContext(tempfile.TemporaryDirectory(prefix="Provider 测试 "))).resolve()
        self.project = self.root / "project"
        self.project.mkdir()
        self.model = self.enterContext(replay.ThreadingHTTPServer(("127.0.0.1", 0), replay.Model))
        self.model.requests = []
        threading.Thread(target=self.model.serve_forever, daemon=True).start()
        self.addCleanup(self.model.shutdown)
        self.env = replay.test_environment(self.root, self.model.server_port)
        self.env.update(ASTER_DESKTOP_TOKEN="test-history", ASTER_DESKTOP_STATE=str(self.root / "state"),
                        ASTER_ACP_BIN=str(Path(os.environ["ASTER_K_PAIR"]).resolve() / ("aster-acp" + EXE)))
        with Path(self.env["ASTER_CONFIG"]).open("a", encoding="utf-8") as config:
            config.write("\nmemory { llm_extraction=false }\n")
        self.seq = 0
        self.host = self.enterContext(ExitStack())

    def connect(self):
        self.host.close()
        self.process = self.host.enter_context(self.connected())


class Connections(ProviderCase):
    def setUp(self):
        super().setUp()
        self.endpoint = f"http://127.0.0.1:{self.model.server_port}/v1"
        self.provider = dict(id="sample", scope="connection", disabled=False, protocol="openai",
                             endpoint=self.endpoint, models=["sample-model"], keyEnv="")
        self.secret = "temporary-synthetic-provider-key"
        self.calls = []
        self.saved = {}
        calls, saved = self.calls, self.saved
        self.blocked = set()
        blocked = self.blocked

        class Window(socketserver.StreamRequestHandler):
            def handle(self):
                request = json.loads(self.rfile.readline(65537))
                result = {}
                method = request["method"]
                calls.append(method)
                ok = request["token"] == "local-test-bridge" and method not in blocked
                if ok and method == "provider.saveKey":
                    ref = f"{len(calls):064x}"
                    saved[ref] = request["apiKey"]
                    result["credential"] = ref
                elif ok and method == "provider.readKey":
                    ok = request["credential"] in saved
                    if ok:
                        result["apiKey"] = saved[request["credential"]]
                elif ok and method == "provider.deleteKey":
                    ok = saved.pop(request["credential"], None) is not None
                self.wfile.write(json.dumps(dict(ok=ok, result=result)).encode() + b"\n")

        bridge = socketserver.TCPServer(("127.0.0.1", 0), Window)
        self.addCleanup(bridge.server_close)
        threading.Thread(target=bridge.serve_forever, daemon=True).start()
        self.addCleanup(bridge.shutdown)
        self.env.update(ASTER_WINDOW_BRIDGE=f"127.0.0.1:{bridge.server_address[1]}",
                        ASTER_WINDOW_TOKEN="local-test-bridge")
        self.connect()

    def provider_action(self, action, **fields):
        result = self.request("providers", action=action, **fields)
        self.assertNotIn(self.secret, json.dumps(result))
        return result

    def test_unspecified_model_limits_survive_overlay_and_session_start(self):
        settings = dict(context=0, output=0, reasoning=False, attachment=False, toolCall=True, temperature=False)
        provider = dict(self.provider, modelSettings={"sample-model": settings})
        result = self.provider_action("saveKey", provider=provider, apiKey=self.secret)
        record, = result["result"]
        self.assertEqual(record["provider"]["modelSettings"], provider["modelSettings"])
        overlay = Path(record["overlayPath"]).read_text(encoding="utf-8")
        self.assertNotIn(self.secret, overlay)
        self.connect()
        options = self.request("agents.options", agentId="aster", cwd=str(self.project))
        self.assertIn("sample/sample-model", json.dumps(options["result"]))
        self.send("Test default limits", model="sample/sample-model")
        self.assertEqual(self.model.requests[-1]["model"], "sample-model")
        self.assertIn("provider.readKey", self.calls)

    def test_missing_file_default_requires_explicit_model_repair(self):
        path = Path(self.env["ASTER_CONFIG"])
        original = ('default_model="local/removed"\nproviders "local" { api_key="mock" '
                    f'base_url="{self.endpoint}" models "first" {{}} models "second" {{}} }}\n')
        path.write_text(original, encoding="utf-8")
        rejected = self.request("agents.options", agentId="aster")
        self.assertEqual(rejected["error"]["code"], "missing_default_model")
        self.assertIn("local/removed", rejected["error"]["message"])
        native = self.rpc("providers.native")
        self.assertEqual([(p["id"], p["models"]) for p in native], [("local", ["first", "second"])])
        report = self.rpc("providers.file", action="inspect")
        self.assertEqual(Path(report["path"]), path)
        self.assertEqual(report["entries"][0]["models"], ["first", "second"])
        for invalid in (["--model"], ["--model", "second"], ["--config", "other.acl"]):
            patch = {"agents": {"aster": {"extraArgs": invalid}}}
            self.assertIn("error", self.request("settings.update", patch=patch))
        args = ["--model", "local/second"]
        patch = {"agents": {"aster": {"enabled": True, "extraArgs": args}}}
        self.rpc("settings.update", patch=patch)
        self.connect()
        settings = self.rpc("settings.get")
        self.assertEqual(settings["agents"]["aster"]["extraArgs"], args)
        options = self.rpc("agents.options", agentId="aster")["options"]
        model = next(o for o in options if o["id"] == "model")
        self.assertEqual(model["currentValue"], "local/second")
        self.send("After repair")
        self.assertEqual(self.model.requests[-1]["model"], "second")
        self.rpc("settings.update", patch={"agents": {"aster": {"extraArgs": []}}})
        reset = self.request("agents.options", agentId="aster")
        self.assertEqual(reset["error"]["code"], "missing_default_model")
        self.assertEqual(path.read_text(encoding="utf-8"), original)

    def test_provider_probe_reports_only_models_or_stable_status(self):
        class Catalog(replay.Model):
            def do_GET(self):
                self.server.requests.append((self.path, self.headers.get("Authorization")))
                self.send_response(self.server.status)
                self.send_header("Content-Type", "application/json")
                self.send_header("Location", "/should-not-follow")
                self.end_headers()
                self.wfile.write(json.dumps({"data": [{"id": "m1"}, {"id": "m1"}, {"id": "m2"}],
                                             "debug": "private-provider-message"}).encode())

        self.model.RequestHandlerClass = Catalog
        endpoint = f"http://127.0.0.1:{self.model.server_port}/coding/v1"
        params = dict(endpoint=endpoint, protocol="openai", apiKey="synthetic-only")
        for code, status in [(200, "available"), (401, "unauthorized"), (403, "forbidden"),
                                               (404, "unsupported"), (429, "rateLimited"), (302, "unsupported")]:
            self.model.status = code
            packet = self.request("providers.probe", **params)
            expected = {"status": status}
            if code == 200:
                expected["models"] = ["m1", "m2"]
            self.assertEqual(packet.get("result"), expected, packet)
        self.assertEqual(self.model.requests, [("/coding/v1/models", "Bearer synthetic-only")] * 6)
        for invalid in [{"apiKey": "a\r\nb"}, {"endpoint": endpoint + "?x=1"},
                                      {"endpoint": "http://example.invalid/v1"}]:
            result = self.request("providers.probe", **(params | invalid))
            self.assertEqual(result["result"], {"status": "invalid"})
        self.assertEqual(len(self.model.requests), 6)

    def test_vault_provider_restarts_and_removal_revokes_access(self):

        class Model(replay.Model):
            def do_POST(self):
                self.server.authorized = self.headers.get("Authorization") == "Bearer temporary-synthetic-provider-key"
                super().do_POST()

        self.model.RequestHandlerClass = Model
        self.model.authorized = False
        self.assertEqual(self.provider_action("list")["result"], [])
        saved = self.provider_action("saveKey", provider=self.provider, apiKey=self.secret)
        self.assertIn("result", saved)
        record, = saved["result"]
        provider = record["provider"]
        self.assertIn(provider["credential"], self.saved)
        overlay = Path(record["overlayPath"])
        self.assertTrue(overlay.is_relative_to(self.root))
        self.assertNotIn(self.secret, overlay.read_text(encoding="utf-8"))
        if os.name != "nt":
            self.assertEqual(overlay.stat().st_mode & 0o077, 0)
        self.connect()
        self.assertEqual(self.provider_action("list")["result"], [record])
        for patch in [{"endpoint": self.endpoint + "/elsewhere"}, {"protocol": "anthropic"},
                      {"id": "other"}, {"credential": "1" * 64}]:
            self.assertIn("error", self.provider_action("save", provider=provider | patch))
        self.assertEqual(self.provider_action("list")["result"], [record])
        options = self.request("agents.options", agentId="aster", cwd=str(self.project))
        self.assertIn("sample/sample-model", json.dumps(options))
        self.send("Use saved provider", model="sample/sample-model")
        self.assertTrue(self.model.authorized)
        self.assertEqual(self.model.requests[-1]["model"], "sample-model")
        self.assertIn("provider.readKey", self.calls)
        self.assertEqual(self.provider_action("remove", id="sample")["result"], [])
        self.assertFalse(self.saved)
        self.assertNotIn("sample/sample-model", json.dumps(self.request("agents.options", agentId="aster", cwd=str(self.project))))
        self.assertNotIn(self.secret, overlay.read_text(encoding="utf-8"))

    @unittest.skipIf(os.name == "nt", "POSIX shell environment syntax")
    def test_model_key_and_bridge_token_do_not_reach_tools(self):
        record, = self.provider_action("saveKey", provider=self.provider, apiKey=self.secret)["result"]
        self.model.RequestHandlerClass = Playback
        self.model.sent, self.model.outputs, self.model.debug = 0, [], False
        probe = self.project / "check-tool-env"
        probe.write_text(
            '#!/bin/sh\nif [ -z "${ASTER_DESKTOP_KEY_0+x}" ] && [ -z "${ASTER_WINDOW_TOKEN+x}" ]; '
            'then echo clean-tool-env; else echo leaked; fi\n', encoding="utf-8")
        probe.chmod(0o700)
        self.model.active = Spec("env", "bash", {"command": "./check-tool-env"})
        self.send("Check tool environment", model="sample/sample-model")
        self.assertIn("clean-tool-env", self.model.outputs[-1])
        self.assertNotIn("leaked", self.model.outputs[-1])
        self.assertEqual(self.provider_action("remove", id=record["provider"]["id"])["result"], [])

    def test_failed_vault_operations_keep_the_saved_connection(self):
        self.blocked.add("provider.saveKey")
        failed = self.provider_action("saveKey", provider=self.provider, apiKey=self.secret)
        self.assertEqual(failed["error"]["code"], "credential_store")
        self.assertEqual(self.provider_action("list")["result"], [])
        self.blocked.clear()
        record, = self.provider_action("saveKey", provider=self.provider, apiKey=self.secret)["result"]
        self.blocked.add("provider.deleteKey")
        failed = self.provider_action("remove", id="sample")
        self.assertEqual(failed["error"]["code"], "credential_store")
        self.assertEqual(self.provider_action("list")["result"], [record])
        self.blocked.clear()
        self.assertEqual(self.provider_action("remove", id="sample")["result"], [])

    def test_key_rotation_and_disabled_connection(self):
        saved = self.provider_action("saveKey", provider=self.provider, apiKey=self.secret)["result"][0]["provider"]
        second = self.provider_action("saveKey", provider=saved | {"endpoint": self.endpoint + "/other"},
                              apiKey="second-synthetic-key")["result"][0]["provider"]
        self.assertNotIn(saved["credential"], self.saved)
        self.assertEqual(list(self.saved), [second["credential"]])
        disabled = self.provider_action("save", provider=second | {"disabled": True})["result"][0]
        self.assertTrue(disabled["provider"]["disabled"])
        self.assertNotIn("providers ", Path(disabled["overlayPath"]).read_text(encoding="utf-8"))
        self.assertEqual(self.provider_action("remove", id="sample")["result"], [])
        self.assertFalse(self.saved)

    def test_untrusted_fields_and_invalid_names_fail_before_key_storage(self):
        for patch in [{"apiKey": "unexpected"}, {"models": ['wrong"']}, {"id": "../provider"},
                      {"endpoint": "http://example.invalid"}, {"keyEnv": "ASTER_WINDOW_TOKEN"}]:
            self.assertIn("error", self.provider_action("saveKey", provider=self.provider | patch, apiKey=self.secret))
        self.assertEqual(self.provider_action("list")["result"], [])
        self.assertFalse(self.saved)


@unittest.skipUnless(os.environ.get("ASTER_TEST_VAULT_ADDRESS"), "run through the native vault integration test")
class NativeConnection(ProviderCase):
    def test_native_window_bridge_and_acp(self):
        import socket

        address = os.environ.pop("ASTER_TEST_VAULT_ADDRESS")
        token = os.environ.pop("ASTER_TEST_VAULT_TOKEN")
        host, port = address.rsplit(":", 1)
        self.assertEqual(host, "127.0.0.1")
        secret = "local-only-synthetic-test-key"
        self.env.update(ASTER_WINDOW_BRIDGE=address, ASTER_WINDOW_TOKEN=token)
        self.connect()

        class Provider(replay.Model):
            def do_POST(self):
                self.server.authorized = self.headers.get("Authorization") == "Bearer " + secret
                super().do_POST()

        self.model.RequestHandlerClass = Provider
        self.model.authorized = False
        url = f"http://127.0.0.1:{self.model.server_port}/v1"
        provider = dict(id="nativecheck", scope="connection", disabled=False, protocol="openai",
                        endpoint=url, models=["check"], keyEnv="")
        saved = self.request("providers", action="saveKey", provider=provider, apiKey=secret)
        self.assertIn("result", saved)
        record, = saved["result"]
        ref = record["provider"]["credential"]
        self.assertNotIn(secret, json.dumps(saved))
        self.assertNotIn(secret, Path(record["overlayPath"]).read_text(encoding="utf-8"))

        def accepted(**patch):
            request = dict(token=token, method="provider.readKey", provider="nativecheck", protocol="openai",
                           endpoint=url, credential=ref)
            request.update(patch)
            with socket.create_connection((host, int(port)), timeout=5) as stream:
                stream.sendall(json.dumps(request).encode() + b"\n")
                with stream.makefile("rb") as reply:
                    return json.loads(reply.readline(65537))["ok"]

        try:
            self.assertFalse(accepted(token="invalid"))
            self.assertFalse(accepted(endpoint=url + "/other"))
            self.assertTrue(accepted())
            self.connect()
            self.send("Test local provider", model="nativecheck/check")
            self.assertTrue(self.model.authorized)
            self.assertEqual(self.model.requests[-1]["model"], "check")
        finally:
            removed = self.request("providers", action="remove", id="nativecheck")
            self.assertEqual(removed["result"], [])
        self.assertFalse(accepted())

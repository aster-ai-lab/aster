"""Exercise real CLI sign-in against disposable loopback services and a fresh home."""
import base64
from contextlib import closing
import hashlib
import http.client
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer
import json
import os
from pathlib import Path
import signal
import subprocess
import tempfile
import threading
import time
import unittest
from urllib.parse import parse_qs, urlencode, urlsplit

import replay
from toolchain import EXE


class Identity(BaseHTTPRequestHandler):
    def exchange(self):
        body = self.rfile.read(int(self.headers.get("Content-Length", 0)))
        params = parse_qs(body.decode(), strict_parsing=True) if body else {}
        call = (self.command, self.path, self.headers.get("Authorization"), params)
        self.server.calls.append(call)
        self.server.times.append(time.monotonic())
        if self.path.endswith("/.well-known/openid-configuration"):
            response = (200, self.server.discovery)
        else:
            response = self.server.replies.pop(0) if self.server.replies else (500, {})
            if callable(response):
                response = response(call)
        status, result = response
        data = json.dumps(result).encode()
        self.send_response(status)
        self.send_header("Content-Type", "application/json")
        self.send_header("Content-Length", str(len(data)))
        self.end_headers()
        self.wfile.write(data)

    do_POST = do_GET = exchange

    def log_message(self, *args):
        pass


class SignInService:
    def configure_auth(self, env):
        server = self.enterContext(ThreadingHTTPServer(("127.0.0.1", 0), Identity))
        self.issuer = f"http://127.0.0.1:{server.server_port}/id"
        self.api = f"http://127.0.0.1:{server.server_port}/api"
        self.scope = self.issuer + "::demo"
        self.discovery = server.discovery = {
            "issuer": self.issuer,
            "authorization_endpoint": self.issuer + "/authorize",
            "device_authorization_endpoint": self.issuer + "/device",
            "token_endpoint": self.issuer + "/token",
        }
        self.calls = server.calls = []
        self.times = server.times = []
        self.replies = server.replies = []
        self.device = dict(device_code="private-device-grant", user_code="TEST-1234",
                           expires_in=25, verification_uri=self.issuer + "/authorize", interval=1)
        self.token = dict(token_type="Bearer", access_token="demo-access-only", expires_in=3600,
                          refresh_token="synthetic-refresh")
        self.user = dict(userId="demo-user", email="demo@example.invalid", teamId="team", canAdministerTeam=False,
                         codingDataRetentionOptOut=True, teamBlockedReasons=["BLOCKED_REASON_NO_LOGS"])
        self.private = ("private-device-grant", "demo-access-only", "synthetic-refresh", "demo@example.invalid",
                        "demo-user", "private-code", "untrusted-error-text")
        threading.Thread(target=server.serve_forever, args=(0.01,), daemon=True).start()
        self.addCleanup(server.shutdown)
        env.pop("GROK_DEPLOYMENT_KEY", None)
        env.update(GROK_OIDC_ISSUER=self.issuer + "/", GROK_OIDC_CLIENT_ID="demo", BROWSER="disabled",
                   GROK_CLI_CHAT_PROXY_BASE_URL=self.api + "/")
        self.env = env
        self.store = Path(env["HOME"]) / ".aster/auth.json"

    def callback(self, params, expected=200, **changes):
        target = urlsplit(params["redirect_uri"][0])
        self.assertEqual((target.scheme, target.hostname, target.path), ("http", "127.0.0.1", "/callback"))
        query = dict(state=params["state"][0], **{"code": "private-code+/?="})
        query.update(changes)
        with closing(http.client.HTTPConnection(target.hostname, target.port, timeout=4)) as conn:
            conn.request("GET", target.path + "?" + urlencode({k: v for k, v in query.items() if v is not None}, doseq=True))
            reply = conn.getresponse()
            self.assertEqual(reply.status, expected)
            self.assertNotIn(b"private-code", reply.read())

    def read_store(self):
        if os.name == "posix":
            self.assertEqual(self.store.stat().st_mode & 0o777, 0o600)
        return json.loads(self.store.read_bytes())

    def no_secrets(self, *chunks):
        for text in self.private:
            self.assertNotIn(text.encode(), b"".join(chunks))


@unittest.skipUnless(os.environ.get("ASTER_K_PAIR"), "requires the K CLI")
class Login(SignInService, unittest.TestCase):
    def setUp(self):
        self.home = Path(self.enterContext(tempfile.TemporaryDirectory())).resolve()
        self.binary = Path(os.environ["ASTER_K_PAIR"]).resolve(strict=True) / ("aster" + EXE)
        self.configure_auth(replay.test_environment(self.home, 0))

    def begin(self, *args):
        process = self.enterContext(subprocess.Popen([self.binary, *args], cwd=self.home, env=self.env,
                                                     stdin=-3, stdout=-1, stderr=-1))
        self.addCleanup(lambda: process.kill() if process.poll() is None else None)
        watchdog = threading.Timer(25, lambda: process.kill() if process.poll() is None else None)
        watchdog.start()
        self.addCleanup(watchdog.cancel)
        return process

    def end(self, proc, status=0):
        out, err = proc.communicate(timeout=16)
        self.no_secrets(out, err)
        self.assertEqual(proc.returncode, status, (out, err))
        return out, err

    def cli(self, *args, status=0):
        return self.end(self.begin(*args), status)

    def browser(self, *flags):
        proc = self.begin("login", *flags)
        line = proc.stderr.readline()
        self.no_secrets(line)
        self.assertTrue(line.startswith(b"Open "), line)
        url = line[5:].strip().decode()
        self.assertTrue(url.startswith(self.issuer + "/authorize?"), url)
        return proc, url, parse_qs(urlsplit(url).query, strict_parsing=True)

    def test_force_login_needs_an_interactive_terminal(self):
        for options in ([], ["-p", "never send"]):
            out, err = self.cli("--force-login", *options, status=1)
            self.assertIn(b"--force-login", err)
            self.assertEqual(out, b"")
        for flag in ("--force-login", "--oauth"):
            self.cli(flag, flag, status=2)
        self.assertFalse(self.store.exists())
        self.assertEqual(self.calls, [])

    def test_agent_reauth_precedes_stdio_and_preserves_the_protocol_stream(self):
        self.replies.extend([(200, self.token), (200, self.user)])
        process = self.enterContext(subprocess.Popen(
            [self.binary, "agent", "--reauth", "stdio"], cwd=self.home, env=self.env,
            stdin=subprocess.PIPE, stdout=subprocess.PIPE, stderr=subprocess.PIPE))
        self.addCleanup(lambda: process.kill() if process.poll() is None else None)
        watchdog = threading.Timer(30, lambda: process.kill() if process.poll() is None else None)
        watchdog.start()
        self.addCleanup(watchdog.cancel)
        init = dict(jsonrpc="2.0", id="agent", method="initialize",
                    params=dict(protocolVersion=1, clientCapabilities={}))
        process.stdin.write(json.dumps(init).encode() + b"\n")
        process.stdin.close()
        process.stdin = None
        link = process.stderr.readline()
        self.assertTrue(link.startswith(b"Open "), link)
        self.assertFalse(self.store.exists())
        self.callback(parse_qs(urlsplit(link[5:].strip().decode()).query))
        out, err = self.end(process)
        self.assertIn(b"Signed in to Aster.", err)
        messages = [json.loads(row) for row in out.splitlines()]
        [response] = [row for row in messages if row.get("id") == "agent"]
        self.assertEqual(response["result"]["protocolVersion"], 1)
        self.assertIn(self.scope, self.read_store())

    def test_agent_reauth_failure_never_launches_a_backend(self):
        self.env["ASTER_ACP_AGENT_BIN"] = ""
        self.discovery["issuer"] = self.issuer + "/unexpected"
        for flag, mode in (("--reauthenticate", "stdio"), ("--reauth", "serve")):
            with self.subTest(mode=mode):
                out, err = self.cli("agent", flag, mode, status=1)
                self.assertIn(b"Sign-in failed", err)
                self.assertNotIn(b"agent starting", err)
                self.assertEqual(out, b"")
        self.assertFalse(self.store.exists())
        self.assertEqual(len(self.calls), 2)
        self.cli("agent", "--reauth", "serve", "--bind", "invalid", status=2)
        self.assertEqual(len(self.calls), 2)

    def test_browser_s256_callback_binding_replacement_and_logout(self):
        self.env.update(GROK_OIDC_SCOPES="openid, email,offline_access", GROK_OIDC_AUDIENCE="api-test")
        if os.name == "posix":
            script = self.home / "fake browser"
            script.write_text('#!/bin/sh\n[ "$#" = 1 ] && printf %s "$1" > "$HOME/opened"\n')
            script.chmod(0o700)
            self.env["BROWSER"] = str(script)
        self.replies.extend([(200, self.token), (200, self.user)])
        proc, url, params = self.browser("--oauth")
        if os.name == "posix":
            self.assertEqual((self.home / "opened").read_text(), url)
        self.assertEqual(params["scope"], ["openid email offline_access"])
        self.assertEqual(params["audience"], ["api-test"])
        self.assertEqual(params["code_challenge_method"], ["S256"])
        self.assertEqual(params["client_id"], ["demo"])
        self.assertEqual(len(params["state"][0]), 43)
        self.assertNotEqual(params["state"], params["nonce"])
        self.callback(params, 400, state="wrong")
        self.callback(params, 400, state=params["state"] * 2)
        self.callback(params, 400, iss=self.api)
        self.callback(params, 400, error="access_denied")
        self.assertEqual(len(self.calls), 1)
        self.callback(params)
        out, err = self.end(proc)
        self.assertEqual(out, b"")
        self.assertIn(b"Signed in", err)
        _, token, profile = self.calls
        self.assertEqual(token[:3], ("POST", "/id/token", None))
        body = token[3]
        self.assertEqual(body["code"], ["private-code+/?="])
        self.assertEqual(body["grant_type"], ["authorization_code"])
        self.assertEqual(body["redirect_uri"], params["redirect_uri"])
        verifier, = body["code_verifier"]
        self.assertNotIn(verifier, url)
        digest = hashlib.sha256(verifier.encode()).digest()
        self.assertEqual(params["code_challenge"], [base64.urlsafe_b64encode(digest).rstrip(b"=").decode()])
        self.assertEqual(profile, ("GET", "/api/user", "Bearer demo-access-only", {}))
        row = self.read_store()[self.scope]
        self.assertEqual(row["user_id"], "demo-user")
        self.assertTrue(row["coding_data_retention_opt_out"])
        self.assertEqual(row["team_blocked_reasons"], self.user["teamBlockedReasons"])
        self.assertFalse(row["can_administer_team"])
        second, _, other = self.browser()
        self.assertNotEqual(params["state"], other["state"])
        self.assertNotEqual(params["code_challenge"], other["code_challenge"])
        self.callback(other, code=None, error="access_denied")
        self.assertIn(b"denied", self.end(second, 1)[1])
        self.assertEqual(self.read_store(), {self.scope: row})
        self.cli("logout")
        self.assertFalse(self.store.exists())

    def test_device_code_pending_refresh_rotation_and_origin_isolation(self):
        self.replies.extend([(200, self.device), (400, {"error": "authorization_pending"}),
                             (200, dict(self.token, expires_in=60)), (200, self.user)])
        out, err = self.cli("login", "--device-code")
        self.assertIn(b"TEST-1234", err)
        self.assertEqual(out, b"")
        self.assertEqual([c[1] for c in self.calls], ["/id/.well-known/openid-configuration",
                         "/id/device", "/id/token", "/id/token", "/api/user"])
        self.assertEqual(self.calls[2][3]["device_code"], ["private-device-grant"])
        self.assertGreaterEqual(self.times[3] - self.times[2], .98)
        self.assertGreaterEqual(self.times[2] - self.times[1], .98)
        self.env.update(GROK_CLI_CHAT_PROXY_BASE_URL=self.api + "/changed")
        self.assertIn(b"not authenticated", self.cli("models")[0])
        self.assertEqual(len(self.calls), 5)
        self.env.update(GROK_CLI_CHAT_PROXY_BASE_URL=self.api)
        self.replies.extend([(200, dict(self.token, access_token="next-access", refresh_token="next-refresh")),
                             (200, self.user)])
        self.assertIn(b"signed in", self.cli("models")[0])
        self.assertEqual(self.calls[-2][3], dict(grant_type=["refresh_token"], client_id=["demo"],
                                                refresh_token=["synthetic-refresh"]))
        self.assertEqual(self.calls[-1][2], "Bearer next-access")
        row = self.read_store()[self.scope]
        self.assertEqual((row["key"], row["refresh_token"]), ("next-access", "next-refresh"))
        self.cli("models")
        self.assertEqual(len(self.calls), 8)
        self.env["GROK_OIDC_CLIENT_ID"] = "different"
        self.assertIn(b"not authenticated", self.cli("models")[0])
        self.assertEqual(len(self.calls), 8)

    def test_invalid_input_and_discovery_stop_before_requesting_credentials(self):
        self.cli("login", "--oauth", "--device-auth", status=2)
        self.cli("login", "--device-code", "--oauth", status=2)
        self.cli("login", "extra", status=2)
        self.assertEqual(self.calls, [])
        self.env["GROK_OIDC_ISSUER"] = "http://example.invalid"
        self.cli("login", status=1)
        self.env["GROK_OIDC_ISSUER"] = self.issuer
        for name in ["GROK_AUTH", "GROK_DEPLOYMENT_KEY", "GROK_AUTH_PROVIDER_COMMAND", "GROK_FORCE_LOGIN_TEAM_ID"]:
            self.env[name] = "injected"
            self.cli("login", status=1)
            del self.env[name]
        self.assertEqual(self.calls, [])
        self.discovery["issuer"] = self.issuer + "-wrong"
        self.cli("login", status=1)
        self.discovery.update(issuer=self.issuer, token_endpoint="https://example.invalid/token")
        self.cli("login", "--device-auth", status=1)
        self.assertEqual([c[1] for c in self.calls], ["/id/.well-known/openid-configuration"] * 2)
        self.assertFalse(self.store.exists())

    def test_device_denial_slow_down_expiry_and_no_raw_diagnostics(self):
        for reason, expected in (("access_denied", b"denied"), ("expired_token", b"expired"),
                                 ("untrusted-error-text", b"failed")):
            self.replies.extend([(200, self.device), (400, {"error": reason, "error_description": "untrusted-error-text"})])
            self.assertIn(expected, self.cli("login", "--device-auth", status=1)[1])
            self.assertFalse(self.store.exists())
        self.replies.extend([(200, dict(self.device, expires_in=3)), (400, {"error": "slow_down"})])
        self.assertIn(b"expired", self.cli("login", "--device-auth", status=1)[1])
        self.assertEqual(len(self.calls), 12)
        self.assertFalse(self.store.exists())

    def test_invalid_or_unverified_token_does_not_replace_the_active_account(self):
        self.replies.extend([(200, self.token), (200, self.user)])
        first, _, params = self.browser()
        self.callback(params)
        self.end(first)
        original = self.store.read_bytes()
        for replies in [[(200, {})], [(200, dict(self.token, token_type="Other"))],
                        [(200, dict(self.token, expires_in=-1))],
                        [(200, self.token), (200, {"email": "demo@example.invalid"})],
                        [(200, self.token), (403, {"error": "untrusted-error-text"})]]:
            self.replies.extend(replies)
            proc, _, params = self.browser()
            self.callback(params)
            self.end(proc, 1)
            self.assertEqual(self.store.read_bytes(), original)
        change, _, params = self.browser()
        self.cli("logout")
        self.replies.extend([(200, self.token), (200, self.user)])
        self.callback(params)
        self.end(change, 1)
        self.assertFalse(self.store.exists())

    def test_expiring_account_cannot_silently_change_user_during_refresh(self):
        self.replies.extend([(200, dict(self.token, expires_in=120)), (200, self.user)])
        proc, _, params = self.browser()
        self.callback(params)
        self.end(proc)
        original = self.store.read_bytes()
        self.replies.extend([(200, self.token), (200, dict(self.user, userId="other-user"))])
        self.assertIn(b"not authenticated", self.cli("models")[0])
        self.assertEqual(self.store.read_bytes(), original)
        self.replies.append((400, dict(error="invalid_grant")))
        self.assertIn(b"not authenticated", self.cli("models")[0])
        self.assertEqual(self.store.read_bytes(), original)

    def test_builtin_device_endpoints_and_client_scope_survive_restart(self):
        del self.env["GROK_OIDC_ISSUER"], self.env["GROK_OIDC_CLIENT_ID"]
        self.env.update(GROK_OAUTH2_ISSUER=self.issuer, GROK_OAUTH2_CLIENT_ID="demo")
        self.replies.extend([(200, self.device), (200, dict(self.token, expires_in=60)), (200, self.user),
                             (200, dict(self.token, refresh_token="")), (200, self.user)])
        self.cli("login", "--device-auth")
        self.assertIn(b"signed in", self.cli("models")[0])
        self.assertEqual([c[1] for c in self.calls], ["/id/oauth2/device/code", "/id/oauth2/token",
                         "/api/user", "/id/oauth2/token", "/api/user"])
        self.assertEqual(self.read_store()[self.scope]["refresh_token"], self.token["refresh_token"])

    @unittest.skipUnless(os.name == "posix", "POSIX signal delivery")
    def test_interrupt_releases_browser_listener_and_stops_polling(self):
        proc, _, params = self.browser()
        proc.send_signal(signal.SIGINT)
        self.assertIn(b"cancelled", self.end(proc, 130)[1])
        with self.assertRaises(ConnectionRefusedError):
            self.callback(params)
        self.replies.append((200, self.device))
        proc = self.begin("login", "--device-auth")
        self.assertTrue(proc.stderr.readline().startswith(b"Open "))
        proc.send_signal(signal.SIGINT)
        self.assertIn(b"cancelled", self.end(proc, 130)[1])
        self.assertFalse(self.store.exists())
        self.assertEqual(len(self.calls), 3)

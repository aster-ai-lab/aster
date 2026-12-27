"""Login panel integration on a real terminal, with separate local identity and model services."""
import json
import os
from pathlib import Path
import unittest
from urllib.parse import parse_qs, urlsplit

from test_k_cli_login import SignInService
from test_k_tui_host import HostPanel

if os.name == "posix":
    from k_bombadil_slash import LEAVE
    from k_tui_screen import Screen


@unittest.skipUnless(os.name == "posix" and os.environ.get("ASTER_K_PAIR"), "requires paired K terminal")
class Login(SignInService, HostPanel):
    def setUp(self):
        super().setUp()
        self.configure_auth(self.term.env)

    def close_panel(self):
        self.view.observe("\x1b", "Type a message")

    def forced_login(self, *options):
        self.view = Screen(self.term.master, 40, 135)
        self.view.pending = self.term.start(model="Aster sign-in", options=("--force-login", *options))
        self.view.observe("", "Aster sign-in", "Open a browser", "Use a device code")

    def test_force_login_even_with_an_account_and_cancel_without_submitting(self):
        self.replies.extend([(200, self.device), (200, self.token), (200, self.user)])
        self.forced_login("--oauth")
        self.view.observe("d", "Enter code TEST-1234")
        self.view.observe("", "Signed in to Aster.")
        self.view.observe("\r", "Type a message")
        self.stop()
        prior = self.read_store()
        self.assertIn(self.scope, prior)
        self.forced_login("do not send this when cancelled")
        self.term.turn(b"\x1b", LEAVE)
        self.assertEqual(self.term.proc.wait(timeout=10), 0)
        self.term.close()
        self.assertEqual(self.read_store(), prior)
        self.assertEqual([call[:2] for call in self.calls], [
            ("GET", "/id/.well-known/openid-configuration"), ("POST", "/id/device"),
            ("POST", "/id/token"), ("GET", "/api/user")])

    def test_initial_command_waits_for_authorization(self):
        self.replies.extend([(200, self.device), (200, self.token), (200, self.user)])
        self.forced_login("/help")
        self.view.observe("d", "Enter code TEST-1234")
        self.view.observe("", "Signed in to Aster.")
        self.view.observe("\r", "Commands", "/session-info")
        self.close_panel()
        self.stop()

    def test_device_login_privacy_after_restart_and_confirmed_scoped_logout(self):
        self.replies.extend([(200, self.device), (200, self.token), (200, self.user), (200, self.user)])
        self.start()
        self.command("/login", "Aster sign-in", "Open a browser", "Use a device code")
        self.assertEqual(self.calls, [])
        waiting = self.view.observe("d", "Enter code TEST-1234", self.issuer, "Esc cancel")
        success = self.view.observe("", "Signed in to Aster.")
        self.no_secrets(waiting.encode(), success.encode())
        self.assertNotIn("TEST-1234", success)
        self.close_panel()
        self.stop()
        entries = self.read_store()
        self.assertIn(self.scope, entries)
        other = dict(entries[self.scope], user_id="another", oidc_client_id="other")
        entries[self.issuer + "::other"] = other
        self.store.write_text(json.dumps(entries))
        self.start()
        result = self.command("/privacy", "Settings   Privacy", "ZDR")
        self.no_secrets(result.encode())
        self.assertEqual(self.calls[-1], ("GET", "/api/user", "Bearer demo-access-only", {}))
        self.close_panel()
        self.command("/logout", "Sign out of Aster", "y sign out")
        self.close_panel()
        self.assertEqual(self.read_store(), entries)
        self.command("/logout", "Remove the cached session")
        self.view.observe("y", "Signed out.", "Aster sign-in", "Use a device code")
        self.assertEqual(self.read_store(), {self.issuer + "::other": other})
        self.close_panel()
        self.command("/privacy", "Sign in to manage this setting")
        self.close_panel()
        self.assertEqual(len(self.calls), 5)
        self.stop()

    def test_browser_success_with_actual_loopback_and_no_secret_on_pty(self):
        opener = self.home / "browser"
        opener.write_text('#!/bin/sh\nprintf %s "$1" > "$HOME/opened"\n')
        opener.chmod(0o700)
        self.env["BROWSER"] = str(opener)
        self.replies.extend([(200, self.token), (200, self.user)])
        self.start()
        self.command("/login", "Aster sign-in")
        frame = self.view.observe("\r", "Waiting for authorization", "Esc cancel")
        params = parse_qs(urlsplit((self.home / "opened").read_text()).query)
        self.callback(params)
        success = self.view.observe("", "Signed in to Aster.")
        self.no_secrets(frame.encode(), success.encode())
        self.assertNotIn(self.calls[-2][3]["code_verifier"][0], frame)
        self.view.observe("\r", "Type a message")
        self.assertIn(self.scope, self.read_store())
        self.stop()

    def test_cancel_device_before_first_poll_and_retry_after_denial(self):
        self.replies.extend([(200, dict(self.device, interval=10)), (200, self.device),
                             (400, {"error": "access_denied"})])
        self.start()
        self.command("/login", "Use a device code")
        self.view.observe("d", "Enter code TEST-1234")
        self.close_panel()
        self.command("/login", "Open a browser")
        self.view.observe("d", "Enter code TEST-1234")
        self.view.observe("", "Authorization was denied.", "Use a device code")
        self.close_panel()
        self.assertEqual([c[1] for c in self.calls].count("/id/token"), 1)
        self.assertFalse(self.store.exists())
        self.stop()

    def test_bad_cache_and_unexpected_arguments_do_not_sign_out_or_prompt_model(self):
        self.store.parent.mkdir(mode=0o700, exist_ok=True)
        self.store.write_text("malformed")
        self.start()
        self.command("/logout", "Sign out of Aster")
        self.view.observe("y", "Sign-out failed", "y sign out")
        self.close_panel()
        self.assertEqual(self.store.read_text(), "malformed")
        self.command("/login unexpected", "Unsupported")
        self.command("/logout unexpected", "Unsupported")
        self.assertEqual(self.calls, [])
        self.stop()

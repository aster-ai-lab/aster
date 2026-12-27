"""Drive account-service panels against a loopback origin separate from the model."""
from contextlib import ExitStack
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer
import json
import os
from pathlib import Path
import subprocess
import tempfile
import threading
import unittest

if os.name == "posix":
    import select
    import termios
    from k_bombadil_slash import LEAVE, Terminal
    from k_tui_screen import Screen


class Service(BaseHTTPRequestHandler):
    def handle_request(self):
        raw = self.rfile.read(int(self.headers.get("Content-Length", "0")))
        self.server.calls.append((self.command, self.path, self.headers.get("Authorization"),
                                  json.loads(raw) if raw else None))
        status, reply = self.server.replies.pop(0) if self.server.replies else (500, {"error": "unexpected request"})
        data = json.dumps(reply).encode()
        self.send_response(status)
        self.send_header("Content-Type", "application/json")
        self.send_header("Content-Length", str(len(data)))
        self.end_headers()
        self.wfile.write(data)

    do_GET = do_PUT = do_POST = handle_request

    def log_message(self, *args):
        pass


class HostPanel(unittest.TestCase):
    def setUp(self):
        stack = self.enterContext(ExitStack())
        self.home = Path(stack.enter_context(tempfile.TemporaryDirectory())).resolve() / "home"
        self.term = Terminal(stack, Path(os.environ["ASTER_K_PAIR"]).resolve(strict=True), self.home)
        server = stack.enter_context(ThreadingHTTPServer(("127.0.0.1", 0), Service))
        self.calls = server.calls = []
        self.replies = server.replies = []
        threading.Thread(target=server.serve_forever, args=(0.01,), daemon=True).start()
        stack.callback(server.shutdown)
        self.term.env.update(GROK_CLI_CHAT_PROXY_BASE_URL=f"http://127.0.0.1:{server.server_port}/v1/",
                             GROK_DEPLOYMENT_KEY="synthetic-deployment")
        self.addCleanup(lambda: self.assertEqual(self.term.model.requests, []))

    def start(self, resume=""):
        self.view = Screen(self.term.master, 40, 135)
        self.view.pending = self.term.start(resume)
        self.view.observe("", "mock/gpt", "Type a message")

    def command(self, command, *markers):
        self.view.observe(command, command)
        return self.view.observe("\r", *markers)

    def stop(self):
        self.term.turn(b"/exit\r", LEAVE)
        self.assertEqual(self.term.proc.wait(timeout=10), 0)
        self.term.close()


@unittest.skipUnless(os.name == "posix" and os.environ.get("ASTER_K_PAIR"), "requires paired K terminal")
class Feedback(HostPanel):
    def draft_path(self):
        folder, = (self.home / ".aster/sessions").glob(f"*/{self.term.sid}")
        return folder / "feedback_drafts.json"

    def expected(self, text, source="write", kind="bug"):
        return ("POST", "/v1/feedback", "Bearer synthetic-deployment", dict(
            sessionId=self.term.sid, clientType="tui", feedbackType="text", feedbackText=text,
            metadata=dict(structured_feedback=dict(schema_version=1, source=source, type=kind))))

    def test_refused_send_restart_review_edit_and_remove_only_on_acknowledgement(self):
        self.replies.extend([(503, {"error": "private server detail"}), (200, {"feedbackId": "ok"})])
        self.start()
        text = 'Cannot open "file"'
        screen = self.command("/feedback " + text, "Saved to Feedback Drafts.")
        self.assertNotIn("private server detail", screen)
        path = self.draft_path()
        self.assertEqual(path.stat().st_mode & 0o777, 0o600)
        self.assertEqual(json.loads(path.read_bytes())["drafts"][0]["details"], text)
        self.assertEqual(self.calls, [self.expected(text)])
        self.stop()
        self.start(self.term.sid)
        self.command("/feedback", "[Write]", "Ctrl+Tab Drafts")
        self.view.observe("\x04", "[Drafts]", text)
        self.view.observe("\r", "[Write]", text)
        self.view.observe("\t", "Type  Idea")
        self.view.observe(" again", text + " again")
        self.view.observe("\r", "Feedback sent")
        self.assertEqual(self.calls, [self.expected(text), self.expected(text + " again", "draft", "idea")])
        self.assertEqual(json.loads(path.read_bytes())["drafts"], [])
        self.stop()

    def test_switch_tabs_paste_escape_and_reject_unacknowledged_success(self):
        self.replies.append((200, {"createdAt": 3}))
        self.start()
        self.command("/feedback", "[Write]", "Describe the issue or idea")
        self.view.observe("\x1b[200~line one\nline two\x1b[201~", "line one", "line two")
        self.view.observe("\x04", "[Drafts]", "No saved drafts.")
        self.view.observe("\x04", "[Write]", "line one", "line two")
        self.view.observe("\x1b", "Type a message")
        self.assertFalse(self.calls)
        self.assertFalse(self.draft_path().exists())
        self.command("/feedback", "[Write]")
        self.view.observe("report 2", "report 2")
        self.view.observe("\r", "Saved to Feedback Drafts.")
        self.assertEqual(self.calls, [self.expected("report 2")])
        self.assertNotIn("line one", self.draft_path().read_text())

    def test_new_revision_in_another_process_survives_send_and_unreadable_store_is_preserved(self):
        self.replies.extend([(200, {"feedbackId": "ok"}), (503, {})])
        self.start()
        path = self.draft_path()
        draft = dict(id="sample", title="For review", type="missing_capability",
                     details="agent prepared", created_at=10, revision=1)
        doc = dict(schema_version=1, drafts=[draft])
        path.write_text(json.dumps(doc))
        self.command("/feedback", "[Write]")
        self.view.observe("\x04", "[Drafts]", "For review")
        self.view.observe("\r", "[Write]", "agent prepared", "Missing capability")
        draft.update(revision=2, details="new content")
        path.write_text(json.dumps(doc))
        self.view.observe("\r", "Feedback sent.", "newer or locked copy")
        self.assertEqual(json.loads(path.read_bytes()), doc)
        self.assertEqual(self.calls, [self.expected("agent prepared", "draft", "missing_capability")])
        path.write_text("unreadable document")
        self.command("/feedback failed report", "[Write]", "Cannot save", "failed report")
        self.assertEqual(path.read_text(), "unreadable document")
        self.view.observe("\x1b", "Type a message")

    def test_missing_credentials_and_policy_overlays_keep_feedback_local(self):
        key = self.term.env.pop("GROK_DEPLOYMENT_KEY")
        self.start()
        self.command("/feedback offline", "Saved to Feedback Drafts.")
        self.assertFalse(self.calls)
        self.stop()
        self.term.env.update(GROK_DEPLOYMENT_KEY=key, GROK_CONFIG="managed")
        self.start(self.term.sid)
        self.command("/feedback policy", "Saved to Feedback Drafts.")
        self.assertFalse(self.calls)
        self.assertEqual([row["details"] for row in json.loads(self.draft_path().read_bytes())["drafts"]],
                         ["offline", "policy"])

    def test_failed_retry_preserves_draft_identity_taxonomy_and_neighbors(self):
        self.replies.append((403, {}))
        self.start()
        path = self.draft_path()
        original = dict(id="agent", title="title", details="content", area="files", task_category="review",
                        type="bug", revision=3, created_at=10)
        other = dict(id="second", text="untouched", revision=1, created_at=20)
        path.write_text(json.dumps(dict(schema_version=1, drafts=[original, other])))
        self.command("/feedback", "[Write]")
        self.view.observe("\x04", "[Drafts]", "title", "untouched")
        self.view.observe("\r", "[Write]", "content")
        self.view.observe(" edited", "content edited")
        self.view.observe("\t", "Type  Idea")
        self.view.observe("\r", "Saved to Feedback Drafts.")
        self.assertEqual(self.calls, [self.expected("content edited", "draft", "idea")])
        self.assertEqual(json.loads(path.read_bytes())["drafts"],
                         [dict(original, revision=4, details="content edited", type="idea"), other])

    def test_minimal_and_inline_forms_send_to_host_only(self):
        term = self.term
        for mode in ("--minimal", "--no-alt-screen"):
            with self.subTest(mode=mode):
                before = term.sessions()
                self.replies.append((201, {"feedbackId": "sent"}))
                term.proc = subprocess.Popen([term.pair / "aster", mode], cwd=term.work, env=term.env,
                    start_new_session=True, stdin=term.slave, stdout=term.slave, stderr=term.slave)
                term.turn(b"", b"\x1b[6n")
                term.turn(b"\x1b[1;1R", b"mock/gpt")
                term.sid, = term.sessions() - before
                term.turn(b"/feedback\r", b"[Write]", b"Enter send")
                term.turn(b"sample", b"sample")
                term.turn(b"\r", b"Feedback sent")
                self.assertEqual(self.calls[-1], self.expected("sample"))
                term.turn(b"/exit\r", b"\x1b[?2004l")
                while term.proc.poll() is None and select.select([term.master], [], [], 0.1)[0]:
                    os.read(term.master, 65536)
                self.assertEqual(term.proc.wait(timeout=10), 0)
                self.assertEqual(termios.tcgetattr(term.slave), term.attrs)
                term.close()
        self.assertEqual(len(self.calls), 2)


@unittest.skipUnless(os.name == "posix" and os.environ.get("ASTER_K_PAIR"), "requires paired K terminal")
class Privacy(HostPanel):
    get_user = ("GET", "/v1/user", "Bearer synthetic-deployment", None)

    def write(self, opt_out):
        return ("PUT", "/v1/privacy/coding-data-retention", "Bearer synthetic-deployment",
                {"codingDataRetentionOptOut": opt_out})

    def test_settings_opt_in_and_direct_opt_out_send_only_the_preference(self):
        self.replies.extend([(200, {"userId": "user", "email": "hidden@host.invalid"}),
                             (200, {"codingDataRetentionOptOut": False}),
                             (200, {"userId": "user", "codingDataRetentionOptOut": False}),
                             (200, {"codingDataRetentionOptOut": True})])
        config = Path(self.term.env["ASTER_CONFIG"])
        before = config.read_bytes()
        self.start()
        self.command("/settings", "Coding data, retention, and training")
        self.assertFalse(self.calls)
        self.view.observe("\x1b[F", "› Coding data")
        screen = self.view.observe("\r", "Settings   Privacy", "Opt out", "Enter choose")
        self.assertNotIn("hidden@host.invalid", screen)
        self.view.observe("\r", "› Opt out", "Enter apply")
        self.view.observe("\x1b[A", "› Opt in")
        self.view.observe("\x1b", "Enter choose", "Opt out")
        self.assertEqual(self.calls, [self.get_user])
        self.view.observe("\r", "› Opt out")
        self.view.observe("\x1b[A", "› Opt in")
        self.view.observe("\r", "Saved", "Opt in", "Enter choose")
        self.view.observe("\x1b", "Type a message")
        self.command("/privacy", "Settings   Privacy", "Opt in")
        self.view.observe("\r", "› Opt in")
        self.view.observe("\x1b[B", "› Opt out")
        self.view.observe("\r", "Saved", "Opt out")
        self.assertEqual(self.calls, [self.get_user, self.write(False), self.get_user, self.write(True)])
        self.assertEqual(config.read_bytes(), before)
        self.view.observe("\x1b", "Type a message")
        self.stop()

    def test_team_member_and_zdr_are_locked_then_reload_admin_and_reject_denied_put(self):
        team = dict(userId="team-user", teamId="team", principalType="Team", canAdministerTeam=False)
        admin = dict(team, canAdministerTeam=True)
        self.replies.extend([(200, team), (200, dict(admin, teamBlockedReasons=["BLOCKED_REASON_NO_LOGS"])),
                             (200, admin), (403, {"error": "private detail"})])
        self.start()
        screen = self.command("/privacy", "Admin Managed", "Opt out")
        self.assertNotIn("Enter choose", screen)
        self.view.observe("\rr", "ZDR", "r reload")
        screen = self.view.observe("\rr", "Enter choose", "Opt out")
        self.assertNotIn("ZDR", screen)
        self.assertEqual(self.calls, [self.get_user] * 3)
        self.view.observe("\r", "› Opt out")
        self.view.observe("\x1b[A", "› Opt in")
        screen = self.view.observe("\r", "denied this change", "Opt out")
        self.assertNotIn("private detail", screen)
        self.assertNotIn("Saved", screen)
        self.assertEqual(self.calls, [self.get_user] * 3 + [self.write(False)])

    def test_no_arguments_or_silent_acceptance_of_mismatched_response(self):
        self.replies.extend([(200, {"userId": "a"}), (200, {"codingDataRetentionOptOut": True}),
                             (401, {"error": "access denied"})])
        self.start()
        self.command("/privacy opt-in", "Unsupported command")
        self.assertFalse(self.calls)
        self.command("/privacy", "Opt out", "Enter choose")
        self.view.observe("\r", "› Opt out")
        self.view.observe("\x1b[A", "› Opt in")
        screen = self.view.observe("\r", "Change unconfirmed", "Unavailable")
        self.assertNotIn("Saved", screen)
        self.view.observe("r", "Sign in to manage this setting")
        self.assertEqual(self.calls, [self.get_user, self.write(False), self.get_user])

"""Use real K ACP approvals and an isolated stdio MCP media provider."""
from contextlib import ExitStack
import json
import os
from pathlib import Path
import tempfile
import unittest

if os.name == "posix":
    from k_bombadil_slash import Terminal, enable_media
    from k_tui_screen import Screen


@unittest.skipUnless(os.name == "posix" and os.environ.get("ASTER_K_PAIR"), "requires a paired K terminal")
class Media(unittest.TestCase):
    def setUp(self):
        stack = self.enterContext(ExitStack())
        home = Path(stack.enter_context(tempfile.TemporaryDirectory())).resolve() / "home"
        self.term = Terminal(stack, Path(os.environ["ASTER_K_PAIR"]).resolve(strict=True), home)
        self.log = enable_media(self.term)
        self.view = Screen(self.term.master, 40, 135)
        self.view.pending = self.term.start(options=("--permission-mode", "default"))
        self.view.observe("", "mock/gpt", "Type a message")

    def calls(self):
        self.assertFalse(self.term.model.requests)
        return [json.loads(s) for s in self.log.read_text().splitlines()] if self.log.exists() else []

    def request(self, text, tool="image_gen"):
        self.view.observe(text, text)
        return self.view.observe("\r", "Permission requested:", "mcp__fixture__" + tool, "Yes, proceed")

    def test_image_and_video_approvals_before_each_tool_call(self):
        self.request('/imagine quiet "harbor"')
        self.assertFalse(self.calls())
        self.view.observe("1", "Image ready", "https://media.invalid/still.png", "Add a follow-up")
        self.assertEqual(self.calls(), [dict(name="image_gen", arguments=dict(prompt='quiet "harbor"'))])
        self.request("/imagine-video moving boats")
        self.assertEqual(len(self.calls()), 1)
        self.view.observe("1", "mcp__fixture__image_to_video", "moving boats", "https://media.invalid/still.png")
        self.assertEqual(len(self.calls()), 2)
        self.view.observe("1", "Video ready", "https://media.invalid/clip.mp4", "Add a follow-up")
        self.assertEqual(self.calls()[-1], dict(name="image_to_video", arguments={
            "prompt": "moving boats", "image_url": "https://media.invalid/still.png"}))

    def test_refusal_and_supplied_image_do_not_call_another_tool(self):
        self.request("/imagine declined")
        self.view.observe("2", "Media request was not approved.", "Add a follow-up")
        self.assertFalse(self.calls())
        self.request("/imagine-video https://example.invalid/seed.png moving boats", "image_to_video")
        self.assertFalse(self.calls())
        self.view.observe("1", "Video ready", "Add a follow-up")
        self.assertEqual(self.calls(), [dict(name="image_to_video", arguments={
            "prompt": "moving boats", "image_url": "https://example.invalid/seed.png"})])

    def test_input_validation_and_failed_tools_never_report_a_generated_file(self):
        self.view.observe("/imagine\r", "Usage: /imagine <description>", "Add a follow-up")
        self.assertFalse(self.calls())
        self.request("/imagine-video fixture error")
        first = self.view.observe("1", "Media tool failed", "Add a follow-up")
        self.assertEqual(len(self.calls()), 1)
        self.assertNotIn("Video ready", first)
        self.request("/imagine invalid link")
        second = self.view.observe("1", "no usable HTTPS result", "Add a follow-up")
        self.assertEqual(len(self.calls()), 2)
        self.assertNotIn("Image ready", second)
        self.assertNotIn("file://", second)


if __name__ == "__main__":
    unittest.main()

from unittest import TestCase

from viewport_trace import classify


class ViewportTrace(TestCase):
    def test_only_terminal_reply_between_prompt_and_elapsed_separator(self):
        self.assertEqual(classify(["❯ test", " & ", "", "Worked for 5s", "*"]), "&")
        self.assertEqual(classify(["❯ test", "• ", "Worked for 4s"]), "•")
        self.assertEqual(classify(["❯ test", "Worked for 4s"]), "no_reply_line")
        self.assertEqual(classify(["&", "Worked for 5s"]), "no_prompt")
        self.assertEqual(classify(["❯ test", "*"]), "no_separator")

    def test_never_export_arbitrary_screen_text(self):
        self.assertEqual(classify(["❯ test", "private", "Worked for 1s"]), "other")
        self.assertEqual(classify(["❯ test", "*", "Worked for 1s", "❯ next", "&amp;", "Worked for 3s"]), "&amp;")

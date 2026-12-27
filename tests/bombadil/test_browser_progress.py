"""Browser trace audit regression. Run with PYTHONPATH=scripts/kact."""
import unittest

from bombadil import BrowserProgress


def paint(**changes):
    return dict(dict(ready=True, menu=False, sent=False, first=False, followup=False, second=False), **changes)


def typed(text):
    return {"TypeText": {"text": text}}


ENTER = {"PressKey": {"code": 13}}
RESIZE = {"SetViewport": {"width": 920, "height": 740}}
FIRST = paint(sent=True, first=True)
BOTH = paint(sent=True, first=True, followup=True, second=True)
STEPS = [
    ("Wait", paint()),
    (typed("/"), paint(menu=True)),
    ({"PressKey": {"code": 8}}, paint()),
    (typed("ReadProbe"), paint()),
    (ENTER, paint()),
    ("Wait", FIRST),
    (typed("RecallProbe"), FIRST),
    (ENTER, FIRST),
    ("Wait", BOTH),
    ("Reload", paint(ready=False)),
    ("Wait", BOTH),
    (RESIZE, BOTH),
]


def observed(steps):
    progress = BrowserProgress()
    for action, view in steps:
        progress.observe(action, view)
    return progress.reached


class BrowserProgressTests(unittest.TestCase):
    def test_fast_response_paints_prompt_and_reply_in_one_frame(self):
        self.assertEqual(observed(STEPS), ["ready", "menu", "sent", "first", "followup",
                                           "second", "reload", "restored", "resize"])

    def test_separate_frames(self):
        steps = STEPS[:8] + [("Wait", dict(FIRST, followup=True))] + STEPS[8:]
        self.assertEqual(observed(steps), BrowserProgress.expected)

    def test_missing_submit_or_input_fails_even_when_text_is_visible(self):
        for index in (3, 4, 6, 7):
            with self.subTest(index=index), self.assertRaises(ValueError):
                observed(STEPS[:index] + STEPS[index + 1:])

    def test_reversed_input_fails(self):
        with self.assertRaises(ValueError):
            observed(STEPS[:3] + [STEPS[6]])

    def test_reply_without_followup_marker_fails(self):
        with self.assertRaises(ValueError):
            observed(STEPS[:8] + [("Wait", dict(BOTH, followup=False))])

    def test_early_reload_fails(self):
        with self.assertRaises(ValueError):
            observed(STEPS[:8] + STEPS[9:])

    def test_no_reload_cannot_prove_restoration(self):
        self.assertEqual(observed(STEPS[:9] + STEPS[10:])[-1], "second")

    def test_old_frame_at_reload_never_proves_restoration(self):
        self.assertEqual(observed(STEPS[:9] + [("Reload", BOTH), ("Wait", FIRST)])[-1], "reload")

    def test_resize_must_follow_restored_frame(self):
        self.assertEqual(observed(STEPS[:10] + [(RESIZE, FIRST), ("Wait", BOTH)])[-1], "restored")

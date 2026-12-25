from unittest import TestCase

import search_cascade


class CascadeReceipt(TestCase):
    def test_stop_and_fallback_follow_limit_and_order(self):
        wiki = dict(shortcut="wiki", kind="success", count=10)
        browser = dict(shortcut="bing_browser", kind="success", count=5)
        self.assertTrue(search_cascade.valid("web_engine_cascade_stop", [wiki]))
        self.assertFalse(search_cascade.valid("web_engine_cascade_stop", [wiki, browser]))
        self.assertTrue(search_cascade.valid("web_engine_cascade_continue", [wiki, browser]))
        self.assertFalse(search_cascade.valid("web_engine_cascade_continue", [wiki]))
        self.assertTrue(search_cascade.valid("web_engine_cascade_reverse", [browser, wiki]))
        self.assertFalse(search_cascade.valid("web_engine_cascade_reverse", [wiki, browser]))

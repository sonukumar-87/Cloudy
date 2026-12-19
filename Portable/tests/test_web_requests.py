"""Local browser tasks. No external requests, images or OS actions."""

from pathlib import Path
import sys
import threading
from unittest import TestCase
from unittest.mock import Mock, patch
from urllib.parse import parse_qsl, urlsplit

with patch.object(sys, "path", [str(Path(__file__).resolve().parents[1]), *sys.path]):
    from cloudy_portable.commands import Action, decode_action, local_plan, request_shape
    from cloudy_portable.engine import Engine


class DirectWebTests(TestCase):
    def test_dotted_hosts_and_browser_choice(self):
        for text, url, browser in (
            ("Open Amazon.com.", "https://amazon.com", "browser"),
            ("Hey, Cloudy, could you open Example.org in Chrome?", "https://example.org", "chrome"),
            ("Open example.org using Microsoft Edge", "https://example.org", "edge"),
            ("Visit example.co.in on Firefox.", "https://example.co.in", "firefox"),
            ("In Google Chrome, open docs.example.org", "https://docs.example.org", "chrome"),
            ("Go to https://EXAMPLE.net/Doc/A?name=Cloudy#Voice", "https://example.net/Doc/A?name=Cloudy#Voice", "browser"),
            ("Open Chrome, then visit example.org/ABC", "https://example.org/ABC", "chrome"),
            ("Open Firefox and go to https://example.org/test", "https://example.org/test", "firefox"),
            ("Open https://example.org/File.md", "https://example.org/File.md", "browser"),
        ):
            with self.subTest(text=text):
                self.assertEqual(local_plan(text), (Action("web", url, browser),))

    def test_search_terms_stay_in_one_query_item(self):
        for text, target, browser, key, query in (
            ("Open Chrome and search NASA satellite photos.", "www.google.com", "chrome", "q", "NASA satellite photos"),
            ("Open Chrome, search for Saturn images", "www.google.com", "chrome", "q", "Saturn images"),
            ('Search Google for "C++ & C#"', "www.google.com", "browser", "q", "C++ & C#"),
            ("Search the web for कॉफी", "www.google.com", "browser", "q", "कॉफी"),
            ("Search in-camera editing on Google", "www.google.com", "browser", "q", "in-camera editing"),
            ("Search for A&B in Mozilla Firefox", "www.google.com", "firefox", "q", "A&B"),
            ("Search YouTube for Saturn V in Microsoft Edge", "www.youtube.com", "edge", "search_query", "Saturn V"),
            ("Search for Tea on YouTube", "www.youtube.com", "browser", "search_query", "Tea"),
            ("Search YouTube for “rock and roll”", "www.youtube.com", "browser", "search_query", "rock and roll"),
        ):
            with self.subTest(text=text):
                a, = local_plan(text)
                parts = urlsplit(a.value)
                self.assertEqual((a.kind, a.target, parts.scheme, parts.netloc), ("web", browser, "https", target))
                self.assertEqual(parse_qsl(parts.query), [(key, query)])

    def test_unrelated_or_ambiguous_requests_never_start_navigation(self):
        for text in ("open report.pdf", "open localhost", "open report.csv", "open mail.example.local",
                     "open app.company.internal", "open 127.0.0.1", "open C:/Docs/fake.com",
                     "visit foo.bar:42", "open example.org:443", "open javascript:alert(1)",
                     "open https://me@example.org", "open https://example.org bad",
                     "open https://example.org\\other.com", "open http://example.org",
                     "open chrome://settings", "open example.org and copy everything",
                     "search something", "search Notes for photos", "search Google Drive for expenses",
                     "search for the selection", "search Google for my current selection",
                     "search for files in Outlook", "search the web for receipt in Outlook", "open Chrome and search this in my inbox",
                     "open Chrome and search my email", "open Chrome and search for X then close it",
                     "search the web for X and send it", "in Firefox, open example.org on Chrome",
                     "do not open example.com", "search Youtube for", "open chrome and search",
                     "open Chrome and visit -example.org", "open the folder example.com",
                     "open example.org\nsearch Google for x", "open https://[bad", "open #.com",
                     "open example.org ..", "search Google for a@b.com", "Open Chrome and search Notes for x"):
            with self.subTest(text=text):
                self.assertIsNone(local_plan(text))

    def test_literal_type_and_ordinary_app_requests_still_win(self):
        self.assertEqual(local_plan("type Open Amazon.com."), (Action("type", "Open Amazon.com."),))
        self.assertEqual(local_plan("open Chrome"), (Action("launch", "chrome"),))
        self.assertEqual(local_plan("open Chrome and open a new tab"),
                         (Action("launch", "chrome"), Action("key", "new_tab")))

    def test_planner_never_creates_a_direct_browser_request(self):
        for value in ('"web","value":"https://example.org"', '"key","value":"reopen_tab"',
                      '"launch","value":"example.org"', '"key","value":"reload"'):
            with self.assertRaises(ValueError):
                decode_action('{"action":' + value + '}', True)


class BrowserDispatchTests(TestCase):
    def setUp(self):
        self.desktop = Mock(spec_set=["open_web", "shortcut", "active", "launch_only"])
        self.desktop.launch_only.return_value = False
        self.planner = Mock(spec_set=[])
        self.grab = Mock(side_effect=AssertionError("unexpected capture"))

    def run_task(self, request, guide=False, **kwargs):
        result = Engine(self.desktop, planner=self.planner, grab=self.grab, visual=True, guide=guide,
                        **kwargs).run(request)
        self.assertEqual((result.calls, result.captures), (0, 0))
        self.grab.assert_not_called()
        return result

    def test_default_wayland_browser_and_explicit_browser_dispatch_once(self):
        for portal in (False, True):
            self.desktop.launch_only.return_value = portal
            result = self.run_task("Open Chrome and search NASA satellite photos.")
            self.assertEqual((result.outcome, result.actions), ("sent", 1))
            self.assertNotIn("NASA", result.text)
            self.desktop.open_web.assert_called_once_with("https://www.google.com/search?q=NASA+satellite+photos",
                                                          browser="chrome")
            self.desktop.active.assert_not_called()
            self.desktop.reset_mock()

    def test_guide_and_errors_do_not_disclose_the_query(self):
        request = "Search for sample on YouTube"
        guide = self.run_task(request, guide=True)
        self.assertEqual((guide.outcome, guide.actions), ("guide", 0))
        self.assertIn("youtube.com", guide.text)
        self.assertNotIn("sample", guide.text)
        self.desktop.open_web.assert_not_called()
        self.desktop.open_web.side_effect = RuntimeError("sample")
        error = self.run_task(request)
        self.assertEqual((error.outcome, error.actions), ("failed", 0))
        self.assertNotIn("sample", error.text)
        self.desktop.open_web.assert_called_once()

    def test_browser_keys_require_a_browser_and_do_not_launch(self):
        for text, key in (("Refresh the page in Chrome", "reload"), ("Reopen the last closed tab", "reopen_tab")):
            self.desktop.active.return_value = "editor"
            self.assertEqual(request_shape(text), "native")
            self.assertEqual(self.run_task(text).outcome, "changed")
            self.desktop.shortcut.assert_not_called()
            self.desktop.active.return_value = "chrome"
            self.assertEqual(self.run_task(text).outcome, "sent")
            self.desktop.shortcut.assert_called_once_with(key, expected="chrome")
            self.desktop.reset_mock()

    def test_stop_during_progress_update_precedes_browser_handoff(self):
        cancel = threading.Event()
        result = Engine(self.desktop, status=lambda _: cancel.set()).run("Open example.com", cancel)
        self.assertEqual((result.outcome, result.actions), ("stopped", 0))
        self.desktop.open_web.assert_not_called()

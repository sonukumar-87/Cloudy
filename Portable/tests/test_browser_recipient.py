"""Offline browser routing through the parser and dispatcher."""

from pathlib import Path
import sys
import threading
import unittest
from unittest.mock import Mock, call, patch

with patch.object(sys, "path", [str(Path(__file__).resolve().parents[1]), *sys.path]):
    from cloudy_portable import engine
    from cloudy_portable.commands import Action


class BrowserRecipientTests(unittest.TestCase):
    def setUp(self):
        self.desktop = Mock(spec_set=["active", "identity", "launch", "shortcut", "launch_only"])
        self.desktop.launch_only.return_value = False
        self.desktop.active.return_value = "chrome"
        self.desktop.identity.return_value = (11, 22, 33)

        def launch(app):
            self.desktop.active.return_value = "edge" if app == "browser" else app
            self.desktop.identity.return_value = (44, 55, 66)

        self.desktop.launch.side_effect = launch
        self.runner = engine.Engine(self.desktop, settle=0)

    def dispatch(self, text, outcome, count, effects, stop=None):
        self.desktop.reset_mock()
        result = self.runner.run(text, stop)
        self.assertEqual((result.outcome, result.actions, result.calls, result.captures),
                         (outcome, count, 0, 0), result.text)
        self.assertEqual([c for c in self.desktop.method_calls if c[0] in ("launch", "shortcut")],
                         effects)

    def test_generic_tab_stays_in_the_active_browser(self):
        for current in ("chrome", "firefox", "edge", "browser"):
            for text in ("Open a tab in web browser", "In browser, new tab", "New tab",
                         "Open a new tab in the browser", "In the web browser, open another tab"):
                with self.subTest(current=current, text=text):
                    self.desktop.active.return_value = current
                    self.dispatch(text, "sent", 1, [call.shortcut("new_tab", expected=current)])

    def test_named_browser_only_launches_when_needed(self):
        for name, app in (("Google Chrome", "chrome"), ("Microsoft Edge", "edge"),
                          ("Mozilla Firefox", "firefox")):
            for current in ("chrome", "edge", "firefox", "browser", ""):
                with self.subTest(current=current, app=app):
                    self.desktop.active.return_value = current
                    effects = [] if current == app else [call.launch(app)]
                    self.dispatch(f"Open a tab in {name}", "sent", 1,
                                  effects + [call.shortcut("new_tab", expected=app)])

    def test_unknown_or_non_browser_foreground_uses_default_once(self):
        for current in ("", "unknown", "editor", "terminal"):
            with self.subTest(current=current):
                self.desktop.active.return_value = current
                self.dispatch("New tab in browser then refresh the page", "sent", 2,
                              [call.launch("browser"), call.shortcut("new_tab", expected="edge"),
                               call.shortcut("reload", expected="edge")])

    def test_explicit_launch_then_generic_tab_never_launches_twice(self):
        for requested, resolved in (("Firefox", "firefox"), ("browser", "edge")):
            with self.subTest(requested=requested):
                self.desktop.active.return_value = "chrome"
                self.dispatch(f"Open {requested} then open a tab in web browser then next tab",
                              "sent", 3, [call.launch(requested.lower()),
                                          call.shortcut("new_tab", expected=resolved),
                                          call.shortcut("next_tab", expected=resolved)])

    def test_wrong_browser_after_launch_never_receives_shortcut(self):
        # Advance only the launch poll clock. No real sleeps or browser startup.
        stop = threading.Event()
        with patch.object(engine, "time") as clock:
            clock.monotonic.return_value = 0

            def wait(delay):
                clock.monotonic.return_value += delay
                return False

            self.desktop.launch.side_effect = lambda app: setattr(self.desktop.active, "return_value", "edge")
            with patch.object(stop, "wait", side_effect=wait):
                self.dispatch("In Firefox, new tab then reload", "changed", 0,
                              [call.launch("firefox")], stop)

    def test_relative_browser_actions_never_launch_or_change_recipients(self):
        self.dispatch("Refresh the page in browser", "sent", 1, [call.shortcut("reload", expected="chrome")])
        self.dispatch("Next tab in Firefox", "changed", 0, [])
        self.desktop.active.return_value = ""
        self.dispatch("Reopen the last tab in web browser", "changed", 0, [])

    def test_generic_follow_up_stops_on_changed_browser_or_window(self):
        for app, window in (("edge", 11), ("chrome", 12)):
            with self.subTest(app=app, window=window):
                self.desktop.active.return_value = "chrome"
                self.desktop.identity.return_value = (11, 22, 33)

                def switch(*args, **kwargs):
                    self.desktop.active.return_value = app
                    self.desktop.identity.return_value = (window, 22, 33)

                self.desktop.shortcut.side_effect = switch
                self.dispatch("New tab in browser then next tab in browser", "changed", 1,
                              [call.shortcut("new_tab", expected="chrome")])

    def test_invalid_new_tab_recipient_cannot_launch_an_unrelated_app(self):
        for target in ("notes", "unknown", None, []):
            with self.subTest(target=target), patch.object(
                    engine, "local_plan", return_value=(Action("key", "new_tab", target),)):
                self.dispatch("New tab", "changed", 0, [])

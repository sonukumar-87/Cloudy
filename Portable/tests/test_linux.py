"""Offline protocol and adapter tests. Only the last test can open a window."""

from contextlib import nullcontext
import ctypes as ct
import importlib.util
import os
from pathlib import Path
import struct
import sys
from threading import Event
import unittest
from unittest.mock import Mock, call, patch


# Load a fresh adapter, keeping its package context for the shared display selector.
_path = Path(__file__).resolve().parents[1] / "cloudy_portable" / "linux.py"
_spec = importlib.util.spec_from_file_location("cloudy_portable._cloudy_linux_test", _path)
linux = importlib.util.module_from_spec(_spec)
with patch.object(sys, "path", [str(_path.parents[1]), *sys.path]), \
        patch.object(ct, "CDLL", side_effect=AssertionError("native I/O on import")):
    _spec.loader.exec_module(linux)
    linux.Desktop()


class SessionTests(unittest.TestCase):
    def test_unsupported_sessions_cannot_launch_or_inject(self):
        desktop = linux.Desktop()
        for platform, session, display, extra, reason in (
            ("darwin", "x11", ":0", {}, "not-linux"),
            ("linux", "x11", ":0", {"WAYLAND_DISPLAY": "wayland-0"}, "wayland"),
            ("linux", "x11", ":0", {"WAYLAND_SOCKET": "3"}, "wayland"),
            ("linux", "", ":0", {}, "unknown-session"),
            ("linux", "tty", ":1", {}, "unknown-session"),
            ("linux", "x11", "", {}, "no-local-display"),
            ("linux", "x11", "host:1", {}, "no-local-display"),
            ("linux", "x11", ":0.1", {}, "no-local-display"),
        ):
            env = dict(extra, XDG_SESSION_TYPE=session, DISPLAY=display)
            with self.subTest(reason=reason), patch.object(sys, "platform", platform), \
                    patch.dict(os.environ, env, clear=True), patch.object(ct, "CDLL") as load:
                self.assertFalse(desktop.launch_only())
                self.assertEqual(set(desktop.doctor().values()), {reason})
                self.assertEqual(desktop.active(), "")
                for op in (desktop.identity, desktop.bounds, lambda: desktop.launch("terminal"),
                           lambda: desktop.type_text("a"), lambda: desktop.click(1, 1),
                           lambda: desktop.scroll(-1), lambda: desktop.shortcut("enter")):
                    with self.assertRaisesRegex(RuntimeError, reason):
                        op()
                with self.assertRaisesRegex(RuntimeError, reason):
                    desktop.open_web("https://example.org", browser="browser")
                load.assert_not_called()

    def test_native_wayland_allows_only_gio_launch_even_with_x_display(self):
        desktop = linux.Desktop()
        for extra in ({}, {"DISPLAY": ":0"}, {"WAYLAND_DISPLAY": "wayland-1", "DISPLAY": ":1"}):
            env = dict(extra, XDG_SESSION_TYPE="wayland")
            with self.subTest(extra=extra), patch.object(sys, "platform", "linux"), \
                    patch.dict(os.environ, env, clear=True), patch.object(linux, "_X11") as x11, \
                    patch.object(ct, "CDLL") as load:
                self.assertTrue(desktop.launch_only())
                load.assert_not_called()
                status = desktop.doctor()
                self.assertEqual(status.pop("launch"), "ok")
                self.assertEqual(set(status.values()), {"wayland"})
                self.assertEqual(desktop.active(), "")
                for op in (desktop.identity, desktop.bounds, lambda: desktop.type_text("a"),
                           lambda: desktop.arrange("left", expected="editor"),
                           lambda: desktop.click(1, 1), lambda: desktop.scroll(-1),
                           lambda: desktop.shortcut("enter")):
                    with self.assertRaisesRegex(RuntimeError, "wayland"):
                        op()
                for layout in ("left_display", "right_display", "above_display", "below_display", "other_display"):
                    with self.assertRaisesRegex(RuntimeError, "wayland"):
                        desktop.arrange(layout, expected="editor")
                with self.assertRaises(ValueError):
                    desktop.launch("editor --other")
                desktop.launch("terminal")
                desktop.launch("browser")
                gio = load.return_value
                gio.g_desktop_app_info_new.assert_called_once_with(b"org.gnome.Terminal.desktop")
                gio.g_app_info_get_default_for_uri_scheme.assert_called_once_with(b"https")
                self.assertEqual(gio.g_app_info_launch.call_count, 2)
                self.assertEqual(set(c.args[0] for c in load.call_args_list), {"libgio-2.0.so.0"})
                x11.assert_not_called()

    def test_open_web_preserves_one_https_uri_and_exact_handler_without_focus(self):
        url = "https://example.org/search?q=one%20two%2B%26&lang=en#results"
        for session in ("wayland", "x11"):
            for browser, desktop_id in (("browser", None), ("chrome", b"google-chrome.desktop"),
                                        ("edge", b"microsoft-edge.desktop"), ("firefox", b"firefox.desktop")):
                gio, x = Mock(), FakeX()
                gio.g_app_info_get_default_for_uri_scheme.return_value = 11
                gio.g_desktop_app_info_new.return_value = 22
                env = dict(XDG_SESSION_TYPE=session, DISPLAY=":99")
                with self.subTest(session=session, browser=browser), patch.object(sys, "platform", "linux"), \
                        patch.dict(os.environ, env, clear=True), patch.object(linux, "_X11", return_value=x) as connect, \
                        patch.object(linux, "_library", return_value=gio):
                    linux.Desktop().open_web(url, browser=browser)
                    if desktop_id:
                        gio.g_desktop_app_info_new.assert_called_once_with(desktop_id)
                        gio.g_app_info_get_default_for_uri_scheme.assert_not_called()
                    else:
                        gio.g_app_info_get_default_for_uri_scheme.assert_called_once_with(b"https")
                        gio.g_desktop_app_info_new.assert_not_called()
                    gio.g_app_info_launch_uris.assert_called_once()
                    entry, pointer, context, error = gio.g_app_info_launch_uris.call_args.args
                    self.assertEqual((entry, context, error), (22 if desktop_id else 11, None, None))
                    item = pointer.contents
                    self.assertEqual((item.data, item.next, item.prev), (url.encode(), None, None))
                    gio.g_object_unref.assert_called_once_with(entry)
                    gio.g_app_info_launch.assert_not_called()
                    self.assertEqual(connect.call_count, int(session == "x11"))
                    self.assertEqual(x.calls, [])
                    x.send.assert_not_called()

    def test_frozen_gio_restores_host_library_path_only_for_launched_apps(self):
        for session, original in (("x11", "/host/lib:/more"), ("wayland", None)):
            gio = Mock()
            gio.g_desktop_app_info_new.return_value = 11
            gio.g_app_info_get_default_for_uri_scheme.return_value = 12
            gio.g_app_launch_context_new.side_effect = [21, 22]
            env = dict(XDG_SESSION_TYPE=session, DISPLAY=":99", LD_LIBRARY_PATH="/bundle")
            if original:
                env["LD_LIBRARY_PATH_ORIG"] = original
            with self.subTest(session=session), patch.object(sys, "platform", "linux"), \
                    patch.object(sys, "frozen", True, create=True), \
                    patch.object(sys, "_MEIPASS", "/bundle", create=True), \
                    patch.dict(os.environ, env, clear=True), patch.object(linux, "_library", return_value=gio), \
                    patch.object(linux, "_X11", return_value=FakeX()) as connect:
                def launched(*args):
                    self.assertEqual(dict(os.environ), env)
                    return 1

                gio.g_app_info_launch.side_effect = gio.g_app_info_launch_uris.side_effect = launched
                desktop = linux.Desktop()
                desktop.launch("editor")
                desktop.open_web("https://example.org", browser="browser")
                self.assertEqual(dict(os.environ), env)
                gio.g_app_info_launch.assert_called_once_with(11, None, 21, None)
                gio.g_app_info_launch_uris.assert_called_once()
                entry, uri, context, error = gio.g_app_info_launch_uris.call_args.args
                self.assertEqual((entry, uri.contents.data, context, error), (12, b"https://example.org", 22, None))
                if original:
                    self.assertEqual(gio.g_app_launch_context_setenv.call_args_list,
                                     [call(i, b"LD_LIBRARY_PATH", original.encode()) for i in (21, 22)])
                else:
                    gio.g_app_launch_context_setenv.assert_not_called()
                    connect.assert_not_called()
                names = [b"LD_LIBRARY_PATH_ORIG"] if original else [b"LD_LIBRARY_PATH", b"LD_LIBRARY_PATH_ORIG"]
                self.assertEqual(gio.g_app_launch_context_unsetenv.call_args_list,
                                 [call(i, name) for i in (21, 22) for name in names])
                self.assertEqual(gio.g_object_unref.call_args_list, [call(i) for i in (21, 11, 22, 12)])

    def test_frozen_gio_context_failure_never_retries_with_bundle_libraries(self):
        gio = Mock()
        gio.g_desktop_app_info_new.return_value = 11
        gio.g_app_launch_context_new.side_effect = [None, 21]
        gio.g_app_info_launch.return_value = 0
        with patch.object(sys, "frozen", True, create=True), \
                patch.object(sys, "_MEIPASS", "/bundle", create=True), \
                patch.object(linux, "_library", return_value=gio), patch.dict(os.environ, {}, clear=True):
            launcher = linux._Launcher()
            with self.assertRaisesRegex(RuntimeError, "^launch-failed$"):
                launcher.launch("editor")
            gio.g_app_info_launch.assert_not_called()
            with self.assertRaisesRegex(RuntimeError, "^launch-failed$"):
                launcher.launch("editor")
            gio.g_app_info_launch.assert_called_once_with(11, None, 21, None)
            self.assertEqual(gio.g_object_unref.call_args_list, [call(11), call(21), call(11)])

    def test_user_search_reaches_gio_once_with_encoded_terms_and_no_input(self):
        with patch.object(sys, "path", [str(_path.parents[1]), *sys.path]):
            from cloudy_portable.engine import Engine
        gio = Mock()
        gio.g_desktop_app_info_new.return_value = 17
        with patch.object(sys, "platform", "linux"), patch.dict(os.environ, XDG_SESSION_TYPE="wayland"), \
                patch.object(linux, "_library", return_value=gio), \
                patch.object(linux, "_connect", side_effect=AssertionError("desktop access")):
            runner = Engine(linux.Desktop(), planner=Mock(spec_set=[]))
            result = runner.run("Search YouTube for Saturn V in Microsoft Edge")
            self.assertEqual((result.outcome, result.actions, result.calls, result.captures), ("sent", 1, 0, 0))
            gio.g_desktop_app_info_new.assert_called_once_with(b"microsoft-edge.desktop")
            gio.g_app_info_launch_uris.assert_called_once()
            entry, uri, _, _ = gio.g_app_info_launch_uris.call_args.args
            self.assertEqual((entry, uri.contents.data), (17, b"https://www.youtube.com/results?search_query=Saturn+V"))
            self.assertNotIn("Saturn", result.text)

    def test_open_web_rejects_unsafe_input_before_any_io(self):
        desktop = linux.Desktop()
        with patch.object(linux, "_connect") as connect, patch.object(linux, "_Launcher") as launcher:
            for browser in ("editor", "terminal", "--browser", "", [], None, "Firefox"):
                with self.assertRaisesRegex(ValueError, "^unsupported-browser$"):
                    desktop.open_web("https://example.org", browser=browser)
            for url in (None, "", [], "http://example.org", "file:///tmp/a", "https:example.org",
                        "https://", " https://example.org", "https://example.org/\n--flag",
                        "https://example.org/ --flag", "https://u:p@example.org", "https://@example.org",
                        "https://localhost", "https://127.0.0.1", "https://[::1]", "https://app.local",
                        "https://example.org:443", "https://example.org:0", "https://example.org:65536", "https://example.org:",
                        "https://[::1]suffix", "https://-bad.org", "https://ex..org", "https://ex%40ample.org",
                        "https://example.org/%0A", "https://example.org/\\abc", "https://example.org/%ZZ",
                        "https://example.org/" + "a" * 2048):
                with self.subTest(url_length=len(str(url))), self.assertRaisesRegex(ValueError, "^unsupported-url$"):
                    desktop.open_web(url, browser="browser")
            connect.assert_not_called()
            launcher.assert_not_called()

    def test_open_web_never_retries_or_substitutes_a_browser(self):
        gio = Mock()
        with patch.object(sys, "platform", "linux"), patch.dict(os.environ, XDG_SESSION_TYPE="wayland"), \
                patch.object(linux, "_library", return_value=gio):
            def open_chrome():
                linux.Desktop().open_web("https://example.org", browser="chrome")

            gio.g_desktop_app_info_new.return_value = None
            with self.assertRaisesRegex(RuntimeError, "app-unavailable"):
                open_chrome()
            self.assertEqual(gio.g_desktop_app_info_new.call_args_list,
                             [call(b"google-chrome.desktop"), call(b"com.google.Chrome.desktop")])
            gio.g_desktop_app_info_new.return_value = 42
            gio.g_app_info_supports_uris.return_value = 0
            with self.assertRaisesRegex(RuntimeError, "browser-uri-unsupported"):
                open_chrome()
            gio.g_app_info_launch_uris.assert_not_called()
            gio.g_app_info_supports_uris.return_value = 1
            gio.g_app_info_launch_uris.return_value = 0
            with self.assertRaisesRegex(RuntimeError, "^launch-failed$"):
                open_chrome()
            gio.g_app_info_launch_uris.assert_called_once()
            gio.g_app_info_get_default_for_uri_scheme.assert_not_called()
            self.assertEqual(gio.g_object_unref.call_args_list, [call(42), call(42)])

    def test_wayland_chrome_launch_never_substitutes_chromium(self):
        gio = Mock()
        gio.g_desktop_app_info_new.side_effect = lambda name: 7 if name == b"chromium.desktop" else None
        env = {"XDG_SESSION_TYPE": "wayland", "DISPLAY": ":99"}
        with patch.object(sys, "platform", "linux"), patch.dict(os.environ, env, clear=True), \
                patch.object(linux, "_connect", side_effect=AssertionError("X11 access")), \
                patch.object(linux, "_library", return_value=gio):
            with self.assertRaisesRegex(RuntimeError, "app-unavailable"):
                linux.Desktop().launch("chrome")
        self.assertEqual(gio.g_desktop_app_info_new.call_args_list,
                         [call(b"google-chrome.desktop"), call(b"com.google.Chrome.desktop")])
        gio.g_app_info_get_default_for_uri_scheme.assert_not_called()
        gio.g_app_info_launch.assert_not_called()

    def test_wayland_missing_gio_never_attempts_x11(self):
        env = {"XDG_SESSION_TYPE": "wayland", "DISPLAY": ":0"}
        with patch.object(sys, "platform", "linux"), patch.dict(os.environ, env, clear=True), \
                patch.object(ct, "CDLL", side_effect=OSError), patch.object(linux, "_X11") as x11:
            desktop = linux.Desktop()
            self.assertEqual(desktop.doctor()["launch"], "missing-libgio-2.0.so.0")
            with self.assertRaisesRegex(RuntimeError, "missing-libgio"):
                desktop.launch("editor")
            x11.assert_not_called()

    def test_library_errors_are_fixed_and_sanitized(self):
        env = {"XDG_SESSION_TYPE": "x11", "DISPLAY": ":0.0"}
        with patch.object(sys, "platform", "linux"), patch.dict(os.environ, env, clear=True), \
                patch.object(ct, "CDLL", side_effect=OSError("private sentinel")):
            self.assertEqual(set(linux.Desktop().doctor().values()), {"missing-libxcb.so.1"})

    def test_validation_happens_before_io(self):
        desktop = linux.Desktop()
        with patch.object(linux, "_connect") as connect:
            for value in ("execute", "", "Chrome", "editor --args", "../firefox", "x;z", None, []):
                for op in (desktop.launch, desktop.shortcut):
                    with self.assertRaises(ValueError):
                        op(value)
            for value in (False, -1, 32768, "3", 1.0):
                with self.assertRaises(ValueError):
                    desktop.click(1, value)
                with self.assertRaises(ValueError):
                    desktop.validate_guide_point(value, 1, identity=(), expected_bounds=())
            for identity, bounds in ((None, (0, 0, 10, 10)), (("firefox", 5, 6), None)):
                with self.assertRaises(ValueError):
                    desktop.validate_guide_point(1, 1, identity=identity, expected_bounds=bounds)
            for amount in (True, 0, -101, 101, 1.0):
                with self.assertRaises(ValueError):
                    desktop.scroll(amount)
            for value in ("", "\0", "first\nsecond", "\t", "\x1b", "x" * 4097, False):
                with self.assertRaises(ValueError):
                    desktop.type_text(value)
            for app in ("terminal", "not-an-app", None, 0):
                with self.assertRaises(ValueError):
                    desktop.type_text("a", app)
            connect.assert_not_called()


def _property(data, kind, bits):
    return struct.pack("=BBHIIII12x", 1, bits, 0, (len(data) + 3) // 4, kind, 0,
                       len(data) * 8 // bits) + data


class FakeX(linux._X11):
    """Exercise real validation, translation and event packing over synthetic replies."""
    def __init__(self):
        self.conn = 11
        self.disconnect = Mock()
        self.active_atom = 101
        self._atoms = {}
        self.root = 42
        self.size = (1920, 1080)
        self.id_mask = 0xFFFF
        self.window = 0x10003
        self.focus = 0x10005
        self.parent = self.window
        self.wm_class = b"instance\0Firefox\0"
        self.viewable = True
        self.transient_for = None
        self.override_redirect = False
        self.frame, self.control = 300, 0x10006
        self.children = {self.root: self.frame, self.frame: self.window, self.window: self.control}
        self.cursor = (70, 90)
        self.pointer_mask = 0
        self.client_size = (800, 600)
        self.calls = []
        self.send = Mock(return_value=17)
        self.check = Mock(return_value=None)
        self.error = Mock(return_value=0)
        self.free = Mock()

    def _reply(self, name, *args):
        self.calls.append((name, args))
        if name == "query_extension" and args == (5, b"RANDR"):
            return bytes(32)  # Root-only fallback unless a test supplies monitor geometry.
        if name == "intern_atom":
            return bytes(32)
        if name == "get_property":
            _, xid, atom, kind, _, _ = args
            if (xid, atom, kind) == (self.root, self.active_atom, 33):
                return _property(struct.pack("=I", self.window), 33, 32)
            if (xid, atom, kind) == (self.root, self._atoms.get("_NET_CLIENT_LIST"), 33):
                return self.client_list
            # SwitchingX can leave the old client mapped behind the new one.
            if (atom, kind) == (68, 33) and xid not in (0, 1, self.root):
                return bytes(32) if self.transient_for is None else _property(struct.pack("=I", self.transient_for), 33, 32)
            if (xid, atom, kind) == (self.window, 67, 31):
                return _property(self.wm_class, 31, 8)
        if name == "get_input_focus":
            return struct.pack("=8xI20x", self.focus)
        if name == "query_tree":
            return struct.pack("=8xII16x", self.root, self.parent)
        if name == "get_window_attributes":
            return struct.pack("=26xBB4x", 2 if self.viewable else 0, int(self.override_redirect))
        if name == "get_geometry":
            return struct.pack("=8xIhhHH12x", self.root, 5, 8, *self.client_size)
        if name == "translate_coordinates":
            src, dst, x, y = args
            if src == self.window and dst == self.root:
                return struct.pack("=xB6xIhh16x", 1, 0, -10, 20)
            if src == self.root:
                return struct.pack("=xB6xIhh16x", 1, self.children.get(dst, 0), x + 10, y - 20)
        if name == "query_pointer":
            return struct.pack("=xB14xhh4xH6x", 1, *self.cursor, self.pointer_mask)
        raise AssertionError((name, args))

    def events(self):
        result = []
        for invoke in self.send.call_args_list:
            conn, propagate, dest, mask, raw = invoke.args
            event = struct.unpack("=BBHIIIIhhhhHBx", raw)
            if (conn, propagate, dest, mask) != (self.conn, 0, event[5], 0):
                raise AssertionError("event was not directed solely to the target")
            result.append(event)
        return result


class LaunchFocusTests(unittest.TestCase):
    """Exercise the synchronous launch poll without a real clock, app or display."""

    def setUp(self):
        with patch.object(sys, "path", [str(_path.parents[1]), *sys.path]):
            from cloudy_portable import engine
        self.x = FakeX()
        self.gio = Mock()
        self.gio.g_app_info_get_default_for_uri_scheme.return_value = 11
        self.gio.g_desktop_app_info_new.return_value = 12
        self.gio.g_app_info_launch.return_value = 1
        self.clock = Mock()
        self.clock.monotonic.return_value = 0
        self.stop = Event()
        self.next_class = None

        def wait(delay):
            self.clock.monotonic.return_value += delay
            if delay and self.next_class:
                self.x.window = self.x.parent = 0x20003
                self.x.focus = 0x20005
                self.x.wm_class = self.next_class
                self.next_class = None
            return self.stop.is_set()

        keys = {"t": (28, 0), "Tab": (23, 0), "a": (38, 0)}
        for item in (patch.object(sys, "platform", "linux"),
                     patch.dict(os.environ, {"XDG_SESSION_TYPE": "x11", "DISPLAY": ":0"}, clear=True),
                     patch.object(linux, "_X11", return_value=self.x),
                     patch.object(linux, "_library", return_value=self.gio),
                     patch.object(linux, "_keyboard", return_value=nullcontext((keys, Mock()))),
                     patch.object(engine, "time", self.clock), patch.object(linux, "time", self.clock),
                     patch.object(self.stop, "wait", side_effect=wait)):
            item.start()
            self.addCleanup(item.stop)
        self.desktop = linux.Desktop()
        self.runner = engine.Engine(self.desktop, settle=0, planner=Mock(spec_set=[]))

    def test_default_browser_launch_waits_for_the_gio_handler_before_new_tab(self):
        for handler, previous, launched in (
            (b"firefox_firefox.desktop", b"Firefox\0Google-chrome\0", b"fixture\0Firefox\0"),
            (b"google-chrome.desktop", b"fixture\0Firefox\0", b"fixture\0Google-chrome-stable\0"),
            (b"chromium-browser.desktop", b"fixture\0Brave-browser\0", b"fixture\0Chromium\0"),
            (b"chromium_chromium.desktop", b"fixture\0Firefox\0", b"fixture\0Chromium-browser\0"),
        ):
            with self.subTest(handler=handler):
                self.x.window = self.x.parent = 0x10003
                self.x.focus = 0x10005
                self.x.wm_class = previous
                self.next_class = launched
                self.x.send.reset_mock()
                self.gio.reset_mock()
                self.gio.g_app_info_get_id.return_value = handler
                result = self.runner.run("Open browser then new tab", self.stop)
                self.assertEqual((result.outcome, result.actions, result.calls, result.captures), ("sent", 2, 0, 0))
                self.assertEqual([(e[0], e[1], e[5], e[11]) for e in self.x.events()],
                                 [(2, 28, 0x20005, 4), (3, 28, 0x20005, 4)])
                self.gio.g_app_info_get_default_for_uri_scheme.assert_called_once_with(b"https")
                self.gio.g_app_info_launch.assert_called_once_with(11, None, None, None)
                self.gio.g_object_unref.assert_called_once_with(11)

    def test_new_tab_on_reused_worker_follows_the_current_browser(self):
        from concurrent.futures import ThreadPoolExecutor
        self.gio.g_app_info_get_id.return_value = b"firefox.desktop"
        with ThreadPoolExecutor(max_workers=1) as worker:
            first = worker.submit(self.runner.run, "Open browser", self.stop).result()
            self.assertEqual((first.outcome, first.actions), ("sent", 1))
            self.x.send.assert_not_called()

            # Switch to Chrome before the launch guard expires. A second
            # launch would return focus to Firefox on the next poll.
            self.x.window = self.x.parent = 0x30003
            self.x.focus = 0x30005
            self.x.wm_class = b"fixture\0Google-chrome\0"
            self.next_class = b"fixture\0Firefox\0"
            second = worker.submit(self.runner.run, "New tab", self.stop).result()

        self.assertEqual((second.outcome, second.actions, second.calls, second.captures), ("sent", 1, 0, 0))
        self.assertEqual([(e[0], e[1], e[5], e[11]) for e in self.x.events()],
                         [(2, 28, 0x30005, 4), (3, 28, 0x30005, 4)])
        self.gio.g_app_info_launch.assert_called_once_with(11, None, None, None)

    def test_unconfirmed_launch_does_not_restrict_the_next_request(self):
        def stop_during_launch(*_):
            self.stop.set()
            return 1

        self.gio.g_app_info_get_id.return_value = b"google-chrome.desktop"
        for outcome in ("changed", "timeout", "stopped"):
            with self.subTest(outcome=outcome):
                self.runner.seconds = 1 if outcome == "timeout" else 180
                self.gio.g_app_info_launch.side_effect = stop_during_launch if outcome == "stopped" else None
                first = self.runner.run("Open browser", self.stop)
                self.assertEqual((first.outcome, first.actions), (outcome, 0))
                self.stop.clear()
                self.assertEqual(self.desktop.active(), "firefox")
        self.x.send.assert_not_called()

    def test_unknown_or_unfocused_default_never_redirects_to_another_browser(self):
        for handler in (None, b"unrecognized.desktop", b"google-chrome.desktop"):
            with self.subTest(handler=handler):
                self.gio.reset_mock()
                self.gio.g_app_info_get_id.return_value = handler
                result = self.runner.run("Open browser then new tab", self.stop)
                self.assertEqual((result.outcome, result.actions), ("changed", 0))
                self.gio.g_app_info_launch.assert_called_once_with(11, None, None, None)
                self.x.send.assert_not_called()

    def test_terminal_launch_can_finish_without_making_a_terminal_an_input_target(self):
        self.gio.g_app_info_get_id.return_value = b"org.gnome.Terminal.desktop"
        self.x.wm_class = b"fixture\0XTerm\0"
        self.next_class = b"gnome-terminal-server\0Gnome-terminal\0"
        result = self.runner.run("Open terminal", self.stop)
        self.assertEqual((result.outcome, result.actions, result.calls, result.captures), ("sent", 1, 0, 0))
        self.assertIsNone(self.next_class)
        self.gio.g_desktop_app_info_new.assert_called_once_with(b"org.gnome.Terminal.desktop")
        self.gio.g_app_info_launch.assert_called_once_with(12, None, None, None)
        self.assertEqual(self.desktop.active(), "")
        for op in (self.desktop.identity, self.desktop.bounds, lambda: self.desktop.shortcut("tab"),
                   lambda: self.desktop.type_text("a"), lambda: self.desktop.click(50, 50),
                   lambda: self.desktop.scroll(1), lambda: self.desktop.arrange("left", expected="editor")):
            with self.assertRaises(RuntimeError):
                op()
        self.x.send.assert_not_called()

    def test_browser_confirmation_pins_the_control_and_class_through_first_dispatch(self):
        self.gio.g_app_info_get_id.return_value = b"chromium-browser.desktop"
        self.x.wm_class = b"fixture\0Chromium\0"
        self.desktop.launch("browser")
        self.assertEqual(self.desktop.active(), "browser")
        with patch.object(self.x, "focus", self.x.focus + 1), self.assertRaises(RuntimeError):
            self.desktop.identity()

        def during_setup():
            self.x.wm_class = b"fixture\0Brave-browser\0"

        with patch.object(linux, "_keyboard", return_value=nullcontext(({"t": (28, 0)}, during_setup))):
            with self.assertRaises(RuntimeError):
                self.desktop.shortcut("new_tab", "browser")
        self.x.send.assert_not_called()
        self.x.wm_class = b"fixture\0Chromium\0"
        self.desktop.shortcut("new_tab", "browser")
        self.x.wm_class = b"fixture\0Firefox\0"
        self.assertEqual(self.desktop.active(), "firefox")

    def test_launch_poll_is_local_to_one_worker_and_expires_or_is_replaced(self):
        from concurrent.futures import ThreadPoolExecutor
        self.gio.g_app_info_get_id.return_value = b"google-chrome.desktop"
        self.desktop.launch("browser")
        self.assertEqual(self.desktop.active(), "")
        with ThreadPoolExecutor(1) as pool:
            self.assertEqual(pool.submit(self.desktop.active).result(), "firefox")
            pool.submit(self.desktop.end_request).result()
        self.assertEqual(self.desktop.active(), "")
        self.clock.monotonic.return_value += 6
        self.assertEqual(self.desktop.active(), "firefox")
        self.desktop.launch("browser")
        self.desktop.launch("firefox")
        self.assertEqual(self.desktop.active(), "firefox")

    def test_terminal_requires_focused_normal_client_even_during_launch(self):
        self.gio.g_app_info_get_id.return_value = b"org.gnome.Terminal.desktop"
        self.x.wm_class = b"fixture\0Gnome-terminal\0"
        self.desktop.launch("terminal")
        for field, value in (("focus", 1), ("transient_for", self.x.root), ("override_redirect", True),
                             ("wm_class", b"Gnome-terminal\0other\0")):
            with patch.object(self.x, field, value):
                self.assertEqual(self.desktop.active(), "")
        with self.assertRaises(RuntimeError):
            self.desktop.shortcut("tab")
        self.assertEqual(self.desktop.active(), "terminal")
        self.assertEqual(self.desktop.active(), "")
        self.x.send.assert_not_called()


class SwitchingX(FakeX):
    """Change desktop state while a viewability reply is in flight."""

    def __init__(self, field, walk, value=None):
        super().__init__()
        self.field = field
        self.walk = walk
        self.value = getattr(self, field) + 1 if value is None else value

    def _reply(self, name, *args):
        reply = super()._reply(name, *args)
        if name == "get_window_attributes" and args == (self.window,):
            self.walk -= 1
            if self.walk == 0:
                setattr(self, self.field, self.value)
        return reply


class DesktopTests(unittest.TestCase):
    def setUp(self):
        self.desktop = linux.Desktop()
        self.x = FakeX()
        self.table = {"a": (38, 0), "A": (38, 1), "Tab": (23, 0), "+": (21, 1)}
        keyboard = nullcontext((self.table, Mock()))
        for name, value in (("_display", b":0"), ("_X11", self.x), ("_keyboard", keyboard)):
            replacement = patch.object(linux, name, return_value=value)
            replacement.start()
            self.addCleanup(replacement.stop)

    def test_inventory_uses_managed_clients_and_rejects_unavailable_or_truncated_lists(self):
        with self.assertRaises(RuntimeError):
            self.desktop.window_inventory()
        self.x._atoms["_NET_CLIENT_LIST"] = 400
        clients = (self.x.window, self.x.window + 10)
        reply = _property(struct.pack("=II", *clients), 33, 32)
        self.x.client_list = reply
        self.assertEqual(self.desktop.window_inventory(), frozenset(clients))
        partial = bytearray(reply)
        struct.pack_into("=I", partial, 12, 4)  # bytes_after
        for invalid in (partial, bytes(32), _property(struct.pack("=II", *clients), 6, 32),
                        _property(struct.pack("=II", self.x.window, self.x.root), 33, 32)):
            self.x.client_list = invalid
            with self.assertRaises(RuntimeError):
                self.desktop.window_inventory()
        self.x.send.assert_not_called()

    def test_new_window_requires_a_new_managed_client_before_backspace(self):
        with patch.object(sys, "path", [str(_path.parents[1]), *sys.path]):
            from cloudy_portable.engine import Engine
        self.table.update({"n": (57, 0), "BackSpace": (22, 0)})
        self.x._atoms["_NET_CLIENT_LIST"] = 400
        self.x.wm_class = b"fixture\0gedit\0"
        source = self.x.window
        existing, fresh = source + 10, source + 20
        for destination in (existing, fresh):
            with self.subTest(destination=destination), patch.dict(os.environ, {"XDG_SESSION_TYPE": "x11"}, clear=True):
                self.x.window = self.x.focus = source
                self.x.client_list = _property(struct.pack("=II", source, existing), 33, 32)
                def switch(*args):
                    if args[-1][0] == 3:  # key release
                        self.x.window = self.x.focus = destination
                        self.x.client_list = _property(struct.pack("=III", source, existing, fresh), 33, 32)
                    return 17
                self.x.send.reset_mock()
                self.x.send.side_effect = switch
                result = Engine(self.desktop, settle=0).run("new window then press backspace")
                expected = ("changed", 1) if destination == existing else ("sent", 2)
                self.assertEqual((result.outcome, result.actions), expected)
                targets = [event[5] for event in self.x.events()]
                self.assertEqual(targets, [source, source] + ([fresh, fresh] if destination == fresh else []))

    def test_x11_launch_still_requires_session(self):
        with patch.dict(os.environ, {"XDG_SESSION_TYPE": "x11"}, clear=True), \
                patch.object(linux, "_Launcher") as launcher:
            self.assertFalse(self.desktop.launch_only())
            self.desktop.launch("browser")
            launcher.return_value.launch.assert_called_once_with("browser")
            self.x.disconnect.assert_called_once_with(self.x.conn)

    def test_doctor_reports_independent_backends(self):
        with patch.object(linux, "_Launcher", side_effect=linux._Unavailable("launch-failed")):
            status = self.desktop.doctor()
            self.assertEqual(status["launch"], "launch-failed")
            self.assertEqual(status["type_text"], "ok")
            with patch.object(linux, "_keyboard", side_effect=linux._Unavailable("keyboard-busy")):
                status = self.desktop.doctor()
                self.assertEqual(status["shortcut"], "keyboard-busy")
                self.assertEqual(status["click"], "ok")
            self.x.active_atom = 0
            self.assertEqual(self.desktop.doctor()["identity"], "no-ewmh")
        self.x.send.assert_not_called()

    def test_identity_is_immutable_and_distinguishes_window_and_focus(self):
        before = self.desktop.identity()
        self.assertIs(type(before), tuple)
        self.assertEqual(before, ("firefox", self.x.window, self.x.focus))
        self.assertEqual(self.desktop.active(), "firefox")
        self.assertEqual(self.desktop.identity(), before)
        self.x.focus += 1
        self.assertNotEqual(self.desktop.identity(), before)
        self.x.focus -= 1
        self.x.window += 1
        self.x.parent = self.x.window
        self.assertNotEqual(self.desktop.identity(), before)
        self.assertEqual(self.desktop.bounds(), (-10, 20, 800, 600))
        self.assertTrue(all(args[2] in (67, 68, 101) for op, args in self.x.calls if op == "get_property"))

    _actions = (("shortcut", ("tab",)), ("type_text", ("aa",)), ("click", (100, 40)),
                ("scroll", (3,)), ("arrange", ("left",)))

    def test_all_actions_require_the_full_supplied_identity_on_the_action_connection(self):
        self.assertIs(linux.Desktop.supports_pinned_input, True)
        app, window, focus = self.desktop.identity()
        for name, args in self._actions:
            for identity in (("chrome", window, focus), (app, window + 1, focus),
                             (app, window, focus + 1), (app, window), ()):
                x = FakeX()
                with self.subTest(action=name, identity=identity), \
                        patch.object(linux, "_X11", return_value=x) as connect, \
                        patch.object(linux, "_keyboard") as keyboard, patch.object(x, "pointer") as pointer, \
                        patch.object(linux, "_WindowManager") as manager:
                    with self.assertRaisesRegex(RuntimeError, "^target-changed$"):
                        getattr(self.desktop, name)(*args, expected="browser", identity=identity, cancel=Event())
                    connect.assert_called_once()
                    keyboard.assert_not_called()
                    pointer.assert_not_called()
                    manager.assert_not_called()
                    x.send.assert_not_called()
                    x.disconnect.assert_called_once_with(x.conn)

    def test_matching_full_identity_allows_each_action_with_generic_browser_expected(self):
        identity = self.desktop.identity()
        for name, args in self._actions:
            x = ManagedX() if name == "arrange" else FakeX()
            with self.subTest(action=name), patch.object(linux, "_X11", return_value=x):
                getattr(self.desktop, name)(*args, expected="browser", identity=identity, cancel=Event())
                self.assertEqual(x.send.call_count, {"type_text": 4, "scroll": 6, "arrange": 1}.get(name, 2))
                x.disconnect.assert_called_once_with(x.conn)

    def test_stop_before_and_during_connection_blocks_every_action(self):
        for name, args in self._actions:
            stop = Event()
            x = FakeX()

            def open_display(_):
                stop.set()
                return x

            with self.subTest(action=name), patch.object(linux, "_X11", side_effect=open_display) as connect:
                for _ in range(2):  # The second call starts already cancelled.
                    with self.assertRaises(InterruptedError):
                        getattr(self.desktop, name)(*args, expected="browser", cancel=stop)
                connect.assert_called_once()
                self.assertEqual(x.calls, [])
                x.send.assert_not_called()
                x.disconnect.assert_called_once_with(x.conn)

    def test_stop_in_final_native_verification_blocks_each_first_dispatch(self):
        verify = linux._verify
        identity = self.desktop.identity()
        for name, args in self._actions:
            x = ManagedX() if name == "arrange" else FakeX()
            stop = Event()

            def stop_after_check(*args, **kwargs):
                verify(*args, **kwargs)
                stop.set()

            with self.subTest(action=name), patch.object(linux, "_X11", return_value=x), \
                    patch.object(linux, "_verify", side_effect=stop_after_check):
                with self.assertRaises(InterruptedError):
                    getattr(self.desktop, name)(*args, expected="browser", identity=identity, cancel=stop)
                x.send.assert_not_called()
                x.disconnect.assert_called_once_with(x.conn)

    def test_cancelled_press_still_releases_once_and_stops_remaining_notches(self):
        identity = self.desktop.identity()
        for name, args, kind, code in (("shortcut", ("tab",), 2, 23), ("click", (100, 40), 4, 1),
                                       ("scroll", (-3,), 4, 5)):
            x = FakeX()
            stop = Event()

            def stop_on_press(*args):
                if args[-1][0] == kind:
                    stop.set()
                    x.focus += 1
                return 17

            x.send.side_effect = stop_on_press
            with self.subTest(action=name), patch.object(linux, "_X11", return_value=x):
                with self.assertRaises(InterruptedError):
                    getattr(self.desktop, name)(*args, expected="browser", identity=identity, cancel=stop)
                destination = identity[2] if kind == 2 else x.control
                self.assertEqual([(e[0], e[1], e[5]) for e in x.events()],
                                 [(kind, code, destination), (kind + 1, code, destination)])
                x.disconnect.assert_called_once_with(x.conn)

    def test_controller_evidence_requires_own_pid_and_focused_window(self):
        self.x.wm_class = b"fixture\0Cloudy\0"
        self.x._atoms["_NET_WM_PID"] = 501
        original = self.x._property

        def read(window, atom, kind, bits, **kwargs):
            if atom == 501:
                self.assertEqual((window, kind, bits), (self.x.window, 6, 32))
                return struct.pack("=I", 91)
            return original(window, atom, kind, bits, **kwargs)

        with patch.object(self.x, "_property", side_effect=read):
            with patch.object(os, "getpid", return_value=92):
                self.assertFalse(self.x.controller_active())
            with patch.object(os, "getpid", return_value=91):
                self.assertTrue(self.x.controller_active())
                self.assertEqual(self.desktop.active(), "")
                self.x.focus = self.x.root
                with self.assertRaisesRegex(RuntimeError, "focus-mismatch"):
                    self.x.controller_active()
        self.x.send.assert_not_called()

    def test_exact_xfce_editor_alias_without_instance_or_title_guessing(self):
        self.x.wm_class = b"instance\0Org.Xfce.Mousepad\0"
        self.assertEqual(self.desktop.active(), "editor")
        self.x.wm_class = b"Org.Xfce.Mousepad\0Org.Xfce.Mousepad-dialog\0"
        self.assertEqual(self.desktop.active(), "")

    def test_dialog_or_hidden_client_is_not_an_input_target(self):
        for field, value in (("transient_for", self.x.root), ("override_redirect", True),
                             ("props", {211: [213, 212]}), ("props", {211: [999]}),
                             ("props", {201: [205]}), ("props", {201: [206]}), ("props", {201: [214]})):
            x = ManagedX()
            if field == "props":
                x.props.update(value)
            else:
                setattr(x, field, value)
            with self.subTest(field=field, value=value), patch.object(linux, "_X11", return_value=x):
                self.assertEqual(self.desktop.active(), "")
                for op in (self.desktop.identity, self.desktop.bounds,
                           lambda: self.desktop.shortcut("tab", "firefox"),
                           lambda: self.desktop.click(200, 200, "browser"),
                           lambda: self.desktop.type_text("a", "browser"),
                           lambda: self.desktop.arrange("left", expected="browser")):
                    with self.assertRaisesRegex(RuntimeError, "unsupported-window-state"):
                        op()
                x.send.assert_not_called()

    def test_repeated_text_stops_when_same_client_becomes_modal(self):
        x = ManagedX()
        # An absent atom can be interned by the client during the action.
        x.props[201] = [202]
        x.atoms["_NET_WM_STATE_MODAL"] = 0

        def modal(*_):
            x.atoms["_NET_WM_STATE_MODAL"] = 214
            x.props[201] = [214]

        x.send.side_effect = modal
        with patch.object(linux, "_X11", return_value=x), self.assertRaisesRegex(
                RuntimeError, "unsupported-window-state"):
            self.desktop.type_text("aaa", "firefox")
        self.assertEqual([event[0] for event in x.events()], [2, 3])

    def test_unstable_foreground_is_not_reported(self):
        for field in ("focus", "window"):
            for read, walk in ((self.desktop.active, 1), (self.desktop.identity, 1),
                               (self.desktop.bounds, 2)):
                x = SwitchingX(field, walk)
                with self.subTest(field=field, read=read.__name__), patch.object(linux, "_X11", return_value=x):
                    if read == self.desktop.active:
                        self.assertEqual(read(), "")
                    else:
                        with self.assertRaisesRegex(RuntimeError, "^target-changed$"):
                            read()
                    x.send.assert_not_called()
                    x.disconnect.assert_called_once_with(x.conn)

    def test_switch_during_final_validation_stops_before_the_pair(self):
        for field in ("focus", "window"):
            for action, args, completed in (
                ("shortcut", ("tab", "firefox"), 0),
                ("click", (70, 90, "browser"), 0),
                ("type_text", ("aa", "browser"), 1),
                ("scroll", (2, "firefox"), 1),
            ):
                # Initial pin, then one validation per pair. On the final walk
                # the old ancestor is still viewable after the focus switch.
                x = SwitchingX(field, 2 + completed)
                with self.subTest(field=field, action=action), patch.object(linux, "_X11", return_value=x):
                    with self.assertRaisesRegex(RuntimeError, "^target-changed$"):
                        getattr(self.desktop, action)(*args)
                    self.assertEqual(len(x.events()), completed * 2)
                    x.disconnect.assert_called_once_with(x.conn)

    def test_unknown_or_ambiguous_targets_fail_closed_even_without_expected(self):
        for field, invalid in (
            ("wm_class", b"Firefox\0xterm\0"), ("wm_class", b"i\0FakeFirefox\0"),
            ("wm_class", b"i\0Firefox"), ("wm_class", b"i\0Firefox\0extra\0"),
            ("wm_class", b"i\0Gnome-terminal\0"), ("focus", 1), ("focus", 0),
            ("focus", 0x20001), ("parent", self.x.root), ("viewable", False), ("window", 0),
        ):
            with self.subTest(field=field, invalid=invalid), patch.object(self.x, field, invalid):
                self.assertEqual(self.desktop.active(), "")
                for op in (self.desktop.identity, self.desktop.bounds, lambda: self.desktop.type_text("a")):
                    with self.assertRaises(RuntimeError):
                        op()
        self.x.send.assert_not_called()

    def test_expected_is_enforced_for_all_inputs(self):
        for action in (lambda: self.desktop.shortcut("enter", "chrome"),
                       lambda: self.desktop.type_text("a", "editor"),
                       lambda: self.desktop.click(40, 50, "edge"),
                       lambda: self.desktop.scroll(1, "notes")):
            with self.assertRaisesRegex(RuntimeError, "wrong-app"):
                action()
        self.x.send.assert_not_called()
        self.desktop.type_text("aA", "browser")
        self.assertEqual([(e[0], e[1], e[5], e[11]) for e in self.x.events()],
                         [(kind, 38, self.x.focus, mod) for mod in (0, 1) for kind in (2, 3)])

    def test_shortcuts_are_fixed_and_shift_is_preserved(self):
        self.desktop.shortcut("previous_tab", "firefox")
        self.desktop.shortcut("zoom_in")
        self.assertEqual([(e[1], e[11]) for e in self.x.events()[::2]], [(23, 5), (21, 5)])

    def test_chromium_keeps_generic_tabs_but_rejects_named_chrome_input(self):
        self.table.update({"t": (28, 0), "w": (25, 0)})
        for wm_class in (b"Chromium", b"chromium-browser", b"org.chromium.Chromium"):
            with self.subTest(wm_class=wm_class):
                self.x.wm_class = b"google-chrome\0" + wm_class + b"\0"
                self.x.send.reset_mock()
                self.assertEqual(self.desktop.active(), "browser")
                self.assertEqual(self.desktop.identity(), ("browser", self.x.window, self.x.focus))
                for action in ("new_tab", "close_tab"):
                    with self.assertRaisesRegex(RuntimeError, "wrong-app"):
                        self.desktop.shortcut(action, "chrome")
                self.x.send.assert_not_called()
                self.desktop.shortcut("new_tab", "browser")
                self.assertEqual([(e[0], e[1], e[5], e[11]) for e in self.x.events()],
                                 [(2, 28, self.x.focus, 4), (3, 28, self.x.focus, 4)])

    def test_chrome_tab_commands_cannot_act_on_foreground_chromium(self):
        with patch.object(sys, "path", [str(_path.parents[1]), *sys.path]):
            from cloudy_portable.engine import Engine
        self.table.update({"t": (28, 0), "w": (25, 0)})
        self.x.wm_class = b"fixture\0Chromium\0"
        gio = Mock()
        gio.g_desktop_app_info_new.side_effect = lambda name: 7 if name == b"chromium.desktop" else None
        runner = Engine(self.desktop, planner=Mock(spec_set=[]))
        with patch.dict(os.environ, {"XDG_SESSION_TYPE": "x11"}, clear=True), \
                patch.object(linux, "_library", return_value=gio):
            for goal in ("Close this tab in Chrome", "Open a new tab in Google Chrome", "Open Chrome"):
                with self.subTest(goal=goal):
                    result = runner.run(goal)
                    self.assertIn(result.outcome, ("changed", "failed"))
                    self.assertEqual((result.actions, result.captures, result.calls), (0, 0, 0))
                    self.x.send.assert_not_called()
                    gio.g_app_info_launch.assert_not_called()
            gio.g_app_info_get_default_for_uri_scheme.assert_not_called()

            # A successful launch can leave Chromium in front for a while.
            # Advance focus only at the engine's first wait, without sleeping.
            def wait(delay):
                if delay:
                    gio.g_app_info_launch.assert_called_once_with(11, None, None, None)
                    self.x.send.assert_not_called()
                    self.assertEqual(self.x.focus, 0x10005)
                    self.x.window = self.x.parent = 0x20003
                    self.x.focus = 0x20005
                    self.x.wm_class = b"fixture\0Google-chrome\0"
                return False

            stop = Mock(spec_set=["wait", "is_set"])
            stop.is_set.return_value = False
            stop.wait.side_effect = wait
            gio.g_desktop_app_info_new.side_effect = [None, 11]
            gio.g_app_info_launch.return_value = 1
            result = runner.run("Open a new tab in Google Chrome", stop)
            self.assertEqual((result.outcome, result.actions, result.captures, result.calls), ("sent", 1, 0, 0))
            gio.g_app_info_launch.assert_called_once_with(11, None, None, None)
            gio.g_object_unref.assert_called_once_with(11)
            self.assertEqual([(e[0], e[1], e[5], e[11]) for e in self.x.events()],
                             [(2, 28, 0x20005, 4), (3, 28, 0x20005, 4)])

    def test_chrome_switch_to_chromium_during_keyboard_setup_blocks_first_pair(self):
        self.x.wm_class = b"fixture\0Google-chrome-stable\0"

        def switch():
            self.x.wm_class = b"fixture\0Chromium\0"

        with patch.object(linux, "_keyboard", return_value=nullcontext(({"t": (28, 0)}, switch))):
            with self.assertRaisesRegex(RuntimeError, "wrong-app"):
                self.desktop.shortcut("new_tab", "chrome")
        self.x.send.assert_not_called()

    def test_reopen_tab_and_reload_are_directed_browser_shortcuts(self):
        self.table.update({"r": (27, 0), "t": (28, 0)})
        self.desktop.shortcut("reload", "browser")
        self.desktop.shortcut("reopen_tab", "firefox")
        self.assertEqual([(e[0], e[1], e[11]) for e in self.x.events()],
                         [(2, 27, 4), (3, 27, 4), (2, 28, 5), (3, 28, 5)])
        self.x.wm_class = b"i\0gedit\0"
        for action in ("reload", "reopen_tab", "new_tab", "back"):
            for expected in ("editor", ""):
                with self.assertRaisesRegex(RuntimeError, "wrong-app"):
                    self.desktop.shortcut(action, expected)
        self.assertEqual(len(self.x.events()), 4)

    def test_typing_cancel_opt_in_and_stop_before_connection(self):
        self.assertIs(linux.Desktop.supports_typing_cancel, True)
        stop = Event()
        stop.set()
        with patch.object(linux, "_connect", side_effect=AssertionError("opened display")), \
                self.assertRaises(InterruptedError) as raised:
            self.desktop.type_text("aaa", cancel=stop)
        self.assertEqual(raised.exception.args, ())
        self.x.send.assert_not_called()

    def test_typing_cancel_during_final_focus_check_prevents_first_input(self):
        stop = Event()
        verify = linux._verify

        def stop_after_check(x, pinned):
            verify(x, pinned)
            stop.set()

        with patch.object(linux, "_verify", side_effect=stop_after_check), \
                self.assertRaises(InterruptedError) as raised:
            self.desktop.type_text("Aaa", "firefox", cancel=stop)
        self.assertEqual(raised.exception.args, ())
        self.x.send.assert_not_called()
        self.x.disconnect.assert_called_once_with(self.x.conn)

    def test_stop_after_first_pair_skips_remaining_text(self):
        stop = Event()
        original = self.x.focus

        def stop_on_press(*args):
            if args[-1][0] == 2:
                stop.set()
                self.x.focus = self.x.window
            return 17

        self.x.send.side_effect = stop_on_press
        with self.assertRaises(InterruptedError) as raised:
            self.desktop.type_text("Aaa", "firefox", cancel=stop)
        self.assertEqual(raised.exception.args, ())
        self.assertEqual([(e[0], e[1], e[5], e[11]) for e in self.x.events()],
                         [(2, 38, original, 1), (3, 38, original, 1)])
        self.x.disconnect.assert_called_once_with(self.x.conn)

    def test_typing_cancel_deadline_between_pairs_and_at_last_release(self):
        # The engine's budget exposes expiry through is_set(). Advance the
        # fake clock at KeyRelease without real sleeps or a worker thread.
        for deadline in (1, 2):
            with self.subTest(deadline=deadline):
                self.x.send.reset_mock()
                now = 0
                budget = Mock(spec_set=["is_set"])
                budget.is_set.side_effect = lambda: now >= deadline

                def advance(*args):
                    nonlocal now
                    if args[-1][0] == 3:
                        now += 1
                    return 17

                self.x.send.side_effect = advance
                with self.assertRaises(InterruptedError) as raised:
                    self.desktop.type_text("aa", "browser", cancel=budget)
                self.assertEqual(raised.exception.args, ())
                self.assertEqual([e[0] for e in self.x.events()], [2, 3] * deadline)

    def test_typing_cancel_at_disconnect_prevents_success_without_retry(self):
        stop = Event()
        self.x.disconnect.side_effect = lambda _: stop.set()
        with self.assertRaises(InterruptedError) as raised:
            self.desktop.type_text("a", cancel=stop)
        self.assertEqual(raised.exception.args, ())
        self.assertEqual([e[0] for e in self.x.events()], [2, 3])
        self.x.disconnect.assert_called_once_with(self.x.conn)

    def test_typing_cancel_preserves_preflight_and_same_app_focus_errors(self):
        stop = Event()
        with self.assertRaisesRegex(RuntimeError, "^unmapped-key$"):
            self.desktop.type_text("a☃", "firefox", cancel=stop)
        with self.assertRaisesRegex(RuntimeError, "^wrong-app$"):
            self.desktop.type_text("a", "editor", cancel=stop)
        self.x.send.assert_not_called()

        # A mapped non-BMP character still consumes one X11 pair. Focus
        # changing within Firefox must not redirect the second character.
        self.table["🪂"] = (60, 0)
        self.x.send.side_effect = lambda *_: setattr(self.x, "focus", self.x.window)
        with self.assertRaisesRegex(RuntimeError, "^target-changed$"):
            self.desktop.type_text("🪂a", "firefox", cancel=stop)
        self.assertEqual([(e[0], e[1], e[5]) for e in self.x.events()],
                         [(2, 60, 0x10005), (3, 60, 0x10005)])
        self.assertFalse(stop.is_set())

    def test_entire_text_preflight_and_stop_on_focus_change(self):
        with self.assertRaisesRegex(RuntimeError, "unmapped-key"):
            self.desktop.type_text("a☃")
        self.x.send.assert_not_called()
        self.x.send.side_effect = lambda *_: setattr(self.x, "focus", self.x.window)
        with self.assertRaisesRegex(RuntimeError, "target-changed"):
            self.desktop.type_text("aa", "firefox")
        self.assertEqual([event[5] for event in self.x.events()], [0x10005, 0x10005])
        self.assertEqual(self.x.disconnect.call_count, 2)

    def test_click_translates_and_scroll_uses_pointer_in_both_directions(self):
        self.x.pointer_mask = 2 | 16 | (3 << 13)  # Locks and XKB group bits are harmless.
        self.desktop.click(100, 40, "browser")
        self.desktop.scroll(2, "firefox")
        self.desktop.scroll(-1)
        events = self.x.events()
        self.assertEqual(events[0][5:11], (self.x.control, 0, 100, 40, 110, 20))
        self.assertEqual(events[2][7:11], (70, 90, 80, 70))
        self.assertEqual([(e[0], e[1], e[11]) for e in events],
                         [(4, 1, 0), (5, 1, 256), (4, 4, 0), (5, 4, 2048),
                          (4, 4, 0), (5, 4, 2048), (4, 5, 0), (5, 5, 4096)])

    def test_visual_bounds_must_match_even_when_the_original_point_still_overlaps(self):
        identity, frame = self.desktop.identity(), self.desktop.bounds()
        for action, args in ((self.desktop.click, (100, 40)), (self.desktop.scroll, (-1,))):
            for changed in ((30, 20, 800, 600), (-10, 20, 740, 580)):
                with self.subTest(action=action.__name__, changed=changed), \
                        patch.object(self.x, "bounds", return_value=changed):
                    with self.assertRaisesRegex(RuntimeError, "^target-changed$"):
                        action(*args, expected="browser", identity=identity, expected_bounds=frame)
        self.x.send.assert_not_called()
        self.assertIs(self.desktop.supports_pinned_bounds, True)
        self.desktop.click(100, 40, "browser", identity=identity, expected_bounds=frame)
        self.desktop.scroll(-1, "browser", identity=identity, expected_bounds=frame)
        self.assertEqual([(e[0], e[1]) for e in self.x.events()], [(4, 1), (5, 1), (4, 5), (5, 5)])

    def test_visual_bounds_rechecked_after_the_last_pointer_read_on_every_notch(self):
        for action, args, completed in (("click", (100, 40), 0), ("scroll", (3,), 0), ("scroll", (3,), 1)):
            x = FakeX()
            frame = x.bounds(x.window)
            pointer = x.pointer

            def delayed_pointer():
                point = pointer()
                if x.pointer.call_count == 2 + completed:
                    x.client_size = (790, 600)
                return point

            x.pointer = Mock(side_effect=delayed_pointer)
            with self.subTest(action=action, completed=completed), patch.object(linux, "_X11", return_value=x):
                with self.assertRaisesRegex(RuntimeError, "^target-changed$"):
                    getattr(self.desktop, action)(*args, expected="browser", expected_bounds=frame)
                self.assertEqual([e[0] for e in x.events()], [4, 5] * completed)

    def test_final_visual_bounds_read_cannot_hide_a_focus_change_or_stop(self):
        for stopping in (False, True):
            x, stop = FakeX(), Event()
            frame = x.bounds(x.window)

            def bounds(window):
                if x.bounds.call_count == 3:  # initial hit, refreshed hit, final frame
                    if stopping:
                        stop.set()
                    else:
                        x.focus += 1
                return frame

            x.bounds = Mock(side_effect=bounds)
            with self.subTest(stopping=stopping), patch.object(linux, "_X11", return_value=x):
                with self.assertRaises(InterruptedError if stopping else RuntimeError):
                    self.desktop.click(100, 40, "browser", expected_bounds=frame, cancel=stop)
                x.send.assert_not_called()

    def test_held_buttons_and_modifiers_block_click_and_scroll(self):
        for mask in (1 << 8, 1 << 9, 1 << 10, 1 << 11, 1 << 12, 1, 4, 8, 32, 64, 128):
            self.x.pointer_mask = mask
            for action, args in (("click", (100, 40)), ("scroll", (-1,))):
                with self.subTest(action=action, mask=mask), self.assertRaisesRegex(
                        RuntimeError, "^pointer-busy$"):
                    getattr(self.desktop, action)(*args)
        self.x.send.assert_not_called()

    def test_click_rechecks_child_and_bounds_after_focus_walk(self):
        # The client and keyboard focus stay the same through every change.
        for field, value, reason in (
            ("children", {**self.x.children, self.x.window: self.x.control + 1}, "target-changed"),
            ("children", {**self.x.children, self.x.root: 0x40001}, "obscured-window"),
            ("client_size", (600, 600), "target-changed"),
            ("cursor", (71, 90), "pointer-moved"),
        ):
            x = SwitchingX(field, 2, value)
            with self.subTest(field=field, value=value), patch.object(linux, "_X11", return_value=x):
                with self.assertRaisesRegex(RuntimeError, f"^{reason}$"):
                    self.desktop.click(100, 40, "firefox")
                x.send.assert_not_called()

    def test_scroll_stops_on_takeover_during_next_focus_check(self):
        for field, value, reason in (("cursor", (71, 90), "pointer-moved"),
                                     ("pointer_mask", 1 << 8, "pointer-busy")):
            x = SwitchingX(field, 3, value)
            with self.subTest(field=field), patch.object(linux, "_X11", return_value=x):
                with self.assertRaisesRegex(RuntimeError, f"^{reason}$"):
                    self.desktop.scroll(3, "firefox")
                self.assertEqual([(e[0], e[1], e[5]) for e in x.events()],
                                 [(4, 4, x.control), (5, 4, x.control)])

    def test_late_pointer_read_cannot_hide_a_changed_client_or_focus(self):
        for field, value, reason in (("focus", self.x.focus + 1, "target-changed"),
                                     ("wm_class", b"i\0Chromium\0", "target-changed"),
                                     ("transient_for", 123, "unsupported-window-state")):
            x = FakeX()
            pointer = x.pointer

            def delayed():
                pos = pointer()
                if x.pointer.call_count == 2:
                    setattr(x, field, value)
                return pos

            x.pointer = Mock(side_effect=delayed)
            with self.subTest(field=field), patch.object(linux, "_X11", return_value=x):
                with self.assertRaisesRegex(RuntimeError, f"^{reason}$"):
                    self.desktop.click(100, 40, "browser")
                x.send.assert_not_called()

    def test_act_and_guide_reject_a_gap_inside_the_root_and_client(self):
        self.x.size = (3200, 1080)
        self.x.client_size = (2660, 800)
        self.x.monitors = Mock(return_value=[((0, 0, 1920, 1080), True), ((1920, 360, 1280, 720), False)])
        captured = dict(identity=self.desktop.identity(), expected_bounds=self.desktop.bounds())
        for point in ((1984, 100), (1920, 359)):
            self.x.cursor = point
            for action, args in ((self.desktop.click, point), (self.desktop.scroll, (-1,)),
                                 (self.desktop.validate_guide_point, point)):
                with self.subTest(point=point, action=action.__name__), self.assertRaisesRegex(
                        RuntimeError, "^outside-screen$"):
                    action(*args, **captured)
        self.x.send.assert_not_called()
        for point in ((1919, 359), (1920, 360)):
            self.desktop.validate_guide_point(*point, **captured)
            self.desktop.click(*point, **captured)
        self.assertEqual([e[7:9] for e in self.x.events()], [(1919, 359)] * 2 + [(1920, 360)] * 2)

    def test_monitor_coverage_is_rechecked_before_dispatch(self):
        visible = [((0, 0, 1920, 1080), True)]
        moved = [((500, 0, 1420, 1080), True)]
        self.x.monitors = Mock(side_effect=[visible, visible, moved])
        with self.assertRaisesRegex(RuntimeError, "^outside-screen$"):
            self.desktop.scroll(2)
        self.assertEqual([e[0] for e in self.x.events()], [4, 5])

    def test_guide_refresh_checks_the_open_ring_center_without_pointer_or_input(self):
        with patch.object(sys, "path", [str(_path.parents[1]), *sys.path]):
            from cloudy_portable import linux_marker
        captured = dict(identity=self.desktop.identity(), expected_bounds=self.desktop.bounds())
        self.x.pointer_mask = 1 << 8  # A held button must not affect a read-only check.
        launch = linux._Launch("browser", frozenset({b"firefox"}), float("inf"))
        self.desktop._worker.launch = launch
        point = (390, 320)
        self.desktop.validate_guide_point(*point, **captured)
        # Model the outline's SHAPE bounding region on the root. The color
        # stroke is a child of the outline and cannot fill the center.
        radius = linux_marker._RADIUS
        spans = linux_marker._ring(17, radius)
        translate = self.x._translate

        def with_ring(src, dst, x, y):
            u, v = x - point[0] + radius, y - point[1] + radius
            if src == dst == self.x.root and any(r.y == v and r.x <= u < r.x + r.width for r in spans):
                return 0x40001, x, y
            return translate(src, dst, x, y)

        with patch.object(self.x, "_translate", side_effect=with_ring):
            self.desktop.validate_guide_point(*point, **captured)
            with self.assertRaisesRegex(RuntimeError, "^obscured-window$"):
                self.desktop.validate_guide_point(point[0] + 22, point[1], **captured)
        for parent in (self.x.root, self.x.window):
            with patch.dict(self.x.children, {parent: 0x40001}), self.assertRaisesRegex(
                    RuntimeError, "^obscured-window$"):
                self.desktop.validate_guide_point(*point, **captured)
        self.assertIs(self.desktop._worker.launch, launch)
        self.assertFalse(any(name == "query_pointer" for name, _ in self.x.calls))
        self.x.send.assert_not_called()

    def test_guide_point_rejects_stale_frames_and_mid_check_changes(self):
        captured = dict(identity=self.desktop.identity(), expected_bounds=self.desktop.bounds())
        for field, value in (("focus", self.x.focus + 1), ("wm_class", b"fixture\0Google-chrome\0"),
                             ("client_size", (790, 600)), ("children", {self.x.root: 0x40001})):
            for walk in (0, 1, 2):
                x = SwitchingX(field, walk, value)
                if not walk:
                    setattr(x, field, value)
                with self.subTest(field=field, walk=walk), patch.object(linux, "_X11", return_value=x), \
                        self.assertRaises(RuntimeError):
                    self.desktop.validate_guide_point(100, 40, **captured)
                x.send.assert_not_called()
                x.disconnect.assert_called_once_with(x.conn)

    def test_off_window_covered_or_foreign_child(self):
        for pos in ((790, 40), (40, 620), (50, 19)):
            with self.assertRaisesRegex(RuntimeError, "outside-window"):
                self.desktop.click(*pos)
        for parent in (self.x.root, self.x.window):
            with patch.dict(self.x.children, {parent: 0x40001}):
                with self.assertRaisesRegex(RuntimeError, "obscured-window"):
                    self.desktop.click(40, 40)
        self.x.cursor = (1200, 800)
        with self.assertRaises(RuntimeError):
            self.desktop.scroll(1)
        self.x.send.assert_not_called()

    def test_no_retarget_during_scroll_or_after_protocol_error(self):
        self.x.send.side_effect = lambda *_: setattr(self.x, "cursor", (71, 91))
        with self.assertRaisesRegex(RuntimeError, "pointer-moved"):
            self.desktop.scroll(2)
        self.assertEqual(len(self.x.events()), 2)
        self.x.check.return_value = 55
        with self.assertRaisesRegex(RuntimeError, "event-failed"):
            self.desktop.type_text("aa")
        self.x.free.assert_called_once_with(55)
        self.assertEqual(len(self.x.events()), 3)


class ManagedX(FakeX):
    """Minimal asynchronous WM protocol simulated over the existing X fixture."""

    def __init__(self):
        super().__init__()
        names = ("SUPPORTED", "WM_STATE", "WM_STATE_MAXIMIZED_HORZ", "WM_STATE_MAXIMIZED_VERT",
                 "WM_STATE_FULLSCREEN", "WM_STATE_HIDDEN", "WM_STATE_SHADED", "CURRENT_DESKTOP",
                 "WORKAREA", "FRAME_EXTENTS", "MOVERESIZE_WINDOW", "WM_WINDOW_TYPE",
                 "WM_WINDOW_TYPE_NORMAL", "WM_WINDOW_TYPE_DIALOG", "WM_STATE_MODAL")
        self.atoms = {"_NET_" + key: i for i, key in enumerate(names, 200)}
        self.props = {200: list(self.atoms.values()), 201: [], 207: [1],
                      208: [0, 0, 1920, 1080, 0, 30, 1920, 1050], 209: [3, 4, 22, 3], 211: [212]}
        self.rect = (140, 110, 500, 400)
        self.rows = [((901, 0, 1019, 1080), True), ((0, 0, 901, 1080), False)]
        self.send.side_effect = self.accept

    def _reply(self, name, *args):
        if name == "get_geometry" and args == (self.root,):
            return struct.pack("=8xI4xHH12x", self.root, *self.size)
        if name == "intern_atom":
            assert args[0] == 1
            return struct.pack("=8xI20x", self.atoms[args[2].decode()])
        if name == "get_property" and args[2] in self.props:
            _, xid, atom, kind, _, _ = args
            assert xid == (self.window if atom in (201, 209, 211) else self.root)
            assert kind == (4 if atom in (200, 201, 211) else 6)
            values = self.props[atom]
            if not values:
                return bytes(32)
            return _property(struct.pack("=" + "I" * len(values), *values), kind, 32)
        return super()._reply(name, *args)

    def monitors(self):
        return self.rows

    def bounds(self, window):
        assert window == self.window
        return self.rect

    def accept(self, conn, propagate, destination, mask, data):
        assert (conn, propagate, destination, mask) == (self.conn, 0, self.root, 0x180000)
        kind, fmt, seq, window, atom, *fields = struct.unpack("=BBHII5I", data)
        assert (kind, fmt, seq, window) == (33, 32, 0, self.window)
        if atom == 201:
            assert fields[1:] == [202, 203, 1, 0] and fields[0] in (0, 1)
            self.props[201] = [202, 203] if fields[0] else []
        else:
            assert atom == 210 and fields[0] == 0x1F01
            _, x, y, width, height = fields
            left, _, top, _ = self.props[209]
            self.rect = (x + left, y + top, width, height)
        return 17


class ArrangeTests(unittest.TestCase):
    def setUp(self):
        self.x = ManagedX()
        self.desktop = linux.Desktop()
        for item in (patch.object(linux, "_display", return_value=b":0"),
                     patch.object(linux, "_X11", return_value=self.x),
                     patch.object(ManagedX, "pair", side_effect=AssertionError("input"))):
            item.start()
            self.addCleanup(item.stop)

    def arrange(self, layout):
        self.desktop.arrange(layout, expected="browser")

    def test_hosted_single_screen_split_includes_openbox_frame(self):
        # The workflow starts one 1280x900 Xvfb screen without a panel.
        # Exercise both RandR's automatic monitor and the root-only fallback.
        self.x.size = (1280, 900)
        self.x.props.update({207: [0], 208: [0, 0, 1280, 900] * 4, 209: [1, 1, 20, 5]})
        for monitors in ([((0, 0, 1280, 900), False)], []):
            with self.subTest(monitors=monitors):
                self.x.rows = monitors
                self.x.rect = (470, 405, 340, 90)
                self.arrange("left")
                self.assertEqual(self.x.rect, (1, 20, 638, 875))
                self.arrange("right")
                self.assertEqual(self.x.rect, (641, 20, 638, 875))

    def test_already_placed_window_moving_during_monitor_query_is_not_success(self):
        self.x.rect = (3, 52, 443, 1025)

        def moved():
            self.x.rect = (10, 52, 443, 1025)
            return self.x.rows

        with patch.object(self.x, "monitors", side_effect=moved), self.assertRaisesRegex(
                RuntimeError, "arrange-unverified"):
            self.arrange("left")
        self.x.send.assert_not_called()

    def test_client_size_alone_cannot_verify_changed_frame(self):
        def redecorate(*args):
            self.x.accept(*args)
            self.x.props[209] = [3, 4, 22, 7]
            return 17

        self.x.send.side_effect = redecorate
        with patch.object(linux.time, "monotonic", side_effect=[0, 2]), self.assertRaisesRegex(
                RuntimeError, "arrange-unverified"):
            self.arrange("left")
        self.x.send.assert_called_once()

    def test_split_odd_width_accounts_for_panel_and_decoration(self):
        self.arrange("left")
        self.assertEqual(self.x.rect, (3, 52, 443, 1025))
        self.arrange("right")
        self.assertEqual(self.x.rect, (453, 52, 444, 1025))
        self.assertEqual(self.x.send.call_count, 2)

    def test_maximize_restore_idempotent_and_center_from_maximized(self):
        self.arrange("maximize")
        self.arrange("maximize")
        self.assertEqual(self.x.props[201], [202, 203])
        self.arrange("restore")
        self.arrange("restore")
        self.assertEqual(self.x.props[201], [])
        self.assertEqual(self.x.send.call_count, 2)
        self.arrange("maximize")
        self.arrange("center")
        self.assertEqual(self.x.props[201], [])
        self.assertEqual(self.x.rect, (200, 364, 500, 400))

    def test_display_order_primary_and_wrap(self):
        self.x.rows = [((1200, 0, 720, 1080), True), ((0, 0, 600, 1080), False),
                       ((600, 0, 600, 1080), False)]
        self.arrange("next_display")
        self.assertEqual(self.x.rect[0], 649)
        self.arrange("previous_display")
        self.assertEqual(self.x.rect[0], 49)
        self.arrange("previous_display")
        self.assertEqual(self.x.rect[0], 1309)
        self.arrange("next_display")
        self.assertEqual(self.x.rect[0], 49)
        self.arrange("main_display")
        self.arrange("main_display")
        self.assertEqual(self.x.rect[0], 1309)
        self.assertEqual(self.x.send.call_count, 5)

    def test_other_display_round_trip_ignores_randr_order_and_primary(self):
        def reorder():
            self.x.rows.reverse()
            return self.x.rows

        with patch.object(self.x, "monitors", side_effect=reorder):
            self.arrange("other_display")
            self.assertEqual(self.x.rect, (1160, 364, 500, 400))
            self.arrange("other_display")
            self.assertEqual(self.x.rect, (200, 364, 500, 400))
        self.assertEqual(self.x.send.call_count, 2)

    def test_overlapping_destination_is_rejected_before_restore_or_move(self):
        # The client starts entirely on one output, but the proposed target
        # is inside that output. Moving first would make the client ambiguous.
        source = ((0, 0, 1920, 1080), False)
        destination = ((960, 0, 960, 1080), True)
        for layout in ("other_display", "main_display", "next_display", "previous_display"):
            x = ManagedX()
            x.rows = [destination, source]
            x.props[201] = [202, 203]
            before = x.rect
            with self.subTest(layout=layout), patch.object(linux, "_X11", return_value=x):
                with self.assertRaisesRegex(RuntimeError, "ambiguous-display"):
                    self.arrange(layout)
                x.send.assert_not_called()
                self.assertEqual(x.rect, before)
                self.assertEqual(x.props[201], [202, 203])

    def test_mirrored_destination_on_two_other_outputs_never_receives_a_move(self):
        mirror = (960, 0, 960, 1080)
        self.x.rows = [((0, 0, 960, 1080), False), (mirror, True), (mirror, False)]
        with self.assertRaisesRegex(RuntimeError, "ambiguous-display"):
            self.arrange("main_display")
        self.x.send.assert_not_called()

    def test_tile_into_mirrored_region_stops_before_restore_but_clear_half_works(self):
        self.x.rows = [((0, 0, 1920, 1080), True), ((960, 0, 960, 1080), False)]
        for state in ([], [202, 203]):
            x = ManagedX()
            x.rows = self.x.rows
            x.props[201] = state
            with self.subTest(state=state), patch.object(linux, "_X11", return_value=x):
                with self.assertRaisesRegex(RuntimeError, "ambiguous-display"):
                    self.arrange("right")
                x.send.assert_not_called()
                self.assertEqual(x.props[201], state)
        self.arrange("left")
        self.assertEqual(self.x.rect, (3, 52, 953, 1025))
        self.x.send.assert_called_once()

    def test_center_into_mirrored_region_never_moves(self):
        self.x.rows = [((0, 0, 1920, 1080), True), ((660, 0, 600, 1080), False)]
        with self.assertRaisesRegex(RuntimeError, "ambiguous-display"):
            self.arrange("center")
        self.x.send.assert_not_called()

    def test_other_display_uses_restored_frame_before_moving_and_remaximizing(self):
        self.x.rows = [((0, 540, 1920, 540), False), ((0, 0, 1920, 540), False)]
        self.x.rect = (0, 30, 1920, 510)
        self.x.props[201] = [202, 203]
        self.x.props[209] = [0, 0, 0, 0]

        def restore_frame(*args):
            self.x.accept(*args)
            if self.x.send.call_count == 1:
                self.x.rect = (100, 80, 500, 400)
                self.x.props[209] = [3, 4, 22, 3]
            return 17

        self.x.send.side_effect = restore_frame
        self.arrange("other_display")
        self.assertEqual(self.x.rect, (709, 619, 500, 400))
        self.assertEqual(self.x.props[201], [202, 203])
        self.assertEqual(self.x.send.call_count, 3)

    def test_other_display_requires_two_and_unique_source_before_restore(self):
        self.x.props[201] = [202, 203]
        before = self.x.rect
        source = ((0, 0, 960, 1080), False)
        others = [((960, y, 960, 360), y == 0) for y in (0, 360, 720)]
        for rows in ([], [source], [source, *others[:2]], [source, *others], [source, source]):
            with self.subTest(rows=rows), patch.object(linux._WindowManager, "work_area") as placement:
                self.x.rows = rows
                with self.assertRaises(RuntimeError):
                    self.arrange("other_display")
                placement.assert_not_called()
                self.x.send.assert_not_called()
                self.assertEqual(self.x.rect, before)
                self.assertEqual(self.x.props[201], [202, 203])

    def test_other_display_detects_geometry_drift_before_restore_or_move(self):
        # Change one part of the layout between RandR reads, keeping the
        # foreground and focus IDs stable throughout.
        def snapshots(x, change):
            yield x.rows
            if change == "screen":
                x.size = (1920, 1040)
            elif change == "monitor":
                x.rows[0] = ((901, 0, 1019, 1024), True)
            elif change == "work area":
                x.props[208][-1] = 990
            elif change == "window":
                x.rect = (180, 110, 500, 400)
            elif change == "decoration":
                x.props[209] = [3, 4, 24, 3]
            yield x.rows

        for change in ("screen", "monitor", "work area", "window", "decoration"):
            x = ManagedX()
            if change == "monitor":
                x.props[201] = [202, 203]
            with self.subTest(change=change), patch.object(linux, "_X11", return_value=x), \
                    patch.object(x, "monitors", side_effect=snapshots(x, change)):
                with self.assertRaisesRegex(RuntimeError, "arrange-unverified"):
                    self.arrange("other_display")
                x.send.assert_not_called()

    def test_hotplug_during_maximized_transfer_stops_without_retry(self):
        for after in (1, 2, 3):  # restore, move, remaximize
            x = ManagedX()
            x.props[201] = [202, 203]

            def unplug(*args):
                x.accept(*args)
                if x.send.call_count == after:
                    x.rows.pop()
                return 17

            x.send.side_effect = unplug
            with self.subTest(after=after), patch.object(linux, "_X11", return_value=x):
                with self.assertRaisesRegex(RuntimeError, "arrange-unverified"):
                    self.arrange("other_display")
                self.assertEqual(x.send.call_count, after)

    def test_late_geometry_change_during_target_check_blocks_restore_or_move(self):
        for change in ("move", "unplug", "unplug-maximized", "work-area"):
            x = ManagedX()
            if change == "unplug-maximized":
                x.props[201] = [202, 203]
            original = x.target

            def verify(expected):
                result = original(expected)
                if probe.call_count == 2:  # Pinned already, verifying before the first WM request.
                    if change.startswith("unplug"):
                        x.rows.pop(0)
                    elif change == "move":
                        x.rect = (42, 100, 380, 300)
                    else:
                        x.props[208][-1] -= 30
                return result

            with self.subTest(change=change), patch.object(linux, "_X11", return_value=x), \
                    patch.object(x, "target", side_effect=verify) as probe:
                with self.assertRaisesRegex(RuntimeError, "arrange-unverified"):
                    self.arrange("other_display")
                x.send.assert_not_called()

    def test_focus_loss_during_last_source_read_blocks_message(self):
        def bounds(window):
            if probe.call_count == 2:
                self.x.focus += 1
            return self.x.rect

        with patch.object(self.x, "bounds", side_effect=bounds) as probe, \
                self.assertRaisesRegex(RuntimeError, "target-changed"):
            self.arrange("right")
        self.x.send.assert_not_called()

    def test_final_layout_probe_must_not_hide_a_changed_or_modal_client(self):
        for change in ("class", "transient", "modal"):
            x = ManagedX()

            def monitors():
                if probe.call_count == 2:
                    if change == "class":
                        x.wm_class = b"instance\0Chromium\0"
                    elif change == "transient":
                        x.transient_for = 555
                    else:
                        x.props[201] = [x.atoms["_NET_WM_STATE_MODAL"]]
                return x.rows

            with self.subTest(change=change), patch.object(linux, "_X11", return_value=x), \
                    patch.object(x, "monitors", side_effect=monitors) as probe:
                with self.assertRaises(RuntimeError):
                    self.arrange("right")
                x.send.assert_not_called()

    def test_directional_moves_across_three_displays_do_not_wrap(self):
        # RandR reports the rightmost monitor first. The primary is not the
        # immediate neighbor of the leftmost window.
        self.x.rows = [((1200, 0, 720, 1080), True), ((0, 0, 600, 1080), False),
                       ((600, 0, 600, 1080), False)]
        for layout, x in (("right_display", 649), ("right_display", 1309),
                          ("left_display", 649), ("left_display", 49)):
            with self.subTest(layout=layout, x=x):
                self.arrange(layout)
                self.assertEqual(self.x.rect, (x, 364, 500, 400))
                if x in (49, 1309):
                    with self.assertRaisesRegex(RuntimeError, "no-directional-display"):
                        self.arrange(layout)
                    self.assertEqual(self.x.rect, (x, 364, 500, 400))
        self.assertEqual(self.x.send.call_count, 4)

    def test_vertical_moves_preserve_maximize_and_use_destination_work_area(self):
        # The middle monitor sorts first by x. Only the top has a panel.
        self.x.size = (1920, 1620)
        self.x.props[208] = [0, 0, 1920, 1620, 0, 30, 1920, 1590]
        self.x.rows = [((0, 540, 1920, 540), False), ((160, 0, 1600, 540), True),
                       ((80, 1080, 1760, 540), False)]
        self.x.rect = (500, 70, 500, 400)
        self.x.props[201] = [202, 203]
        for layout, y in (("below_display", 619), ("below_display", 1159),
                          ("above_display", 619), ("above_display", 94)):
            with self.subTest(layout=layout):
                self.arrange(layout)
                self.assertEqual(self.x.rect, (709, y, 500, 400))
                self.assertEqual(self.x.props[201], [202, 203])
        self.assertEqual(self.x.send.call_count, 12)

    def test_unresolved_direction_never_restores_or_moves(self):
        self.x.props[201] = [202, 203]
        before = self.x.rect
        source = ((0, 0, 960, 1080), False)
        split = [((960, 0, 960, 540), True), ((960, 540, 960, 540), False)]
        for rows, layout, reason in (
            ([], "right_display", "monitors-unavailable"),
            ([source], "below_display", "no-directional-display"),
            (self.x.rows, "above_display", "no-directional-display"),
            ([source, *split], "right_display", "no-directional-display"),
            ([source, source, *split], "right_display", "ambiguous-display"),
        ):
            with self.subTest(rows=rows, layout=layout):
                self.x.rows = rows
                with self.assertRaisesRegex(RuntimeError, reason):
                    self.arrange(layout)
                self.assertEqual(self.x.rect, before)
                self.assertEqual(self.x.props[201], [202, 203])
                self.x.send.assert_not_called()

    def test_directional_focus_loss_after_move_blocks_remaximize(self):
        self.x.props[201] = [202, 203]
        before = self.x.rect

        def lose_focus_on_move(*args):
            self.x.accept(*args)
            if self.x.rect != before:
                self.x.focus += 1
            return 17

        self.x.send.side_effect = lose_focus_on_move
        with self.assertRaisesRegex(RuntimeError, "target-changed"):
            self.arrange("right_display")
        self.assertEqual(self.x.send.call_count, 2)
        self.assertEqual(self.x.props[201], [])

    def test_unsupported_or_unpinned_never_sent(self):
        for layout, expected in (("left", ""), ("left", "terminal"), ("custom", "editor"), (None, "browser"),
                                 ("left_display", ""), ("display_2", "browser")):
            with self.assertRaises(ValueError):
                self.desktop.arrange(layout, expected=expected)
        with self.assertRaisesRegex(RuntimeError, "wrong-app"):
            self.desktop.arrange("left", expected="editor")
        for flag in (204, 205, 206):
            with patch.dict(self.x.props, {201: [flag]}), self.assertRaisesRegex(RuntimeError, "window-state"):
                self.arrange("maximize")
        for key, bad in ((200, [201, 202, 203]), (207, [5]), (208, [1]), (209, [0])):
            with patch.dict(self.x.props, {key: bad}), self.assertRaises(RuntimeError):
                self.arrange("right")
        with patch.object(self.x, "viewable", False), self.assertRaises(RuntimeError):
            self.arrange("restore")
        self.x.send.assert_not_called()

    def test_missing_or_ambiguous_displays(self):
        self.x.rows = []
        with self.assertRaisesRegex(RuntimeError, "monitors-unavailable"):
            self.arrange("main_display")
        self.x.rows = [((0, 0, 1920, 1080), False)]
        for layout in ("next_display", "previous_display", "main_display"):
            with self.assertRaises(RuntimeError):
                self.arrange(layout)
        self.x.rows *= 2
        with self.assertRaisesRegex(RuntimeError, "ambiguous-display"):
            self.arrange("left")
        self.x.send.assert_not_called()
        self.x.rows = []
        self.arrange("left")
        self.assertEqual(self.x.rect, (3, 52, 953, 1025))

    def test_focus_loss_before_send_or_after_restore_stops_sequence(self):
        def change():
            self.x.focus += 1
            return self.x.rows

        with patch.object(self.x, "monitors", side_effect=change), self.assertRaisesRegex(RuntimeError, "target-changed"):
            self.arrange("left")
        self.x.send.assert_not_called()
        self.x.props[201] = [202, 203]

        def lose_focus(*args):
            self.x.accept(*args)
            self.x.focus += 1
            return 17

        self.x.send.side_effect = lose_focus
        with self.assertRaisesRegex(RuntimeError, "target-changed"):
            self.arrange("left")
        self.x.send.assert_called_once()

    def test_transfer_restores_maximization_after_move(self):
        self.x.props[201] = [202, 203]
        self.arrange("main_display")
        self.assertEqual(self.x.props[201], [202, 203])
        self.assertGreater(self.x.rect[0], 901)
        self.assertEqual(self.x.send.call_count, 3)

    def test_stop_during_transfer_checks_blocks_each_remaining_wm_message(self):
        verify = linux._verify
        identity = self.desktop.identity()
        for completed in (0, 1, 2):  # Stop before restore, move or remaximize.
            x = ManagedX()
            x.props[201] = [202, 203]
            stop = Event()

            def stop_at_dispatch(*args, **kwargs):
                verify(*args, **kwargs)
                if kwargs.get("before_send") and x.send.call_count == completed:
                    stop.set()

            with self.subTest(completed=completed), patch.object(linux, "_X11", return_value=x), \
                    patch.object(linux, "_verify", side_effect=stop_at_dispatch):
                with self.assertRaises(InterruptedError):
                    self.desktop.arrange("other_display", expected="browser", identity=identity, cancel=stop)
                self.assertEqual(x.send.call_count, completed)
                x.disconnect.assert_called_once_with(x.conn)

    def test_stop_waiting_for_maximize_ends_poll_without_replay(self):
        self.x.send.side_effect = None  # No acknowledgement from the WM.
        stop = Event()

        def cancel_wait(_):
            self.assertFalse(stop.is_set(), "polled again after Stop")
            stop.set()

        with patch.object(linux.time, "sleep", side_effect=cancel_wait) as wait:
            with self.assertRaises(InterruptedError):
                self.desktop.arrange("maximize", expected="firefox", cancel=stop)
        wait.assert_called_once()
        self.x.send.assert_called_once()
        self.x.disconnect.assert_called_once_with(self.x.conn)

    def test_doctor_probes_wm_without_dispatch(self):
        with patch.object(linux, "_keyboard", return_value=nullcontext()), patch.object(linux, "_Launcher"):
            self.assertEqual(self.desktop.doctor()["arrange"], "ok")
            self.x.props[200].remove(210)
            self.assertEqual(self.desktop.doctor()["arrange"], "unsupported-window-manager")
        self.x.send.assert_not_called()

    def test_delayed_resize_polls_without_resending(self):
        self.x.send.side_effect = None

        def deliver(_):
            self.x.accept(*self.x.send.call_args.args)

        with patch.object(linux.time, "sleep", side_effect=deliver) as wait:
            self.arrange("left")
            wait.assert_called_once()
        self.x.send.assert_called_once()

    def test_ignored_request_never_reissued(self):
        self.x.send.side_effect = None
        with patch.object(linux.time, "monotonic", side_effect=[0, 2]), self.assertRaisesRegex(
                RuntimeError, "arrange-unverified"):
            self.arrange("right")
        self.x.send.assert_called_once()

    def test_randr_variable_output_records_and_invalid_sizes(self):
        raw = struct.pack("=12xII12x", 2, 3)
        raw += struct.pack("=IBBHhhHHII2I", 1, 0, 1, 2, 0, 0, 900, 800, 0, 0, 10, 11)
        raw += struct.pack("=IBBHhhHHIII", 2, 1, 0, 1, 900, 40, 800, 600, 0, 0, 12)
        self.assertEqual(linux._monitor_rows(raw), [((0, 0, 900, 800), False), ((900, 40, 800, 600), True)])
        with self.assertRaisesRegex(RuntimeError, "invalid-monitors"):
            linux._monitor_rows(raw[:-4])


class LibraryTests(unittest.TestCase):
    def test_launcher_uses_default_or_fixed_ids_and_no_files(self):
        gio = Mock()
        with patch.object(linux, "_library", return_value=gio):
            launcher = linux._Launcher()
            gio.g_app_info_get_default_for_uri_scheme.return_value = 1
            gio.g_desktop_app_info_new.side_effect = [None, 2, 3]
            launcher.launch("browser")
            launcher.launch("editor")
            gio.g_app_info_launch.return_value = 0
            with self.assertRaisesRegex(RuntimeError, "launch-failed"):
                launcher.launch("terminal")
            gio.g_app_info_get_default_for_uri_scheme.assert_called_once_with(b"https")
            self.assertEqual(gio.g_desktop_app_info_new.call_args_list, [
                call(b"org.gnome.TextEditor.desktop"), call(b"org.gnome.gedit.desktop"),
                call(b"org.gnome.Terminal.desktop")])
            self.assertEqual(gio.g_app_info_launch.call_args_list,
                             [call(i, None, None, None) for i in (1, 2, 3)])
            self.assertEqual(gio.g_object_unref.call_args_list, [call(i) for i in (1, 2, 3)])

    def test_repeat_launch_resolves_each_handler_once_without_assuming_focus(self):
        for session in ("x11", "wayland"):
            x, gio = FakeX(), Mock()
            env = {"XDG_SESSION_TYPE": session, "DISPLAY": ":0"}
            gio.g_app_info_get_default_for_uri_scheme.side_effect = [11, 12, 13]
            gio.g_app_info_launch.side_effect = [1, 0, 1]
            with self.subTest(session=session), patch.object(sys, "platform", "linux"), \
                    patch.dict(os.environ, env, clear=True), patch.object(linux, "_X11", return_value=x) as connect, \
                    patch.object(linux, "_library", return_value=gio):
                desktop = linux.Desktop()
                desktop.launch("browser")
                with self.assertRaisesRegex(RuntimeError, "^launch-failed$"):
                    desktop.launch("browser")
                desktop.launch("browser")
                self.assertEqual(gio.g_app_info_get_default_for_uri_scheme.call_args_list, [call(b"https")] * 3)
                self.assertEqual(gio.g_app_info_launch.call_args_list,
                                 [call(entry, None, None, None) for entry in (11, 12, 13)])
                self.assertEqual(gio.g_object_unref.call_args_list, [call(11), call(12), call(13)])
                self.assertEqual(connect.call_count, 3 if session == "x11" else 0)
                self.assertEqual(x.disconnect.call_count, connect.call_count)
                self.assertEqual(x.calls, [])
                x.send.assert_not_called()

    def test_missing_application_does_not_launch(self):
        gio = Mock()
        gio.g_desktop_app_info_new.return_value = None
        with patch.object(linux, "_library", return_value=gio):
            with self.assertRaisesRegex(RuntimeError, "app-unavailable"):
                linux._Launcher().launch("files")
        gio.g_app_info_launch.assert_not_called()

    @staticmethod
    def keyboard_library():
        lib = Mock()
        lib.xkb_x11_get_core_keyboard_device_id.return_value = 3
        lib.xkb_state_serialize_layout.return_value = 1
        lib.xkb_state_serialize_mods.return_value = 16
        lib.xkb_keysym_to_utf32.side_effect = lambda sym: sym

        def sym_for_code(_, code):
            shift = lib.xkb_state_update_mask.call_args.args[1]
            return {38: ord("A" if shift else "a"), 23: 0xFF09, 24: 0xFFB1}.get(code, 0)

        lib.xkb_state_key_get_one_sym.side_effect = sym_for_code
        return lib

    def test_one_map_per_action_and_a_fresh_state_for_every_pair(self):
        x, lib = FakeX(), self.keyboard_library()
        lib.xkb_x11_state_new_from_device.side_effect = range(10, 16)
        with patch.object(linux, "_display", return_value=b":0"), patch.object(linux, "_X11", return_value=x), \
                patch.object(linux, "_library", return_value=lib):
            desktop = linux.Desktop()
            desktop.type_text("aaA", "firefox")
            lib.xkb_state_serialize_layout.return_value = 0
            desktop.shortcut("previous_tab", "firefox")
        self.assertEqual([(e[0], e[1], e[11]) for e in x.events()],
                         [(kind, code, state) for code, state in ((38, 8208), (38, 8208), (38, 8209), (23, 21))
                          for kind in (2, 3)])
        self.assertEqual(lib.xkb_x11_keymap_new_from_device.call_count, 2)
        self.assertEqual(lib.xkb_keymap_unref.call_count, 2)
        self.assertCountEqual(lib.xkb_state_unref.call_args_list, [call(i) for i in range(10, 16)])
        self.assertEqual(x.disconnect.call_count, 2)

    def test_keyboard_change_during_preflight_blocks_the_first_shortcut(self):
        x, lib = FakeX(), self.keyboard_library()
        lib.xkb_state_serialize_layout.side_effect = [1, 2]
        with patch.object(linux, "_display", return_value=b":0"), patch.object(linux, "_X11", return_value=x), \
                patch.object(linux, "_library", return_value=lib):
            with self.assertRaisesRegex(RuntimeError, "^keyboard-changed$"):
                linux.Desktop().shortcut("tab", "firefox")
        x.send.assert_not_called()
        x.disconnect.assert_called_once_with(x.conn)

    def test_keyboard_drift_stops_repeated_text_without_replaying_the_prefix(self):
        for api, new_value, reason in (
            ("xkb_state_serialize_layout", 2, "keyboard-changed"),
            ("xkb_state_serialize_mods", 0, "keyboard-changed"),
            ("xkb_state_serialize_mods", 4, "keyboard-busy"),
            ("xkb_x11_state_new_from_device", None, "xkb-unavailable"),
        ):
            x, lib = FakeX(), self.keyboard_library()

            def change_after_release(*args):
                if args[-1][0] == 3:
                    getattr(lib, api).return_value = new_value
                return 17

            x.send.side_effect = change_after_release
            with self.subTest(api=api, value=new_value), patch.object(linux, "_display", return_value=b":0"), \
                    patch.object(linux, "_X11", return_value=x), patch.object(linux, "_library", return_value=lib):
                with self.assertRaisesRegex(RuntimeError, "^" + reason + "$"):
                    linux.Desktop().type_text("aaa", "browser")
                self.assertEqual([(e[0], e[1], e[11]) for e in x.events()], [(2, 38, 8208), (3, 38, 8208)])
                self.assertEqual(lib.xkb_state_unref.call_count, 2 if new_value is None else 3)
                lib.xkb_keymap_unref.assert_called_once()
                lib.xkb_context_unref.assert_called_once()
                x.disconnect.assert_called_once_with(x.conn)

    def test_keyboard_uses_current_group_and_releases_all_handles(self):
        lib = self.keyboard_library()
        with patch.object(linux, "_library", return_value=lib):
            with linux._keyboard(11) as (table, _):
                self.assertEqual(table, {"a": (38, 8208), "A": (38, 8209), "Tab": (23, 8208)})
            lib.xkb_state_serialize_mods.return_value = 4
            with self.assertRaisesRegex(RuntimeError, "keyboard-busy"), linux._keyboard(11):
                self.fail("busy keyboard was accepted")
        for kind in ("state", "keymap", "context"):
            self.assertEqual(getattr(lib, "xkb_" + kind + "_unref").call_count, 2)

    def test_randr_reads_active_monitor_and_frees_native_replies(self):
        x = object.__new__(linux._X11)
        x.root, x.conn, x.free = 42, 11, Mock()
        extension = ct.create_string_buffer(struct.pack("=8xB23x", 1))
        version = ct.create_string_buffer(struct.pack("=8xII16x", 1, 5))
        monitors = ct.create_string_buffer(struct.pack("=4xI4xII12xIBBHhhHHIII",
                                                       7, 1, 1, 100, 1, 0, 1, 0, 0, 1920, 1080, 0, 0, 9))
        x.requests = {"query_extension": (Mock(), Mock(return_value=ct.addressof(extension)))}
        lib = Mock()
        lib.xcb_randr_query_version_reply.return_value = ct.addressof(version)
        lib.xcb_randr_get_monitors_reply.return_value = ct.addressof(monitors)
        with patch.object(linux, "_library", return_value=lib):
            self.assertEqual(x.monitors(), [((0, 0, 1920, 1080), True)])
        lib.xcb_randr_get_monitors.assert_called_once_with(11, 42, 1)
        self.assertEqual(x.free.call_args_list, [call(ct.addressof(buf)) for buf in (extension, version, monitors)])

    def test_server_side_xwayland_detection_closes_connection(self):
        lib = Mock()
        lib.xcb_connection_has_error.return_value = 0
        setup = ct.create_string_buffer(40)
        screen = (ct.c_uint32 * 10)(42)
        lib.xcb_get_setup.return_value = ct.addressof(setup)
        lib.xcb_setup_roots_iterator.return_value = linux._Screens(screen, 1, 0)
        reply = ct.create_string_buffer(struct.pack("=8xB23x", 1))
        lib.xcb_query_extension_reply.return_value = ct.addressof(reply)
        with patch.object(ct, "CDLL", return_value=lib):
            with self.assertRaisesRegex(RuntimeError, "wayland"):
                linux._X11(b":0")
        lib.xcb_disconnect.assert_called_once_with(lib.xcb_connect.return_value)
        lib.free.assert_called_once_with(ct.addressof(reply))


@unittest.skipUnless(sys.platform == "linux" and os.environ.get("CLOUDY_PORT_SMOKE") == "1",
                     "requires explicit opt-in on a disposable native X11 desktop")
class LinuxSmoke(unittest.TestCase):
    def test_only_this_tk_window_receives_events(self):
        from concurrent.futures import ThreadPoolExecutor
        with patch.object(sys, "path", [str(_path.parents[1]), *sys.path]):
            from cloudy_portable.engine import Engine
        import secrets
        import time
        import tkinter as tk

        class Fixture(tk.Tk):
            def readprofile(self, *args):
                pass  # Do not source an existing Tk profile.

        with linux._connect() as x:
            self.assertTrue(x.active_atom, "Smoke test requires an EWMH window manager")
            screen = x.size
        name = "CloudySmoke" + secrets.token_hex(12)
        root = Fixture(className=name)
        self.addCleanup(root.destroy)
        root.geometry("340x90")
        entry = tk.Entry(root, exportselection=False)
        entry.pack(fill="both", expand=True)
        clicks = []
        entry.bind("<Button-1>", lambda _: clicks.append(True))
        root.update()
        entry.focus_set()  # local focus only, never force focus or activate another app
        desktop = linux.Desktop()
        own_ids = {root.winfo_id(), entry.winfo_id()}
        with linux._connect() as x:
            tree = x._reply("query_tree", root.winfo_id())
            wrapper = struct.unpack_from("=I", tree, 12)[0]
        own_ids.add(wrapper)
        original = linux._X11.pair
        original_wm = linux._X11.wm_message

        def only_fixture_wm(connection, destination, *args):
            self.assertEqual(destination, wrapper)
            return original_wm(connection, destination, *args)

        def only_fixture(connection, destination, *args):
            self.assertIn(destination, own_ids)
            return original(connection, destination, *args)

        def wait_for(predicate, message):
            deadline = time.monotonic() + 3
            while True:
                root.update()
                if predicate():
                    return
                if time.monotonic() >= deadline:
                    self.fail(message)
                time.sleep(0.02)

        with patch.dict(linux._CLASSES, {name.lower().encode(): "editor"}, clear=True), \
                patch.object(linux, "_Launcher", side_effect=AssertionError("unexpected app launch")), \
                patch.object(linux._X11, "wm_message", only_fixture_wm), \
                patch.object(linux._X11, "pair", only_fixture):
            wait_for(lambda: desktop.active() == "editor" and entry.focus_get() == entry,
                     "Disposable entry did not gain focus")
            _, window, focus = desktop.identity()
            self.assertIn(window, own_ids)
            self.assertIn(focus, own_ids)
            left, top, w, h = desktop.bounds()
            desktop.click(left + w // 2, top + h // 2, "editor")
            root.update()
            self.assertEqual(clicks, [True])
            runner = Engine(desktop, visual=True, planner=Mock(spec_set=[]),
                            grab=Mock(side_effect=AssertionError("local request captured a frame")))
            def send_local(request):
                result = runner.run(request)
                self.assertEqual((result.outcome, result.actions, result.captures, result.calls),
                                 ("sent", 1, 0, 0), result.text)
            send_local("Type aa")
            root.update()
            self.assertEqual(entry.get(), "aa")
            for remaining in ("a", ""):
                desktop.shortcut("backspace", "editor")
                root.update()
                self.assertEqual(entry.get(), remaining)
            before = desktop.bounds()
            pinned = desktop.identity()
            self.assertEqual(pinned[1], wrapper)
            # Keep Tk processing ConfigureNotify while the adapter waits for
            # the WM. Only the test thread touches Tk, and dispatch occurs once.
            with ThreadPoolExecutor(max_workers=1) as worker:
                resize = worker.submit(send_local, "Put this window on the left")
                wait_for(resize.done, "Window manager did not finish arranging the fixture")
                resize.result()
            after = desktop.bounds()
            self.assertNotEqual(before[2:], after[2:])
            wait_for(lambda: (root.winfo_rootx(), root.winfo_rooty(),
                              root.winfo_width(), root.winfo_height()) == after,
                     "Tk did not observe the verified X11 client geometry")
            self.assertEqual(desktop.bounds(), after)
            self.assertEqual(desktop.identity(), pinned)
            if os.environ.get("RUNNER_ENVIRONMENT") == "github-hosted":
                # ci/native.py starts Openbox without a panel on one Xvfb
                # screen. Check the decorated half independently of arrange().
                self.assertEqual(screen, (root.winfo_screenwidth(), root.winfo_screenheight()))
                with linux._connect() as x:
                    left, right, top, bottom = linux._WindowManager(x).extents(wrapper)
                self.assertEqual(after, (left, top, screen[0] // 2 - left - right,
                                         screen[1] - top - bottom))
                with ThreadPoolExecutor(max_workers=1) as worker:
                    resize = worker.submit(send_local, "Move the window to the right half of the screen")
                    wait_for(resize.done, "Window manager did not move the fixture to the right")
                    resize.result()
                self.assertEqual(desktop.bounds(), (screen[0] // 2 + left, top,
                                 screen[0] - screen[0] // 2 - left - right, screen[1] - top - bottom))
                self.assertEqual(desktop.identity(), pinned)
                right_half = desktop.bounds()
                with ThreadPoolExecutor(max_workers=1) as worker:
                    zoom = worker.submit(send_local, "Maximize the window")
                    wait_for(zoom.done, "Maximize did not finish")
                    zoom.result()
                    wait_for(lambda: desktop.bounds()[2] > right_half[2],
                             "Maximize did not expand the editor")
                    self.assertEqual(desktop.identity(), pinned)
                    restore = worker.submit(send_local, "Restore it")
                    wait_for(restore.done, "Restore did not finish")
                    restore.result()
                    wait_for(lambda: desktop.bounds() == right_half,
                             "Restore lost the original half-screen placement")
                    center = worker.submit(send_local, "Center this window")
                    wait_for(center.done, "Center did not finish")
                    center.result()
                frame_width = right_half[2] + left + right
                frame_height = right_half[3] + top + bottom
                centered = ((screen[0] - frame_width) // 2 + left,
                            (screen[1] - frame_height) // 2 + top, *right_half[2:])
                wait_for(lambda: (root.winfo_rootx(), root.winfo_rooty(),
                                  root.winfo_width(), root.winfo_height()) == centered,
                         "Center did not preserve the restored editor size")
                self.assertEqual(desktop.bounds(), centered)
                self.assertEqual(desktop.identity(), pinned)
                send_local("Type xy")
                wait_for(lambda: entry.get() == "xy", "Typing after a move did not reach the same editor")

                # Stop a two-step edit at an observable boundary. Pump Tk on
                # this thread after real X11 delivery, before Engine can start
                # the next step. No race with the engine's settle timer.
                stop = Event()
                self.assertEqual(entry.index(tk.INSERT), 2)

                def stop_after_move(connection, destination, kind, *args):
                    self.assertFalse(stop.is_set(), "An extra key was sent after cancellation")
                    self.assertEqual((destination, kind), (pinned[2], 2))
                    only_fixture(connection, destination, kind, *args)
                    wait_for(lambda: entry.index(tk.INSERT) == 1, "Left did not move the caret")
                    stop.set()

                with patch.object(linux._X11, "pair", stop_after_move):
                    result = runner.run("Press left then press backspace", stop=stop)
                self.assertEqual((result.outcome, result.actions, result.captures, result.calls),
                                 ("stopped", 1, 0, 0), result.text)
                self.assertEqual((entry.get(), entry.index(tk.INSERT)), ("xy", 1))
                self.assertEqual(desktop.identity(), pinned)
                send_local("Type A")
                wait_for(lambda: (entry.get(), entry.index(tk.INSERT)) == ("xAy", 2),
                         "Fresh request did not insert once at the stopped caret")
                self.assertEqual(desktop.identity(), pinned)

                # A single Left has the same net effect. Check every key pair
                # delivered to this Entry and the caret after each movement.
                keys = []
                entry.bind("<KeyPress>", lambda event: keys.append(("down", event.keysym)))
                entry.bind("<KeyRelease>", lambda event: keys.append(("up", event.keysym, entry.index(tk.INSERT))))
                result = runner.run("press left twice then right")
                self.assertEqual((result.outcome, result.actions, result.calls, result.captures),
                                 ("sent", 3, 0, 0), result.text)
                wait_for(lambda: len(keys) >= 6, "Counted arrow keys did not reach the editor")
                self.assertEqual(keys, [("down", "Left"), ("up", "Left", 1),
                                        ("down", "Left"), ("up", "Left", 0),
                                        ("down", "Right"), ("up", "Right", 1)])
                self.assertEqual((entry.get(), entry.index(tk.INSERT)), ("xAy", 1))
                self.assertEqual(desktop.identity(), pinned)

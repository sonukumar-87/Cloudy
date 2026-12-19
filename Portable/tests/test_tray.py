"""Offline quick-action checks. No Tk, Pillow, display or native tray."""

from pathlib import Path
import sys
import threading
import unittest
from types import SimpleNamespace
from unittest.mock import Mock, patch

sys.path.insert(0, str(Path(__file__).resolve().parents[1]))
try:
    from cloudy_portable import tray
finally:
    sys.path.pop(0)


class TrayAttention(unittest.TestCase):
    def test_attention_uses_only_fixed_statuses_and_preserves_active_mic_action(self):
        quick = tray.QuickTray(lambda _: None)
        for code, label in (("edit", "Check for partial text"), ("voice", "Check voice input"),
                            ("request", "Check request")):
            quick.update(False, False, False, (), attention=code)
            self.assertIn(label, quick._state.status)
            self.assertNotIn("Ready", quick._state.status)
            self.assertEqual(quick._state.mic_action, "mic")
            quick.update(True, True, True, (), attention=code)
            self.assertIn(label, quick._state.status)
            self.assertIn("Working", quick._state.status)
            self.assertEqual(quick._state.mic_action, "mute")
        for invalid in ("private-failure", ["edit"], {"voice": "private"}):
            quick.update(False, False, False, (), attention=invalid)
            self.assertEqual(quick._state.status, "Ready")
            self.assertNotIn("private", repr(quick._state))


class Item:
    def __init__(self, text, action, *, checked=None, default=False, enabled=True):
        self.text, self.action = text, action
        self.options = dict(checked=checked, default=default, enabled=enabled)

    def value(self, key):
        value = self.text if key == "text" else self.options[key]
        return value(self) if callable(value) else value


class Menu:
    SEPARATOR = object()

    def __init__(self, *items):
        self.items = items[0] if len(items) == 1 and callable(items[0]) else lambda: items

    def __iter__(self):
        return (item for item in self.items() if isinstance(item, Item))

    def __getitem__(self, index):
        return tuple(self)[index]


class Icon:
    HAS_MENU = True

    def __init__(self, name, image, title, menu):
        self.title, self.menu = title, menu
        self.visible = False
        self.refreshed = threading.Event()
        self.finished = threading.Event()
        self.fail_refresh = False
        self.stops = 0

    def run(self, setup):
        self.worker = threading.get_ident()
        try:
            setup(self)
        finally:
            self.finished.set()

    def update_menu(self):
        self.refresh_thread = threading.get_ident()
        if self.fail_refresh:
            raise RuntimeError("host disappeared")
        self.refreshed.set()

    def stop(self):
        self.stops += 1


class TrayTests(unittest.TestCase):
    def setUp(self):
        self.events = []
        self.quick = tray.QuickTray(self.events.append)
        self.icons = []

        def create(*args):
            icon = Icon(*args)
            self.icons.append(icon)
            return icon

        self.factory = Mock(side_effect=create, HAS_MENU=True)
        self.backend = SimpleNamespace(Icon=self.factory, Menu=Menu, MenuItem=Item)
        self.pillow = SimpleNamespace(Image=Mock(), ImageDraw=Mock())
        for context in (patch.object(tray.sys, "platform", "win32"),
                        patch.dict(sys.modules, {"pystray": self.backend, "PIL": self.pillow})):
            context.start()
            self.addCleanup(context.stop)
        self.addCleanup(self.shutdown)

    def shutdown(self):
        self.quick.stop()
        for icon in self.icons:
            self.assertTrue(icon.finished.wait(1))

    def start(self):
        self.assertTrue(self.quick.start())
        return self.icons[-1]

    def test_queue_events_from_worker_and_no_automatic_actions(self):
        icon = self.start()
        self.assertTrue(icon.visible)
        self.assertNotEqual(icon.worker, threading.get_ident())
        self.assertEqual(self.events, [])
        self.assertTrue(icon.menu[0].value("default"))
        self.assertFalse(icon.menu[1].value("enabled"))

        def click():
            for item in icon.menu:
                if item.action:
                    item.action(icon, item)

        worker = threading.Thread(target=click)
        worker.start()
        worker.join(1)
        self.assertFalse(worker.is_alive())
        self.assertEqual(self.events, ["show", "mic", "guide", "background", "stop", "recent", "quit"])
        self.assertEqual(icon.stops, 0)  # Quit is a request for Tk to handle.

    def test_dynamic_menu_uses_only_flags_and_count(self):
        self.quick.update(False, True, False, ("test request one",))
        icon = self.start()
        _, status, mic, guide, _, stop, _, _ = icon.menu
        self.assertIn("1 recent", icon.title)
        self.assertEqual(mic.value("text"), "Listen")
        self.assertTrue(guide.value("checked"))
        self.quick.update(True, False, True, ("test request two", "test request three"))
        self.assertTrue(icon.refreshed.wait(1))
        self.assertEqual(icon.refresh_thread, icon.worker)
        self.assertEqual(mic.value("text"), "Mute")
        self.assertFalse(guide.value("checked"))
        for label in ("Working", "Listening", "2 recent"):
            self.assertIn(label, status.value("text"))
            self.assertIn(label, icon.title)
        self.assertNotIn("test request", repr(self.quick._state))
        self.assertNotIn("test request", repr(self.quick._session.state))
        self.assertNotIn("test request", icon.title + "".join(i.value("text") for i in icon.menu))
        guide.action(icon, guide)  # Tk applies mode changes to new requests.
        stop.action(icon, stop)
        self.assertEqual(self.events, ["guide", "stop"])
        self.assertFalse(guide.value("checked"))  # Only update() changes state.
        icon.refreshed.clear()
        self.quick.update(False, False, False, ())
        self.assertTrue(icon.refreshed.wait(1))
        self.assertEqual(status.value("text"), "Ready")
        self.assertEqual(icon.title, "Cloudy · Ready")

    def test_background_is_independent_and_old_calls_default_to_off(self):
        self.quick.update(False, True, True, (), background=True)
        icon = self.start()
        items = {item.value("text"): item for item in icon.menu}
        background, guide = items["Background"], items["Guide only"]
        self.assertTrue(background.value("checked"))
        self.assertTrue(guide.value("checked"))
        self.assertIn("Background", icon.title)
        background.action(icon, background)
        self.assertEqual(self.events, ["background"])
        self.assertTrue(background.value("checked"))  # Only Tk confirms the change.

        self.quick.update(False, True, True, ())
        self.assertTrue(icon.refreshed.wait(1))
        self.assertFalse(background.value("checked"))
        self.assertTrue(guide.value("checked"))
        self.assertNotIn("Background", icon.title)
        icon.refreshed.clear()
        self.quick.update(False, False, False, (), background=True)
        self.assertTrue(icon.refreshed.wait(1))
        self.assertTrue(background.value("checked"))
        self.assertFalse(guide.value("checked"))
        self.assertEqual(self.events, ["background"])

    def test_recent_only_requests_the_view_and_retired_actions_are_inert(self):
        icon = self.start()
        items = {item.value("text"): item for item in icon.menu}
        recent, background = items["Recent tasks"], items["Background"]
        recent.action(icon, recent)
        self.quick.update(True, False, False, ("example private text",), background=True)
        self.assertTrue(icon.refreshed.wait(1))
        self.assertEqual(recent.value("text"), "Recent tasks")
        self.assertIn("1 recent", icon.title)
        self.assertNotIn("example private text", icon.title + repr(self.quick._state))
        recent.action(icon, recent)
        self.quick.stop()
        recent.action(icon, recent)
        background.action(icon, background)
        self.assertEqual(self.events, ["recent", "recent"])

    def test_windows_and_linux_show_three_read_only_rows_and_keep_history_action(self):
        tasks = (tray.RecentTask("type", "sent", 240),
                 tray.RecentTask("key", "guide", 1234),
                 tray.RecentTask("planner", "timeout", 30000),
                 tray.RecentTask("web", "sent", 500))
        self.quick.update(False, False, False, tasks)
        for platform in ("win32", "linux"):
            with self.subTest(platform=platform), patch.object(tray.sys, "platform", platform), \
                    patch.object(tray.os, "getenv", return_value="fake"):
                icon = self.start()
                history, *rows, quit_item = icon.menu[6:]
                self.assertEqual(history.value("text"), "Recent tasks")
                self.assertEqual(quit_item.value("text"), "Quit Cloudy")
                self.assertEqual(icon.title, "Cloudy · Ready · 4 recent")
                self.assertEqual([row.value("text") for row in rows], [
                    "Typing · Sent · 240 ms", "Shortcut · Step shown · 1.2 s",
                    "Planner request · Timed out · 30.0 s"])
                for row in rows:
                    self.assertIsNone(row.action)
                    self.assertFalse(row.value("enabled"))
                    self.assertFalse(row.value("default"))
                self.assertFalse(self.events)
                history.action(icon, history)
                self.assertEqual(self.events, ["recent"])
                self.events.clear()
                self.quick.stop()
                self.assertTrue(icon.finished.wait(1))

    def test_recent_rebuild_at_capacity_and_clear_use_complete_snapshots(self):
        tasks = tuple(tray.RecentTask("key", "sent", i) for i in range(10, 0, -1))
        self.quick.update(False, False, False, tasks)
        icon = self.start()
        original = iter(icon.menu)
        next(original)
        newest = tray.RecentTask("window", "changed", 11)
        self.quick.update(False, False, False, (newest,) + tasks[:-1])
        self.assertTrue(icon.refreshed.wait(1))
        self.assertIn("10 recent", icon.title)
        self.assertEqual([i.value("text") for i in list(original)[-4:-1]],
                         [t.label for t in tasks[:3]])
        self.assertEqual([i.value("text") for i in icon.menu[-4:-1]],
                         [newest.label, tasks[0].label, tasks[1].label])
        icon.refreshed.clear()
        self.quick.update(False, False, False, ())
        self.assertTrue(icon.refreshed.wait(1))
        self.assertEqual([i.value("text") for i in icon.menu[6:]], ["Recent tasks", "Quit Cloudy"])
        self.assertEqual(icon.title, "Cloudy · Ready")
        self.assertEqual(self.quick._session.state.recent, ())

    def test_recent_rejects_free_text_and_invalid_durations(self):
        for fields in (("private-app", "sent", 3), ("type", "private-reply", 3),
                       ("key", "sent", "private-time"), ("key", "sent", -1),
                       ("type", "sent", True), ("type", "sent", 1.5)):
            with self.assertRaisesRegex(ValueError, "^Invalid task status$"):
                tray.RecentTask(*fields)
        self.assertEqual(tray.RecentTask("draw", "sent", 3_600_000).label, "Drawing · Sent · 1 h+")
        self.quick.update(False, False, False, ("Typing · Sent · 1 ms", ("type", "sent", 1),
                                               SimpleNamespace(label="private-reply")))
        icon = self.start()
        self.assertEqual(self.quick._state.recent, ())
        self.assertIn("3 recent", icon.title)
        for text in ("Typing", "private-reply"):
            self.assertNotIn(text, repr(self.quick._session.state))
            self.assertNotIn(text, icon.title + "".join(i.value("text") for i in icon.menu))

    def test_foreground_action_is_explicit_and_checked_only_in_act(self):
        self.quick = tray.QuickTray(self.events.append, foreground=True)
        icon = self.start()
        item = next(i for i in icon.menu if i.value("text") == "Act (foreground)")
        self.assertTrue(item.value("checked"))
        for guide, background in ((True, False), (False, True)):
            self.quick.update(False, guide, False, (), background=background)
            self.assertFalse(item.value("checked"))
            item.action(icon, item)
            self.assertFalse(item.value("checked"))
        self.assertEqual(self.events, ["foreground", "foreground"])
        self.quick.stop()
        item.action(icon, item)
        self.assertEqual(len(self.events), 2)

    def test_tray_uses_known_recipients_and_shows_waiting_mic_without_listening(self):
        icon = self.start()
        status, mic = icon.menu[1:3]
        for phase, label, action in (("starting", "Starting mic", "Mute"),
                                     ("silent", "No mic signal", "Mute"),
                                     ("finishing", "Finishing voice request", "Cancel voice request"),
                                     ("muting", "Muting mic", "Muting…")):
            self.quick.update(False, False, True, (), mic_status=phase, image_provider="openrouter")
            self.assertIn(label, status.value("text"))
            self.assertNotIn("Listening", status.value("text"))
            self.assertIn("OpenRouter and the model provider", status.value("text"))
            self.assertEqual(mic.value("text"), action)
            self.assertEqual(mic.value("enabled"), phase != "muting")
        self.quick.update(False, False, False, (), mic_status="private-text", image_provider="private-text")
        self.assertNotIn("private-text", repr(self.quick._state))
        self.assertEqual(status.value("text"), "Ready")
        self.assertEqual(mic.value("text"), "Listen")

    def test_mic_click_preserves_mute_intent_across_signal_updates(self):
        icon = self.start()
        mic = icon.menu[2]
        mic.action(icon, mic)
        for listening, status in ((False, "starting"), (True, ""), (False, "silent"),
                                  (True, ""), (False, "finishing")):
            self.quick.update(listening, False, False, (), mic_status=status)
            mic.action(icon, mic)
        self.quick.update(False, False, False, (), mic_status="muting")
        self.assertFalse(mic.value("enabled"))
        mic.action(icon, mic)
        self.assertEqual(self.events, ["mic"] + ["mute"] * 5)

    def test_pystray_callback_shapes(self):
        # pystray dispatches actions by positional arity. Capture names in
        # closures, never in an extra default positional parameter.
        for item in self.start().menu:
            if item.action is not None:
                self.assertEqual(item.action.__code__.co_argcount, 2)
            for prop in (item.text, item.options["checked"]):
                if callable(prop):
                    self.assertEqual(prop.__code__.co_argcount, 1)
                    prop(item)

    def test_failure_to_start_a_worker_does_not_open_a_tray(self):
        with patch.object(threading.Thread, "start", side_effect=RuntimeError):
            self.assertFalse(self.quick.start())
        self.factory.assert_not_called()
        self.assertFalse(self.events)

    def test_stop_is_idempotent_and_retired_callbacks_stay_retired(self):
        self.quick.stop()
        first = self.start()
        self.assertTrue(self.quick.start())
        self.factory.assert_called_once()
        self.quick.stop()
        self.quick.stop()
        self.assertTrue(first.finished.wait(1))
        self.assertEqual(first.stops, 1)
        second = self.start()
        first.menu[2].action(first, first.menu[2])
        second.menu[0].action(second, second.menu[0])
        self.assertEqual(self.events, ["show"])

    def test_missing_dependencies_and_backend_errors_fail_closed(self):
        for missing in ("pystray", "PIL"):
            with patch.dict(sys.modules, {missing: None}):
                self.assertFalse(self.quick.start())
        self.factory.HAS_MENU = False
        self.assertFalse(self.quick.start())
        self.factory.assert_not_called()
        self.factory.HAS_MENU = True
        self.factory.side_effect = OSError("no tray")
        self.assertFalse(self.quick.start())
        self.factory.side_effect = None
        self.factory.return_value.run.side_effect = RuntimeError("backend unavailable")
        self.assertFalse(self.quick.start())
        self.quick.update(False, False, False, ())
        self.assertEqual(self.events, [])

    def test_linux_display_gate_and_unsupported_platform(self):
        with patch.object(tray.sys, "platform", "darwin"):
            self.assertFalse(self.quick.start())
        with patch.object(tray.sys, "platform", "linux"):
            with patch.object(tray.os, "getenv", return_value=None):
                self.assertFalse(self.quick.start())
            self.factory.assert_not_called()
            for key in ("WAYLAND_DISPLAY", "DISPLAY"):
                with patch.object(tray.os, "getenv", side_effect={key: "fake"}.get):
                    self.start()
                    self.quick.stop()

    def test_native_refresh_failure_retires_handlers_and_allows_restart(self):
        icon = self.start()
        icon.fail_refresh = True
        self.quick.update(False, True, False, ())
        self.assertTrue(icon.finished.wait(1))
        icon.menu[0].action(icon, icon.menu[0])
        self.assertFalse(self.events)
        self.assertIsNot(self.start(), icon)

    def test_late_setup_after_timeout_cannot_show_or_emit(self):
        entered, release = threading.Event(), threading.Event()
        original_run = Icon.run
        session = tray._Session(self.events.append, self.quick._state)
        wait_ready = session.ready.wait

        def delayed(icon, setup):
            entered.set()
            release.wait(2)
            original_run(icon, setup)

        def wait_after_entry(timeout):
            # Time out setup only once the fake backend has actually started.
            self.assertTrue(entered.wait(1))
            return wait_ready(timeout)

        with patch.object(Icon, "run", delayed), patch.object(tray, "_START_TIMEOUT", 0.1), \
                patch.object(tray, "_Session", return_value=session), \
                patch.object(session.ready, "wait", side_effect=wait_after_entry) as waiting:
            try:
                self.assertFalse(self.quick.start())
                waiting.assert_called_once_with(0.1)
                self.assertTrue(entered.is_set())
                self.assertTrue(session.closed.is_set())
            finally:
                release.set()
        icon = self.icons[0]
        self.assertTrue(icon.finished.wait(1))
        self.assertFalse(icon.visible)
        icon.menu[0].action(icon, icon.menu[0])
        self.assertFalse(self.events)

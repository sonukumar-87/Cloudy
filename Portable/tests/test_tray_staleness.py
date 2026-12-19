"""Real menu callbacks and Tk queue, with synthetic widgets and no native services."""

from contextlib import contextmanager
from pathlib import Path
import sys
from types import SimpleNamespace
import unittest
from unittest.mock import Mock, patch

with patch.object(sys, "path", [str(Path(__file__).resolve().parent), *sys.path]):
    import test_tray
    import test_welcome
    from cloudy_portable import gui, live_input, tray


@contextmanager
def preview(platform):
    backend = SimpleNamespace(Icon=test_tray.Icon, Menu=test_tray.Menu, MenuItem=test_tray.Item)
    pillow = SimpleNamespace(Image=Mock(), ImageDraw=Mock())
    with (patch.object(sys, "platform", platform),
          patch.dict(sys.modules, {"pystray": backend, "PIL": pillow}),
          patch.object(live_input, "Microphone") as live):
        case = test_welcome.SetupTests()
        try:
            case.setUp()
            ui = case.ui
            setup = case.show()
            case.page(2)
            mic = case.fixture.mic
            mic.return_value.is_running = live.return_value.is_running = True
            args, kwargs = case.fixture.tray_factory.call_args
            quick = ui.tray = tray.QuickTray(*args, **kwargs)
            session = quick._session = tray._Session(args[0], quick._state, foreground=True)
            session.ready.set()
            icon = tray._make_icon(session)
            ui._update_tray()

            def menu():
                return icon.menu[2]

            def click(item):
                item.action(icon, item)

            yield ui, setup, mic, live, menu, click
            quick.stop()
            case.install.assert_not_called()
            case.devices.assert_not_called()
            case.finished.assert_not_called()
            case.planner.assert_not_called()
        finally:
            case.doCleanups()


class TrayStalenessTests(unittest.TestCase):
    def test_emit_only_callbacks_retire_after_route_change_and_mute(self):
        events = []
        quick = tray.QuickTray(events.append)
        session = quick._session = tray._Session(events.append, quick._state)
        session.ready.set()
        self.addCleanup(quick.stop)
        local = session.action("mic")
        quick.update(False, False, False, (), live=True)
        local(None, None)
        self.assertEqual(events, [])
        session.action("mic")(None, None)
        quick.update(True, False, False, (), live=True)
        mute = session.action("mic")
        quick.update(False, False, False, (), live=True, mic_status="silent")
        mute(None, None)
        quick.update(False, False, False, (), live=True)
        mute(None, None)
        self.assertEqual(events, ["mic", "mute"])

    def test_retained_listen_cannot_mute_a_capture_started_in_the_window(self):
        for platform in ("win32", "linux"):
            with self.subTest(platform=platform), preview(platform) as (ui, _, mic, _, menu, click):
                old = menu()
                ui._toggle_mic()
                token = ui.voice_token
                ui._event("voice", token, "Listening")
                click(old)
                ui._poll()
                self.assertIs(ui.voice_token, token)
                self.assertTrue(ui.listening)
                mic.assert_called_once()

    def test_retained_mute_never_starts_or_stops_another_capture(self):
        for platform in ("win32", "linux"):
            with self.subTest(platform=platform), preview(platform) as (ui, _, mic, live, menu, click):
                click(menu())
                ui._poll()
                ui._event("voice", ui.voice_token, "Listening")
                old = menu()
                self.assertEqual(old.value("text"), "Mute")
                ui._stop()
                ui._event("muted", ui.mute_token, None)
                click(old)
                ui._poll()
                self.assertIsNone(ui.mic)
                mic.assert_called_once()
                click(menu())
                ui._poll()
                ui._event("voice", ui.voice_token, "Listening")
                current = ui.voice_token
                click(old)
                ui._poll()
                self.assertIs(ui.voice_token, current)
                self.assertTrue(ui.listening)
                self.assertEqual(mic.call_count, 2)
                live.assert_not_called()

    def test_listen_cannot_cross_paid_choice_even_if_host_retains_callback(self):
        for platform in ("win32", "linux"):
            with self.subTest(platform=platform), preview(platform) as (ui, _, mic, live, menu, click):
                local = menu()
                self.assertEqual(local.value("text"), "Listen")
                click(local)  # Already in Tk's queue.
                self.assertTrue(ui._apply_speech_choice(gui.SpeechChoice(live=True)))
                click(local)  # Still held by the native menu.
                ui._poll()
                live.assert_not_called()
                paid = menu()
                self.assertIn("paid", paid.value("text"))
                self.assertTrue(ui._apply_speech_choice(gui.SpeechChoice()))
                click(paid)
                click(local)  # Same label again after a round trip.
                ui._poll()
                mic.assert_not_called()
                self.assertTrue(ui._apply_speech_choice(gui.SpeechChoice(live=True)))
                click(menu())
                ui._poll()
                live.return_value.start.assert_called_once()

    def test_signal_recovery_keeps_a_real_mute_for_the_same_session(self):
        for platform in ("win32", "linux"):
            with self.subTest(platform=platform), preview(platform) as (ui, _, mic, _, menu, click):
                click(menu())
                ui._poll()
                token = ui.voice_token
                ui._event("voice", token, "Listening")
                mute = menu()
                ui._event("voice", token, "No microphone signal")
                ui._event("voice", token, "Reconnecting microphone")
                ui._event("voice", token, "Listening")
                click(mute)
                ui._poll()
                self.assertIsNone(ui.mic)
                self.assertTrue(ui.stopping_mic)
                mic.assert_called_once()

    def test_install_disables_listen_until_a_fresh_menu_after_terminal_result(self):
        for platform in ("win32", "linux"):
            for result in ("verified", "failed", "cancelled"):
                with self.subTest(platform=platform, result=result), preview(platform) as fixture:
                    ui, setup, mic, live, menu, click = fixture
                    old = menu()
                    setup.start()  # The fixture mocks worker creation.
                    ui._poll()
                    blocked = menu()
                    self.assertFalse(blocked.value("enabled"))
                    self.assertIn("Parakeet", ui.tray._state.status)
                    self.assertNotIn("Ready", ui.tray._state.status)
                    if result == "cancelled":
                        ui._stop()
                        self.assertTrue(setup.token.is_set())
                        self.assertFalse(menu().value("enabled"))
                    ui.events.put(("setup", setup.token, result))
                    click(blocked)
                    ui._poll()
                    click(old)
                    click(blocked)
                    ui._poll()
                    mic.assert_not_called()
                    live.assert_not_called()
                    self.assertTrue(menu().value("enabled"))
                    click(menu())
                    ui._poll()
                    mic.return_value.start.assert_called_once()

    def test_completion_and_listen_in_one_poll_do_not_start_the_mic(self):
        for platform in ("win32", "linux"):
            with self.subTest(platform=platform), preview(platform) as (ui, setup, mic, live, menu, click):
                old = menu()
                setup.start()
                ui.events.put(("setup", setup.token, "verified"))
                click(old)  # No intervening poll or native menu refresh.
                ui._poll()
                self.assertFalse(setup.installing)
                mic.assert_not_called()
                live.assert_not_called()
                click(menu())
                ui._poll()
                mic.return_value.start.assert_called_once()

    def test_install_retires_listen_queued_just_before_the_menu_updates(self):
        for platform in ("win32", "linux"):
            with self.subTest(platform=platform), preview(platform) as (ui, setup, mic, live, menu, click):
                emitter = ui.tray._emit
                setup.start()
                ui._poll()
                ui.events.put(("setup", setup.token, "failed"))
                emitter("mic")  # Legacy emitter, already past the menu's enabled check.
                ui._poll()
                mic.assert_not_called()
                live.assert_not_called()
                self.assertEqual(menu().value("text"), "Listen")
                click(menu())
                ui._poll()
                mic.return_value.start.assert_called_once()


if __name__ == "__main__":
    unittest.main()

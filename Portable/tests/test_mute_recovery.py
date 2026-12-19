"""Exercise Cloudy's Tk event queue without a display, tray host or audio device."""

from pathlib import Path
import sys
import unittest
from unittest.mock import patch

with patch.object(sys, "path", [str(Path(__file__).resolve().parent), *sys.path]):
    import test_gui
    from cloudy_portable import tray


class MuteRecoveryTests(unittest.TestCase):
    def setUp(self):
        # Reuse the full Preview fixture without inheriting its entire test suite.
        fixture = test_gui.Preview()
        self.addCleanup(fixture.doCleanups)
        fixture.setUp()
        self.ui = fixture.ui
        self.emit = fixture.tray_factory.call_args.args[0]
        # Wire the real menu callback to Tk without starting a native backend.
        quick = self.ui.tray = tray.QuickTray(self.emit, foreground=True)
        self.addCleanup(quick.stop)
        session = quick._session = tray._Session(self.emit, quick._state, foreground=True)
        session.ready.set()
        self.click_mic = session.action("mic")
        self.mic = fixture.mic
        self.background = fixture.background
        self.mic.return_value.is_running = True

    def start(self):
        self.click_mic(None, None)
        self.ui._poll()
        return self.mic.call_args.kwargs

    def test_recovery_before_queued_mute_discards_the_next_final(self):
        callbacks = self.start()
        callbacks["on_status"]("Listening")
        callbacks["on_status"]("No microphone signal. Reconnecting to the same input.")
        self.ui._poll()
        self.assertTrue(self.ui.no_signal)
        final = callbacks["text_callback_for_turn"]()
        # All three events arrive between two polls. The menu still says Mute.
        callbacks["on_status"]("Listening")
        self.click_mic(None, None)
        final("New tab")
        self.ui._poll()
        self.assertIsNone(self.ui.mic)
        self.assertIsNone(self.ui.voice_token)
        self.assertFalse(self.ui.listening)
        self.assertTrue(self.ui.stopping_mic)
        self.background.assert_called_once_with(self.ui.events, "muted", self.ui.mute_token,
                                                self.mic.return_value.stop)
        self.assertIsNone(self.ui.current)
        self.assertFalse(self.ui.pending)

    def test_generic_mic_click_while_waiting_survives_first_signal(self):
        callbacks = self.start()
        callbacks["on_status"]("Starting mic")
        self.ui._poll()
        callbacks["on_status"]("Listening")
        self.emit("mic")
        self.ui._poll()
        self.assertIsNone(self.ui.mic)
        self.assertTrue(self.ui.stopping_mic)

    def test_explicit_mute_survives_reconnection_and_cannot_toggle_listen_back_on(self):
        callbacks = self.start()
        callbacks["on_status"]("Listening")
        self.ui._poll()
        callbacks["on_status"]("Reconnecting microphone")
        self.click_mic(None, None)
        callbacks["on_status"]("Listening")
        callbacks["on_text"]("New tab")
        self.ui._poll()
        self.assertIsNone(self.ui.mic)
        self.assertIsNone(self.ui.current)
        self.ui._event("muted", self.ui.mute_token, None)
        self.emit("mute")
        self.ui._poll()
        self.mic.assert_called_once()
        self.assertIsNone(self.ui.mic)

    def test_old_mute_and_final_cannot_cross_a_restart(self):
        old = self.start()
        old["on_status"]("Listening")
        self.ui._poll()
        self.click_mic(None, None)
        self.ui._toggle_mic()
        self.ui._event("muted", self.ui.mute_token, None)
        self.ui._toggle_mic()
        current = self.ui.voice_token
        old["on_text"]("New tab")
        self.mic.call_args.kwargs["on_status"]("Listening")
        self.ui._poll()
        self.assertIs(self.ui.voice_token, current)
        self.assertTrue(self.ui.listening)
        self.assertIsNone(self.ui.current)
        self.background.assert_called_once()

    def test_stop_during_startup_rejects_late_signal_and_speech(self):
        callbacks = self.start()
        callbacks["on_status"]("Preparing local speech")
        self.emit("stop")
        callbacks["on_status"]("Listening")
        callbacks["on_text"]("New tab")
        self.ui._poll()
        self.assertIsNone(self.ui.mic)
        self.assertFalse(self.ui.listening)
        self.assertTrue(self.ui.stopping_mic)
        self.assertIsNone(self.ui.current)
        self.assertFalse(self.ui.pending)
        self.background.assert_called_once()


if __name__ == "__main__":
    unittest.main()

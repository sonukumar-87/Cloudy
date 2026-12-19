"""Guide collisions with live controller state, using only the headless setup fixture."""

from pathlib import Path
import sys
from types import SimpleNamespace
import unittest
from unittest.mock import MagicMock, Mock, patch

with patch.object(sys, "path", [str(Path(__file__).resolve().parent), *sys.path]):
    import test_welcome
    from cloudy_portable import gui


class GuideEdges(unittest.TestCase):
    def setUp(self):
        self.setup = test_welcome.SetupTests()
        self.addCleanup(self.setup.doCleanups)
        self.setup.setUp()
        self.preview = self.setup.fixture
        self.ui = self.setup.ui
        self.preview.mic.return_value.is_running = True

    def test_setup_escape_stops_listening_and_work_but_window_close_only_hides(self):
        ui = self.ui
        ui._toggle_mic()
        callbacks = self.preview.mic.call_args.kwargs
        callbacks["on_status"]("Listening")
        callbacks["on_text"]("Open calculator")
        ui._poll()
        job = ui.current
        ui._start(job)  # The worker is a stand-in. Keep the job in flight.
        self.preview.keys["<Alt-g>"](None)
        callbacks["on_text"]("New tab")
        ui._poll()
        self.assertTrue(ui.pending[0].guide)

        tour = self.setup.show()
        close = dict(c.args for c in tour.window.protocol.call_args_list)["WM_DELETE_WINDOW"]
        close()
        self.assertTrue(ui.listening)
        self.assertFalse(job.cancel.is_set())
        self.assertEqual(len(ui.pending), 1)

        tour = self.setup.show()
        self.setup.page(3)  # This page tells the user Esc clears work and mutes.
        escape = dict(c.args for c in tour.window.bind.call_args_list)["<Escape>"]
        callbacks["on_text"]("Save")  # Already decoded, still awaiting the Tk poll.
        escape(SimpleNamespace(widget=tour.window, keysym="Escape"))
        ui._poll()
        self.assertEqual((ui.listening, ui.mic is None, job.cancel.is_set(), len(ui.pending)),
                         (False, True, True, 0))

    def test_leaving_background_before_worker_start_skips_editor_enumeration(self):
        editor = self.preview.guard(gui, "_editor_api").return_value
        editor.targets.return_value = [(object(), "Practice")]
        self.preview.keys["<Alt-b>"](None)
        events, kind, token, scan = self.preview.background.call_args.args
        self.assertEqual(kind, "editors")
        self.preview.keys["<Alt-g>"](None)
        self.assertTrue(self.ui.guide.get())
        # Holding the worker until now is different from delivering a late result.
        events.put((kind, token, scan()))
        self.ui._poll()
        self.assertFalse(self.ui.editors)
        editor.targets.assert_not_called()

    def test_explicit_stop_prevents_pending_setup_link_from_opening(self):
        self.ui.desktop = Mock(spec_set=("open_web",))
        tour = self.setup.show()
        self.setup.page(1)
        self.setup.preview("Ollama")
        tour.ollama_download.invoke()
        events, kind, token, open_page = self.preview.background.call_args.args
        self.assertEqual(kind, "setup")
        self.preview.tray_factory.call_args.args[0]("stop")
        self.ui._poll()
        # Stop reached the controller before the browser worker got a turn.
        events.put((kind, token, open_page()))
        self.ui._poll()
        self.ui.desktop.open_web.assert_not_called()
        self.assertIsNone(tour.link_token)

    def test_input_scan_cannot_replace_blocked_listen_hint_during_install(self):
        ui = self.ui
        ui._devices()
        scan = ui.device_scan
        tour = self.setup.show()
        self.setup.page(2)
        tour.download.invoke()  # Thread creation and installation are mocked.
        self.preview.keys["<Alt-g>"](None)
        ui._toggle_mic()
        blocked = ui.voice_state.get()
        self.assertIn("Parakeet", blocked)
        ui._event("devices", scan, [(7, "Practice")])
        self.assertTrue(tour.installing)
        self.preview.mic.assert_not_called()
        self.assertEqual(ui.voice_state.get(), blocked)

    def test_reopening_completed_setup_shows_current_planner_after_skipped_preview(self):
        # Keep the fake combobox's get/set in sync across hides or reconstruction.
        def picker(*args, **kwargs):
            box = MagicMock()
            box.set.side_effect = lambda value: setattr(box.get, "return_value", value)
            return box

        self.setup.tk.ttk.Combobox.side_effect = picker
        tour = self.setup.show()
        self.setup.page(1)
        self.setup.preview("OpenRouter")
        tour.skip.invoke()
        self.setup.finished.assert_called_once_with()
        self.assertEqual(self.ui.provider, "native")

        self.ui.provider_name.set("Ollama")
        self.ui._provider()
        reopened = self.setup.show()
        self.setup.page(1)
        self.assertEqual(reopened.provider.get(), self.ui.provider_name.get())
        self.assertEqual(self.ui.provider, "ollama")
        self.preview.background.assert_not_called()

"""Headless UI tests. Never open Tk, a desktop, a provider or an audio device."""

import ctypes
from pathlib import Path
import queue
import sys
import threading
import unittest
from unittest.mock import MagicMock, Mock, call, patch


sys.path.insert(0, str(Path(__file__).resolve().parents[1]))
try:
    from cloudy_portable import gui
finally:
    sys.path.pop(0)


class Worker(unittest.TestCase):
    def setUp(self):
        self.desktop = Mock(spec=("active", "bounds", "identity", "type_text", "shortcut",
                                  "click", "launch", "scroll"))
        self.desktop.active.return_value = "notes"
        self.desktop.bounds.return_value = (-50, 40, 800, 640)
        self.desktop.identity.return_value = (1, 2, "notes")
        self.events = queue.SimpleQueue()
        factory = patch.object(gui, "planner_for")
        grab = patch.object(gui, "_capture", return_value=b"mock-image")
        self.factory = factory.start()
        self.grab = grab.start()
        self.addCleanup(factory.stop)
        self.addCleanup(grab.stop)
        self.planner = self.factory.return_value
        self.planner.next.return_value = '{"action":"done","value":"Example"}'

    def execute(self, text="Explain this", provider="openai", images=False, guide=False):
        job = gui._Job(text, False, provider, "example", images, guide)
        gui._execute(self.desktop, job, self.events)
        events = []
        while not self.events.empty():
            kind, owner, value = self.events.get_nowait()
            self.assertIs(job, owner)
            events.append((kind, value))
        self.assertEqual(events[-1][0], "done")
        self.history = events
        return events[-1][1]

    def test_native_route_ignores_planner_images_and_preserves_text(self):
        result = self.execute("type hello  ", images=True)
        self.assertEqual(result.outcome, "sent")
        self.desktop.type_text.assert_called_once_with("hello  ", expected="notes")
        self.factory.assert_not_called()
        self.grab.assert_not_called()

    def test_native_only_never_sends_unknown_request(self):
        result = self.execute(provider="native", images=True)
        self.assertEqual(result.outcome, "ask")
        self.factory.assert_not_called()
        self.grab.assert_not_called()
        self.assertFalse(self.desktop.mock_calls)

    def test_opt_in_image_with_stable_target(self):
        result = self.execute(provider="ollama", images=True)
        self.assertEqual((result.outcome, result.captures), ("answer", 1))
        self.factory.assert_called_once_with("ollama", "example")
        self.assertEqual(self.grab.call_args.args[0].rect, (-50, 40, 800, 640))
        self.assertEqual(self.planner.next.call_args.args[3], b"mock-image")
        self.planner.close.assert_called_once()

    def test_text_only_and_guide_do_not_act(self):
        self.planner.next.return_value = '{"action":"key","value":"save"}'
        result = self.execute(provider="codex", guide=True)
        self.assertEqual(result.outcome, "guide")
        self.assertIsNone(self.planner.next.call_args.args[3])
        self.desktop.shortcut.assert_not_called()
        self.grab.assert_not_called()
        self.assertEqual(self.execute("draw a star", guide=True).outcome, "guide")
        self.assertFalse(any(kind == "draw" for kind, _ in self.history))
        self.factory.assert_called_once()

    def test_draw_is_a_message_only(self):
        self.execute("draw a circle")
        self.assertIn(("draw", "circle"), self.history)
        self.assertFalse(self.desktop.mock_calls)
        self.factory.assert_not_called()

    def test_wayland_guide_consent_routes_to_window_chooser(self):
        self.desktop = Mock()
        self.desktop.launch_only.return_value = True
        with patch.object(gui.engine, "portal_frame", return_value=b"chosen-window") as portal:
            result = self.execute(guide=True, images=False)
            self.assertEqual(result.captures, 0)
            portal.assert_not_called()
            result = self.execute(guide=True, images=True)
            self.assertEqual((result.outcome, result.captures), ("guide", 1))
            portal.assert_called_once()
            self.grab.assert_not_called()
            self.assertEqual(self.planner.next.call_args.args[3], b"chosen-window")

    def test_pre_cancel_and_late_cancel(self):
        early = gui._Job("Explain this", False, "openai", "test", True, False)
        early.cancel.set()
        gui._execute(self.desktop, early, self.events)
        self.assertEqual(self.events.get_nowait(), ("done", early, None))
        self.factory.assert_not_called()
        self.grab.assert_not_called()

        def cancel(goal, app, history, image, event):
            event.set()
            return '{"action":"key","value":"save"}'

        self.planner.next.side_effect = cancel
        self.assertEqual(self.execute().outcome, "stopped")
        self.desktop.shortcut.assert_not_called()
        self.planner.close.assert_called_once()

    def test_failure_redacts_worker_exception_and_releases_planner(self):
        self.planner.next.side_effect = Exception("fake system detail")
        result = self.execute()
        self.assertNotIn("fake system detail", result)
        self.planner.close.assert_called_once()

    def test_one_real_worker_thread_only_uses_fake_desktop_and_mailbox(self):
        job = gui._Job("draw an arrow", True, "native", "", False, False)
        thread = threading.Thread(target=gui._execute, args=(self.desktop, job, self.events))
        thread.start()
        thread.join(2)
        self.assertFalse(thread.is_alive())
        self.assertEqual([self.events.get_nowait()[0] for _ in range(3)], ["status", "draw", "done"])


class WindowsCoordinates(unittest.TestCase):
    def test_capture_dpi_restore_even_on_failure(self):
        user = Mock()
        old = ctypes.c_void_p(-2).value
        change = user.SetThreadDpiAwarenessContext
        with patch.object(gui.sys, "platform", "win32"), \
             patch.object(ctypes, "WinDLL", create=True, return_value=user), \
             patch.object(gui.engine, "capture", side_effect=OSError) as grab:
            change.side_effect = [old, 1, 0]
            with self.assertRaises(OSError):
                gui._capture(Mock())
            self.assertEqual(change.call_args_list, [call(-4), call(old)])
            with self.assertRaises(gui.engine.Changed):
                gui._capture(Mock())
            grab.assert_called_once()

    def test_minimize_only_the_owning_tk_thread(self):
        user, root = Mock(), Mock()
        user.GetAncestor.return_value = ctypes.c_void_p(0x100000001).value
        owner = threading.get_native_id()
        user.GetWindowThreadProcessId.side_effect = [owner + 1, owner]
        with patch.object(gui.sys, "platform", "win32"), \
             patch.object(ctypes, "WinDLL", create=True, return_value=user):
            with self.assertRaises(RuntimeError):
                gui._minimize(root)
            user.ShowWindow.assert_not_called()
            gui._minimize(root)
            user.ShowWindow.assert_called_once_with(user.GetAncestor.return_value, 6)
        root.iconify.assert_not_called()


class Variable:
    def __init__(self, master, value=""):
        self.value = value

    def get(self):
        return self.value

    def set(self, value):
        self.value = value


class Preview(unittest.TestCase):
    def setUp(self):
        # Construct the complete widget tree using stand-ins, without a Tcl interpreter.
        self.tk = MagicMock()
        self.tk.TclError = RuntimeError
        self.tk.BooleanVar = lambda master: Variable(master, False)
        self.tk.StringVar = Variable
        self.root = MagicMock()
        self.root.winfo_reqwidth.return_value = 550
        self.root.winfo_reqheight.return_value = 600
        self.root.winfo_screenwidth.return_value = 1440
        self.root.state.return_value = "normal"
        with patch.dict(sys.modules, {"tkinter": self.tk}), patch.object(gui, "_mark", return_value=None):
            self.ui = gui._Preview(self.root, Mock())
        self.ui._message = Mock()
        self.root.reset_mock()
        self.minimize = self.guard(gui, "_minimize")
        self.minimize.side_effect = lambda root: setattr(root.state, "return_value", "iconic")
        self.thread = self.guard(gui.threading, "Thread")
        self.background = self.guard(gui, "_background")
        self.mic = self.guard(gui.voice, "Microphone")
        self.ui.device.current.return_value = 0

    def guard(self, obj, name):
        p = patch.object(obj, name)
        self.addCleanup(p.stop)
        return p.start()

    def finish(self, job):
        self.ui._event("done", job, gui.engine.Result("sent", 1, 0, 0, "Complete."))

    def test_typed_fifo_restore_once_after_idle(self):
        self.ui._submit("open notes", False)
        first = self.ui.current
        self.ui._submit("type first", False)
        self.ui._submit("type second", False)
        self.assertEqual([j.text for j in self.ui.pending], ["type first", "type second"])
        self.assertIs(first, self.ui.current)
        self.minimize.assert_called_once_with(self.root)
        self.root.after.call_args.args[1]()
        self.thread.return_value.start.assert_called_once()
        self.finish(first)
        self.assertEqual(self.ui.current.text, "type first")
        self.finish(self.ui.current)
        self.assertEqual(self.ui.current.text, "type second")
        self.root.after_idle.assert_not_called()
        self.finish(self.ui.current)
        self.root.deiconify.assert_not_called()
        self.root.after_idle.call_args.args[0]()
        self.root.deiconify.assert_called_once()
        self.root.focus_force.assert_not_called()

    def test_stop_clears_backlog_and_drops_stale_updates(self):
        self.ui._submit("open notes", False)
        job = self.ui.current
        self.ui._submit("save", True)
        self.ui._submit("Hey Cloudy, stop", True)
        self.assertTrue(job.cancel.is_set())
        self.assertFalse(self.ui.pending)
        self.ui._event("draw", job, "star")
        self.tk.Toplevel.assert_not_called()
        self.ui._start(job)
        self.thread.assert_not_called()
        self.assertIsNone(self.ui.current)
        self.ui._submit("draw a check", True)
        newest = self.ui.current
        self.finish(job)
        self.assertIs(newest, self.ui.current)

    def test_running_job_keeps_slot_until_cancel_acknowledged(self):
        self.ui._submit("open notes", False)
        first = self.ui.current
        self.ui._start(first)
        self.ui._stop()
        self.ui._submit("draw a star", False)
        self.assertIs(first, self.ui.current)
        self.assertTrue(first.cancel.is_set())
        self.assertEqual(len(self.ui.pending), 1)
        self.finish(first)
        self.assertEqual(self.ui.current.text, "draw a star")

    def test_voice_never_changes_root_focus_and_mute_discards_late_text(self):
        self.ui._event("devices", None, [(42, "Fake microphone")])
        self.ui.device.current.return_value = 1
        self.ui._toggle_mic()
        token = self.ui.voice_token
        self.assertEqual(self.mic.call_args.kwargs["device"], 42)
        self.mic.call_args.kwargs["on_text"]("new tab")
        self.assertIsNone(self.ui.current)
        self.ui._event(*self.ui.events.get_nowait())
        self.assertTrue(self.ui.current.spoken)
        self.ui._event("level", token, .625)
        self.ui.level.configure.assert_called_with(value=.625)
        self.finish(self.ui.current)
        self.minimize.assert_not_called()
        self.root.deiconify.assert_not_called()
        self.root.after_idle.assert_not_called()
        self.ui._toggle_mic()
        self.background.assert_called_once()
        self.ui._event("speech", token, "draw a star")
        self.assertIsNone(self.ui.current)

    def test_idle_restore_waits_for_voice_in_progress(self):
        self.ui._submit("draw a star", False)
        self.finish(self.ui.current)
        callback = self.root.after_idle.call_args.args[0]
        self.ui._submit("open notes", True)
        callback()
        self.root.deiconify.assert_not_called()

    def test_fast_voice_error_keeps_last_message_and_releases_device(self):
        self.ui._toggle_mic()
        self.mic.return_value.is_running = False
        token = self.ui.voice_token
        self.ui._event("voice", token, "Preparing local speech")
        self.ui._event("voice", token, "Input device unavailable")
        for callback in self.root.after_idle.call_args_list:
            callback.args[0]()
        self.assertIsNone(self.ui.mic)
        self.assertEqual(self.ui.voice_state.get(), "Input device unavailable")
        self.background.assert_called_once()

    def test_failed_minimize_never_dispatches_command(self):
        self.minimize.side_effect = RuntimeError()
        self.ui._submit("save", False)
        self.root.after_idle.call_args.args[0]()
        self.assertIsNone(self.ui.current)
        self.thread.assert_not_called()
        self.assertFalse(self.ui.desktop.mock_calls)

    def test_failed_drawing_does_not_report_success(self):
        self.ui._submit("draw a star", True)
        job = self.ui.current
        self.tk.Toplevel.side_effect = RuntimeError()
        self.ui._event("draw", job, "star")
        self.finish(job)
        self.assertEqual(self.ui._message.call_args.args[0], "Drawing unavailable")

    def test_mark_precedence_and_resizing_without_loading_an_image(self):
        image = Mock()
        image.width.return_value = image.height.return_value = 1254
        self.tk.PhotoImage.return_value = image
        with patch.object(Path, "is_file", side_effect=[False, True]):
            self.assertIs(gui._mark(self.tk, self.root), image.subsample.return_value)
        path = Path(self.tk.PhotoImage.call_args.kwargs["file"])
        self.assertEqual(path.parts[-3:], ("App", "Resources", "CloudMark.png"))
        image.subsample.assert_called_once_with(29, 29)

    def test_run_reports_unavailable_display_without_gui(self):
        self.tk.Tk.side_effect = RuntimeError("fake display detail")
        with patch.dict(sys.modules, {"tkinter": self.tk}), \
             self.assertRaisesRegex(RuntimeError, "graphical desktop"):
            gui.run(self.ui.desktop)
        self.assertFalse(self.ui.desktop.mock_calls)

    def test_planner_changes_reset_images_and_jobs_use_snapshot(self):
        self.assertEqual(self.ui.provider, "native")
        self.assertFalse(self.ui.images.get())
        self.ui.provider_name.set("Ollama")
        self.ui._provider()
        self.assertFalse(self.ui._submit("Explain this", False))
        self.ui.images.set(True)
        self.ui.model.set("fake-local")
        self.ui.provider_name.set("Codex")
        self.ui._provider()
        self.assertFalse(self.ui.images.get())
        self.assertIn("overlapping windows", self.ui.notice.get())
        self.ui.images.set(True)
        self.ui.guide.set(True)
        self.ui._submit("Explain this", False)
        self.assertTrue(self.ui.current.images and self.ui.current.guide)
        self.assertEqual(self.ui.current.provider, "codex")
        self.ui._stop()
        self.assertFalse(self.ui.images.get())

    def test_own_overlay_only_and_clear(self):
        for shape in ("star", "circle", "check", "arrow"):
            self.ui._draw(shape)
            self.tk.Toplevel.assert_called_with(self.root, takefocus=False, bg=gui._EDGE)
            panel = self.ui.overlay
            panel.focus_force.assert_not_called()
            panel.focus_set.assert_not_called()
            self.ui._draw("clear")
            self.assertIsNone(self.ui.overlay)
        self.assertEqual(self.tk.Toplevel.call_count, 4)
        self.root.deiconify.assert_not_called()
        self.assertFalse(self.ui.desktop.mock_calls)


if __name__ == "__main__":
    unittest.main()

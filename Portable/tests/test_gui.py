"""Headless UI tests. Never open Tk, a desktop, a provider or an audio device."""

import ctypes
import json
from pathlib import Path
import queue
import sys
import threading
import unittest
from unittest.mock import MagicMock, Mock, call, patch


sys.path.insert(0, str(Path(__file__).resolve().parents[1]))
try:
    from cloudy_portable import gui, live_input, tray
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

    def test_web_uses_browser_only_even_with_planner_and_images_selected(self):
        self.desktop = Mock(spec=("open_web",))
        result = self.execute("Open Chrome and search NASA satellite photos.", images=True)
        self.assertEqual((result.outcome, result.calls, result.captures), ("sent", 0, 0))
        self.desktop.open_web.assert_called_once()
        self.desktop.open_web.reset_mock()
        result = self.execute("Open example.org", images=True, guide=True)
        self.assertEqual(result.outcome, "guide")
        self.desktop.open_web.assert_not_called()
        self.factory.assert_not_called()
        self.grab.assert_not_called()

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

    def test_slow_draw_must_finish_before_a_following_key_can_run(self):
        for success in (False, True):
            with self.subTest(success=success):
                self.desktop.reset_mock()
                job = gui._Job("circle my cursor then press left", False, "native", "", False, False)
                worker = threading.Thread(target=gui._execute, args=(self.desktop, job, self.events))
                worker.start()
                try:
                    self.assertEqual(self.events.get(timeout=2)[0], "status")
                    self.assertEqual(self.events.get(timeout=2), ("draw", job, "pointer"))
                    # The normal inter-key delay is 160 ms. A blocked UI must
                    # not let the next key go through while this paint waits.
                    worker.join(0.28)
                    self.desktop.shortcut.assert_not_called()
                    self.assertTrue(worker.is_alive())
                    if not success:
                        job.cancel.set()
                    job.draw_done.set()
                    worker.join(2)
                    self.assertFalse(worker.is_alive())
                    if success:
                        self.desktop.shortcut.assert_called_once_with("left", expected="notes")
                    else:
                        self.desktop.shortcut.assert_not_called()
                finally:
                    job.cancel.set()
                    worker.join(2)
                    while not self.events.empty():
                        self.events.get_nowait()

    def test_wayland_guide_consent_routes_to_window_chooser(self):
        self.desktop = Mock()
        self.desktop.launch_only.return_value = True
        with patch.object(gui.engine, "portal_frame", return_value=b"chosen-window") as portal:
            result = self.execute(guide=True, images=False)
            self.assertEqual(result.captures, 0)
            portal.assert_not_called()
            result = self.execute(guide=True, images=True)
            self.assertEqual((result.outcome, result.captures), ("answer", 1))
            self.assertIn("Guide only. No actions were sent.", result.text)
            self.assertFalse(self.desktop.apply.called)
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
        hwnd = ctypes.c_void_p(0x100000001).value
        user.GetAncestor.side_effect = [None, hwnd, hwnd]
        owner = threading.get_native_id()
        user.GetWindowThreadProcessId.side_effect = [owner + 1, owner]
        with patch.object(gui.sys, "platform", "win32"), \
             patch.object(ctypes, "WinDLL", create=True, return_value=user):
            with self.assertRaises(RuntimeError):
                gui._minimize(root)
            with self.assertRaises(RuntimeError):
                gui._minimize(root)
            user.PostMessageW.assert_not_called()
            gui._minimize(root)
            user.GetAncestor.assert_called_with(root.winfo_id.return_value, 2)
            user.GetWindowThreadProcessId.assert_called_with(hwnd, None)
            user.PostMessageW.assert_called_once_with(hwnd, 0x0112, 0xF020, 0)
            self.assertEqual(user.PostMessageW.argtypes,
                             (ctypes.c_void_p, ctypes.c_uint32, ctypes.c_size_t, ctypes.c_ssize_t))
        user.ShowWindow.assert_not_called()
        root.iconify.assert_not_called()

    def test_failed_post_does_not_fall_back_to_synchronous_minimize(self):
        user, root = Mock(), Mock()
        user.GetWindowThreadProcessId.return_value = threading.get_native_id()
        user.PostMessageW.return_value = 0
        with patch.object(gui.sys, "platform", "win32"), \
             patch.object(ctypes, "WinDLL", create=True, return_value=user):
            with self.assertRaises(RuntimeError):
                gui._minimize(root)
        user.ShowWindow.assert_not_called()
        user.ShowWindowAsync.assert_not_called()
        root.iconify.assert_not_called()

    def test_win32_waits_for_foreground_handoff_and_restores_without_activation(self):
        user, root = Mock(), Mock()
        user.GetAncestor.return_value = 17
        user.GetWindowThreadProcessId.return_value = threading.get_native_id()
        with patch.object(gui.sys, "platform", "win32"), \
             patch.object(ctypes, "WinDLL", create=True, return_value=user):
            window = gui._minimize(root)
            user.IsIconic.return_value = 0
            self.assertFalse(window.ready(root))
            window.restore(root)
            user.ShowWindowAsync.assert_not_called()
            user.IsIconic.return_value = 1
            user.GetForegroundWindow.return_value = 17
            self.assertFalse(window.ready(root))
            user.GetForegroundWindow.return_value = 23
            self.assertTrue(window.ready(root))
            window.restore(root)
            user.GetAncestor.return_value = 18
            self.assertFalse(window.ready(root))
            window.restore(root)
            user.GetAncestor.return_value = 17
            user.GetWindowThreadProcessId.return_value += 1
            with self.assertRaises(RuntimeError):
                window.restore(root)
        user.ShowWindowAsync.assert_called_once_with(17, 4)
        user.SetForegroundWindow.assert_not_called()
        root.deiconify.assert_not_called()


class Variable:
    def __init__(self, master, value=""):
        self.value = value
        self.writers = []

    def get(self):
        return self.value

    def set(self, value):
        self.value = value
        for callback in self.writers:
            callback("variable", "", "write")

    def trace_add(self, mode, callback):
        if mode == "write":
            self.writers.append(callback)


class Preview(unittest.TestCase):
    def setUp(self):
        # Construct the complete widget tree using stand-ins, without a Tcl interpreter.
        self.tk = MagicMock()
        self.tk.TclError = RuntimeError
        self.tk.BooleanVar = lambda master: Variable(master, False)
        self.tk.StringVar = Variable
        self.tk.Entry.return_value.get.return_value = ""
        for widget in (self.tk.Frame, self.tk.Label, self.tk.Button, self.tk.Listbox, self.tk.ttk.Combobox):
            widget.side_effect = lambda *args, **kwargs: MagicMock()
        self.root = MagicMock()
        self.root.winfo_reqwidth.return_value = 550
        self.root.winfo_reqheight.return_value = 600
        self.root.winfo_screenwidth.return_value = 1440
        self.root.state.return_value = "normal"
        self.tray_factory = self.guard(gui, "QuickTray")
        # A Windows adapter has no launch_only method. Don't let Mock invent one.
        self.ui = self.preview(Mock(spec=()))
        self.keys = dict(c.args for c in self.root.bind.call_args_list)
        self.ui._message = Mock()
        self.root.reset_mock()
        self.minimize = self.guard(gui, "_minimize")
        self.minimize.side_effect = lambda root: setattr(root.state, "return_value", "iconic")
        self.thread = self.guard(gui.threading, "Thread")
        self.background = self.guard(gui, "_background")
        self.mic = self.guard(gui.voice, "Microphone")
        self.ui.device.current.return_value = 0

    def preview(self, desktop):
        with patch.dict(sys.modules, {"tkinter": self.tk}), patch.object(gui, "_mark", return_value=None):
            return gui._Preview(self.root, desktop)

    def guard(self, obj, name):
        p = patch.object(obj, name)
        self.addCleanup(p.stop)
        return p.start()

    def finish(self, job):
        self.ui._event("done", job, gui.engine.Result("sent", 1, 0, 0, "Complete."))

    def edit_draft(self, text):
        # Emulate an Entry edit, including writes that do not generate KeyRelease.
        self.ui.entry.get.return_value = text
        self.tk.Entry.call_args.kwargs["textvariable"].set(text)

    def cycle(self, widget, reverse=False):
        event = Mock(widget=widget, keycode=72, state=int(reverse))
        press = self.keys["<Shift-F6>" if reverse else "<F6>"]
        self.assertEqual(press(event), "break")
        self.keys["<KeyRelease>"](event)
        self.root.after_idle.call_args.args[0]()

    def saved_draft(self, text):
        ui = self.ui
        ui.entry.get.return_value = text
        ui._pin_draft()
        ui.saved_list.curselection.return_value = (0,)
        ui.entry.get.return_value = ""

        def insert(index, draft):
            self.assertEqual(index, 0)
            ui.entry.get.return_value = draft

        ui.entry.insert.side_effect = insert
        return ui

    def test_saved_pin_is_explicit_bounded_and_preserves_the_draft(self):
        ui = self.ui
        for text in ("", "  ", "bad\x00input", "x" * 4097):
            ui.entry.get.return_value = text
            self.assertEqual(self.keys["<Alt-p>"](None), "break")
        self.assertFalse(ui.saved)
        drafts = ["  Type exact  ", "x" * 4096, "save", "Type one", "Type two", "stop"]
        for text in drafts:
            ui.entry.get.return_value = text
            ui._pin_draft()
        self.assertEqual(ui.saved, drafts[::-1])
        ui.entry.get.return_value = drafts[0]
        ui._pin_draft()
        ui.saved_list.selection_set.assert_called_with(5)
        ui.entry.get.return_value = "Type seventh"
        ui._pin_draft()
        self.assertEqual(ui.saved, drafts[::-1])
        self.assertIn("Remove", ui.saved_note.configure.call_args.kwargs["text"])
        ui.entry.delete.assert_not_called()
        ui.entry.insert.assert_not_called()
        self.assertFalse(ui.recent)
        self.assertIsNone(ui.current)
        self.thread.assert_not_called()
        self.background.assert_not_called()

    def test_saved_load_requires_empty_entry_and_enter_cannot_repeat_into_submit(self):
        text = "Type  review this  "
        ui = self.saved_draft(text)
        self.assertEqual(self.keys["<Alt-s>"](None), "break")
        ui.activity.select.assert_called_with(ui.saved_page)
        ui.saved_list.focus_set.assert_called()
        for draft in ("in progress", "  "):
            ui.entry.get.return_value = draft
            ui._load_saved()
            self.assertEqual(ui.entry.get(), draft)
            ui.entry.insert.assert_not_called()
            ui.entry.delete.assert_not_called()
        ui.entry.get.return_value = ""
        key = Mock(keycode=36)
        bindings = dict(c.args for c in ui.saved_list.bind.call_args_list)
        self.assertNotIn("<<ListboxSelect>>", bindings)
        with patch.object(ui, "_submit") as submit:
            self.assertEqual(bindings["<Return>"](key), "break")
            self.assertEqual(ui._typed(key), "break")
            submit.assert_not_called()
        self.assertEqual(ui.entry.get(), text)
        ui.activity.select.assert_called_with(ui.result_page)
        ui.entry.focus_set.assert_called()
        self.assertFalse(ui.pending)
        self.assertIsNone(ui.current)
        self.keys["<KeyRelease>"](key)
        self.root.after_idle.call_args.args[0]()
        ui._typed(key)
        self.assertEqual(ui.current.text, text)
        self.assertFalse(ui.current.spoken)

    def test_saved_request_uses_guide_and_planner_choices_only_at_submit(self):
        ui = self.saved_draft("Explain this")
        ui._load_saved()
        self.assertEqual(ui.provider, "native")
        self.assertIsNone(ui.current)
        ui._select_mode(True)
        ui.provider_name.set("OpenRouter")
        ui._provider()
        ui.model.set("fixture/current")
        ui.images.set(True)
        ui._images_changed()
        ui._typed()
        self.assertTrue(ui.current.guide and ui.current.images)
        self.assertEqual((ui.current.provider, ui.current.model), ("openrouter", "fixture/current"))
        self.assertEqual(ui.saved, ["Explain this"])

    def test_saved_background_draft_uses_current_editor_and_never_restores_an_old_target(self):
        ui = self.ui
        ui._select_mode(False, True)
        first, second = object(), object()
        ui._event("editors", ui.target_scan, [(first, "Old editor"), (second, "New editor")])
        ui.editor_box.current.return_value = 0
        self.saved_draft("Type edited later")
        ui._load_saved()
        self.assertTrue(ui.background_mode)
        self.assertIsNone(ui.current)
        ui.editor_box.current.return_value = -1
        ui._typed()
        self.assertIsNone(ui.current)
        self.assertEqual(ui.entry.get(), "Type edited later")
        ui.editor_box.current.return_value = 1
        ui.entry.get.return_value = "Type edited now"
        ui._typed()
        self.assertIs(ui.current.target, second)
        self.assertEqual(ui.current.text, "Type edited now")
        self.assertEqual(ui.saved, ["Type edited later"])
        self.minimize.assert_not_called()

    def test_saved_remove_does_not_interrupt_work_or_change_history_and_tray(self):
        ui = self.ui
        ui._submit("Type fixture speech", True)
        job = ui.current
        ui._submit("open notes", False)
        queued = ui.pending[0]
        self.assertFalse(ui.saved)
        ui.tray.update.reset_mock()
        self.saved_draft("stop")
        ui._load_saved()
        self.assertFalse(job.cancel.is_set())
        self.assertIs(ui.current, job)
        self.assertEqual(list(ui.pending), [queued])
        ui.entry.get.return_value = "Type private fixture"
        ui._pin_draft()
        for selection in ((), (-1,), (2,)):
            ui.saved_list.curselection.return_value = selection
            ui._remove_saved()
            self.assertEqual(len(ui.saved), 2)
        ui.saved_list.curselection.return_value = (0,)
        delete = dict(c.args for c in ui.saved_list.bind.call_args_list)["<Delete>"]
        delete(Mock(keycode=119))
        delete(Mock(keycode=119))
        self.assertEqual(ui.saved, ["stop"])
        self.assertEqual(ui.entry.get(), "Type private fixture")
        ui.tray.update.assert_not_called()
        self.finish(job)
        self.assertNotIn("private fixture", repr(ui.tray.mock_calls))
        self.assertNotIn("private fixture", repr(ui.history_list.mock_calls))
        self.assertNotIn("fixture speech", repr(ui.saved_list.mock_calls))
        ui._clear_recent()
        self.assertEqual(ui.saved, ["stop"])
        ui._remove_saved()
        self.assertFalse(ui.saved)
        ui.load_button.configure.assert_called_with(state="disabled")
        ui.remove_button.configure.assert_called_with(state="disabled")

    def test_saved_list_is_compact_and_quit_forgets_pins_and_previews(self):
        ui = self.saved_draft("Type " + "x" * 4000)
        options = self.tk.Listbox.call_args.kwargs
        self.assertEqual(options["width"], 1)
        self.assertLessEqual(options["height"], 4)
        self.assertFalse(options["exportselection"])
        self.assertLess(len(ui.saved_list.insert.call_args.args[1]), 64)
        self.root.minsize.assert_not_called()
        ui._stop()
        self.assertEqual(len(ui.saved), 1)
        self.tray_factory.call_args.args[0]("quit")
        ui._poll()
        self.assertFalse(ui.saved)
        ui.saved_list.delete.assert_called_with(0, "end")
        ui._pin_draft()
        self.assertFalse(ui.saved)
        self.root.destroy.assert_called_once()

    def test_saved_pins_are_forgotten_on_mainloop_exit(self):
        ui = self.saved_draft("Type session fixture")
        with patch.dict(sys.modules, {"tkinter": self.tk}), patch.object(gui, "_Preview", return_value=ui):
            gui.run(ui.desktop)
        self.assertFalse(ui.saved)
        ui.saved_list.delete.assert_called_with(0, "end")

    def test_recent_is_bounded_session_only_and_never_contains_request_or_result(self):
        ui = self.ui
        ui._submit("open calculator", False)
        self.finish(ui.current)
        ui.provider_name.set("OpenAI")
        ui._provider()
        ui.model.set("fixture-model")
        for i in range(10):
            text = "type fixture-content" if i % 2 else "Explain fixture-content"
            ui._submit(text, bool(i % 2))
            job = ui.current
            self.assertNotIn("fixture-", repr(job))
            self.assertNotIn("fixture-", ui._message.call_args.args[1])
            answer = gui.engine.Result("answer", 0, 1, 1, "fixture-reply")
            ui._event("done", job, answer)
            self.assertEqual(job.text, "")
            self.assertEqual(ui._message.call_args.args[1], "fixture-reply")
        self.assertEqual(len(ui.recent), 10)
        self.assertTrue(ui.recent[0].startswith("Voice  ·  Act  ·  Typing  ·  Answer  ·  "))
        self.assertTrue(ui.recent[1].startswith("Typed  ·  Act  ·  Planner request  ·  Answer  ·  "))
        self.assertNotIn("App launch", str(ui.recent))
        self.assertNotIn("fixture-", str(ui.history_list.mock_calls))
        self.assertNotIn("calculator", str(ui.history_list.mock_calls))
        self.assertNotIn("fixture-", repr(ui.tray.mock_calls))
        self.assertNotIn("calculator", repr(ui.tray.mock_calls))
        ui.history_list.insert.assert_called_with("end", *ui.recent)
        ui._close()
        self.assertFalse(ui.recent)
        self.root.destroy.assert_called_once()

    def test_failed_window_handoff_holds_typing_until_review_but_allows_launch_and_guide(self):
        ui = self.ui
        ui._submit("new window", False)
        first = ui.current
        ui._submit("type private fixture", True)
        edit = ui.pending[-1]
        ui._submit("draw a star", False)
        ui._submit("open calculator", False)
        ui._submit("new tab", False, guide_only=True)
        ui._event("done", first, gui.engine.Result("changed", 1, 0, 0, "Check the editor"))
        self.assertEqual(ui.current.text, "draw a star")
        self.assertEqual([j.text for j in ui.pending], ["open calculator", "new tab"])
        self.assertTrue(edit.cancel.is_set())
        self.assertEqual(edit.text, "")
        self.assertEqual(list(ui._held), ["type private fixture"])
        self.assertNotIn("private fixture", repr(ui.recent))
        ui._review_next()
        ui.entry.insert.assert_not_called()
        while ui.current:
            self.finish(ui.current)
        ui._review_next()
        ui.entry.insert.assert_called_once_with(0, "type private fixture")
        self.assertIsNone(ui.current)
        self.assertFalse(ui._held)
        self.thread.assert_not_called()

    def test_failed_draw_before_launch_holds_typing_but_allows_independent_requests(self):
        ui = self.ui
        ui._submit("circle my cursor then open notes", True)
        first = ui.current
        ui._submit("type shopping list", True)
        edit = ui.pending[-1]
        ui._submit("open calculator", True)
        ui._submit("new tab", True, guide_only=True)
        with patch.object(ui, "_draw", side_effect=OSError("fixture")):
            ui._event("draw", first, "pointer")
        self.assertTrue(first.cancel.is_set())
        self.assertTrue(first.draw_done.is_set())
        ui._event("done", first, gui.engine.Result("stopped", 1, 0, 0, "Task stopped."))
        self.assertEqual(list(ui._held), ["type shopping list"])
        self.assertTrue(edit.cancel.is_set())
        self.assertEqual(edit.text, "")
        self.assertEqual(ui.current.text, "open calculator")
        self.assertTrue(ui.pending[0].guide)
        self.assertNotIn("shopping list", repr(ui.recent))

    def test_draw_timeout_before_new_window_holds_edit(self):
        ui = self.ui
        ui._submit("draw a star then new window", True)
        first = ui.current
        ui._submit("type fixture", True)
        desktop = Mock(spec=("active", "identity", "shortcut"))
        desktop.active.return_value = "editor"
        desktop.identity.return_value = (11, 12)
        with patch.object(gui, "time") as clock, patch.object(first.draw_done, "wait", return_value=False):
            clock.monotonic.side_effect = [10, 13]
            gui._execute(desktop, first, ui.events)
        with patch.object(ui, "_draw") as draw:
            ui._poll()
        draw.assert_not_called()
        desktop.shortcut.assert_not_called()
        self.assertIsNone(ui.current)
        self.assertEqual(list(ui._held), ["type fixture"])
        self.assertEqual(ui._message.call_args.args[0], "Drawing unavailable")

    def test_failed_standalone_draw_does_not_hold_typing(self):
        ui = self.ui
        ui._submit("draw a star", True)
        first = ui.current
        ui._submit("type fixture", True)
        with patch.object(ui, "_draw", side_effect=RuntimeError()):
            ui._event("draw", first, "star")
        self.finish(first)
        self.assertFalse(ui._held)
        self.assertEqual(ui.current.text, "type fixture")

    def test_stop_after_failed_draw_clears_backlog_and_does_not_hold_new_work(self):
        ui = self.ui
        ui._submit("draw a star then open notes", True)
        first = ui.current
        ui._submit("type discarded", True)
        with patch.object(ui, "_draw", side_effect=RuntimeError()):
            ui._event("draw", first, "star")
        ui._stop()
        self.assertFalse(ui.pending)
        ui._submit("type fresh", True)
        self.finish(first)
        self.assertFalse(ui._held)
        self.assertEqual(ui.current.text, "type fresh")

    def test_uncertain_edit_does_not_replay_queued_requests_or_override_existing_draft(self):
        ui = self.ui
        ui._submit("type one", False)
        ui._submit("type two", False)
        ui._submit("new tab", False)
        ui._event("done", ui.current, gui.engine.Result("failed", 0, 0, 0, gui.engine.EDIT_WARNING, True))
        self.assertIsNone(ui.current)
        self.assertEqual(len(ui._held), 2)
        self.edit_draft("present")
        ui._review_next()
        ui.entry.insert.assert_not_called()
        ui._stop()
        self.assertFalse(ui._held)
        ui.review_queue.grid_remove.assert_called()

    def test_queued_finishes_publish_newest_codes_once_then_clear_both_views(self):
        ui = self.ui
        ui.tray = tray.QuickTray(self.fail)  # State only. No backend or desktop.
        for request in ("open calculator", "type private-transcript", "new tab", "scroll down"):
            self.assertTrue(ui._submit(request, True))
        jobs = [ui.current, *ui.pending]
        for i, (job, result) in enumerate(zip(jobs, ("sent", "timeout", "changed", "sent"))):
            job.started = 10 - i / 4
            done = ("done", job, gui.engine.Result(result, 1, 0, 0, "private-reply"))
            ui.events.put(done)
            ui.events.put(done)  # Stale duplicate after dispatch of the next job.
        jobs[-1].cancel.set()
        with patch.object(gui, "time") as clock:
            clock.monotonic.return_value = 10.125
            ui._poll()
        self.assertEqual(len(ui.recent), 4)
        state = ui.tray._state
        self.assertFalse(state.busy)
        self.assertEqual(state.recent_count, 4)
        self.assertEqual(state.recent, (tray.RecentTask("scroll", "stopped", 875),
                                        tray.RecentTask("key", "changed", 625),
                                        tray.RecentTask("type", "timeout", 375)))
        self.assertNotIn("private-", repr(state))
        self.assertNotIn("calculator", repr(state))
        ui._clear_recent()
        self.assertFalse(ui.recent)
        self.assertEqual(ui.tray._state.recent, ())
        self.assertEqual(ui.tray._state.recent_count, 0)
        self.assertTrue(ui._submit("save", True))
        self.finish(ui.current)
        self.assertEqual([task.category for task in ui.tray._state.recent], ["key"])

    def test_unrecognized_result_and_drawing_error_keep_details_out_of_tray(self):
        ui = self.ui
        ui._submit("open notes then save", False)
        ui._event("done", ui.current, gui.engine.Result("private-outcome", 0, 0, 0, "private-reply"))
        ui._submit("draw a circle", False)
        ui.current.error = "private-error"
        ui.current.cancel.set()
        self.finish(ui.current)
        tasks = ui.tray.update.call_args.kwargs["recent"]
        self.assertEqual([(t.category, t.outcome) for t in tasks],
                         [("draw", "drawing_error"), ("steps", "finished")])
        self.assertNotIn("private-", repr(ui.tray.mock_calls))
        self.assertNotIn("private-", repr(ui.recent))
        self.assertNotIn("notes", repr(ui.tray.mock_calls))

    def test_web_disclosure_history_and_wayland_exclude_query_and_url(self):
        desktop = Mock(spec=("launch_only", "open_web"))
        desktop.launch_only.return_value = True
        ui = self.preview(desktop)
        self.assertIn("browser", self.ui.notice.get())
        self.assertIn("search engine", self.ui.notice.get())
        for text, destination in (("Open example.org", "requested site"),
                                  ("Open Chrome and search NASA satellite photos.", "Google"),
                                  ("Search YouTube for private fixture", "YouTube")):
            ui.entry.get.return_value = text
            ui._refresh_hint()
            hint = ui.mode_hint.configure.call_args.kwargs["text"]
            self.assertIn("browser", hint)
            self.assertIn(destination, hint)
            self.assertNotIn("private fixture", hint)
            self.assertTrue(ui._submit(text, False))
            self.assertFalse(ui.current.images)
            self.assertFalse(ui.current.needs_minimize(True))
            gui._execute(desktop, ui.current, ui.events)
            ui._poll()
            self.assertIn("Open in browser", ui.recent[0])
            self.assertIn("Sent", ui.recent[0])
        for content in (str(ui.recent), str(ui.tray.mock_calls), str(ui.history_list.mock_calls)):
            self.assertNotIn("NASA", content)
            self.assertNotIn("example.org", content)
            self.assertNotIn("private fixture", content)
        self.assertEqual(desktop.open_web.call_count, 3)
        desktop.launch_only.assert_called_once()
        self.minimize.assert_not_called()

    def test_web_bypasses_missing_model_and_image_opt_in_but_background_refuses(self):
        ui = self.ui
        ui.provider_name.set("OpenRouter")
        ui._provider()
        ui.images.set(True)
        ui._images_changed()
        self.assertTrue(ui._submit("Search Google for private fixture", False))
        self.assertFalse(ui.current.images)
        self.assertNotIn("image_provider", ui.tray.update.call_args.kwargs)
        self.assertIn("Google", ui._message.call_args.args[1])
        self.minimize.assert_not_called()
        self.finish(ui.current)
        ui._select_mode(False, True)
        ui._event("editors", ui.target_scan, [(object(), "Document")])
        ui.editor_box.current.return_value = 0
        self.assertFalse(ui._submit("Search Google for private fixture", False))
        self.assertIsNone(ui.current)

    def test_readiness_keeps_draft_without_minimizing_or_probing(self):
        ui = self.ui
        ui.entry.get.return_value = "Explain this"
        for provider, model, reason in (("Native", "", "Choose a planner"),
                                        ("OpenAI", "", "Choose a model"),
                                        ("OpenRouter", "bad id", "Check the model")):
            ui.provider_name.set(provider)
            ui._provider()
            ui.model.set(model)
            ui._refresh_hint()
            ui._typed()
            self.assertEqual(ui._message.call_args.args[0], reason)
            self.assertEqual(ui._message.call_args.args[1], ui.mode_hint.configure.call_args.kwargs["text"])
        ui.entry.delete.assert_not_called()
        self.thread.assert_not_called()
        self.background.assert_not_called()
        self.minimize.assert_not_called()
        self.assertFalse(ui.desktop.mock_calls)
        self.assertFalse(ui.recent)
        ui.entry.get.return_value = "Open notes"
        ui._typed()
        ui.entry.delete.assert_called_once()
        self.assertFalse(ui.current.images)

    def test_live_run_state_tracks_draft_and_model_edits_without_submitting(self):
        ui = self.ui
        button = ui.run_button.configure
        button.assert_called_with(text="Run  ↵", state="disabled")
        self.edit_draft("Explain fixture-content")
        button.assert_called_with(text="Run  ↵", state="disabled")
        ui.provider_name.set("OpenRouter")
        ui._provider()
        ui.model.set("fixture/model")
        button.assert_called_with(text="Run  ↵", state="normal")
        ui.images.set(True)
        ui._images_changed()
        hint = ui.mode_hint.configure.call_args.kwargs["text"]
        self.assertIn("Window images for OpenRouter and the model provider", hint)
        self.assertNotIn("fixture", hint)
        ui.model.set("invalid id")
        button.assert_called_with(text="Run  ↵", state="disabled")
        self.edit_draft("Open notes then save")
        button.assert_called_with(text="Run  ↵", state="normal")
        self.assertIn("2 local steps", ui.mode_hint.configure.call_args.kwargs["text"])
        self.edit_draft("Type fixture-content")
        ui._select_mode(True)
        button.assert_called_with(text="Guide  ↵", state="normal")
        hint = ui.mode_hint.configure.call_args.kwargs["text"]
        self.assertIn("No actions", hint)
        self.assertIn("Typing", hint)
        self.assertNotIn("fixture-content", hint)
        for invalid in ("", "   ", "x" * 4097):
            self.edit_draft(invalid)
            button.assert_called_with(text="Guide  ↵", state="disabled")
        self.assertIsNone(ui.current)
        self.assertFalse(ui.pending or ui.recent or ui.saved)
        self.thread.assert_not_called()
        self.background.assert_not_called()
        self.minimize.assert_not_called()
        self.assertFalse(ui.desktop.mock_calls)

    def test_live_background_readiness_keeps_stop_available_and_rechecks_at_submit(self):
        ui = self.ui
        ui.one_shot = True
        ui._select_mode(False, True)
        self.edit_draft("Type fixture-content")
        ui.run_button.configure.assert_called_with(text="Append  ↵", state="disabled")
        ui._event("editors", ui.target_scan, [(object(), "Private editor")])
        ui.editor_box.current.return_value = 0
        select = dict(c.args for c in ui.editor_box.bind.call_args_list)["<<ComboboxSelected>>"]
        select(None)
        ui.run_button.configure.assert_called_with(text="Append  ↵", state="normal")
        ui.editor_box.current.return_value = -1
        ui._typed()
        ui.entry.delete.assert_not_called()
        self.assertIsNone(ui.current)
        ui.run_button.configure.assert_called_with(text="Append  ↵", state="disabled")
        ui.editor_box.current.return_value = 0
        ui._submit("type first", False)
        ui.run_button.configure.assert_called_with(text="Append  ↵", state="disabled")
        self.edit_draft("stop")
        ui.run_button.configure.assert_called_with(text="Stop  ↵", state="normal")
        self.assertFalse(ui.current.cancel.is_set())
        self.assertFalse(ui.pending)
        self.thread.assert_not_called()

    def test_live_wayland_gate_preserves_browser_and_guide_exceptions(self):
        ui = self.ui
        ui.launch_only = True
        ui._settings()
        self.edit_draft("New tab")
        ui.run_button.configure.assert_called_with(text="Run  ↵", state="disabled")
        self.cycle(ui.entry)
        ui.output.focus_set.assert_called_once()
        ui.providers.focus_set.assert_not_called()
        self.edit_draft("Search Google for fixture-content")
        ui.run_button.configure.assert_called_with(text="Run  ↵", state="normal")
        self.assertIn("Google", ui.mode_hint.configure.call_args.kwargs["text"])
        self.edit_draft("New tab")
        ui._select_mode(True)
        ui.run_button.configure.assert_called_with(text="Guide  ↵", state="normal")
        self.cycle(ui.entry)
        ui.providers.focus_set.assert_called_once()
        self.assertIsNone(ui.current)
        self.assertFalse(ui.desktop.mock_calls)

    def test_spoken_setup_hint_and_next_result_visible_over_saved_and_history(self):
        ui = self.ui
        for previous in (ui.saved_page, ui.history_page):
            ui.activity.select(previous)
            ui.activity.reset_mock()
            self.assertFalse(ui._submit("Explain this", True))
            ui.activity.select.assert_called_once_with(ui.result_page)
            self.assertEqual(ui._message.call_args.args[0], "Choose a planner")
        self.assertIsNone(ui.current)
        self.assertFalse(ui.recent)
        self.assertFalse(ui.desktop.mock_calls)
        ui.activity.reset_mock()
        self.assertTrue(ui._submit("Open calculator", True, guide_only=True))
        ui.activity.select.assert_called_once_with(ui.result_page)
        self.root.deiconify.assert_not_called()
        self.root.focus_force.assert_not_called()

    def test_spoken_hint_does_not_reopen_hidden_panel(self):
        ui = self.ui
        for state in ("withdrawn", "iconic"):
            self.root.state.return_value = state
            ui.activity.reset_mock()
            self.assertFalse(ui._submit("Explain this", True))
            ui.activity.select.assert_not_called()
            self.root.deiconify.assert_not_called()

    def test_failed_ollama_refresh_keeps_choices_empty_catalog_offers_install(self):
        ui = self.ui
        ui.provider_name.set("Ollama")
        ui._provider()
        ui.model.set("typed")
        ui._models()
        ui._event("models", ui.model_scan, ["small"])
        ui.model_box.configure.assert_any_call(values=("small",))
        ui.model_box.reset_mock()
        ui._models()
        ui._event("models", ui.model_scan, None)
        self.assertIn("reach Ollama", ui.notice.get())
        self.assertFalse(any("values" in c.kwargs for c in ui.model_box.configure.call_args_list))
        self.assertEqual(ui.model.get(), "typed")
        ui._models()
        ui._event("models", ui.model_scan, [])
        ui.model_box.configure.assert_any_call(values=())
        self.assertIn("Download a local model", ui.notice.get())
        self.assertEqual(ui.model.get(), "typed")

    def test_codex_picker_lists_without_selecting_or_starting_a_task(self):
        ui = self.ui
        ui.provider_name.set("Codex")
        ui._provider()
        self.background.assert_not_called()
        ui.scan_models.configure.assert_called_with(state="normal")
        ui._models()
        _, kind, owner, fetch = self.background.call_args.args
        with patch.object(gui, "codex_models", return_value=("mini", "large")) as catalog:
            result = fetch()
            catalog.assert_called_once_with(ui._codex_scan)
        ui._event(kind, owner, result)
        ui.model_box.configure.assert_any_call(values=("mini", "large"))
        self.assertIn("Signed in", ui.notice.get())
        self.assertEqual(ui.model.get(), "")
        self.assertFalse(ui.images.get())
        self.assertIsNone(ui.current)
        self.assertFalse(ui.desktop.mock_calls)
        self.assertIsNone(ui._codex_scan)

    def test_codex_picker_keeps_override_and_drops_old_result(self):
        ui = self.ui
        ui.provider_name.set("Codex")
        ui._provider()
        ui.model.set("existing")
        for result, hint in ((None, "sign in"), ((), "No models listed")):
            ui._models()
            ui._event("models", ui.model_scan, result)
            self.assertIn(hint, ui.notice.get())
            self.assertEqual(ui.model.get(), "existing")
        ui._models()
        old, cancel = ui.model_scan, ui._codex_scan
        ui.provider_name.set("Native")
        ui._provider()
        self.assertTrue(cancel.is_set())
        ui._event("models", old, ("old",))
        self.assertNotIn("Signed in", ui.notice.get())
        self.assertEqual(ui.model.get(), "")
        ui.provider_name.set("Codex")
        ui._provider()
        ui._models()
        cancel = ui._codex_scan
        ui._end_timers()
        self.assertTrue(cancel.is_set())

    def test_late_model_discovery_cannot_overwrite_a_result_or_new_mode(self):
        ui = self.ui
        ui.provider_name.set("Ollama")
        ui._provider()
        ui._models()
        scan = ui.model_scan
        ui._submit("open calculator", False)
        self.finish(ui.current)
        ui._message.reset_mock()
        ui.model_box.reset_mock()
        ui._event("models", scan, ["late"])
        ui._message.assert_not_called()
        ui.model_box.configure.assert_not_called()
        ui._models()
        scan = ui.model_scan
        ui._select_mode(True)
        ui._event("models", scan, [])
        ui._message.assert_not_called()
        self.assertNotIn("Looking for models", ui.notice.get())

    def test_same_editor_required_to_clear_current_selection_after_late_edit(self):
        ui = self.ui
        ui.one_shot = True
        ui._select_mode(False, True)
        ui._event("editors", ui.target_scan, [(object(), "First")])
        ui.editor_box.current.return_value = 0
        self.assertTrue(ui._submit("type first", False))
        first = ui.current
        ui._select_mode(False)
        ui._select_mode(False, True)
        second = object()
        ui._event("editors", ui.target_scan, [(second, "Second")])
        self.finish(first)
        self.assertIs(ui._selected_editor(), second)
        self.assertNotIn("Find editors", ui._message.call_args.args[1])

    def test_tray_foreground_selects_act_and_ignores_superseded_mode_click(self):
        ui = self.ui
        self.assertTrue(self.tray_factory.call_args.kwargs["foreground"])
        emit = self.tray_factory.call_args.args[0]
        ui._select_mode(False, True)
        emit("foreground")
        ui._poll()
        self.assertEqual(ui.selected_mode.get(), "act")
        self.assertFalse(ui.background_mode)
        emit("foreground")
        ui._select_mode(True)
        ui._poll()
        self.assertTrue(ui.guide.get())
        emit("foreground")
        ui._poll()
        self.assertFalse(ui.guide.get())
        self.mic.assert_not_called()
        self.assertIsNone(ui.current)

    def test_inflight_recipient_survives_new_mode_and_leaves_tray_on_completion(self):
        ui = self.ui
        ui.provider_name.set("OpenRouter")
        ui._provider()
        ui.model.set("fake/private-model")
        ui.images.set(True)
        ui._images_changed()
        ui._submit("Explain this", True)
        ui._select_mode(True)
        self.assertFalse(ui.images.get())
        self.assertIn("Current task · Images for OpenRouter and the model provider", ui.notice.get())
        self.assertIn("Images off", ui.notice.get())
        self.assertEqual(ui.tray.update.call_args.kwargs["image_provider"], "openrouter")
        self.assertNotIn("private-model", repr(ui.tray.mock_calls))
        self.finish(ui.current)
        self.assertNotIn("image_provider", ui.tray.update.call_args.kwargs)
        self.assertNotIn("Current task", ui.notice.get())

    def test_stop_error_and_duplicate_completions_are_summarized_once(self):
        ui = self.ui
        ui._submit("open notes then save", True)
        early = ui.current
        ui._submit("save", False)
        ui._stop()
        self.assertFalse(ui.recent)
        self.finish(early)
        self.finish(early)
        ui._submit("draw a circle", False)
        ui._event("done", ui.current, "fixture-error")
        ui._submit("new tab", False)
        ui._event("done", ui.current, gui.engine.Result("changed", 0, 0, 0, "fixture-target"))
        self.assertTrue(all(line.endswith(" s") for line in ui.recent))
        self.assertEqual([line.rsplit("  ·  ", 1)[0] for line in ui.recent], [
            "Typed  ·  Act  ·  Shortcut  ·  Target changed",
            "Typed  ·  Act  ·  Drawing  ·  Check setup",
            "Voice  ·  Act  ·  2 local steps  ·  Stopped",
        ])

    def test_late_stop_shows_edit_warning_but_never_saves_the_text(self):
        ui = self.ui
        ui._submit("type private-content", False)
        job = ui.current
        job.cancel.set()
        ui._event("done", job, gui.engine.Result("sent", 1, 0, 0, "private-reply", typing_started=True))
        ui._message.assert_called_with("Stopped", gui.engine.EDIT_WARNING)
        self.assertIn("Typing  ·  Stopped  ·  ", ui.recent[0])
        self.assertNotIn("private-", str(ui.recent))

    def test_partial_edit_survives_a_later_success_and_never_enters_tray(self):
        ui = self.ui
        ui._submit("type private-request", False)
        first = ui.current
        ui._submit("open calculator", False)
        first.cancel.set()
        ui._event("done", first, gui.engine.Result("sent", 1, 0, 0, "private-body", typing_started=True))
        self.assertIsNotNone(ui.current)
        self.finish(ui.current)
        self.assertTrue(ui._review_edit)
        ui.edit_notice.grid.assert_called()
        self.assertEqual(ui.tray.update.call_args.kwargs["attention"], "edit")
        self.assertNotIn("private-", repr(ui.tray.mock_calls))
        ui._acknowledge_edit()
        self.assertFalse(ui._review_edit)
        ui.edit_notice.grid_remove.assert_called_once()
        self.assertNotIn("attention", ui.tray.update.call_args.kwargs)

    def test_hidden_speech_failure_has_anonymous_tray_status_until_retry(self):
        ui = self.ui
        self.root.state.return_value = "iconic"
        self.assertFalse(ui._submit("explain private-voice", True))
        self.assertEqual(ui.tray.update.call_args.kwargs["attention"], "request")
        self.assertTrue(ui._submit("open calculator", True))
        self.finish(ui.current)
        self.assertNotIn("attention", ui.tray.update.call_args.kwargs)
        ui._mic_off("private-failure")
        self.assertEqual(ui.tray.update.call_args.kwargs["attention"], "voice")
        self.assertNotIn("private-", repr(ui.tray.mock_calls))
        self.root.deiconify.assert_not_called()
        ui._toggle_mic()
        self.assertNotIn("attention", ui.tray.update.call_args.kwargs)

    def test_unverified_outcome_is_visible_in_history(self):
        ui = self.ui
        ui._submit("new tab", False)
        ui._event("done", ui.current, gui.engine.Result("unverified", 1, 0, 0, "Check the tab"))
        ui._message.assert_called_with("Check result", "Check the tab")
        self.assertIn("Check result", ui.recent[0])

    def test_timeout_label_in_result_and_recent_excludes_request_and_reply(self):
        ui = self.ui
        ui._submit("type fixture-content", False)
        ui._event("done", ui.current, gui.engine.Result("timeout", 0, 0, 0, "fixture-reply"))
        ui._message.assert_called_with("Timed out", "fixture-reply")
        self.assertIn("Typing  ·  Timed out  ·  ", ui.recent[0])
        self.assertNotIn("fixture-", str(ui.recent))

    def test_quick_navigation_and_clear_do_not_replay_or_interrupt(self):
        ui = self.ui
        ui._submit("new tab", True)
        self.finish(ui.current)
        ui._submit("scroll down", True)
        running = ui.current
        ui._submit("save", False)
        with patch.object(ui, "_submit") as submit:
            self.assertEqual(self.keys["<Alt-r>"](None), "break")
            ui.activity.select.assert_called_with(ui.history_page)
            ui.history_list.focus_set.assert_called_once()
            ui.history_list.bind.assert_not_called()
            ui._clear_recent()
            self.assertFalse(ui.recent)
            ui.clear_recent.configure.assert_called_with(state="disabled")
            self.assertEqual(self.keys["<Control-l>"](None), "break")
            ui.activity.select.assert_called_with(ui.result_page)
            ui._example("Open notes")
            ui.entry.insert.assert_called_once_with(0, "Open notes")
            submit.assert_not_called()
        self.assertIs(running, ui.current)
        self.assertFalse(running.cancel.is_set())
        self.assertEqual([job.text for job in ui.pending], ["save"])
        self.thread.assert_not_called()

    def test_result_supports_keyboard_traversal_in_both_directions(self):
        bindings = dict(c.args for c in self.ui.output.bind.call_args_list)
        event = Mock(widget=self.ui.output)
        self.assertEqual(bindings["<Tab>"](event), "break")
        self.ui.output.tk_focusNext.return_value.focus_set.assert_called_once()
        self.assertEqual(bindings["<Shift-Tab>"](event), "break")
        self.ui.output.tk_focusPrev.return_value.focus_set.assert_called_once()
        self.assertIsNone(self.ui.current)

    def test_f6_moves_both_ways_without_running_or_changing_setup(self):
        ui = self.ui
        self.edit_draft("Explain fixture-content")
        ui.provider_name.set("OpenAI")
        ui._provider()
        ui.entry.focus_set.reset_mock()
        self.cycle(ui.entry)
        ui.model_box.focus_set.assert_called_once()
        self.cycle(ui.model_box)
        ui.output.focus_set.assert_called_once()
        ui.activity.select.assert_called_with(ui.result_page)
        self.cycle(ui.output)
        ui.entry.focus_set.assert_called_once()
        self.cycle(ui.entry, reverse=True)
        self.cycle(ui.output, reverse=True)
        self.cycle(ui.model_box, reverse=True)
        self.assertEqual(ui.model_box.focus_set.call_count, 2)
        self.assertEqual(ui.output.focus_set.call_count, 2)
        self.assertEqual(ui.entry.focus_set.call_count, 2)
        self.assertFalse(ui.images.get() or ui.guide.get() or ui.background_mode)
        self.assertEqual(ui.entry.get(), "Explain fixture-content")
        self.assertEqual(ui.provider, "openai")
        self.assertIsNone(ui.current)
        ui._message.assert_not_called()
        self.background.assert_not_called()
        self.thread.assert_not_called()
        self.mic.assert_not_called()

    def test_f6_skips_locked_setup_and_preserves_history_and_current_task(self):
        ui = self.ui
        ui._select_mode(False, True)
        self.cycle(ui.entry)
        ui.editor_box.focus_set.assert_not_called()
        ui._event("editors", ui.target_scan, [(object(), "Editor")])
        self.cycle(ui.entry)
        ui.editor_box.focus_set.assert_called_once()
        ui.editor_box.current.return_value = 0
        ui._submit("type first", False)
        ui._show_recent()
        self.cycle(ui.history_list)
        ui.activity.select.assert_called_with(ui.result_page)
        self.cycle(ui.output, reverse=True)
        ui.entry.focus_set.assert_called()
        ui.editor_box.focus_set.assert_called_once()
        ui.providers.focus_set.assert_not_called()
        self.assertFalse(ui.current.cancel.is_set())
        self.assertFalse(ui.recent or ui.pending)
        self.background.assert_called_once()
        self.thread.assert_not_called()

    def test_f6_ignores_modifiers_and_auto_repeat_across_focus_changes(self):
        ui = self.ui
        press = self.keys["<F6>"]
        self.assertIsNone(press(Mock(widget=ui.entry, keycode=72, state=4)))
        ui.providers.focus_set.assert_not_called()
        press(Mock(widget=ui.entry, keycode=72, state=0))
        press(Mock(widget=ui.providers, keycode=72, state=0))
        ui.providers.focus_set.assert_called_once()
        ui.output.focus_set.assert_not_called()
        self.assertIsNone(ui.current)

    def test_mode_switch_is_direct_and_preserves_each_accepted_job(self):
        ui = self.ui
        choices = {c.kwargs["text"]: c.kwargs for c in self.tk.Radiobutton.call_args_list}
        self.assertEqual(set(choices), {"Act", "Guide only", "Background"})
        self.assertTrue(all(c["takefocus"] for c in choices.values()))
        ui.provider_name.set("Codex")
        ui._provider()
        ui.images.set(True)
        choices["Act"]["command"]()
        self.assertTrue(ui.images.get())
        ui._submit("Explain this", True)
        first = ui.current
        self.assertEqual(self.keys["<Alt-g>"](None), "break")
        self.assertFalse(ui.images.get())
        self.assertTrue(first.images and not first.guide)
        ui._submit("new tab", False)
        self.assertEqual(self.keys["<Alt-a>"](None), "break")
        ui._submit("save", True)
        self.assertEqual([job.guide for job in ui.pending], [True, False])
        self.assertEqual(ui.provider, "codex")
        self.finish(first)
        self.assertTrue(ui.current.guide)
        self.minimize.assert_not_called()
        ui._event("done", ui.current, gui.engine.Result("guide", 0, 0, 0, "Preview"))
        self.assertIn("Typed  ·  Guide  ·  Shortcut", ui.recent[0])
        self.assertFalse(ui.current.guide)
        self.background.assert_not_called()
        self.mic.assert_not_called()

    def test_guide_is_local_without_setup_but_planner_keeps_focus_guard(self):
        ui = self.ui
        ui.guide.set(True)
        self.tk.Radiobutton.call_args_list[0].kwargs["command"]()
        ui.run_button.configure.assert_called_with(text="Guide  ↵", state="disabled")
        ui._submit("open notes", False)
        self.assertTrue(ui.current.guide)
        self.minimize.assert_not_called()
        self.finish(ui.current)
        ui.provider_name.set("Codex")
        ui._provider()
        ui._submit("Explain this", False)
        self.minimize.assert_called_once_with(self.root)
        self.assertTrue(ui.current.guide)

    def test_choosing_live_requires_idle_and_retires_the_old_listen_button(self):
        ui = self.ui
        live = self.guard(live_input, "Microphone")
        self.assertEqual(ui.speech_choice, gui.SpeechChoice())
        old = ui.tray_epoch["mic"]
        paid = gui.SpeechChoice(True, gui.MODELS[0], "cedar")
        self.assertTrue(ui._apply_speech_choice(paid))
        self.assertIn("OpenAI", ui.notice.get())
        self.assertIn("paid", tray._State(live=True).mic_label)
        self.assertNotEqual("Listen", tray._State(live=True).mic_label)
        self.assertTrue(ui.tray.update.call_args.kwargs["live"])
        ui._event("tray", old, "mic")
        self.assertIsNone(ui.mic)
        self.mic.assert_not_called()
        live.assert_not_called()
        ui._toggle_mic()
        live.assert_called_once()
        self.assertFalse(ui._apply_speech_choice(gui.SpeechChoice()))
        self.assertEqual(ui.speech_choice, paid)
        ui._toggle_mic()
        self.assertFalse(ui._apply_speech_choice(gui.SpeechChoice()))
        ui._event("muted", ui.mute_token, None)
        self.assertIn("GPT Live", ui.voice_state.get())
        ui._submit("open notes", True)
        self.assertFalse(ui._apply_speech_choice(gui.SpeechChoice()))
        ui._stop()
        self.finish(ui.current)
        self.assertTrue(ui._apply_speech_choice(gui.SpeechChoice()))
        self.assertNotIn("GPT Live", ui.voice_state.get())
        self.assertNotIn("live", ui.tray.update.call_args.kwargs)

    def test_live_partials_have_no_actions_or_history_and_expire_with_capture(self):
        ui = self.ui
        live = self.guard(live_input, "Microphone")
        self.assertTrue(ui._apply_speech_choice(gui.SpeechChoice(live=True)))
        ui._toggle_mic()
        callbacks = live.call_args.kwargs
        ui._event("voice", ui.voice_token, "Listening")
        callbacks["on_partial"]("open notes")
        ui._event(*ui.events.get_nowait())
        self.assertIn("open notes", ui.voice_state.get())
        self.assertFalse(ui.current or ui.pending or ui.recent)
        callbacks["on_text"]("new tab")
        ui._event(*ui.events.get_nowait())
        self.assertNotIn("open notes", ui.voice_state.get())
        self.assertEqual(ui.current.text, "new tab")
        self.finish(ui.current)
        ui._toggle_mic()
        ui._event("muted", ui.mute_token, None)
        ui._toggle_mic()
        ui._event("voice", ui.voice_token, "Listening")
        callbacks["on_partial"]("old session")
        callbacks["on_text"]("open notes")
        ui._event(*ui.events.get_nowait())
        ui._event(*ui.events.get_nowait())
        self.assertFalse(ui.current or ui.pending)
        self.assertNotIn("old session", ui.voice_state.get())
        self.assertNotIn("old session", str(ui.recent))

    def test_live_turn_identity_retires_queued_previews_but_keeps_both_finals(self):
        ui = self.ui
        live = self.guard(live_input, "Microphone")
        self.assertTrue(ui._apply_speech_choice(gui.SpeechChoice(live=True)))
        ui._toggle_mic()
        hooks = live.call_args.kwargs
        ui._event("voice", ui.voice_token, "Listening")
        start = hooks["text_callback_for_turn"]
        preview = hooks["on_partial"]
        first = start()
        preview("first fragment")
        ui._poll()
        self.assertIn("first fragment", ui.voice_state.get())
        preview("stale fragment")
        second = start()
        ui._poll()
        self.assertNotIn("fragment", ui.voice_state.get())
        preview("different words")
        first("open notes")
        ui._poll()
        self.assertEqual(ui.current.text, "open notes")
        self.assertIn("different words", ui.voice_state.get())
        second("new tab")
        ui._poll()
        self.assertEqual(ui.pending[0].text, "new tab")
        self.assertNotIn("different words", ui.voice_state.get())

    def test_single_edit_stops_and_blocks_paid_mic_before_another_capture(self):
        ui = self.ui
        live = self.guard(live_input, "Microphone")
        self.assertTrue(ui._apply_speech_choice(gui.SpeechChoice(live=True)))
        ui.one_shot = True
        ui._select_mode(False, True)
        ui._event("editors", ui.target_scan, [(object(), "Practice")])
        ui.editor_box.current.return_value = 0
        ui._toggle_mic()
        live.assert_called_once()
        live.call_args.kwargs["on_text"]("type hello")
        ui._poll()
        self.assertIsNotNone(ui.current)
        self.assertIsNone(ui.mic)
        ui._event("muted", ui.mute_token, None)
        ui._start_mic(hold="f8")
        ui._toggle_mic()
        live.assert_called_once()
        self.assertEqual(ui._message.call_args.args[0], "Finishing edit")

    def test_changing_planner_resets_only_hosted_speech(self):
        ui = self.ui
        self.assertTrue(ui._apply_speech_choice(gui.SpeechChoice(True, gui.MODELS[0])))
        for planner in ("Ollama", "Native", "OpenRouter", "Codex"):
            self.assertTrue(ui._apply_speech_choice(gui.SpeechChoice(True, gui.MODELS[0])))
            ui.provider_name.set(planner)
            ui._provider()
            self.assertEqual(ui.speech_choice, gui.SpeechChoice())
            self.assertNotIn("Paid speech", ui.notice.get())
        self.assertTrue(ui._apply_speech_choice(gui.SpeechChoice(live=True, reply="system")))
        ui.provider_name.set("Native")
        ui._provider()
        self.assertEqual(ui.speech_choice, gui.SpeechChoice(reply="system"))
        self.assertFalse(ui._apply_speech_choice(gui.SpeechChoice(reply="unknown")))
        self.assertFalse(ui._apply_speech_choice(gui.SpeechChoice(voice="unknown")))
        self.assertEqual(ui.speech_choice.reply, "system")

    def test_only_matching_reply_success_clears_a_displayed_failure(self):
        ui = self.ui
        replies = ui.spoken_replies = Mock()
        self.assertTrue(ui._apply_speech_choice(gui.SpeechChoice(True, gui.MODELS[0])))

        def start_reply():
            ui._speak_status("guide")
            return replies.play.call_args.args[3]

        delayed = start_reply()
        failed = start_reply()
        failed("Audio output unavailable.")
        ui._poll()
        retry = start_reply()
        delayed("Spoken reply finished.")
        ui._poll()
        self.assertEqual(ui.voice_state.get(), "Audio output unavailable.")
        retry("Spoken reply finished.")
        ui._poll()
        self.assertEqual(ui.voice_state.get(), "GPT Live · OpenAI API · Microphone off")

        failed = start_reply()
        failed("Could not play the spoken reply.")
        ui._poll()
        retry = start_reply()
        ui._devices()
        ui._event("devices", ui.device_scan, [])
        retry("Spoken reply finished.")
        ui._poll()
        self.assertEqual(ui.voice_state.get(), "No extra inputs found.")

    def test_spoken_status_does_not_read_app_text_or_user_content_to_a_provider(self):
        ui = self.ui
        replies = ui.spoken_replies = Mock()
        self.assertTrue(ui._apply_speech_choice(gui.SpeechChoice(reply=gui.MODELS[0], voice="cedar")))
        ui._submit("open notes", True)
        ui._submit("open notes", True)
        self.finish(ui.current)
        replies.play.assert_not_called()
        ui._event("done", ui.current, gui.engine.Result("answer", 1, 0, 0, "not for upload"))
        replies.play.assert_called_once()
        line, route, voice, callback = replies.play.call_args.args
        self.assertEqual((line, route, voice), ("Your answer is ready.", gui.MODELS[0], "cedar"))
        replies.stop.reset_mock()
        ui._toggle_mic()
        replies.stop.assert_called_once()
        ui._event("voice", ui.voice_token, "Listening")
        callback("old audio error")
        ui._event(*ui.events.get_nowait())
        self.assertEqual(ui.voice_state.get(), "Listening")
        ui._submit("open notes", True)
        self.finish(ui.current)
        replies.play.assert_called_once()
        ui._toggle_mic()
        ui._event("muted", ui.mute_token, None)
        ui._submit("open notes", True)
        job = ui.current
        ui._stop()
        self.finish(job)
        replies.play.assert_called_once()

    def test_mic_shortcut_status_and_buffered_speech_cannot_escalate(self):
        ui = self.ui
        self.keys["<Alt-g>"](None)
        self.assertEqual(self.keys["<Alt-m>"](None), "break")
        token = ui.voice_token
        self.root.title.assert_called_with("Cloudy · Starting mic")
        ui._event("voice", token, "Listening")
        self.root.title.assert_called_with("Cloudy · Listening · Guide only")
        say = self.mic.call_args.kwargs["on_text"]
        say("open notes")
        self.keys["<Alt-a>"](None)
        self.root.title.assert_called_with("Cloudy · Listening · Act")
        self.assertIs(token, ui.voice_token)
        ui._event(*ui.events.get_nowait())
        self.assertTrue(ui.current.guide)
        say("new tab")
        ui._event(*ui.events.get_nowait())
        self.assertFalse(ui.pending[0].guide)
        self.keys["<Alt-m>"](None)
        self.root.title.assert_called_with("Cloudy · Muting mic")
        self.keys["<Alt-m>"](None)
        self.mic.assert_called_once()
        ui._event("muted", None, None)
        ui._event("voice", token, "Listening")
        ui._event("guide_speech", token, "open notes")
        self.root.title.assert_called_with("Cloudy · Mic off")
        self.assertEqual(len(ui.pending), 1)
        self.assertFalse(ui.current.cancel.is_set())

    def test_wayland_shows_actual_limits_and_requires_explicit_guide(self):
        desktop = Mock(spec=("launch_only",))
        desktop.launch_only.return_value = True
        ui = self.preview(desktop)
        self.assertIn("Wayland", ui.notice.get())
        ui.providers.configure.assert_called_with(state="disabled")
        for text in ("new tab", "open notes then save", "Explain this"):
            self.assertFalse(ui._submit(text, False))
        self.assertFalse(ui.guide.get())
        self.assertIsNone(ui.current)
        self.minimize.assert_not_called()
        self.thread.assert_not_called()
        ui._select_mode(True)
        ui.providers.configure.assert_called_with(state="readonly")
        self.assertIsNone(ui.current)
        ui.provider_name.set("Codex")
        ui._provider()
        ui.images.set(True)
        ui._notice()
        self.assertIn("one window", ui.notice.get())
        self.assertTrue(ui._submit("Explain this", False))
        self.assertTrue(ui.current.guide and ui.current.images)
        self.minimize.assert_not_called()
        ui._select_mode(False)
        self.assertFalse(ui.images.get())
        self.assertTrue(ui._submit("open calculator", True))
        self.assertTrue(ui._submit("draw an arrow", True))
        self.assertFalse(any(job.images or job.guide for job in ui.pending))
        self.assertEqual(desktop.mock_calls, [call.launch_only()])

    def test_tray_only_enqueues_actions_and_receives_flags_and_counts(self):
        ui = self.ui
        emit = self.tray_factory.call_args.args[0]
        emit("guide")
        emit("mic")
        self.assertFalse(ui.guide.get())
        self.mic.assert_not_called()
        ui._poll()
        self.assertTrue(ui.guide.get())
        self.mic.assert_called_once()
        ui.tray.update.assert_called_with(listening=False, guide=True, busy=False, recent=(), background=False)
        ui._event("voice", ui.voice_token, "Listening")
        ui.tray.update.assert_called_with(listening=True, guide=True, busy=False, recent=(), background=False)
        ui._submit("type synthetic-content", True)
        first = ui.current
        ui.tray.update.assert_called_with(listening=True, guide=True, busy=True, recent=(), background=False)
        emit("guide")
        ui._poll()
        self.assertTrue(first.guide)
        self.assertFalse(ui.guide.get())
        first.started = 10
        with patch.object(gui, "time") as clock:
            clock.monotonic.return_value = 11.25
            ui._event("done", first, gui.engine.Result("guide", 0, 0, 0, "synthetic-result"))
        ui.tray.update.assert_called_with(listening=True, guide=False, busy=False,
                                          recent=(tray.RecentTask("type", "guide", 1250),), background=False)
        self.assertNotIn("synthetic", repr(ui.tray.mock_calls))
        self.assertNotIn("Typing", repr(ui.tray.mock_calls))
        ui._clear_recent()
        ui.tray.update.assert_called_with(listening=True, guide=False, busy=False, recent=(), background=False)
        ui._submit("save", True)
        ui._submit("open calculator", False)
        emit("stop")
        ui._poll()
        self.assertTrue(ui.current.cancel.is_set())
        self.assertFalse(ui.pending)
        self.assertIsNone(ui.mic)
        self.minimize.assert_not_called()

    def test_tray_show_and_quit_never_submit_or_honor_late_events(self):
        emit = self.tray_factory.call_args.args[0]
        self.root.state.return_value = "iconic"
        emit("show")
        self.root.deiconify.assert_not_called()
        self.ui._poll()
        self.root.deiconify.assert_called_once()
        self.root.lift.assert_called_once()
        self.root.focus_force.assert_not_called()
        self.root.destroy.side_effect = lambda: self.ui.tray.stop.assert_called_once()
        for event in ("quit", "mic", "show", "guide", "quit"):
            emit(event)
        self.ui._poll()
        self.ui._close()
        self.root.destroy.assert_called_once()
        self.root.lift.assert_called_once()
        self.mic.assert_not_called()
        self.thread.assert_not_called()
        self.assertFalse(self.ui.guide.get())

    def test_missing_optional_tray_does_not_block_the_window(self):
        self.ui.tray.start.return_value = False
        with patch.dict(sys.modules, {"tkinter": self.tk}), \
             patch.object(gui, "_Preview", return_value=self.ui):
            gui.run(self.ui.desktop)
        self.ui.tray.start.assert_called_once()
        self.tk.Tk.return_value.mainloop.assert_called_once()
        self.ui.tray.stop.assert_called_once()
        self.mic.assert_not_called()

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

    def test_minimize_waits_for_tk_and_windows_then_dispatches_only_once(self):
        window = Mock()
        window.ready.side_effect = [False, True]
        self.minimize.side_effect = None
        self.minimize.return_value = window
        self.root.state.return_value = "zoomed"
        self.ui._submit("save", False)
        self.root.after.call_args.args[1]()
        window.ready.assert_not_called()
        self.root.state.return_value = "iconic"
        self.root.after.call_args.args[1]()
        self.thread.assert_not_called()
        delay, check = self.root.after.call_args.args
        self.assertGreater(delay, 0)
        check()
        check()
        self.minimize.assert_called_once_with(self.root)
        self.thread.return_value.start.assert_called_once()
        self.finish(self.ui.current)
        self.root.after_idle.call_args.args[0]()
        window.restore.assert_called_once_with(self.root)
        self.root.deiconify.assert_not_called()
        self.root.lift.assert_not_called()
        self.root.focus_force.assert_not_called()

    def test_tk_minimize_deadline_rejects_late_readiness_without_dispatch(self):
        self.minimize.side_effect = lambda root: None
        with patch.object(gui.time, "monotonic", return_value=10.0) as clock:
            self.ui._submit("save", False)
            self.root.after.call_args.args[1]()
            retry = self.root.after.call_args.args[1]
            clock.return_value += gui._MINIMIZE_TIMEOUT + 1
            self.root.state.return_value = "iconic"
            retry()
        self.assertIsNone(self.ui.current)
        self.assertEqual(self.ui._message.call_args.args[0], "Check setup")
        self.assertEqual(self.root.after.call_count, 2)
        self.minimize.assert_called_once_with(self.root)
        self.thread.assert_not_called()
        self.root.after_idle.call_args.args[0]()
        self.root.deiconify.assert_called_once()

    def test_still_visible_stops_polling_and_does_not_restore(self):
        self.minimize.side_effect = lambda root: None
        self.ui._submit("save", False)
        with patch.object(gui.time, "monotonic", return_value=self.ui.current.minimize_deadline):
            self.root.after.call_args.args[1]()
        self.assertIsNone(self.ui.current)
        self.root.after.assert_called_once()
        self.root.after_idle.call_args.args[0]()
        self.root.deiconify.assert_not_called()
        self.thread.assert_not_called()

    def test_stop_during_window_poll_ignores_late_check_and_preserves_next_job(self):
        ui = self.ui
        self.minimize.side_effect = lambda root: None
        self.root.after.side_effect = ["start", "retry", "next"]
        ui._submit("save", False)
        first = ui.current
        self.root.after.call_args.args[1]()
        stale = self.root.after.call_args.args[1]
        ui._submit("type discard", False)
        ui._stop()
        self.root.after_cancel.assert_called_with("retry")
        self.assertTrue(first.cancel.is_set())
        self.assertIsNone(ui.current)
        self.assertFalse(ui.pending)
        self.assertEqual(ui._message.call_args.args[0], "Stopped")
        self.root.state.return_value = "iconic"
        ui._submit("new tab", False)
        next_job = ui.current
        self.root.state.reset_mock()
        stale()
        self.root.after_idle.call_args.args[0]()
        self.root.state.assert_not_called()
        self.root.deiconify.assert_not_called()
        self.thread.assert_not_called()
        self.assertIs(ui.current, next_job)
        self.root.after.call_args.args[1]()
        self.thread.return_value.start.assert_called_once()
        self.assertIs(self.thread.call_args.kwargs["args"][1], next_job)

    def test_stop_before_tk_observes_native_minimize_restores_without_activation(self):
        user = Mock()
        user.GetAncestor.return_value = 41
        user.GetWindowThreadProcessId.return_value = threading.get_native_id()
        user.IsIconic.return_value = 1
        with patch.object(ctypes, "WinDLL", create=True, return_value=user):
            self.minimize.side_effect = gui._WindowsWindow
            self.ui._submit("save", False)
            stale = self.root.after.call_args.args[1]
            self.ui._stop()
            self.assertEqual(self.root.state.return_value, "normal")
            self.root.after_idle.call_args.args[0]()
            stale()
        user.ShowWindowAsync.assert_called_once_with(41, 4)
        self.root.deiconify.assert_not_called()
        self.thread.assert_not_called()

    def test_stop_during_readiness_check_cannot_restart_poll_or_start_worker(self):
        self.ui._submit("save", False)
        window = self.ui._windows_window = Mock()
        window.ready.side_effect = lambda root: self.ui._stop()
        self.root.after.call_args.args[1]()
        self.assertIsNone(self.ui.current)
        self.assertEqual(self.ui._message.call_args.args[0], "Stopped")
        self.root.after.assert_called_once()
        self.thread.assert_not_called()

    def test_exit_cancels_window_poll_and_discards_late_callbacks(self):
        ui = self.ui
        self.minimize.side_effect = lambda root: None
        self.root.after.side_effect = ["start", "retry"]
        ui._submit("save", False)
        job = ui.current
        self.root.after.call_args.args[1]()
        stale = self.root.after.call_args.args[1]
        ui._close()
        self.root.after_cancel.assert_any_call("retry")
        self.assertTrue(job.cancel.is_set())
        self.root.reset_mock()
        stale()
        ui._poll()
        self.finish(job)
        self.assertFalse(self.root.mock_calls)
        self.thread.assert_not_called()

    def test_mainloop_exit_ignores_pending_restore_even_if_tk_already_destroyed(self):
        ui = self.ui
        ui._submit("save", False)
        self.finish(ui.current)
        restore = self.root.after_idle.call_args.args[0]
        self.root.after_cancel.side_effect = self.tk.TclError()
        with patch.dict(sys.modules, {"tkinter": self.tk}), patch.object(gui, "_Preview", return_value=ui):
            gui.run(ui.desktop)
        self.root.reset_mock()
        restore()
        self.assertFalse(self.root.mock_calls)

    def test_visible_again_before_dispatch_never_reminimizes_or_steals_focus(self):
        self.root.state.return_value = "iconic"
        self.ui._submit("save", False)
        self.root.state.return_value = "normal"
        self.root.after.call_args.args[1]()
        self.assertIsNone(self.ui.current)
        self.minimize.assert_not_called()
        self.thread.assert_not_called()
        self.root.after_idle.assert_not_called()
        self.root.deiconify.assert_not_called()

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
        # A foreground key needs a minimize and subsequent restore. Drawing
        # no longer sends the window to the background.
        self.ui._submit("press tab", False)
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

    def test_voice_waits_for_signal_and_recovers_without_restarting(self):
        ui = self.ui
        ui._toggle_mic()
        events = self.mic.call_args.kwargs
        events["on_status"]("Preparing local speech")
        events["on_level"](0.0)
        ui._poll()
        self.assertFalse(ui.listening)
        self.root.title.assert_called_with("Cloudy · Starting mic")
        events["on_status"]("Listening")
        ui._poll()
        self.assertTrue(ui.listening)
        warning = "No microphone signal. Speak or check mute and input selection."
        events["on_status"](warning)
        events["on_status"]("Incomplete request skipped. Still listening.")
        ui._poll()
        self.assertEqual(ui.voice_state.get(), warning)
        self.root.title.assert_called_with("Cloudy · No mic signal")
        self.assertFalse(ui.tray.update.call_args.kwargs["listening"])
        ui.level.configure.assert_called_with(value=0)
        events["on_status"]("Listening")
        ui._poll()
        self.root.title.assert_called_with("Cloudy · Listening · Act")
        self.assertTrue(ui.tray.update.call_args.kwargs["listening"])
        self.mic.assert_called_once()

    def test_f8_freezes_guide_and_commits_one_final_after_worker_exit(self):
        ui = self.ui
        ui._select_mode(True)
        key = Mock(keycode=74, state=0)
        mic = self.mic.return_value
        handle = object()
        callbacks = []

        def begin():
            callbacks.append(self.mic.call_args.kwargs["text_callback_for_turn"]())
            return handle

        mic.begin_push_to_talk.side_effect = begin
        press = self.keys["<KeyPress-F8>"]
        self.assertEqual(press(key), "break")
        press(key)
        self.keys["<KeyRelease>"](key)
        repeat_release = self.root.after_idle.call_args.args[0]
        press(key)
        repeat_release()
        mic.end_push_to_talk.assert_not_called()
        mic.start.assert_not_called()
        mic.begin_push_to_talk.assert_called_once()
        callbacks[0]("save")  # Nothing commits before a matching release.
        ui._select_mode(False)
        self.keys["<KeyRelease>"](key)
        release = self.root.after_idle.call_args.args[0]
        release()
        release()
        mic.end_push_to_talk.assert_called_once_with(handle)
        self.assertFalse(ui.listening)
        self.assertEqual(ui.tray.update.call_args.kwargs["mic_status"], "finishing")
        notify = self.mic.call_args.kwargs["on_status"]
        notify("Listening")
        notify("Transcribing push-to-talk.")
        callbacks[0]("open notes")
        mic.is_running = False
        notify("Push-to-talk finished.")
        callbacks[0]("new tab")
        ui._poll()
        self.assertTrue(ui.current.guide and ui.current.spoken)
        self.assertEqual(ui.current.text, "open notes")
        self.assertIsNone(ui.mic)
        self.assertFalse(ui.pending)
        self.minimize.assert_not_called()
        self.assertFalse(ui.listening)

    def test_hold_button_release_uses_foreground_without_editing_draft(self):
        ui = self.ui
        button = ui.hold_button
        bindings = dict(c.args for c in button.bind.call_args_list)
        event = Mock(widget=button, x=4, y=5)
        button.winfo_width.return_value = 100
        button.winfo_height.return_value = 30
        ui.entry.get.return_value = "draft"
        bindings["<ButtonPress-1>"](event)
        final = self.mic.call_args.kwargs["text_callback_for_turn"]()
        self.mic.return_value.end_push_to_talk.side_effect = lambda token: (final("save"), True)[1]
        bindings["<ButtonRelease-1>"](event)
        ui._poll()
        self.assertTrue(ui.current.spoken)
        self.assertEqual(ui.current.text, "save")
        self.minimize.assert_called_once_with(self.root)
        ui.entry.delete.assert_not_called()

    def test_hold_cancel_on_focus_loss_stop_or_drag_out_discards_final(self):
        ui = self.ui
        button = ui.hold_button
        bindings = dict(c.args for c in button.bind.call_args_list)
        for action in ("focus", "unmap", "stop", "drag"):
            with self.subTest(action=action):
                event = Mock(widget=button, x=-1, y=0)
                bindings["<ButtonPress-1>"](event)
                callback = self.mic.call_args.kwargs["text_callback_for_turn"]()
                if action == "stop":
                    ui._end_hold("button")
                    callback("open notes")
                    ui._stop()
                elif action in ("focus", "unmap"):
                    self.keys["<FocusOut>" if action == "focus" else "<Unmap>"](Mock(widget=self.root))
                bindings["<ButtonRelease-1>"](event)
                callback("open notes")
                ui._event("muted", ui.mute_token, None)
                ui._poll()
                self.assertIsNone(ui.mic)
                self.assertIsNone(ui.current)
                self.assertFalse(ui.pending)
        self.mic.return_value.end_push_to_talk.assert_called_once()
        self.thread.assert_not_called()

    def test_hold_respects_continuous_mic_and_modified_keys(self):
        ui = self.ui
        press = self.keys["<KeyPress-F8>"]
        press(Mock(keycode=74, state=4))
        self.mic.assert_not_called()
        self.assertNotIn("<KeyPress-space>", self.keys)
        ui._toggle_mic()
        token = ui.voice_token
        press(Mock(keycode=74, state=0))
        ui._hold_press(None)
        self.mic.return_value.begin_push_to_talk.assert_not_called()
        self.assertIs(ui.voice_token, token)
        self.background.assert_not_called()

    def test_hold_failure_does_not_fall_back_to_continuous_or_submit(self):
        ui = self.ui
        mic = self.mic.return_value
        mic.begin_push_to_talk.return_value = None
        ui._hold_press(None)
        self.assertIsNone(ui.mic)
        ui._event("muted", ui.mute_token, None)
        mic.begin_push_to_talk.return_value = object()
        mic.end_push_to_talk.return_value = False
        ui._hold_press(None)
        ui._end_hold("button")
        self.mic.call_args.kwargs["on_text"]("save")
        ui._poll()
        mic.start.assert_not_called()
        self.assertIsNone(ui.current)
        self.assertIsNone(ui.mic)

    def test_alt_m_and_return_ignore_key_repeat_until_release(self):
        ui = self.ui
        toggle = self.keys["<Alt-m>"]
        event = Mock(keycode=58)
        toggle(event)
        toggle(event)
        self.assertIsNotNone(ui.mic)
        self.keys["<KeyRelease>"](event)
        self.root.after_idle.call_args.args[0]()
        toggle(event)
        self.assertIsNone(ui.mic)
        self.mic.assert_called_once()
        ui.entry.get.return_value = "Open notes"
        ui._typed(Mock(keycode=36))
        ui._typed(Mock(keycode=36))
        self.assertFalse(ui.pending)
        ui.entry.delete.assert_called_once()

    def test_reconnecting_clears_listening_until_fresh_signal(self):
        ui = self.ui
        ui._toggle_mic()
        token = ui.voice_token
        callbacks = self.mic.call_args.kwargs
        emit = self.tray_factory.call_args.args[0]
        callbacks["on_status"]("Listening")
        callbacks["on_level"](.8)
        ui._poll()
        ui.level.configure.assert_called_with(value=.8)
        for status in ("Reconnecting microphone", "Reconnecting mic", "Reconnecting microphone…",
                       "Starting mic"):
            with self.subTest(status=status):
                callbacks["on_status"](status)
                emit("mic")  # Queued against the previous tray state.
                callbacks["on_level"](.7)
                callbacks["on_status"]("Incomplete request skipped. Still listening.")
                ui._poll()
                self.assertIs(ui.voice_token, token)
                self.assertEqual(ui.voice_state.get(), status)
                self.assertFalse(ui.listening)
                self.assertFalse(ui.no_signal)
                self.root.title.assert_called_with("Cloudy · Starting mic")
                ui.level.configure.assert_called_with(value=0)
                self.assertFalse(ui.tray.update.call_args.kwargs["listening"])
                callbacks["on_status"]("Listening")
                callbacks["on_level"](.4)
                ui._poll()
                self.root.title.assert_called_with("Cloudy · Listening · Act")
                self.assertTrue(ui.tray.update.call_args.kwargs["listening"])
                ui.level.configure.assert_called_with(value=.4)
        self.mic.assert_called_once()
        self.background.assert_not_called()

    def test_reconnecting_after_signal_loss_preserves_terminal_error(self):
        ui = self.ui
        ui._toggle_mic()
        status = self.mic.call_args.kwargs["on_status"]
        status("No microphone signal. Speak or check mute and input selection.")
        ui._poll()
        self.assertTrue(ui.no_signal)
        status("Reconnecting microphone")
        ui._poll()
        self.assertFalse(ui.no_signal)
        self.root.title.assert_called_with("Cloudy · Starting mic")
        status("Reconnecting microphone")
        self.mic.return_value.is_running = False
        error = "Microphone stopped. Reconnect it or select another input."
        status(error)
        ui._poll()
        self.assertEqual(ui.voice_state.get(), error)
        self.assertIsNone(ui.mic)
        self.background.assert_called_once()

    def test_dead_session_cannot_publish_listening_or_deliver_buffered_text(self):
        ui = self.ui
        ui._toggle_mic()
        callbacks = self.mic.call_args.kwargs
        callbacks["on_status"]("Listening")
        callbacks["on_text"]("open notes")
        callbacks["on_level"](.75)
        self.mic.return_value.is_running = False
        ui._poll()
        self.assertNotIn("Listening", ui.voice_state.get())
        self.assertFalse(ui.listening)
        self.assertIsNone(ui.current)
        ui.level.configure.assert_not_called()
        retire = self.root.after_idle.call_args.args[0]
        callbacks["on_status"]("Input device unavailable")
        retire()
        ui._poll()
        self.assertIsNone(ui.mic)
        self.assertEqual(ui.voice_state.get(), "Input device unavailable")

    def test_silent_exit_recovers_and_old_cleanup_cannot_release_a_new_mic(self):
        ui = self.ui
        ui._toggle_mic()
        self.mic.return_value.is_running = False
        ui._poll()
        retire = self.root.after_idle.call_args.args[0]
        retire()
        first_stop = self.background.call_args.args[2]
        ui._event("muted", first_stop, None)
        self.mic.return_value.is_running = True
        ui._toggle_mic()
        retire()
        self.assertIsNotNone(ui.mic)
        ui._toggle_mic()
        ui._event("muted", first_stop, None)
        self.assertTrue(ui.stopping_mic)
        ui._event("muted", self.background.call_args.args[2], None)
        self.assertFalse(ui.stopping_mic)

    def test_late_input_scan_tray_and_speech_do_not_cross_sessions(self):
        ui = self.ui
        ui._devices()
        scan = self.background.call_args.args[2]
        ui._toggle_mic()
        old = self.mic.call_args.kwargs
        old["on_status"]("Listening")
        ui._poll()
        self.tray_factory.call_args.args[0]("mic")
        ui._toggle_mic()
        ui._event("muted", self.background.call_args.args[2], None)
        ui._event("devices", scan, [(23, "Old device")])
        self.assertEqual(ui.inputs, [None])
        ui._toggle_mic()
        current = ui.voice_token
        old["on_status"]("Listening")
        old["on_text"]("open notes")
        old["on_status"]("Input lost")
        ui._poll()
        self.assertIs(ui.voice_token, current)
        self.assertIsNone(ui.current)
        self.assertFalse(ui.listening)
        self.assertEqual(ui.voice_state.get(), "Preparing local speech")

    def test_tray_backend_failure_does_not_block_mic_or_shutdown(self):
        ui = self.ui
        ui.tray.update.side_effect = RuntimeError()
        ui.tray.stop.side_effect = RuntimeError()
        self.tray_factory.call_args.args[0]("guide")
        ui._toggle_mic()
        ui._poll()
        self.assertFalse(ui.guide.get())
        ui._close()
        ui.tray.stop.assert_called_once()
        self.assertIsNone(ui.mic)
        self.root.destroy.assert_called_once()

    def test_tray_start_error_leaves_main_window_usable(self):
        self.ui.tray.start.side_effect = RuntimeError()
        with patch.dict(sys.modules, {"tkinter": self.tk}), \
             patch.object(gui, "_Preview", return_value=self.ui):
            gui.run(self.ui.desktop)
        self.tk.Tk.return_value.mainloop.assert_called_once()
        self.ui.tray.stop.assert_called_once()

    def test_resize_rewraps_disclosure_and_long_statuses(self):
        widgets = []

        def label(*args, **kwargs):
            widget = MagicMock()
            if "wraplength" in kwargs:
                widgets.append(widget)
            return widget

        self.tk.Label.side_effect = label
        ui = self.preview(Mock(spec=()))
        self.assertGreaterEqual(len(widgets), 4)
        for widget in [*widgets, ui.image_box]:
            resize = dict(c.args for c in widget.bind.call_args_list)["<Configure>"]
            resize(Mock(width=280))
            narrow = widget.configure.call_args.kwargs["wraplength"]
            resize(Mock(width=820))
            self.assertTrue(0 < narrow < 280)
            self.assertGreater(widget.configure.call_args.kwargs["wraplength"], narrow)

    def test_failed_minimize_never_dispatches_command(self):
        self.minimize.side_effect = RuntimeError()
        self.ui._submit("save", False)
        self.root.after_idle.call_args.args[0]()
        self.assertIsNone(self.ui.current)
        self.thread.assert_not_called()
        self.assertFalse(self.ui.desktop.mock_calls)

    def test_drawing_and_clearing_never_wait_for_desktop_focus(self):
        self.minimize.side_effect = RuntimeError("window manager refused")
        for text in ("draw a star", "clear annotations", "draw a circle then clear drawings"):
            with self.subTest(text=text):
                self.assertTrue(self.ui._submit(text, False))
                job = self.ui.current
                self.assertFalse(job.needs_minimize(False))
                self.assertFalse(job.needs_minimize(True))
                self.ui._start(job)
                self.assertTrue(job.dispatched)
                self.finish(job)
        self.minimize.assert_not_called()
        self.assertTrue(gui._Job("draw a star then press left", False, "native", "", False, False)
                        .needs_minimize(False))

    def test_local_cursor_ring_survives_stale_timers_but_stop_dismisses_it(self):
        ui = self.ui
        show = self.guard(gui, "_show_marker")
        first, second = Mock(), Mock()
        show.side_effect = [first, second]
        for i, text in enumerate(("circle my cursor", "highlight my pointer")):
            self.assertTrue(ui._submit(text, False))
            job = ui.current
            self.assertFalse(job.images)
            ui._event("draw", job, "pointer")
            show.assert_called_with(None, None)
            if not i:
                first_expiry = self.root.after.call_args.args[1]
            self.finish(job)
        first.assert_called_once_with()
        first_expiry()
        second.assert_not_called()
        ui._stop()
        second.assert_called_once_with()
        self.minimize.assert_not_called()

    def test_wayland_keeps_drawing_board_but_cannot_query_a_global_cursor(self):
        ui = self.ui
        ui.launch_only = True
        self.assertFalse(ui._submit("Circle my cursor", False))
        self.assertIn("X11", ui._message.call_args.args[1])
        self.assertIsNone(ui.current)
        self.assertTrue(ui._submit("Draw a circle", False))

    def _guide_click(self):
        ui = self.ui
        ui.desktop = Mock(spec=["active", "identity", "bounds", "click", "shortcut", "validate_guide_point"])
        ui.desktop.active.return_value = "chrome"
        ui.desktop.identity.return_value = ("chrome", 42, 3)
        ui.desktop.bounds.return_value = (-1200, 30, 401, 201)

        def validate_point(x, y, *, identity, expected_bounds):
            if ui.desktop.identity() != identity or ui.desktop.bounds() != expected_bounds:
                raise RuntimeError("target-changed")

        ui.desktop.validate_guide_point.side_effect = validate_point
        job = ui.current = gui._Job("Point to the icon", False, "ollama", "fixture", True, True)
        planner = Mock(spec=["next", "close"])
        planner.next.return_value = '{"action":"click","x":250,"y":750}'
        with patch.object(gui, "planner_for", return_value=planner), \
                patch.object(gui, "_capture", return_value=b"frame") as capture:
            gui._execute(ui.desktop, job, ui.events)
            capture.assert_called_once()
        self.assertNotIn("-1200", repr(job))
        ui.desktop.click.assert_not_called()
        return job

    def test_visual_guide_points_without_clicking_and_waits_to_restore(self):
        show = self.guard(gui, "_show_marker")
        ui = self.ui
        self._guide_click()
        ui.restore = True
        self.root.state.return_value = "iconic"
        while not ui.events.empty():
            ui._event(*ui.events.get_nowait())
        show.assert_called_once_with(-1100, 180)
        ui.desktop.validate_guide_point.assert_called_once_with(
            -1100, 180, identity=("chrome", 42, 3), expected_bounds=(-1200, 30, 401, 201))
        self.root.after_idle.assert_not_called()
        self.root.after.call_args.args[1]()
        show.return_value.assert_called_once_with()
        self.root.after_idle.assert_called_once()
        ui.desktop.click.assert_not_called()
        self.assertNotIn("-1100", repr(ui._history))

    def test_guide_rejects_a_covered_point_even_while_the_original_window_has_focus(self):
        show = self.guard(gui, "_show_marker")
        ui = self.ui
        self._guide_click()
        ui.desktop.validate_guide_point.side_effect = RuntimeError("private window detail")
        while not ui.events.empty():
            ui._event(*ui.events.get_nowait())
        show.assert_not_called()
        self.assertIn("target", ui._message.call_args.args[1].lower())
        self.assertNotIn("private", ui._message.call_args.args[1])
        ui.desktop.click.assert_not_called()
        ui.desktop.shortcut.assert_not_called()

    def test_guide_dismisses_a_mark_when_another_window_covers_the_point(self):
        show = self.guard(gui, "_show_marker")
        ui = self.ui
        self._guide_click()
        ui.restore = True
        while not ui.events.empty():
            ui._event(*ui.events.get_nowait())
        show.assert_called_once_with(-1100, 180)
        checks = [item.args[1] for item in self.root.after.call_args_list if item.args[0] == 180]
        ui.desktop.validate_guide_point.side_effect = RuntimeError("obscured")
        checks[-1]()
        show.return_value.assert_called_once_with()
        self.root.after_idle.assert_called_once()
        ui.desktop.click.assert_not_called()
        self.assertIsNone(ui._marker)

    def test_visible_guide_mark_expires_if_the_window_moves(self):
        show = self.guard(gui, "_show_marker")
        ui = self.ui
        self._guide_click()
        ui.restore = True
        while not ui.events.empty():
            ui._event(*ui.events.get_nowait())
        callbacks = [item.args[1] for item in self.root.after.call_args_list if item.args[0] < 1000]
        self.assertTrue(callbacks)
        ui.desktop.bounds.return_value = (-1170, 30, 401, 201)
        callbacks[-1]()
        show.return_value.assert_called_once_with()
        self.root.after_idle.assert_called_once()
        ui.desktop.click.assert_not_called()

    def test_visual_guide_drops_late_marks_and_keeps_text_when_overlay_unavailable(self):
        show = self.guard(gui, "_show_marker")
        for reason in ("focus", "cancelled", "unavailable"):
            with self.subTest(reason=reason):
                show.reset_mock()
                job = self._guide_click()
                if reason == "focus":
                    self.ui.desktop.identity.return_value = ("chrome", 42, 4)
                elif reason == "cancelled":
                    job.cancel.set()
                else:
                    show.side_effect = OSError("fixture")
                while not self.ui.events.empty():
                    self.ui._event(*self.ui.events.get_nowait())
                if reason == "unavailable":
                    show.assert_called_once()
                    self.assertIn("25%", self.ui._message.call_args.args[1])
                    self.assertNotIn("fixture", self.ui._message.call_args.args[1])
                else:
                    show.assert_not_called()
                self.ui.desktop.click.assert_not_called()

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
        self.assertEqual(self.tk.PhotoImage.call_args.kwargs["format"], "png")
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

    def test_recipient_visible_before_opt_in_and_no_capture_on_toggle(self):
        ui = self.ui
        for name, recipient in (("Codex", "OpenAI via Codex"), ("OpenAI", "OpenAI"),
                                ("OpenRouter", "OpenRouter and the model provider"),
                                ("Ollama", "local Ollama")):
            with self.subTest(name=name):
                ui.provider_name.set(name)
                ui._provider()
                self.assertFalse(ui.images.get())
                self.assertIn(recipient, ui.image_box.configure.call_args.kwargs["text"])
                self.assertIn("Images off", ui.notice.get())
                ui.images.set(True)
                ui._images_changed()
                self.assertIn("Images on for " + recipient, ui.notice.get())
                self.assertIsNone(ui.current)
        self.thread.assert_not_called()
        self.background.assert_not_called()
        self.assertFalse(ui.desktop.mock_calls)

    def test_result_distinguishes_captures_from_calls_even_after_mode_change(self):
        ui = self.ui
        ui.provider_name.set("Codex")
        ui._provider()
        ui.images.set(True)
        ui._images_changed()
        ui._submit("Explain this", False)
        self.assertIn("OpenAI via Codex", ui._message.call_args.args[0])
        ui._select_mode(True)
        self.assertFalse(ui.images.get())
        ui._event("done", ui.current, gui.engine.Result("changed", 0, 0, 1, "Focus changed."))
        status, text = ui._message.call_args.args
        self.assertIn("1 image captured", status)
        self.assertIn("0 planner calls", status)
        self.assertIn("OpenAI via Codex", status)
        self.assertNotIn("sent", status.lower())
        self.assertEqual(text, "Focus changed.")
        ui._submit("Explain this", False)
        ui._event("done", ui.current, gui.engine.Result("answer", 0, 1, 0, "Example"))
        status, text = ui._message.call_args.args
        self.assertIn("0 images captured", status)
        self.assertIn("1 planner call", status)
        self.assertEqual(text, "Example")

    def test_wayland_shutdown_cancels_and_waits_for_picker_before_destroy(self):
        ui = self.preview(Mock(launch_only=Mock(return_value=True)))
        job = ui.current = gui._Job("Explain this", False, "ollama", "fixture", True, True)

        def wait(stop):
            self.assertTrue(stop.is_set())
            ui.root.destroy.assert_not_called()

        with patch("cloudy_portable.wayland.wait_for_picker", side_effect=wait) as drain:
            ui._close()
            ui._close()
            drain.assert_called_once_with(job.cancel)
        ui.root.destroy.assert_called_once_with()

    def test_wayland_names_recipient_before_chooser_and_ignores_late_status(self):
        ui = self.preview(Mock(launch_only=Mock(return_value=True)))
        ui._select_mode(True)
        ui.provider_name.set("OpenRouter")
        ui._provider()
        ui.model.set("example/vision")
        self.assertIn("one window with OpenRouter", ui.image_box.configure.call_args.kwargs["text"])
        ui.images.set(True)
        ui._images_changed()
        ui._submit("Explain this", False)
        job = ui.current
        ui._event("status", job, "Choose one window to share with the planner")
        self.assertIn("OpenRouter and the model provider", ui.state.get())
        ui._stop()
        ui._event("status", job, "Working")
        self.assertEqual(ui.state.get(), "Stopping")

    def test_tray_stop_invalidates_an_earlier_listen(self):
        emit = self.tray_factory.call_args.args[0]
        emit("mic")
        self.ui._stop()
        self.ui._poll()
        self.mic.assert_not_called()
        emit("recent")
        self.ui._poll()
        self.ui.activity.select.assert_called_with(self.ui.history_page)

    def test_freeze_guide_from_speech_onset_even_when_decode_finishes_in_act(self):
        ui = self.ui
        ui._select_mode(True)
        ui._toggle_mic()
        final = self.mic.call_args.kwargs["text_callback_for_turn"]()
        ui._select_mode(False)
        final("Open notes")
        ui._poll()
        self.assertTrue(ui.current.guide)
        self.minimize.assert_not_called()

    def test_background_only_appends_locally_to_the_exact_editor(self):
        ui = self.ui
        token = object()
        ui.one_shot = True
        self.tray_factory.call_args.args[0]("background")
        ui._poll()
        self.assertTrue(ui.background_mode)
        self.assertFalse(ui._submit("type hello", False))
        ui._event("editors", ui.target_scan, [(token, "private document")])
        ui.editor_box.current.return_value = 0
        self.assertFalse(ui._submit("delete it", True))
        self.assertTrue(ui._submit("type Hello there!", False))
        job = ui.current
        self.assertFalse(ui._submit("type replay", False))
        self.assertIs(job.target, token)
        self.assertFalse(job.images)
        self.assertFalse(job.needs_minimize(False))
        self.minimize.assert_not_called()
        with patch.object(gui, "_editor_api") as api, patch.object(gui, "planner_for") as planner:
            gui._execute(ui.desktop, job, ui.events)
            api.return_value.append.assert_called_once_with(token, "Hello there!")
            planner.assert_not_called()
        ui._poll()
        self.assertIsNone(ui.current)
        self.assertEqual(ui.editors, [])
        self.assertIn("Background", ui.recent[0])
        self.assertNotIn("Hello", ui.recent[0])
        self.assertNotIn("private", ui.recent[0])
        task, = ui.tray.update.call_args.kwargs["recent"]
        self.assertEqual((task.category, task.outcome), ("append", "sent"))
        self.assertNotIn("Hello", repr(ui.tray.mock_calls))
        self.assertNotIn("private", repr(ui.tray.mock_calls))
        self.assertFalse(ui.desktop.mock_calls)

    def test_background_failure_clears_reusable_target_and_keeps_adapter_details_private(self):
        ui = self.ui
        ui.one_shot = False
        ui._select_mode(False, True)
        for error, status in ((RuntimeError("background-changed"), "Target changed"),
                              (RuntimeError("background-unverified"), "Check result"),
                              (TimeoutError("private timeout"), "Check result"),
                              (RuntimeError("private failure"), "Check result")):
            with self.subTest(status=status, error=error), patch.object(gui, "_editor_api") as api:
                if ui.target_scan is None:
                    ui._scan_editors()
                token = object()
                ui._event("editors", ui.target_scan, [(token, "private editor")])
                ui.editor_box.current.return_value = 0
                self.assertTrue(ui._submit("Type private words", False))
                api.return_value.append.side_effect = error
                gui._execute(ui.desktop, ui.current, ui.events)
                ui._poll()
                api.return_value.append.assert_called_once_with(token, "private words")
                self.assertFalse(ui.editors)
                self.assertEqual(ui._message.call_args.args[0], status)
                self.assertIn(status, ui.recent[0])
                self.assertNotIn("private", repr((ui._message.call_args, ui.recent, ui.tray.mock_calls)))
                if status == "Check result":
                    self.assertTrue(ui._review_edit)
                    ui._acknowledge_edit()

    def test_stop_after_single_append_before_poll_keeps_success_without_a_late_reply(self):
        ui = self.ui
        ui._select_mode(False, True)
        token = object()
        ui._event("editors", ui.target_scan, [(token, "Fixture")])
        ui.editor_box.current.return_value = 0
        self.assertTrue(ui._submit("Type sample", False))
        ui._start(ui.current)
        with patch.object(gui, "_editor_api") as api, patch.object(ui, "_speak_status") as speak:
            gui._execute(ui.desktop, ui.current, ui.events)
            ui._stop()
            ui._poll()
            api.return_value.append.assert_called_once_with(token, "sample")
            api.return_value.cancel_pending.assert_not_called()
            speak.assert_not_called()
        self.assertIn("Sent", ui.recent[0])
        self.assertFalse(ui._review_edit)

    def test_no_cross_mode_fallback_or_late_picker_results(self):
        ui = self.ui
        self.keys["<Alt-b>"](None)
        scan = ui.target_scan
        ui._select_mode(True)
        ui._event("editors", scan, [(object(), "old document")])
        self.assertFalse(ui.editors)
        job = gui._Job("open notes", False, "openai", "model", True, False, target=object())
        with patch.object(gui, "_editor_api") as api, patch.object(gui, "planner_for") as planner:
            gui._execute(ui.desktop, job, ui.events)
            api.assert_not_called()
            planner.assert_not_called()
        self.assertFalse(ui.desktop.mock_calls)

    def test_openrouter_discovery_scopes_results_and_never_auto_selects(self):
        ui = self.ui
        ui.provider_name.set("OpenRouter")
        ui._provider()
        self.assertIn("OpenRouter", ui.notice.get())
        ui.images.set(True)
        self.router_scan(text=["provider/text"], image_only=["provider/image"], both=["provider/vision"])
        self.assertEqual(self.background.call_args.args[1], "models")
        self.assertEqual(ui.router_catalogs, {False: ("provider/text", "provider/vision"),
                                              True: ("provider/vision",)})
        ui.model_box.configure.assert_any_call(values=("provider/vision",))
        self.assertFalse(ui.model.get())
        self.assertFalse(ui._submit("Explain this", False))
        ui.model.set("provider/vision")
        self.assertTrue(ui._submit("Explain this", False))
        self.assertEqual(ui.current.provider, "openrouter")
        self.assertTrue(ui.current.images)
        self.finish(ui.current)
        ui._models()
        stale = ui.model_scan
        ui.provider_name.set("Native")
        ui._provider()
        ui.model_box.reset_mock()
        ui._event("models", stale, {False: ("provider/late",), True: ("provider/late",)})
        ui.model_box.configure.assert_not_called()

    def router_setup(self):
        self.ui.provider_name.set("OpenRouter")
        self.ui._provider()
        self.background.assert_not_called()
        return self.ui

    def router_scan(self, *, text=(), image_only=(), both=()):
        # Exercise the real catalog fetch and filtering with one in-memory response.
        rows = []
        for ids, inputs in ((text, ["text"]), (image_only, ["image"]), (both, ["text", "image"])):
            architecture = {"input_modalities": inputs, "output_modalities": ["text"]}
            for model in ids:
                rows.append({"id": model, "architecture": architecture})
        ui = self.ui
        with patch("http.client.HTTPSConnection") as connection:
            response = connection.return_value.getresponse.return_value
            response.status = 200
            response.read.return_value = json.dumps({"data": rows}).encode()
            ui._models()
            self.assertIsNotNone(ui.model_scan)
            result = self.background.call_args.args[-1]()
            connection.return_value.request.assert_called_once()
        ui._event("models", ui.model_scan, result)

    def toggle_images(self, enabled):
        self.ui.images.set(enabled)
        self.ui._images_changed()

    def test_openrouter_image_choice_does_not_cross_publishers(self):
        ui = self.router_setup()
        self.router_scan(both=["alpha/first", "alpha/second", "beta/different"])
        ui.model.set("alpha/first")
        self.toggle_images(True)
        ui.model.set("alpha/second")
        self.assertTrue(ui.images.get())
        ui.model.set("beta/different")
        self.assertFalse(ui.images.get())
        self.assertEqual(ui.model.get(), "beta/different")
        self.assertIn("Images off", ui.notice.get())
        self.assertIn("publisher", ui.notice.get())
        self.assertNotIn("beta/different", ui.notice.get())
        self.assertTrue(ui._submit("Explain this", False))
        self.assertFalse(ui.current.images)
        self.assertEqual(ui.current.model, "beta/different")
        self.finish(ui.current)
        self.toggle_images(True)
        self.assertEqual(ui.model.get(), "beta/different")
        self.assertTrue(ui.images.get())
        self.assertNotIn("publisher changed", ui.notice.get())

    def test_openrouter_manual_edit_cannot_bridge_two_image_publishers(self):
        ui = self.router_setup()
        ui.model.set("alpha/first")
        self.toggle_images(True)
        ui.model.set("")
        ui.model.set("beta/different")
        self.assertFalse(ui.images.get())
        self.assertTrue(ui._submit("Explain this", True))
        self.assertEqual((ui.current.model, ui.current.images), ("beta/different", False))

    def test_openrouter_new_vision_only_choice_requires_fresh_toggle(self):
        ui = self.router_setup()
        # Exercise the controller's consent check even if a scan reports
        # inconsistent lists. The real catalog now excludes image-only inputs.
        ui._models()
        ui._event("models", ui.model_scan, {False: ("alpha/text", "alpha/image"),
                                             True: ("alpha/image", "beta/image")})
        ui.model.set("alpha/text")
        self.toggle_images(True)
        ui.model.set("alpha/image")
        ui.model.set("beta/image")
        self.assertFalse(ui.images.get())
        self.assertFalse(ui._submit("Explain this", False))
        self.assertFalse(ui._submit("Explain this", True))
        self.assertIsNone(ui.current)
        self.toggle_images(True)
        self.assertEqual(ui.model.get(), "beta/image")
        self.assertTrue(ui._submit("Explain this", False))
        self.assertTrue(ui.current.images)

    def test_openrouter_text_and_vision_choices_survive_toggles_and_provider_switch(self):
        ui = self.router_setup()
        self.router_scan(text=["vendor/text"], both=["vendor/vision", "vendor/both"])
        ui.model.set("vendor/text")
        self.edit_draft("Explain this")
        self.toggle_images(True)
        self.assertEqual(ui.model.get(), "")
        ui.run_button.configure.assert_called_with(text="Run  ↵", state="disabled")
        self.assertFalse(ui._submit("Explain this", False))
        self.assertIn("image input", ui.notice.get())
        ui.model_box.configure.assert_any_call(values=("vendor/vision", "vendor/both"))
        ui.model.set("vendor/vision")
        self.toggle_images(False)
        self.assertEqual(ui.model.get(), "vendor/text")
        ui.model_box.configure.assert_any_call(values=("vendor/text", "vendor/vision", "vendor/both"))
        self.toggle_images(True)
        self.assertEqual(ui.model.get(), "vendor/vision")
        ui.provider_name.set("Ollama")
        ui._provider()
        self.assertFalse(ui.model.get())
        ui.model.set("local/manual")
        ui.provider_name.set("OpenRouter")
        ui._provider()
        self.assertFalse(ui.images.get())
        self.assertEqual(ui.model.get(), "vendor/text")
        self.toggle_images(True)
        self.assertEqual(ui.model.get(), "vendor/vision")
        self.assertEqual(self.background.call_count, 1)
        self.thread.assert_not_called()
        self.assertTrue(ui._submit("Explain this", False))
        job = ui.current
        ui._select_mode(True)
        self.assertFalse(ui.images.get())
        self.assertEqual(ui.model.get(), "vendor/text")
        self.assertEqual((job.model, job.images, job.guide), ("vendor/vision", True, False))
        self.assertIn("Current task · Images for OpenRouter", ui.notice.get())

    def test_openrouter_reordered_catalog_preserves_distinct_choices_for_dual_models(self):
        ui = self.router_setup()
        self.router_scan(both=["vendor/first", "vendor/second"])
        ui.model.set("vendor/first")
        self.toggle_images(True)
        ui.model.set("vendor/second")
        self.router_scan(both=["vendor/new", "vendor/second", "vendor/first"])
        self.assertEqual(ui.model.get(), "vendor/second")
        self.assertEqual(ui.models["openrouter", False], "vendor/first")
        self.assertEqual(ui.models["openrouter", True], "vendor/second")
        self.toggle_images(False)
        self.assertTrue(ui._submit("Explain this", False))
        self.assertEqual((ui.current.model, ui.current.images), ("vendor/first", False))
        self.finish(ui.current)
        self.toggle_images(True)
        self.assertTrue(ui._submit("Explain this", True))
        self.assertEqual((ui.current.model, ui.current.images), ("vendor/second", True))

    def test_openrouter_refresh_removes_catalog_choice_only_on_success(self):
        ui = self.router_setup()
        self.router_scan(text=["vendor/text"], both=["vendor/vision"])
        ui.model.set("vendor/text")
        self.toggle_images(True)
        ui.model.set("vendor/vision")
        ui._models()
        ui._event("models", ui.model_scan, None)
        self.assertIn("refresh", ui.notice.get())
        self.assertEqual(ui.model.get(), "vendor/vision")
        self.assertEqual(ui.router_catalogs, {False: ("vendor/text", "vendor/vision"), True: ("vendor/vision",)})
        self.assertEqual(ui.models["openrouter", False], "vendor/text")
        self.assertEqual(ui.models["openrouter", True], "vendor/vision")
        self.router_scan(text=["vendor/text"], both=["vendor/other"])
        self.assertFalse(ui.model.get())
        self.assertIn("no longer listed", ui.notice.get())
        self.assertFalse(ui._submit("Explain this", True))
        self.toggle_images(False)
        self.assertEqual(ui.model.get(), "vendor/text")
        self.router_scan()
        self.assertFalse(ui.model.get())
        self.toggle_images(True)
        self.assertFalse(ui.model.get())
        self.thread.assert_not_called()

    def test_openrouter_text_refresh_revokes_saved_image_support(self):
        ui = self.router_setup()
        self.router_scan(both=["vendor/dual"])
        ui.model.set("vendor/dual")
        self.toggle_images(True)
        self.router_scan(both=["vendor/dual"])
        ui.model.set("vendor/dual")
        self.toggle_images(False)
        self.edit_draft("Explain this")
        self.router_scan(text=["vendor/dual"], both=["vendor/new"])
        self.assertEqual(ui.model.get(), "vendor/dual")
        ui.run_button.configure.assert_called_with(text="Run  ↵", state="normal")
        self.toggle_images(True)
        self.assertFalse(ui.model.get())
        ui.model_box.configure.assert_any_call(values=("vendor/new",))
        ui.run_button.configure.assert_called_with(text="Run  ↵", state="disabled")
        ui.model.set("vendor/dual")
        self.assertFalse(ui._submit("Explain this", False))
        self.assertFalse(ui._submit("Explain this", True))
        self.assertIsNone(ui.current)

    def test_openrouter_image_refresh_clears_hidden_text_without_substituting_a_model(self):
        ui = self.router_setup()
        self.router_scan(both=["vendor/first", "vendor/second"])
        ui.model.set("vendor/first")
        self.toggle_images(True)
        ui.model.set("vendor/second")
        self.router_scan(image_only=["vendor/first"], both=["vendor/second"])
        self.assertEqual(ui.model.get(), "vendor/second")
        self.assertEqual(ui.router_catalogs[True], ("vendor/second",))
        self.toggle_images(False)
        self.assertFalse(ui.model.get())
        self.assertEqual(ui.router_catalogs[False], ("vendor/second",))
        self.assertFalse(ui._submit("Explain this", False))
        self.toggle_images(True)
        self.assertEqual(ui.model.get(), "vendor/second")

    def test_openrouter_empty_refresh_retires_both_choices_but_allows_manual_entry(self):
        ui = self.router_setup()
        self.router_scan(text=["vendor/text"], both=["vendor/vision"])
        ui.model.set("vendor/text")
        self.toggle_images(True)
        self.router_scan(text=["vendor/text"], both=["vendor/vision"])
        ui.model.set("vendor/vision")
        self.router_scan()
        self.assertFalse(ui.model.get())
        self.toggle_images(False)
        self.assertFalse(ui.model.get())
        self.assertEqual(ui.router_catalogs, {False: (), True: ()})
        ui.model.set("custom/private")
        self.assertIn("Text support unknown", ui.notice.get())
        self.assertTrue(ui._submit("Explain this", False))

    def test_openrouter_manual_id_kept_with_unknown_support_until_listed(self):
        ui = self.router_setup()
        ui.model.set("custom/private")
        self.router_scan(text=["vendor/text"])
        self.assertEqual(ui.model.get(), "custom/private")
        self.assertIn("Text support unknown", ui.notice.get())
        self.toggle_images(True)
        self.router_scan(both=["vendor/vision"])
        self.assertEqual(ui.model.get(), "custom/private")
        self.assertIn("Image support unknown", ui.notice.get())
        self.assertIn("Images on for OpenRouter and the model provider", ui.notice.get())
        self.assertNotIn("custom/private", ui.notice.get())
        self.assertNotIn("custom/private", repr(ui.tray.mock_calls))
        self.assertTrue(ui._submit("Explain this", False))
        self.assertEqual((ui.current.model, ui.current.images), ("custom/private", True))
        self.finish(ui.current)
        self.router_scan(both=["custom/private"])
        self.assertEqual(ui.model.get(), "custom/private")
        self.assertNotIn("support unknown", ui.notice.get())
        self.toggle_images(False)
        self.assertEqual(ui.model.get(), "custom/private")
        self.assertNotIn("support unknown", ui.notice.get())
        self.router_scan(image_only=["custom/private"])
        self.assertFalse(ui.model.get())
        self.toggle_images(True)
        self.assertFalse(ui.model.get())
        self.assertFalse(ui._submit("Explain this", False))
        self.assertFalse(ui._submit("Explain this", True))
        self.assertIsNone(ui.current)

    def test_openrouter_manual_vision_id_can_be_reviewed_as_text_until_quit(self):
        ui = self.router_setup()
        self.toggle_images(True)
        ui.model.set("private/custom")
        self.toggle_images(False)
        self.assertEqual(ui.model.get(), "private/custom")
        self.assertIn("Text support unknown", ui.notice.get())
        self.assertFalse(ui.images.get())
        self.background.assert_not_called()
        ui._close()
        fresh = self.preview(Mock(spec=()))
        fresh.provider_name.set("OpenRouter")
        fresh._provider()
        self.assertFalse(fresh.model.get())
        fresh.images.set(True)
        fresh._images_changed()
        self.assertFalse(fresh.model.get())
        self.background.assert_not_called()

    def test_openrouter_known_wrong_input_cannot_bypass_typed_or_voice_checks(self):
        ui = self.router_setup()
        self.router_scan(text=["vendor/text"], both=["vendor/both"])
        self.toggle_images(True)
        ui.model.set(" vendor/text ")
        self.edit_draft("Explain this")
        ui.run_button.configure.assert_called_with(text="Run  ↵", state="disabled")
        self.assertFalse(ui._submit("Explain this", False))
        self.assertFalse(ui._submit("Explain this", True))
        self.minimize.assert_not_called()
        self.assertTrue(ui._submit("Open example.org", False))
        self.assertFalse(ui.current.images)
        self.finish(ui.current)
        ui.model.set("vendor/both")
        self.assertTrue(ui._submit("Explain this", True))
        self.assertTrue(ui.current.images)

    def test_openrouter_late_scans_cannot_change_input_or_locked_voice_model(self):
        ui = self.router_setup()
        ui.model.set("vendor/text")
        ui.model.set("")  # Stop must restore the explicitly cleared text choice.
        ui._models()
        old_text = ui.model_scan
        self.toggle_images(True)
        ui._models()
        vision = ui.model_scan
        ui._event("models", old_text, {False: ("vendor/text",), True: ()})
        self.assertIs(ui.model_scan, vision)
        catalog = {False: ("vendor/text", "vendor/vision"), True: ("vendor/vision",)}
        ui._event("models", vision, catalog.copy())
        ui.model.set("vendor/vision")
        ui._models()
        refresh = ui.model_scan
        ui._event("models", vision, {False: (), True: ()})
        self.assertIs(ui.model_scan, refresh)
        self.assertEqual(ui.router_catalogs, catalog)
        self.assertEqual(ui.model.get(), "vendor/vision")
        ui._toggle_mic()
        self.background.reset_mock()
        ui._models()
        ui._event("models", refresh, {False: ("vendor/replacement",), True: ("vendor/replacement",)})
        self.assertEqual(ui.router_catalogs, catalog)
        self.assertEqual(ui.model.get(), "vendor/vision")
        self.assertTrue(ui.images.get())
        self.background.assert_not_called()
        ui._stop()
        self.assertFalse(ui.images.get())
        self.assertFalse(ui.model.get())
        ui._event("muted", ui.mute_token, None)
        ui._select_mode(False, True)
        self.background.reset_mock()
        ui._models()
        ui._select_mode(False)
        ui.launch_only = True
        ui._models()
        self.background.assert_not_called()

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

"""Repeated local tasks against one memory-only editor. Tk requires hosted CI."""

import os
from pathlib import Path
import sys
import threading
import time
import unittest
from unittest.mock import patch


sys.path.insert(0, str(Path(__file__).resolve().parents[1]))
try:
    from cloudy_portable import engine, gui
finally:
    sys.path.pop(0)


class Editor:
    """Only the two editor actions used here exist. No OS input or clipboard."""

    def __init__(self, after_edit):
        self.after_edit = after_edit
        self.text = ""
        self.actions = []

    def active(self):
        return "editor"

    def type_text(self, value, *, expected):
        self.text += value
        self.actions.append((expected, "type", value))
        self.after_edit()

    def shortcut(self, key, *, expected):
        self.actions.append((expected, "key", key))
        if key == "backspace":
            self.text = self.text[:-1]
        self.after_edit()


# Compose and correct a filename as text only. No file is opened or saved.
TASKS = ("type Report", "type -v", "type 20")
INTERRUPT = "press backspace then press backspace"
FOLLOW_UP = "type .txt"
EXPECTED = [("editor", "type", text) for text in ("Report", "-v", "20")] + [
    ("editor", "key", "backspace"), ("editor", "type", ".txt")
]


class DesktopSequence(unittest.TestCase):
    def test_fourth_task_stops_between_actions_and_next_request_runs_once(self):
        cancel = threading.Event()

        def after_edit():
            if len(editor.actions) == 4:
                cancel.set()

        editor = Editor(after_edit)
        runner = engine.Engine(editor, settle=0)
        for task in (*TASKS, INTERRUPT, FOLLOW_UP):
            with self.subTest(task=task):
                result = runner.run(task, cancel if task == INTERRUPT else None)
                self.assertEqual(result.outcome, "stopped" if task == INTERRUPT else "sent")
                self.assertEqual((result.actions, result.calls, result.captures), (1, 0, 0))
        self.assertEqual(editor.actions, EXPECTED)
        self.assertEqual(editor.text, "Report-v2.txt")


def _hosted_display():
    if os.environ.get("CLOUDY_PORT_SMOKE") != "1" or os.environ.get("RUNNER_ENVIRONMENT") != "github-hosted":
        return False
    return sys.platform == "win32" or (
        sys.platform == "linux" and os.environ.get("XDG_SESSION_TYPE") == "x11"
        and os.environ.get("DISPLAY", "").startswith(":") and bool(os.environ.get("XAUTHORITY"))
        and not os.environ.get("WAYLAND_DISPLAY") and not os.environ.get("WAYLAND_SOCKET")
    )


class LifecycleGate(unittest.TestCase):
    def test_requires_opt_in_and_hosted_windows_or_isolated_x11(self):
        hosted = {"CLOUDY_PORT_SMOKE": "1", "RUNNER_ENVIRONMENT": "github-hosted"}
        x11 = dict(hosted, DISPLAY=":99", XAUTHORITY="fixture", XDG_SESSION_TYPE="x11")
        for platform, env, allowed in (
            ("darwin", x11, False),
            ("win32", dict(hosted, CLOUDY_PORT_SMOKE=""), False),
            ("win32", dict(hosted, RUNNER_ENVIRONMENT="self-hosted"), False),
            ("win32", hosted, True),
            ("linux", hosted, False),
            ("linux", dict(x11, XAUTHORITY=""), False),
            ("linux", dict(x11, DISPLAY="remote:99"), False),
            ("linux", dict(x11, WAYLAND_DISPLAY="wayland-0"), False),
            ("linux", x11, True),
        ):
            with self.subTest(platform=platform, env=env), patch.dict(os.environ, env, clear=True), \
                    patch.object(sys, "platform", platform):
                self.assertEqual(_hosted_display(), allowed)


def _widgets(parent):
    for child in parent.winfo_children():
        yield child
        yield from _widgets(child)


def _x11_typing_stop(case, root, tk, show_marker):
    """Interrupt one real X11 typing action in a disposable field on this window."""
    import struct
    from cloudy_portable import linux

    field = tk.Entry(root, exportselection=False)
    field.place(x=0, y=0, width=160, height=32)
    received = []
    field.bind("<KeyPress>", lambda event: received.append((2, event.keycode)))
    field.bind("<KeyRelease>", lambda event: received.append((3, event.keycode)))
    yield "map X11 typing field", field.winfo_viewable
    field.focus_set()  # Tk-local focus only. Never activate a window.
    desktop = linux.Desktop()
    runner = engine.Engine(desktop, settle=0)
    classes = {root.winfo_class().lower().encode("ascii"): "editor"}

    def ready():
        with patch.dict(linux._CLASSES, classes, clear=True):
            return field.focus_get() is field and desktop.active() == "editor"

    yield "X11 typing field focus", ready
    with linux._connect() as x:
        wrapper = struct.unpack_from("=I", x._reply("query_tree", root.winfo_id()), 12)[0]
    with patch.dict(linux._CLASSES, classes, clear=True):
        pinned = desktop.identity()
    case.assertEqual(pinned[:2], ("editor", wrapper))
    case.assertIn(pinned[2], {wrapper, root.winfo_id(), field.winfo_id()})

    # The transparent center must remain visible to the X11 hit test. A
    # separate non-activating panel over the same pixel must fail that test,
    # even if the original entry retains keyboard focus throughout.
    point = (field.winfo_rootx() + 80, field.winfo_rooty() + 16)
    with linux._connect() as x, patch.dict(linux._CLASSES, classes, clear=True):
        pointer = x.pointer()
        bounds = desktop.bounds()
        desktop.validate_guide_point(*point, identity=pinned, expected_bounds=bounds)
        # This probe owns its ring. Keep the subsequent UI's marker history
        # independent so an extra draw or missing Stop cannot pass unnoticed.
        dismiss = show_marker(*point)
        try:
            desktop.validate_guide_point(*point, identity=pinned, expected_bounds=bounds)
            case.assertEqual((desktop.identity(), x.pointer()), (pinned, pointer))
        finally:
            dismiss()
    panel = tk.Toplevel(root)
    try:
        panel.overrideredirect(True)
        panel.geometry(f"36x24+{point[0] - 18}+{point[1] - 12}")
        yield "map non-activating X11 panel", panel.winfo_viewable
        with patch.dict(linux._CLASSES, classes, clear=True):
            case.assertEqual(desktop.identity(), pinned)
            with case.assertRaises(RuntimeError):
                desktop.validate_guide_point(*point, identity=pinned, expected_bounds=bounds)
    finally:
        panel.destroy()

    original = linux._X11._send_checked
    sent = []
    stop = threading.Event()

    def send_one(connection, destination, mask, data):
        # Only allow one press and its matching release per request. Signal
        # Stop after XCB acknowledges the first press, before the real release.
        case.assertIs(field.focus_get(), field)
        case.assertEqual((destination, mask), (pinned[2], 0))
        case.assertLess(len(sent), 2, "Unexpected extra key")
        case.assertEqual(data[0], 2 + len(sent))
        if sent:
            case.assertEqual(data[1], sent[0][1])
        original(connection, destination, mask, data)
        sent.append((data[0], data[1]))
        if data[0] == 2 and cancel is not None:
            cancel.set()

    for goal, cancel, outcome, count, value in (
        ("Type Axy", stop, "stopped", 0, "A"),
        ("Type b", None, "sent", 1, "Ab"),
    ):
        sent.clear()
        received.clear()
        with patch.dict(linux._CLASSES, classes, clear=True), \
                patch.object(linux._X11, "_send_checked", send_one), \
                patch.object(linux, "_Launcher", side_effect=AssertionError("unexpected app launch")):
            case.assertEqual(desktop.identity(), pinned)
            result = runner.run(goal, stop=cancel)
            case.assertEqual(desktop.identity(), pinned)
        case.assertEqual((result.outcome, result.actions, result.calls, result.captures), (outcome, count, 0, 0))
        if cancel is not None:
            case.assertTrue(result.typing_started)
            case.assertEqual(result.text, engine.EDIT_WARNING)
        case.assertEqual(len(sent), 2)
        yield "Tk key press and release", lambda: len(received) >= 2
        case.assertEqual(received, sent)
        case.assertIs(field.focus_get(), field)
        case.assertEqual(field.get(), value)
    field.destroy()


@unittest.skipUnless(_hosted_display(), "requires ci/native.py on a disposable hosted desktop")
class GuiLifecycleSmoke(unittest.TestCase):
    def test_run_restore_stop_and_reuse_one_window(self):
        import tkinter as tk

        arrived, resume = threading.Event(), threading.Event()
        timed_out = threading.Event()

        def after_edit():
            # Hold the actual worker until Tk has observed this dispatch.
            # Never call Tcl from a worker or sleep on the event-loop thread.
            arrived.set()
            if not resume.wait(8):
                timed_out.set()
                raise RuntimeError("fixture was not released")
            resume.clear()

        editor = Editor(after_edit)
        show_marker = gui._show_marker
        marker_events = []

        def observe_marker(x, y):
            dismiss = show_marker(x, y)
            marker_events.append("visible")

            def close():
                dismiss()
                marker_events.append("closed")

            return close

        def steps(root):
            def visible():
                return root.state() in ("normal", "zoomed") and root.winfo_viewable()

            yield "initial map", visible
            widgets = list(_widgets(root))
            entry, = [w for w in widgets if isinstance(w, tk.Entry) and w.bind("<Return>")]
            if sys.platform == "linux":
                yield from _x11_typing_stop(self, root, tk, show_marker)
                entry.focus_set()
            buttons = [w for w in widgets if w.winfo_class() in ("Button", "TButton")]
            run, = [w for w in buttons if w.cget("text").split()[:1] == ["Run"]]
            stop, = [w for w in buttons if w.cget("text").split()[:1] == ["Stop"]]

            def submit(task):
                self.assertEqual(entry.get(), "")
                entry.insert(0, task)
                run.invoke()
                self.assertEqual(entry.get(), "", "Run did not accept the task")

            # Exercise the actual Tk controls, including a mode transition while
            # a guide is in flight. Never enumerate a runner's real documents.
            selectors = {w.cget("text"): w for w in widgets if isinstance(w, tk.Radiobutton)}
            history, = [w for w in widgets if isinstance(w, tk.Listbox) and "No finished tasks" in w.get(0)]
            saved, = [w for w in widgets if isinstance(w, tk.Listbox) and w is not history]
            pin, = [w for w in buttons if w.cget("text").startswith("Pin draft")]
            load, = [w for w in buttons if w.cget("text") == "Load"]
            remove, = [w for w in buttons if w.cget("text") == "Remove"]
            entry.insert(0, "new tab")
            pin.invoke()
            self.assertIn("new tab", saved.get(0))
            self.assertEqual(entry.get(), "new tab")
            self.assertEqual(editor.actions, [])
            entry.delete(0, "end")
            load.invoke()
            self.assertEqual(entry.get(), "new tab")
            entry.delete(0, "end")
            remove.invoke()
            self.assertNotIn("new tab", saved.get(0))
            self.assertEqual(editor.actions, [])
            selectors["Guide only"].invoke()
            self.assertTrue(run.cget("text").startswith("Guide"))
            submit("new tab")
            selectors["Act"].invoke()
            yield "guide result", lambda: "Step shown" in history.get(0)
            self.assertTrue(visible())
            self.assertEqual(editor.actions, [])
            self.assertEqual(marker_events, [])
            submit("circle my cursor")
            yield "cursor highlight", lambda: "Drawing" in history.get(0)
            self.assertIn("Sent", history.get(0))
            self.assertEqual(marker_events, ["visible"])
            self.assertTrue(visible())
            stop.invoke()
            self.assertEqual(marker_events, ["visible", "closed"])
            self.assertEqual(editor.actions, [])
            selectors["Background"].invoke()
            yield "editor picker", lambda: len([w for w in widgets if w.winfo_class() == "TCombobox"
                                                 and "Practice window" in str(w.cget("values"))
                                                 and w.winfo_viewable()]) == 1
            picker, = [w for w in widgets if w.winfo_class() == "TCombobox"
                       and "Practice window" in str(w.cget("values"))]
            self.assertTrue(picker.winfo_viewable())
            picker.current(0)
            submit("type sample")
            yield "background result", lambda: "Background" in history.get(0)
            self.assertTrue(visible())
            self.assertNotIn("sample", history.get(0))
            self.assertNotIn("Practice window", history.get(0))
            self.assertIn("Sent", history.get(0))
            api.return_value.append.assert_called_once_with(document, "sample")
            self.assertEqual(editor.actions, [])
            selectors["Act"].invoke()
            self.assertTrue(run.cget("text").startswith("Run"))
            for index, task in enumerate((*TASKS, INTERRUPT, FOLLOW_UP), 1):
                submit(task)
                yield f"dispatch {index}", arrived.is_set
                self.assertEqual(editor.actions, EXPECTED[:index])
                self.assertIn(root.state(), ("iconic", "withdrawn"))
                if task == INTERRUPT:
                    # Reopen Cloudy as a user would while a step is in flight.
                    root.deiconify()
                    yield "reopen for Stop", visible
                    submit("type discard")
                    stop.invoke()
                arrived.clear()
                resume.set()
                if task != INTERRUPT:
                    yield f"restore {index}", visible
            self.assertFalse(timed_out.is_set())
            self.assertEqual(editor.actions, EXPECTED)
            self.assertEqual(editor.text, "Report-v2.txt")
            close = root.protocol("WM_DELETE_WINDOW")
            self.assertTrue(close)
            root.tk.call(close)
            self.assertTrue(root.destroyed, "Close left the Tk window alive")

        errors = []
        finished = False

        class Fixture(tk.Tk):
            destroyed = False

            def readprofile(self, *args):
                pass  # Never source Tk profile files.

            def destroy(self):
                super().destroy()
                self.destroyed = True

            def report_callback_exception(self, exc_type, exc, tb):
                errors.append(exc)
                self.quit()

            def mainloop(self, *args):
                script = steps(self)

                def advance():
                    nonlocal finished
                    try:
                        stage, ready = next(script)
                    except StopIteration:
                        finished = True
                        return
                    deadline = time.monotonic() + 5

                    def poll():
                        if ready():
                            advance()
                        elif time.monotonic() >= deadline:
                            raise AssertionError(f"Tk timed out waiting for {stage}")
                        else:
                            self.after(15, poll)

                    self.after(0, poll)

                self.after(0, advance)
                try:
                    super().mainloop(*args)
                finally:
                    resume.set()
                    if not self.destroyed:
                        self.destroy()

        document = object()
        with patch.object(tk, "Tk", Fixture), patch.object(gui, "planner_for") as planner, \
                patch.object(gui.voice, "Microphone") as mic, patch.object(engine, "capture") as capture, \
                patch.object(gui, "_show_marker", observe_marker), patch.object(gui, "_editor_api") as api:
            api.return_value.targets.return_value = [(document, "Practice window")]
            gui.run(editor)
        if errors:
            raise errors[0]
        self.assertTrue(finished, "Tk exited before the close request")
        planner.assert_not_called()
        mic.assert_not_called()
        capture.assert_not_called()

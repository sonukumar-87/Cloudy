"""First-run Tk smoke for the disposable Windows and X11 jobs in native.py."""

import os
from pathlib import Path
import sys
import tempfile
import threading
from types import SimpleNamespace
import unittest
from unittest.mock import DEFAULT, Mock, patch


def _ready(widget):
    # On Windows the Toplevel maps before the selected Notebook page and
    # its controls. Wait for the next click target, not just the window.
    return widget.winfo_viewable() and min(widget.winfo_width(), widget.winfo_height()) > 1


def _click(widget, point=None):
    """Run Tk's class bindings without warping the pointer or sending OS input."""
    _check_box(widget, widget.master)
    x, y = point or (widget.winfo_width() // 2, widget.winfo_height() // 2)
    widget.event_generate("<Enter>", x=x, y=y)
    widget.event_generate("<ButtonPress-1>", x=x, y=y)
    widget.event_generate("<ButtonRelease-1>", x=x, y=y, state=0x100)
    widget.event_generate("<Leave>", x=-1, y=-1)


def _check_box(widget, parent):
    x, y = widget.winfo_x(), widget.winfo_y()
    w, h = widget.winfo_width(), widget.winfo_height()
    if not widget.winfo_viewable() or min(w, h) <= 1:
        raise AssertionError(f"Missing or collapsed control {widget}")
    if x < 0 or y < 0 or x + w > parent.winfo_width() or y + h > parent.winfo_height():
        raise AssertionError(f"{widget} outside {parent}")
    if widget.winfo_class() in ("Label", "Button", "TButton", "TCombobox", "TEntry"):
        if w < widget.winfo_reqwidth() or h < widget.winfo_reqheight():
            raise AssertionError(f"Clipped {widget} at {w}x{h}")


def _tab_centers(hits, widths):
    # A partially visible tab can still be selected programmatically.
    centers = []
    for index, needed in enumerate(widths):
        pixels = [x for x, hit in enumerate(hits) if hit == index]
        if not pixels or len(pixels) < needed or pixels[-1] - pixels[0] + 1 != len(pixels):
            raise AssertionError(f"Missing or clipped notebook tab {index}")
        centers.append(pixels[len(pixels) // 2])
    return centers


class FirstRunSmoke(unittest.TestCase):
    def _layout(self, setup, *, compact=False):
        import tkinter as tk
        from tkinter import ttk

        win, tabs = setup.window, setup.tabs
        win.update_idletasks()
        sw, sh = win.winfo_screenwidth(), win.winfo_screenheight()
        if compact:
            sw, sh = min(sw, 1024), min(sh, 720)
        self.assertGreaterEqual(min(win.winfo_rootx(), win.winfo_rooty()), 0)
        self.assertLessEqual(win.winfo_rootx() + win.winfo_width(), sw)
        self.assertLessEqual(win.winfo_rooty() + win.winfo_height(), sh)
        page = tabs.nametowidget(str(tabs.select()))

        def check_children(parent):
            for child in parent.winfo_children():
                if parent is tabs and child is not page:
                    continue
                if child is setup.ollama_download and setup.provider.get() != "Ollama":
                    self.assertFalse(child.winfo_ismapped())
                    continue
                _check_box(child, parent)
                if isinstance(child, ttk.Entry):
                    self.assertEqual(child.xview(), (0.0, 1.0), str(child))
                if isinstance(child, tk.Label) and int(child["height"]) > 0:
                    # A fixed number of lines masks overflow in winfo_reqheight.
                    options = {k: child[k] for k in ("text", "font", "wraplength", "padx", "pady",
                                                     "borderwidth", "highlightthickness")}
                    natural = tk.Label(win, **options)
                    try:
                        self.assertLessEqual(natural.winfo_reqheight(), child.winfo_height(), str(child))
                    finally:
                        natural.destroy()
                check_children(child)

        check_children(win)
        # ttk.Notebook has no tab bounding-box method. Hit-test the header and
        # compare each target with its title measured by the active Tk theme.
        y = page.winfo_y() // 2
        hits = []
        for x in range(tabs.winfo_width()):
            try:
                hits.append(tabs.index(f"@{x},{y}"))
            except (tk.TclError, ValueError):
                hits.append(None)
        style = ttk.Style(win)
        widths = []
        self.assertEqual(len(tabs.tabs()), 5)
        for index in range(len(tabs.tabs())):
            state = ("selected",) if index == setup.index else ()
            font = style.lookup("TNotebook.Tab", "font", state) or "TkDefaultFont"
            title = tabs.tab(index, "text")
            self.assertTrue(title)
            self.assertLessEqual(int(win.tk.call("font", "metrics", font, "-linespace")), page.winfo_y())
            widths.append(int(win.tk.call("font", "measure", font, title)))
        return [(x, y) for x in _tab_centers(hits, widths)]

    def test_setup_preview_finish_and_reopen(self):
        portable = Path(__file__).resolve().parents[1]
        with patch.object(sys, "path", [str(portable / "tests"), str(portable), *sys.path]):
            from test_native_desktop_sequence import _hosted_display, _widgets
            if not _hosted_display():
                self.skipTest("requires ci/native.py on a disposable hosted desktop")
            from cloudy_portable import __main__ as cli, gui, welcome
        import tkinter as tk

        errors = []
        finished = False
        background = gui._background
        fixture_models = ("fixture-small", "fixture-large")
        release_catalog = threading.Event()

        def list_models(cancel):
            # Hold the response until Tk has checked the in-flight controls.
            # Never block the event loop if discovery moves onto the UI thread.
            if threading.current_thread() is threading.main_thread():
                raise AssertionError("Model discovery ran on the Tk thread")
            if not release_catalog.wait(5) or cancel.is_set():
                raise AssertionError("Model discovery stopped early")
            return fixture_models

        class Root(tk.Tk):
            destroyed = False

            def readprofile(self, *args):
                pass  # Never source Tcl or Python profile files.

            def destroy(self):
                super().destroy()
                self.destroyed = True

            def mainloop(self, *args):
                try:
                    super().mainloop(*args)
                finally:
                    if not self.destroyed:
                        self.destroy()

            def report_callback_exception(self, exc_type, exc, tb):
                errors.append(exc)
                self.quit()

        def codex_picker(app):
            providers, box, find = app.providers, app.model_box, app.scan_models
            yield lambda: all(_ready(w) for w in (providers, box, find, app.run_button))
            _check_box(providers, providers.master)
            self.assertTrue(providers.instate(("readonly", "!disabled")))
            providers.current(providers.tk.splitlist(providers["values"]).index("Codex"))
            providers.event_generate("<<ComboboxSelected>>")
            yield lambda: app.provider == "codex" and _ready(find)
            _check_box(box, box.master)
            self.assertTrue(box.instate(("!readonly", "!disabled")))
            self.assertEqual(find["text"], "Find models")
            self.assertNotEqual(str(find["state"]), "disabled")
            self.assertEqual(box.tk.splitlist(box["values"]), ())
            self.assertEqual((box.get(), app.model.get()), ("", ""))
            self.assertIn("Codex", app.mode_hint["text"])
            self.assertNotEqual(str(app.run_button["state"]), "disabled")
            catalog.assert_not_called()

            # Keep the tour's no-background-work guard everywhere except this
            # click. Exercise the real worker, event queue and Tk polling loop.
            try:
                with patch.object(gui, "_background", background):
                    _click(find)
                cancel = app._codex_scan
                self.assertIsNotNone(cancel)
                self.assertEqual(str(find["state"]), "disabled")
            finally:
                release_catalog.set()
            yield lambda: app.model_scan is None
            catalog.assert_called_once_with(cancel)
            self.assertFalse(cancel.is_set())
            self.assertIsNone(app._codex_scan)
            self.assertNotEqual(str(find["state"]), "disabled")
            self.assertEqual(box.tk.splitlist(box["values"]), fixture_models)
            self.assertIn("Codex default", app.notice.get())
            self.assertEqual((box.current(), box.get(), app.model.get()), (-1, "", ""))
            self.assertNotEqual(str(app.run_button["state"]), "disabled")

            # A listed choice must update the bound model and restore readiness
            # after an invalid edit. Never press Run or submit the draft.
            box.insert(0, "invalid id")
            self.assertEqual(str(app.run_button["state"]), "disabled")
            box.current(1)
            box.event_generate("<<ComboboxSelected>>")
            self.assertEqual((box.get(), app.model.get()), (fixture_models[1], fixture_models[1]))
            self.assertNotEqual(str(app.run_button["state"]), "disabled")
            self.assertEqual(app.entry.get(), "unsent draft")
            self.assertFalse(app.images.get() or app.current or app.pending or app.recent)

        def tour(app):
            yield lambda: app.setup is not None and _ready(app.setup.next)
            setup = app.setup
            self.assertEqual(setup.tabs.index("current"), 0)
            self.assertEqual(str(setup.back["state"]), "disabled")
            self.assertIsNone(app.root.grab_current())
            app.entry.insert(0, "unsent draft")
            self._layout(setup)
            _click(setup.next)
            yield lambda: setup.index == 1 and _ready(setup.apply_planner)
            self._layout(setup)
            options = setup.provider.tk.splitlist(setup.provider["values"])
            for name in ("Codex", "OpenAI", "Ollama", "OpenRouter"):
                setup.provider.current(options.index(name))
                setup.provider.event_generate("<<ComboboxSelected>>")
                yield lambda: setup.apply_planner["text"] == f"Use {name}"
                self.assertIn(name, setup.detail["text"])
                self._layout(setup)
                self.assertEqual((app.provider_name.get(), app.provider), ("Native", "native"))
                self.assertFalse(app.images.get())

            # Closing midway must not mark setup complete or lose the page.
            setup.window.tk.call(setup.window.protocol("WM_DELETE_WINDOW"))
            yield lambda: not setup.window.winfo_viewable()
            self.assertTrue(welcome.should_show())
            _click(app.setup_button)
            yield lambda: _ready(setup.apply_planner)
            self._layout(setup)
            self.assertIs(app.setup, setup)
            self.assertEqual(setup.index, 1)
            self.assertEqual(setup.apply_planner["text"], "Use OpenRouter")
            self.assertEqual(app.provider, "native")
            _click(setup.apply_planner)
            yield lambda: not setup.window.winfo_viewable()
            self.assertEqual((app.provider_name.get(), app.provider), ("OpenRouter", "openrouter"))
            self.assertFalse(app.images.get())
            self.assertFalse(app.model_box.instate(("disabled",)))
            self.assertTrue(welcome.should_show())
            _click(app.setup_button)
            yield lambda: _ready(setup.next)
            _click(setup.next)
            yield lambda: setup.index == 2 and "missing" in setup.health["text"].lower()
            self._layout(setup)
            _click(setup.next)
            yield lambda: setup.index == 3
            self._layout(setup)
            _click(setup.back)
            yield lambda: setup.index == 2
            _click(setup.next)
            yield lambda: setup.index == 3
            _click(setup.next)
            yield lambda: setup.index == 4 and setup.next["text"] == "Done"
            self._layout(setup)

            # Exercise a real constrained client area with room for window
            # decorations and a taskbar on a 720px display. Leave the OS alone.
            win = setup.window
            width = min(600, win.winfo_screenwidth() - 32)
            height = min(640, win.winfo_screenheight() - 80)
            win.geometry(f"{width}x{height}+12+12")
            yield lambda: (win.winfo_width(), win.winfo_height()) == (width, height)
            points = self._layout(setup, compact=True)
            for index in range(5):
                _click(setup.tabs, points[index])
                yield lambda: (setup.index == index and setup.tabs.index("current") == index and
                               _ready(setup.tabs.nametowidget(str(setup.tabs.select()))))
                if index == 1:
                    setup.provider.current(options.index("Ollama"))
                    setup.provider.event_generate("<<ComboboxSelected>>")
                    yield lambda: setup.ollama_download.winfo_viewable()
                    self.assertEqual(app.provider, "openrouter")
                points = self._layout(setup, compact=True)

            sample, = [w for w in _widgets(setup.window)
                       if isinstance(w, tk.Button) and w["text"] == "Open calculator"]
            _click(sample)
            self.assertEqual(setup.example["text"], "Open calculator")
            self._layout(setup, compact=True)
            self.assertEqual(app.entry.get(), "unsent draft")
            self.assertFalse(app.current or app.pending or app.recent)
            _click(setup.next)
            yield lambda: not setup.window.winfo_viewable() and setup.index == 0
            self.assertEqual(app.provider, "openrouter")
            self.assertFalse(welcome.should_show())
            self.assertEqual(welcome._flag().read_bytes(), b"")
            _click(app.setup_button)
            yield lambda: _ready(setup.skip)
            _click(setup.skip)
            yield lambda: not setup.window.winfo_viewable()
            yield from codex_picker(app)

        class Preview(gui._Preview):
            def __init__(self, root, desktop):
                super().__init__(root, desktop)
                steps = tour(self)
                ready = next(steps)

                def advance():
                    nonlocal ready, finished
                    if ready():
                        try:
                            ready = next(steps)
                        except StopIteration:
                            root.after_cancel(timer)
                            root.tk.call(root.protocol("WM_DELETE_WINDOW"))
                            finished = root.destroyed
                            if not finished:
                                root.quit()
                            return
                    root.after(15, advance)

                def timeout():
                    # Point native.py's failure annotation to the waiting step.
                    steps.throw(AssertionError("Timed out in first-run setup"))

                timer = root.after(10000, timeout)
                root.after(15, advance)

        # Only the welcome decision sees a non-CI environment. Keep the actual
        # runner opt-in and X11 display checks intact throughout the test.
        with tempfile.TemporaryDirectory() as home:
            profile = dict.fromkeys(("HOME", "USERPROFILE", "LOCALAPPDATA", "APPDATA",
                                     "XDG_CONFIG_HOME", "XDG_DATA_HOME"), home)
            desktop = Mock(spec_set=())
            with (
                patch.dict(os.environ, profile),
                patch.object(welcome, "os", SimpleNamespace(getenv=profile.get)),
                patch.object(tk, "Tk", Root),
                patch.object(gui, "_Preview", Preview),
                patch.object(cli, "desktop", return_value=desktop),
                patch.object(gui, "QuickTray"),
                patch.object(gui, "codex_models", side_effect=list_models) as catalog,
                patch.multiple(gui, _background=DEFAULT, _execute=DEFAULT, planner_for=DEFAULT,
                               _capture=DEFAULT, installed_models=DEFAULT, openrouter_catalog=DEFAULT) as services,
                patch.multiple(gui.voice, Microphone=DEFAULT, install_model=DEFAULT, devices=DEFAULT) as audio,
                patch.object(gui.voice, "doctor", return_value={"model": "missing"}) as doctor,
            ):
                self.assertEqual(welcome._flag(), Path(home) / "Cloudy" / "welcome.finished")
                self.assertTrue(welcome.should_show())
                status = cli.main([])
                if errors:
                    raise errors[0]
                self.assertEqual(status, 0)
                self.assertTrue(finished)
                doctor.assert_called_once_with()
                catalog.assert_called_once()
                for effect in (*services.values(), *audio.values()):
                    effect.assert_not_called()
                self.assertFalse(desktop.mock_calls)
                with patch.object(gui, "run") as reopen:
                    self.assertEqual(cli.main([]), 0)
                    reopen.assert_called_once_with(desktop)

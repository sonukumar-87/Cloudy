"""Real Tk speech settings on an opted-in hosted Windows desktop or private Xvfb."""

import os
from pathlib import Path
import sys
from types import SimpleNamespace
import unittest
from unittest.mock import DEFAULT, Mock, patch


_CI = Path(__file__).resolve().parent


class VoiceOptionsSmoke(unittest.TestCase):
    def test_configure_without_recording_playing_or_connecting(self):
        paths = [str(_CI), str(_CI.parent / "tests"), str(_CI.parent)]
        with patch.object(sys, "path", [*paths, *sys.path]):
            from test_native_desktop_sequence import _hosted_display, _widgets
            if not _hosted_display():
                self.skipTest("requires an opted-in hosted desktop")
            from first_run import _check_box, _click, _ready
            from cloudy_portable import gui, live_input, openai_speech, replies, welcome
            from cloudy_portable import speech_options as options
        import tkinter as tk

        errors = []

        class Root(tk.Tk):
            destroyed = False

            def readprofile(self, *args):
                pass  # Do not source runner-specific Tcl or Python profiles.

            def report_callback_exception(self, exc_type, exc, tb):
                errors.append(exc)
                self.quit()

            def destroy(self):
                super().destroy()
                self.destroyed = True

        def idle(app, expected):
            self.assertEqual(app.speech_choice, expected)
            self.assertIsNone(app.mic)
            self.assertFalse(app.listening or app.spoken_replies.is_playing)
            self.assertFalse(app.current or app.pending or app.recent)
            self.assertEqual(app.entry.get(), "Unsent draft")
            self.assertEqual(app.device.current(), 2)
            self.assertEqual(app.inputs[2], 7)
            self.assertEqual(app.provider, "native")
            self.assertFalse(app.images.get())

        def layout(panel, cancel):
            win = panel.window
            win.update_idletasks()
            self.assertIsNone(win.grab_current())
            self.assertGreaterEqual(min(win.winfo_rootx(), win.winfo_rooty()), 0)
            self.assertLessEqual(win.winfo_rootx() + win.winfo_width(), win.winfo_screenwidth())
            self.assertLessEqual(win.winfo_rooty() + win.winfo_height(), win.winfo_screenheight())
            # The canvas body may extend below the viewport. The disclosure,
            # setup warning and both actions must fit outside the scroll area.
            footer = panel.disclosure.master
            for widget in (panel.canvas, footer, *_widgets(footer)):
                _check_box(widget, widget.master)
            self.assertGreaterEqual(footer.winfo_y(), panel.canvas.winfo_y() + panel.canvas.winfo_height())
            self.assertLessEqual(cancel.winfo_x() + cancel.winfo_width(), panel.apply_button.winfo_x())

        def reveal(widget, canvas):
            # Exercise the actual focus binding without injecting desktop input.
            # Windows may map our transient while the hosted runner still
            # owns foreground focus. No physical click activated it. Activate
            # only this disposable test window and require real FocusIn events.
            if sys.platform == "win32" and widget.focus_get() is None:
                widget.focus_force()
            else:
                widget.focus_set()
            yield lambda: widget.focus_get() is widget
            canvas.update_idletasks()
            _check_box(widget, widget.master)
            x = widget.winfo_rootx() - canvas.winfo_rootx()
            y = widget.winfo_rooty() - canvas.winfo_rooty()
            self.assertGreaterEqual(min(x, y), 0, str(widget))
            self.assertLessEqual(x + widget.winfo_width(), canvas.winfo_width(), str(widget))
            self.assertLessEqual(y + widget.winfo_height(), canvas.winfo_height(), str(widget))

        def tour(app):
            yield lambda: _ready(app.scan) and _ready(app.entry)
            app.entry.insert(0, "Unsent draft")
            _click(app.scan)
            yield lambda: app.device_scan is None and len(app.inputs) == 3
            app.device.current(2)
            app.device.event_generate("<<ComboboxSelected>>")
            default = options.SpeechChoice()
            idle(app, default)

            app._open_voice_options()
            panel = app.voice_options
            self.assertIsInstance(panel, options.VoiceOptions)
            win = panel.window
            cancel, = [w for w in _widgets(win) if isinstance(w, tk.Button) and w["text"] == "Cancel"]
            radios = {str(w["value"]): w for w in _widgets(win)
                      if isinstance(w, tk.Radiobutton) and str(w["variable"]) == str(panel.reply)}
            self.assertEqual(set(radios), {"off", "system", *options.MODELS})

            def panel_ready():
                # The footer can map before the controls inside the canvas on Windows.
                return all(_ready(w) for w in (panel.local, panel.hosted, *radios.values(),
                                               panel.voice_box, cancel, panel.apply_button))

            yield panel_ready
            self.assertEqual((panel.live.get(), panel.reply.get(), panel.voice.get()), (False, "off", "marin"))
            self.assertTrue(panel.voice_box.instate(("disabled",)))
            self.assertIn("local", panel.disclosure["text"].lower())
            layout(panel, cancel)

            # Constrain this client only. Leave the host's resolution and DPI alone.
            width, height = min(380, win.winfo_width()), min(380, win.winfo_height())
            win.geometry(f"{width}x{height}+12+12")
            yield lambda: (win.winfo_width(), win.winfo_height()) == (width, height)
            panel.hosted.invoke()
            self.assertIn("microphone audio", panel.disclosure["text"])
            self.assertNotIn("brief status text", panel.disclosure["text"])
            radios[options.MODELS[0]].invoke()
            self.assertIn("OpenAI", panel.disclosure["text"])
            self.assertIn("microphone audio", panel.disclosure["text"])
            self.assertIn("brief status text", panel.disclosure["text"])
            self.assertIn("OPENAI_API_KEY", panel.notice["text"])
            self.assertIn("websocket-client", panel.notice["text"])
            self.assertEqual(str(panel.apply_button["state"]), "disabled")
            self.assertTrue(panel.voice_box.instate(("readonly",)))
            layout(panel, cancel)
            self.assertLess(panel.canvas.yview()[1] - panel.canvas.yview()[0], 1)
            for radio in (panel.hosted, *radios.values()):
                yield from reveal(radio, panel.canvas)
            yield from reveal(panel.voice_box, panel.canvas)
            panel.voice_box.current(options.VOICES.index("cedar"))
            panel.voice_box.event_generate("<<ComboboxSelected>>")
            before = panel.canvas.yview()[0]
            self.assertGreater(before, 0)
            if win.tk.call("tk", "windowingsystem") == "x11":
                panel.voice_box.event_generate("<Button-4>")
                panel.voice_box.event_generate("<ButtonRelease-4>")
            else:
                panel.voice_box.event_generate("<MouseWheel>", delta=120)
            self.assertLess(panel.canvas.yview()[0], before)
            self.assertEqual(panel.voice.get(), "cedar")
            yield from reveal(panel.local, panel.canvas)
            layout(panel, cancel)
            panel.apply_button.invoke()
            self.assertTrue(win.winfo_viewable())
            idle(app, default)

            # Closing a paid draft must not keep even the uncommitted voice.
            win.tk.call(win.protocol("WM_DELETE_WINDOW"))
            yield lambda: not win.winfo_viewable()
            app._open_voice_options()
            yield panel_ready
            self.assertEqual((panel.live.get(), panel.reply.get(), panel.voice.get()), (False, "off", "marin"))
            radios["system"].invoke()
            self.assertTrue(panel.voice_box.instate(("disabled",)))
            self.assertEqual(panel.notice["text"], "")
            self.assertEqual(str(panel.apply_button["state"]), "normal")
            _click(panel.apply_button)
            yield lambda: not win.winfo_viewable() and _ready(app.setup_button)
            system = options.SpeechChoice(reply="system")
            idle(app, system)

            # Enter through the real Listening page, with no model or credentials.
            _click(app.setup_button)
            setup = app.setup
            yield lambda: _ready(setup.tabs)
            setup.tabs.select(2)
            yield lambda: _ready(setup.voice_options)
            _click(setup.voice_options)
            yield lambda: not setup.window.winfo_viewable() and panel_ready()
            self.assertIs(app.voice_options, panel)
            self.assertEqual(panel.reply.get(), "system")
            # Simulate only the readiness decision. Never create or read an API key.
            self.enterContext(patch.object(options, "_setup_needed", return_value=""))
            radios[options.MODELS[-1]].invoke()
            self.assertNotIn("microphone audio", panel.disclosure["text"])
            self.assertIn("brief status text", panel.disclosure["text"])
            panel.hosted.invoke()
            panel.voice_box.current(options.VOICES.index("cedar"))
            panel.voice_box.event_generate("<<ComboboxSelected>>")
            self.assertEqual(panel.apply_button["text"], "Apply paid API")
            self.assertEqual(str(panel.apply_button["state"]), "normal")
            layout(panel, cancel)

            # Verify Tk's real traversal graph, including the now enabled voice.
            seen = set()
            control = panel.local
            while control and control not in seen:
                seen.add(control)
                control = control.tk_focusNext()
            for widget in (panel.local, panel.hosted, *radios.values(), panel.voice_box,
                           cancel, panel.apply_button):
                self.assertIn(widget, seen)
            self.assertIs(control, panel.local)
            idle(app, system)
            _click(panel.apply_button)
            yield lambda: not win.winfo_viewable()
            paid = options.SpeechChoice(True, options.MODELS[-1], "cedar")
            idle(app, paid)

            app._open_voice_options()
            yield panel_ready
            self.assertEqual((panel.live.get(), panel.reply.get(), panel.voice.get()),
                             (paid.live, paid.reply, paid.voice))
            panel.local.invoke()
            radios["off"].invoke()
            _click(cancel)
            yield lambda: not win.winfo_viewable()
            idle(app, paid)
            app._open_voice_options()
            yield lambda: _ready(panel.hosted)
            yield from reveal(panel.hosted, panel.canvas)
            self.assertNotEqual(app.state.get(), "Stopped")
            panel.hosted.event_generate("<KeyPress-Escape>")
            yield lambda: not win.winfo_viewable()
            self.assertEqual(app.state.get(), "Stopped")
            idle(app, paid)
            # Quit with the child open to exercise cleanup of both windows.
            app._open_voice_options()
            yield lambda: _ready(panel.apply_button)

        def run(root, app):
            steps = tour(app)
            ready = next(steps)
            finished = False

            def advance():
                nonlocal ready, finished
                if ready():
                    try:
                        ready = next(steps)
                    except StopIteration:
                        root.after_cancel(timer)
                        root.tk.call(root.protocol("WM_DELETE_WINDOW"))
                        finished = True
                        if not root.destroyed:
                            root.quit()
                        return
                root.after(15, advance)

            def timeout():
                # Keep the waiting line in native.py's failure annotation.
                steps.throw(AssertionError("Timed out in voice options"))

            timer = root.after(12000, timeout)
            root.after(15, advance)
            root.mainloop()
            if errors:
                raise errors[0]
            self.assertTrue(finished, "Preview closed before the speech checks finished")
            self.assertTrue(root.destroyed and app.closed, "Preview did not close both windows")

        desktop = Mock(spec_set=())
        with (
            patch.object(options, "os", SimpleNamespace(getenv={}.get)),
            patch.object(options, "_has_transport", return_value=False),
            patch.dict(sys.modules, {"sounddevice": None, "websocket": None}),
            patch.object(gui, "QuickTray"),
            patch.object(gui.voice, "devices", return_value=[(3, "Input A"), (7, "Input B")]) as devices,
            patch.object(gui.voice, "doctor", return_value={"model": "missing"}),
            patch.multiple(gui.voice, Microphone=DEFAULT, install_model=DEFAULT) as audio,
            patch.object(live_input, "Microphone") as live,
            patch.object(replies.Replies, "play") as play,
            patch.multiple(openai_speech, _connect=DEFAULT, synthesize=DEFAULT) as transport,
            patch.object(welcome, "_finish") as finish,
            patch.multiple(gui, _execute=DEFAULT, planner_for=DEFAULT, _capture=DEFAULT,
                           installed_models=DEFAULT, openrouter_catalog=DEFAULT) as services,
        ):
            root = Root()
            try:
                run(root, gui._Preview(root, desktop))
                devices.assert_called_once_with()
                for effect in (*services.values(), *audio.values(), *transport.values(), live, play, finish):
                    effect.assert_not_called()
                self.assertFalse(desktop.mock_calls)
            finally:
                if not root.destroyed:
                    root.destroy()


if __name__ == "__main__":
    # Also discoverable as ("voice_options.py", "VoiceOptionsSmoke", "ci")
    # inside native._CONTROLS, where the X11 window manager is already active.
    if os.getenv("CLOUDY_PORT_SMOKE") != "1" or os.getenv("RUNNER_ENVIRONMENT") != "github-hosted":
        raise SystemExit("Requires an explicitly opted-in hosted runner.")
    with patch.object(sys, "path", [str(_CI), *sys.path]):
        import native
    if sys.platform == "linux":
        with native._window_manager():
            native._run("voice_options.py", "VoiceOptionsSmoke", "ci")
    elif sys.platform == "win32":
        native._run("voice_options.py", "VoiceOptionsSmoke", "ci")
    else:
        raise SystemExit("Requires hosted Windows or private X11.")

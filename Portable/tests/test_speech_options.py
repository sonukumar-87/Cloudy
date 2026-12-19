"""Headless voice settings. No Tcl, devices, real credentials, playback or service calls."""

from dataclasses import FrozenInstanceError
from pathlib import Path
import sys
from types import SimpleNamespace
import unittest
from unittest.mock import MagicMock, Mock, patch

with patch.object(sys, "path", [str(Path(__file__).resolve().parents[1]), *sys.path]):
    from cloudy_portable import speech_options as options

SpeechChoice = options.SpeechChoice


class Variable:
    def __init__(self, master, value=False):
        self.value = value
        self.writers = []

    def get(self):
        return self.value

    def set(self, value):
        self.value = value
        for writer in self.writers:
            writer("variable", "", "write")

    def trace_add(self, mode, callback):
        assert mode == "write"
        self.writers.append(callback)


class OptionsTests(unittest.TestCase):
    def setUp(self):
        self.tk = tk = MagicMock()
        tk.StringVar = tk.BooleanVar = Variable
        self.buttons = {}
        self.radios = {}

        def control(parent, **kw):
            widget = MagicMock()
            if "command" in kw:
                self.buttons[kw["text"]] = widget
                widget.invoke.side_effect = kw["command"]
            elif "variable" in kw:
                self.radios[kw["text"]] = widget
                widget.invoke.side_effect = lambda: kw["variable"].set(kw["value"])
            return widget

        tk.Button.side_effect = tk.Label.side_effect = tk.Radiobutton.side_effect = control
        root = MagicMock()
        root.winfo_screenwidth.return_value = 1280
        root.winfo_screenheight.return_value = 800
        root.winfo_pixels.side_effect = lambda value: round(int(value[:-1]) * 96 / 72)
        self.app = SimpleNamespace(root=root, tk=tk, bold=("Test", 10, "bold"), normal=("Test", 10),
                                   small=("Test", 9), speech_choice=SpeechChoice(), setup=None,
                                   _apply_speech_choice=Mock(return_value=True))
        self.apply = self.app._apply_speech_choice
        self.env = Mock(return_value="fixture-only-secret")
        self._enter(patch.object(options, "os", SimpleNamespace(getenv=self.env)))
        self.transport = self._enter(patch.object(options, "_has_transport", return_value=True))
        self.spec = self._enter(patch.object(options.importlib.util, "find_spec", return_value=object()))
        self.panel = options.VoiceOptions(self.app)
        self.env.assert_not_called()
        self.transport.assert_not_called()

    def _enter(self, context):
        self.addCleanup(context.stop)
        return context.start()

    def test_default_is_local_immutable_and_cancel_discards_draft(self):
        p = self.panel
        self.assertEqual(self.app.speech_choice, SpeechChoice(False, "off", "marin"))
        with self.assertRaises(FrozenInstanceError):
            self.app.speech_choice.live = True
        p.show()
        p.voice_box.configure.assert_called_with(state="disabled")
        p.apply_button.configure.assert_called_with(text="Apply", state="normal")
        self.env.assert_not_called()
        self.transport.assert_not_called()
        self.spec.assert_not_called()
        self.assertIn("Parakeet v3 · Recommended", self.radios)
        self.radios["GPT Live · OpenAI API"].invoke()
        self.radios[options.MODELS[0]].invoke()
        p.voice.set("cedar")
        self.apply.assert_not_called()
        self.buttons["Cancel"].invoke()
        p.apply_button.invoke()
        self.apply.assert_not_called()
        p.show()
        self.assertEqual((p.live.get(), p.reply.get(), p.voice.get()), (False, "off", "marin"))
        p.window.grab_set.assert_not_called()
        p.window.focus_force.assert_not_called()

    def test_load_latest_on_each_show_and_system_needs_no_hosted_setup(self):
        p = self.panel
        p.show()
        self.radios["System · installed voice"].invoke()
        p.voice_box.configure.assert_called_with(state="disabled")
        self.apply.assert_not_called()
        p.apply_button.invoke()
        self.apply.assert_called_once_with(SpeechChoice(False, "system", "marin"))
        self.env.assert_not_called()
        self.transport.assert_not_called()
        self.spec.assert_not_called()
        self.app.speech_choice = SpeechChoice(True, options.MODELS[1], "verse")
        p.show()
        self.assertEqual((p.live.get(), p.reply.get(), p.voice.get()), (True, options.MODELS[1], "verse"))
        p.voice_box.configure.assert_called_with(state="readonly")
        p.hosted.focus_set.assert_called_once()
        self.assertEqual(self.apply.call_count, 1)
        self.assertEqual(p.close(), "break")
        self.assertEqual(self.apply.call_count, 1)

    def test_independent_paid_choices_disclose_only_selected_data_and_apply_once(self):
        p = self.panel
        self.assertEqual(options.MODELS, ("gpt-realtime-2.1-mini", "gpt-realtime-2.1"))
        self.assertEqual(self.tk.ttk.Combobox.call_args.kwargs["values"],
                         ("marin", "cedar", "alloy", "ash", "ballad", "coral", "echo", "sage", "shimmer", "verse"))
        for live, reply in ((True, "off"), (True, "system"), (False, options.MODELS[0]),
                            (False, options.MODELS[1]), (True, options.MODELS[0])):
            with self.subTest(live=live, reply=reply):
                self.apply.reset_mock()
                p.show()
                p.live.set(live)
                p.reply.set(reply)
                gpt = reply in options.MODELS
                p.voice_box.configure.assert_called_with(state="readonly" if gpt else "disabled")
                if gpt:
                    p.voice.set("sage")
                summary = p.disclosure.configure.call_args.kwargs["text"]
                self.assertIn("OpenAI", summary)
                self.assertIn("separately from ChatGPT", summary)
                self.assertEqual("microphone audio" in summary, live)
                self.assertEqual("brief status text" in summary, gpt)
                p.apply_button.configure.assert_called_with(text="Apply paid API", state="normal")
                self.apply.assert_not_called()
                p.apply_button.invoke()
                self.apply.assert_called_once_with(SpeechChoice(live, reply, "sage" if gpt else "marin"))
        self.tk.Entry.assert_not_called()
        self.tk.ttk.Entry.assert_not_called()
        self.assertNotIn("fixture-only-secret", repr(self.tk.mock_calls))
        self.assertNotIn("fixture-only-secret", repr(self.apply.mock_calls))

    def test_missing_paid_setup_gives_actionable_guidance_no_fallback(self):
        p = self.panel
        for key, transport in (("", False), ("   ", True), ("fixture", False)):
            with self.subTest(missing_key=not key.strip(), transport=transport):
                self.env.return_value = key
                self.transport.return_value = transport
                p.show()
                p.reply.set(options.MODELS[0])
                text = p.notice.configure.call_args.kwargs["text"]
                self.assertEqual("OPENAI_API_KEY" in text, not key.strip())
                self.assertEqual("pip install" in text, not transport)
                self.assertEqual("websocket-client" in text, not transport)
                p.apply_button.configure.assert_called_with(text="Apply paid API", state="disabled")
                p.apply_button.invoke()
                self.assertEqual(p.reply.get(), options.MODELS[0])
                self.apply.assert_not_called()
                self.assertEqual(self.app.speech_choice, SpeechChoice())
        p.reply.set("off")
        self.assertEqual(p.notice.configure.call_args.kwargs["text"], "")
        p.apply_button.invoke()
        self.apply.assert_called_once_with(SpeechChoice())

    def test_standalone_setup_keeps_key_and_library_fixes_separate(self):
        for platform, repair in (("win32", "Reinstall the Cloudy EXE"),
                                 ("linux", "Replace the extracted Cloudy bundle")):
            with self.subTest(platform=platform), patch.object(sys, "frozen", True, create=True), \
                    patch.object(sys, "platform", platform):
                self.tk.Label.reset_mock()
                p = options.VoiceOptions(self.app)
                p.show()
                labels = " ".join(c.kwargs.get("text", "") for c in self.tk.Label.call_args_list)
                self.assertIn("Set up → Listening → Download / verify Parakeet", labels)
                self.assertNotIn("packages", labels)
                for live in (True, False):
                    self.env.return_value = "fixture" if live else ""
                    self.transport.return_value = live
                    self.spec.return_value = None if live else object()
                    p.live.set(live)
                    p.reply.set("off" if live else options.MODELS[0])
                    text = p.notice.configure.call_args.kwargs["text"]
                    self.assertEqual("OPENAI_API_KEY" in text, not live)
                    self.assertIn(repair, text)
                    self.assertNotIn("pip", text)
                    self.assertNotIn("python", text.lower())
                    p.apply_button.invoke()
                    self.apply.assert_not_called()
                self.transport.return_value = True
                p._refresh()
                p.notice.configure.assert_called_with(text="Set OPENAI_API_KEY and restart Cloudy.")

    def test_malformed_key_blocks_paid_choices_before_any_connection(self):
        p = self.panel
        for live, reply in ((True, "off"), (False, options.MODELS[0])):
            p.show()
            for value in ("fixture ", "a b", "fixture\n", "fixture\x00", "fixturé", "x" * 4097):
                with self.subTest(live=live, length=len(value)):
                    self.env.return_value = value
                    p.live.set(live)
                    p.reply.set(reply)
                    p.apply_button.configure.assert_called_with(text="Apply paid API", state="disabled")
                    p.apply_button.invoke()
                    self.apply.assert_not_called()
                    notice = p.notice.configure.call_args.kwargs["text"]
                    self.assertIn("OPENAI_API_KEY", notice)
                    self.assertNotIn(value, notice)
        self.env.return_value = "x" * 4096
        p.show()
        p.reply.set(options.MODELS[0])
        p.apply_button.configure.assert_called_with(text="Apply paid API", state="normal")
        p.apply_button.invoke()
        self.apply.assert_called_once_with(SpeechChoice(reply=options.MODELS[0]))

    def test_missing_sounddevice_blocks_each_paid_route_but_local_remains_available(self):
        p = self.panel
        self.spec.side_effect = lambda name: None if name == "sounddevice" else object()
        p.show()
        for live, reply in ((True, "off"), (True, options.MODELS[0]), (False, options.MODELS[1])):
            with self.subTest(live=live, reply=reply):
                p.live.set(live)
                p.reply.set(reply)
                p.apply_button.configure.assert_called_with(text="Apply paid API", state="disabled")
                text = p.notice.configure.call_args.kwargs["text"]
                self.assertIn("sounddevice", text)
                self.assertNotIn("numpy", text)
                p.apply_button.invoke()
                self.apply.assert_not_called()
        p.reply.set("system")
        p.apply_button.invoke()
        self.apply.assert_called_once_with(SpeechChoice(reply="system"))

    def test_numpy_required_only_for_live_and_apply_rechecks_without_loading_audio(self):
        p = self.panel
        with patch.dict(sys.modules, {"sounddevice": None, "numpy": None, "websocket": None}):
            p.show()
            p.reply.set(options.MODELS[0])
            p.live.set(True)
            p.apply_button.configure.assert_called_with(text="Apply paid API", state="normal")
            self.spec.side_effect = lambda name: None if name == "numpy" else object()
            p.apply_button.invoke()
            self.apply.assert_not_called()
            self.assertIn("numpy", p.notice.configure.call_args.kwargs["text"])
            p.apply_button.configure.assert_called_with(text="Apply paid API", state="disabled")
            self.spec.reset_mock()
            p.live.set(False)
            p.apply_button.invoke()
            self.assertEqual({c.args[0] for c in self.spec.call_args_list}, {"sounddevice"})
            self.apply.assert_called_once_with(SpeechChoice(reply=options.MODELS[0]))

    def test_failed_package_lookup_keeps_private_diagnostics_out_of_settings(self):
        self.spec.side_effect = ValueError("private diagnostic")
        self.panel.show()
        self.panel.live.set(True)
        self.panel.apply_button.invoke()
        self.apply.assert_not_called()
        text = self.panel.notice.configure.call_args.kwargs["text"]
        self.assertIn("sounddevice", text)
        self.assertIn("numpy", text)
        self.assertNotIn("private", text)

    def test_apply_checks_again_and_busy_keeps_the_paid_draft(self):
        p = self.panel
        p.show()
        p.window.withdraw.reset_mock()
        p.live.set(True)
        self.env.return_value = ""
        p.apply_button.invoke()
        self.apply.assert_not_called()
        self.assertIn("OPENAI_API_KEY", p.notice.configure.call_args.kwargs["text"])
        self.env.return_value = "fixture"
        p.reply.set("system")
        self.apply.side_effect = (False, True)
        p.apply_button.invoke()
        self.assertIn("finish", p.notice.configure.call_args.kwargs["text"])
        self.assertEqual((p.live.get(), p.reply.get()), (True, "system"))
        p.window.withdraw.assert_not_called()
        p.apply_button.invoke()
        p.window.withdraw.assert_called_once()
        self.assertEqual(self.apply.call_count, 2)
        self.apply.assert_called_with(SpeechChoice(True, "system", "marin"))

    def test_unlisted_values_do_not_apply(self):
        p = self.panel
        p.show()
        p.reply.set("unknown")
        p.apply_button.invoke()
        p.reply.set(options.MODELS[1])
        p.voice.set("unknown")
        p.apply_button.invoke()
        self.apply.assert_not_called()

    def test_small_viewport_scrolls_options_with_keyboard_and_keeps_actions_outside(self):
        p = self.panel
        root = self.app.root
        root.winfo_screenwidth.return_value = 360
        root.winfo_screenheight.return_value = 320
        p.show()
        width, height = map(int, p.window.geometry.call_args.args[0].split("x"))
        self.assertTrue(0 < width < 360 and 0 < height < 320)
        p.window.minsize.assert_not_called()
        self.assertEqual(self.tk.Canvas.return_value.grid.call_args.kwargs["row"], 0)
        self.tk.Frame.return_value.grid.assert_called_with(row=1, column=0, columnspan=2, sticky="ew")
        self.assertIs(self.tk.ttk.Scrollbar.call_args.kwargs["command"], p.canvas.yview)
        resize = dict(c.args for c in p.canvas.bind.call_args_list)["<Configure>"]
        resize(SimpleNamespace(width=280))
        p.canvas.itemconfigure.assert_called_with(p.canvas.create_window.return_value, width=280)
        wrap = dict(c.args for c in p.disclosure.bind.call_args_list)["<Configure>"]
        wrap(SimpleNamespace(width=260))
        p.disclosure.configure.assert_called_with(wraplength=254)
        p.canvas.winfo_rooty.return_value = 100
        p.canvas.winfo_height.return_value = 140
        p.voice_box.winfo_rooty.return_value = 277
        p.voice_box.winfo_height.return_value = 20
        p._reveal(SimpleNamespace(widget=p.voice_box))
        p.canvas.yview_scroll.assert_called_with(5, "units")
        self.assertEqual(p._wheel(SimpleNamespace(num=4)), "break")
        p.canvas.yview_scroll.assert_called_with(-3, "units")
        p._wheel(SimpleNamespace(num="??", delta=-120))
        p.canvas.yview_scroll.assert_called_with(3, "units")
        self.apply.assert_not_called()


class DependencyTests(unittest.TestCase):
    def test_presence_check_does_not_import_the_audio_or_websocket_backend(self):
        from importlib.metadata import PackageNotFoundError

        with patch.object(options.importlib.util, "find_spec") as spec, \
                patch("importlib.metadata.version") as version:
            spec.return_value = None
            self.assertFalse(options._has_transport())
            version.assert_not_called()
            spec.return_value = object()
            version.side_effect = PackageNotFoundError
            self.assertFalse(options._has_transport())
            version.side_effect = None
            for value, works in (("1.8.1", False), ("1.9.0", True), ("1.10.0", True),
                                 ("2.0.0", False), ("unknown", False)):
                version.return_value = value
                self.assertEqual(options._has_transport(), works)
            spec.assert_called_with("websocket")
            version.assert_called_with("websocket-client")

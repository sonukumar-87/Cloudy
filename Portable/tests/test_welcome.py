"""First-run and explicit setup checks without Tk, user files, audio or network."""

from pathlib import Path
import os
import sys
import threading
from threading import Thread
import unittest
from unittest.mock import MagicMock, Mock, patch

with patch.object(sys, "path", [str(Path(__file__).resolve().parent), *sys.path]):
    import test_gui
    from cloudy_portable import __main__ as launcher, gui, welcome


class LauncherTests(unittest.TestCase):
    def test_only_gui_launcher_opts_in_and_no_welcome_leaves_preference_alone(self):
        with patch.object(launcher, "desktop") as desktop, patch.object(gui, "run") as run, \
                patch.object(welcome, "should_show", side_effect=(True, False)) as check:
            self.assertEqual(launcher.main([]), 0)
            run.assert_called_once_with(desktop.return_value, first_run=True)
            self.assertEqual(launcher.main([]), 0)
            run.assert_called_with(desktop.return_value)
            self.assertEqual(launcher.main(["--no-welcome"]), 0)
            self.assertEqual(check.call_count, 2)
            self.assertEqual(run.call_count, 3)
            run.assert_called_with(desktop.return_value)

    def test_smoke_and_ci_skip_without_preference_io(self):
        for name, value in (("CI", "true"), ("GITHUB_ACTIONS", "TRUE"), ("CLOUDY_PORT_SMOKE", "1"),
                            ("CLOUDY_NO_WELCOME", "yes")):
            with self.subTest(name=name), patch.dict(os.environ, {name: value}, clear=True), \
                    patch.object(welcome, "_flag", side_effect=AssertionError):
                self.assertFalse(welcome.should_show())

    def test_user_paths_are_absolute_and_independent_of_working_directory(self):
        home = Path(__file__).resolve().parent
        for platform, key, fallback in (("win32", "LOCALAPPDATA", "AppData/Local"),
                                        ("linux", "XDG_CONFIG_HOME", ".config")):
            with patch.object(sys, "platform", platform), patch.dict(os.environ, {key: str(home)}, clear=True), \
                    patch.object(Path, "home", return_value=home):
                self.assertEqual(welcome._flag(), home / "Cloudy/welcome.finished")
                os.environ[key] = "relative"
                self.assertEqual(welcome._flag(), home / fallback / "Cloudy/welcome.finished")

    def test_empty_marker_only_no_saved_fields_or_settings(self):
        with patch.dict(os.environ, {}, clear=True), patch.object(welcome, "_flag") as path:
            marker = path.return_value
            marker.is_file.return_value = False
            self.assertTrue(welcome.should_show())
            marker.parent.mkdir.assert_not_called()
            marker.touch.assert_not_called()
            self.assertTrue(welcome._finish())
            marker.touch.assert_called_once_with(mode=0o600, exist_ok=False)
            marker.is_file.return_value = True
            self.assertFalse(welcome.should_show())
            self.assertTrue(welcome._finish())
            self.assertEqual(marker.touch.call_count, 1)
            marker.write_text.assert_not_called()
            marker.open.assert_not_called()
            path.side_effect = OSError("fixture-path")
            self.assertTrue(welcome.should_show())
            self.assertFalse(welcome._finish())

    def test_direct_gui_run_never_requests_setup(self):
        tk, preview = MagicMock(), MagicMock()
        root = tk.Tk.return_value
        preview.closed = True
        preview.tray_active = False
        with patch.dict(sys.modules, {"tkinter": tk}), patch.object(gui, "_Preview", return_value=preview), \
                patch.object(welcome, "should_show", side_effect=AssertionError):
            gui.run(Mock())
            root.after_idle.assert_not_called()
            gui.run(Mock(), first_run=True)
            root.after_idle.assert_called_once_with(preview._open_setup)


class SetupTests(unittest.TestCase):
    def setUp(self):
        fixture = self.fixture = test_gui.Preview()
        self.addCleanup(fixture.doCleanups)
        fixture.setUp()
        self.ui, self.tk = fixture.ui, fixture.tk
        self.tk.Toplevel.return_value.winfo_pixels.side_effect = lambda p: round(int(p[:-1]) * 96 / 72)
        # Let the controller's actual catalog results populate the fake picker.
        def configure_model_box(**options):
            if "values" in options:
                self.ui.model_box.cget.return_value = options["values"]

        self.ui.model_box.cget.return_value = ()
        self.ui.model_box.configure.side_effect = configure_model_box
        self.tk.Label.side_effect = lambda *a, **kw: MagicMock()

        def button(*args, **options):
            widget = MagicMock()
            widget.invoke.side_effect = options["command"]
            return widget

        self.tk.Button.side_effect = button
        self.tabs = MagicMock()
        self.tabs.index.return_value = 0
        self.tk.ttk.Notebook.return_value = self.tabs
        self.install = fixture.guard(welcome.voice, "install_model")
        self.doctor = fixture.guard(welcome.voice, "doctor")
        self.doctor.return_value = dict.fromkeys(welcome._PACKAGES, "present") | {"model": "present (unchecked)"}
        self.finished = fixture.guard(welcome, "_finish")
        self.finished.return_value = True
        self.devices = fixture.guard(welcome.voice, "devices")
        self.fetch = fixture.guard(gui, "installed_models")
        self.catalog = fixture.guard(gui, "openrouter_catalog")
        self.planner = fixture.guard(gui, "planner_for")
        self.tk.Toplevel.assert_not_called()

    def show(self):
        with patch.dict(sys.modules, {"tkinter": self.tk}):
            self.ui._open_setup()
        return self.ui.setup

    def page(self, i):
        self.tabs.index.return_value = i
        self.ui.setup._page()

    def preview(self, name):
        tour = self.ui.setup
        tour.provider.get.return_value = name
        tour._details(None)
        tour.apply_planner.configure.assert_called_with(text=f"Use {name}", state="normal")

    def test_first_page_preview_shows_a_local_step_without_submitting_or_finishing(self):
        self.fixture.edit_draft("unsent words")
        tour = self.show()
        intro = self.tabs.add.call_args_list[0].args[0]
        labels = " ".join(c.kwargs["text"] for c in self.tk.Label.call_args_list if c.args[0] is intro)
        for phrase in ("starts in Act", "Guide only", "Ollama", "Listening", "Set up"):
            self.assertIn(phrase, labels)
        tour.try_sample.invoke()
        self.tabs.select.assert_called_once_with(welcome._TABS.index("Try it"))
        tour.example.configure.assert_called_once_with(text="Open calculator")
        self.assertEqual(self.ui.draft.get(), "unsent words")
        self.assertFalse(self.ui.guide.get() or self.ui.current or self.ui.pending or self.ui.recent)
        self.assertFalse(self.ui.desktop.mock_calls)
        for operation in (self.finished, self.doctor, self.fixture.background, self.fixture.thread, self.planner):
            operation.assert_not_called()

    def test_platform_guidance_distinguishes_input_replies_and_available_editor_actions(self):
        for platform, wayland, voice, editor in (("win32", False, "built-in voice", "classic Notepad"),
                                                 ("linux", False, "espeak-ng", "Mousepad"),
                                                 ("linux", True, "espeak-ng", None)):
            with self.subTest(platform=platform, wayland=wayland), patch.object(sys, "platform", platform), \
                    patch.object(sys, "frozen", True, create=True):
                self.ui.setup = None
                self.ui.launch_only = wayland
                self.tabs.add.reset_mock()
                self.tk.Label.reset_mock()
                self.show()

                def text_on(page):
                    parent = self.tabs.add.call_args_list[welcome._TABS.index(page)].args[0]
                    return " ".join(c.kwargs["text"] for c in self.tk.Label.call_args_list if c.args[0] is parent)

                speech, modes = text_on("Listening"), text_on("Modes")
                for phrase in ("Parakeet v3", "Download / verify Parakeet", "Voice options", "System",
                               voice, "GPT Live", "mic audio", "status text", "OPENAI_API_KEY", "Anyone nearby"):
                    self.assertIn(phrase, speech)
                self.assertNotIn("espeak-ng" if platform == "win32" else "built-in voice", speech)
                self.assertIn("Alt+G", modes)
                self.assertIn("Alt+A", modes)
                if wayland:
                    self.assertIn("Background is unavailable", modes)
                    self.assertNotIn("Find editors", modes)
                    self.assertNotIn("Alt+B", modes)
                else:
                    for phrase in (editor, "Find editors", "Append", "Add edit", "one per app process"):
                        self.assertIn(phrase, modes)
        for operation in (self.fixture.mic, self.install, self.devices, self.fixture.background):
            operation.assert_not_called()

    def test_standalone_listening_offers_only_the_in_app_model_download(self):
        with patch.object(sys, "frozen", True, create=True), patch.object(sys, "platform", "linux"):
            self.tk.ttk.Entry.reset_mock()
            tour = self.show()
            self.page(2)
            labels = " ".join(c.kwargs.get("text", "") for c in self.tk.Label.call_args_list)
            self.assertIn("Download / verify Parakeet", labels)
            self.assertIn("libportaudio2", labels)
            self.assertNotIn("Python", labels)
            self.tk.ttk.Entry.assert_not_called()
            self.fixture.thread.assert_not_called()
            tour.download.invoke()
            self.fixture.thread.assert_called_once()
            tour.receive(tour.token, "verified")
            message = tour.note.configure.call_args.kwargs["text"]
            self.assertIn("Parakeet files verified", message)
            self.assertIn("Voice options", message)
            self.assertNotIn("packages", message)
            self.fixture.mic.assert_not_called()

    def test_verified_model_does_not_hide_a_missing_standalone_library(self):
        self.doctor.return_value["onnx-asr"] = "missing"
        for platform, repair in (("win32", "Reinstall the Cloudy EXE"),
                                 ("linux", "Replace the extracted Cloudy bundle")):
            with self.subTest(platform=platform), patch.object(sys, "frozen", True, create=True), \
                    patch.object(sys, "platform", platform):
                health = welcome._speech_check(verified=True)
                self.assertIn("Model verified", health)
                self.assertIn(repair, health)
                self.assertNotIn("onnx-asr", health)

    def test_navigation_reentry_and_preview_leave_draft_model_mode_and_audio_alone(self):
        ui = self.ui
        self.fixture.edit_draft("fixture-draft")
        ui.provider_name.set("OpenAI")
        ui._provider()
        ui.model.set("fixture-model")
        ui.images.set(True)
        ui.saved.append("fixture-pin")
        self.assertTrue(any(c.kwargs.get("text") == "Set up" and c.kwargs["command"] == ui._open_setup
                            for c in self.tk.Button.call_args_list))
        tour = self.show()
        self.assertEqual([c.kwargs["text"] for c in self.tabs.add.call_args_list], list(welcome._TABS))
        self.doctor.assert_not_called()
        tour.advance()
        self.tabs.select.assert_called_once_with(1)
        self.page(1)
        for name, phrase in (("Native", "No account"), ("Ollama", "https://ollama.com"),
                             ("Codex", "ChatGPT"), ("OpenAI", "OPENAI_API_KEY"),
                             ("OpenRouter", "OPENROUTER_API_KEY")):
            self.preview(name)
            self.assertIn(phrase, tour.detail.configure.call_args.kwargs["text"])
        tour.hide()
        self.assertIs(tour, self.show())
        self.page(2)
        self.doctor.assert_called_once_with()
        self.assertIn("unverified", tour.health.configure.call_args.kwargs["text"])
        self.assertIn("requirements-optional.txt", tour.command.get())
        tour._input()
        ui.scan.focus_set.assert_called_once()
        ui.inputs.append(10)
        self.show()._input()
        ui.device.focus_set.assert_called_once()
        self.show()
        self.page(3)
        self.page(4)
        tour._sample("Open notes then save")
        tour.example.configure.assert_called_with(text="Open notes → Use save")
        tour.hide()
        self.finished.assert_not_called()
        self.tk.Toplevel.assert_called_once()
        tour.window.grab_set.assert_not_called()
        tour.window.focus_force.assert_not_called()
        self.assertEqual((ui.draft.get(), ui.saved), ("fixture-draft", ["fixture-pin"]))
        self.assertEqual((ui.provider, ui.model.get(), ui.images.get()), ("openai", "fixture-model", True))
        self.assertFalse(ui.guide.get() or ui.background_mode or ui.current or ui.pending or ui.recent)
        for operation in (self.fixture.mic, self.fixture.background, self.install, self.devices, self.planner,
                          self.fetch, self.catalog, self.fixture.thread):
            operation.assert_not_called()
        self.assertFalse(ui.desktop.mock_calls)

    def test_browsing_and_skipping_leave_native_selected(self):
        tour = self.show()
        self.page(1)
        for name in ("Codex", "Ollama", "OpenAI", "OpenRouter"):
            self.preview(name)
            self.assertEqual(self.ui.provider_name.get(), "Native")
            self.assertEqual(self.ui.provider, "native")
        tour.skip.invoke()
        self.finished.assert_called_once_with()
        self.assertEqual(self.ui.provider, "native")
        self.assertFalse(self.ui.images.get())
        self.fixture.background.assert_not_called()
        self.planner.assert_not_called()
        self.assertFalse(self.ui.desktop.mock_calls)

    def test_apply_uses_existing_picker_restores_models_and_preserves_draft(self):
        ui = self.ui
        self.fixture.edit_draft("fixture draft")
        ui.saved.append("fixture pin")
        tour = self.show()
        with patch.object(ui, "_provider", wraps=ui._provider) as changed:
            for i, name in enumerate(("OpenAI", "Ollama", "Codex", "Native", "OpenAI"), 1):
                self.show()
                self.preview(name)
                self.assertEqual(changed.call_count, i - 1)
                tour.apply_planner.invoke()
                self.assertEqual(changed.call_count, i)
                self.assertEqual((ui.provider_name.get(), ui.provider), (name, name.lower()))
                self.assertFalse(ui.images.get())
                self.assertEqual(ui.model.get(), "saved-OpenAI" if i == 5 else "")
                if name != "Native":
                    ui.model.set("saved-" + name)
                    self.fixture.toggle_images(True)
        ui.providers.focus_set.assert_called_once()
        self.assertEqual(ui.model_box.focus_set.call_count, 3)
        ui.scan_models.focus_set.assert_called_once()
        self.assertEqual((ui.draft.get(), ui.saved), ("fixture draft", ["fixture pin"]))
        self.assertEqual(ui.models["ollama", False], "saved-Ollama")
        self.assertFalse(ui.current or ui.pending or ui.recent)
        for operation in (self.fixture.background, self.planner, self.fetch, self.catalog, self.finished):
            operation.assert_not_called()
        self.assertFalse(ui.desktop.mock_calls)

    def test_same_choice_preserves_openrouter_consent_and_real_changes_reset_it(self):
        ui = self.fixture.router_setup()
        ui.model.set("alpha/text")
        self.fixture.toggle_images(True)
        ui.model.set("alpha/image")
        tour = self.show()
        self.preview("OpenRouter")
        with patch.object(ui, "_provider", wraps=ui._provider) as changed:
            tour.apply_planner.invoke()
            changed.assert_not_called()
        self.assertTrue(ui.images.get())
        self.assertEqual((ui.model.get(), ui._image_publisher), ("alpha/image", "alpha"))
        ui.model.set("beta/image")
        self.assertFalse(ui.images.get())
        self.assertIn("publisher changed", ui.notice.get())
        ui.model.set("alpha/text")
        self.fixture.toggle_images(True)
        ui.model.set("beta/vision")
        self.assertTrue(ui.images.get())
        self.show()
        self.preview("Native")
        tour.apply_planner.invoke()
        self.assertFalse(ui.images.get())
        self.assertEqual(ui._image_publisher, "")
        self.show()
        self.preview("OpenRouter")
        tour.apply_planner.invoke()
        self.assertEqual(ui.model.get(), "alpha/text")
        self.assertFalse(ui.images.get())
        self.fixture.toggle_images(True)
        self.assertEqual((ui.model.get(), ui._image_publisher), ("beta/vision", "beta"))

    def test_apply_rechecks_live_state_after_preview_and_never_defers_a_switch(self):
        ui = self.ui
        tour = self.show()
        self.preview("OpenAI")
        for field, value in (("current", object()), ("pending", [object()]), ("mic", object()),
                             ("stopping_mic", True), ("model_scan", object()),
                             ("background_mode", True), ("closed", True)):
            with self.subTest(field=field), patch.object(ui, field, value), patch.object(ui, "_provider") as change:
                tour.apply_planner.invoke()
                change.assert_not_called()
                self.assertEqual((ui.provider_name.get(), ui.provider), ("Native", "native"))
        tour.start()
        tour.apply_planner.invoke()
        self.tabs.select.assert_called_with(2)
        ui._event("setup", tour.token, "cancelled")
        self.assertEqual(ui.provider_name.get(), "Native")
        self.assertFalse(ui.pending)
        self.assertFalse(ui.guide.get())
        self.assertFalse(ui.images.get())
        self.fixture.background.assert_not_called()

    def test_wayland_points_to_guide_without_selecting_it(self):
        self.ui.launch_only = True
        self.ui._settings()
        tour = self.show()
        self.preview("OpenRouter")
        tour.apply_planner.invoke()
        self.ui.guide_choice.focus_set.assert_called_once()
        self.assertFalse(self.ui.guide.get())
        self.assertEqual(self.ui.provider, "native")
        self.ui._select_mode(True)
        self.assertEqual(self.ui.provider, "native")
        self.show().apply_planner.invoke()
        self.assertEqual(self.ui.provider, "openrouter")
        self.assertTrue(self.ui.guide.get())
        self.assertFalse(self.ui.images.get())
        self.catalog.assert_not_called()

    def test_ollama_first_use_and_empty_refresh_lead_to_find_then_to_populated_picker(self):
        ui = self.ui
        self.fixture.edit_draft("keep this draft")
        tour = self.show()
        self.page(1)
        self.preview("Ollama")
        steps = tour.detail.configure.call_args.kwargs["text"]
        self.assertIn("PowerShell", steps)
        self.assertIn("terminal", steps)
        self.assertIn("ollama pull", steps)
        self.assertLess(steps.index("Use Ollama"), steps.index("Find models"))
        self.assertIn("127.0.0.1:11434", tour.planner_note.configure.call_args.kwargs["text"])
        tour.window.withdraw.reset_mock()
        tour.apply_planner.invoke()
        self.assertEqual((ui.provider, ui.model.get()), ("ollama", ""))
        tour.window.withdraw.assert_called_once()
        ui.scan_models.focus_set.assert_called_once()
        ui.model_box.focus_set.assert_not_called()
        self.fixture.background.assert_not_called()

        for names in ((), ("practice:2b",)):
            ui._models()  # Explicit Find models, with the worker held by the fixture.
            events, kind, token, fetch = self.fixture.background.call_args.args
            self.assertIs(fetch, self.fetch)
            events.put((kind, token, list(names)))
            ui._poll()
            self.assertEqual(ui.model_box.cget("values"), names)
            self.show().apply_planner.invoke()
            self.assertEqual(ui.model.get(), "")
        self.assertEqual(ui.scan_models.focus_set.call_count, 2)
        ui.model_box.focus_set.assert_called_once()
        ui.model.set("manual:local")
        ui.model_box.configure(values=())
        self.show().apply_planner.invoke()
        self.assertEqual(ui.model.get(), "manual:local")
        self.assertEqual(ui.model_box.focus_set.call_count, 2)
        self.assertEqual(self.fixture.background.call_count, 2)
        self.assertEqual(ui.draft.get(), "keep this draft")
        for operation in (self.fetch, self.install, self.planner, self.fixture.thread):
            operation.assert_not_called()
        self.assertFalse(ui.desktop.mock_calls)

    def test_ollama_pull_is_selectable_only_while_previewing_ollama(self):
        tour = self.show()
        self.assertIsNone(tour.pull_command)
        self.tk.ttk.Entry.reset_mock()
        self.preview("Ollama")
        entry = tour.pull_command
        options = self.tk.ttk.Entry.call_args.kwargs
        self.assertIs(entry, self.tk.ttk.Entry.return_value)
        self.assertEqual(options["state"], "readonly")
        self.assertEqual(options["textvariable"].get(), "ollama pull qwen3-vl:2b")
        self.assertIn("qwen3-vl:2b", tour.detail.configure.call_args.kwargs["text"])
        self.preview("Ollama")
        self.assertEqual(self.tk.ttk.Entry.call_count, 1)
        self.preview("OpenAI")
        entry.destroy.assert_called_once_with()
        self.assertIsNone(tour.pull_command)
        self.assertEqual((self.ui.provider, self.ui.model.get()), ("native", ""))
        self.fixture.background.assert_not_called()
        self.fetch.assert_not_called()
        self.install.assert_not_called()

    def test_ollama_docs_require_a_click_and_share_the_browser_cancel_guard(self):
        self.ui.desktop = Mock(spec_set=("open_web",))
        tour = self.show()
        self.assertIsNone(tour.ollama_docs)
        self.preview("Ollama")
        self.fixture.background.assert_not_called()
        tour.ollama_docs.invoke()
        tour.ollama_download.invoke()
        self.fixture.background.assert_called_once()
        events, kind, token, worker = self.fixture.background.call_args.args
        tour.hide()
        events.put((kind, token, worker()))
        self.ui._poll()
        self.ui.desktop.open_web.assert_not_called()
        self.show().ollama_docs.invoke()
        events, kind, token, worker = self.fixture.background.call_args.args
        self.preview("Native")
        self.assertIsNone(tour.ollama_docs)
        events.put((kind, token, worker()))
        self.ui._poll()
        self.ui.desktop.open_web.assert_called_once_with("https://docs.ollama.com/", browser="browser")
        self.assertEqual(self.ui.provider, "native")
        self.assertIsNone(tour.link_token)
        self.fetch.assert_not_called()
        self.install.assert_not_called()

    def test_ollama_wayland_returns_from_guide_to_the_discovery_step(self):
        ui = self.ui
        ui.launch_only = True
        ui._settings()
        tour = self.show()
        self.preview("Ollama")
        self.assertRegex(tour.planner_note.configure.call_args.kwargs["text"],
                         r"Guide only.*Set up.*Planner.*Use Ollama")
        tour.apply_planner.invoke()
        ui.guide_choice.focus_set.assert_called_once()
        self.assertFalse(ui.guide.get())
        self.assertEqual(ui.provider, "native")
        ui._select_mode(True)
        self.assertEqual(ui.provider, "native")
        self.show()
        self.assertIn("Find models", tour.planner_note.configure.call_args.kwargs["text"])
        tour.apply_planner.invoke()
        ui.scan_models.focus_set.assert_called_once()
        self.assertTrue(ui.guide.get())
        self.assertEqual(ui.provider, "ollama")
        self.fixture.background.assert_not_called()

    def test_ollama_layout_keeps_the_same_detail_slot_and_caps_large_dpi(self):
        for dpi in (96, 120, 144, 192):
            with self.subTest(dpi=dpi):
                self.ui.setup = None
                win = self.tk.Toplevel.return_value
                win.winfo_pixels.side_effect = lambda p: round(int(p[:-1]) * dpi / 72)
                self.tk.Label.reset_mock()
                self.tk.Button.reset_mock()
                tour = self.show()
                self.preview("Ollama")
                win.maxsize.assert_called_with(600, 640)
                details, = [c.kwargs for c in self.tk.Label.call_args_list if c.kwargs.get("height") == 5]
                self.assertEqual(details["wraplength"], min(516, round(348 * dpi / 72)))
                self.assertEqual(details["font"][1], 10 if dpi == 96 else -15)
                steps = tour.detail.configure.call_args.kwargs["text"]
                self.assertLessEqual(len(steps.splitlines()), details["height"])
                self.assertTrue(any(c.kwargs.get("text") == "Ollama docs" and c.kwargs["takefocus"]
                                    for c in self.tk.Button.call_args_list))

    def test_ollama_link_is_separate_explicit_and_fixed_to_one_download_page(self):
        ui = self.ui
        ui.desktop = Mock(spec_set=("open_web",))
        tour = self.show()
        tour.ollama_download.pack.assert_not_called()
        self.preview("Ollama")
        tour.ollama_download.pack.assert_called_once()
        self.fixture.background.assert_not_called()
        tour.ollama_download.invoke()
        tour.ollama_download.invoke()
        self.fixture.background.assert_called_once()
        events, kind, token, worker = self.fixture.background.call_args.args
        self.assertIs(events, ui.events)
        self.assertEqual(kind, "setup")
        self.assertIsNone(tour.token)
        ui.desktop.open_web.assert_not_called()
        tour.apply_planner.invoke()
        self.assertEqual(ui.provider, "native")
        self.preview("Codex")
        tour.ollama_download.pack_forget.assert_called()
        ui._event(kind, token, worker())
        ui.desktop.open_web.assert_called_once_with("https://ollama.com/download", browser="browser")
        tour.ollama_download.invoke()
        self.fixture.background.assert_called_once()
        self.assertEqual((ui.provider, ui.model.get()), ("native", ""))
        self.assertFalse(ui.images.get() or ui.pending or ui.current or ui.recent)
        self.install.assert_not_called()
        self.fetch.assert_not_called()
        self.planner.assert_not_called()

    def test_ollama_browser_error_can_retry_and_never_opens_a_fallback(self):
        tour = self.show()
        self.preview("Ollama")
        self.fixture.background.side_effect = RuntimeError("private")
        tour.ollama_download.invoke()
        self.assertIsNone(tour.link_token)
        tour.ollama_download.configure.assert_called_with(state="normal")
        self.assertIn("https://ollama.com/download", tour.planner_note.configure.call_args.kwargs["text"])
        self.assertNotIn("private", repr(tour.planner_note.mock_calls))
        self.fixture.background.side_effect = None
        tour.ollama_download.invoke()
        self.ui._event("setup", tour.link_token, None)
        self.assertIsNone(tour.link_token)
        self.assertEqual(self.fixture.background.call_count, 2)
        self.assertFalse(self.ui.desktop.mock_calls)
        self.assertEqual(self.ui.provider, "native")

    def test_done_and_skip_save_only_the_flag_and_close_can_dismiss_on_error(self):
        tour = self.show()
        tour.hide()
        self.finished.assert_not_called()
        self.show().finish()
        self.finished.assert_called_once_with()
        self.show()
        self.page(4)
        tour.advance()
        self.assertEqual(self.finished.call_count, 2)
        self.finished.return_value = False
        self.show()
        tour.window.withdraw.reset_mock()
        tour.finish()
        self.assertIn("Couldn’t save", tour.counter.configure.call_args.kwargs["text"])
        tour.hide()
        tour.window.withdraw.assert_called_once()
        self.assertEqual(self.finished.call_count, 3)

    def test_voice_options_explains_install_conflict_and_keeps_draft_until_retry(self):
        tour = self.show()
        self.page(2)
        ui = self.ui
        ui.spoken_replies = Mock()
        ui.root.winfo_screenheight.return_value = 800
        ui.root.winfo_pixels.side_effect = tour.window.winfo_pixels.side_effect
        self.tk.Toplevel.return_value = MagicMock()
        tour.start()  # The worker is held by the fixture.
        with patch("cloudy_portable.speech_options._setup_needed", return_value=""):
            ui._open_voice_options()  # Main window remains usable during setup.
            panel = ui.voice_options
            panel.reply.set(gui.MODELS[0])
            panel.apply_button.configure.assert_called_with(text="Apply paid API", state="disabled")
            self.assertIn("Parakeet", panel.notice.configure.call_args.kwargs["text"])
            panel.apply_button.invoke()
            self.assertEqual(ui.speech_choice, gui.SpeechChoice())
            tour.cancel()
            panel.apply_button.configure.assert_called_with(text="Apply paid API", state="disabled")
            ui._event("setup", tour.token, "cancelled")
            panel.notice.configure.assert_called_with(text="")
            panel.apply_button.configure.assert_called_with(text="Apply paid API", state="normal")
            tour.start()  # An already-open panel must follow a new install too.
            panel.apply_button.configure.assert_called_with(text="Apply paid API", state="disabled")
            ui._event("setup", tour.token, "failed")
            self.assertEqual(ui.speech_choice, gui.SpeechChoice())
            panel.apply_button.invoke()
            self.assertEqual(ui.speech_choice, gui.SpeechChoice(reply=gui.MODELS[0]))
        self.install.assert_not_called()
        self.fixture.mic.assert_not_called()
        ui.spoken_replies.play.assert_not_called()

    def test_explicit_worker_progress_and_success_only_on_return(self):
        tour = self.show()
        self.page(2)
        entered, release = threading.Event(), threading.Event()
        caller = threading.get_ident()
        thread_ids = []

        def install(progress, cancel):
            thread_ids.append(threading.get_ident())
            progress(1, 4)
            progress(4, 4)
            entered.set()
            release.wait(2)

        self.install.side_effect = install
        self.install.assert_not_called()
        tour.start()
        token = tour.token
        tour.start()
        self.fixture.thread.assert_called_once()
        task = self.fixture.thread.call_args.kwargs
        self.assertEqual(task["args"], (self.ui.events, token))
        worker = Thread(**task)
        tour.note.configure.reset_mock()
        tour.progress.configure.reset_mock()
        worker.start()
        try:
            self.assertTrue(entered.wait(1))
            self.assertNotEqual(thread_ids, [caller])
            tour.note.configure.assert_not_called()
            tour.progress.configure.assert_not_called()
            self.ui._poll()
            tour.progress.configure.assert_called_with(maximum=4, value=4)
            tour.note.configure.assert_called_with(text="4 of 4 files verified")
            self.assertTrue(tour.installing)
            self.ui._toggle_mic()
            self.fixture.mic.assert_not_called()
        finally:
            release.set()
            worker.join(2)
        self.assertFalse(worker.is_alive())
        self.ui._poll()
        self.assertFalse(tour.installing)
        self.assertIn("Parakeet files verified", tour.note.configure.call_args.kwargs["text"])
        self.assertNotIn("unverified", tour.health.configure.call_args.kwargs["text"])
        self.assertIn("Microphone off", self.ui.voice_state.get())
        self.finished.assert_not_called()
        self.fixture.mic.assert_not_called()

    def test_last_file_is_not_install_success_and_cancel_remains_available_on_other_pages(self):
        tour = self.show()
        self.page(2)
        tour.start()
        self.page(4)
        tour.next.configure.assert_called_with(text="Done", state="disabled")
        tour.advance()
        self.finished.assert_not_called()
        self.ui._event("setup", tour.token, (4, 4))
        self.ui._event("setup", tour.token, "failed")
        tour.progress.configure.assert_called_with(maximum=1, value=0)
        self.assertIn("Couldn’t verify", tour.note.configure.call_args.kwargs["text"])
        self.assertNotIn("Model verified", tour.health.configure.call_args.kwargs["text"])
        tour.next.configure.assert_called_with(text="Done", state="normal")
        self.finished.assert_not_called()

    def test_cancel_late_progress_stale_results_and_retry(self):
        tour = self.show()
        self.page(2)
        tour.start()
        first = tour.token
        tour.cancel()
        self.assertTrue(first.is_set())
        tour.start()
        self.fixture.thread.assert_called_once()
        self.ui._event("setup", first, (4, 4))
        self.assertIn("Waiting", tour.note.configure.call_args.kwargs["text"])
        self.ui._event("setup", first, "verified")
        self.assertIn("cancelled", tour.note.configure.call_args.kwargs["text"])
        tour.start()
        second = tour.token
        self.assertIsNot(first, second)
        self.ui._event("setup", first, "failed")
        self.assertIs(tour.token, second)
        self.install.side_effect = InterruptedError("private")
        welcome._install(self.ui.events, second)
        self.ui._poll()
        self.assertIn("cancelled", tour.note.configure.call_args.kwargs["text"])
        self.assertNotIn("private", repr(tour.note.mock_calls))
        tour.start()
        third = tour.token
        self.ui._stop()
        self.assertTrue(third.is_set())
        welcome._install(self.ui.events, third)
        self.install.assert_called_once()
        self.ui._poll()
        self.assertFalse(tour.installing)

    def test_close_cancels_and_discards_worker_without_writing_preferences(self):
        tour = self.show()
        tour.start()
        first = tour.token
        tour.hide()
        self.assertTrue(first.is_set())
        self.show().start()
        self.fixture.thread.assert_called_once()
        self.ui._event("setup", first, "cancelled")
        tour.start()
        second = tour.token
        self.ui._close()
        self.assertTrue(second.is_set())
        tour.note.configure.reset_mock()
        self.ui._event("setup", second, "verified")
        tour.note.configure.assert_not_called()
        self.finished.assert_not_called()

    def test_missing_dependencies_model_install_failure_and_worker_start_error(self):
        tour = self.show()
        self.doctor.return_value = {"model": "private", "numpy": "present", "sounddevice": "missing"}
        self.page(2)
        self.assertIn("sounddevice", tour.health.configure.call_args.kwargs["text"])
        self.ui.mic = Mock()
        tour.start()
        self.fixture.thread.assert_not_called()
        self.ui.mic = None
        self.install.side_effect = OSError("private")
        tour.start()
        welcome._install(self.ui.events, tour.token)
        self.ui._poll()
        self.assertIn("Couldn’t verify", tour.note.configure.call_args.kwargs["text"])
        self.assertNotIn("private", repr(tour.note.mock_calls) + repr(tour.health.mock_calls))
        self.fixture.thread.side_effect = RuntimeError("private")
        tour.start()
        self.assertFalse(tour.installing)
        tour.download.configure.assert_called_with(state="normal")
        self.assertNotIn("private", repr(tour.note.mock_calls))

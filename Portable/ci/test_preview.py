"""Packaging and CI safety checks. No imports of Cloudy and no display access."""

from contextlib import contextmanager
import io
import os
from pathlib import Path
import runpy
import subprocess
import sys
import threading
import unittest
from unittest.mock import Mock, patch
import zipfile


CI = Path(__file__).resolve().parent
build = runpy.run_path(str(CI.parent / "package.py"))
native = runpy.run_path(str(CI / "native.py"))
background = runpy.run_path(str(CI / "native_background.py"))


class ArchiveTests(unittest.TestCase):
    notices = ("LICENSE", "LICENSE-MIT", "LICENSE-APACHE", "THIRD_PARTY.md",
               "tools/local-speech/NOTICE.md")

    def setUp(self):
        self.files = dict.fromkeys(build["_REQUIRED"], b"")
        self.files.update(dict.fromkeys(self.notices, b"fixture notice"))
        self.files["cloudy_portable/__main__.py"] = b'print("synthetic")\n'
        self.files["cloudy_portable/CloudMark.png"] = b"synthetic-icon"

    def test_exact_bytes_prefix_times_and_stable_order(self):
        self.files["LICENSE"] = b"test text"
        archive = build["archive"](self.files)
        self.assertEqual(archive, build["archive"](dict(reversed(list(self.files.items())))))
        with zipfile.ZipFile(io.BytesIO(archive)) as package:
            self.assertIsNone(package.testzip())
            for name, content in self.files.items():
                member = package.getinfo("Cloudy-Portable/" + name)
                self.assertEqual(member.date_time, (1980, 1, 1, 0, 0, 0))
                self.assertEqual(package.read(member), content)

    def test_archive_only_entry_selects_each_platform_with_mock_gui(self):
        self.files["cloudy_portable/__main__.py"] = build["_PREVIEW_ENTRY"]
        with zipfile.ZipFile(io.BytesIO(build["archive"](self.files))) as z:
            entry = z.read("Cloudy-Portable/cloudy_portable/__main__.py")
        for platform, module in (("linux", "linux"), ("win32", "windows")):
            gui, backend = Mock(), Mock()
            mocks = {"preview.gui": gui, "preview." + module: backend}
            with patch.dict(sys.modules, mocks), patch.object(sys, "platform", platform), \
                    patch.object(sys, "argv", ["cloudy_portable"]):
                exec(compile(entry, "__main__.py", "exec"), {"__name__": "__main__", "__package__": "preview"})
                backend.Desktop.assert_called_once_with()
                gui.run.assert_called_once_with(backend.Desktop.return_value)

    def test_build_requires_entry_point_and_setup(self):
        for name in ("cloudy_portable/__main__.py", "cloudy_portable/welcome.py", "tests/test_welcome.py",
                     "cloudy_portable/engine.py", "cloudy_portable/planners.py", "cloudy_portable/commands.py",
                     "cloudy_portable/windows_background.py", "cloudy_portable/linux_background.py"):
            with self.subTest(name=name):
                files = self.files.copy()
                del files[name]
                with self.assertRaisesRegex(ValueError, name):
                    build["archive"](files)

    def test_source_zip_includes_exact_repository_licenses_and_credits(self):
        files = build["collect"]()
        with zipfile.ZipFile(io.BytesIO(build["archive"](files))) as package:
            for name in self.notices:
                with self.subTest(name=name):
                    self.assertEqual(package.read("Cloudy-Portable/" + name),
                                     (CI.parent.parent / name).read_bytes())
            start = package.read("Cloudy-Portable/START-HERE.md")
            self.assertIn(b"](THIRD_PARTY.md)", start)
            self.assertIn(b"](tools/local-speech/NOTICE.md)", start)
            self.assertIn(b"](docs/voice.md", start)
            self.assertEqual([p for p in package.namelist() if p.startswith("Cloudy-Portable/tools/")],
                             ["Cloudy-Portable/tools/local-speech/NOTICE.md"])

    def test_missing_or_blank_notice_cannot_ship(self):
        for name in self.notices:
            for content in (None, b"  \r\n"):
                with self.subTest(name=name, content=content):
                    files = self.files.copy()
                    if content is None:
                        del files[name]
                    else:
                        files[name] = content
                    with self.assertRaisesRegex(ValueError, name):
                        build["archive"](files)

    def test_invalid_syntax_and_syntax_warnings(self):
        for source in (b"if (:", b"if x is 123: pass"):
            with self.assertRaises(SyntaxError):
                build["lint"]("example.py", source)

    def test_no_unsafe_or_ambiguous_names(self):
        for bad in ("../x.py", "/tmp/x.py", "C:/x.py", "x\\y", "docs/CON.md", "x//y", "docs/file."):
            with self.subTest(name=bad), self.assertRaises(ValueError):
                build["_name"](bad)
        self.files["docs/Linux.md"] = b"case clash"
        with self.assertRaisesRegex(ValueError, "collision"):
            build["archive"](self.files)

    def test_real_inventory_excludes_cache_build_and_machine_state(self):
        files = build["collect"]()
        self.assertTrue(files["cloudy_portable/CloudMark.png"].startswith(b"\x89PNG"))
        entry = CI.parent / "cloudy_portable" / "__main__.py"
        expected = entry.read_bytes() if entry.exists() else build["_PREVIEW_ENTRY"]
        self.assertEqual(files["cloudy_portable/__main__.py"], expected)
        self.assertIn("cloudy_portable/welcome.py", files)
        self.assertIn("tests/test_welcome.py", files)
        self.assertIn("cloudy_portable/wayland.py", files)
        self.assertIn("tests/test_wayland.py", files)
        for name in files:
            self.assertFalse(name.startswith(("ci/", ".git/", "App/")))
            self.assertNotIn("__pycache__", name)
            self.assertNotIn(Path(name).suffix, {".zip", ".pyc", ".env", ".log", ".sqlite"})


class FirstRunLayoutTests(unittest.TestCase):
    @classmethod
    def setUpClass(cls):
        with patch.dict(sys.modules, {"tkinter": None, "cloudy_portable": None}):
            cls.smoke = runpy.run_path(str(CI / "first_run.py"))

    def test_button_must_be_mapped_contained_and_large_enough_for_its_label(self):
        parent, button = Mock(), Mock()
        parent.winfo_width.return_value, parent.winfo_height.return_value = 150, 50
        button.winfo_class.return_value = "Button"
        button.winfo_reqwidth.return_value, button.winfo_reqheight.return_value = 120, 30

        def check(visible=True, x=30, y=20, width=120, height=30):
            button.winfo_viewable.return_value = visible
            button.winfo_x.return_value, button.winfo_y.return_value = x, y
            button.winfo_width.return_value, button.winfo_height.return_value = width, height
            self.smoke["_check_box"](button, parent)

        check()
        for change in ({"visible": False}, {"x": 31}, {"y": 21}, {"x": -1}, {"width": 119}, {"height": 29}):
            with self.subTest(**change), self.assertRaises(AssertionError):
                check(**change)

    def test_first_run_waits_for_the_button_to_map_after_reopen(self):
        from unittest.mock import Mock
        button = Mock()
        button.winfo_viewable.return_value = 0
        button.winfo_width.return_value = 100
        button.winfo_height.return_value = 28
        ready = self.smoke["_ready"]
        self.assertFalse(ready(button))
        button.winfo_viewable.return_value = 1
        button.winfo_height.return_value = 1
        self.assertFalse(ready(button))
        button.winfo_height.return_value = 28
        self.assertTrue(ready(button))

    def test_tab_click_targets_reject_missing_truncated_or_split_titles(self):
        centers = self.smoke["_tab_centers"]
        first = [None, 0, 0, 0, None]
        self.assertEqual(centers(first + [1, 1, 1], [3, 3]), [2, 6])
        for end in ([], [1, 1], [1, None, 1, 1]):
            with self.subTest(end=end), self.assertRaises(AssertionError):
                centers(first + end, [3, 3])


class ParallelFixtureTests(unittest.TestCase):
    def setUp(self):
        self.bg = Mock()
        self.first, self.second = object(), object()
        self.a, self.b = os.getpid() + 1, os.getpid() + 2
        self.bg.process_key.side_effect = {self.first: self.a, self.second: self.b}.__getitem__
        self.rows = [(self.second, "second"), (self.first, "first")]
        self.expected = {"first": (self.a, "alpha"), "second": (self.b, "beta")}

    def test_reordered_picker_parallel_delivery_and_focus_monitor(self):
        together = threading.Barrier(2, timeout=3)
        writes = []

        def append(token, text):
            together.wait()
            writes.append((token, text))

        self.bg.append.side_effect = append
        check = Mock()
        background["_parallel"](self.bg, self.rows, self.expected, check)
        self.assertCountEqual(writes, [(self.first, "alpha"), (self.second, "beta")])
        self.assertGreaterEqual(check.call_count, 2)

    def test_same_pid_swapped_targets_or_missing_rows_stop_before_writing(self):
        for rows, keys in ((self.rows[:1], (self.b,)), (self.rows, (self.a, self.b)),
                           (self.rows, (self.b, self.b)), (self.rows, (None, self.a))):
            self.bg.process_key.side_effect = keys
            with self.assertRaises(AssertionError):
                background["_parallel"](self.bg, rows, self.expected, Mock())
        self.bg.append.assert_not_called()

    def test_lost_focus_and_worker_failure_cannot_pass_or_repeat(self):
        with self.assertRaisesRegex(AssertionError, "focus lost"):
            background["_parallel"](self.bg, self.rows, self.expected, Mock(side_effect=AssertionError("focus lost")))
        self.bg.append.assert_not_called()
        self.bg.append.side_effect = RuntimeError("unconfirmed")
        with self.assertRaisesRegex(RuntimeError, "unconfirmed"):
            background["_parallel"](self.bg, self.rows, self.expected, Mock())
        self.assertEqual(self.bg.append.call_count, 2)

    def test_linux_child_needs_hosted_x11_and_uses_fresh_bus(self):
        runner = background["LinuxParallelBackground"]("test_private_bus_and_real_gtk_editors")
        env = dict(CLOUDY_PORT_SMOKE="1", RUNNER_ENVIRONMENT="github-hosted", XDG_SESSION_TYPE="x11",
                   DISPLAY=":98", XAUTHORITY="fixture", DBUS_SESSION_BUS_ADDRESS="old", AT_SPI_BUS_ADDRESS="old")
        with patch.object(sys, "platform", "linux"), patch.object(subprocess, "run") as run:
            for change in ({"CLOUDY_PORT_SMOKE": ""}, {"RUNNER_ENVIRONMENT": "self-hosted"},
                           {"XAUTHORITY": ""}, {"XDG_SESSION_TYPE": "wayland"}, {"DISPLAY": "remote:1"}):
                with patch.dict(os.environ, env | change, clear=True), self.assertRaises(RuntimeError):
                    runner.test_private_bus_and_real_gtk_editors()
            run.assert_not_called()
            with patch.dict(os.environ, env, clear=True):
                runner.test_private_bus_and_real_gtk_editors()
            run.assert_called_once()
            self.assertEqual(run.call_args.args[0][:4], ["dbus-run-session", "--", "/usr/bin/python3", "-IB"])
            self.assertTrue(run.call_args.kwargs["check"])
            self.assertNotIn("DBUS_SESSION_BUS_ADDRESS", run.call_args.kwargs["env"])
            self.assertNotIn("AT_SPI_BUS_ADDRESS", run.call_args.kwargs["env"])


class NativeGateTests(unittest.TestCase):
    def test_native_runner_discovers_one_setup_test_without_loading_tk_or_cloudy(self):
        with patch.dict(sys.modules, {"tkinter": None, "cloudy_portable": None}), \
                patch.dict(os.environ, {}, clear=True), patch.object(unittest, "TextTestRunner") as runner:
            run = runner.return_value.run
            run.return_value.skipped = []
            run.return_value.wasSuccessful.return_value = True
            native["_run"]("first_run.py", "FirstRunSmoke", "ci")
            run.assert_called_once()
            self.assertEqual(run.call_args.args[0].countTestCases(), 1)

    def test_hosted_failure_annotations_show_source_location_without_exception_text(self):
        class BrokenWidget(unittest.TestCase):
            def runTest(self):
                raise AssertionError("fixture-content-never-in-annotations")

        report = io.StringIO()
        with patch("builtins.print") as annotation:
            runner = unittest.TextTestRunner(stream=report, resultclass=native["_NativeResult"])
            self.assertFalse(runner.run(BrokenWidget()).wasSuccessful())
            annotation.assert_called_once()
        line = annotation.call_args.args[0]
        self.assertIn("::error::BrokenWidget AssertionError", line)
        self.assertIn("test_preview.py line", line)
        self.assertNotIn("fixture-content", line)
        self.assertNotIn(str(CI), line)

    def test_offline_runner_refuses_opt_in_no_tests_and_any_failure(self):
        with patch.dict(os.environ, {"CLOUDY_PORT_SMOKE":"1"}, clear=True), self.assertRaises(RuntimeError):
            native["_offline"]()
        with patch.dict(os.environ, {}, clear=True), patch.object(unittest, "TestLoader") as loader, \
                patch.object(unittest, "TextTestRunner") as runner:
            suite=loader.return_value.discover.return_value
            suite.countTestCases.return_value=0
            with self.assertRaises(RuntimeError):
                native["_offline"]()
            runner.assert_not_called()
            loader.return_value.errors=[]
            suite.countTestCases.return_value=2
            runner.return_value.run.return_value.wasSuccessful.return_value=False
            with self.assertRaises(SystemExit) as failed:
                native["_offline"]()
            self.assertEqual(failed.exception.code,1)
            self.assertIs(runner.call_args.kwargs["resultclass"], native["_NativeResult"])
            runner.return_value.run.return_value.wasSuccessful.return_value=True
            native["_offline"]()
            loader.return_value.errors=["broken module"]
            with self.assertRaises(SystemExit):
                native["_offline"]()

    def test_lifecycle_follows_input_on_the_same_disposable_desktop(self):
        env = {"CLOUDY_PORT_SMOKE": "1", "RUNNER_ENVIRONMENT": "github-hosted"}
        gui = ("test_native_desktop_sequence.py", "GuiLifecycleSmoke")
        setup = ("first_run.py", "FirstRunSmoke", "ci")
        speech = ("voice_options.py", "VoiceOptionsSmoke", "ci")

        @contextmanager
        def manager():
            events.append("start")
            try:
                yield
            finally:
                events.append("end")

        def run(*check):
            events.append(check)

        for platform, expected in (
            ("linux", ["start", ("test_linux.py", "LinuxSmoke"), gui, setup, speech,
                       ("native_background.py", "LinuxParallelBackground", "ci"), "end"]),
            ("win32", [("test_windows.py", "NativeSmoke"), gui, setup, speech,
                       ("test_windows_background.py", "NativeBackground"),
                       ("native_background.py", "WindowsParallelBackground", "ci")]),
        ):
            events = []
            with self.subTest(platform=platform), patch.dict(os.environ, env, clear=True), \
                    patch.object(sys, "platform", platform), \
                    patch.dict(native["main"].__globals__, _window_manager=manager, _run=run):
                native["main"]()
                self.assertEqual(events, expected)

    def test_linux_package_build_runs_inside_managed_desktop(self):
        events = []

        @contextmanager
        def manager():
            events.append("start")
            try:
                yield
            finally:
                events.append("end")

        env = {"CLOUDY_PORT_SMOKE": "1", "RUNNER_ENVIRONMENT": "github-hosted"}
        with patch.dict(os.environ, env, clear=True), patch.object(sys, "platform", "linux"), \
                patch.dict(native["main"].__globals__, _window_manager=manager), \
                patch.object(subprocess, "run", side_effect=lambda *a, **kw: events.append((a, kw))):
            native["main"]("package")
        self.assertEqual(events, ["start", (([sys.executable, "-IB", str(CI / "build_desktop.py")],),
                                            {"check": True}), "end"])

    def test_no_interactive_windows_desktop_cannot_pass_the_hosted_job(self):
        with patch.dict(os.environ, {}, clear=True), patch.object(sys, "platform", "win32"), \
                patch.object(unittest, "TestLoader") as loader, patch.object(unittest, "TextTestRunner") as runner, \
                patch("builtins.print") as warning:
            loader.return_value.errors = []
            loader.return_value.discover.return_value.countTestCases.return_value = 1
            result = runner.return_value.run.return_value
            result.wasSuccessful.return_value = True
            result.skipped = [(None, "no input desktop")]
            with self.assertRaisesRegex(RuntimeError, "no interactive desktop"):
                native["_checks"]("test_windows.py", "NativeSmoke")
            runner.return_value.run.assert_called_once()
            warning.assert_called_once()
            with self.assertRaisesRegex(RuntimeError, "unexpected native smoke skip"):
                native["_run"]("test_native_desktop_sequence.py", "GuiLifecycleSmoke")

    def test_windows_job_names_each_required_check_and_keeps_the_same_gates(self):
        env = {"CLOUDY_PORT_SMOKE": "1", "RUNNER_ENVIRONMENT": "github-hosted"}
        for name, cases in (("editor", ["NativeSmoke"]), ("controls", ["GuiLifecycleSmoke", "FirstRunSmoke", "VoiceOptionsSmoke"]),
                            ("background", ["NativeBackground", "WindowsParallelBackground"])):
            with patch.dict(os.environ, {}, clear=True), patch.object(sys, "platform", "win32"), \
                    patch.dict(native["main"].__globals__, _run=Mock()):
                run = native["main"].__globals__["_run"]
                with self.assertRaisesRegex(RuntimeError, "explicit smoke"):
                    native["main"](name)
                run.assert_not_called()
                os.environ.update(env)
                native["main"](name)
                self.assertEqual([c.args[1] for c in run.call_args_list], cases)
                with self.assertRaisesRegex(RuntimeError, "unsupported native check"):
                    native["main"]("unknown")

    def test_needs_hosted_runner_and_opt_in(self):
        for env in ({}, {"CLOUDY_PORT_SMOKE": "1"}, {"RUNNER_ENVIRONMENT": "github-hosted"},
                    {"RUNNER_ENVIRONMENT": "self-hosted", "CLOUDY_PORT_SMOKE": "1"}):
            with patch.dict(os.environ, env, clear=True), patch.object(subprocess, "Popen") as proc:
                with self.assertRaisesRegex(RuntimeError, "explicit smoke"):
                    native["main"]()
                proc.assert_not_called()

    def test_no_unsupported_platform_or_shared_display(self):
        env = {"CLOUDY_PORT_SMOKE": "1", "RUNNER_ENVIRONMENT": "github-hosted"}
        for platform in ("darwin", "linux"):
            with patch.dict(os.environ, env, clear=True), patch.object(sys, "platform", platform), \
                    patch.object(subprocess, "Popen") as proc:
                with self.assertRaises(RuntimeError):
                    native["main"]()
                proc.assert_not_called()

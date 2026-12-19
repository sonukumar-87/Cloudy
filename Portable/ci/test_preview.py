"""Packaging and CI safety checks. No imports of Cloudy and no display access."""

from contextlib import contextmanager
import io
import os
from pathlib import Path
import runpy
import subprocess
import sys
import unittest
from unittest.mock import Mock, patch
import zipfile


CI = Path(__file__).resolve().parent
build = runpy.run_path(str(CI.parent / "package.py"))
native = runpy.run_path(str(CI / "native.py"))


class ArchiveTests(unittest.TestCase):
    def setUp(self):
        self.files = dict.fromkeys(build["_REQUIRED"], b"")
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

    def test_build_requires_entry_point(self):
        del self.files["cloudy_portable/__main__.py"]
        with self.assertRaisesRegex(ValueError, "__main__"):
            build["archive"](self.files)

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
        self.assertIn("cloudy_portable/wayland.py", files)
        self.assertIn("tests/test_wayland.py", files)
        for name in files:
            self.assertFalse(name.startswith(("ci/", ".git/", "App/")))
            self.assertNotIn("__pycache__", name)
            self.assertNotIn(Path(name).suffix, {".zip", ".pyc", ".env", ".log", ".sqlite"})


class NativeGateTests(unittest.TestCase):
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

    def test_lifecycle_follows_input_on_the_same_disposable_desktop(self):
        env = {"CLOUDY_PORT_SMOKE": "1", "RUNNER_ENVIRONMENT": "github-hosted"}
        gui = ("test_native_desktop_sequence.py", "GuiLifecycleSmoke")

        @contextmanager
        def manager():
            events.append("start")
            try:
                yield
            finally:
                events.append("end")

        def run(module, case):
            events.append((module, case))
            return True

        for platform, expected in (
            ("linux", ["start", ("test_linux.py", "LinuxSmoke"), gui, "end"]),
            ("win32", [("test_windows.py", "NativeSmoke"), gui, ("test_windows_background.py", "NativeBackground")]),
        ):
            events = []
            with self.subTest(platform=platform), patch.dict(os.environ, env, clear=True), \
                    patch.object(sys, "platform", platform), \
                    patch.dict(native["main"].__globals__, _window_manager=manager, _run=run):
                native["main"]()
                self.assertEqual(events, expected)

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
        for name, case in (("editor", "NativeSmoke"), ("controls", "GuiLifecycleSmoke"),
                           ("background", "NativeBackground")):
            with patch.dict(os.environ, {}, clear=True), patch.object(sys, "platform", "win32"), \
                    patch.dict(native["main"].__globals__, _run=Mock()):
                run = native["main"].__globals__["_run"]
                with self.assertRaisesRegex(RuntimeError, "explicit smoke"):
                    native["main"](name)
                run.assert_not_called()
                os.environ.update(env)
                native["main"](name)
                run.assert_called_once()
                self.assertEqual(run.call_args.args[1], case)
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

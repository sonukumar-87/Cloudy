"""Offline packaging checks. No freezer, display, microphone or optional wheels."""

from contextlib import redirect_stdout
import hashlib
import importlib.util
import io
import json
import os
from pathlib import Path
import queue
import sys
import tarfile
import tempfile
from types import SimpleNamespace
import unittest
from unittest.mock import Mock, patch


CI = Path(__file__).resolve().parent


def _load(name):
    spec = importlib.util.spec_from_file_location(name, CI / (name + ".py"))
    module = importlib.util.module_from_spec(spec)
    spec.loader.exec_module(module)
    return module


build = _load("build_desktop")
entry = _load("desktop_entry")


def _proof(system):
    common = ("active", "launch", "bounds", "type_text", "shortcut", "click", "scroll", "arrange")
    extra = ("session", "identity") if system == "linux" else ("open_web",)
    return {"platform": system, "ok": True, "frozen": True, "setup": True, "guide": True,
            "voice_dependencies": True, "versions": dict.fromkeys(build.METADATA, "1"),
            "doctor": {"desktop": dict.fromkeys(common + extra, "ok"),
                       "speech": dict.fromkeys(build.METADATA, "present")}}


def _binary(path, system):
    path.parent.mkdir(parents=True, exist_ok=True)
    if system == "win32":
        header = bytearray(64 + 94)
        header[:2] = b"MZ"
        header[60] = 64
        header[64:70] = b"PE\0\0\x64\x86"
        header[88:90] = b"\x0b\x02"
        header[-2] = 2
    else:
        header = bytearray(64)
        header[:6] = b"\x7fELF\x02\x01"
        header[18] = 62
    path.write_bytes(header)
    path.chmod(0o755)


class DesktopBuildTests(unittest.TestCase):
    def setUp(self):
        folder = tempfile.TemporaryDirectory(dir=CI)
        self.addCleanup(folder.cleanup)
        self.root = Path(folder.name)

    def test_only_native_x64_and_declared_inputs(self):
        for system, machine, bits in [("darwin", "x86_64", 64), ("win32", "ARM64", 64),
                                      ("linux", "aarch64", 64), ("win32", "AMD64", 32)]:
            with self.assertRaises(RuntimeError):
                build.artifact_name(system, machine, bits)
        for system in ("win32", "linux"):
            args = build.command(system, self.root)
            self.assertEqual(args[:4], [sys.executable, "-IB", "-m", "PyInstaller"])
            self.assertEqual(Path(args[-1]), CI / "desktop_entry.py")
            self.assertEqual("--windowed" in args, system == "win32")
            self.assertEqual("--onefile" in args, system == "win32")
            self.assertEqual("--onedir" in args, system == "linux")
            self.assertIn("pystray._win32" if system == "win32" else "pystray._xorg", args)
            metadata = {args[i + 1] for i, arg in enumerate(args) if arg == "--copy-metadata"}
            self.assertEqual(metadata, {"sounddevice", "onnxruntime", "onnx-asr", "numpy",
                                        "websocket-client", "Pillow", "pystray"})
            data = [Path(args[i + 1].rsplit(os.pathsep, 1)[0])
                    for i, arg in enumerate(args) if arg == "--add-data"]
            self.assertEqual({p.name for p in data}, {"LICENSE", "LICENSE-MIT", "LICENSE-APACHE",
                             "THIRD_PARTY.md", "NOTICE.md", "voice.md", "CloudMark.png"})
            self.assertTrue(all(p.is_file() for p in data))
            self.assertNotIn("--collect-all", args)
            self.assertNotIn("onnxruntime", [args[i + 1] for i, v in enumerate(args) if v == "--collect-data"])

    def _simulate(self, system, *, missing=False):
        calls = []
        dest = self.root / "dist"
        name = "Cloudy-0.1.0-preview.5-" + ("windows-x64.exe" if system == "win32" else "linux-x64.tar.gz")

        def run(args, *, cwd, check, env, **options):
            calls.append(args)
            self.assertTrue(check)
            if len(calls) == 1:
                output = Path(args[args.index("--distpath") + 1])
                binary = output / ("Cloudy.exe" if system == "win32" else "Cloudy/Cloudy")
                _binary(binary, system)
                if system == "linux":
                    (binary.parent / "_internal").mkdir()
                    (binary.parent / "_internal" / "tk").write_bytes(b"data")
                return
            executable = Path(args[0])
            self.assertTrue(executable.is_file())
            self.assertNotIn("OPENAI_API_KEY", env)
            self.assertGreater(options["timeout"], 0)
            self.assertFalse((dest / name).exists())
            if system == "linux":
                self.assertEqual(executable.relative_to(cwd).as_posix(), "unpacked/Cloudy/Cloudy")
                self.assertEqual((executable.parent / "_internal" / "tk").read_bytes(), b"data")
            else:
                self.assertEqual(executable.name, name)
            if args[1] == "--smoke-file" and not missing:
                Path(args[2]).write_text(json.dumps(_proof(system)), encoding="utf-8")

        with (patch.object(build, "DIST", dest), patch.object(build.platform, "machine", return_value="AMD64"),
              patch.object(build, "sys", SimpleNamespace(platform=system, executable=sys.executable)),
              patch.object(build.subprocess, "run", side_effect=run), redirect_stdout(io.StringIO())):
            build.build()
        self.assertEqual([call[1] for call in calls[1:]], ["--doctor", "--smoke-file"])
        self.assertTrue((dest / (name + ".smoke.json")).is_file())
        digest = hashlib.sha256((dest / name).read_bytes()).hexdigest()
        self.assertEqual((dest / (name + ".sha256")).read_bytes(), f"{digest}  {name}\n".encode())
        return dest / name

    def test_windowed_exe_checked_and_hashed(self):
        exe = self._simulate("win32")
        data = bytearray(exe.read_bytes())
        data[-2] = 3  # Console subsystem.
        exe.write_bytes(data)
        with self.assertRaises(RuntimeError):
            build.check_binary(exe, "win32")

    @unittest.skipIf(os.name == "nt", "Unix execution mode is checked on Unix")
    def test_tar_smokes_extracted_executable_and_preserves_mode(self):
        with tarfile.open(self._simulate("linux")) as archive:
            self.assertTrue(archive.getmember("Cloudy/Cloudy").mode & 0o111)
            self.assertIn("Cloudy/_internal/tk", archive.getnames())

    def test_success_exit_without_proof_cannot_publish(self):
        with self.assertRaises(FileNotFoundError):
            self._simulate("win32", missing=True)
        self.assertFalse((self.root / "dist").exists())

    def test_wrong_platform_or_failed_setup_cannot_pass(self):
        proof = self.root / "proof"
        with patch.object(build.subprocess, "run"):
            for change in ({"platform": "linux"}, {"setup": False}, {"guide": False},
                           {"voice_dependencies": False, "voice": True}):
                proof.write_text(json.dumps(_proof("win32") | change), encoding="utf-8")
                with self.assertRaises(RuntimeError):
                    build.smoke("win32", self.root / "fixture", proof)

    def test_unavailable_backend_fails_in_executable_and_proof_reader(self):
        path = self.root / "proof"
        for system, reason in (("linux", "unknown-session"), ("linux", "wayland"), ("linux", "no-ewmh"),
                               ("win32", "win32-unavailable"), ("win32", "interactive-console-required")):
            report = _proof(system)
            doctor = report["doctor"]
            doctor["desktop"] = dict.fromkeys(doctor["desktop"], reason)
            cli = Mock()
            cli.main.side_effect = lambda args: print(json.dumps(doctor)) or 0
            with (self.subTest(system=system, reason=reason), patch.object(entry, "sys", SimpleNamespace(
                    platform=system, frozen=True)), patch.object(entry.time, "monotonic", side_effect=[0, 9]),
                    patch.object(entry, "_imports") as imports, patch.object(build.subprocess, "run")):
                with self.assertRaisesRegex(RuntimeError, "capabilities"):
                    entry._smoke(path, cli)
                imports.assert_not_called()
                self.assertFalse(path.exists())
                path.write_text(json.dumps(report), encoding="utf-8")
                with self.assertRaisesRegex(RuntimeError, "capabilities"):
                    build.smoke(system, self.root / "fixture", path)
                path.unlink()

    def test_required_capabilities_are_platform_specific_and_must_all_work(self):
        for system in ("win32", "linux"):
            capabilities = _proof(system)["doctor"]["desktop"]
            entry.require_desktop(system, capabilities)
            for key in capabilities:
                with self.subTest(key=key, system=system), self.assertRaisesRegex(RuntimeError, key):
                    entry.require_desktop(system, {k: v for k, v in capabilities.items() if k != key})
                with self.assertRaisesRegex(RuntimeError, key):
                    build.require_desktop(system, capabilities | {key: "unavailable"})

    def test_window_manager_and_interactive_console_can_become_ready(self):
        for system, reason in (("linux", "no-ewmh"), ("win32", "interactive-console-required")):
            good = _proof(system)["doctor"]
            early = {"desktop": dict.fromkeys(good["desktop"], reason)}
            reports = iter((early, good))
            cli = Mock()
            cli.main.side_effect = lambda args: print(json.dumps(next(reports))) or 0
            with patch.object(entry.sys, "platform", system), patch.object(entry.time, "sleep") as delay:
                self.assertEqual(entry._doctor(cli), good)
                delay.assert_called_once()

    def test_no_console_is_safe_and_existing_streams_survive(self):
        output = io.StringIO()
        streams = SimpleNamespace(stdin=None, stdout=output, stderr=None)
        with patch.object(entry, "sys", streams):
            entry._streams()
            with streams.stdin, streams.stderr:
                self.assertEqual(streams.stdin.read(), "")
                print("safe", file=streams.stderr)
                self.assertIs(streams.stdout, output)
                self.assertIs(streams.__stderr__, streams.stderr)

    def test_proof_only_after_frozen_doctor_imports_and_gui_success(self):
        proof = self.root / "proof.json"
        report = _proof("win32")["doctor"]

        def doctor(args):
            self.assertEqual(args, ["--doctor"])
            print(json.dumps(report))
            return 0

        cli = SimpleNamespace(main=doctor, desktop=Mock(return_value=object()))
        with (patch.object(entry, "_imports", return_value=dict.fromkeys(build.METADATA, "1")),
              patch.object(entry, "_setup") as setup, patch.object(sys, "platform", "win32"),
              patch.object(sys, "frozen", False, create=True)):
            with self.assertRaises(RuntimeError):
                entry._smoke(proof, cli)
            sys.frozen = True
            setup.side_effect = RuntimeError("setup failed")
            with self.assertRaises(RuntimeError):
                entry._smoke(proof, cli)
            self.assertFalse(proof.exists())
            setup.side_effect = None
            self.assertEqual(entry._smoke(proof, cli), 0)
            setup.assert_called_with(cli.desktop.return_value)
            self.assertEqual(json.loads(proof.read_text()), _proof("win32"))
            with self.assertRaises(FileExistsError):
                entry._smoke(proof, cli)

    def test_helper_arguments_cannot_launch_a_second_gui(self):
        cli = Mock()
        with patch.dict(sys.modules, {"cloudy_portable": SimpleNamespace(__main__=cli)}):
            for args in (["-ISB", "wayland.py", "--one-window"], ["--one-window"], ["-m", "cloudy_portable"],
                         ["--smoke-file"], ["--smoke-file", "--run"], ["--smoke-file", "a", "b"]):
                self.assertEqual(entry.main(args), 2)
            cli.main.assert_not_called()
            entry.main(["--doctor"])
            cli.main.assert_called_once_with(["--doctor"])

    def test_windowed_windows_only_accepts_gui_and_diagnostics(self):
        cli = Mock()
        cli.main.return_value = 0
        helper = ["--cloudy-wayland-one-window"]
        with (patch.dict(sys.modules, {"cloudy_portable": SimpleNamespace(__main__=cli)}),
              patch.object(entry.sys, "platform", "win32"), patch.object(entry, "_smoke", return_value=0) as smoke):
            for args in (["--run", "New tab"], ["--run=New tab"], ["--ru", "New tab"], ["--plan", "New tab"],
                         ["--no-welcome", "--run", "New tab"], ["--doctor", "--guide"], ["--help"], helper):
                self.assertEqual(entry.main(args), 2)
            cli.main.assert_not_called()
            self.assertEqual(entry.main(["--smoke-file", "proof"]), 0)
            smoke.assert_called_once_with(Path("proof"), cli)
            for args in ([], ["--no-welcome"], ["--doctor"]):
                self.assertEqual(entry.main(args), 0)
                cli.main.assert_called_with(args)
            with patch.object(entry.sys, "platform", "linux"):
                for args in (helper, ["--plan", "New tab"]):
                    self.assertEqual(entry.main(args), 0)
                    cli.main.assert_called_with(args)

    def test_setup_waits_for_nested_buttons_and_closes_without_starting_tray(self):
        class Root:
            def after(self, delay, callback):
                if delay < 10000:
                    self.step = callback

            def after_idle(self, callback):
                self.step = callback

            def quit(self):
                self.step = None

            def mainloop(self):
                for _ in range(12):
                    if self.step is None:
                        return
                    if app.current:
                        events = queue.SimpleQueue()
                        gui._execute(adapter, app.current, events)
                        self.preview._event(*events.get_nowait())
                    self.step()
                raise AssertionError("Smoke did not exit")

        class PreviewBase:
            def __init__(self, root, desktop):
                root.preview = self

            def __getattr__(self, name):
                return getattr(app, name)

            def _event(self, kind, owner, value):
                app.current = None
                app.output.get.return_value = value.text

        def widget(*mapped):
            result = Mock()
            result.winfo_viewable.side_effect = mapped or (True,)
            result.winfo_width.return_value = result.winfo_height.return_value = 80
            return result

        adapter = Mock()
        app = Mock(setup=None, voice_options=None, closed=False, current=None, pending=[], provider="native",
                   mic=None, listening=False, entry=widget(True, True), setup_button=widget(),
                   guide_choice=widget(), run_button=widget(), background_mode=False)
        app.entry.get.return_value = ""
        app.guide.get.return_value = True
        app.run_button.invoke.side_effect = lambda: setattr(
            app, "current", gui._Job(app.entry.insert.call_args.args[1], False, "native", "", False, True))
        app.images.get.return_value = app.spoken_replies.is_playing = False
        setup = Mock(installing=False, tabs=widget(True, True, True), voice_options=widget(False, True))
        setup.tabs.index.side_effect = (0, 2, 2)
        setup.window.winfo_viewable.return_value = False
        panel = Mock(apply_button=widget(False, True))
        panel.window.winfo_viewable.return_value = False
        app.setup_button.invoke.side_effect = lambda: setattr(app, "setup", setup)
        setup.voice_options.invoke.side_effect = lambda: setattr(app, "voice_options", panel)
        with patch.object(sys, "path", [str(CI.parent), *sys.path]), patch.dict(sys.modules):
            from cloudy_portable import gui
            with patch.dict(sys.modules, {"tkinter": SimpleNamespace(Tk=Root)}), patch.object(gui, "_Preview", PreviewBase):
                entry._setup(adapter)
        self.assertEqual(adapter.mock_calls, [])
        app.guide_choice.invoke.assert_called_once_with()
        app.run_button.invoke.assert_called_once_with()
        self.assertEqual(app.output.get.return_value, "Use new tab")
        setup.tabs.select.assert_called_once_with(2)
        setup.voice_options.invoke.assert_called_once_with()
        panel.close.assert_called_once_with()
        app.tray.start.assert_not_called()
        app._close.assert_called_once_with()


if __name__ == "__main__":
    unittest.main()

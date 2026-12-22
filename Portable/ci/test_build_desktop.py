"""Offline packaging checks. No freezer, display, microphone or optional wheels."""

from collections import namedtuple
from contextlib import redirect_stdout
import hashlib
import importlib.util
import io
import json
import os
from pathlib import Path
import queue
import runpy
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


class _Version(namedtuple("VSVersionInfo", "ffi kids")):
    """Stand in for the freezer's resource object on hosts without PyInstaller."""

    def toRaw(self):
        return repr(self).encode("utf-8")


def _version_fixture():
    return SimpleNamespace(
        VSVersionInfo=_Version, FixedFileInfo=namedtuple("FixedFileInfo", "filevers prodvers flags"),
        StringFileInfo=namedtuple("StringFileInfo", "kids"), StringTable=namedtuple("StringTable", "name kids"),
        StringStruct=namedtuple("StringStruct", "name val"), VarFileInfo=namedtuple("VarFileInfo", "kids"),
        VarStruct=namedtuple("VarStruct", "name kids"), read_version_info_from_executable=Mock())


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
            self.assertEqual(Path(args[-1]), CI / "desktop_entry.py" if system == "win32"
                             else self.root / "linux_entry.py")
            self.assertEqual("--windowed" in args, system == "win32")
            self.assertEqual("--onefile" in args, system == "win32")
            self.assertEqual("--onedir" in args, system == "linux")
            self.assertEqual(args.count("--version-file"), int(system == "win32"))
            self.assertIn("pystray._win32" if system == "win32" else "pystray._xorg", args)
            for module in ("gi._gi", "gi.repository.Gtk", "gi.repository.Atspi", "pyatspi"):
                self.assertEqual(module in args, system == "linux")
            for resource in ("Atspi-2.0.typelib:gi_typelibs", "libatspi.so.0:.",
                             "Gtk-3.0.typelib:gi_typelibs", "libgtk-3.so.0:."):
                self.assertEqual(any(arg.endswith(resource) for arg in args), system == "linux")
            metadata = {args[i + 1] for i, arg in enumerate(args) if arg == "--copy-metadata"}
            self.assertEqual(metadata, {"sounddevice", "onnxruntime", "onnx-asr", "numpy",
                                        "websocket-client", "Pillow", "pystray"})
            data = [Path(args[i + 1].rsplit(os.pathsep, 1)[0])
                    for i, arg in enumerate(args) if arg == "--add-data" and not args[i + 1].endswith(":gi_typelibs")]
            self.assertEqual({p.name for p in data}, {"LICENSE", "LICENSE-MIT", "LICENSE-APACHE",
                             "THIRD_PARTY.md", "NOTICE.md", "voice.md", "CloudMark.png"})
            self.assertTrue(all(p.is_file() for p in data))
            self.assertNotIn("--collect-all", args)
            self.assertNotIn("onnxruntime", [args[i + 1] for i, v in enumerate(args) if v == "--collect-data"])

    def test_windows_metadata_tracks_release_and_preview_components(self):
        vi = _version_fixture()
        with patch.dict(sys.modules, {"PyInstaller.utils.win32": SimpleNamespace(versioninfo=vi)}):
            for label, numeric, flags in (("0.1.0-preview.5", (0, 1, 0, 5), 2),
                                          ("12.34.56-preview.123", (12, 34, 56, 123), 2),
                                          ("12.34.56", (12, 34, 56, 0), 0)):
                with self.subTest(label=label), patch.object(build, "VERSION", label):
                    resource = build._windows_version()
                    self.assertEqual(resource.ffi, (numeric, numeric, flags))
                    strings, variables = resource.kids
                    table, = strings.kids
                    self.assertEqual(table.name, "040904B0")
                    self.assertEqual(variables.kids, [("Translation", [1033, 1200])])
                    self.assertEqual(dict(table.kids), {
                        "ProductName": "Cloudy", "FileDescription": "Cloudy Desktop Assistant",
                        "ProductVersion": label, "FileVersion": label,
                        "InternalName": "Cloudy", "OriginalFilename": "Cloudy.exe"})
            for label in ("0.1.0-preview.", "1.2.3-preview.65536", "1.65536.3", "1.2.3-preview.4-extra"):
                with self.subTest(label=label), patch.object(build, "VERSION", label), self.assertRaises(ValueError):
                    build._windows_version()

    def _simulate(self, system, *, missing=False, missing_x11=False, missing_marker=False, corrupt=None):
        calls = []
        dest = self.root / "dist"
        name = "Cloudy-0.1.0-preview.5-" + ("windows-x64.exe" if system == "win32" else "linux-x64.tar.gz")
        vi = _version_fixture()

        def read_resource(filename):
            self.assertEqual(len(calls), 1, "verify the packaged EXE before running it")
            self.assertEqual(Path(filename).name, name)
            # The offline freezer appends its fixture after the synthetic PE header.
            resource = Path(filename).read_bytes()[64 + 94:]
            return SimpleNamespace(toRaw=lambda: resource) if resource else None

        vi.read_version_info_from_executable.side_effect = read_resource

        def run(args, *, cwd, check, env, **options):
            if args[0] == "dbus-run-session":
                self.assertEqual(system, "linux")
                self.assertEqual(args[1], "--")
                self.assertEqual(env["CLOUDY_CHECK_X11"], "1")
                for key in ("GI_TYPELIB_PATH", "AT_SPI_BUS_ADDRESS", "DBUS_SESSION_BUS_ADDRESS"):
                    self.assertNotIn(key, env)
                args = args[2:]
            elif system == "linux":
                self.assertNotIn("--smoke-file", args)
            calls.append(args)
            self.assertTrue(check)
            if len(calls) == 1:
                output = Path(args[args.index("--distpath") + 1])
                binary = output / ("Cloudy.exe" if system == "win32" else "Cloudy/Cloudy")
                _binary(binary, system)
                if system == "win32":
                    self.assertIn("--version-file", args)
                    version = Path(args[args.index("--version-file") + 1])
                    self.assertEqual(version.parent, output.parent)
                    raw = version.read_bytes()
                    self.assertIn(b"0.1.0-preview.5", raw)
                    with binary.open("ab") as handle:
                        handle.write(corrupt(raw) if corrupt else raw)
                if system == "linux":
                    internal = binary.parent / "_internal"
                    (internal / "gi_typelibs").mkdir(parents=True)
                    (internal / "tk").write_bytes(b"data")
                    for namespace, soname in build._GI_LIBRARIES.items():
                        (internal / soname).write_bytes(b"lib")
                        (internal / "gi_typelibs" / (namespace + ".typelib")).write_bytes(b"typelib")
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
            stdout = b"" if missing_x11 else build._X11_OK.encode() + b"\n"
            if system == "linux" and not missing_marker:
                stdout += build._MARKER_OK.encode() + b"\n"
            return SimpleNamespace(stdout=stdout)

        with (patch.object(build, "DIST", dest), patch.object(build.platform, "machine", return_value="AMD64"),
              patch.object(build, "sys", SimpleNamespace(platform=system, executable=sys.executable)),
              patch.dict(sys.modules, {"PyInstaller.utils.win32": SimpleNamespace(versioninfo=vi)
                                      if system == "win32" else None}),
              patch.object(build, "_linux_inputs") as prepare,
              patch.object(build.subprocess, "run", side_effect=run), redirect_stdout(io.StringIO())):
            build.build()
        self.assertEqual(vi.read_version_info_from_executable.call_count, int(system == "win32"))
        self.assertEqual(prepare.call_count, int(system == "linux"))
        self.assertEqual([call[1] for call in calls[1:]], ["--doctor", "--smoke-file"])
        report = json.loads((dest / (name + ".smoke.json")).read_text(encoding="utf-8"))
        self.assertEqual(report.get("x11_background_dependencies"), True if system == "linux" else None)
        self.assertEqual(report.get("x11_marker_dependencies"), True if system == "linux" else None)
        digest = hashlib.sha256((dest / name).read_bytes()).hexdigest()
        self.assertEqual((dest / (name + ".sha256")).read_bytes(), f"{digest}  {name}\n".encode())
        return dest / name

    def test_windowed_exe_checked_and_hashed(self):
        exe = self._simulate("win32")
        data = bytearray(exe.read_bytes())
        data[64 + 92] = 3  # Console subsystem.
        exe.write_bytes(data)
        with self.assertRaises(RuntimeError):
            build.check_binary(exe, "win32")

    def test_missing_or_wrong_embedded_metadata_stops_before_smoke_or_publication(self):
        for value in (None, b"Cloudy Desktop Assistant", b"val='Cloudy'", b"0.1.0-preview.5",
                      b"filevers=(0, 1, 0, 5)", b"prodvers=(0, 1, 0, 5)", b"flags=2"):
            with self.subTest(value=value), self.assertRaisesRegex(RuntimeError, "version resource"):
                self._simulate("win32", corrupt=lambda raw: raw.replace(value, b"stale", 1) if value else b"")
            self.assertFalse((self.root / "dist").exists())

    @unittest.skipIf(os.name == "nt", "Unix execution mode is checked on Unix")
    def test_tar_smokes_extracted_executable_and_preserves_mode(self):
        with tarfile.open(self._simulate("linux")) as archive:
            self.assertTrue(archive.getmember("Cloudy/Cloudy").mode & 0o111)
            self.assertIn("Cloudy/_internal/tk", archive.getnames())

    @unittest.skipIf(os.name == "nt", "Linux staging uses Unix symlinks")
    def test_linux_analysis_only_exposes_selected_distro_packages(self):
        packages = self.root / "dist-packages"
        packages.mkdir()
        for name in ("gi", "pyatspi", "dbus", "cairo", "unrelated"):
            (packages / name).mkdir()
        (packages / "_dbus_bindings.cpython-312-x86_64-linux-gnu.so").touch()
        (packages / "PyGObject-3.48.2.egg-info").mkdir()
        (packages / "unrelated-1.0.dist-info").mkdir()
        build._linux_inputs(self.root, packages)
        self.assertEqual({p.name for p in (self.root / "bindings").iterdir()},
                         {"gi", "pyatspi", "dbus", "cairo", "PyGObject-3.48.2.egg-info",
                          "_dbus_bindings.cpython-312-x86_64-linux-gnu.so"})
        script = self.root / "linux_entry.py"
        # Normal launches must still work when the optional marker cannot load.
        desktop = SimpleNamespace(main=Mock(return_value=0), _streams=Mock())
        modules = {"desktop_entry": desktop, "multiprocessing": Mock(), "cloudy_portable": None}
        for args, flag in (([], "1"), (["--doctor"], "1"), (["--smoke-file", "proof"], "")):
            with (patch.dict(sys.modules, modules), patch.object(sys, "argv", [str(script), *args]),
                  patch.dict(os.environ, CLOUDY_CHECK_X11=flag), self.assertRaises(SystemExit) as exit_):
                runpy.run_path(str(script), run_name="__main__")
            self.assertEqual(exit_.exception.code, 0)
            desktop.main.assert_called_with(args)

    @unittest.skipIf(os.name == "nt", "Unix archive mode")
    def test_desktop_and_voice_success_without_frozen_x11_check_cannot_publish(self):
        with self.assertRaisesRegex(RuntimeError, "X11 background"):
            self._simulate("linux", missing_x11=True)
        with self.assertRaisesRegex(RuntimeError, "X11 marker"):
            self._simulate("linux", missing_marker=True)
        self.assertFalse((self.root / "dist").exists())

    def test_frozen_marker_requires_bundled_module_and_shape_symbols_without_drawing(self):
        names = ("xcb_shape_query_version", "xcb_shape_query_version_reply", "xcb_shape_get_rectangles",
                 "xcb_shape_get_rectangles_reply", "xcb_shape_rectangles_checked")
        shape = SimpleNamespace(**{name: Mock(side_effect=AssertionError("native call")) for name in names})
        marker = SimpleNamespace(__file__=str(self.root / "cloudy_portable/linux_marker.py"),
                                 _library=Mock(return_value=shape), show=Mock(side_effect=AssertionError("draw")))
        with (patch.dict(sys.modules, {"cloudy_portable": SimpleNamespace(linux_marker=marker)}),
              patch.object(sys, "_MEIPASS", str(self.root), create=True)):
            build._check_x11_marker()
            marker._library.assert_called_once_with("libxcb-shape.so.0")
            for name in names:
                with (self.subTest(name=name), patch.object(shape, name, None),
                      self.assertRaisesRegex(RuntimeError, name)):
                    build._check_x11_marker()
            for field, value in (("__file__", str(CI / "host.py")), ("show", None)):
                with patch.object(marker, field, value), self.assertRaises(RuntimeError):
                    build._check_x11_marker()
            marker._library.side_effect = RuntimeError("missing-libxcb-shape.so.0")
            with self.assertRaisesRegex(RuntimeError, "missing-libxcb-shape"):
                build._check_x11_marker()

    @unittest.skipIf(os.name == "nt", "Unix archive mode")
    def test_missing_native_library_cannot_be_masked_by_an_installed_system_copy(self):
        binary = self.root / "output/Cloudy/Cloudy"
        _binary(binary, "linux")
        with self.assertRaisesRegex(RuntimeError, "libatspi"):
            build.package("linux", self.root, "missing.tar.gz")

    def test_background_smoke_rejects_host_bindings_typelibs_and_missing_bus(self):
        gi = Mock()
        gi.__file__ = str(self.root / "gi/__init__.py")
        gi._gi.__file__ = str(self.root / "gi/_gi.so")
        repository = gi._gi.Repository.get_default.return_value
        for name in ("Atspi", "Gtk"):
            (self.root / name).touch()
        repository.get_typelib_path.side_effect = lambda name: str(self.root / name)
        gtk = Mock()
        gtk.get_major_version.return_value = 3
        gtk.init_check.return_value = (True, [])
        atspi = Mock()
        atspi.get_desktop_count.return_value = 1
        api, background = Mock(), Mock()
        api.__file__ = str(self.root / "pyatspi/__init__.py")
        background._api.return_value = api
        modules = {"gi": gi, "gi.repository": SimpleNamespace(Atspi=atspi, Gtk=gtk),
                   "cloudy_portable": SimpleNamespace(linux_background=background,
                                                      gui=SimpleNamespace(_editor_api=lambda: background))}
        with patch.dict(sys.modules, modules), patch.object(sys, "_MEIPASS", str(self.root), create=True):
            build._check_x11()
            background.targets.assert_not_called()
            background.append.assert_not_called()
            with patch.object(api, "__file__", str(CI / "host.py")), self.assertRaises(RuntimeError):
                build._check_x11()
            with patch.object(repository, "get_typelib_path", return_value=str(CI / "native.py")), \
                    self.assertRaises(RuntimeError):
                build._check_x11()
            api.Registry.getDesktop.return_value = None
            with self.assertRaises(RuntimeError):
                build._check_x11()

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
                    patch.object(entry, "_imports") as imports, patch.object(build.subprocess, "run",
                        return_value=SimpleNamespace(stdout=f"{build._X11_OK}\n{build._MARKER_OK}\n".encode()))):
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

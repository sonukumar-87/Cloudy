"""Build and smoke-test the native preview on its target OS with Python 3.12."""

from __future__ import annotations

import hashlib
import inspect
import json
import os
from pathlib import Path
import platform
import re
import runpy
import struct
import subprocess
import sys
import tarfile
import tempfile


CI = Path(__file__).resolve().parent
# Isolated Python (-I) omits the script directory from sys.path.
require_desktop = runpy.run_path(str(CI / "desktop_entry.py"))["require_desktop"]
PORTABLE = CI.parent
ROOT = PORTABLE.parent
DIST = CI / "dist"
VERSION = "0.1.0-preview.5"
_WINDOWS_VERSION_FILE = "Cloudy.version.txt"
NOTICES = ("LICENSE", "LICENSE-MIT", "LICENSE-APACHE", "THIRD_PARTY.md",
           "tools/local-speech/NOTICE.md")
METADATA = ("numpy", "onnxruntime", "onnx-asr", "sounddevice", "websocket-client", "Pillow", "pystray")
_X11_OK = "Cloudy frozen X11 background dependencies verified"
_MARKER_OK = "Cloudy frozen X11 marker dependencies verified"
_GI_LIBRARIES = {"Atspi-2.0": "libatspi.so.0", "Gtk-3.0": "libgtk-3.so.0"}


def _check_x11():
    """Runs inside the extracted application, after PyInstaller's GI runtime hook."""
    from pathlib import Path
    import sys
    import gi
    gi.require_version("Atspi", "2.0")
    gi.require_version("Gtk", "3.0")
    from gi.repository import Atspi, Gtk
    from cloudy_portable import gui, linux_background

    if gui._editor_api() is not linux_background:
        raise RuntimeError("Missing X11 background adapter")
    api = linux_background._api()  # Includes the production X11 session guard.
    root = Path(sys._MEIPASS).resolve()
    for module in (gi, gi._gi, api):
        if not Path(module.__file__).resolve().is_relative_to(root):
            raise RuntimeError("Background module resolved outside the bundle")
    repository = gi._gi.Repository.get_default()
    for name in ("Atspi", "Gtk"):
        path = Path(repository.get_typelib_path(name)).resolve()
        if not path.is_relative_to(root) or not path.is_file():
            raise RuntimeError(f"Missing bundled {name} typelib")
    # Query only the root of the private CI bus. Never enumerate or edit documents.
    if (Gtk.get_major_version() != 3 or not Gtk.init_check([])[0]
            or Atspi.get_desktop_count() < 1 or api.Registry.getDesktop(0) is None):
        raise RuntimeError("GTK or AT-SPI unavailable on the disposable display")


def _check_x11_marker():
    """Resolve the marker's optional system library without opening a display."""
    from pathlib import Path
    import sys
    from cloudy_portable import linux_marker

    if (not Path(linux_marker.__file__).resolve().is_relative_to(Path(sys._MEIPASS).resolve())
            or not callable(getattr(linux_marker, "show", None))):
        raise RuntimeError("Missing bundled X11 marker")
    shape = linux_marker._library("libxcb-shape.so.0")
    for symbol in ("xcb_shape_query_version", "xcb_shape_query_version_reply", "xcb_shape_get_rectangles",
                   "xcb_shape_get_rectangles_reply", "xcb_shape_rectangles_checked"):
        if not callable(getattr(shape, symbol, None)):
            raise RuntimeError(f"Missing X11 marker symbol {symbol}")


def _linux_inputs(work, packages=Path("/usr/lib/python3/dist-packages")):
    # Ubuntu 24.04 and setup-python both use the CPython 3.12 x64 ABI. Expose
    # just these distro bindings to analysis, never all of dist-packages.
    bindings = work / "bindings"
    bindings.mkdir()
    for name in ("gi", "pyatspi", "dbus", "cairo"):
        source = packages / name
        if not source.is_dir():
            raise RuntimeError(f"Missing Ubuntu Python package {name}")
        (bindings / name).symlink_to(source, target_is_directory=True)
    # PyInstaller's GI hook asks importlib.metadata for the PyGObject
    # version. Ubuntu installs that record beside gi, outside its folder.
    records = [p for p in packages.iterdir() if p.name.lower().startswith("pygobject-")
               and p.suffix in (".egg-info", ".dist-info")]
    if len(records) != 1:
        raise RuntimeError("Expected one Ubuntu PyGObject metadata record")
    record = records[0]
    (bindings / record.name).symlink_to(record, target_is_directory=record.is_dir())
    for extension in packages.glob("_dbus*_bindings*.so"):
        (bindings / extension.name).symlink_to(extension)

    # Use an ordinary entry script so PyInstaller has installed its GI search
    # paths before importing the dynamic namespaces. Keep normal launches lazy.
    (work / "linux_entry.py").write_text(
        "import multiprocessing, os, sys\nfrom desktop_entry import main, _streams\n\n"
        + inspect.getsource(_check_x11) + "\n"
        + inspect.getsource(_check_x11_marker) + "\n"
        "if __name__ == '__main__':\n"
        "    _streams()\n"
        "    multiprocessing.freeze_support()\n"
        "    if sys.argv[1:2] == ['--smoke-file'] and os.environ.pop('CLOUDY_CHECK_X11', '') == '1':\n"
        "        _check_x11()\n"
        f"        print({_X11_OK!r}, flush=True)\n"
        "        _check_x11_marker()\n"
        f"        print({_MARKER_OK!r}, flush=True)\n"
        "    sys.exit(main(sys.argv[1:]))\n", encoding="utf-8")


def artifact_name(system, machine, bits):
    if bits != 64 or machine.lower() not in ("amd64", "x86_64") or system not in ("linux", "win32"):
        raise RuntimeError("Use native x64 Windows or Linux with 64-bit Python")
    suffix = "windows-x64.exe" if system == "win32" else "linux-x64.tar.gz"
    return f"Cloudy-{VERSION}-{suffix}"


def _windows_version():
    """Use the preview number as the fourth Windows version word."""
    from PyInstaller.utils.win32 import versioninfo as vi

    match = re.fullmatch(r"([0-9]+)\.([0-9]+)\.([0-9]+)(?:-preview\.([0-9]+))?", VERSION)
    if not match:
        raise ValueError("Invalid Windows release version")
    numbers = tuple(int(part) for part in match.groups("0"))
    if max(numbers) > 0xFFFF:
        raise ValueError("Windows version components must fit in 16 bits")
    flags = 0x2 if match[4] is not None else 0  # VS_FF_PRERELEASE
    fields = {
        "ProductName": "Cloudy", "FileDescription": "Cloudy Desktop Assistant",
        "InternalName": "Cloudy", "OriginalFilename": "Cloudy.exe",
        "FileVersion": VERSION, "ProductVersion": VERSION,
    }
    # The Unicode string table and translation must use the same language and code page.
    table = vi.StringTable("040904B0", [vi.StringStruct(key, value) for key, value in fields.items()])
    return vi.VSVersionInfo(
        ffi=vi.FixedFileInfo(filevers=numbers, prodvers=numbers, flags=flags),
        kids=[vi.StringFileInfo([table]), vi.VarFileInfo([vi.VarStruct("Translation", [1033, 1200])])])


def _check_windows_version(path):
    from PyInstaller.utils.win32 import versioninfo

    # Load the renamed EXE as data. Compare the full resource, including both
    # fixed versions and the strings Explorer displays, before running it.
    actual = versioninfo.read_version_info_from_executable(str(path))
    if actual is None or actual.toRaw() != _windows_version().toRaw():
        raise RuntimeError("Missing or incorrect Cloudy version resource")


def command(system, work):
    windows = system == "win32"
    entry = CI / "desktop_entry.py"
    mark = ROOT / "App" / "Resources" / "CloudMark.png"
    args = [sys.executable, "-IB", "-m", "PyInstaller", "--noconfirm", "--noupx",
            "--name", "Cloudy", "--paths", str(PORTABLE), "--specpath", str(work),
            "--workpath", str(work / "build"), "--distpath", str(work / "output")]
    if windows:
        args += ["--onefile", "--windowed", "--icon", str(mark),
                 "--version-file", str(work / _WINDOWS_VERSION_FILE),
                 "--hidden-import", "pystray._win32", "--collect-binaries", "_sounddevice_data"]
    else:
        entry = work / "linux_entry.py"
        args += ["--onedir", "--hidden-import", "pystray._xorg", "--collect-submodules", "Xlib"]
        args += ["--paths", str(CI), "--paths", str(work / "bindings"),
                 "--hidden-import", "gi._gi", "--hidden-import", "gi.repository.Gtk",
                 "--hidden-import", "gi.repository.Atspi", "--collect-submodules", "pyatspi"]
        # Dynamic GI namespaces can otherwise be satisfied by the build host.
        lib = Path("/usr/lib/x86_64-linux-gnu")
        for namespace, soname in _GI_LIBRARIES.items():
            args += ["--add-data", f"{lib}/girepository-1.0/{namespace}.typelib:gi_typelibs",
                     "--add-binary", f"{lib}/{soname}:."]

    # Keep resources beside the package, as expected by gui._mark(). Never
    # collect the checkout, the user's model cache or ONNX Runtime datasets.
    data = [(mark, "cloudy_portable"), (PORTABLE / "docs" / "voice.md", "docs")]
    data.extend((ROOT / name, Path(name).parent.as_posix()) for name in NOTICES)
    for source, dest in data:
        if source.is_symlink() or not source.is_file() or not source.stat().st_size:
            raise RuntimeError(f"Missing desktop resource {source.name}")
        args += ["--add-data", f"{source}{os.pathsep}{dest}"]
    for module in ("cloudy_portable.__main__", "tkinter.ttk", "tkinter.font", "PIL.ImageTk",
                   "PIL.ImageGrab", "websocket", "sounddevice", "_sounddevice", "_cffi_backend",
                   "onnxruntime.capi.onnxruntime_pybind11_state"):
        args += ["--hidden-import", module]
    for name in METADATA:
        args += ["--copy-metadata", name]
    # Include the library's own frontend/resampling assets. Parakeet weights
    # are installed separately by the user and are never a build input.
    args += ["--collect-submodules", "onnx_asr", "--collect-data", "onnx_asr",
             "--collect-binaries", "onnxruntime", str(entry)]
    return args


def check_binary(path, system):
    if path.is_symlink() or not path.is_file():
        raise RuntimeError("Missing desktop executable")
    with path.open("rb") as handle:
        header = handle.read(64)
        if system == "win32":
            # PE32+ AMD64 and IMAGE_SUBSYSTEM_WINDOWS_GUI, even in a CI shell.
            if len(header) == 64 and header.startswith(b"MZ"):
                handle.seek(int.from_bytes(header[60:64], "little"))
                pe = handle.read(94)
                if (pe.startswith(b"PE\0\0\x64\x86") and pe[24:26] == b"\x0b\x02"
                        and pe[92:94] == b"\x02\0"):
                    return
        elif (header.startswith(b"\x7fELF\x02\x01") and header[18:20] == b"\x3e\0"
              and path.stat().st_mode & 0o111):
            return
    raise RuntimeError("Unexpected executable architecture, permissions or console subsystem")


def package(system, work, name):
    artifact = work / name
    output = work / "output"
    if system == "win32":
        (output / "Cloudy.exe").rename(artifact)
        executable = artifact
    else:
        folder = output / "Cloudy"
        check_binary(folder / "Cloudy", system)
        with tarfile.open(artifact, "w:gz") as archive:
            archive.add(folder, arcname="Cloudy")
        # Exercise the delivered layout, including native library symlinks.
        unpacked = work / "unpacked"
        with tarfile.open(artifact, "r:gz") as archive:
            archive.extractall(unpacked, filter="data")
        executable = unpacked / "Cloudy" / "Cloudy"
        internal = executable.parent / "_internal"
        for namespace, soname in _GI_LIBRARIES.items():
            for resource in (internal / soname, internal / "gi_typelibs" / (namespace + ".typelib")):
                if not resource.resolve().is_relative_to(internal) or not resource.is_file():
                    raise RuntimeError(f"Missing frozen Linux dependency {resource.name}")
    check_binary(executable, system)
    if system == "win32":
        _check_windows_version(executable)
    return artifact, executable


def smoke(system, executable, proof):
    env = os.environ.copy()
    for key in ("PYTHONPATH", "PYTHONHOME", "OPENAI_API_KEY", "OPENROUTER_API_KEY"):
        env.pop(key, None)
    env.update(HF_HUB_OFFLINE="1", HF_HUB_DISABLE_TELEMETRY="1",
               PYSTRAY_BACKEND="win32" if system == "win32" else "xorg")
    # Test from outside the source tree's import path. Windowed Windows
    # binaries need the proof file even if their console output is empty.
    run = dict(cwd=proof.parent, env=env, stdin=subprocess.DEVNULL, check=True, timeout=120)
    subprocess.run([str(executable), "--doctor"], **run)
    args = [str(executable), "--smoke-file", str(proof)]
    if system == "linux":
        for key in ("AT_SPI_BUS_ADDRESS", "DBUS_SESSION_BUS_ADDRESS", "GI_TYPELIB_PATH",
                    "NO_AT_BRIDGE", "GTK_PATH"):
            env.pop(key, None)
        env.update(CLOUDY_CHECK_X11="1", GDK_BACKEND="x11", GSETTINGS_BACKEND="memory")
        result = subprocess.run(["dbus-run-session", "--", *args], stdout=subprocess.PIPE, **run)
        lines = result.stdout.splitlines()
        if _X11_OK.encode() not in lines:
            raise RuntimeError("Missing frozen X11 background proof")
        if _MARKER_OK.encode() not in lines:
            raise RuntimeError("Missing frozen X11 marker proof")
    else:
        subprocess.run(args, **run)
    report = json.loads(proof.read_text(encoding="utf-8"))
    require_desktop(system, report.get("doctor", {}).get("desktop"))
    if (report.get("platform") != system
            or not all(report.get(k) is True for k in ("ok", "frozen", "setup", "guide", "voice_dependencies"))
            or not all(report.get("versions", {}).get(name) for name in METADATA)):
        raise RuntimeError("Incomplete frozen setup proof")
    if system == "linux":
        report["x11_background_dependencies"] = True
        report["x11_marker_dependencies"] = True
        proof.write_text(json.dumps(report, sort_keys=True) + "\n", encoding="utf-8")
        print(_X11_OK)
        print(_MARKER_OK)


def build():
    system = sys.platform
    name = artifact_name(system, platform.machine(), struct.calcsize("P") * 8)
    with tempfile.TemporaryDirectory(prefix="desktop-", dir=CI) as scratch:
        work = Path(scratch)
        if system == "linux":
            _linux_inputs(work)
        elif system == "win32":
            (work / _WINDOWS_VERSION_FILE).write_text(str(_windows_version()), encoding="utf-8")
        env = dict(os.environ, PYINSTALLER_CONFIG_DIR=str(work / "cache"))
        subprocess.run(command(system, work), cwd=PORTABLE, env=env, check=True)
        artifact, executable = package(system, work, name)
        proof = work / (name + ".smoke.json")
        smoke(system, executable, proof)
        with artifact.open("rb") as handle:
            digest = hashlib.file_digest(handle, "sha256").hexdigest()
        checksum = work / (name + ".sha256")
        checksum.write_text(f"{digest}  {name}\n", encoding="ascii", newline="\n")
        DIST.mkdir(exist_ok=True)
        for path in (artifact, proof, checksum):
            path.replace(DIST / path.name)
        print(f"Verified {DIST / name}\nSHA-256 {digest}")


if __name__ == "__main__":
    build()

"""Build and smoke-test the native preview on its target OS with Python 3.12."""

from __future__ import annotations

import hashlib
import json
import os
from pathlib import Path
import platform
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
NOTICES = ("LICENSE", "LICENSE-MIT", "LICENSE-APACHE", "THIRD_PARTY.md",
           "tools/local-speech/NOTICE.md")
METADATA = ("numpy", "onnxruntime", "onnx-asr", "sounddevice", "websocket-client", "Pillow", "pystray")


def artifact_name(system, machine, bits):
    if bits != 64 or machine.lower() not in ("amd64", "x86_64") or system not in ("linux", "win32"):
        raise RuntimeError("Use native x64 Windows or Linux with 64-bit Python")
    suffix = "windows-x64.exe" if system == "win32" else "linux-x64.tar.gz"
    return f"Cloudy-{VERSION}-{suffix}"


def command(system, work):
    windows = system == "win32"
    mark = ROOT / "App" / "Resources" / "CloudMark.png"
    args = [sys.executable, "-IB", "-m", "PyInstaller", "--noconfirm", "--noupx",
            "--name", "Cloudy", "--paths", str(PORTABLE), "--specpath", str(work),
            "--workpath", str(work / "build"), "--distpath", str(work / "output")]
    if windows:
        args += ["--onefile", "--windowed", "--icon", str(mark),
                 "--hidden-import", "pystray._win32", "--collect-binaries", "_sounddevice_data"]
    else:
        args += ["--onedir", "--hidden-import", "pystray._xorg", "--collect-submodules", "Xlib"]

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
             "--collect-binaries", "onnxruntime", str(CI / "desktop_entry.py")]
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
    check_binary(executable, system)
    return artifact, executable


def smoke(system, executable, proof):
    env = os.environ.copy()
    for key in ("PYTHONPATH", "PYTHONHOME", "OPENAI_API_KEY", "OPENROUTER_API_KEY"):
        env.pop(key, None)
    env.update(HF_HUB_OFFLINE="1", HF_HUB_DISABLE_TELEMETRY="1",
               PYSTRAY_BACKEND="win32" if system == "win32" else "xorg")
    # Test from outside the source tree's import path. Windowed Windows
    # binaries need the proof file even if their console output is empty.
    for args in (["--doctor"], ["--smoke-file", str(proof)]):
        subprocess.run([str(executable), *args], cwd=proof.parent, env=env,
                       stdin=subprocess.DEVNULL, check=True, timeout=120)
    report = json.loads(proof.read_text(encoding="utf-8"))
    require_desktop(system, report.get("doctor", {}).get("desktop"))
    if (report.get("platform") != system
            or not all(report.get(k) is True for k in ("ok", "frozen", "setup", "guide", "voice_dependencies"))
            or not all(report.get("versions", {}).get(name) for name in METADATA)):
        raise RuntimeError("Incomplete frozen setup proof")


def build():
    system = sys.platform
    name = artifact_name(system, platform.machine(), struct.calcsize("P") * 8)
    with tempfile.TemporaryDirectory(prefix="desktop-", dir=CI) as scratch:
        work = Path(scratch)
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

"""Run the native input probe and Tk lifecycle and setup checks on a fresh hosted runner."""

from contextlib import contextmanager
import os
from pathlib import Path
import subprocess
import sys
import time
import traceback
import unittest


@contextmanager
def _window_manager():
    # Invoked only inside xvfb-run on the hosted Ubuntu VM.
    if not os.environ.get("DISPLAY", "").startswith(":") or not os.environ.get("XAUTHORITY"):
        raise RuntimeError("private Xvfb display required")
    os.environ.pop("WAYLAND_DISPLAY", None)
    os.environ.pop("WAYLAND_SOCKET", None)
    os.environ["XDG_SESSION_TYPE"] = "x11"
    manager = subprocess.Popen(["openbox", "--sm-disable"], stdin=subprocess.DEVNULL)
    try:
        deadline = time.monotonic() + 10
        while manager.poll() is None and time.monotonic() < deadline:
            prop = subprocess.run(["xprop", "-root", "_NET_SUPPORTING_WM_CHECK"],
                                  stdout=subprocess.PIPE, timeout=2, check=True)
            if b"window id #" in prop.stdout:
                break
            time.sleep(0.1)
        else:
            raise RuntimeError("Openbox did not initialize on Xvfb")
        yield
    finally:
        if manager.poll() is None:
            manager.terminate()
            try:
                manager.wait(timeout=3)
            except subprocess.TimeoutExpired:
                manager.kill()
                manager.wait()


class _NativeResult(unittest.TextTestResult):
    """A failed hosted run should identify the fixture without sharing its data."""

    def _notice(self, test, err):
        category, _, tb = err
        root = Path(__file__).resolve().parents[1]
        sites = []
        for frame, number in traceback.walk_tb(tb):
            here = Path(frame.f_code.co_filename).resolve()
            if here.is_relative_to(root) and here.stem.isidentifier():
                sites.append(f"{here.name} line {number}")
        label = test.__class__.__name__
        name = category.__name__
        if not (label.isidentifier() and name.isidentifier()):
            return
        trail = " -> ".join(sites[-4:]) or "outside the preview"
        print(f"::error::{label} {name} at {trail}", flush=True)

    def addError(self, test, err):
        self._notice(test, err)
        super().addError(test, err)

    def addFailure(self, test, err):
        self._notice(test, err)
        super().addFailure(test, err)

    def addSubTest(self, test, subtest, err):
        if err is not None:
            self._notice(test, err)
        super().addSubTest(test, subtest, err)


def _offline():
    # Give the public job the same content-free failure locations as the
    # native desktop checks. Keep the desktop opt-in out of this phase.
    if os.environ.get("CLOUDY_PORT_SMOKE") == "1":
        raise RuntimeError("run the offline phase without desktop access")
    loader = unittest.TestLoader()
    suite = loader.discover(str(Path(__file__).resolve().parents[1] / "tests"))
    if not suite.countTestCases():
        raise RuntimeError("empty offline suite")
    result = unittest.TextTestRunner(verbosity=2, resultclass=_NativeResult).run(suite)
    if loader.errors or not result.wasSuccessful():
        raise SystemExit(1)


def _run(module, case, folder="tests"):
    loader = unittest.TestLoader()
    loader.testNamePatterns = [f"*.{case}.*"]
    suite = loader.discover(str(Path(__file__).resolve().parents[1] / folder), pattern=module)
    if loader.errors or suite.countTestCases() != 1:
        raise RuntimeError(f"expected exactly one native test in {module}")
    result = unittest.TextTestRunner(verbosity=2, resultclass=_NativeResult).run(suite)
    if not result.wasSuccessful():
        raise SystemExit(1)
    if result.skipped:
        if (sys.platform != "win32" or case != "NativeSmoke"
                or "no input desktop" not in result.skipped[0][1]):
            raise RuntimeError("unexpected native smoke skip")
        print("::error::Windows has no interactive desktop. Re-run on an interactive hosted VM.")
        outcome = "Skipped input and GUI lifecycle because the VM had no interactive Windows desktop"
    else:
        outcome = "Passed on a disposable target"
    if summary := os.environ.get("GITHUB_STEP_SUMMARY"):
        with open(summary, "a", encoding="utf-8") as output:
            output.write(f"**{case}** {outcome}\n")
    if result.skipped:
        raise RuntimeError("no interactive desktop for required native checks")


_CONTROLS = (
    ("test_native_desktop_sequence.py", "GuiLifecycleSmoke"),
    ("first_run.py", "FirstRunSmoke", "ci"),
    ("voice_options.py", "VoiceOptionsSmoke", "ci"),
)
_WINDOWS_CHECKS = {
    "editor": (("test_windows.py", "NativeSmoke"),),
    "controls": (*_CONTROLS, ("test_windows_marker.py", "MarkerSmoke")),
    "background": (("test_windows_background.py", "NativeBackground"),
                   ("native_background.py", "WindowsParallelBackground", "ci")),
}


def _checks(module, case):
    # The Windows input probe also establishes whether this VM has a desktop.
    _run(module, case)
    controls = _WINDOWS_CHECKS["controls"] if sys.platform == "win32" else (
        *_CONTROLS, ("test_linux_marker.py", "MarkerSmoke"))
    for check in controls:
        _run(*check)
    if sys.platform == "win32":
        for check in _WINDOWS_CHECKS["background"]:
            _run(*check)
    else:
        _run("native_background.py", "LinuxParallelBackground", "ci")


def main(phase=None):
    if os.environ.get("CLOUDY_PORT_SMOKE") != "1" or os.environ.get("RUNNER_ENVIRONMENT") != "github-hosted":
        raise RuntimeError("hosted runner and explicit smoke opt-in required")
    if phase == "package" and sys.platform == "linux":
        with _window_manager():
            subprocess.run([sys.executable, "-IB", str(Path(__file__).with_name("build_desktop.py"))],
                           check=True)
    elif phase is not None:
        if sys.platform != "win32" or phase not in _WINDOWS_CHECKS:
            raise RuntimeError("unsupported native check")
        for check in _WINDOWS_CHECKS[phase]:
            _run(*check)
    elif sys.platform == "linux":
        with _window_manager():
            _checks("test_linux.py", "LinuxSmoke")
    elif sys.platform == "win32":
        _checks("test_windows.py", "NativeSmoke")
    else:
        raise RuntimeError("unsupported runner")


if __name__ == "__main__":
    if len(sys.argv) > 2:
        raise SystemExit("Use a single hosted desktop phase.")
    if sys.argv[1:] == ["offline"]:
        _offline()
    else:
        main(sys.argv[1] if len(sys.argv) == 2 else None)

"""Run the native input probe and Tk lifecycle check on a fresh hosted runner."""

from contextlib import contextmanager
import os
from pathlib import Path
import subprocess
import sys
import time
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


def _run(module, case):
    loader = unittest.TestLoader()
    loader.testNamePatterns = [f"*.{case}.*"]
    suite = loader.discover(str(Path(__file__).resolve().parents[1] / "tests"), pattern=module)
    if loader.errors or suite.countTestCases() != 1:
        raise RuntimeError(f"expected exactly one native test in {module}")
    result = unittest.TextTestRunner(verbosity=2).run(suite)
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


def _checks(module, case):
    # The Windows input probe also establishes whether this VM has a desktop.
    _run(module, case)
    _run("test_native_desktop_sequence.py", "GuiLifecycleSmoke")
    if sys.platform == "win32":
        _run("test_windows_background.py", "NativeBackground")


def main():
    if os.environ.get("CLOUDY_PORT_SMOKE") != "1" or os.environ.get("RUNNER_ENVIRONMENT") != "github-hosted":
        raise RuntimeError("hosted runner and explicit smoke opt-in required")
    if sys.platform == "linux":
        with _window_manager():
            _checks("test_linux.py", "LinuxSmoke")
    elif sys.platform == "win32":
        _checks("test_windows.py", "NativeSmoke")
    else:
        raise RuntimeError("unsupported runner")


if __name__ == "__main__":
    main()

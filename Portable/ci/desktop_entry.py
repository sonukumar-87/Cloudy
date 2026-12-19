"""Frozen Cloudy entry point. The ordinary CLI and setup still belong to the app."""

from __future__ import annotations

import io
import json
import os
from pathlib import Path
import sys
import time


_COMMON = ("active", "bounds", "launch", "shortcut", "type_text", "click", "scroll", "arrange")
_REQUIRED = {"linux": (*_COMMON, "session", "identity"), "win32": (*_COMMON, "open_web")}


def require_desktop(system, desktop):
    """Shared by the frozen check and the build's independent proof reader."""
    if system not in _REQUIRED or not isinstance(desktop, dict):
        raise RuntimeError("Missing desktop backend")
    missing = [key for key in _REQUIRED[system] if desktop.get(key) != "ok"]
    if missing:
        raise RuntimeError("Unavailable desktop capabilities: " + ", ".join(missing))


def _doctor(cli):
    from contextlib import redirect_stdout

    # Allow Openbox to publish EWMH or the runner's console to settle before
    # constructing Tk. Broken bindings and unknown sessions fail immediately.
    until = time.monotonic() + 8
    transient = {"no-ewmh", "unsupported-window-manager", "interactive-console-required"}
    while True:
        with redirect_stdout(io.StringIO()) as output:
            if cli.main(["--doctor"]) != 0:
                raise RuntimeError("Doctor failed")
        doctor = json.loads(output.getvalue())
        desktop = doctor.get("desktop")
        try:
            require_desktop(sys.platform, desktop)
        except RuntimeError:
            if (not isinstance(desktop, dict) or time.monotonic() >= until
                    or not transient.intersection(desktop.values())):
                raise
            time.sleep(0.2)
            continue
        return doctor


def _streams():
    # PyInstaller's Windows GUI bootloader has no console. Preserve any
    # working streams, including redirected output on Linux.
    for name, mode in (("stdin", "r"), ("stdout", "w"), ("stderr", "w")):
        if getattr(sys, name, None) is None:
            stream = open(os.devnull, mode, encoding="utf-8")
            setattr(sys, name, stream)
            if getattr(sys, f"__{name}__", None) is None:
                setattr(sys, f"__{name}__", stream)


def _imports():
    # PortAudio is initialized on import. Never enumerate devices, open a
    # stream, connect to a provider, or instantiate a recognizer here.
    from importlib.metadata import version
    import numpy
    import onnxruntime
    import onnx_asr
    import sounddevice
    import websocket
    import pystray
    from PIL import Image, ImageDraw, ImageGrab, ImageTk
    from cloudy_portable import live_input, openai_speech, replies, speech_options, voice

    onnxruntime.disable_telemetry_events()
    if not (callable(onnx_asr.load_model) and callable(sounddevice.RawInputStream)
            and callable(websocket.create_connection) and speech_options._has_transport()
            and callable(pystray.Icon) and "CPUExecutionProvider" in onnxruntime.get_available_providers()):
        raise RuntimeError("Missing frozen desktop components")
    root = Path(sys._MEIPASS)
    weights = {name for name in voice._FILES if name.endswith(".onnx")}
    if any(path.name in weights for path in root.rglob("*.onnx")):
        raise RuntimeError("Model weights must be installed separately")
    with Image.open(root / "cloudy_portable" / "CloudMark.png") as image:
        image.verify()
    for name in ("LICENSE", "LICENSE-MIT", "LICENSE-APACHE", "THIRD_PARTY.md",
                 "tools/local-speech/NOTICE.md"):
        if not (root / name).stat().st_size:
            raise RuntimeError("Missing credits")
    return {name: version(name) for name in ("numpy", "onnxruntime", "onnx-asr", "sounddevice",
                                              "websocket-client", "Pillow", "pystray")}


def _setup(adapter):
    import tkinter as tk
    from cloudy_portable.engine import Result
    from cloudy_portable.gui import _Preview

    class Preview(_Preview):
        result = None

        def _event(self, kind, owner, value):
            if kind == "done" and owner is self.current:
                self.result = value
            super()._event(kind, owner, value)

    class Root(tk.Tk):
        def readprofile(self, *args):
            pass  # Never load user startup scripts for a smoke run.

        def report_callback_exception(self, *args):
            errors.append(args[1])
            self.quit()

    errors = []
    root = Root()
    app = None
    try:
        # Use the real widgets without starting the system tray or choosing
        # Finish (which would persist the user's onboarding preference).
        app = Preview(root, adapter)
        stage = "setup"

        def ready(widget):
            return widget.winfo_viewable() and min(widget.winfo_width(), widget.winfo_height()) > 1

        def check():
            nonlocal stage
            if app.setup is None:
                if ready(app.entry) and ready(app.setup_button):
                    app.setup_button.invoke()
            elif app.voice_options is None:
                if ready(app.setup.tabs):
                    if app.setup.tabs.index("current") != 2:
                        app.setup.tabs.select(2)  # Listening
                    elif ready(app.setup.voice_options):
                        app.setup.voice_options.invoke()
            elif stage == "setup" and not app.setup.window.winfo_viewable() and ready(app.voice_options.apply_button):
                if (app.logo is None or app.mic is not None or app.listening or app.spoken_replies.is_playing
                        or app.current or app.pending or app.setup.installing or app.images.get()):
                    raise RuntimeError("Unexpected setup state")
                app.voice_options.close()
                stage = "guide"
            elif (stage == "guide" and not app.voice_options.window.winfo_viewable()
                  and all(ready(w) for w in (app.guide_choice, app.entry, app.run_button))):
                app.guide_choice.invoke()
                if (not app.guide.get() or app.provider != "native" or app.images.get()
                        or app.background_mode or app.entry.get()):
                    raise RuntimeError("Native Guide not ready")
                app.entry.insert(0, "New tab")
                app.run_button.invoke()
                # Tk dispatches the worker on a later event loop turn.
                if not app.current or not app.current.guide or app.current.images or app.current.target is not None:
                    raise RuntimeError("Expected one Guide job")
                stage = "result"
            elif stage == "result" and app.current is None:
                if (app.result != Result("guide", 0, 0, 0, "Use new tab") or app.pending
                        or app.output.get("1.0", "end-1c") != "Use new tab"):
                    raise RuntimeError("Native Guide failed")
                stage = "complete"
                root.quit()
                return
            root.after(30, check)

        root.after(20_000, root.quit)
        root.after_idle(check)
        root.mainloop()
        if errors:
            raise errors[0]
        if stage != "complete":
            raise RuntimeError(f"Timed out waiting for {stage}")
    finally:
        if app is None:
            root.destroy()
        elif not app.closed:
            app._close()


def _smoke(path, cli):
    if not getattr(sys, "frozen", False):
        raise RuntimeError("Proof requires the frozen application")
    doctor = _doctor(cli)
    if any(doctor["speech"].get(name) != "present" for name in ("numpy", "onnxruntime", "onnx-asr", "sounddevice")):
        raise RuntimeError("Incomplete speech installation")
    versions = _imports()
    _setup(cli.desktop())
    proof = {"ok": True, "frozen": True, "platform": sys.platform, "doctor": doctor,
             "setup": True, "guide": True, "voice_dependencies": True, "versions": versions}
    # Require a fresh proof and never overwrite an existing user file.
    with path.open("x", encoding="utf-8") as handle:
        json.dump(proof, handle, sort_keys=True)
        handle.write("\n")
    return 0


def main(argv):
    from cloudy_portable import __main__ as cli

    argv = list(argv)
    if argv[:1] == ["--smoke-file"]:
        if len(argv) != 2 or not argv[1] or argv[1].startswith("-"):
            return 2
        try:
            return _smoke(Path(argv[1]), cli)
        except Exception as exc:
            print(f"Cloudy smoke failed ({type(exc).__name__})", file=sys.stderr)
            return 1
    # Windows has no console for reviewing a plan or command outcome. Keep
    # the Linux CLI and its dedicated portal worker on the normal CLI path.
    if sys.platform == "win32" and argv not in ([], ["--no-welcome"], ["--doctor"]):
        return 2
    # A frozen executable is not an interpreter for Python helper scripts.
    if argv and argv[0] in ("-c", "-m", "-ISB", "--one-window", "--multiprocessing-fork"):
        return 2
    return cli.main(argv)


if __name__ == "__main__":
    _streams()
    import multiprocessing
    multiprocessing.freeze_support()
    sys.exit(main(sys.argv[1:]))

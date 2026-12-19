"""Optional spoken status replies. Imports no speech or audio backend at startup."""

from __future__ import annotations

import ntpath
import os
import shutil
import subprocess
import sys
import threading
import time
from typing import Callable


_HOSTED = ("gpt-realtime-2.1-mini", "gpt-realtime-2.1")
_RATE = 24_000
_OUTPUT_FORMAT = {"samplerate": _RATE, "channels": 1, "dtype": "int16"}
# Synchronous SAPI, SVSFIsNotXML. Only this constant is PowerShell source.
_SAPI = (
    "$ErrorActionPreference = 'Stop'; "
    "[Console]::InputEncoding = [System.Text.Encoding]::UTF8; "
    "$text = [Console]::In.ReadToEnd(); "
    "$speaker = New-Object -ComObject SAPI.SpVoice; "
    "[void]$speaker.Speak($text, 16)"
)


def _system_command() -> list[str]:
    if sys.platform == "win32":
        powershell = ntpath.join(os.environ.get("SystemRoot") or r"C:\Windows",
                                 r"System32\WindowsPowerShell\v1.0\powershell.exe")
        return [powershell, "-NoLogo", "-NoProfile", "-NonInteractive", "-Command", _SAPI]
    if sys.platform == "linux":
        # Own the synthesizer. Cancelling a shared speech-dispatcher queue
        # could interrupt other applications, including a screen reader.
        executable = shutil.which("espeak-ng")
        if executable:
            return [executable, "--stdin", "-b", "1"]  # UTF-8
    raise RuntimeError("System voice unavailable")


def _kill(process: subprocess.Popen) -> None:
    try:
        process.kill()
    except OSError:
        pass  # The child may already have exited. Only its worker waits for it.


def _play_pcm(sd, pcm: bytes, cancel: threading.Event) -> None:
    """Feed mono s16le in 20 ms blocks. Never stop another sounddevice stream."""
    if not isinstance(pcm, bytes) or not pcm or len(pcm) % 2:
        raise ValueError("Invalid audio")
    finished = threading.Event()
    offset = 0

    def fill(outdata, frames, timing, status):
        nonlocal offset
        size = frames * 2
        if cancel.is_set():
            outdata[:] = bytes(size)
            raise sd.CallbackAbort
        chunk = pcm[offset:offset + size]
        outdata[:] = chunk.ljust(size, b"\0")
        offset += len(chunk)
        if offset == len(pcm):
            raise sd.CallbackStop  # Drain the final buffer before reporting success.

    stream = sd.RawOutputStream(**_OUTPUT_FORMAT, blocksize=_RATE // 50, callback=fill,
                                finished_callback=finished.set)
    try:
        if cancel.is_set():
            return
        stream.start()
        deadline = time.monotonic() + len(pcm) / (2 * _RATE) + 5
        while not finished.is_set():
            if cancel.wait(0.02):
                stream.abort()
                return
            if time.monotonic() >= deadline:
                stream.abort()
                raise TimeoutError
        if offset != len(pcm):
            raise RuntimeError("Playback interrupted")
    finally:
        stream.close()


class Replies:
    """One replaceable status reply, including any pending synthesis.

    Call stop() before starting the mic and on quit. on_status receives one
    terminal message for a non-cancelled reply. Enqueue UI work from it.
    """

    def __init__(self):
        self._state = threading.Lock()
        self._output = threading.Lock()
        self._current: threading.Event | None = None
        self._process: subprocess.Popen | None = None

    @property
    def is_playing(self) -> bool:
        with self._state:
            return self._current is not None

    def _replace(self, new: threading.Event | None) -> None:
        with self._state:
            if self._current is not None:
                self._current.set()
            process, self._process = self._process, None
            self._current = new
        if process is not None:
            _kill(process)

    def stop(self) -> None:
        """Retire immediately. No waiting for synthesis, audio or a worker join."""
        self._replace(None)

    def play(self, text: str, model: str, voice: str, on_status: Callable[[str], None]) -> None:
        """Speak one printable line of up to 100 characters. System uses the default voice."""
        cancel = threading.Event()
        self._replace(cancel)
        try:
            threading.Thread(target=self._run, args=(text, model, voice, on_status, cancel),
                             name="CloudyReply", daemon=True).start()
        except RuntimeError:
            self._finish(cancel, on_status, "Could not start spoken reply.")

    def _system(self, text: str, cancel: threading.Event) -> None:
        command = _system_command()
        if cancel.is_set():
            return
        # Frozen Linux builds load their own libraries. The system voice
        # process must resolve its audio libraries against the host instead.
        env = None
        if sys.platform.startswith("linux") and getattr(sys, "frozen", False):
            env = os.environ.copy()
            original = env.pop("LD_LIBRARY_PATH_ORIG", None)
            if original:
                env["LD_LIBRARY_PATH"] = original
            else:
                env.pop("LD_LIBRARY_PATH", None)
        with subprocess.Popen(command, stdin=subprocess.PIPE, stdout=subprocess.DEVNULL,
                              stderr=subprocess.DEVNULL, shell=False, env=env,
                              creationflags=getattr(subprocess, "CREATE_NO_WINDOW", 0)) as process:
            with self._state:
                if self._current is cancel:
                    self._process = process
            try:
                if cancel.is_set():
                    return
                process.communicate(input=text.encode("utf-8"), timeout=30)
                if process.returncode:
                    raise RuntimeError("System voice failed")
            finally:
                if process.returncode is None:
                    _kill(process)

    def _run(self, text, model, voice, on_status, cancel):
        if cancel.is_set():
            return
        failure = "Spoken reply unavailable."
        try:
            if not text.strip() or len(text) > 100 or not text.isprintable():
                self._finish(cancel, on_status, "Use a single status line of up to 100 characters.")
                return
            if model == "system":
                failure = "System voice unavailable."
                with self._output:
                    self._system(text, cancel)
            elif model in _HOSTED:
                failure = "Audio output unavailable. No GPT reply requested. Check sounddevice and your default output."
                import sounddevice as sd

                if cancel.is_set():
                    return
                # Check the current default output on every reply before any paid request.
                # The actual stream stays closed until verified audio is ready.
                sd.check_output_settings(**_OUTPUT_FORMAT)
                failure = "OpenAI spoken reply unavailable."
                from .openai_speech import SpeechError, synthesize

                if cancel.is_set():
                    return
                try:
                    pcm = synthesize(text, model, voice, cancel)
                except SpeechError as error:
                    # Only the provider's fixed, displayable errors may reach the UI.
                    self._finish(cancel, on_status, str(error))
                    return
                # A provider may finish long after stop or a newer play. Only
                # serialize actual output, never wait for the old network call.
                if cancel.is_set():
                    return
                failure = "Could not play the spoken reply."
                with self._output:
                    if not cancel.is_set():
                        _play_pcm(sd, pcm, cancel)
            else:
                self._finish(cancel, on_status, "Unsupported spoken reply model.")
                return
        except Exception:
            self._finish(cancel, on_status, failure)
        else:
            self._finish(cancel, on_status, "Spoken reply finished.")

    def _finish(self, cancel, on_status, message):
        with self._state:
            if self._current is not cancel:
                return
            self._current = self._process = None
        try:
            on_status(message)
        except Exception:
            pass  # Never print callback arguments, exceptions or provider data.

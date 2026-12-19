"""Offline Cloudy voice input for Windows and Linux. Only --install-model uses HTTP."""

from __future__ import annotations

import argparse
from collections import deque
import hashlib
import importlib.util
import math
import os
from pathlib import Path
from queue import Empty, Full, Queue
import stat
import sys
import threading
import time
from typing import Callable

# The previous Mac revision disappeared upstream. These are still exactly
# the four files (and SHA-256 pins) from tools/setup-local-speech.
_REVISION = "676e7dfc730a954fba4463b3c03611ab513fa273"
_BASE = f"https://huggingface.co/istupakov/parakeet-tdt-0.6b-v3-onnx/resolve/{_REVISION}/"
_FILES = {
    "config.json": "7bca5613d27a6afbd685bc7fed04a216e75370c5e62db1d14dbd97bbdc8b29cd",
    "vocab.txt": "d58544679ea4bc6ac563d1f545eb7d474bd6cfa467f0a6e2c1dc1c7d37e3c35d",
    "decoder_joint-model.int8.onnx": "eea7483ee3d1a30375daedc8ed83e3960c91b098812127a0d99d1c8977667a70",
    "encoder-model.int8.onnx": "6139d2fa7e1b086097b277c7149725edbab89cc7c7ae64b23c741be4055aff09",
}
_STOP_SECONDS = 0.5
_RESTART_SECONDS = 5.0
_INPUT_TIMEOUT = 2.0
_INPUT = threading.Lock()  # A new picker selection can create a new Microphone.
_INPUT_RATES = (8000, 16000, 22050, 24000, 32000, 44100, 48000, 88200, 96000)


def _model_dir() -> Path:
    if sys.platform == "win32":
        root = Path(os.environ.get("LOCALAPPDATA") or Path.home() / "AppData/Local")
    else:
        root = Path(os.environ.get("XDG_DATA_HOME") or Path.home() / ".local/share")
    if not root.is_absolute():
        raise ValueError("Expected an absolute data directory")
    return root / "Cloudy" / "LocalSpeech" / "parakeet-v3-int8"


def _regular(path: Path) -> bool:
    info = path.lstat()
    return stat.S_ISREG(info.st_mode) and not (
        getattr(info, "st_file_attributes", 0) & stat.FILE_ATTRIBUTE_REPARSE_POINT
    )


def _present(folder: Path) -> bool:
    # The loader searches by pattern. Do not let it pick a different export.
    return (folder.resolve(strict=True) == folder
            and {p.name for p in folder.iterdir()} == _FILES.keys()
            and all(_regular(folder / name) for name in _FILES))


def doctor() -> dict[str, str]:
    """Cheap presence checks only. No imports of optional libraries or device access."""
    result = {}
    for name in ("sounddevice", "numpy", "onnx-asr", "onnxruntime"):
        try:
            found = importlib.util.find_spec(name.replace("-", "_"))
            result[name] = "present" if found else "missing"
        except (ImportError, OSError, RuntimeError, ValueError):
            result[name] = "unavailable"
    try:
        result["model"] = "present (unchecked)" if _present(_model_dir()) else "incomplete"
    except FileNotFoundError:
        result["model"] = "missing"
    except (OSError, RuntimeError, ValueError):
        result["model"] = "unavailable"
    return result


def devices() -> list[tuple[int, str]]:
    """Enumerate input indices without opening a stream or changing defaults."""
    try:
        import sounddevice as sd

        return [(i, str(info["name"])) for i, info in enumerate(sd.query_devices())
                if info["max_input_channels"] > 0]
    except Exception:
        return []


def _matches(path: Path, cancel: threading.Event | None = None) -> bool:
    try:
        if not _regular(path):
            return False
        digest = hashlib.sha256()
        with path.open("rb") as source:
            for block in iter(lambda: source.read(1024 * 1024), b""):
                if cancel is not None and cancel.is_set():
                    return False
                digest.update(block)
        return digest.hexdigest() == _FILES[path.name]
    except FileNotFoundError:
        return False


def _install_model() -> None:
    import tempfile
    from urllib.parse import urlsplit
    from urllib.request import HTTPRedirectHandler, build_opener

    class HTTPSRedirect(HTTPRedirectHandler):
        def redirect_request(self, req, fp, code, msg, headers, newurl):
            if urlsplit(newurl).scheme != "https":
                raise ValueError("Unexpected redirect")
            return super().redirect_request(req, fp, code, msg, headers, newurl)

    folder = _model_dir()
    if folder.resolve() != folder:
        raise ValueError("Unexpected model directory")
    folder.mkdir(mode=0o700, parents=True, exist_ok=True)
    opener = build_opener(HTTPSRedirect())
    for name, expected in _FILES.items():
        path = folder / name
        if _matches(path):
            continue
        if path.is_symlink() or (path.exists() and not _regular(path)):
            raise ValueError("Unexpected model file")
        # Same volume for atomic replace. Interrupted downloads cannot be loaded.
        with tempfile.TemporaryDirectory(dir=folder.parent) as staging:
            candidate = Path(staging) / name
            digest = hashlib.sha256()
            limit = 700_000_000 if name.startswith("encoder") else 32_000_000
            with opener.open(_BASE + name, timeout=60) as source, candidate.open("xb") as dest:
                while block := source.read(1024 * 1024):
                    limit -= len(block)
                    if limit < 0:
                        raise ValueError("Model file exceeds size limit")
                    digest.update(block)
                    dest.write(block)
            if digest.hexdigest() != expected:
                raise ValueError("Model verification failed")
            candidate.replace(path)
    if not _present(folder):
        raise ValueError("Unexpected model contents")


class _ModelUnavailable(Exception):
    """Only a failed local file check should suggest installing weights."""


def _load_model(cancel: threading.Event):
    # Check the runtime before hashing hundreds of MB of local weights.
    import onnxruntime as ort
    import onnx_asr

    try:
        folder = _model_dir()
        if not _present(folder) or not all(_matches(folder / name, cancel) for name in _FILES):
            raise _ModelUnavailable
    except (OSError, RuntimeError, ValueError) as exc:
        raise _ModelUnavailable from exc

    if cancel.is_set():
        return None
    ort.disable_telemetry_events()
    options = ort.SessionOptions()
    options.intra_op_num_threads = 4
    options.inter_op_num_threads = 1
    options.add_session_config_entry("session.intra_op.allow_spinning", "0")
    options.log_severity_level = 3
    return onnx_asr.load_model(
        "nemo-conformer-tdt", path=folder, providers=["CPUExecutionProvider"],
        quantization="int8", sess_options=options,
    )


class _Endpoint:
    """One observation per 10 ms. Return (frames to decode, end of turn)."""

    _MINIMUM = 0.001
    _ONSET_FACTOR = 2.65

    def __init__(self):
        self.levels: list[float] = []
        self.onset = deque(maxlen=8)
        self.voiced = self.quiet = 0
        self.floor = 0.0013
        self.calibrated = False
        self.foreground = 0.0
        self.sustained = 0.0

    def _room_tail(self) -> int:
        # Like the Mac gate, compare a steady return to room noise with
        # sustained speech *before* the drop. The live envelope decays into
        # the pause and can otherwise keep the turn open indefinitely.
        # For weaker contrast use the Mac room ceiling and require a
        # longer, narrower band to avoid mistaking a sustained vowel for idle.
        for length, ratio, spread in ((25, 0.32, 1.6), (60, 0.45, 1.3)):
            if self.voiced < 12 + length - 1:
                continue
            tail = self.levels[-length:]
            if max(tail) > min(tail) * spread:
                continue
            typical = sum(tail) / length
            if length == 60 and typical >= 0.018:
                continue
            if typical <= self.sustained * ratio:
                self.floor = typical
                self.calibrated = True
                self.sustained = 0.0
                return length
        return 0

    def push(self, rms: float) -> tuple[int, bool]:
        self.levels.append(rms)
        confirmed = self.voiced >= 6
        # After identifying a steady room, a softer follow-up may only be
        # twice as loud. The initial threshold would absorb it into the floor.
        factor = 1.65 if confirmed or self.calibrated else self._ONSET_FACTOR
        threshold = max(self._MINIMUM, self.floor * factor, self.foreground * 0.08)
        # A fan that was already running at onset can be above the idle
        # threshold. Only learn a stable, substantially quieter trailing band.
        if confirmed and self.quiet == 0 and rms >= threshold:
            tail = self._room_tail()
            if tail:
                threshold = self.floor * 1.65
                self.quiet = tail - 1
                self.voiced -= self.quiet

        signal = rms >= threshold
        if not confirmed:
            # Brief unvoiced consonants can interrupt a fast onset. Require
            # six voiced windows in the last eight, counting no gaps as speech.
            self.onset.append(signal)
            # No earlier hit can contribute after three silent windows.
            # Release its mode snapshot even if more clicks follow.
            if not signal and not any(list(self.onset)[-3:]):
                self.onset.clear()
        if signal:
            self.voiced = self.voiced + 1 if confirmed else sum(self.onset)
            self.quiet = 0
            level = min(rms, 0.25)
            self.foreground += (level - self.foreground) * (0.28 if level > self.foreground else 0.01)
            # Nine hits in 120 ms let a word taper off without letting
            # an isolated click set the reference for the whole turn.
            if self.voiced >= 12:
                sustained = sorted(self.levels[-12:])[3]
                self.sustained = max(self.sustained, min(sustained, 0.25))
        else:
            self.floor += (rms - self.floor) * (0.18 if rms < self.floor else 0.045)
            # Reset only where changing the multiplier cannot raise the
            # onset threshold as the room gets quieter.
            if self.floor * self._ONSET_FACTOR <= self._MINIMUM:
                self.calibrated = False
            if not confirmed:
                self.voiced = 0
                self.foreground = 0.0
                del self.levels[:-18]  # 180 ms pre-roll
                return 0, False
            self.quiet += 1
            # Round the Mac's 295 ms up to a whole window. Longer speech
            # gets the full breath even when the decoder is still busy.
            if self.quiet >= (125 if self.voiced >= 250 else 30):
                count = len(self.levels) - self.quiet + 21 if self.voiced >= 12 else 0
                # Keep only unused quiet frames for a soft, immediate restart.
                keep = min(18, self.quiet - 21)
                del self.levels[:-keep]
                self.onset.clear()
                self.voiced = self.quiet = 0
                self.foreground = 0.0
                self.sustained = 0.0
                return count, True

        # Leave at least 1.5 s for the next piece. Never publish a partial
        # command at an inference boundary or split during a likely pause.
        if len(self.levels) >= 1050 and self.quiet < 10:
            cut = min(range(700, 900), key=self.levels.__getitem__)
            del self.levels[:cut]
            return cut, False
        return 0, False


def _meter(rms: float) -> float:
    return min(1.0, max(0.0, rms * 12.0))


class _InputIssue(RuntimeError):
    """Only fixed, safe messages from the capture loop reach the status line."""


class _IdleStall(_InputIssue):
    """An active stream had no frames and no speech in flight."""


def _input_identity(info):
    # PortAudio indices can be reused after a device change. Never retry
    # on an index alone or resolve the system default a second time.
    index, name, host = info.get("index"), info.get("name"), info.get("hostapi")
    if (type(index) is not int or index < 0 or not isinstance(name, str) or not name.strip()
            or type(host) is not int or host < 0):
        return None
    return index, name, host, info.get("max_input_channels"), info.get("default_samplerate")


def _start_input(sd, index, rate, channels, cancel):
    if cancel is not None and cancel.is_set():
        raise RuntimeError("Cancelled")
    stream = sd.InputStream(device=index, samplerate=int(rate), channels=channels, dtype="float32")
    try:
        actual = getattr(stream, "samplerate", None)
        if actual not in _INPUT_RATES:
            raise ValueError("Unsupported stream rate")
        if cancel is not None and cancel.is_set():
            raise RuntimeError("Cancelled")
        stream.start()
        return stream, int(actual)
    except Exception:
        stream.close()
        raise


def _open_input(sd, device, cancel=None):
    """Open and start a format on the selected input. Never consume a probe frame."""
    if device is not None and (type(device) is not int or device < 0):
        raise ValueError("Invalid input index")
    info = sd.query_devices(device, "input")
    index = info["index"]
    if type(index) is not int or index < 0 or (device is not None and index != device):
        raise ValueError("Selected input unavailable")
    native = info.get("default_samplerate")
    maximum = int(info["max_input_channels"])
    if maximum <= 0:
        raise ValueError("No input channels")
    # Keep the same input. Let onnx-asr's local resampler handle devices
    # that reject 16 kHz, notably Windows shared-mode endpoints.
    rates = dict.fromkeys((16000, native, 48000, 44100))
    for rate in rates:
        if rate not in _INPUT_RATES:
            continue
        # A mono request can succeed but silently expose only an unused first port.
        for channels in dict.fromkeys((min(maximum, 8), min(maximum, 2), 1)):
            if cancel is not None and cancel.is_set():
                raise RuntimeError("Cancelled")
            try:
                stream, actual = _start_input(sd, index, rate, channels, cancel)
            except (sd.PortAudioError, OSError, ValueError, RuntimeError):
                continue
            identity = _input_identity(info)
            retry = (identity, rate, channels) if identity is not None else None
            return stream, actual, retry
    raise ValueError("Unsupported input")


def _input_frame(data, size, np):
    # Use one physical channel. Averaging can cancel opposite polarities
    # or bury a single live port under several disconnected ones.
    if len(data.shape) != 2 or data.shape[0] != size or not 1 <= data.shape[1] <= 8:
        raise _InputIssue("Incomplete microphone input. Check the device and try again.")
    best = -1.0
    for channel in range(data.shape[1]):
        samples = data[:, channel]
        energy = float(np.dot(samples, samples))
        if not math.isfinite(energy) or energy < 0:
            raise _InputIssue("Invalid microphone input. Select another input or try again.")
        if energy > best:
            frame, best = samples, energy
    # Don't retain all the unused channels via a NumPy slice.
    return (frame.copy() if data.shape[1] > 1 else frame), math.sqrt(best / size)


class _Run:
    """All transient state, including cancellation, belongs to exactly one start."""

    def __init__(self):
        self.cancel = threading.Event()
        self.events = threading.Lock()
        self._state = threading.Lock()
        self.jobs = Queue(maxsize=12)
        self._turn = 0
        self._pending_turn = None
        self._dropping = False
        self.worker: threading.Thread | None = None
        self.capture: threading.Thread | None = None

    def submit(self, frames, rate, final, on_text=None) -> bool:
        """Return False once if this turn overflows the bounded queue."""
        with self._state:
            if self.cancel.is_set():
                return True
            turn = self._turn
            self._pending_turn = turn
            if final:
                self._turn += 1
            if self._dropping:
                self._dropping = not final
                return True
            try:
                self.jobs.put_nowait((turn, frames, rate, final, on_text))
            except Full:
                self._dropping = not final
                return False
            return True

    def finish_turn(self, turn):
        with self._state:
            if self._pending_turn == turn:
                self._pending_turn = None

    def idle(self):
        with self._state:
            return self._pending_turn is None and not self.cancel.is_set()

    def close(self) -> bool:
        # Never wait for a callback or native inference to drop queued input.
        with self._state:
            if self.cancel.is_set():
                return False
            self.cancel.set()
            while True:
                try:
                    self.jobs.get_nowait()
                except Empty:
                    return True

    def emit(self, callback, value):
        with self.events:
            if not self.cancel.is_set():
                callback(value)

    def fail(self, callback, message):
        with self.events:
            if not self.close():
                return
            try:
                callback(message)
            except Exception:
                pass  # Never write callback arguments or exceptions to stderr.


class Microphone:
    """Continuous local recognition. Callbacks run on workers and should return promptly.

    text_callback_for_turn runs on the capture thread at speech onset. Its
    returned callback receives the joined final text instead of on_text.
    """

    def __init__(self, on_text: Callable[[str], None], on_status: Callable[[str], None],
                 on_level: Callable[[float], None], device: int | None = None, *,
                 text_callback_for_turn: Callable[[], Callable[[str], None]] | None = None):
        self._on_text = on_text
        self._text_callback_for_turn = text_callback_for_turn
        self._on_status = on_status
        self._on_level = on_level
        self._device = device
        self._state = threading.Lock()
        self._engine = threading.Lock()
        self._input = _INPUT
        self._model = None
        self._run: _Run | None = None

    @property
    def is_running(self) -> bool:
        with self._state:
            return self._run is not None and not self._run.cancel.is_set()

    def start(self) -> None:
        with self._state:
            if self._run is not None and not self._run.cancel.is_set():
                return
            run = _Run()
            run.worker = threading.Thread(target=self._listen, args=(run,), daemon=True)
            run.worker.start()
            self._run = run

    def stop(self) -> None:
        deadline = time.monotonic() + _STOP_SECONDS
        with self._state:
            run, self._run = self._run, None
            if run is None:
                return
            run.close()
        for thread in (run.capture, run.worker):
            if thread and thread is not threading.current_thread() and thread.ident is not None:
                thread.join(max(0, deadline - time.monotonic()))

    def _listen(self, run):
        problem = "Voice input unavailable. Check NumPy, sounddevice and PortAudio."
        try:
            run.emit(self._on_status, "Preparing local speech")
            if run.cancel.is_set():
                return
            import numpy as np
            import sounddevice as sd

            # An old native inference may be winding down after a bounded stop.
            # A restart cannot use that model concurrently or open a second mic.
            deadline = time.monotonic() + _RESTART_SECONDS
            while not run.cancel.is_set():
                if self._engine.acquire(timeout=0.05):
                    break
                if time.monotonic() >= deadline:
                    run.fail(self._on_status, "Previous speech session is still stopping. Try again.")
                    return
            else:
                return
            try:
                if run.cancel.is_set():
                    return
                if self._model is None:
                    problem = "Local speech unavailable. Check onnx-asr and onnxruntime."
                    self._model = _load_model(run.cancel)
                if run.cancel.is_set():
                    return
                problem = "Local recognition failed. Restart voice input."
                run.capture = threading.Thread(target=self._capture, args=(run, sd, np), daemon=True)
                run.capture.start()
                self._decode(run, np)
            finally:
                self._engine.release()
        except _ModelUnavailable:
            run.fail(self._on_status, "Check model files or run python -m cloudy_portable.voice --install-model")
        except Exception:
            run.fail(self._on_status, problem)
        finally:
            run.close()

    def _capture(self, run, sd, np):
        try:
            deadline = time.monotonic() + _RESTART_SECONDS
            while not run.cancel.is_set():
                if self._input.acquire(timeout=0.05):
                    break
                if time.monotonic() >= deadline:
                    run.fail(self._on_status, "Previous input is still closing. Try again.")
                    return
            else:
                return
            try:
                if run.cancel.is_set():
                    return
                stream, rate, retry = _open_input(sd, self._device, run.cancel)
                while True:
                    try:
                        self._read(run, stream, rate, np)
                        return
                    except _InputIssue as problem:
                        if not isinstance(problem, _IdleStall) or retry is None:
                            run.fail(self._on_status, str(problem))
                            return
                        run.emit(self._on_status, "No microphone signal. Reconnecting to the same input.")
                    except Exception:
                        # Retire pending recognition before potentially slow driver cleanup.
                        run.fail(self._on_status, "Microphone interrupted. Check the device and try again.")
                        return
                    finally:
                        try:
                            stream.abort()
                        finally:
                            stream.close()

                    if run.cancel.is_set():
                        return
                    # Keep the input lock, but discard the entire old read loop.
                    # Try exactly the working format once, without probing others.
                    identity, requested, channels = retry
                    retry = None
                    index = identity[0]
                    if _input_identity(sd.query_devices(index, "input")) != identity:
                        run.fail(self._on_status, "Microphone changed. Check input selection and try again.")
                        return
                    stream, rate = _start_input(sd, index, requested, channels, run.cancel)
            finally:
                self._input.release()
        except Exception:
            run.fail(self._on_status, "Could not start the microphone. Check input selection and permissions.")

    def _read(self, run, stream, rate, np):
        gate = _Endpoint()
        turn_callback = None
        frames = []
        peak = 0.0
        ticks = 0
        size = rate // 100
        last = time.monotonic()
        listening = False
        silent = 0
        while not run.cancel.is_set():
            available = stream.read_available
            if not stream.active or available < 0:
                raise _InputIssue("Microphone stopped. Reconnect it or select another input.")
            if time.monotonic() - last >= _INPUT_TIMEOUT:
                # Even an unconfirmed onset, a pending final or a decode in
                # progress rules out reconnecting. Never splice two streams.
                if available == 0 and not gate.voiced and not any(gate.onset) and run.idle():
                    raise _IdleStall("No microphone frames arrived. Check the device and try again.")
                raise _InputIssue("No microphone frames arrived. Check the device and try again.")
            if available < size:
                run.cancel.wait(0.005)
                continue
            data, overflow = stream.read(size)
            now = time.monotonic()
            if run.cancel.is_set():
                return
            if overflow or not stream.active or now - last >= _INPUT_TIMEOUT:
                raise _InputIssue("Microphone input was lost. Check the app before repeating your request.")
            last = now
            frame, rms = _input_frame(data, size, np)
            frames.append(frame)
            count, final = gate.push(rms)
            # Freeze the destination on the first voiced window, even if
            # recognition is still busy with an earlier turn.
            if gate.voiced and turn_callback is None and self._text_callback_for_turn is not None:
                turn_callback = self._text_callback_for_turn()
                if not callable(turn_callback):
                    raise TypeError("Expected a text callback")
            # An open handle is not evidence of a signal. Keep digital silence
            # in the endpoint so gated microphones can still finish a phrase.
            if rms > 0:
                silent = 0
                if not listening:
                    listening = True
                    run.emit(self._on_status, "Listening")
            else:
                silent += size
                if silent - size < rate * _INPUT_TIMEOUT <= silent:
                    listening = False
                    run.emit(self._on_status, "No microphone signal. Speak or check mute and input selection.")
            if run.cancel.is_set():
                return
            peak = max(peak, rms)
            ticks += 1
            if ticks == 5:
                run.emit(self._on_level, _meter(peak))
                peak = 0.0
                ticks = 0
            # Only the final piece can publish. Internal cuts keep the same
            # callback, while rejected onsets and short turns release it.
            if count and not run.submit(frames[:count], rate, final, turn_callback if final else None):
                run.emit(self._on_status, "Speech backlog full. Skipped a request. Still listening.")
            if final or (not gate.voiced and not any(gate.onset)):
                turn_callback = None
            # Discard trimmed silence as well as any frames sent for decoding.
            del frames[:len(frames) - len(gate.levels)]

    def _decode(self, run, np):
        parts = []
        current = None
        skipped = False
        errors = 0
        completed = None
        while not run.cancel.is_set():
            # Release the previous callback before waiting, including after a skipped turn.
            on_text = None
            if completed is not None:
                run.finish_turn(completed)
                completed = None
            try:
                turn, frames, rate, final, on_text = run.jobs.get(timeout=0.05)
            except Empty:
                continue
            if run.cancel.is_set():
                return
            # A queue can be empty during inference. Acknowledge the final
            # only after its recognition and callback have both returned.
            if final:
                completed = turn
            if turn != current:
                # A full queue may have dropped the previous final. Never
                # attach an incomplete prefix to a later request.
                current = turn
                parts.clear()
                skipped = False
            if skipped:
                del frames
                continue
            signal = np.concatenate(frames)
            del frames
            if run.cancel.is_set():
                return
            try:
                words = self._model.recognize(signal, sample_rate=rate).strip()
            except Exception:
                if run.cancel.is_set():
                    return
                errors += 1
                if errors >= 3:
                    self._model = None
                    raise
                skipped = True
                parts.clear()
                run.emit(self._on_status, "Could not recognize this request. Still listening.")
                continue
            finally:
                del signal
            errors = 0
            if run.cancel.is_set():
                return
            if len(parts) >= 32 or (not words and (parts or not final)):
                del words
                skipped = True
                parts.clear()
                run.emit(self._on_status, "Incomplete request skipped. Still listening.")
                continue
            if words:
                parts.append(words)
            del words
            if final and parts:
                run.emit(self._on_text if on_text is None else on_text, " ".join(parts))
                parts.clear()


def _main() -> int:
    parser = argparse.ArgumentParser(description=__doc__, allow_abbrev=False)
    parser.add_argument("--install-model", action="store_true", help="Fetch and verify Parakeet v3")
    if parser.parse_args().install_model:
        try:
            _install_model()
        except Exception:
            print("Model installation failed. Check connection, storage and model files.", file=sys.stderr)
            return 1
        print("Parakeet v3 int8 verified.")
    else:
        for name, status in doctor().items():
            print(name, status)
    return 0


if __name__ == "__main__":
    sys.exit(_main())

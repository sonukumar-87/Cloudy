"""Offline Cloudy voice input for Windows and Linux. Only explicit model installation uses HTTP."""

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

PARAKEET_SETUP = "Set up → Listening → Download / verify Parakeet"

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
_INSTALL_FAILED = "Model installation failed. Check connection, storage and model files."
_INSTALL = threading.Lock()
_READ_SIZE = 256 * 1024
_STOP_SECONDS = 0.5
_RESTART_SECONDS = 5.0
_LOAD_SECONDS = 60.0
_MODEL_IDLE_SECONDS = 120.0
_DECODE_SECONDS = 15.0
_DECODE_TIMEOUT = "Local recognition timed out. Voice input stopped. Try again."
_BUSY = "Previous speech session is still stopping. Try again."
_INPUT_TIMEOUT = 2.0
_INPUT_STALLED = "Microphone timed out. Voice input stopped. Check the device and try again."
_HOLD_SECONDS = 120
_RELEASE_SECONDS = 30
_RELEASE_TIMEOUT = "Push-to-talk timed out. Hold again to retry."
_EMPTY_HOLD = "No audio captured. Hold until the microphone is ready, then speak."
_NO_SPEECH = "No speech heard. Hold and speak again."
_INPUT = threading.Lock()  # A new picker selection can create a new Microphone.
_ENGINE = threading.Lock()
_ENGINE_WAITER = threading.Lock()
_INPUT_RATES = (8000, 16000, 22050, 24000, 32000, 44100, 48000, 88200, 96000)


def bundled_repair() -> str:
    """Only standalone builds ship their own speech libraries."""
    if not getattr(sys, "frozen", False):
        return ""
    if sys.platform == "win32":
        return "Reinstall the Cloudy EXE."
    return "Replace the extracted Cloudy bundle."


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


def _check_cancelled(cancel):
    if cancel is not None and cancel.is_set():
        raise InterruptedError()


def _verified_stream(source, name, cancel, dest=None):
    """Bound both cached and incoming data. Never assume a declared length."""
    remaining = 700_000_000 if name.startswith("encoder") else 32_000_000
    digest = hashlib.sha256()
    while True:
        _check_cancelled(cancel)
        block = source.read(min(_READ_SIZE, remaining + 1))
        _check_cancelled(cancel)
        if not block:
            return digest.hexdigest() == _FILES[name]
        remaining -= len(block)
        if remaining < 0:
            return False
        if dest is not None and dest.write(block) != len(block):
            raise OSError("Incomplete model write")
        digest.update(block)


def _matches(path: Path, cancel: threading.Event | None = None) -> bool:
    try:
        _check_cancelled(cancel)
        if not _regular(path):
            return False
        with path.open("rb") as source:
            return _verified_stream(source, path.name, cancel)
    except FileNotFoundError:
        return False


def _model_opener():
    from urllib.parse import urlsplit
    from urllib.request import HTTPRedirectHandler, build_opener

    class HTTPSRedirect(HTTPRedirectHandler):
        def redirect_request(self, req, fp, code, msg, headers, newurl):
            if urlsplit(newurl).scheme != "https":
                raise ValueError("Unexpected redirect")
            return super().redirect_request(req, fp, code, msg, headers, newurl)

    return build_opener(HTTPSRedirect())


def _model_snapshot(folder):
    # Never displace an unrelated directory or files changed during a download.
    if folder.resolve() != folder:
        raise ValueError("Unexpected model directory")
    if not folder.exists():
        return None
    entries = {}
    for path in folder.iterdir():
        if path.name not in _FILES or not _regular(path):
            raise ValueError("Unexpected model contents")
        info = path.stat()
        entries[path.name] = (info.st_dev, info.st_ino, info.st_size, info.st_mtime_ns)
    return entries


def _install_model(progress: Callable[[int, int], None] | None = None,
                   cancel: threading.Event | None = None) -> None:
    import shutil
    import tempfile

    _check_cancelled(cancel)
    folder = _model_dir()
    original = _model_snapshot(folder)
    verified = set()

    def report(name):
        _check_cancelled(cancel)
        verified.add(name)
        if progress is not None:
            progress(len(verified), len(_FILES))
        _check_cancelled(cancel)

    for name in _FILES:
        if _matches(folder / name, cancel):
            report(name)
    _check_cancelled(cancel)
    if len(verified) == len(_FILES):
        if not _present(folder) or _model_snapshot(folder) != original:
            raise ValueError("Model changed during verification")
        _check_cancelled(cancel)
        return

    # Build a complete sibling on the same volume. Never publish one file at
    # a time, even on repair of an incomplete or corrupt existing installation.
    folder.parent.mkdir(mode=0o700, parents=True, exist_ok=True)
    work = Path(tempfile.mkdtemp(prefix=".parakeet-", dir=folder.parent))
    staged, previous = work / "new", work / "previous"
    published = False
    try:
        staged.mkdir(mode=0o700)
        opener = _model_opener()
        for name in _FILES:
            _check_cancelled(cancel)
            candidate = staged / name
            if name in verified:
                # Reuse verified weights without duplicating them on disk.
                try:
                    candidate.hardlink_to(folder / name)
                    continue
                except OSError:
                    stream = (folder / name).open("rb")
            else:
                stream = opener.open(_BASE + name, timeout=15)
            with stream as source, candidate.open("xb") as dest:
                if not _verified_stream(source, name, cancel, dest):
                    raise ValueError("Model verification failed")
            if name not in verified:
                report(name)

        if not _present(staged) or _model_snapshot(folder) != original:
            raise ValueError("Model changed during installation")
        _check_cancelled(cancel)
        if original is not None:
            folder.rename(previous)
            if _model_snapshot(previous) != original:
                raise ValueError("Model changed during installation")
        _check_cancelled(cancel)
        staged.rename(folder)
        published = True
    finally:
        # Restore before cleanup so a failed rollback retains the original.
        if not published and previous.exists():
            previous.rename(folder)
        shutil.rmtree(work, ignore_errors=True)


def install_model(progress: Callable[[int, int], None] | None = None,
                  cancel: threading.Event | None = None) -> None:
    """Explicit, synchronous setup. Progress counts verified files, including cache hits.

    Callbacks run on the calling thread. Only normal return confirms installation.
    Cancellation raises InterruptedError and other failures use a fixed UI message.
    """
    _check_cancelled(cancel)
    if not _INSTALL.acquire(blocking=False):
        raise RuntimeError("Model installation is already in progress.")
    try:
        _install_model(progress, cancel)
    except Exception as error:
        if isinstance(error, InterruptedError) or (cancel is not None and cancel.is_set()):
            raise InterruptedError() from None
        raise RuntimeError(_INSTALL_FAILED) from None
    finally:
        _INSTALL.release()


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
    _ROOM_SPREAD = 1.25

    def __init__(self):
        self.levels: list[float] = []
        self.onset = deque(maxlen=8)
        self.voiced = self.quiet = 0
        self.floor = 0.0013
        self.calibrated = False
        self.foreground = 0.0
        self.sustained = 0.0
        self.rearm: _Endpoint | None = None
        self._rearm_left = 0

    def push_input(self, rms: float, *, can_rearm: bool = True) -> "tuple[int, bool, _Endpoint | None]":
        """Return a replacement endpoint only if the returning signal proves to be room noise."""
        if can_rearm and rms > 0 and not self.voiced and not self.onset and self.levels:
            # Near-silence can lower the floor just like a digital mute.
            # Start on the first frame of a returning room band, even if
            # that frame is just below the speech threshold.
            previous = self.levels[-1]
            rising = previous < self._MINIMUM and rms > previous * self._ROOM_SPREAD
            if previous == 0 or (rising and rms * self._ROOM_SPREAD >= self._MINIMUM):
                self.rearm = _Endpoint()
                self._rearm_left = 30
        count, final = self.push(rms)
        probe = self.rearm
        if probe is not None:
            probe.push(rms)
            # A short word can fall back to near-silence, too. A drop below
            # the steady room band ends the word even on the last probe frame.
            dropped = probe.calibrated and self.quiet and rms * self._ROOM_SPREAD < probe.floor
            if rms == 0 or dropped or (not probe.calibrated and (probe.voiced or len(probe.levels) >= 12)):
                self.rearm = None
            elif probe.calibrated and (probe.voiced or self._rearm_left == 0):
                return 0, False, probe
            self._rearm_left -= 1
        return count, final, None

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
            # At the absolute minimum the two onset rules are equivalent.
            # Recheck the background if input returns after silence.
            if self.floor * self._ONSET_FACTOR <= self._MINIMUM:
                self.calibrated = False
            if not confirmed:
                self.voiced = 0
                self.foreground = 0.0
                del self.levels[:-18]  # 180 ms pre-roll
                # Learn a quiet room even before the first loud command.
                # Keep the conservative onset until 120 ms of steady input.
                # A flat signal becomes the baseline, never its own onset.
                if (not self.calibrated and not self.onset and len(self.levels) >= 12
                        and self.floor * self._ONSET_FACTOR > self._MINIMUM):
                    room = self.levels[-12:]
                    if max(room) <= min(0.002, min(room) * self._ROOM_SPREAD):
                        self.floor = sum(room) / len(room)
                        self.calibrated = True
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


def _voiced_for_retry(signal, rate, np, *, minimum=12):
    """Reconfirm speech in the committed samples only, before adding silence."""
    if (type(rate) is not int or rate not in _INPUT_RATES or getattr(signal, "ndim", None) != 1
            or signal.dtype != "float32"):
        return False
    size = rate // 100
    if not minimum * size <= signal.size <= rate * _HOLD_SECONDS or not np.isfinite(signal).all():
        return False
    gate = _Endpoint()
    for start in range(0, signal.size - size + 1, size):
        frame = signal[start:start + size]
        energy = float(np.dot(frame, frame))
        if not math.isfinite(energy) or energy < 0:
            return False
        gate.push(math.sqrt(energy / size))
        if gate.voiced >= minimum:
            return True
    return False


def _spoken_text(transcript: str) -> str:
    """Reject empty decoder output and standalone noise annotations.

    Never edit words within a command, including quoted or bracketed text.
    """
    words = transcript.strip()
    if not any(ch.isalnum() for ch in words):
        return ""
    tags = {"[blank_audio]", "[silence]", "[noise]", "[music]", "[inaudible]",
            "[laughter]", "(music)", "(cough)", "(coughing)", "(silence)", "(noise)"}
    annotation = words.casefold().strip(" ♪♫.,!?")
    if annotation in {"[music playing]", "(music playing)", "[background music]", "(background music)"}:
        return ""
    if all(part in tags for part in annotation.split()):
        return ""
    return words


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


def _model_identity():
    # Only reuse an already verified, in-memory model. Any doubt about the
    # installation takes the normal full verification and load path.
    try:
        folder = _model_dir()
        files = _model_snapshot(folder)
        if files is not None and files.keys() == _FILES.keys():
            return folder, _REVISION, tuple((name, pin, files[name]) for name, pin in _FILES.items())
    except (OSError, RuntimeError, ValueError):
        pass
    return None


class LocalRecognizer:
    """One GUI session's idle decoder. Never owns a microphone or turn."""

    def __init__(self):
        self._lock = threading.Lock()
        self._ticket = object()
        self._idle = None
        self._timer = None

    def _reset(self):
        self._ticket = object()
        self._idle = None
        if self._timer is not None:
            self._timer.cancel()
            self._timer = None

    def clear(self, ticket=None):
        with self._lock:
            if ticket is None or ticket is self._ticket:
                self._reset()

    def _take(self):
        # Only the worker holding _ENGINE can take or return a decoder.
        with self._lock:
            idle = self._idle
            self._reset()
            ticket = self._ticket
        # An invalidation during filesystem I/O must retire this ticket too.
        identity = _model_identity()
        if idle is not None:
            previous, deadline, decoder = idle
            if previous == identity and time.monotonic() < deadline:
                return ticket, identity, decoder
        return ticket, identity, None

    def _keep(self, ticket, identity, model):
        with self._lock:
            # A late worker or timer cannot repopulate or evict a newer session.
            if ticket is not self._ticket or identity is None or model is None:
                return
            self._idle = identity, time.monotonic() + _MODEL_IDLE_SECONDS, model
            self._timer = threading.Timer(_MODEL_IDLE_SECONDS, self.clear, (ticket,))
            self._timer.daemon = True
            try:
                self._timer.start()
            except RuntimeError:
                self._reset()


class _Hold:
    """One physical press. Its public token never owns the mic or any audio."""

    def __init__(self):
        self.token = object()
        self.released = threading.Event()
        self.delivered = False
        self.callback = None
        self.watchdog = None
        self.deadline = None


class _Run:
    """All transient state, including cancellation, belongs to exactly one start."""

    def __init__(self, hold=None):
        self.hold = hold
        self.cancel = threading.Event()
        self.events = threading.Lock()
        self._state = threading.Condition()
        # One deadline for each queued or running piece, in decoder order.
        # A long multipart turn can pause between pieces with no deadline.
        self._deadlines = deque()
        self._input_deadline = None
        self.timed_out = False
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
            if not self.hold:
                self._deadlines.append(time.monotonic() + _DECODE_SECONDS)
                self._state.notify()
            return True

    def start_watchdog(self, status, loading):
        with self._state:
            if self.cancel.is_set():
                return
            # Only continuous local speech uses this watchdog. Capture
            # arms the input deadline once it owns the device lock.
            self._input_deadline = math.inf
            if loading:
                self._deadlines.append(time.monotonic() + _LOAD_SECONDS)
        threading.Thread(target=self._watch, args=(status,), daemon=True).start()

    def expect_input(self):
        # A returning poll can report zero frames. The read loop handles
        # that case separately, including its one same-device retry.
        if self._input_deadline is None:
            return
        with self._state:
            now = time.monotonic()
            if now >= self._input_deadline:
                raise _InputIssue(_INPUT_STALLED)
            if self._input_deadline == math.inf:
                self._state.notify()
            self._input_deadline = now + _INPUT_TIMEOUT

    def _deadline(self):
        decode = self._deadlines[0] if self._deadlines else math.inf
        if self._input_deadline is not None and self._input_deadline < decode:
            return self._input_deadline, _INPUT_STALLED
        return decode, _DECODE_TIMEOUT

    def _watch(self, status):
        # One sleeping watchdog for the entire continuous session. Never
        # detach inference into a new worker that could outlive its owner.
        with self._state:
            while not self.cancel.is_set():
                deadline, reason = self._deadline()
                if deadline == math.inf:
                    self._state.wait()
                    continue
                remaining = deadline - time.monotonic()
                if remaining <= 0:
                    self.timed_out = True
                    break
                self._state.wait(remaining)
            else:
                return
        self.fail(status, reason)

    def timeout_reason(self):
        # Native code may return before a delayed watchdog can run.
        with self._state:
            deadline, reason = self._deadline()
            if time.monotonic() >= deadline:
                self.timed_out = True
            return reason if self.timed_out else None

    def ready(self, status, *, check_release=False):
        if check_release and self.hold and (
                self.hold.deadline is None or time.monotonic() >= self.hold.deadline):
            self.fail(status, _RELEASE_TIMEOUT, timed_out=True)
            return False
        if reason := self.timeout_reason():
            self.fail(status, reason)
            return False
        return not self.cancel.is_set()

    def finish_piece(self, turn=None, final=False):
        with self._state:
            if self._deadlines:
                self._deadlines.popleft()
                self._state.notify()
            if final and self._pending_turn == turn:
                self._pending_turn = None

    def idle(self):
        with self._state:
            return self._pending_turn is None and not self.cancel.is_set()

    def release(self, token, status) -> bool:
        with self._state:
            hold = self.hold
            if not hold or token is not hold.token or self.cancel.is_set() or hold.released.is_set():
                return False
            hold.deadline = time.monotonic() + _RELEASE_SECONDS
            hold.released.set()
            hold.watchdog = threading.Timer(_RELEASE_SECONDS, self.fail, (status, _RELEASE_TIMEOUT, True))
            hold.watchdog.daemon = True
            hold.watchdog.start()
            return True

    def close(self, *, timed_out=False) -> bool:
        # Never wait for a callback or native inference to drop queued input.
        with self._state:
            if self.cancel.is_set():
                return False
            self.timed_out |= timed_out
            self.cancel.set()
            self._deadlines.clear()
            self._state.notify()
            if self.hold:
                self.hold.released.set()
                self.hold.callback = None
                if self.hold.watchdog:
                    self.hold.watchdog.cancel()
                    self.hold.watchdog = None
            while True:
                try:
                    self.jobs.get_nowait()
                except Empty:
                    return True

    def emit(self, callback, value):
        with self.events:
            if not self.cancel.is_set():
                callback(value)

    def deliver(self, callback, words, status):
        with self.events:
            reason = self.timeout_reason()
            if not reason:
                if not self.cancel.is_set():
                    callback(words)
                return
        self.fail(status, reason)

    def deliver_hold(self, callback, words, status):
        # A late timer cannot turn an already delivered final into a failure.
        with self.events:
            if self.cancel.is_set():
                return
            # Native inference can keep the watchdog thread from running.
            # Check the deadline at delivery too, before exposing any text.
            if self.hold.deadline is None or time.monotonic() >= self.hold.deadline:
                if self.close(timed_out=True):
                    status(_RELEASE_TIMEOUT)
                return
            callback(words)
            self.hold.delivered = True
            if self.close():
                status("Push-to-talk finished.")

    def fail(self, callback, message, timed_out=False):
        with self.events:
            if not self.close(timed_out=timed_out):
                return
            try:
                callback(message)
            except Exception:
                pass  # Never write callback arguments or exceptions to stderr.


class Microphone:
    """Continuous or held local recognition. Worker callbacks should return promptly.

    text_callback_for_turn runs on the capture thread at speech onset in
    continuous mode, or synchronously at the explicit press for a hold. Its
    returned callback receives the joined final text instead of on_text.
    A session recognizer can supply a warm decoder to a fresh capture. Only
    a successfully delivered hold returns it for another start.
    """

    def __init__(self, on_text: Callable[[str], None], on_status: Callable[[str], None],
                 on_level: Callable[[float], None], device: int | None = None, *,
                 text_callback_for_turn: Callable[[], Callable[[str], None]] | None = None,
                 recognizer: LocalRecognizer | None = None):
        self._on_text = on_text
        self._text_callback_for_turn = text_callback_for_turn
        self._on_status = on_status
        self._on_level = on_level
        self._device = device
        self._state = threading.Lock()
        self._engine = _ENGINE
        self._input = _INPUT
        self._recognizer = recognizer
        self._model = None
        self._run: _Run | None = None

    @property
    def is_running(self) -> bool:
        with self._state:
            return self._run is not None and not self._run.cancel.is_set()

    def start(self) -> None:
        self._start(None)

    def begin_push_to_talk(self) -> object | None:
        """Start one local hold. Keep its token for key-up. Busy presses are refused."""
        hold = _Hold()
        return hold.token if self._start(hold) else None

    def end_push_to_talk(self, token: object) -> bool:
        """Release only the matching press. Recognition finishes asynchronously."""
        with self._state:
            run = self._run
            return run is not None and run.release(token, self._on_status)

    def _start(self, hold) -> bool:
        with self._state:
            if self._run is not None and not self._run.cancel.is_set():
                return False
            run = _Run(hold)
            self._run = run
        try:
            # Freeze the mode before returning to the caller. The factory
            # may inspect the microphone, so never invoke it under a lock.
            if hold and self._text_callback_for_turn is not None:
                hold.callback = self._text_callback_for_turn()
                if not callable(hold.callback):
                    raise TypeError("Expected a text callback")
            with self._state:
                if run.cancel.is_set():
                    return False
                run.worker = threading.Thread(target=self._listen, args=(run,), daemon=True)
                run.worker.start()
            return True
        except Exception:
            run.close()
            raise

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
        repair = bundled_repair()
        problem = "Voice input unavailable. " + (repair or "Check NumPy, sounddevice and PortAudio.")
        try:
            run.emit(self._on_status, "Preparing local speech")
            if run.cancel.is_set():
                return
            if run.hold and run.hold.released.is_set():
                run.fail(self._on_status, _EMPTY_HOLD)
                return
            import numpy as np
            if repair and sys.platform.startswith("linux"):
                problem = f"Check PortAudio (libportaudio2). {repair}"
            import sounddevice as sd

            # Stop cannot interrupt a native call. Bound restart waiters even
            # when the caller constructs a fresh Microphone for every press.
            if not _ENGINE_WAITER.acquire(blocking=False):
                run.fail(self._on_status, _BUSY)
                return
            try:
                deadline = time.monotonic() + _RESTART_SECONDS
                while not run.cancel.is_set():
                    if self._engine.acquire(timeout=0.05):
                        break
                    if time.monotonic() >= deadline:
                        run.fail(self._on_status, _BUSY)
                        return
                else:
                    return
            finally:
                _ENGINE_WAITER.release()
            try:
                if run.cancel.is_set():
                    return
                run.capture = threading.Thread(target=self._capture, args=(run, sd, np), daemon=True)
                if run.hold:
                    if run.hold.released.is_set():
                        run.fail(self._on_status, _EMPTY_HOLD)
                        return
                    # Preserve the first words during cold model preparation.
                    run.capture.start()
                else:
                    run.start_watchdog(self._on_status, self._model is None)
                if self._recognizer is not None:
                    ticket, identity, self._model = self._recognizer._take()
                    if not run.ready(self._on_status):
                        return
                if self._model is None:
                    problem = "Local speech unavailable. " + (repair or "Check onnx-asr and onnxruntime.")
                    self._model = _load_model(run.cancel)
                    if not run.ready(self._on_status):
                        return
                if not run.hold:
                    run.finish_piece()  # Finish the startup watchdog, including a cache hit.
                if run.cancel.is_set():
                    return
                problem = "Local recognition failed. Restart voice input."
                if not run.hold:
                    run.capture.start()
                self._decode(run, np)
                if self._recognizer is not None and run.hold and run.hold.delivered and not run.timed_out:
                    self._recognizer._keep(ticket, identity, self._model)
            finally:
                if self._recognizer is not None or run.timed_out:
                    self._model = None
                self._engine.release()
        except _ModelUnavailable:
            run.fail(self._on_status, f"Check the model using {PARAKEET_SETUP}." if repair else
                     "Check model files or run python -m cloudy_portable.voice --install-model")
        except Exception:
            run.fail(self._on_status, problem)
        finally:
            run.close()

    def _capture(self, run, sd, np):
        hold = run.hold
        try:
            deadline = time.monotonic() + _RESTART_SECONDS
            while not run.cancel.is_set():
                if hold and hold.released.is_set():
                    run.fail(self._on_status, _EMPTY_HOLD)
                    return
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
                run.expect_input()
                # Stop also sets released. Key-up during lookup must not
                # start a late stream or a fallback format.
                try:
                    stream, rate, retry = _open_input(sd, self._device, hold.released if hold else run.cancel)
                except Exception:
                    if hold and hold.released.is_set():
                        run.fail(self._on_status, _EMPTY_HOLD)
                        return
                    raise
                while True:
                    try:
                        frames = self._read(run, stream, rate, np)
                        break
                    except _InputIssue as problem:
                        if hold or not isinstance(problem, _IdleStall) or retry is None:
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
            if hold and not run.cancel.is_set():
                # The device is closed before any held result can escape.
                run.emit(self._on_status, "Transcribing push-to-talk.")
                if not run.submit(frames, rate, True, hold.callback):
                    run.fail(self._on_status, "Could not finish push-to-talk. Hold again to retry.")
        except Exception:
            run.fail(self._on_status, "Could not start the microphone. Check input selection and permissions.")

    def _read(self, run, stream, rate, np):
        gate = _Endpoint()
        hold = run.hold
        remaining = 0
        heard = False
        samples = 0
        turn_callback = None
        frames = []
        peak = 0.0
        ticks = 0
        size = rate // 100
        started = last = time.monotonic()
        listening = False
        silent = 0
        while not run.cancel.is_set():
            # Key-up freezes the last observed driver backlog. Drain only
            # those samples, including a short tail. Never poll for more.
            releasing = hold and hold.released.is_set()
            if hold and not releasing and time.monotonic() - started >= _HOLD_SECONDS:
                raise _InputIssue("Push-to-talk too long. Try shorter requests.")
            if releasing:
                if not remaining:
                    if not stream.active or time.monotonic() - last >= _INPUT_TIMEOUT:
                        raise _InputIssue("Microphone input was lost. Check the app before repeating your request.")
                    # Key-up can end a short word before the first silent
                    # frame. Keep the usual 120 ms minimum for that onset.
                    if not heard and gate.voiced < 12:
                        raise _InputIssue(_NO_SPEECH if frames else _EMPTY_HOLD)
                    return frames
                available = remaining
            else:
                run.expect_input()
                available = stream.read_available
                if run.cancel.is_set():
                    return
                if hold and hold.released.is_set():
                    continue
            if not stream.active or available < 0:
                raise _InputIssue("Microphone stopped. Reconnect it or select another input.")
            if time.monotonic() - last >= _INPUT_TIMEOUT:
                # Even an unconfirmed onset, a pending final or a decode in
                # progress rules out reconnecting. Never splice two streams.
                if available == 0 and not gate.voiced and not any(gate.onset) and run.idle():
                    raise _IdleStall("No microphone frames arrived. Check the device and try again.")
                raise _InputIssue("No microphone frames arrived. Check the device and try again.")
            if not releasing and available < size:
                remaining = available
                run.cancel.wait(0.005)
                continue
            length = min(size, available)
            remaining = available - length
            data, overflow = stream.read(length)
            now = time.monotonic()
            if run.cancel.is_set():
                return
            if overflow or not stream.active or now - last >= _INPUT_TIMEOUT:
                raise _InputIssue("Microphone input was lost. Check the app before repeating your request.")
            last = now
            frame, rms = _input_frame(data, length, np)
            frames.append(frame)
            count, final, recovered = gate.push_input(rms)
            if recovered is not None:
                gate = recovered
                turn_callback = None  # The provisional onset belonged to the room.
            if hold:
                samples += length
                if samples > rate * _HOLD_SECONDS:
                    raise _InputIssue("Push-to-talk too long. Try shorter requests.")
                heard = heard or (gate.voiced >= 12 and gate.rearm is None)
                if hold.released.is_set():
                    continue
            # Freeze the destination on the first voiced window, even if
            # recognition is still busy with an earlier turn.
            if not hold and gate.voiced and turn_callback is None and self._text_callback_for_turn is not None:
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
            if hold:
                # Neither pauses nor internal inference cuts commit a hold.
                continue
            # Only the final piece can publish. Internal cuts keep the same
            # callback, while rejected onsets and short turns release it.
            if count and not run.submit(frames[:count], rate, final, turn_callback if final else None):
                run.emit(self._on_status, "Speech backlog full. Skipped a request. Still listening.")
            if final or (not gate.voiced and not any(gate.onset)):
                turn_callback = None
            # Discard trimmed silence as well as any frames sent for decoding.
            del frames[:len(frames) - len(gate.levels)]

    def _recognize(self, run, np, signal, rate, *, whole):
        transcript = self._model.recognize(signal, sample_rate=rate)
        # Some Parakeet CPU decodes return a blank at the original boundary.
        # A long turn can go blank at an internal cut. Confirm that this
        # piece alone contains sustained speech, reframe it once in memory,
        # and keep the same turn, queue slot and deadline. A missing piece
        # still rejects the whole utterance. Never retry a noise tag.
        if (isinstance(transcript, str) and (not transcript or transcript.isspace())
                and run.ready(self._on_status, check_release=True)
                and _voiced_for_retry(signal, rate, np, minimum=12 if whole else 24)):
            margins = (0, round(rate * 0.25)) if whole else (round(rate * 0.2), round(rate * 0.35))
            padded = np.pad(signal, margins, mode="constant")
            if run.ready(self._on_status, check_release=True):
                transcript = self._model.recognize(padded, sample_rate=rate)
        return _spoken_text(transcript)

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
                run.finish_piece(*completed)
                completed = None
            try:
                turn, frames, rate, final, on_text = run.jobs.get(timeout=0.05)
            except Empty:
                continue
            if not run.ready(self._on_status):
                return
            if run.hold and (not final or not run.hold.released.is_set()):
                run.fail(self._on_status, "Could not finish push-to-talk. Hold again to retry.")
                return
            # A queue can be empty during inference. Acknowledge the final
            # only after its recognition and callback have both returned.
            completed = turn, final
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
            if not run.ready(self._on_status):
                return
            try:
                words = self._recognize(run, np, signal, rate, whole=final and not parts)
            except Exception:
                if not run.ready(self._on_status, check_release=True):
                    return
                if run.hold:
                    self._model = None
                    run.fail(self._on_status, "Could not recognize push-to-talk. Hold again to retry.")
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
            if not run.ready(self._on_status, check_release=True):
                return
            if run.hold:
                if not words:
                    run.fail(self._on_status, _NO_SPEECH)
                else:
                    run.deliver_hold(self._on_text if on_text is None else on_text, words, self._on_status)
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
                run.deliver(self._on_text if on_text is None else on_text, " ".join(parts), self._on_status)
                parts.clear()


def _main() -> int:
    parser = argparse.ArgumentParser(description=__doc__, allow_abbrev=False)
    parser.add_argument("--install-model", action="store_true", help="Fetch and verify Parakeet v3")
    if parser.parse_args().install_model:
        try:
            install_model()
        except Exception:
            print(_INSTALL_FAILED, file=sys.stderr)
            return 1
        print("Parakeet v3 int8 verified.")
    else:
        for name, status in doctor().items():
            print(name, status)
    return 0


if __name__ == "__main__":
    sys.exit(_main())

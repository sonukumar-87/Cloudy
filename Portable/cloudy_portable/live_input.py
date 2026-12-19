"""Opt-in GPT Live input. Only a local speech endpoint can commit a turn."""

from __future__ import annotations

from array import array
import math
from queue import Empty, Queue
import sys
import threading
import time
from typing import Callable

from . import voice


# Finalization can legitimately take up to 12 s. A request spoken meanwhile
# stays on this mic's queue and retains its original absolute decode budget.
# A blocked connection never gets that entire budget to make one write.
_LAG = voice._DECODE_SECONDS
_WRITE_SECONDS = 6.0
_QUEUE_LIMIT = math.ceil(_LAG * 10)
_MAX_BYTES = 45 * 24000 * 2  # LiveTurn's per-turn PCM limit
_TIMEOUT = "GPT Live timed out. Voice input stopped. Try again."
_LOST = "Microphone input was lost. Check the device and try again."
_FAILED = "GPT Live failed. Check your OpenAI API key and connection, then retry."


class _PCM24:
    """Integer source position in 1/24000 sample units, shared across packets."""

    def __init__(self, rate):
        self.rate = rate
        self.phase = 0
        self.previous = None

    def convert(self, frames, final=False):
        out = array("h")
        phase, previous = self.phase, self.previous
        for frame in frames:
            for sample in frame:
                current = float(sample)
                if previous is not None:
                    while phase < 24000:
                        value = previous + (current - previous) * (phase / 24000)
                        out.append(max(-32768, min(32767, round(value * 32768))))
                        phase += self.rate
                    phase -= 24000
                previous = current
        if final and previous is not None:
            while phase < 24000:
                out.append(max(-32768, min(32767, round(previous * 32768))))
                phase += self.rate
        self.phase, self.previous = phase, previous
        if sys.byteorder != "little":
            out.byteswap()
        return out.tobytes()


class Microphone(voice.Microphone):
    """Use the shared input lock, device selection and physical press lifecycle."""

    def __init__(self, on_text: Callable[[str], None], on_status: Callable[[str], None],
                 on_level: Callable[[float], None], device: int | None = None, *,
                 text_callback_for_turn: Callable[[], Callable[[str], None]] | None = None,
                 on_partial: Callable[[str], None] | None = None):
        super().__init__(on_text, on_status, on_level, device,
                         text_callback_for_turn=text_callback_for_turn or (lambda: on_text))
        self._on_partial = on_partial

    def cancel(self):
        self.stop()

    def _listen(self, run):
        try:
            run.emit(self._on_status, "Starting microphone · GPT Live")
            if run.cancel.is_set():
                return
            import numpy as np
            import sounddevice as sd
            from .openai_speech import LiveTurn, NoSpeech, SpeechError
        except Exception:
            run.fail(self._on_status, "GPT Live unavailable. Check the voice dependencies.")
            return
        try:
            run.jobs = Queue(maxsize=_QUEUE_LIMIT)  # normally 100 ms per packet
            run.preview = None
            run.input_until = time.monotonic() + voice._RESTART_SECONDS + voice._INPUT_TIMEOUT
            run.wire_until = math.inf
            run.capture = threading.Thread(target=self._capture, args=(run, sd, np), daemon=True)
            threading.Thread(target=self._watch, args=(run,), daemon=True).start()
            run.capture.start()
            self._send(run, LiveTurn, SpeechError, NoSpeech)
        except Exception:
            run.fail(self._on_status, "GPT Live stopped. Please try again.")
        finally:
            run.close()

    def _watch(self, run):
        while not run.cancel.wait(0.05):
            if not self._ready(run):
                return

    def _ready(self, run):
        if run.cancel.is_set():
            return False
        now = time.monotonic()
        if now >= run.input_until:
            run.fail(self._on_status, _LOST)
        elif now >= run.wire_until:
            run.fail(self._on_status, _TIMEOUT)
        return not run.cancel.is_set()

    def _partial(self, run, token):
        callback = self._on_partial
        if callback is None:
            return None

        def partial(text):
            if isinstance(text, str) and self._ready(run):
                with run.events:
                    if not run.cancel.is_set() and run.preview is token:
                        callback(text)
        return partial

    def _send(self, run, live_turn, speech_error, no_speech):
        client = None
        try:
            while not run.cancel.is_set():
                try:
                    turn, packet, rate, final, callback = run.jobs.get(timeout=0.05)
                except Empty:
                    continue
                queued, token, frames = packet
                run.wire_until = min(queued + _LAG, time.monotonic() + _WRITE_SECONDS)
                if not self._ready(run):
                    return
                if client is None:
                    current = token
                    sent = 0
                    convert = _PCM24(rate)
                    client = live_turn(run.cancel, partial=self._partial(run, token))
                if token is not current or rate != convert.rate or not self._ready(run):
                    run.fail(self._on_status, _LOST)
                    return
                pcm = convert.convert(frames, final)
                del packet, frames
                sent += len(pcm)
                if sent > _MAX_BYTES:
                    run.fail(self._on_status, "GPT Live accepts up to 45 seconds. Try a shorter request.")
                    return
                if pcm and self._ready(run):
                    client.append(pcm)
                del pcm
                if not self._ready(run):
                    return
                if final:
                    run.wire_until = queued + voice._DECODE_SECONDS
                    try:
                        words = voice._spoken_text(client.finish())
                    except no_speech:
                        # The server acknowledged this exact turn and returned
                        # an empty final. No words is a normal endpoint outcome.
                        words = ""
                    with run.events:
                        if run.preview is token:
                            run.preview = None
                    finished, client = client, None
                    finished.close()
                    del finished
                    if not self._ready(run):
                        return
                    if run.hold:
                        if words:
                            run.deliver_hold(callback, words, self._on_status)
                        else:
                            run.fail(self._on_status, voice._NO_SPEECH)
                        return
                    if words:
                        run.deliver(callback, words, lambda _: self._on_status(_TIMEOUT))
                    else:
                        run.emit(self._on_status, "No speech recognized. Still listening.")
                run.finish_piece(turn, final)
                run.wire_until = math.inf
        except speech_error:
            run.fail(self._on_status, _FAILED)
        except Exception:
            run.fail(self._on_status, "GPT Live stopped. Please try again.")
        finally:
            if client is not None:
                client.close()

    def _read(self, run, stream, rate, np):
        gate = voice._Endpoint()
        rearm = None
        hold = run.hold
        callback = hold.callback if hold else None
        token = None
        pending = []
        streaming = listening = False
        remaining = silent = ticks = total = 0
        peak = 0.0
        started = time.monotonic()
        run.input_until = started + voice._INPUT_TIMEOUT

        def submit(frames, final=False):
            packet = (time.monotonic(), token, frames)
            if not run.submit(packet, rate, final, callback):
                raise voice._InputIssue("GPT Live backlog full. Voice input stopped. Try again.")

        while not run.cancel.is_set():
            # Freeze the last observed backlog at key-up, exactly as for local F8.
            releasing = hold and hold.released.is_set()
            if not stream.active or time.monotonic() >= run.input_until:
                raise voice._InputIssue(_LOST)
            if releasing and not remaining:
                if token is None:
                    raise voice._InputIssue(voice._NO_SPEECH if total else voice._EMPTY_HOLD)
                run.input_until = math.inf
                # The shared capture loop closes the device before submitting
                # this final packet. No endpoint or internal split ends a hold.
                end = max(0, len(pending) - max(0, gate.quiet - 21)) if streaming else 0
                return time.monotonic(), token, pending[:end]
            if hold and time.monotonic() - started >= voice._HOLD_SECONDS:
                raise voice._InputIssue("Push-to-talk too long. Try shorter requests.")
            size = ((ticks + 1) * rate // 100) - (ticks * rate // 100)
            if not releasing:
                available = stream.read_available
                if not self._ready(run):
                    return
                if hold and hold.released.is_set():
                    continue
                if available < 0 or available > rate * voice._INPUT_TIMEOUT:
                    raise voice._InputIssue(_LOST)
                remaining = available
                if remaining < size:
                    run.cancel.wait(0.005)
                    continue
            length = min(size, remaining)
            remaining -= length
            data, overflow = stream.read(length)
            if run.cancel.is_set():
                return
            if overflow or not stream.active or time.monotonic() >= run.input_until:
                raise voice._InputIssue(_LOST)
            run.input_until = time.monotonic() + voice._INPUT_TIMEOUT
            frame, rms = voice._input_frame(data, length, np)
            total += length
            if total > rate * voice._HOLD_SECONDS:
                raise voice._InputIssue("Voice request too long. Try shorter requests.")
            pending.append(frame)
            before = len(gate.levels) + 1
            count, final = gate.push(rms)
            if rms > 0 and not listening and silent and token is None:
                # Startup zeros or digital mute can erase the noise floor.
                # Check the returning signal with normal room calibration.
                rearm = voice._Endpoint()
                rearm_until = ticks + 30
            if rearm is not None:
                rearm.push(rms)
                # A noise-gated mic can return straight to zero after a soft
                # word. Preserve that onset unless a steady room persists for
                # one short pause (300 ms) or speech rises above the room.
                if rms == 0 or (not rearm.calibrated and (rearm.voiced or len(rearm.levels) >= 12)):
                    rearm = None
                elif rearm.calibrated and (rearm.voiced or ticks >= rearm_until):
                    gate, rearm = rearm, None
                    pending = pending[-len(gate.levels):]
                    if not hold:
                        callback = None
            if not hold and gate.voiced and callback is None:
                with run.events:
                    run.preview = None
                callback = self._text_callback_for_turn()
                if not callable(callback):
                    raise TypeError("Expected a text callback")
            ticks += 1
            if rms > 0:
                silent = 0
                if not listening:
                    listening = True
                    run.emit(self._on_status, "Listening")
            else:
                silent += length
                if silent - length < rate * voice._INPUT_TIMEOUT <= silent:
                    listening = False
                    run.emit(self._on_status, "No microphone signal. Speak or check mute and input selection.")
            peak = max(peak, rms)
            if ticks % 5 == 0:
                run.emit(self._on_level, voice._meter(peak))
                peak = 0.0

            if not streaming:
                # A fresh turn needs 120 ms. Within an established F8 hold,
                # the endpoint's six-window onset can resume a short last word.
                required = 6 if hold and token is not None else 12
                if gate.voiced < required or rearm is not None:
                    pending = pending[-len(gate.levels):]
                    if not hold and not gate.voiced and not any(gate.onset):
                        callback = None
                        total = 0
                    continue
                streaming = True
                if token is None:
                    token = object()
                    with run.events:
                        run.preview = token
            if final:
                # Match the local endpoint's 210 ms tail, including the case
                # where a steady room was detected retrospectively.
                # A short held suffix has no standalone decode count. Only
                # the unused quiet windows retained for restart are excluded.
                unused = before - count if count else len(gate.levels)
                end = max(0, len(pending) - unused)
                if end or not hold:
                    submit(pending[:end], not hold)
                pending = pending[-len(gate.levels):]
                streaming = False
                if not hold:
                    token = callback = None
                    total = 0
            elif not gate.quiet:
                # A quiet plateau can be classified as room tone up to 600 ms
                # later. Hold back its last 400 ms until speech resumes.
                reserve = 40 if rms <= gate.sustained * 0.60 else 0
                end = len(pending) - reserve
                if end >= 10:
                    submit(pending[:end])
                    del pending[:end]

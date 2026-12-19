"""Exercise the real Live input, OpenAI codecs and reply workers entirely offline."""

import base64
from collections import deque
import json
from pathlib import Path
from queue import Empty, Queue
import struct
import sys
import threading
import time
from types import SimpleNamespace
import unittest
from unittest.mock import patch

sys.path.insert(0, str(Path(__file__).resolve().parents[1]))
try:
    from cloudy_portable import live_input, openai_speech, replies
finally:
    sys.path.pop(0)


_WAIT = 3
_URL = "wss://api.openai.com/v1/realtime?"
_TRANSCRIPT = "conversation.item.input_audio_transcription."
_AUDIO = b"\x01\x80" * 480 + b"\xfe\x7f"


class _Block:
    """Two physical channels, with the signal only on the second."""

    def __init__(self, size, level):
        self.shape = (size, 2)
        self.level = level

    def __getitem__(self, index):
        return [self.level if index[1] == 1 else 0.0] * self.shape[0]


class _Input:
    def __init__(self, started, *, device, channels, samplerate, dtype):
        self.started = started
        self.settings = device, channels, samplerate, dtype
        self.samplerate = samplerate
        self.lock = threading.Lock()
        self.levels = deque()
        self.idle = threading.Event()
        self.closed = threading.Event()

    def start(self):
        self.active = True
        self.started.put(self)

    def feed(self, levels):
        with self.lock:
            self.idle.clear()
            self.levels.extend(levels)
        if not self.idle.wait(_WAIT):
            raise AssertionError("Capture did not consume all simulated frames")

    @property
    def read_available(self):
        with self.lock:
            if not self.levels:
                self.idle.set()
            return len(self.levels) * (self.samplerate // 100)

    def read(self, frames):
        with self.lock:
            return _Block(frames, self.levels.popleft()), False

    def abort(self):
        self.active = False

    def close(self):
        self.closed.set()


class _Drain(Exception):
    pass


class _Abort(Exception):
    pass


class _Headphones:
    def __init__(self, started, *, samplerate, channels, dtype, blocksize, callback, finished_callback):
        self.started = started
        self.settings = samplerate, channels, dtype, blocksize
        self.frames = blocksize
        self.callback = callback
        self.drained = finished_callback
        self.aborted = False
        self.closed = threading.Event()

    def start(self):
        self.started.put(self)

    def pull(self):
        data = bytearray(b"\xff" * (2 * self.frames))
        try:
            self.callback(data, self.frames, None, None)
        except (_Drain, _Abort) as end:
            return bytes(data), type(end)
        return bytes(data), None

    def abort(self):
        self.aborted = True

    def close(self):
        self.closed.set()


class _Socket:
    """Respond to the handshake. Tests control when each server event arrives."""

    def __init__(self, url, source, auto_update):
        self.url, self.source, self.auto_update = url, source, auto_update
        self.inbox = Queue()
        self.update = threading.Event()
        self.started = threading.Event()
        self.committed = threading.Event()
        self.closed = threading.Event()
        self.closes = self.commits = 0
        self.pcm = bytearray()
        self.emit("session.created")

    def getstatus(self):
        return 101

    def settimeout(self, timeout):
        self.timeout = timeout

    def send(self, payload):
        event = json.loads(payload)
        kind = event["type"]
        if kind == "session.update":
            self.update.set()
            if self.auto_update:
                self.emit("session.updated", session=event["session"])
        elif kind == "input_audio_buffer.append":
            self.pcm.extend(base64.b64decode(event["audio"], validate=True))
            self.started.set()
        elif kind == "input_audio_buffer.commit":
            self.closed_at_commit = self.source.closed.is_set()
            self.commits += 1
            self.committed.set()
        elif kind == "response.create":
            self.request = event["response"]
            self.started.set()
        else:
            raise AssertionError("Unexpected outgoing event")

    def recv(self):
        try:
            event = self.inbox.get(timeout=min(self.timeout, 0.02))
        except Empty:
            raise TimeoutError from None
        return event() if callable(event) else event

    def shutdown(self):
        self.closes += 1
        self.closed.set()
        self.inbox.put("")

    def emit(self, kind, **fields):
        self.inbox.put(json.dumps({"type": kind, **fields}))

    def checkpoint(self):
        # A subsequent recv proves that the reader processed all earlier events.
        reached = threading.Event()
        self.inbox.put(lambda: reached.set() or '{"type":"rate_limits.updated"}')
        if not reached.wait(_WAIT):
            raise AssertionError("Reader stopped before the next server event")

    def delta(self, text):
        self.emit(_TRANSCRIPT + "delta", item_id="a", content_index=0, delta=text)

    def final(self, text, item="a"):
        self.emit(_TRANSCRIPT + "completed", item_id=item, content_index=0, transcript=text)

    def ack(self):
        self.emit("input_audio_buffer.committed", item_id="a")

    def audio(self, caption, pcm=_AUDIO):
        for chunk in (pcm[:480], pcm[480:]):
            self.emit("response.output_audio.delta", response_id="r", item_id="i",
                      delta=base64.b64encode(chunk).decode("ascii"))
        self.emit("response.output_audio_transcript.done", response_id="r", item_id="i",
                  transcript=caption)

    def done(self):
        self.emit("response.done", response={"id": "r", "status": "completed"})


class SpeechPipelineTests(unittest.TestCase):
    def setUp(self):
        self.inputs, self.outputs, self.connections = Queue(), Queue(), Queue()
        self.finals, self.previews, self.messages = Queue(), Queue(), Queue()
        self.status, self.workers, self.sockets, self.streams = [], [], [], []
        self.source = None
        self.release = threading.Event()
        self.auto_update = True
        self.mode = "guide"
        self.player = replies.Replies()
        self.mic = live_input.Microphone(
            self.finals.put, self.status.append, lambda level: None, device=7,
            on_partial=self.previews.put, text_callback_for_turn=self.bind,
        )
        # Only replace external boundaries. No fake LiveTurn, synthesize, gate or resampler.
        device = dict(index=7, max_input_channels=2, default_samplerate=16000, hostapi=0, name="fake")
        audio = SimpleNamespace(
            InputStream=self.input, RawOutputStream=self.output,
            check_output_settings=self.check_output,
            query_devices=lambda *args: device, PortAudioError=OSError,
            CallbackStop=_Drain, CallbackAbort=_Abort,
        )
        websocket = SimpleNamespace(create_connection=self.connect, enableTrace=lambda enabled: None,
                                    WebSocketTimeoutException=TimeoutError)
        self.enterContext(patch.object(openai_speech, "os",
                                       SimpleNamespace(environ={"OPENAI_API_KEY": "synthetic-only"})))
        self.enterContext(patch.dict(sys.modules, {
            "sounddevice": audio, "websocket": websocket,
            "numpy": SimpleNamespace(dot=lambda a, b: sum(x * y for x, y in zip(a, b))),
        }))
        self.spawn = self.enterContext(patch.object(replies.subprocess, "Popen", side_effect=AssertionError))
        # Observe the real capture, watchdog, release timer, reader and reply threads.
        start = threading.Thread.start
        owner = threading.current_thread()

        def observe(worker):
            if threading.current_thread() is owner or threading.current_thread() in self.workers:
                self.workers.append(worker)
            return start(worker)

        self.enterContext(patch.object(threading.Thread, "start", observe))
        self.crashes = self.enterContext(patch.object(threading, "excepthook"))
        self.addCleanup(self.shutdown)

    def bind(self):
        mode = self.mode
        return lambda words: self.finals.put((mode, words))

    def input(self, **options):
        stream = _Input(self.inputs, **options)
        self.source = stream
        self.streams.append(stream)
        return stream

    def check_output(self, *, samplerate, channels, dtype):
        self.assertEqual((samplerate, channels, dtype), (24_000, 1, "int16"))

    def output(self, **options):
        stream = _Headphones(self.outputs, **options)
        self.streams.append(stream)
        return stream

    def connect(self, url, **options):
        if options["header"] != {"Authorization": "Bearer synthetic-only"} or options["redirect_limit"] != 0:
            raise AssertionError("Unexpected connection settings")
        ws = _Socket(url, self.source, self.auto_update)
        self.sockets.append(ws)
        self.connections.put(ws)
        return ws

    def shutdown(self):
        self.player.stop()
        self.release.set()
        self.mic.stop()
        deadline = time.monotonic() + _WAIT
        for worker in self.workers:
            worker.join(max(0, deadline - time.monotonic()))
        self.assertFalse([worker.name for worker in self.workers if worker.is_alive()])
        self.crashes.assert_not_called()
        self.assertTrue(all(stream.closed.is_set() for stream in self.streams))
        self.assertTrue(all(ws.closes == 1 for ws in self.sockets))
        self.assertTrue(self.connections.empty(), "Unexpected connection or retry")
        self.assertTrue(self.outputs.empty(), "Unexpected playback")
        self.spawn.assert_not_called()

    def wire(self, query="intent=transcription"):
        ws = self.connections.get(timeout=_WAIT)
        self.assertEqual(ws.url, _URL + query)
        self.assertTrue(ws.started.wait(_WAIT))
        return ws

    def play(self, text, model=0):
        choice = openai_speech.MODELS[model]
        self.player.play(text, choice, "cedar", self.messages.put)
        ws = self.wire("model=" + choice)
        self.assertEqual(ws.request["input"][0]["content"][0]["text"], text)
        self.assertEqual(ws.request["audio"]["output"]["voice"], "cedar")
        return ws

    def test_held_speech_to_verified_reply_and_final_buffer_drain(self):
        token = self.mic.begin_push_to_talk()
        self.mode = "act"
        source = self.inputs.get(timeout=_WAIT)
        self.assertEqual(source.settings, (7, 2, 16_000, "float32"))
        source.feed([0.125] * 20 + [0] * 40)
        live = self.wire()
        live.delta("Are")
        live.delta(" you")
        self.assertEqual(self.previews.get(timeout=_WAIT), "Are")
        self.assertEqual(self.previews.get(timeout=_WAIT), "Are you")
        self.assertFalse(live.committed.is_set())
        self.assertTrue(self.mic.end_push_to_talk(token))
        self.assertTrue(live.committed.wait(_WAIT))
        self.assertTrue(live.closed_at_commit)
        # 200 ms voiced + 210 ms retained tail, with one interpolated boundary sample.
        self.assertEqual(live.pcm, struct.pack("<h", 4096) * 4799 + struct.pack("<h", 2731) + bytes(21 * 480))
        live.final("wrong", item="b")
        live.final("Are you ready?")
        live.checkpoint()
        self.assertTrue(self.finals.empty())
        live.ack()
        self.assertEqual(self.finals.get(timeout=_WAIT), ("guide", "Are you ready?"))
        self.assertEqual(live.commits, 1)
        self.assertTrue(live.closed.is_set())

        reply = self.play("I am ready.", model=1)
        reply.audio("I AM READY!")
        reply.checkpoint()
        self.assertTrue(self.outputs.empty())
        reply.done()
        sink = self.outputs.get(timeout=_WAIT)
        self.assertEqual(sink.settings, (24_000, 1, "int16", 480))
        self.assertEqual(sink.pull(), (_AUDIO[:960], None))
        self.assertEqual(sink.pull(), (_AUDIO[-2:] + bytes(958), _Drain))
        self.assertTrue(self.messages.empty())
        self.assertTrue(self.player.is_playing)
        sink.drained()
        self.assertEqual(self.messages.get(timeout=_WAIT), "Spoken reply finished.")
        self.assertTrue(sink.closed.is_set())
        self.assertFalse(sink.aborted or self.player.is_playing)

    def test_eight_queued_turns_keep_onset_mode_pcm_and_previews_separate(self):
        self.mic.start()
        source = self.inputs.get(timeout=_WAIT)
        for i in range(8):
            self.mode = str(i)
            source.feed([(i + 1) / 32] * 20 + [0] * 40)
            if i == 0:
                first = self.wire()
                self.assertTrue(first.committed.wait(_WAIT))
                first.delta("first")
                self.assertEqual(self.previews.get(timeout=_WAIT), "first")
        self.assertTrue(self.connections.empty())
        self.assertTrue(self.finals.empty())
        for i in range(8):
            live = self.wire() if i else first
            self.assertTrue(live.committed.wait(_WAIT))
            self.assertFalse(live.closed_at_commit)
            self.assertEqual(len(live.pcm), (41 if not i else 59) * 480)
            self.assertEqual(struct.unpack_from("<h", live.pcm, 19 * 480)[0], (i + 1) * 1024)
            live.delta("obsolete" if i < 7 else "latest")
            if i % 2:
                live.ack()
            live.final("turn " + str(i))
            if not i % 2:
                live.ack()
            self.assertEqual(self.finals.get(timeout=_WAIT), (str(i), "turn " + str(i)))
            self.assertEqual(live.commits, 1)
            self.assertTrue(live.closed.is_set())
        self.assertEqual(self.previews.get(timeout=_WAIT), "latest")
        self.assertTrue(self.previews.empty())
        self.assertTrue(self.mic.is_running)

    def test_cancel_at_handshake_then_repeat_cancel_before_and_after_commit(self):
        self.auto_update = False
        self.mic.start()
        self.inputs.get(timeout=_WAIT).feed([0.125] * 20)
        stalled = self.connections.get(timeout=_WAIT)
        self.assertTrue(stalled.update.wait(_WAIT))
        self.mic.cancel()
        stalled.emit("session.updated")
        self.assertTrue(stalled.closed.wait(_WAIT))
        self.assertFalse(stalled.pcm or stalled.commits)
        self.auto_update = True
        for i in range(6):
            token = self.mic.begin_push_to_talk()
            self.inputs.get(timeout=_WAIT).feed([0.125] * 20)
            live = self.wire()
            if i % 2:
                self.assertTrue(self.mic.end_push_to_talk(token))
                self.assertTrue(live.committed.wait(_WAIT))
                live.ack()
            self.mic.cancel()
            live.delta("stale")
            live.final("stale")
            self.assertFalse(self.mic.end_push_to_talk(token))
            self.assertTrue(live.closed.wait(_WAIT))
            self.assertEqual(live.commits, i % 2)
        self.mic.start()
        self.inputs.get(timeout=_WAIT).feed([0.125] * 20 + [0] * 40)
        fresh = self.wire()
        self.assertTrue(fresh.committed.wait(_WAIT))
        fresh.ack()
        fresh.final("new")
        self.assertEqual(self.finals.get(timeout=_WAIT), ("guide", "new"))
        self.assertTrue(self.previews.empty() and self.finals.empty())
        self.assertNotIn(live_input._FAILED, self.status)

    def test_restart_while_retired_connection_is_still_opening_without_previews(self):
        self.mic = live_input.Microphone(self.finals.put, self.status.append, lambda level: None)

        def delayed_connect(*args, **kwargs):
            ws = self.connect(*args, **kwargs)
            if ws is self.sockets[0]:
                self.release.wait(_WAIT)
            return ws

        sys.modules["websocket"].create_connection = delayed_connect
        self.mic.start()
        self.inputs.get(timeout=_WAIT).feed([0.125] * 20)
        old = self.connections.get(timeout=_WAIT)
        self.mic.cancel()  # The real bounded stop can return before connect does.
        self.assertFalse(old.update.is_set())
        self.mic.start()
        source = self.inputs.get(timeout=_WAIT)
        source.feed(([0.125] * 20 + [0] * 40) * 2)
        noise = self.wire()
        self.assertTrue(noise.committed.wait(_WAIT))
        noise.delta("never final")
        noise.ack()
        noise.final("[noise]")
        fresh = self.wire()
        self.assertTrue(fresh.committed.wait(_WAIT))
        self.release.set()
        self.assertTrue(old.closed.wait(_WAIT))
        self.assertFalse(old.update.is_set() or old.pcm or old.commits)
        fresh.final("only the new turn")
        fresh.ack()
        self.assertEqual(self.finals.get(timeout=_WAIT), "only the new turn")
        self.assertTrue(self.finals.empty() and self.mic.is_running)

    def test_replace_blocked_syntheses_then_stop_output_and_start_capture(self):
        # Force old reads to return only after a replacement has reached playback.
        for i in range(5):
            text = "old " + str(i)
            old = self.play(text)
            old.audio(text, pcm=b"\x04\x00" * 481)
            reading = threading.Event()

            def delayed(event=reading):
                event.set()
                self.release.wait(_WAIT)
                return json.dumps({"type": "response.done", "response": {"status": "completed"}})

            old.inbox.put(delayed)
            self.assertTrue(reading.wait(_WAIT))
        new = self.play("latest")
        new.audio("latest")
        new.done()
        sink = self.outputs.get(timeout=_WAIT)
        self.assertEqual(sink.pull(), (_AUDIO[:960], None))
        self.release.set()
        for ws in self.sockets:
            self.assertTrue(ws.closed.wait(_WAIT))
        self.assertTrue(self.player.is_playing)
        self.player.stop()
        self.assertEqual(sink.pull(), (bytes(960), _Abort))
        self.mic.start()
        self.inputs.get(timeout=_WAIT).feed([0.125] * 20 + [0] * 40)
        self.assertTrue(sink.closed.wait(_WAIT))
        self.assertTrue(sink.aborted)
        live = self.wire()
        self.assertTrue(live.committed.wait(_WAIT))
        live.ack()
        live.final("next")
        self.assertEqual(self.finals.get(timeout=_WAIT), ("guide", "next"))
        self.assertTrue(self.messages.empty())
        self.assertFalse(self.player.is_playing)

    def test_mismatched_spoken_reply_stays_silent_and_next_reply_works(self):
        wrong = self.play("Ready")
        wrong.audio("Something else")
        wrong.done()
        self.assertIn("did not match", self.messages.get(timeout=_WAIT))
        self.assertTrue(self.outputs.empty())
        fresh = self.play("Okay")
        fresh.audio("Okay")
        fresh.done()
        sink = self.outputs.get(timeout=_WAIT)
        self.assertEqual(sink.pull(), (_AUDIO[:960], None))
        self.assertEqual(sink.pull()[1], _Drain)
        sink.drained()
        self.assertEqual(self.messages.get(timeout=_WAIT), "Spoken reply finished.")
        self.assertTrue(self.messages.empty())

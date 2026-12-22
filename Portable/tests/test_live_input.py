"""Offline lifecycle tests using frame counts, scalar levels and a fake transport."""

from collections import deque
from pathlib import Path
import struct
import sys
import threading
import time
from types import SimpleNamespace
import unittest
from unittest.mock import Mock, patch

sys.path.insert(0, str(Path(__file__).resolve().parents[1]))
try:
    from cloudy_portable import live_input as live, voice
finally:
    sys.path.pop(0)


class ConversionTests(unittest.TestCase):
    def test_phase_survives_irregular_packet_boundaries_at_every_input_rate(self):
        for rate in voice._INPUT_RATES:
            with self.subTest(rate=rate):
                values = [(i % 17 - 8) / 8 for i in range(rate // 10)]
                whole = live._PCM24(rate).convert([values], final=True)
                converter = live._PCM24(rate)
                parts = [converter.convert([values[i:i + 37]]) for i in range(0, len(values), 37)]
                self.assertEqual(len(whole), 4800)
                self.assertEqual(b"".join(parts) + converter.convert([], final=True), whole)

    def test_signed_little_endian_clipping_interpolation_and_flush(self):
        self.assertEqual(live._PCM24(24000).convert([[-2, 0, 0.5, 1]], final=True),
                         struct.pack("<4h", -32768, 0, 16384, 32767))
        converter = live._PCM24(16000)
        self.assertEqual(converter.convert([[0]]) + converter.convert([[0.75]], final=True),
                         struct.pack("<3h", 0, 16384, 24576))


class _Block:
    def __init__(self, length, level):
        self.shape = (length, 1)
        self.level = level

    def __getitem__(self, _):
        return [self.level] * self.shape[0]


class _Stream:
    samplerate = 44100
    active = False

    def __init__(self):
        self.levels = deque()
        self.samples_read = 0
        self.lock = threading.Lock()
        self.idle = threading.Event()
        self.closed = threading.Event()

    def start(self):
        self.active = True
        self.closed.clear()

    def feed(self, levels):
        with self.lock:
            self.idle.clear()
            self.levels.extend(levels)

    @property
    def read_available(self):
        with self.lock:
            if self.levels:
                return self.samplerate // 100
            self.idle.set()
            return 0

    def read(self, size):
        level = self.levels.popleft()
        self.samples_read += size
        if level == "short":
            return _Block(size - 1, 0.03), False
        return _Block(size, level), level == "overflow"

    def abort(self):
        self.active = False

    def close(self):
        self.closed.set()


class _SpeechError(Exception):
    pass


class _NoSpeech(_SpeechError):
    pass


class LiveInputTests(unittest.TestCase):
    def setUp(self):
        self.stream = _Stream()
        device = dict(index=7, max_input_channels=1, default_samplerate=44100, hostapi=0, name="fixture")
        self.audio = SimpleNamespace(InputStream=Mock(return_value=self.stream),
                                     query_devices=Mock(return_value=device), PortAudioError=OSError)
        self.status, self.levels, self.texts, self.partial, self.turns = [], [], [], [], []
        self.mode = "guide"
        self.append_gate = threading.Event()
        self.finish_gate = threading.Event()
        self.append_gate.set()
        self.finish_gate.set()
        self.results = iter(["one", "two", "three"])
        self.modules = patch.dict(sys.modules, {
            "sounddevice": self.audio,
            "numpy": SimpleNamespace(dot=lambda a, b: len(a) * a[0] * b[0]),
            "cloudy_portable.openai_speech": SimpleNamespace(LiveTurn=self.open, SpeechError=_SpeechError, NoSpeech=_NoSpeech),
        })
        self.modules.start()
        self.addCleanup(self.modules.stop)
        self.mic = live.Microphone(on_text=self.texts.append, on_status=self.status.append,
                                   on_level=self.levels.append, device=7, on_partial=self.partial.append,
                                   text_callback_for_turn=self.for_turn)
        self.addCleanup(self.mic.stop)
        self.addCleanup(self.finish_gate.set)
        self.addCleanup(self.append_gate.set)

    def open(self, cancel, partial=None):
        turn = SimpleNamespace(cancel=cancel, partial=partial, sizes=[], finishes=0,
                               close=Mock(), worker=threading.current_thread())

        def append(data):
            turn.sizes.append(len(data))
            self.append_gate.wait(2)

        def finish():
            turn.closed_at_commit = self.stream.closed.is_set()
            turn.finishes += 1
            self.finish_gate.wait(2)
            result = next(self.results)
            if isinstance(result, Exception):
                raise result
            return result

        turn.append, turn.finish = append, finish
        self.turns.append(turn)
        return turn

    def for_turn(self):
        mode = self.mode
        return lambda text: self.texts.append((mode, text))

    def until(self, check):
        deadline = time.monotonic() + 2
        while not check():
            if time.monotonic() >= deadline:
                self.fail(f"condition did not arrive, statuses {self.status}")
            time.sleep(0.003)

    def feed(self, levels):
        self.stream.feed(levels)
        self.until(self.stream.idle.is_set)

    def test_opt_in_device_and_silence_do_not_open_a_turn(self):
        self.assertFalse(self.mic.is_running)
        self.audio.query_devices.assert_not_called()
        self.mic.start()
        self.mic.start()
        self.assertIsNone(self.mic.begin_push_to_talk())
        self.feed([0] * 210 + [0.0002] * 70 + [0.03] * 11 + [0] * 60)
        self.audio.query_devices.assert_called_once_with(7, "input")
        self.audio.InputStream.assert_called_once()
        self.assertTrue(self.status[0].startswith("Starting mic"))
        self.assertTrue(any(s.startswith("No microphone signal") for s in self.status))
        self.assertEqual(self.status[-1], "Listening")
        self.assertTrue(self.levels)
        self.assertFalse(self.turns)
        self.mic.stop()
        self.assertTrue(self.stream.closed.is_set())

    def test_signal_return_relearns_quiet_room_before_consecutive_short_commands(self):
        room, word = [0.00105], [0.0021]
        self.results = iter([_NoSpeech(), "one", "two"])
        self.mic.start()
        self.feed(room * 18 + word * 12 + room * 30)
        self.until(lambda: self.status[-1].endswith("Still listening."))
        self.feed([0] * 210)
        self.assertTrue(self.status[-1].startswith("No microphone signal"))
        self.feed(room * 40)
        self.assertEqual(self.status[-1], "Listening")
        self.mode = "act"
        self.feed(word * 12 + room * 30)
        self.mode = "guide"
        self.feed(word * 12 + room * 30)
        self.until(lambda: len(self.texts) == 2)
        self.assertEqual(self.texts, [("act", "one"), ("guide", "two")])
        self.assertEqual([sum(t.sizes) for t in self.turns], [51 * 480, 51 * 480, 42 * 480])
        self.assertEqual([t.finishes for t in self.turns], [1, 1, 1])
        self.audio.InputStream.assert_called_once()
        self.assertTrue(self.mic.is_running)

    def test_short_digital_gap_between_commands_cannot_stream_room_as_a_new_turn(self):
        self.mic.start()
        self.feed([.03] * 20 + [0] * 60)
        self.until(lambda: len(self.texts) == 1)
        self.feed([.00105] * 40)
        self.mode = "act"
        self.feed([.0021] * 12 + [.00105] * 30)
        self.until(lambda: len(self.texts) == 2)
        self.assertEqual(self.texts, [("guide", "one"), ("act", "two")])
        self.assertEqual([sum(t.sizes) for t in self.turns], [41 * 480, 51 * 480])
        self.audio.InputStream.assert_called_once()

    def test_long_quiet_gap_cannot_start_streaming_room_after_two_turns(self):
        clock = SimpleNamespace(monotonic=lambda: self.stream.samples_read / self.stream.samplerate)
        with patch.object(live, "time", clock), patch.object(voice, "time", clock):
            self.mic.start()
            self.feed(([.03] * 18 + [0] * 30) * 2)
            self.until(lambda: len(self.texts) == 2 and self.mic._run.idle())
            # Advance past the hold limit with valid frames. Faint input
            # comes back before the louder, steady room sound.
            self.feed([0] * 12100 + [.0001] * 50 + [.00105] * 40)
            self.assertTrue(self.mic._run.idle())
            self.assertEqual(len(self.turns), 2)
            self.mode = "act"
            self.feed([.0021] * 12 + [.00105] * 30)
            self.until(lambda: len(self.texts) == 3)
            self.assertEqual(self.texts, [("guide", "one"), ("guide", "two"), ("act", "three")])
            self.assertEqual([sum(t.sizes) for t in self.turns], [39 * 480, 48 * 480, 51 * 480])
            self.audio.InputStream.assert_called_once()
            self.assertTrue(self.mic.is_running)
            self.mic.stop()

    def test_f8_returning_room_after_digital_mute_does_not_open_a_turn(self):
        token = self.mic.begin_push_to_talk()
        self.feed([0] * 200 + [0.00105] * 40)
        self.assertTrue(self.mic.end_push_to_talk(token))
        self.until(lambda: voice._NO_SPEECH in self.status or self.texts)
        self.assertFalse(self.turns or self.texts or self.mic.is_running)

    def test_f8_release_during_room_check_keeps_a_short_soft_word(self):
        for index, quiet in enumerate((0, .0001)):
            token = self.mic.begin_push_to_talk()
            self.feed([quiet] * 60 + [.00125] * 12)
            self.assertTrue(self.mic._run.idle())
            self.assertEqual(len(self.turns), index)
            self.assertTrue(self.mic.end_push_to_talk(token))
            self.until(lambda: not self.mic.is_running)
            self.assertEqual(len(self.turns), index + 1)
            turn = self.turns[index]
            self.assertTrue(turn.closed_at_commit)
            self.assertEqual(turn.finishes, 1)
            self.assertEqual(sum(turn.sizes), (18 + 12) * 480)
        self.assertEqual(self.texts, [("guide", "one"), ("guide", "two")])

    def test_signal_return_does_not_drop_short_words_between_digital_silences(self):
        self.mic.start()
        for size in (12, 20, 30):
            self.feed([0] * 200 + [0.00125] * 6)
            self.mode = "act"
            self.feed([0.00125] * (size - 6) + [0] * 30)
            self.mode = "guide"
        self.until(lambda: len(self.texts) == 3)
        self.assertEqual(self.texts, [("guide", word) for word in ("one", "two", "three")])
        self.assertEqual([sum(t.sizes) for t in self.turns], [(18 + n + 21) * 480 for n in (12, 20, 30)])
        self.assertTrue(self.mic.is_running)

    def test_first_soft_command_can_start_immediately_after_room_calibration(self):
        self.mic.start()
        self.feed([0.03] * 12)
        self.until(lambda: self.turns and self.turns[0].sizes)
        self.mic.stop()
        old, = self.turns
        self.assertEqual(old.finishes, 0)
        self.mic.start()
        old.partial("retired")
        # A newly opened device can start with zeros well before the warning.
        self.feed([0] * 60 + [0.001, 0.00095, 0.00105] * 4)
        self.mode = "act"
        self.feed([0.002] * 12 + [0.001] * 30)
        self.until(lambda: self.texts)
        self.assertFalse(self.partial)
        self.assertEqual(self.texts, [("act", "one")])
        self.assertEqual(len(self.turns), 2)
        self.assertEqual(sum(self.turns[1].sizes), (12 + 12 + 21) * 480)
        self.assertEqual(self.turns[1].finishes, 1)

    def test_continuous_binds_onset_while_busy_and_trims_both_sides(self):
        self.finish_gate.clear()
        self.mic.start()
        self.feed([0.0002] * 100 + [0.03])
        self.mode = "act"
        self.feed([0.03] * 19)
        self.until(lambda: self.turns and self.turns[0].sizes)
        first = self.turns[0]
        self.assertIsNot(first.worker, threading.current_thread())
        first.partial("preview")
        self.feed([0] * 80)
        self.until(lambda: first.finishes)
        self.assertEqual(sum(first.sizes), (18 + 20 + 21) * 480)
        self.feed([0.05] * 30 + [0.012] * 100)
        self.mode = "guide"
        first.partial("obsolete")
        self.assertFalse(self.texts)
        self.finish_gate.set()
        self.until(lambda: len(self.texts) == 2)
        self.assertEqual(self.texts, [("guide", "one"), ("act", "two")])
        self.assertEqual(sum(self.turns[1].sizes), (18 + 30 + 21) * 480)
        for turn in self.turns:
            turn.partial("late")
            self.assertEqual(turn.finishes, 1)
            turn.close.assert_called_once()
        self.assertEqual(self.partial, ["preview"])

    def test_f8_one_commit_after_matching_release_and_device_close(self):
        token = self.mic.begin_push_to_talk()
        self.mode = "act"
        self.assertFalse(self.mic.end_push_to_talk(object()))
        self.feed([0.03] * 20 + [0] * 130 + [0.03] * 20 + [0] * 80)
        self.until(lambda: self.turns and self.turns[0].sizes)
        turn, = self.turns
        self.assertFalse(turn.finishes)
        self.assertTrue(self.mic.end_push_to_talk(token))
        self.assertFalse(self.mic.end_push_to_talk(token))
        self.until(lambda: self.status[-1:] == ["Push-to-talk finished."])
        self.assertEqual(self.status[-2], "Transcribing push-to-talk.")
        self.assertTrue(turn.closed_at_commit)
        self.assertEqual(turn.finishes, 1)
        self.assertEqual(sum(turn.sizes), (20 + 21 + 18 + 20 + 21) * 480)
        self.assertEqual(self.texts, [("guide", "one")])
        self.assertFalse(self.mic.is_running)

    def test_internal_decoder_cut_and_breath_are_one_continuous_turn(self):
        self.mic.start()
        for batch in range(1, 12):
            self.feed([0.03] * 100)
            # Pace this accelerated fixture behind the worker, not the queue limit.
            self.until(lambda: self.turns and sum(self.turns[0].sizes) >= (batch * 100 - 10) * 480)
            if batch == 3:
                self.mode = "act"
                self.feed([0] * 80)
        self.assertFalse(self.texts)
        self.feed([0] * 130)
        self.until(lambda: self.texts)
        turn, = self.turns
        self.assertEqual(turn.finishes, 1)
        self.assertEqual(sum(turn.sizes), (1100 + 80 + 21) * 480)
        self.assertEqual(self.texts, [("guide", "one")])

    def test_f8_silence_and_short_noise_never_commit(self):
        for level in (.03, .00125):
            self.status.clear()
            token = self.mic.begin_push_to_talk()
            self.feed([0.0002] * 100 + [level] * 11)
            self.assertTrue(self.mic.end_push_to_talk(token))
            self.until(lambda: voice._NO_SPEECH in self.status)
            self.assertFalse(self.turns or self.texts or self.mic.is_running)

    def _held_suffix_bytes(self, gap, suffix, trailing=0):
        index = len(self.turns)
        token = self.mic.begin_push_to_talk()
        self.feed([0.03] * 20 + [0] * gap + [0.06] * suffix + [0] * trailing)
        self.assertTrue(self.mic.end_push_to_talk(token))
        self.until(lambda: not self.mic.is_running)
        self.assertEqual(len(self.turns), index + 1)
        self.assertEqual(len(self.texts), index + 1)
        turn = self.turns[index]
        self.assertTrue(turn.closed_at_commit)
        self.assertEqual(turn.finishes, 1)
        return sum(turn.sizes)

    def test_f8_short_suffix_survives_release_on_both_sides_of_pause_boundary(self):
        for gap in (29, 30, 31):
            with self.subTest(pause_ms=10 * gap):
                self.assertEqual(self._held_suffix_bytes(gap, 11), (20 + gap + 11) * 480)

    def test_f8_short_suffix_survives_another_pause_before_release(self):
        # A second confirmed onset inside this hold can be too short to stand alone.
        self.assertEqual(self._held_suffix_bytes(80, 6, 80), (20 + 21 + 18 + 6 + 21) * 480)
        self.assertEqual(self._held_suffix_bytes(80, 5), (20 + 21) * 480)

    def test_key_up_only_drains_already_observed_samples(self):
        token = self.mic.begin_push_to_talk()
        self.feed([0.03] * 16)
        # The last poll before release saw two blocks and a fractional block.
        sizes = []

        def release_during_read(size):
            if not sizes:
                self.mic.end_push_to_talk(token)
            sizes.append(size)
            return _Block(size, 0.03), False

        self.stream.read = release_during_read
        with patch.object(_Stream, "read_available", 441 * 2 + 147):
            self.until(lambda: self.texts)
        self.assertEqual(sizes, [441, 441, 147])
        self.assertEqual(sum(self.turns[0].sizes), (18 * 240 + 80) * 2)

    def test_blank_is_ignored_and_next_turn_works_without_optional_callbacks(self):
        self.results = iter(["[noise]", "  next  "])
        mic = live.Microphone(self.texts.append, self.status.append, self.levels.append, device=7)
        self.addCleanup(mic.stop)
        mic.start()
        self.feed(([0.03] * 15 + [0] * 40) * 2)
        self.until(lambda: self.texts)
        self.assertEqual(self.texts, ["next"])
        self.assertIsNone(self.turns[0].partial)
        self.assertTrue(any(s.endswith("Still listening.") for s in self.status))

    def test_cancel_during_finish_and_restart_rejects_late_callbacks(self):
        self.finish_gate.clear()
        token = self.mic.begin_push_to_talk()
        self.feed([0.03] * 25)
        self.assertTrue(self.mic.end_push_to_talk(token))
        self.until(lambda: self.turns and self.turns[0].finishes)
        old = self.turns[0]
        with patch.object(voice, "_STOP_SECONDS", 0.01):
            self.mic.cancel()
        self.assertTrue(old.cancel.is_set())
        self.mic.start()
        old.partial("late")
        self.finish_gate.set()
        self.until(lambda: old.close.called)
        self.feed([0.03] * 15 + [0] * 40)
        self.until(lambda: self.texts)
        self.assertEqual(self.texts, [("guide", "two")])
        self.assertFalse(self.partial)

    def test_bad_frames_discard_the_whole_open_turn(self):
        for hole in ("short", "overflow", float("nan")):
            with self.subTest(hole=hole):
                self.mic.start()
                self.feed([0.03] * 20)
                self.until(lambda: self.turns and self.turns[-1].sizes)
                turn = self.turns.pop()
                self.stream.feed([hole])
                self.until(lambda: turn.close.called)
                self.assertTrue(turn.cancel.is_set())
                self.assertFalse(turn.finishes or self.texts)
                self.mic.stop()

    def test_stalled_send_times_out_without_commit(self):
        self.append_gate.clear()
        now = time.monotonic()
        clock = SimpleNamespace(monotonic=lambda: now)
        with patch.object(live, "time", clock), patch.object(live, "_WRITE_SECONDS", 0.1):
            self.mic.start()
            self.feed([0.03] * 25 + [0] * 40)
            # Exercise a blocked write, even if the sender was scheduled late.
            self.until(lambda: self.turns and self.turns[0].sizes)
            self.assertTrue(self.mic.is_running)
            now += live._WRITE_SECONDS
            self.until(lambda: live._TIMEOUT in self.status)
            self.assertTrue(self.turns[0].cancel.is_set())
            self.append_gate.set()
            self.until(lambda: self.turns[0].close.called)
            self.assertFalse(self.turns[0].finishes or self.texts or self.mic.is_running)

    def test_f8_late_final_cannot_win_a_delayed_watchdog(self):
        self.finish_gate.clear()
        clock = SimpleNamespace(monotonic=time.monotonic)
        with patch.object(live, "time", clock), patch.object(self.mic, "_watch", return_value=None):
            token = self.mic.begin_push_to_talk()
            self.feed([0.03] * 20)
            self.assertTrue(self.mic.end_push_to_talk(token))
            self.until(lambda: self.turns and self.turns[0].finishes)
            clock.monotonic = lambda: time.monotonic() + voice._DECODE_SECONDS + 1
            self.finish_gate.set()
            self.until(lambda: live._TIMEOUT in self.status)
            self.assertFalse(self.mic.is_running or self.texts)

    def test_slow_final_retains_next_spoken_request_within_its_original_deadline(self):
        self.finish_gate.clear()
        original = voice._Run.submit

        def aged(run, packet, rate, final, on_text=None):
            timestamp, token, frames = packet
            if run._turn:
                timestamp -= 4.5
            return original(run, (timestamp, token, frames), rate, final, on_text)
        with patch.object(voice._Run, "submit", aged):
            self.mic.start()
            self.feed([0.03] * 20 + [0] * 40)
            self.until(lambda: self.turns and self.turns[0].finishes)
            self.mode = "act"
            # More than the old 4 s buffer. Both turns must arrive in order.
            for _ in range(5):
                self.feed([0.03] * 100)
            self.feed([0] * 130)
            self.assertTrue(self.mic.is_running)
            self.finish_gate.set()
            self.until(lambda: len(self.texts) == 2)
            self.assertEqual(self.texts, [("guide", "one"), ("act", "two")])
            self.assertTrue(self.mic.is_running)
            self.assertEqual(len(self.turns), 2)

    def test_confirmed_blank_final_keeps_listening_for_the_next_turn(self):
        self.results = iter([_NoSpeech(), _NoSpeech(), "next"])
        self.mic.start()
        for _ in range(3):
            self.feed([0.03] * 20 + [0] * 40)
        self.until(lambda: self.texts)
        self.assertEqual(self.texts, [("guide", "next")])
        self.assertTrue(self.mic.is_running)
        self.assertEqual(sum(s.endswith("Still listening.") for s in self.status), 2)

    def test_confirmed_blank_hold_is_not_a_sign_in_failure(self):
        self.results = iter([_NoSpeech()])
        token = self.mic.begin_push_to_talk()
        self.feed([0.03] * 20)
        self.assertTrue(self.mic.end_push_to_talk(token))
        self.until(lambda: voice._NO_SPEECH in self.status)
        self.assertFalse(self.mic.is_running or self.texts)
        self.assertNotIn(live._FAILED, self.status)

    def test_stale_audio_behind_slow_final_never_opens_another_turn(self):
        self.finish_gate.clear()
        clock = SimpleNamespace(monotonic=time.monotonic)
        with patch.object(live, "time", clock), patch.object(live, "_LAG", 0.5):
            self.mic.start()
            self.feed([0.03] * 20 + [0] * 40)
            self.until(lambda: self.turns and self.turns[0].finishes)
            self.feed([0.03] * 20 + [0] * 40)
            clock.monotonic = lambda: time.monotonic() + 1
            self.finish_gate.set()
            self.until(lambda: live._TIMEOUT in self.status)
            self.assertEqual(len(self.turns), 1)
            self.assertEqual(self.texts, [("guide", "one")])

    def test_queue_overflow_aborts_instead_of_sending_a_suffix(self):
        self.append_gate.clear()
        with patch.object(live, "Queue", return_value=live.Queue(maxsize=1)):
            self.mic.start()
            self.feed([0.03] * 12)
            self.until(lambda: self.turns and self.turns[0].sizes)
            self.stream.feed([0.03] * 40)
            self.until(lambda: any("backlog full" in s for s in self.status))
            self.append_gate.set()
            self.until(lambda: self.turns[0].close.called)
            self.assertFalse(self.turns[0].finishes or self.texts)

    def test_transport_limit_cannot_commit_a_truncated_turn(self):
        with patch.object(live, "_MAX_BYTES", 480 * 15):
            self.mic.start()
            self.stream.feed([0.03] * 30 + [0] * 40)
            self.until(lambda: any("45 seconds" in s for s in self.status))
            self.assertFalse(self.turns[0].finishes or self.texts)

    def test_transport_failure_never_exposes_error_or_retries(self):
        self.results = iter([_SpeechError("untrusted text")])
        self.mic.start()
        self.stream.feed([0.03] * 20 + [0] * 40)
        self.until(lambda: live._FAILED in self.status)
        self.assertFalse(self.mic.is_running or self.texts)
        self.assertNotIn("untrusted", str(self.status))
        self.assertEqual(len(self.turns), 1)
        self.assertEqual(self.turns[0].finishes, 1)

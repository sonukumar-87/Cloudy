"""Counts, states and RMS observations only. No audio, hardware or optional packages."""

import importlib.util
import math
from pathlib import Path
import sys
from threading import Event, Thread
import time
from types import SimpleNamespace
import unittest
from unittest.mock import Mock, patch

_spec = importlib.util.spec_from_file_location(
    "_voice_under_test", Path(__file__).resolve().parents[1] / "cloudy_portable/voice.py"
)
voice = importlib.util.module_from_spec(_spec)
_spec.loader.exec_module(voice)


class _Samples(tuple):
    ndim = 1
    dtype = "float32"
    size = property(len)


def _arrays(rate=16000):
    """Expand synthetic 10 ms levels so the decoder sees sample-accurate lengths."""
    size = rate // 100

    def dot(a, b):
        if isinstance(a, tuple):
            return sum(x * y for x, y in zip(a, b))
        return a * b * size

    def pad(signal, widths, *, mode):
        if mode != "constant":
            raise AssertionError("Expected constant padding")
        left, right = widths
        return _Samples((0.,) * left + signal + (0.,) * right)

    return SimpleNamespace(
        concatenate=lambda levels: _Samples(v for v in levels for _ in range(size)),
        dot=dot, pad=Mock(side_effect=pad),
        isfinite=lambda signal: SimpleNamespace(all=lambda: all(map(math.isfinite, signal))),
    )


def _drain(mic, run, np):
    """Run the actual decoder synchronously until cancelled or out of fixture jobs."""
    take = run.jobs.get

    def get(block=True, timeout=None):
        if block and run.jobs.empty():
            run.close()
            raise voice.Empty
        return take(block, timeout)

    with patch.object(run.jobs, "get", side_effect=get):
        mic._decode(run, np)


class EnvelopeTests(unittest.TestCase):
    def setUp(self):
        self.gate = voice._Endpoint()

    def observe(self, rms, ticks):
        cuts = []
        for _ in range(ticks):
            count, final = self.gate.push(rms)
            if count or final:
                cuts.append((count, final))
        return cuts

    def test_meter_is_bounded(self):
        self.assertEqual(voice._meter(0), 0)
        self.assertLess(voice._meter(0.01), voice._meter(0.04))
        self.assertEqual(voice._meter(1), 1)

    def test_idle_memory_and_sparse_bursts(self):
        for _ in range(80):
            self.assertFalse(self.observe(0.02, 5))
            self.assertFalse(self.observe(0.0001, 3))
        self.assertEqual(len(self.gate.levels), 18)
        self.observe(0.02, 11)
        self.assertEqual(self.observe(0, 30), [(0, True)])

    def test_minimum_and_short_pause(self):
        self.observe(0.02, 12)
        self.assertFalse(self.observe(0, 29))
        self.assertEqual(self.observe(0, 1), [(12 + 21, True)])
        self.assertEqual(len(self.gate.levels), 9)

    def test_fast_syllables_and_immediate_repeat(self):
        # Four short bursts with brief dips never produce six consecutive hits.
        for turn in range(100):
            for burst in range(4):
                if burst:
                    self.assertFalse(self.observe(0, 1))
                self.assertFalse(self.observe(0.02, 4))
            prefix = 9 if turn else 0
            self.assertEqual(self.observe(0, 30), [(prefix + 19 + 21, True)])

    def test_onset_gaps_do_not_count_toward_minimum(self):
        self.observe(0.02, 4)
        self.observe(0, 2)
        self.observe(0.02, 7)
        self.assertEqual(self.observe(0, 30), [(0, True)])

    def test_previous_turn_cannot_confirm_sparse_noise(self):
        self.observe(0.02, 35)
        self.observe(0, 30)
        for _ in range(10):
            self.assertFalse(self.observe(0.02, 2))
            self.assertFalse(self.observe(0, 3))
        self.assertFalse(self.observe(0, 40))

    def test_breath_and_resumption(self):
        self.observe(0.03, 250)
        self.assertFalse(self.observe(0, 124))
        self.observe(0.03, 15)
        self.assertFalse(self.observe(0, 124))
        self.assertEqual(self.observe(0, 1), [(250 + 124 + 15 + 21, True)])

    def test_room_tone_releases_and_quieter_voice_can_restart(self):
        self.observe(0.05, 60)
        self.assertEqual(self.observe(0.008, 30), [(60 + 21, True)])
        self.observe(0.0002, 60)
        self.observe(0.004, 25)
        self.assertEqual(self.observe(0, 30), [(18 + 25 + 21, True)])

    def test_quiet_room_allows_soft_first_word_and_immediate_repeats(self):
        for level in [.001, .00095, .00105] * 6:
            self.assertFalse(self.observe(level, 1))
        for turn in range(12):
            self.assertFalse(self.observe(.002, 12))
            prefix = 9 if turn else 18
            self.assertEqual(self.observe(.001, 30), [(prefix + 12 + 21, True)])

    def test_quiet_calibration_does_not_promote_constant_or_unsteady_background(self):
        for pattern in ([.002], [.001, .0011, .00095], [.001, .002, .0016]):
            with self.subTest(pattern=pattern):
                self.gate = voice._Endpoint()
                for tick in range(1200):
                    self.assertFalse(self.observe(pattern[tick % len(pattern)], 1))
                self.assertFalse(self.observe(0, 40))
                self.assertEqual(len(self.gate.levels), 18)

    def test_quieter_followup_over_steady_room_without_silent_gap(self):
        self.observe(0.05, 60)
        self.assertEqual(self.observe(0.008, 30), [(60 + 21, True)])
        for _ in range(20):
            self.observe(0.016, 20)
            self.assertEqual(self.observe(0.008, 30), [(9 + 20 + 21, True)])
        self.assertFalse(self.observe(0.008, 200))

    def test_moderate_room_drop_needs_a_long_stable_tail(self):
        self.observe(.02, 35)
        self.assertFalse(self.observe(.008, 59))
        self.assertEqual(self.observe(.008, 1), [(35 + 21, True)])
        self.observe(.016, 25)
        self.assertEqual(self.observe(.008, 30), [(18 + 25 + 21, True)])

    def test_falling_room_level_does_not_raise_onset_for_soft_followup(self):
        self.observe(.05, 45)
        self.assertEqual(self.observe(.008, 30), [(45 + 21, True)])
        for room in (.003, .0012):
            self.assertFalse(self.observe(room, 24))
            self.assertFalse(self.observe(2 * room, 22))
            self.assertEqual(self.observe(room, 30), [(18 + 22 + 21, True)])

    def test_tapered_word_keeps_its_reference_only_until_the_pause(self):
        self.observe(.05, 35)
        self.observe(.02, 15)
        self.assertEqual(self.observe(.008, 30), [(50 + 21, True)])
        self.assertFalse(self.observe(.015, 100))
        self.assertEqual(self.observe(.008, 30), [(9 + 100 + 21, True)])

    def test_loud_plateau_at_moderate_contrast_does_not_end_speech(self):
        self.observe(.10, 35)
        self.assertFalse(self.observe(.04, 100))
        self.assertEqual(self.observe(0, 30), [(135 + 21, True)])

    def test_single_peak_cannot_turn_sustained_speech_into_room_tone(self):
        self.observe(.008, 35)
        self.observe(.20, 1)
        self.assertFalse(self.observe(.008, 100))
        self.assertEqual(self.observe(0, 30), [(136 + 21, True)])

    def test_long_turn_splits_at_low_energy_without_early_final(self):
        self.observe(0.02, 805)
        self.observe(0.005, 1)
        cuts = self.observe(0.02, 3500)
        self.assertEqual(cuts[0], (805, False))
        self.assertGreater(len(cuts), 3)
        self.assertFalse(any(final for _, final in cuts))
        cuts += self.observe(0, 125)
        self.assertTrue(cuts[-1][1])
        self.assertEqual(sum(n for n, _ in cuts), 805 + 1 + 3500 + 21)

    def test_repeated_turns_rearm(self):
        for turn in range(200):
            self.assertFalse(self.observe(0.025, 35))
            prefix = 18 if turn else 0
            self.assertEqual(self.observe(0, 40), [(prefix + 35 + 21, True)])


class DependencyTests(unittest.TestCase):
    def test_standalone_library_failure_and_model_repair_have_different_next_steps(self):
        setup = "Set up → Listening → Download / verify Parakeet"
        for platform, repair in (("win32", "Reinstall the Cloudy EXE"),
                                 ("linux", "Replace the extracted Cloudy bundle")):
            for missing in ("numpy", "sounddevice", "onnxruntime", "model"):
                packages = {name: Mock() for name in ("sounddevice", "numpy", "onnx_asr", "onnxruntime")}
                if missing != "model":
                    packages[missing] = None
                status = Mock()
                mic = voice.Microphone(Mock(), status, Mock())
                with self.subTest(platform=platform, missing=missing), patch.dict(sys.modules, packages), \
                        patch.object(sys, "frozen", True, create=True), patch.object(sys, "platform", platform), \
                        patch.object(voice, "_model_dir", side_effect=FileNotFoundError("hidden")):
                    mic.start()
                    mic._run.worker.join(1)
                    self.assertFalse(mic.is_running)
                    message = status.call_args.args[0]
                    self.assertIn(setup if missing == "model" else repair, message)
                    self.assertNotIn(repair if missing == "model" else setup, message)
                    self.assertEqual("PortAudio" in message, platform == "linux" and missing == "sounddevice")
                    for detail in ("pip", "python", "--install-model", "hidden"):
                        self.assertNotIn(detail, message.lower())
                    packages["onnx_asr"].load_model.assert_not_called()

    def test_disabled_modules_never_start_capture_or_suggest_model_install(self):
        packages = ("sounddevice", "numpy", "onnx_asr", "onnxruntime")
        for missing in packages:
            with self.subTest(missing=missing):
                modules = {name: Mock() for name in packages}
                modules[missing] = None
                status = Mock()
                mic = voice.Microphone(Mock(), status, Mock())
                mic._capture = Mock()
                with patch.dict(sys.modules, modules), patch.object(voice, "_model_dir") as path:
                    if missing == "sounddevice":
                        self.assertEqual(voice.devices(), [])
                    mic.start()
                    mic._run.worker.join(1)
                    self.assertFalse(mic.is_running)
                    mic._capture.assert_not_called()
                    path.assert_not_called()
                    self.assertEqual(status.call_count, 2)
                    self.assertIn(missing.replace("_", "-"), status.call_args.args[0].lower())
                    self.assertNotIn("--install-model", status.call_args.args[0])

    def test_disabled_input_needs_no_modules(self):
        with patch.dict(sys.modules, dict.fromkeys(("sounddevice", "numpy", "onnx_asr", "onnxruntime"))), \
             patch.object(voice, "_model_dir", side_effect=FileNotFoundError):
            mic = voice.Microphone(Mock(), Mock(), Mock())
            mic.stop()
            self.assertFalse(mic.is_running)
            self.assertEqual(set(voice.doctor().values()), {"missing"})
            self.assertEqual(voice.devices(), [])

    def test_unavailable_native_backend_or_discovery_failure(self):
        backend = Mock()
        backend.query_devices.side_effect = OSError("hidden")
        with patch.dict(sys.modules, {"sounddevice": backend}), \
             patch.object(voice.importlib.util, "find_spec", side_effect=RuntimeError("hidden")), \
             patch.object(voice, "_model_dir", side_effect=OSError("hidden")):
            self.assertEqual(set(voice.doctor().values()), {"unavailable"})
            self.assertEqual(voice.devices(), [])
        backend.InputStream.assert_not_called()

    def test_missing_model_with_runtime_never_reaches_loader(self):
        packages = {name: Mock() for name in ("sounddevice", "numpy", "onnx_asr", "onnxruntime")}
        status = Mock()
        mic = voice.Microphone(Mock(), status, Mock())
        with patch.dict(sys.modules, packages), \
             patch.object(voice, "_model_dir", side_effect=FileNotFoundError("hidden")):
            mic.start()
            mic._run.worker.join(1)
            self.assertFalse(mic.is_running)
            self.assertIn("--install-model", status.call_args.args[0])
            self.assertNotIn("hidden", status.call_args.args[0])
            packages["onnx_asr"].load_model.assert_not_called()
            packages["sounddevice"].InputStream.assert_not_called()

    def test_cancel_at_end_of_verification_does_not_initialize_runtime(self):
        cancel = Event()
        runtime = Mock()
        asr = Mock()

        def verified(*_):
            cancel.set()
            return True

        with patch.dict(sys.modules, {"onnxruntime": runtime, "onnx_asr": asr}), \
             patch.object(voice, "_model_dir", return_value=Path("unused")), \
             patch.object(voice, "_present", return_value=True), \
             patch.object(voice, "_matches", side_effect=verified):
            self.assertIsNone(voice._load_model(cancel))
            runtime.SessionOptions.assert_not_called()
            asr.load_model.assert_not_called()


class InputTests(unittest.TestCase):
    """Drive the actual stream loop with scalar channel levels and frame counts."""

    class Level(float):
        def copy(self):
            return self

    class Block:
        def __init__(self, size, levels):
            self.shape = (size, len(levels))
            self.levels = levels

        def __getitem__(self, index):
            return InputTests.Level(self.levels[index[1]])

    def setUp(self):
        self.status = Mock()
        self.text = Mock()
        self.mic = voice.Microphone(self.text, self.status, Mock(), device=7)
        self.run = voice._Run()
        self.addCleanup(self.run.close)
        self.sd = Mock(PortAudioError=OSError)
        self.sd.query_devices.return_value = dict(index=7, name="Test input", hostapi=0,
                                                 default_samplerate=48000, max_input_channels=2)
        self.stream = self.sd.InputStream.return_value
        self.stream.samplerate = 16000
        self.stream.active = True
        self.stream.read_available = 160
        self.np = SimpleNamespace(dot=lambda a, b: a * b * 160, concatenate=len)

    def statuses(self):
        return [c.args[0] for c in self.status.call_args_list]

    def capture(self):
        self.mic._capture(self.run, self.sd, self.np)

    def stall_after(self, levels):
        # Advance the fake clock only when the first driver runs dry.
        clock = Mock()
        clock.monotonic.return_value = 0
        self.stream.read.side_effect = [(self.Block(160, (level,)), False) for level in levels]

        def available(stream):
            if stream.read.call_count < len(levels):
                return 160
            clock.monotonic.return_value += 3
            return 0

        type(self.stream).read_available = property(available)
        return patch.object(voice, "time", clock)

    def test_startup_stall_pins_resolved_default_and_waits_for_new_signal(self):
        self.mic = voice.Microphone(self.text, self.status, Mock())
        second = Mock(active=True, samplerate=16000, read_available=160)
        second.read.side_effect = [(self.Block(160, (rms,)), False) for rms in (0, .02)]
        self.sd.InputStream.side_effect = [self.stream, second]
        self.status.side_effect = lambda value: self.run.close() if value == "Listening" else None
        closed = []
        second.start.side_effect = lambda: closed.append(self.stream.close.call_count)
        with self.stall_after([]):
            self.capture()
        self.assertEqual(closed, [1])
        self.assertEqual([c.args for c in self.sd.query_devices.call_args_list], [(None, "input"), (7, "input")])
        self.assertEqual([c.kwargs["device"] for c in self.sd.InputStream.call_args_list], [7, 7])
        self.assertEqual(second.read.call_count, 2)
        self.assertTrue(self.statuses()[0].startswith("No microphone signal"))
        self.assertEqual(self.statuses()[1:], ["Listening"])
        second.close.assert_called_once()

    def test_idle_stall_discards_preroll_and_keeps_first_new_utterance(self):
        second = Mock(active=True, samplerate=16000, read_available=160)
        second.read.side_effect = [(self.Block(160, (r,)), False) for r in [.02] * 12 + [0] * 30]
        self.sd.InputStream.side_effect = [self.stream, second]
        self.run.submit = Mock(side_effect=lambda *_: self.run.close())
        with self.stall_after([.0001] * 20):
            self.capture()
        self.assertEqual(self.statuses()[::2], ["Listening", "Listening"])
        self.assertTrue(self.statuses()[1].startswith("No microphone signal"))
        self.run.submit.assert_called_once_with([.02] * 12 + [0] * 21, 16000, True, None)
        self.text.assert_not_called()

    def test_second_timeout_is_terminal_and_never_reopens_again(self):
        second = Mock(active=True, samplerate=16000, read_available=0)
        self.stream.read_available = 0
        self.sd.InputStream.side_effect = [self.stream, second]
        with patch.object(voice, "_INPUT_TIMEOUT", 0):
            self.capture()
        self.assertTrue(self.run.cancel.is_set())
        self.assertEqual(self.sd.InputStream.call_count, 2)
        self.assertNotIn("Listening", self.statuses())
        self.assertIn("No microphone frames", self.statuses()[-1])
        second.close.assert_called_once()

    def test_failed_retry_uses_only_previously_working_format(self):
        second = Mock(samplerate=48000)
        second.start.side_effect = OSError("hidden")
        self.stream.samplerate = 48000
        self.sd.InputStream.side_effect = [OSError(), OSError(), self.stream, second]
        with self.stall_after([]):
            self.capture()
        calls = self.sd.InputStream.call_args_list
        self.assertEqual(len(calls), 4)
        self.assertEqual(calls[-1], calls[-2])
        self.assertEqual(calls[-1].kwargs["samplerate"], 48000)
        self.assertTrue(self.run.cancel.is_set())
        self.assertNotIn("hidden", str(self.statuses()))
        self.assertNotIn("Listening", self.statuses())
        second.close.assert_called_once()

    def test_reused_index_or_changed_host_never_opens_replacement(self):
        original = self.sd.query_devices.return_value
        for changed in (dict(name="Other"), dict(hostapi=1), dict(index=8), dict(name="")):
            with self.subTest(changed=changed):
                self.run = voice._Run()
                self.sd.reset_mock()
                self.sd.query_devices.side_effect = [original, dict(original, **changed)]
                with self.stall_after([]):
                    self.capture()
                self.assertTrue(self.run.cancel.is_set())
                self.sd.InputStream.assert_called_once()
                self.assertIn("changed", self.statuses()[-1])
                self.assertNotIn("Other", str(self.statuses()))

    def test_stop_during_reconnection_prevents_reopen(self):
        self.stream.close.side_effect = self.run.close
        with self.stall_after([]):
            self.capture()
        self.sd.query_devices.assert_called_once()
        self.sd.InputStream.assert_called_once()
        self.assertEqual(len(self.statuses()), 1)
        self.assertTrue(self.statuses()[0].startswith("No microphone signal"))

    def test_stall_during_onset_speech_multipart_or_queued_final_never_retries(self):
        for levels in ([.02, 0], [.02] * 20, [.02] * 1050, [.02] * 12 + [0] * 30):
            with self.subTest(windows=len(levels)):
                self.run = voice._Run()
                self.sd.reset_mock()
                with self.stall_after(levels):
                    self.capture()
                self.assertTrue(self.run.cancel.is_set())
                self.sd.InputStream.assert_called_once()
                self.assertTrue(self.run.jobs.empty())
                self.assertIn("No microphone frames", self.statuses()[-1])
        self.text.assert_not_called()

    def test_stall_during_inference_with_empty_queue_drops_late_result(self):
        def recognize(*args, **kwargs):
            with self.stall_after([]):
                self.capture()
            return "1"

        self.mic._model = Mock()
        self.mic._model.recognize.side_effect = recognize
        self.run.submit([1], 16000, True)
        self.mic._decode(self.run, self.np)
        self.sd.InputStream.assert_called_once()
        self.text.assert_not_called()

    def test_stall_during_blank_retry_cannot_reopen_or_deliver_late_text(self):
        self.mic._model = Mock()

        def recognize(*args, **kwargs):
            if self.mic._model.recognize.call_count == 1:
                return ""
            self.assertFalse(self.run.idle())
            with self.stall_after([]):
                self.capture()
            return "stale"

        self.mic._model.recognize.side_effect = recognize
        self.run.submit([.02] * 20, 16000, True)
        _drain(self.mic, self.run, _arrays())
        self.assertEqual(self.mic._model.recognize.call_count, 2)
        self.sd.InputStream.assert_called_once()
        self.assertIn("No microphone frames", self.statuses()[-1])
        self.text.assert_not_called()

    def test_finished_turn_allows_idle_retry_without_replaying_callback(self):
        self.mic._model = Mock()
        self.mic._model.recognize.return_value = "1"
        self.run.submit([1], 16000, True)
        second = Mock(active=True, samplerate=16000, read_available=160)
        second.read.return_value = self.Block(160, (.0001,)), False
        self.sd.InputStream.side_effect = [self.stream, second]
        # Stall only after the decoder has finished and asks for more work.
        take = self.run.jobs.get

        def get(block=True, timeout=None):
            if block and self.run.jobs.empty():
                with self.stall_after([.0001] * 10):
                    self.capture()
                raise voice.Empty
            return take(block, timeout)

        self.status.side_effect = lambda _: self.run.close() if second.read.called else None
        with patch.object(self.run.jobs, "get", side_effect=get):
            self.mic._decode(self.run, self.np)
        self.text.assert_called_once_with("1")
        self.assertEqual(self.sd.InputStream.call_count, 2)
        self.assertEqual(self.statuses()[-1], "Listening")

    def test_repeated_identical_commands_survive_rising_room_noise_on_one_stream(self):
        delivered, finished = Event(), Event()
        self.text.side_effect = lambda _: delivered.set()

        # Pace the fake driver by delivery, avoiding an artificial queue overflow.
        def reads():
            for room in [.0001] * 3 + [.006] * 40:
                for rms in [.02] * 35 + [room] * 30:
                    yield self.Block(160, (0, rms)), False
                if not delivered.wait(1):
                    return
                delivered.clear()
            self.stream.read_available = 0
            finished.set()
            yield self.Block(160, (0, .006)), False

        self.stream.read.side_effect = reads()
        with patch.dict(sys.modules, {"numpy": self.np, "sounddevice": self.sd}), \
             patch.object(voice, "_load_model") as load:
            load.return_value.recognize.return_value = "1"
            try:
                self.mic.start()
                self.assertTrue(finished.wait(2), self.text.call_count)
                self.assertTrue(self.mic.is_running)
                self.assertEqual(self.statuses(), ["Preparing local speech", "Listening"])
                self.assertEqual(self.text.call_count, 43)
                self.assertEqual(load.return_value.recognize.call_count, 43)
                self.sd.InputStream.assert_called_once()
                self.stream.close.assert_not_called()
            finally:
                self.mic.stop()
        self.stream.close.assert_called_once()

    def test_first_live_frame_counts_toward_minimum_and_status(self):
        def reads():
            self.assertNotIn("Listening", self.statuses())
            yield self.Block(160, (0, .02)), False
            self.assertEqual(self.statuses(), ["Listening"])
            yield from [(self.Block(160, (.02, -.02)), False)] * 11
            yield from [(self.Block(160, (0, 0)), False)] * 30

        self.stream.read.side_effect = reads()
        with self.assertRaises(StopIteration):
            self.mic._read(self.run, self.stream, 16000, self.np)
        self.assertEqual(self.statuses(), ["Listening"])
        _, frames, rate, final, _ = self.run.jobs.get_nowait()
        self.assertEqual((len(frames), rate, final), (33, 16000, True))
        self.assertEqual(frames[:12], [.02] * 12)

    def test_digital_zero_warns_once_and_recovers_without_reopening(self):
        quiet = [(self.Block(160, (0,)), False)] * 250
        live = [(self.Block(160, (.00001,)), False)] * 4
        self.stream.read.side_effect = quiet + live + quiet + live
        with self.assertRaises(StopIteration):
            self.mic._read(self.run, self.stream, 16000, self.np)
        messages = self.statuses()
        self.assertEqual(len(messages), 4)
        self.assertIn("mute", messages[0])
        self.assertEqual(messages, [messages[0], "Listening"] * 2)
        self.assertTrue(self.run.jobs.empty())

    def test_no_frames_times_out_without_listening_and_restarts_cleanly(self):
        # An index alone is not enough to authorize an automatic retry.
        del self.sd.query_devices.return_value["name"]
        self.stream.read_available = 0
        with patch.object(voice, "_INPUT_TIMEOUT", 0):
            self.capture()
        self.assertTrue(self.run.cancel.is_set())
        self.assertNotIn("Listening", self.statuses())
        self.assertIn("No microphone frames", self.statuses()[-1])
        self.stream.read.assert_not_called()
        self.stream.close.assert_called_once()
        self.run = voice._Run()
        self.stream.read_available = 160
        self.stream.read.return_value = self.Block(160, (.001,)), False
        self.status.side_effect = lambda _: self.run.close()
        self.capture()
        self.assertEqual(self.statuses()[-1], "Listening")
        self.assertEqual(self.stream.close.call_count, 2)
        self.assertTrue(self.run.jobs.empty())

    def test_bad_first_read_cannot_advertise_listening(self):
        for result in (OSError("hidden"), (self.Block(160, (.02,)), True),
                       (self.Block(159, (.02,)), False), (self.Block(160, ()), False),
                       (self.Block(160, (float("nan"),)), False)):
            with self.subTest(result=result):
                self.status.reset_mock()
                self.run = voice._Run()
                self.stream.read.side_effect = [result]
                self.capture()
                self.assertTrue(self.run.cancel.is_set())
                self.assertNotIn("Listening", self.statuses())
                self.assertNotIn("hidden", str(self.statuses()))
                self.assertTrue(self.run.jobs.empty())
        self.assertEqual(self.stream.close.call_count, 5)

    def test_overflow_cancels_partial_turn_before_device_cleanup(self):
        block = self.Block(160, (.02,))
        self.stream.read.side_effect = [(block, False)] * 1050 + [(block, True)]
        at_abort = []
        self.stream.abort.side_effect = lambda: at_abort.append((self.run.cancel.is_set(), self.run.jobs.qsize()))
        self.capture()
        self.assertEqual(at_abort, [(True, 0)])
        self.assertEqual(self.statuses()[0], "Listening")
        self.assertIn("lost", self.statuses()[-1])
        self.text.assert_not_called()

    def test_watchdog_preserves_one_retry_for_responsive_empty_polls(self):
        now = 100.0

        def empty(stream):
            nonlocal now
            now += voice._INPUT_TIMEOUT / 2
            return 0

        second = Mock(active=True, samplerate=16000)
        for stream in (self.stream, second):
            type(stream).read_available = property(empty)
        self.sd.InputStream.side_effect = [self.stream, second]
        with patch.object(voice, "time", SimpleNamespace(monotonic=lambda: now)):
            self.run.start_watchdog(self.status, loading=False)
            self.capture()
        self.assertEqual(self.sd.InputStream.call_count, 2)
        self.assertTrue(self.statuses()[0].startswith("No microphone signal. Reconnecting"))
        self.assertIn("No microphone frames", self.statuses()[-1])
        self.text.assert_not_called()

    def test_blocked_stream_start_times_out_before_driver_returns(self):
        entered, release, failed = Event(), Event(), Event()
        now = time.monotonic()

        def start():
            entered.set()
            release.wait(5)

        self.stream.start.side_effect = start
        self.status.side_effect = lambda msg: failed.set() if "timed out" in msg else None
        with patch.dict(sys.modules, {"numpy": self.np, "sounddevice": self.sd}), \
                patch.object(voice, "_load_model"), \
                patch.object(voice, "time", SimpleNamespace(monotonic=lambda: now)):
            self.mic.start()
            run = self.mic._run
            try:
                self.assertTrue(entered.wait(1))
                with run._state:
                    now += voice._INPUT_TIMEOUT
                    run._state.notify_all()
                self.assertTrue(failed.wait(1))
                self.assertFalse(self.mic.is_running)
                self.assertTrue(run.capture.is_alive())
                self.stream.close.assert_not_called()
            finally:
                release.set()
                self.mic.stop()
        self.assertEqual(len(self.statuses()), 2)
        self.assertIn("Microphone", self.statuses()[-1])
        self.sd.InputStream.assert_called_once()
        self.stream.read.assert_not_called()
        self.stream.close.assert_called_once()
        self.text.assert_not_called()

    def test_blocked_poll_rejects_late_decode_even_before_watchdog_runs(self):
        entered, release = Event(), Event()
        now = time.monotonic()
        turn = [.02] * 20 + [.0001] * 30
        self.stream.read.side_effect = [(self.Block(160, (rms,)), False) for rms in turn]

        def available(stream):
            if stream.read.call_count == len(turn):
                entered.set()
                release.wait(5)
            return 160

        def recognize(*args, **kwargs):
            nonlocal now
            entered.wait(2)
            now += voice._INPUT_TIMEOUT + 1
            return "stale"

        type(self.stream).read_available = property(available)
        with patch.dict(sys.modules, {"numpy": self.np, "sounddevice": self.sd}), \
                patch.object(voice, "_load_model") as load, patch.object(voice._Run, "_watch"), \
                patch.object(voice, "time", SimpleNamespace(monotonic=lambda: now)):
            load.return_value.recognize.side_effect = recognize
            self.mic.start()
            run = self.mic._run
            try:
                self.assertTrue(entered.wait(1))
                run.worker.join(1)
                self.text.assert_not_called()
                self.assertFalse(self.mic.is_running)
                self.assertIn("Microphone", self.statuses()[-1])
                self.assertIn("timed out", self.statuses()[-1])
                load.return_value.recognize.assert_called_once()
            finally:
                release.set()
                self.mic.stop()

    def test_device_error_retires_stuck_recognition_before_driver_cleanup(self):
        entered, release, closed = Event(), Event(), Event()
        self.addCleanup(release.set)

        def recognize(*args, **kwargs):
            entered.set()
            release.wait(3)
            return "stale"

        def reads():
            for rms in ([.02] * 20 + [.001] * 30) * 2:
                yield self.Block(160, (rms,)), False
            entered.wait(1)
            raise OSError("private detail")

        self.stream.read.side_effect = reads()
        self.stream.close.side_effect = closed.set
        with patch.dict(sys.modules, {"numpy": self.np, "sounddevice": self.sd}), \
             patch.object(voice, "_load_model") as load:
            load.return_value.recognize.side_effect = recognize
            self.mic.start()
            run = self.mic._run
            try:
                self.assertTrue(entered.wait(1))
                self.assertTrue(closed.wait(1))
                self.assertFalse(self.mic.is_running)
                self.assertTrue(run.jobs.empty())
                self.assertTrue(run.worker.is_alive())
                self.assertIn("Microphone interrupted", self.statuses()[-1])
            finally:
                release.set()
                run.worker.join(1)
                self.mic.stop()
        self.assertFalse(run.worker.is_alive())
        self.assertEqual(len(self.statuses()), 3)
        self.assertNotIn("private detail", str(self.statuses()))
        self.sd.InputStream.assert_called_once()
        load.return_value.recognize.assert_called_once()
        self.text.assert_not_called()

    def test_inactive_stream_rejects_even_buffered_input(self):
        self.stream.active = False
        self.capture()
        self.assertTrue(self.run.cancel.is_set())
        self.assertNotIn("Listening", self.statuses())
        self.stream.read.assert_not_called()

    def test_replacement_mic_waits_for_old_input_and_can_retry(self):
        other = voice.Microphone(self.text, self.status, Mock(), device=7)
        with self.mic._input, patch.object(voice, "_RESTART_SECONDS", .01):
            other._capture(self.run, self.sd, self.np)
        self.assertTrue(self.run.cancel.is_set())
        self.assertIn("closing", self.statuses()[-1])
        self.sd.InputStream.assert_not_called()
        fresh = voice._Run()
        self.stream.samplerate = 44100.0
        self.stream.read_available = 441
        self.stream.read.return_value = self.Block(441, (0, 0, 0, .02)), False
        self.status.side_effect = lambda _: fresh.close()
        other._capture(fresh, self.sd, self.np)
        self.stream.read.assert_called_once_with(441)
        self.assertEqual(self.statuses()[-1], "Listening")
        self.stream.close.assert_called_once()

    def test_start_failure_closes_before_same_device_format_retry(self):
        failed = Mock(samplerate=16000)
        failed.start.side_effect = OSError("hidden")
        selected = Mock(samplerate=44100.0)
        self.sd.InputStream.side_effect = [failed, OSError(), selected]
        stream, rate, retry = voice._open_input(self.sd, 7)
        self.assertIsNotNone(retry)
        self.assertIs(stream, selected)
        self.assertEqual(rate, 44100)
        failed.close.assert_called_once()
        selected.start.assert_called_once()
        self.assertEqual([(c.kwargs["device"], c.kwargs["samplerate"], c.kwargs["channels"])
                          for c in self.sd.InputStream.call_args_list],
                         [(7, 16000, 2), (7, 16000, 1), (7, 48000, 2)])


class PushToTalkTests(unittest.TestCase):
    """Exercise the public press/release API with fake drivers and scalar levels."""

    def setUp(self):
        self.sd = Mock(PortAudioError=OSError)
        self.sd.query_devices.return_value = dict(index=7, hostapi=0, name="Test",
                                                  max_input_channels=1, default_samplerate=16000)
        self.np = SimpleNamespace(dot=lambda a, b: a * b * 160, concatenate=len)
        modules = patch.dict(sys.modules, {"numpy": self.np, "sounddevice": self.sd})
        modules.start()
        self.addCleanup(modules.stop)
        loader = patch.object(voice, "_load_model")
        self.load = loader.start()
        self.addCleanup(loader.stop)
        self.model = self.load.return_value
        self.model.recognize.return_value = "1"
        self.events = []
        self.mode = "Guide"
        self.default = Mock()
        self.mic = voice.Microphone(self.default, self.events.append, Mock(), device=7,
                                    text_callback_for_turn=self.snapshot)
        self.addCleanup(self.mic.stop)

    def snapshot(self):
        mode = self.mode
        return lambda text: self.events.append((mode, text))

    def feed(self, levels, after_press=None):
        stream = self.sd.InputStream.return_value = Mock(active=True, samplerate=16000)
        done = Event()

        def available(driver):
            if driver.read.call_count < len(levels):
                return 160
            done.set()
            return 0

        type(stream).read_available = property(available)
        stream.read.side_effect = [(InputTests.Block(160, (r,)), False) for r in levels]
        token = self.mic.begin_push_to_talk()
        self.assertIsNotNone(token)
        if after_press:
            after_press()
        self.assertTrue(done.wait(2), self.events)
        return token

    def finish(self):
        run = self.mic._run
        for thread in (run.worker, run.capture):
            if thread and thread.ident is not None:
                thread.join(2)
                self.assertFalse(thread.is_alive())
        self.assertFalse(self.mic.is_running)

    def test_press_freezes_mode_pauses_and_long_cuts_wait_for_one_release(self):
        levels = [.02] * 1100 + [0] * 150 + [.02] * 20
        token = self.feed(levels)
        self.mode = "Act"
        self.mic.start()
        self.assertIsNone(self.mic.begin_push_to_talk())
        self.assertFalse(self.mic.end_push_to_talk(object()))
        self.model.recognize.assert_not_called()
        self.assertEqual(self.events, ["Preparing local speech", "Listening"])
        self.assertTrue(self.mic.end_push_to_talk(token))
        self.assertFalse(self.mic.end_push_to_talk(token))
        self.finish()
        self.assertEqual(self.events[2:], ["Transcribing push-to-talk.", ("Guide", "1"), "Push-to-talk finished."])
        self.model.recognize.assert_called_once_with(len(levels), sample_rate=16000)
        self.sd.InputStream.assert_called_once()
        self.sd.InputStream.return_value.close.assert_called_once()
        self.default.assert_not_called()

    def test_released_4860ms_blank_retries_same_whole_with_250ms_tail_once(self):
        np = _arrays()
        self.model.recognize.side_effect = ["", "  recovered  "]
        with patch.dict(sys.modules, {"numpy": np}):
            token = self.feed([.03] + [.02] * 484 + [.01])
            self.mode = "Act"
            self.model.recognize.assert_not_called()
            self.assertTrue(self.mic.end_push_to_talk(token))
            self.finish()
        first, retry = self.model.recognize.call_args_list
        self.assertEqual(first.kwargs, {"sample_rate": 16000})
        self.assertEqual(retry.kwargs, first.kwargs)
        self.assertEqual(len(first.args[0]), 77760)
        self.assertEqual(retry.args[0], first.args[0] + (0.,) * 4000)
        self.assertEqual(self.events[-2:], [("Guide", "recovered"), "Push-to-talk finished."])
        self.assertEqual(sum(isinstance(e, tuple) for e in self.events), 1)
        self.sd.InputStream.assert_called_once()
        self.default.assert_not_called()

    def test_cold_model_keeps_first_word_and_releases_device_before_decode(self):
        ready, closed = Event(), Event()
        self.addCleanup(ready.set)
        self.load.side_effect = lambda _: ready.wait(3) and self.model
        token = self.feed([.02] * 12)
        self.sd.InputStream.return_value.close.side_effect = closed.set
        self.assertTrue(self.mic.end_push_to_talk(token))
        self.assertTrue(closed.wait(1))
        self.assertTrue(self.mic.is_running)
        self.assertIsNone(self.mic.begin_push_to_talk())
        self.model.recognize.assert_not_called()
        ready.set()
        self.finish()
        self.model.recognize.assert_called_once_with(12, sample_rate=16000)
        self.assertIn(("Guide", "1"), self.events)

    def test_release_during_lookup_never_starts_late_stream(self):
        entered, release = Event(), Event()
        self.addCleanup(release.set)

        def lookup(*args):
            entered.set()
            release.wait(2)
            return self.sd.query_devices.return_value

        self.sd.query_devices.side_effect = lookup
        token = self.mic.begin_push_to_talk()
        self.assertTrue(entered.wait(1))
        self.assertTrue(self.mic.end_push_to_talk(token))
        release.set()
        self.finish()
        self.sd.InputStream.assert_not_called()
        self.model.recognize.assert_not_called()
        self.assertIn("No audio", self.events[-1])

    def test_release_drains_only_previously_observed_samples(self):
        entered, release = Event(), Event()
        self.addCleanup(release.set)
        stream = self.sd.InputStream.return_value = Mock(active=True, samplerate=16000,
                                                         read_available=160 * 12 + 73)

        def read(size):
            entered.set()
            release.wait(2)
            return InputTests.Block(size, (.02,)), False

        stream.read.side_effect = read
        token = self.mic.begin_push_to_talk()
        self.assertTrue(entered.wait(1))
        self.assertTrue(self.mic.end_push_to_talk(token))
        stream.read_available = 160 * 100
        release.set()
        self.finish()
        self.assertEqual([c.args[0] for c in stream.read.call_args_list], [160] * 12 + [73])
        self.model.recognize.assert_called_once_with(13, sample_rate=16000)

    def test_empty_short_and_silent_holds_never_decode(self):
        for levels in ([], [.02] * 5, [0] * 220, [.00001] * 20):
            with self.subTest(length=len(levels)):
                self.events.clear()
                token = self.feed(levels)
                self.assertTrue(self.mic.end_push_to_talk(token))
                self.finish()
                self.assertTrue(self.events[-1].startswith(("No audio", "No speech")))
                if len(levels) == 220:
                    self.assertNotIn("Listening", self.events)
                    self.assertTrue(any(v.startswith("No microphone signal") for v in self.events))
        self.model.recognize.assert_not_called()

    def test_stop_and_stale_release_cannot_commit_a_new_press(self):
        first = self.feed([.02] * 20)
        self.mic.stop()
        self.model.recognize.assert_not_called()
        self.mode = "Act"
        second = self.feed([.02] * 12)
        self.assertFalse(self.mic.end_push_to_talk(first))
        self.assertTrue(self.mic.end_push_to_talk(second))
        self.finish()
        self.model.recognize.assert_called_once_with(12, sample_rate=16000)
        self.assertEqual([e for e in self.events if isinstance(e, tuple)], [("Act", "1")])

    def test_continuous_session_refuses_press_and_release(self):
        started = Event()
        self.sd.InputStream.return_value = Mock(active=True, samplerate=16000, read_available=0)
        self.sd.InputStream.return_value.start.side_effect = started.set
        self.mic.start()
        self.assertTrue(started.wait(1))
        self.assertIsNone(self.mic.begin_push_to_talk())
        self.assertFalse(self.mic.end_push_to_talk(None))
        self.assertTrue(self.mic.is_running)
        self.mic.stop()
        self.sd.InputStream.assert_called_once()

    def test_hold_after_muted_start_rejects_room_but_keeps_a_soft_word(self):
        token = self.feed([0] * 210 + [.00105] * 40)
        self.assertTrue(self.mic.end_push_to_talk(token))
        self.finish()
        self.model.recognize.assert_not_called()
        self.assertEqual(self.events[-1], voice._NO_SPEECH)

        for tail in (0, 30):
            with self.subTest(silent_frames_before_release=tail):
                self.model.recognize.reset_mock()
                token = self.feed([0] * 60 + [.00125] * 12 + [0] * tail)
                self.assertTrue(self.mic.end_push_to_talk(token))
                self.finish()
                self.model.recognize.assert_called_once_with(72 + tail, sample_rate=16000)
                self.assertEqual(self.events[-2:], [("Guide", "1"), "Push-to-talk finished."])

    def test_quiet_hold_rejects_room_alone_and_uses_only_release_deadline(self):
        first = self.feed([.002] * 120)
        self.assertTrue(self.mic.end_push_to_talk(first))
        self.finish()
        self.model.recognize.assert_not_called()
        self.assertEqual(self.events[-1], voice._NO_SPEECH)

        with patch.object(voice, "_DECODE_SECONDS", 0):
            second = self.feed([.001] * 18 + [.002] * 15 + [.001] * 60 + [.002] * 15)
            self.model.recognize.assert_not_called()
            self.assertTrue(self.mic.end_push_to_talk(second))
            self.finish()
        self.model.recognize.assert_called_once_with(108, sample_rate=16000)
        self.assertEqual(self.events[-2:], [("Guide", "1"), "Push-to-talk finished."])

    def test_release_timeout_retires_late_recognition(self):
        entered, release, expired = Event(), Event(), Event()
        self.addCleanup(release.set)

        def recognize(*args, **kwargs):
            entered.set()
            release.wait(3)
            return "1"

        self.model.recognize.side_effect = recognize
        self.mic._on_status = lambda s: expired.set() if "timed out" in s else self.events.append(s)
        token = self.feed([.02] * 20)
        with patch.object(voice.threading, "Timer") as timer:
            self.assertTrue(self.mic.end_push_to_talk(token))
        self.assertTrue(entered.wait(1))
        delay, expire, args = timer.call_args.args
        self.assertEqual(delay, 30)
        timer.return_value.start.assert_called_once()
        expire(*args)
        self.assertTrue(expired.wait(1))
        self.assertFalse(self.mic.is_running)
        release.set()
        self.finish()
        self.assertNotIn(("Guide", "1"), self.events)
        self.assertNotIn("Push-to-talk finished.", self.events)
        self.assertIsNone(self.mic._model)
        self.model.recognize.side_effect = None
        self.model.recognize.return_value = "2"
        token = self.feed([.02] * 20)
        self.assertTrue(self.mic.end_push_to_talk(token))
        self.finish()
        self.assertEqual(self.load.call_count, 2)
        self.assertEqual(self.events[-2:], [("Guide", "2"), "Push-to-talk finished."])

    def test_late_text_expires_even_if_watchdog_cannot_run(self):
        token = self.feed([.02] * 20)
        with patch.object(voice.threading, "Timer"), patch.object(voice, "_RELEASE_SECONDS", 0):
            self.assertTrue(self.mic.end_push_to_talk(token))
            self.finish()
        self.model.recognize.assert_called_once()
        self.assertIn("timed out", self.events[-1])
        self.assertFalse(any(isinstance(e, tuple) for e in self.events))

    def test_stop_during_inference_then_new_hold_only_delivers_new_default_callback(self):
        entered, release = Event(), Event()
        self.addCleanup(release.set)
        self.mic = voice.Microphone(self.default, self.events.append, Mock(), device=7)
        self.addCleanup(self.mic.stop)

        def recognize(*args, **kwargs):
            if not entered.is_set():
                entered.set()
                release.wait(3)
                return "1"
            return "2"

        self.model.recognize.side_effect = recognize
        first = self.feed([.02] * 20)
        self.assertTrue(self.mic.end_push_to_talk(first))
        self.assertTrue(entered.wait(1))
        with patch.object(voice, "_STOP_SECONDS", .01):
            self.mic.stop()
        second = self.feed([.02] * 20, after_press=release.set)
        self.assertFalse(self.mic.end_push_to_talk(first))
        self.assertTrue(self.mic.end_push_to_talk(second))
        self.finish()
        self.default.assert_called_once_with("2")
        self.assertEqual(self.events.count("Push-to-talk finished."), 1)

    def test_input_lost_at_release_cannot_publish_previous_prefix(self):
        token = self.feed([.02] * 20)
        self.sd.InputStream.return_value.active = False
        self.mic.end_push_to_talk(token)
        self.finish()
        self.model.recognize.assert_not_called()
        self.assertNotIn("Push-to-talk finished.", self.events)

    def test_stall_overflow_and_duration_limit_never_retry_or_send_prefix(self):
        for fault in ("stall", "overflow", "too long"):
            with self.subTest(fault=fault):
                self.events.clear()
                self.sd.reset_mock()
                stream = self.sd.InputStream.return_value = Mock(active=True, samplerate=16000, read_available=160)
                stream.read.side_effect = [(InputTests.Block(160, (.02,)), i == 19 and fault == "overflow")
                                           for i in range(20)]
                if fault == "stall":
                    stream.read_available = 0
                with patch.object(voice, "_INPUT_TIMEOUT", 0 if fault == "stall" else 2), \
                     patch.object(voice, "_HOLD_SECONDS", .15 if fault == "too long" else 120):
                    token = self.mic.begin_push_to_talk()
                    self.finish()
                self.assertFalse(self.mic.end_push_to_talk(token))
                self.sd.InputStream.assert_called_once()
                stream.close.assert_called_once()
                self.assertIn({"stall": "No microphone frames", "overflow": "lost",
                               "too long": "too long"}[fault], self.events[-1])
        self.model.recognize.assert_not_called()

    def test_blank_tags_and_decoder_failure_are_terminal_without_text(self):
        for result in ("", "[BLANK_AUDIO]", "(coughing) [music]", "♪", "♪ [Music] ♪",
                       "(background music)", "[music playing].", "...", None, RuntimeError("hidden")):
            with self.subTest(result=result), patch.dict(sys.modules, {"numpy": _arrays()}):
                self.events.clear()
                self.model.recognize.reset_mock()
                self.model.recognize.side_effect = [result, ""]
                token = self.feed([.02] * 18)
                self.assertTrue(self.mic.end_push_to_talk(token))
                self.finish()
                self.assertEqual(self.model.recognize.call_count, 2 if result == "" else 1)
                if result == "":
                    self.assertEqual(self.events[-1], voice._NO_SPEECH)
                self.assertNotIn("hidden", str(self.events))
                self.assertTrue(self.events[-1].startswith(("No speech", "Could not recognize")))
                self.assertFalse(any(isinstance(e, tuple) for e in self.events))
        self.assertEqual(voice._spoken_text("  Type [music]  "), "Type [music]")
        self.assertEqual(voice._spoken_text("Play music"), "Play music")
        self.assertEqual(voice._spoken_text("Type (background music)"), "Type (background music)")


class BlankRetryTests(unittest.TestCase):
    def setUp(self):
        self.status, self.text = Mock(), Mock()
        self.mic = voice.Microphone(self.text, self.status, Mock())
        self.mic._model = Mock()
        self.recognize = self.mic._model.recognize
        self.run = voice._Run()
        self.addCleanup(self.run.close)

    def test_recovery_preserves_queue_callbacks_rate_and_next_success(self):
        first, second = Mock(), Mock()
        self.run.submit([.02] * 20, 48000, True, first)
        self.run.submit([.03] * 25, 48000, True, second)
        self.recognize.side_effect = [" \t", "first", "second"]
        np = _arrays(48000)
        _drain(self.mic, self.run, np)
        initial, retry, fresh = self.recognize.call_args_list
        self.assertEqual(retry.kwargs, {"sample_rate": 48000})
        self.assertEqual(retry.args[0], initial.args[0] + (0.,) * 12000)
        self.assertEqual(len(fresh.args[0]), 12000)
        np.pad.assert_called_once()
        first.assert_called_once_with("first")
        second.assert_called_once_with("second")
        self.text.assert_not_called()
        self.status.assert_not_called()

    def test_empty_short_quiet_sparse_and_invalid_input_cannot_retry(self):
        np = _arrays()
        for levels in ([], [.02] * 11, [0.] * 50, [.002] * 100, ([.02] * 5 + [0.] * 3) * 8,
                       [.02] * 20 + [math.nan], [math.inf] + [.02] * 20):
            self.run.submit(levels, 16000, True)
        self.run.submit([.02] * 20, 12345, True)
        self.recognize.return_value = ""
        _drain(self.mic, self.run, np)
        np.pad.assert_not_called()
        self.assertEqual(self.recognize.call_count, 8)
        self.status.assert_not_called()
        self.text.assert_not_called()

    def test_committed_speech_piece_can_recover_but_only_a_full_turn_can_run(self):
        self.run.submit([.03] * 429, 16000, False)
        self.run.submit([.04] * 566, 16000, False)
        self.run.submit([.05] * 45, 16000, True)
        self.run.submit([.04] * 40, 16000, True)
        self.recognize.side_effect = ["", "open", " ", "a new", "", "tab", "next"]
        np = _arrays()
        _drain(self.mic, self.run, np)
        self.assertEqual(self.text.call_count, 2)
        self.assertEqual([c.args[0] for c in self.text.call_args_list], ["open a new tab", "next"])
        self.assertEqual(self.recognize.call_count, 7)
        for first, retry in zip(self.recognize.call_args_list[:6:2], self.recognize.call_args_list[1:6:2]):
            self.assertEqual(retry.args[0], (0.,) * 3200 + first.args[0] + (0.,) * 5600)
            self.assertEqual(retry.kwargs, first.kwargs)
        self.status.assert_not_called()

    def test_blank_middle_after_reframing_drops_prefix_and_suffix_then_rearms(self):
        for final in (False, False, True, True):
            self.run.submit([.03] * 50, 16000, final)
        self.recognize.side_effect = ["open", "", "", "next command"]
        np = _arrays()
        _drain(self.mic, self.run, np)
        self.text.assert_called_once_with("next command")
        self.assertEqual(self.status.call_count, 1)
        np.pad.assert_called_once()
        self.assertEqual(self.recognize.call_count, 4)

    def test_blank_first_middle_or_last_piece_cannot_recover_a_partial(self):
        np = _arrays()
        for final in (False, True, False, False, True, False, True, True):
            self.run.submit([.02] * 20, 16000, final)
        # The remainder of each incomplete turn is discarded without inference.
        self.recognize.side_effect = ["", "prefix", "", "prefix", "", "next"]
        _drain(self.mic, self.run, np)
        np.pad.assert_not_called()
        self.assertEqual(self.recognize.call_count, 6)
        self.assertEqual(self.status.call_count, 3)
        self.text.assert_called_once_with("next")

    def test_held_partial_or_unreleased_job_cannot_become_a_final(self):
        for final in (False, True):
            hold = voice._Hold()
            if not final:
                hold.released.set()
                hold.deadline = time.monotonic() + voice._RELEASE_SECONDS
            run = voice._Run(hold)
            run.submit([.02] * 20, 16000, final)
            _drain(self.mic, run, _arrays())
            self.assertTrue(run.cancel.is_set())
        self.recognize.assert_not_called()
        self.text.assert_not_called()

    def test_second_blank_tag_or_failure_never_replays_or_merges(self):
        for _ in range(4):
            self.run.submit([.02] * 20, 16000, True)
        self.recognize.side_effect = ["", "", "", "[noise]", "", RuntimeError("private"), "fresh"]
        _drain(self.mic, self.run, _arrays())
        self.assertEqual(self.recognize.call_count, 7)
        self.status.assert_called_once_with("Could not recognize this request. Still listening.")
        self.text.assert_called_once_with("fresh")

    def test_stop_or_deadline_before_or_during_retry_does_not_publish(self):
        for fault in ("stop", "continuous timeout", "release timeout"):
            for stage in ("first", "padding", "retry"):
                with self.subTest(fault=fault, stage=stage):
                    hold = voice._Hold() if fault == "release timeout" else None
                    run = voice._Run(hold)
                    clock = Mock()
                    clock.monotonic.return_value = 100
                    budget = voice._RELEASE_SECONDS if hold else voice._DECODE_SECONDS
                    if hold:
                        hold.deadline = 100 + budget
                        hold.released.set()
                    self.recognize.reset_mock()
                    self.status.reset_mock()
                    np = _arrays()
                    pad = np.pad.side_effect

                    def interrupt(where):
                        if where == stage:
                            if fault == "stop":
                                run.close()
                            else:
                                clock.monotonic.return_value += budget

                    def recognize(*args, **kwargs):
                        first = self.recognize.call_count == 1
                        interrupt("first" if first else "retry")
                        return "" if first else "stale"

                    def prepare(*args, **kwargs):
                        interrupt("padding")
                        return pad(*args, **kwargs)

                    self.recognize.side_effect = recognize
                    np.pad.side_effect = prepare
                    with patch.object(voice, "time", clock):
                        run.submit([.02] * 20, 16000, True)
                        _drain(self.mic, run, np)
                    self.assertEqual(self.recognize.call_count, 2 if stage == "retry" else 1)
                    self.assertEqual(np.pad.call_count, int(stage != "first"))
                    self.text.assert_not_called()
                    if fault == "stop":
                        self.status.assert_not_called()
                    else:
                        self.assertTrue(run.timed_out)
                        self.status.assert_called_once_with(voice._RELEASE_TIMEOUT if hold else voice._DECODE_TIMEOUT)


class TurnCallbackTests(unittest.TestCase):
    def setUp(self):
        self.mode = "Guide"
        self.snapshots = []
        self.delivered = []
        self.default = Mock()
        self.run = voice._Run()
        self.addCleanup(self.run.close)
        self.mic = voice.Microphone(self.default, Mock(), lambda _: None,
                                    text_callback_for_turn=self.snapshot)
        self.mic._model = Mock()
        self.mic._model.recognize.return_value = "1"
        # Scalar RMS observations and frame counts only.
        self.np = SimpleNamespace(dot=lambda a, b: a * b * 160, concatenate=len)

    def snapshot(self):
        mode = self.mode
        self.snapshots.append(mode)
        return lambda text: self.delivered.append((mode, len(text.split())))

    def observe(self, levels):
        ticks = iter(levels)

        class Stream:
            active = True
            read_available = 160
            shape = (160, 1)

            def read(self, size):
                self.rms = next(ticks)
                return self, False

            def __len__(self):
                return 160

            def __getitem__(self, index):
                return self.rms

        with self.assertRaises(StopIteration):
            self.mic._read(self.run, Stream(), 16000, self.np)

    def test_continuous_blank_keeps_endpoint_tail_and_original_mode_once(self):
        def levels():
            yield from [.02] * 465 + [0.] * 125
            self.mode = "Act"
            yield from [.03] * 12 + [0.] * 30

        self.np = _arrays()
        self.observe(levels())
        self.mic._model.recognize.side_effect = ["", "two words", "next"]
        _drain(self.mic, self.run, self.np)
        first, retry, following = self.mic._model.recognize.call_args_list
        # Preserve all 210 ms already committed by the endpoint.
        self.assertEqual(first.args[0], (.02,) * 74400 + (0.,) * 3360)
        self.assertEqual(retry.args[0], first.args[0] + (0.,) * 4000)
        self.assertEqual(len(following.args[0]), (18 + 12 + 21) * 160)
        self.assertEqual(self.snapshots, ["Guide", "Act"])
        self.assertEqual(self.delivered, [("Guide", 2), ("Act", 1)])
        self.default.assert_not_called()

    def test_mode_switch_during_decode_only_affects_the_next_utterance(self):
        entered, release, finished = Event(), Event(), Event()
        self.addCleanup(release.set)

        def recognize(*args, **kwargs):
            entered.set()
            release.wait(3)
            return "1"

        self.mic._model.recognize.side_effect = recognize
        worker = Thread(target=self.mic._decode, args=(self.run, self.np), daemon=True)
        worker.start()
        self.observe([.02] * 20 + [0] * 30)
        self.assertTrue(entered.wait(1))
        self.mode = "Act"
        self.observe([.02] * 20 + [0] * 30)
        self.assertEqual(self.snapshots, ["Guide", "Act"])
        self.assertFalse(self.delivered)
        self.mode = "Guide"
        self.run.submit([1], 16000, True, lambda _: finished.set())
        release.set()
        self.assertTrue(finished.wait(1))
        self.run.close()
        worker.join(1)
        self.assertFalse(worker.is_alive())
        self.assertEqual(self.delivered, [("Guide", 1), ("Act", 1)])
        self.default.assert_not_called()

    def test_soft_repeats_after_two_turns_and_long_nonzero_quiet(self):
        def levels():
            quiet = [.0001]
            room = [.00105]
            yield from ([.03] * 18 + quiet * 30) * 2
            yield from quiet * 1600 + room * 40
            self.mode = "Act"
            yield from [.0021] * 12 + room * 30
            self.mode = "Guide"
            yield from [.0021] * 12 + room * 30

        self.observe(levels())
        _drain(self.mic, self.run, self.np)
        self.assertEqual(self.delivered, [("Guide", 1), ("Guide", 1), ("Act", 1), ("Guide", 1)])
        self.assertEqual([c.args[0] for c in self.mic._model.recognize.call_args_list], [39, 48, 51, 42])
        self.default.assert_not_called()

    def test_soft_word_ends_in_nonzero_quiet_at_calibration_boundary(self):
        self.np.concatenate = tuple
        self.observe([0] * 210 + [.00125] * 30 + [.0001] * 30)
        _drain(self.mic, self.run, self.np)
        self.mic._model.recognize.assert_called_once_with(
            (0,) * 18 + (.00125,) * 30 + (.0001,) * 21, sample_rate=16000)
        self.assertEqual(self.delivered, [("Guide", 1)])

    def test_first_room_frame_can_be_just_below_the_onset_minimum(self):
        room = [.00095, .00105, .001] * 4
        word = [.0021] * 12 + [.00105] * 30
        self.observe([0] * 210 + room + word + [.0001] * 210 + room + word)
        _drain(self.mic, self.run, self.np)
        self.assertEqual([c.args[0] for c in self.mic._model.recognize.call_args_list], [45, 45])
        self.assertEqual(self.delivered, [("Guide", 1), ("Guide", 1)])

    def test_onset_precedes_first_cut_and_all_parts_use_one_callback(self):
        def levels():
            yield from [0] * 20
            self.assertFalse(self.snapshots)
            yield .02
            self.mode = "Act"
            yield from [.02] * 2100
            yield from [0] * 125

        self.observe(levels())
        pieces = self.run.jobs.qsize()
        self.assertGreater(pieces, 2)
        self.assertEqual(self.snapshots, ["Guide"])
        self.run.submit([1], 16000, True, lambda _: self.run.close())
        self.mic._decode(self.run, self.np)
        self.assertEqual(self.delivered, [("Guide", pieces)])
        self.default.assert_not_called()

    def test_short_turn_releases_callback_and_onset_gap_keeps_the_next_one(self):
        def levels():
            yield from [.02] * 9 + [0] * 30
            self.mode = "Act"
            yield from [.02] * 4 + [0] * 2
            self.mode = "Guide"
            yield from [.02] * 20 + [0] * 30

        self.observe(levels())
        self.run.submit([1], 16000, True, lambda _: self.run.close())
        self.mic._decode(self.run, self.np)
        self.assertEqual(self.snapshots, ["Guide", "Act"])
        self.assertEqual(self.delivered, [("Act", 1)])
        self.default.assert_not_called()

    def test_sparse_bursts_cannot_pin_act_for_a_later_guide_request(self):
        def levels():
            self.mode = "Act"
            yield from ([.02] * 4 + [0] * 3) * 6
            self.mode = "Guide"
            yield from [.02] * 20 + [0] * 30

        self.observe(levels())
        self.run.submit([1], 16000, True, lambda _: self.run.close())
        self.mic._decode(self.run, self.np)
        self.assertEqual(self.delivered, [("Guide", 1)])
        self.default.assert_not_called()

    def test_stop_discards_queued_turn_and_its_callback(self):
        self.observe([.02] * 20 + [0] * 30)
        self.assertEqual(self.snapshots, ["Guide"])
        self.assertEqual(self.run.jobs.qsize(), 1)
        self.run.close()
        self.assertTrue(self.run.jobs.empty())
        self.mic._decode(self.run, self.np)
        self.mic._model.recognize.assert_not_called()
        self.assertFalse(self.delivered)
        self.default.assert_not_called()


class StateTests(unittest.TestCase):
    def setUp(self):
        self.level = Mock()
        self.status = Mock()
        self.text = Mock()
        self.mic = voice.Microphone(self.text, self.status, self.level)
        # Counts stand in for whole jobs at the capture/decoder boundary.
        self.np = Mock()
        self.np.concatenate.side_effect = lambda count: count
        self.sd = Mock()
        modules = patch.dict(sys.modules, {"numpy": self.np, "sounddevice": self.sd})
        modules.start()
        self.addCleanup(modules.stop)
        model = patch.object(voice, "_load_model")
        self.load = model.start()
        self.addCleanup(model.stop)
        self.recognize = self.load.return_value.recognize
        self.recognize.return_value = "1"
        self.mic._capture = Mock()
        self.addCleanup(self.mic.stop)

    def test_device_list_uses_original_indices_and_never_opens(self):
        self.sd.query_devices.return_value = [
            {"max_input_channels": 0}, {"max_input_channels": 2, "name": "1"},
        ]
        self.assertEqual(voice.devices(), [(1, "1")])
        self.sd.InputStream.assert_not_called()

    def test_input_fallback_keeps_explicit_index(self):
        self.sd.PortAudioError = OSError
        self.sd.query_devices.return_value = {
            "index": 4, "default_samplerate": 48000, "max_input_channels": 1,
        }
        self.sd.InputStream.side_effect = [OSError(), Mock(samplerate=48000)]
        self.assertEqual(voice._open_input(self.sd, 4)[1], 48000)
        self.assertEqual([c.kwargs["device"] for c in self.sd.InputStream.call_args_list], [4, 4])
        self.sd.query_devices.assert_called_once_with(4, "input")

    def test_cancellation_during_device_lookup_prevents_open(self):
        cancelled = Event()

        def query(*args):
            cancelled.set()
            return {"index": 4, "default_samplerate": 48000, "max_input_channels": 1}

        self.sd.query_devices.side_effect = query
        with self.assertRaises(RuntimeError):
            voice._open_input(self.sd, 4, cancelled)
        self.sd.InputStream.assert_not_called()

    def test_unavailable_device_cannot_redirect_to_default(self):
        self.sd.query_devices.return_value = {"index": 0}
        with self.assertRaises(ValueError):
            voice._open_input(self.sd, 4)
        self.sd.InputStream.assert_not_called()

    def test_doctor_no_paths_devices_or_imports(self):
        with patch.object(voice, "_model_dir", side_effect=OSError("hidden")), \
             patch.object(voice.importlib.util, "find_spec", return_value=None):
            result = voice.doctor()
        self.assertEqual(len(result), 5)
        self.assertEqual(set(result.values()), {"missing", "unavailable"})
        self.assertFalse(self.sd.mock_calls)
        self.load.assert_not_called()

    def test_nonblocking_start_and_idempotent_stop_during_load(self):
        entered, release = Event(), Event()
        self.addCleanup(release.set)

        def load(cancel):
            entered.set()
            release.wait(3)
            return object()

        self.load.side_effect = load
        self.mic.start()
        self.assertTrue(entered.wait(1))
        self.assertTrue(self.mic.is_running)
        self.mic.start()
        run = self.mic._run
        start = time.monotonic()
        self.mic.stop()
        self.mic.stop()
        self.assertLess(time.monotonic() - start, 1)
        self.assertFalse(self.mic.is_running)
        release.set()
        run.worker.join(1)
        self.load.assert_called_once()
        self.mic._capture.assert_not_called()
        self.text.assert_not_called()

    def test_blocked_load_times_out_before_capture_and_discards_late_model(self):
        entered, release, failed = Event(), Event(), Event()
        self.addCleanup(release.set)

        def load(cancel):
            entered.set()
            release.wait(3)
            return Mock()

        self.load.side_effect = load
        self.status.side_effect = lambda msg: failed.set() if "timed out" in msg else None
        with patch.object(voice, "_LOAD_SECONDS", .15):
            self.mic.start()
            run = self.mic._run
            self.assertTrue(entered.wait(1))
            self.assertTrue(failed.wait(1))
            self.assertFalse(self.mic.is_running)
            self.assertTrue(run.worker.is_alive())
            release.set()
            run.worker.join(1)
        self.assertIsNone(self.mic._model)
        self.mic._capture.assert_not_called()
        self.assertEqual(self.status.call_count, 2)
        self.text.assert_not_called()

    def test_delayed_watchdog_cannot_publish_late_multipart_result_or_error(self):
        clock = Mock()
        for failure in (False, True):
            with self.subTest(failure=failure):
                clock.monotonic.return_value = 100
                self.status.reset_mock()
                self.recognize.reset_mock()

                def submit(run, *_):
                    for final in (False, True, True):
                        run.submit(1, 16000, final)

                def recognize(*args, **kwargs):
                    if self.recognize.call_count == 1:
                        return "prefix"
                    clock.monotonic.return_value += voice._DECODE_SECONDS
                    if failure:
                        raise RuntimeError("private detail")
                    return "late"

                self.mic._capture.side_effect = submit
                self.recognize.side_effect = recognize
                # Simulate a native call that prevents the timer from running.
                with patch.object(voice, "time", clock), patch.object(voice._Run, "start_watchdog"):
                    self.mic.start()
                    run = self.mic._run
                    run.worker.join(1)
                self.assertFalse(run.worker.is_alive())
                self.assertFalse(self.mic.is_running)
                self.assertTrue(run.jobs.empty())
                self.assertIsNone(self.mic._model)
                self.assertEqual(self.recognize.call_count, 2)
                self.assertEqual(self.status.call_count, 2)
                self.assertEqual(self.status.call_args.args, (voice._DECODE_TIMEOUT,))
                self.text.assert_not_called()
        self.assertEqual(self.load.call_count, 2)

    def test_queue_wait_counts_against_the_deadline_for_each_piece(self):
        clock = Mock()
        clock.monotonic.return_value = 100
        run = voice._Run()
        self.addCleanup(run.close)
        self.mic._model = self.load.return_value

        def recognize(*args, **kwargs):
            clock.monotonic.return_value += voice._DECODE_SECONDS * .6
            return "on time" if self.recognize.call_count == 1 else "late"

        self.recognize.side_effect = recognize
        with patch.object(voice, "time", clock):
            run.submit(1, 16000, True)
            run.submit(1, 16000, True)
            worker = Thread(target=self.mic._decode, args=(run, self.np), daemon=True)
            worker.start()
            worker.join(1)
        self.assertFalse(worker.is_alive())
        self.assertTrue(run.cancel.is_set())
        self.text.assert_called_once_with("on time")
        self.status.assert_called_once_with(voice._DECODE_TIMEOUT)

    def test_stuck_previous_session_cannot_leave_restart_preparing_forever(self):
        with self.mic._engine, patch.object(voice, "_RESTART_SECONDS", 0.02):
            self.mic.start()
            self.mic._run.worker.join(1)
            self.assertFalse(self.mic.is_running)
            self.assertEqual(self.status.call_count, 2)
            self.load.assert_not_called()
            self.mic._capture.assert_not_called()

    def test_one_callback_per_final_and_one_load_across_restarts(self):
        done = Event()

        def put_counts(run, *_):
            for final in (False, False, True, True, True):
                run.submit(1, 16000, final)

        self.mic._capture.side_effect = put_counts
        self.text.side_effect = lambda _: done.set() if self.text.call_count % 3 == 0 else None
        for _ in range(4):
            done.clear()
            self.mic.start()
            self.assertTrue(done.wait(1))
            self.mic.stop()
        self.assertEqual(self.load.call_count, 1)
        self.assertEqual(self.recognize.call_count, 20)
        self.assertEqual(self.text.call_count, 12)

    def test_late_inference_and_events_cannot_cross_restart(self):
        entered, release, fresh = Event(), Event(), Event()
        self.addCleanup(release.set)

        def decode(*args, **kwargs):
            entered.set()
            release.wait(3)
            return "1"

        self.mic._capture.side_effect = lambda run, *_: run.submit(1, 16000, True)
        self.recognize.side_effect = decode
        self.mic.start()
        self.assertTrue(entered.wait(1))
        old = self.mic._run
        self.mic.stop()
        self.mic._capture.side_effect = lambda *_: fresh.set()
        self.mic.start()
        old.emit(self.level, 0.5)
        old.emit(self.status, "1")
        release.set()
        self.assertTrue(fresh.wait(1))
        self.assertEqual(self.status.call_count, 2)
        self.level.assert_not_called()
        self.text.assert_not_called()
        self.assertTrue(self.mic.is_running)

    def test_blank_middle_cannot_publish_a_partial_turn(self):
        self.recognize.side_effect = ["1", "", "1"]
        done = Event()
        self.text.side_effect = lambda _: done.set()

        def put_counts(run, *_):
            for final in (False, False, True, True):
                run.submit(1, 16000, final)

        self.mic._capture.side_effect = put_counts
        self.mic.start()
        self.assertTrue(done.wait(1))
        self.assertTrue(self.mic.is_running)
        self.assertEqual(self.text.call_count, 1)
        self.assertEqual(len(self.text.call_args.args[0]), 1)
        self.assertEqual(self.recognize.call_count, 3)
        self.assertEqual(self.status.call_count, 2)

    def test_blank_turn_rearms_without_publishing(self):
        self.recognize.side_effect = ["", "1"]
        done = Event()
        self.text.side_effect = lambda _: done.set()

        def put_counts(run, *_):
            for _ in range(2):
                run.submit(1, 16000, True)

        self.mic._capture.side_effect = put_counts
        self.mic.start()
        self.assertTrue(done.wait(1))
        self.assertEqual(self.text.call_count, 1)
        self.assertEqual(self.recognize.call_count, 2)
        self.assertTrue(self.mic.is_running)

    def test_model_failure_stops_before_capture_and_hides_exception(self):
        self.load.side_effect = ValueError("hidden")
        self.mic.start()
        self.mic._run.worker.join(1)
        self.assertFalse(self.mic.is_running)
        self.assertNotIn("hidden", str(self.status.call_args_list))
        self.mic._capture.assert_not_called()

    def test_stop_from_callback_suppresses_queued_jobs(self):
        done = Event()

        def stop(_):
            self.mic.stop()
            done.set()

        def put_counts(run, *_):
            for _ in range(3):
                run.submit(1, 16000, True)

        self.mic._capture.side_effect = put_counts
        self.text.side_effect = stop
        self.mic.start()
        self.assertTrue(done.wait(1))
        self.assertFalse(self.mic.is_running)
        self.assertEqual(self.recognize.call_count, 1)
        self.assertEqual(self.text.call_count, 1)

    def test_transient_failure_discards_whole_turn_then_recovers(self):
        done = Event()
        self.recognize.side_effect = ["1", RuntimeError("hidden"), "1", "1"]
        self.text.side_effect = lambda _: done.set() if self.text.call_count == 2 else None

        def put_counts(run, *_):
            for final in (False, False, True, True, True):
                run.submit(1, 16000, final)

        self.mic._capture.side_effect = put_counts
        self.mic.start()
        self.assertTrue(done.wait(1))
        self.assertTrue(self.mic.is_running)
        self.assertEqual(self.recognize.call_count, 4)
        self.assertEqual([len(c.args[0]) for c in self.text.call_args_list], [1, 1])
        self.assertNotIn("hidden", str(self.status.call_args_list))

    def test_repeated_decoder_failures_stop_and_allow_clean_reload(self):
        self.recognize.side_effect = RuntimeError("hidden")

        def put_counts(run, *_):
            for _ in range(6):
                run.submit(1, 16000, True)

        self.mic._capture.side_effect = put_counts
        self.mic.start()
        old = self.mic._run
        old.worker.join(1)
        self.assertFalse(self.mic.is_running)
        self.assertTrue(old.jobs.empty())
        self.assertEqual(self.recognize.call_count, 3)
        self.text.assert_not_called()
        self.assertNotIn("hidden", str(self.status.call_args_list))
        self.assertIsNone(self.mic._model)

        done = Event()
        self.recognize.side_effect = None
        self.text.side_effect = lambda _: done.set()
        self.mic._capture.side_effect = lambda run, *_: run.submit(1, 16000, True)
        self.mic.start()
        self.assertTrue(done.wait(1))
        self.assertEqual(self.load.call_count, 2)
        self.assertEqual(self.text.call_count, 1)

    def test_backlog_lost_final_does_not_join_next_request(self):
        run = voice._Run()
        self.mic._model = self.load.return_value
        for _ in range(11):
            self.assertTrue(run.submit(1, 16000, True))
        self.assertTrue(run.submit(1, 16000, False))
        self.assertFalse(run.submit(1, 16000, True))

        def count(_):
            if self.text.call_count == 1:
                run.submit(1, 16000, True)
            if self.text.call_count == 12:
                run.close()

        self.text.side_effect = count
        worker = Thread(target=self.mic._decode, args=(run, self.np), daemon=True)
        worker.start()
        worker.join(1)
        run.close()
        self.assertFalse(worker.is_alive())
        self.assertEqual(self.recognize.call_count, 13)
        self.assertEqual(self.text.call_count, 12)
        self.assertTrue(all(len(c.args[0]) == 1 for c in self.text.call_args_list))

    def test_backlog_lost_middle_suppresses_suffix_even_after_space_frees(self):
        run = voice._Run()
        for _ in range(12):
            run.submit(1, 16000, False)
        self.assertFalse(run.submit(1, 16000, False))
        run.jobs.get_nowait()
        run.submit(1, 16000, True)
        self.assertEqual(run.jobs.qsize(), 11)
        run.submit(1, 16000, True)
        self.assertEqual(run.jobs.qsize(), 12)
        self.assertTrue(run.close())
        self.assertTrue(run.jobs.empty())
        run.submit(1, 16000, True)
        self.assertTrue(run.jobs.empty())

    def test_cancel_during_preparation_never_enters_decoder(self):
        done = Event()

        def cancel(count):
            self.mic.stop()
            done.set()
            return count

        self.np.concatenate.side_effect = cancel
        self.mic._capture.side_effect = lambda run, *_: run.submit(1, 16000, True)
        self.mic.start()
        self.assertTrue(done.wait(1))
        self.assertFalse(self.mic.is_running)
        self.recognize.assert_not_called()
        self.text.assert_not_called()

    def test_cancel_during_native_call_drops_pending_counts_immediately(self):
        ready, release = Event(), Event()
        self.addCleanup(release.set)

        def decode(*args, **kwargs):
            ready.set()
            release.wait(3)
            raise RuntimeError("hidden")

        def put_counts(run, *_):
            for _ in range(8):
                run.submit(1, 16000, True)

        self.recognize.side_effect = decode
        self.mic._capture.side_effect = put_counts
        self.mic.start()
        self.assertTrue(ready.wait(1))
        old = self.mic._run
        old.capture.join(1)
        self.assertEqual(old.jobs.qsize(), 7)
        with patch.object(voice, "_STOP_SECONDS", 0.02):
            self.mic.stop()
        self.assertTrue(old.jobs.empty())
        release.set()
        old.worker.join(1)
        self.assertFalse(old.worker.is_alive())
        self.assertEqual(self.status.call_count, 1)
        self.text.assert_not_called()

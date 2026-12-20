"""Real Portable voice workers, GUI dispatch and Engine, with no Tk or hardware."""

from collections import deque
from contextlib import ExitStack
from pathlib import Path
import queue
import sys
from threading import Event
import time
from types import SimpleNamespace
import unittest
from unittest.mock import MagicMock, Mock, call, patch

sys.path.insert(0, str(Path(__file__).resolve().parent))
try:
    from test_gui import Variable, gui
    from test_native_desktop_sequence import Editor
    import test_voice
finally:
    sys.path.pop(0)


class Input:
    """One driver. A marker acknowledges all prior scalar windows were consumed."""

    samplerate = 16000

    def __init__(self):
        self.windows = deque()
        self.active = False
        self.close = Mock()

    def start(self):
        self.active = True

    def abort(self):
        self.active = False

    @property
    def read_available(self):
        if self.windows and isinstance(self.windows[0], Event):
            self.windows.popleft().set()
        return 160 if self.windows else 0

    def read(self, size):
        return test_voice.InputTests.Block(size, (0, self.windows.popleft())), False

    def feed(self, levels):
        consumed = Event()
        self.windows.extend((*levels, consumed))
        if not consumed.wait(3):
            raise AssertionError("Capture stopped consuming input")


class Inbox(queue.SimpleQueue):
    """Wake the headless event loop on worker output without timing sleeps."""

    def __init__(self):
        super().__init__()
        self.changed = Event()
        self.finals = 0

    def put(self, event):
        if event[0] in ("speech", "guide_speech"):
            self.finals += 1
        super().put(event)
        self.changed.set()


class VoiceSessionTests(unittest.TestCase):
    def setUp(self):
        patches = ExitStack()
        self.addCleanup(patches.close)
        use = patches.enter_context
        tk = MagicMock()
        tk.StringVar = Variable
        tk.BooleanVar = lambda root: Variable(root, False)
        tk.TclError = RuntimeError
        tk.Entry.return_value.get.return_value = ""
        for widget in (tk.Button, tk.Frame, tk.Label, tk.ttk.Combobox):
            widget.side_effect = lambda *args, **kwargs: MagicMock()
        self.sd = Mock(PortAudioError=OSError)
        self.sd.query_devices.return_value = dict(index=7, hostapi=0, name="Fake",
                                                 max_input_channels=2, default_samplerate=16000)
        np = SimpleNamespace(dot=lambda a, b: a * b * 160, concatenate=len)
        use(patch.dict(sys.modules, {"tkinter": tk, "numpy": np, "sounddevice": self.sd,
                                     "onnx_asr": None, "onnxruntime": None}))
        use(patch.object(gui.voice, "_model_dir", return_value=Path("fixture")))
        self.snapshot = use(patch.object(gui.voice, "_model_snapshot",
                                         return_value=dict.fromkeys(gui.voice._FILES, (1, 2, 3, 4))))
        self.load = use(patch.object(gui.voice, "_load_model"))
        self.model = self.load.return_value
        use(patch.object(gui, "QuickTray"))
        use(patch.object(gui, "_mark", return_value=None))
        self.minimize = use(patch.object(gui, "_minimize"))
        self.planner = use(patch.object(gui, "planner_for", side_effect=AssertionError("Unexpected planner")))
        self.grab = use(patch.object(gui, "_capture", side_effect=AssertionError("Unexpected capture")))

        self.root = MagicMock()
        self.root.winfo_reqwidth.return_value = self.root.winfo_reqheight.return_value = 600
        self.root.winfo_screenwidth.return_value = 1440
        self.root.state.return_value = "normal"
        self.minimize.side_effect = lambda root: setattr(root.state, "return_value", "iconic")
        self.root.deiconify.side_effect = lambda: setattr(self.root.state, "return_value", "normal")
        self.editor = Editor(lambda: None)
        self.ui = gui._Preview(self.root, self.editor)
        self.ui.device.current.return_value = 0
        self.keys = dict(c.args for c in self.root.bind.call_args_list)
        self.f8 = SimpleNamespace(keycode=74, state=0)
        self.ui.events = Inbox()
        self.callbacks = deque()
        self.root.after_idle.side_effect = self.callbacks.append
        self.root.after.side_effect = self.schedule
        self.results = []
        event = self.ui._event

        def receive(kind, owner, value):
            event(kind, owner, value)
            if kind == "done":
                self.results.append(value)

        self.ui._event = receive
        self.mics = []
        self.addCleanup(self.stop_workers)

    def stop_workers(self):
        if self.ui.current:
            self.ui.current.cancel.set()
        for mic in self.mics:
            mic.stop()
        self.ui._local_recognizer.clear()
        self.grab.assert_not_called()

    def schedule(self, delay, callback):
        # Drive the recurring poll ourselves. Run actual scheduled task starts.
        if callback != self.ui._poll:
            self.callbacks.append(callback)

    def pump(self, until):
        deadline = time.monotonic() + 3
        while True:
            self.ui.events.changed.clear()
            self.ui._poll()
            while self.callbacks:
                self.callbacks.popleft()()
            if until():
                return
            left = deadline - time.monotonic()
            if left <= 0 or (self.ui.events.empty() and not self.ui.events.changed.wait(left)):
                self.fail(f"Event loop stalled after {len(self.results)} tasks, "
                          f"{self.ui.voice_state.get()}, {self.ui.state.get()}")

    def start(self, hold=False):
        self.driver = self.sd.InputStream.return_value = Input()
        if hold:
            self.keys["<KeyPress-F8>"](self.f8)
        else:
            self.ui._toggle_mic()
        self.assertIsNotNone(self.ui.mic)
        self.mics.append(self.ui.mic)
        return self.ui.mic

    def finish_tasks(self, count):
        self.pump(lambda: len(self.results) >= count and not self.ui.current
                  and not self.ui.pending and not self.ui.stopping_mic)
        self.assertEqual(len(self.results), count)

    def test_burst_crosses_poll_limit_and_rearms_after_quiet(self):
        words = ["A", "B", "C", "D", "D", "E", "F", "G", "H", "I"]
        self.model.recognize.side_effect = ["type " + word for word in words] + ["press backspace", "type Z"]
        mic = self.start()
        # The room rises after turn three. Leave the UI unpolled through
        # the whole burst, below the decoder's twelve-piece queue limit.
        self.driver.feed(([.02] * 35 + [.0001] * 30) * 3 + ([.02] * 35 + [.006] * 30) * 7)
        self.assertGreater(self.ui.events.qsize(), 64)
        self.finish_tasks(10)
        self.assertEqual(self.editor.text, "ABCDDEFGHI")
        self.driver.feed([0] * 210)
        self.pump(lambda: self.ui.no_signal)
        self.assertFalse(self.ui.listening)
        self.driver.feed(([.02] * 20 + [0] * 30) * 2)
        self.finish_tasks(12)
        self.assertEqual(self.editor.actions, [("editor", "type", word) for word in words] +
                         [("editor", "key", "backspace"), ("editor", "type", "Z")])
        self.assertEqual(self.editor.text, "ABCDDEFGHZ")
        self.assertEqual([(r.outcome, r.actions, r.calls, r.captures) for r in self.results],
                         [("sent", 1, 0, 0)] * 12)
        self.assertTrue(self.ui.listening and mic.is_running)
        self.assertIs(self.ui.mic, mic)
        self.sd.InputStream.assert_called_once()
        self.assertEqual(self.model.recognize.call_count, 12)
        self.planner.assert_not_called()

    def test_quiet_room_after_signal_loss_allows_spoken_stop_and_restart(self):
        room = [.00105]
        word = [.0021] * 12 + room * 30
        self.model.recognize.side_effect = ["type first", "stop", "type preview", "type next"]
        first = self.start()
        self.driver.feed([.02] * 20 + [0] * 30)
        self.finish_tasks(1)
        self.driver.feed([0] * 210)
        self.pump(lambda: self.ui.no_signal)
        self.driver.feed(room * 40 + word)
        self.pump(lambda: self.ui.mic is None and not self.ui.stopping_mic)
        self.assertEqual(self.model.recognize.call_count, 2)
        self.assertFalse(first.is_running)
        self.driver.close.assert_called_once()

        # Startup zeros can be shorter than the signal warning. The first
        # real word after calibration must use its own mode, even mid-switch.
        current = self.start()
        self.driver.feed([0] * 60 + room * 12)
        self.ui._select_mode(True)
        self.driver.feed(word[:6])
        self.ui._select_mode(False)
        self.driver.feed(word[6:] + word)
        self.finish_tasks(3)
        self.assertTrue(current.is_running and self.ui.listening)
        self.assertEqual([r.outcome for r in self.results], ["sent", "guide", "sent"])
        self.assertEqual(self.editor.actions, [("editor", "type", "first"), ("editor", "type", "next")])
        self.assertEqual(self.model.recognize.call_count, 4)
        self.assertEqual(self.sd.InputStream.call_count, 2)

    def test_f8_repeat_guide_then_two_releases_after_worker_exit(self):
        self.model.recognize.side_effect = ["type preview", "type first", "type second"]
        for index in range(3):
            self.ui._select_mode(index == 0)
            mic = self.start(hold=True)
            self.driver.feed([.02] * 20 + [0] * 35)
            self.pump(lambda: self.ui.listening)
            # An X11 auto-repeat release followed by a press is not key-up.
            self.keys["<KeyRelease>"](self.f8)
            self.keys["<KeyPress-F8>"](self.f8)
            self.pump(lambda: True)
            self.assertFalse(self.ui.voice_token.released)
            self.assertEqual(self.model.recognize.call_count, index)
            self.ui._select_mode(False)
            self.driver.feed([.02] * 15)
            self.keys["<KeyRelease>"](self.f8)
            self.pump(lambda: self.ui.voice_token.released)
            mic._run.worker.join(2)
            self.assertFalse(mic.is_running)
            self.finish_tasks(index + 1)
            self.assertIsNone(self.ui.mic)
            self.driver.close.assert_called_once()
        self.assertEqual([r.outcome for r in self.results], ["guide", "sent", "sent"])
        self.assertEqual(self.editor.actions, [("editor", "type", "first"), ("editor", "type", "second")])
        self.assertEqual(self.model.recognize.call_args_list, [call(70, sample_rate=16000)] * 3)
        self.assertEqual(self.minimize.call_count, 2)
        self.assertEqual(self.sd.InputStream.call_count, 3)
        self.assertEqual(len(set(self.mics)), 3)
        self.assertTrue(all(mic._model is None for mic in self.mics))
        self.assertEqual(self.load.call_count, 1)

    def release_f8(self):
        mic = self.start(hold=True)
        worker = mic._run.worker
        self.driver.feed([.02] * 20)
        self.keys["<KeyRelease>"](self.f8)
        self.pump(lambda: True)  # Run the deferred release, without waiting for recognition.
        return worker

    def test_f8_changed_or_unreadable_files_and_finished_setup_force_reverification(self):
        self.ui._select_mode(True)
        self.model.recognize.return_value = "type fixture"
        self.release_f8()
        self.finish_tasks(1)
        files = self.snapshot.return_value
        self.snapshot.return_value = {**files, "config.json": (1, 2, 3, 5)}
        self.release_f8()
        self.finish_tasks(2)
        self.assertEqual(self.load.call_count, 2)

        # Even verification of an unchanged installation retires the old decoder.
        setup = self.ui.setup = Mock(installing=True)
        setup.receive.side_effect = lambda *_: setattr(setup, "installing", False)
        self.ui._event("setup", object(), "verified")
        self.ui.setup = None
        self.release_f8()
        self.finish_tasks(3)
        self.assertEqual(self.load.call_count, 3)

        # No reliable snapshot means no cache hit and no reusable result.
        self.snapshot.side_effect = OSError("unavailable")
        self.release_f8()
        self.finish_tasks(4)
        self.snapshot.side_effect = None
        self.release_f8()
        self.finish_tasks(5)
        self.assertEqual(self.load.call_count, 5)

    def test_f8_old_idle_timer_cannot_drop_newer_model_and_shutdown_clears_it(self):
        self.ui._select_mode(True)
        self.model.recognize.return_value = "type fixture"
        cache = self.ui._local_recognizer
        self.release_f8()
        self.finish_tasks(1)
        old = cache._timer
        self.release_f8()
        self.finish_tasks(2)
        old.function(*old.args)  # A cancelled timer was already waking up.
        self.assertIsNotNone(cache._idle)
        self.assertEqual(self.load.call_count, 1)
        timer = cache._timer
        timer.function(*timer.args)
        self.assertIsNone(cache._idle)
        self.release_f8()
        self.finish_tasks(3)
        self.assertEqual(self.load.call_count, 2)
        self.ui._end_timers()
        self.assertIsNone(cache._idle)
        self.assertIsNone(cache._timer)

    def test_f8_cancel_inflight_warm_decode_then_failure_both_force_fresh_loads(self):
        self.ui._select_mode(True)
        self.model.recognize.return_value = "type first"
        self.release_f8()
        self.finish_tasks(1)
        entered, release = Event(), Event()
        self.addCleanup(release.set)

        def delayed(*args, **kwargs):
            entered.set()
            release.wait(5)
            return "type stale"

        self.model.recognize.side_effect = delayed
        worker = self.release_f8()
        self.assertTrue(entered.wait(2))
        self.assertEqual(self.load.call_count, 1)
        self.driver.close.assert_called_once()
        with patch.object(gui.voice, "_STOP_SECONDS", .01):
            self.keys["<Escape>"](None)
            self.pump(lambda: not self.ui.stopping_mic)
        release.set()
        worker.join(2)
        self.assertFalse(worker.is_alive())
        self.assertIsNone(self.ui._local_recognizer._idle)

        broken, fresh = Mock(), Mock()
        broken.recognize.side_effect = RuntimeError("fixture")
        fresh.recognize.return_value = "type fresh"
        self.load.side_effect = [broken, fresh]
        self.release_f8()
        self.pump(lambda: self.ui.mic is None and not self.ui.stopping_mic)
        self.assertIn("Could not recognize", self.ui.voice_state.get())
        self.release_f8()
        self.finish_tasks(2)
        self.assertEqual(self.load.call_count, 3)
        self.assertEqual(self.ui.events.finals, 2)
        self.assertEqual(self.model.recognize.call_count, 2)
        fresh.recognize.assert_called_once_with(20, sample_rate=16000)
        self.assertFalse(self.editor.actions)

    def test_f8_warm_release_timeout_discards_decoder_and_late_text(self):
        self.ui._select_mode(True)
        self.model.recognize.return_value = "type first"
        self.release_f8()
        self.finish_tasks(1)

        def expire_during_decode(*args, **kwargs):
            timer = self.mics[-1]._run.hold.watchdog
            timer.function(*timer.args)
            return "type stale"

        self.model.recognize.side_effect = expire_during_decode
        self.release_f8()
        self.pump(lambda: self.ui.mic is None and not self.ui.stopping_mic)
        self.assertIn("timed out", self.ui.voice_state.get())
        self.assertEqual(self.load.call_count, 1)
        self.assertIsNone(self.ui._local_recognizer._idle)
        self.load.return_value = Mock()
        self.load.return_value.recognize.return_value = "type fresh"
        self.release_f8()
        self.finish_tasks(2)
        self.assertEqual(self.load.call_count, 2)
        self.assertEqual(self.ui.events.finals, 2)

    def test_chrome_turns_keep_onset_mode_and_recover_from_blank_and_error(self):
        desktop = self.ui.desktop = Mock(spec_set=["active", "launch", "shortcut"])
        desktop.active.return_value = "chess"
        desktop.launch.side_effect = lambda app: setattr(desktop.active, "return_value", app)
        self.model.recognize.side_effect = [
            "Open a new tab in Chrome", "", RuntimeError("fixture"),
            "Open a new tab in Chrome", "Open a new tab", "Go to the next tab",
        ]
        self.ui._select_mode(True)
        mic = self.start()
        self.driver.feed([.02] * 20)
        # Switch during the first phrase. Only later utterances may act.
        self.ui._select_mode(False)
        self.driver.feed([0] * 30 + ([.02] * 20 + [0] * 30) * 5)
        self.finish_tasks(4)
        self.assertEqual([(r.outcome, r.actions) for r in self.results],
                         [("guide", 0), ("sent", 1), ("sent", 1), ("sent", 1)])
        self.assertEqual([c for c in desktop.method_calls if c[0] != "active"], [
            call.launch("chrome"),
            call.shortcut("new_tab", expected="chrome"),
            call.shortcut("new_tab", expected="chrome"),
            call.shortcut("next_tab", expected="chrome"),
        ])
        self.assertEqual(self.model.recognize.call_count, 6)
        self.sd.InputStream.assert_called_once()
        self.planner.assert_not_called()
        self.assertTrue(mic.is_running and self.ui.listening)

    def test_spoken_stop_clears_pending_turn_and_rejects_late_planner_action(self):
        entered, release = Event(), Event()
        self.addCleanup(release.set)

        def delayed_reply(goal, app, history, image, cancel):
            entered.set()
            release.wait(5)
            return '{"action":"type","value":"obsolete"}'

        planner = Mock(spec_set=["next", "close"])
        planner.next.side_effect = delayed_reply
        self.planner.side_effect = None
        self.planner.return_value = planner
        self.ui.provider = "ollama"
        self.ui.model.set("fixture")
        self.editor.identity = lambda: (1, 2)
        self.model.recognize.side_effect = ["Explain the draft", "type queued", "stop", "type fresh"]
        turn = [.02] * 20 + [0] * 30
        first = self.start()
        self.driver.feed(turn)
        self.pump(lambda: self.ui.current is not None)
        self.assertTrue(entered.wait(2))
        job = self.ui.current
        self.driver.feed(turn)
        self.pump(lambda: len(self.ui.pending) == 1)
        self.assertEqual(self.ui.pending[0].text, "type queued")
        self.driver.feed(turn)
        self.pump(lambda: job.cancel.is_set() and not self.ui.stopping_mic)
        self.assertFalse(first.is_running)
        self.assertFalse(self.ui.pending)
        self.assertIsNone(self.ui.mic)
        self.assertIs(self.ui.current, job)
        self.driver.close.assert_called_once()

        # Start listening again while the cancelled planner is still inside next().
        current = self.start()
        self.driver.feed(turn)
        self.pump(lambda: len(self.ui.pending) == 1)
        self.assertEqual(self.ui.pending[0].text, "type fresh")
        release.set()
        self.finish_tasks(2)
        self.assertEqual(self.editor.actions, [("editor", "type", "fresh")])
        self.assertEqual([(r.outcome, r.actions, r.calls, r.captures) for r in self.results],
                         [("stopped", 0, 1, 0), ("sent", 1, 0, 0)])
        self.assertEqual(job.text, "")
        self.assertTrue(current.is_running and self.ui.listening)
        self.assertEqual(self.sd.InputStream.call_count, 2)
        self.planner.assert_called_once_with("ollama", "fixture")
        budget = planner.next.call_args.args[-1]
        self.assertIs(budget.event, job.cancel)
        self.assertTrue(budget.is_set())
        planner.next.assert_called_once_with("Explain the draft", "editor", (), None, budget)
        planner.close.assert_called_once()

    def test_blocked_read_after_three_turns_retires_listening_and_keeps_input_exclusive(self):
        entered, release = Event(), Event()
        self.addCleanup(release.set)
        now = time.monotonic()
        turn = [.02] * 20 + [.0001] * 30
        self.model.recognize.side_effect = ["type A", "type B", "type C", "type fresh"]

        def blocked_read(size):
            entered.set()
            release.wait(6)
            return test_voice.InputTests.Block(size, (.02,)), False

        with patch.object(gui.voice, "time", SimpleNamespace(monotonic=lambda: now)), \
                patch.object(gui.voice, "_STOP_SECONDS", .01):
            old = self.start()
            run, driver = old._run, self.driver
            for count in range(1, 4):
                now += gui.voice._INPUT_TIMEOUT / 2
                driver.feed(turn)
                self.finish_tasks(count)
            self.assertTrue(self.ui.listening)
            self.assertEqual(self.editor.text, "ABC")
            driver.read = blocked_read
            driver.windows.append(.02)
            self.assertTrue(entered.wait(1))
            with run._state:
                now += gui.voice._INPUT_TIMEOUT + 1
                run._state.notify_all()
            self.pump(lambda: self.ui.mic is None and not self.ui.stopping_mic)
            self.assertFalse(old.is_running or self.ui.listening)
            self.assertIn("Microphone", self.ui.voice_state.get())
            self.assertIn("timed out", self.ui.voice_state.get())
            self.assertTrue(run.capture.is_alive())
            driver.close.assert_not_called()

        with patch.object(gui.voice, "_RESTART_SECONDS", .02):
            self.start()
            self.pump(lambda: self.ui.mic is None and not self.ui.stopping_mic)
        self.assertIn("still closing", self.ui.voice_state.get())
        self.sd.InputStream.assert_called_once()
        release.set()
        run.capture.join(1)
        driver.close.assert_called_once()
        self.assertEqual(self.ui.events.finals, 3)
        self.start()
        self.driver.feed(turn)
        self.finish_tasks(4)
        self.assertTrue(self.ui.listening)
        self.assertEqual(self.editor.text, "ABCfresh")

    def test_continuous_timeout_clears_listening_blocks_f8_then_restarts_cleanly(self):
        entered, release = Event(), Event()
        self.addCleanup(release.set)

        def stuck(*args, **kwargs):
            entered.set()
            release.wait(6)
            return "type stale"

        self.model.recognize.side_effect = stuck
        turn = [.02] * 20 + [.0001] * 30
        now = time.monotonic()
        clock = SimpleNamespace(monotonic=lambda: now)
        with patch.object(gui.voice, "time", clock), patch.object(gui.voice, "_DECODE_SECONDS", .3), \
                patch.object(gui.voice, "_STOP_SECONDS", .01):
            old = self.start()
            run = old._run
            self.driver.feed(turn * 3)
            self.assertTrue(entered.wait(1))
            self.pump(lambda: self.ui.listening)
            self.assertEqual(run.jobs.qsize(), 2)
            # Let the real watchdog expire only after Tk observed the busy session.
            with run._state:
                now += gui.voice._DECODE_SECONDS
                run._state.notify_all()
            self.pump(lambda: self.ui.mic is None and not self.ui.stopping_mic)
        self.assertFalse(old.is_running or self.ui.listening)
        self.assertIn("timed out", self.ui.voice_state.get())
        self.assertTrue(run.worker.is_alive())
        self.assertTrue(run.jobs.empty())
        run.capture.join(1)
        self.driver.close.assert_called_once()

        # The GUI constructs a new microphone. Neither mode may bypass
        # the outstanding native call, open the input or replay a turn.
        with patch.object(gui.voice, "_RESTART_SECONDS", .02):
            for hold in (False, True):
                other = self.start(hold=hold)
                self.pump(lambda: self.ui.mic is None and not self.ui.stopping_mic)
                self.assertFalse(other.is_running)
                self.assertIn("still stopping", self.ui.voice_state.get())
                if hold:
                    self.keys["<KeyRelease>"](self.f8)
                    self.pump(lambda: True)
        self.sd.InputStream.assert_called_once()
        self.model.recognize.assert_called_once()
        release.set()
        run.worker.join(1)
        self.assertFalse(run.worker.is_alive())
        self.assertIsNone(old._model)
        self.assertEqual(self.ui.events.finals, 0)
        self.model.recognize.side_effect = ["type first", "type second", "type third"]
        current = self.start()
        self.driver.feed([.001] * 18 + ([.002] * 20 + [.001] * 30) * 3)
        self.finish_tasks(3)
        self.assertTrue(current.is_running and self.ui.listening)
        self.assertEqual(self.ui.events.finals, 3)
        self.assertEqual(self.editor.text, "firstsecondthird")

    def test_escape_and_restart_drop_inflight_and_queued_recognition(self):
        entered, release = Event(), Event()
        self.addCleanup(release.set)

        def delayed_decode(*args, **kwargs):
            entered.set()
            release.wait(5)
            return "type stale"

        self.model.recognize.side_effect = delayed_decode
        old = self.start()
        old_worker = old._run.worker
        turn = [.02] * 20 + [0] * 30
        self.driver.feed(turn * 3)
        self.assertTrue(entered.wait(2))
        self.assertEqual(old._run.jobs.qsize(), 2)
        old_capture = old._run.capture
        with patch.object(gui.voice, "_STOP_SECONDS", .01):
            self.keys["<Escape>"](None)
            self.pump(lambda: not self.ui.stopping_mic)
        self.assertFalse(old.is_running)
        # Bounded stop can return while the driver is still closing.
        old_capture.join(1)
        self.assertFalse(old_capture.is_alive())
        self.assertTrue(old_worker.is_alive())
        self.driver.close.assert_called_once()

        replacement = Mock()
        replacement.recognize.side_effect = ["type new", "type again"]
        with patch.object(gui.voice, "_load_model", return_value=replacement):
            current = self.start()
            self.assertFalse(self.driver.active)
            release.set()
            old_worker.join(2)
            self.assertFalse(old_worker.is_alive())
            self.driver.feed(turn)
            self.finish_tasks(1)
            self.driver.feed(turn)
            self.finish_tasks(2)
        self.model.recognize.assert_called_once()
        self.assertEqual(self.ui.events.finals, 2)
        self.assertEqual(self.editor.actions, [("editor", "type", "new"), ("editor", "type", "again")])
        self.assertEqual([r.outcome for r in self.results], ["sent", "sent"])
        self.assertTrue(current.is_running and self.ui.listening)

    def test_f8_focus_loss_discards_already_queued_final_before_next_press(self):
        self.model.recognize.side_effect = ["type stale", "type safe"]
        for lost in (True, False):
            mic = self.start(hold=True)
            self.driver.feed([.02] * 20)
            self.keys["<KeyRelease>"](self.f8)
            self.pump(lambda: self.ui.voice_token.released)
            mic._run.worker.join(2)
            self.assertFalse(mic.is_running)
            if lost:
                # The final is in the mailbox, but this session no longer owns it.
                self.assertEqual(self.ui.events.finals, 1)
                self.assertFalse(self.editor.actions)
                self.keys["<FocusOut>"](SimpleNamespace(widget=self.root))
                self.pump(lambda: not self.ui.stopping_mic)
                self.assertIsNone(self.ui.current)
                self.assertFalse(self.results)
                self.assertFalse(self.editor.actions)
        self.finish_tasks(1)
        self.assertEqual(self.editor.actions, [("editor", "type", "safe")])
        self.assertEqual(self.model.recognize.call_count, 2)
        self.assertEqual(self.load.call_count, 2)
        self.assertEqual(self.results[0].outcome, "sent")
        self.assertIsNone(self.ui.mic)

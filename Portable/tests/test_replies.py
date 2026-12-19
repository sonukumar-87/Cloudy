"""Offline spoken reply tests. No speech provider, audio driver or child process."""

from contextlib import redirect_stderr
from io import StringIO
from pathlib import Path
from queue import Queue
import sys
from threading import Event, Thread
from types import SimpleNamespace
import unittest
from unittest.mock import MagicMock, Mock, patch

sys.path.insert(0, str(Path(__file__).resolve().parents[1]))
try:
    from cloudy_portable import replies
finally:
    sys.path.pop(0)


_MINI = "gpt-realtime-2.1-mini"
_FULL = "gpt-realtime-2.1"


class SpeechError(RuntimeError):
    pass


class CallbackStop(Exception):
    pass


class CallbackAbort(Exception):
    pass


class Stream:
    def __init__(self, started, **configuration):
        self.options = configuration
        self.start = Mock(side_effect=lambda: started.put(self))
        self.abort = Mock()
        self.close = Mock()

    def fill(self, buffer):
        self.options["callback"](buffer, len(buffer) // 2, None, None)


class ReplyTests(unittest.TestCase):
    def setUp(self):
        self.replies = replies.Replies()
        self.messages = []
        self.workers = []
        self.started = Queue()
        self.synthesize = Mock(return_value=b"\x01\x00")
        self.audio = SimpleNamespace(
            check_output_settings=Mock(return_value=None),
            RawOutputStream=Mock(side_effect=lambda **kw: Stream(self.started, **kw)),
            CallbackStop=CallbackStop, CallbackAbort=CallbackAbort,
        )
        self.child = MagicMock(returncode=0)
        self.child.__enter__.return_value = self.child
        self.spawn = self.enterContext(patch.object(replies.subprocess, "Popen", return_value=self.child))
        self.which = self.enterContext(patch.object(replies.shutil, "which", return_value="/bin/espeak-ng"))
        self.enterContext(patch.object(replies.sys, "platform", "linux"))
        self.enterContext(patch.dict(sys.modules, {
            "cloudy_portable.openai_speech": SimpleNamespace(synthesize=self.synthesize,
                                                              SpeechError=SpeechError),
            "sounddevice": self.audio,
        }))
        self.addCleanup(self.cleanup_workers)

    def cleanup_workers(self):
        self.replies.stop()
        for worker in self.workers:
            self.join(worker)

    def play(self, text="Done.", model=_MINI, voice="marin", on_status=None):
        def worker(**kwargs):
            self.workers.append(Thread(**kwargs))
            return self.workers[-1]

        with patch.object(replies.threading, "Thread", worker):
            self.replies.play(text, model, voice, on_status or self.messages.append)
        return self.workers[-1]

    def join(self, worker):
        worker.join(3)
        self.assertFalse(worker.is_alive(), "Reply worker did not finish")

    def test_linux_download_uses_host_voice_libraries_without_changing_cloudy(self):
        for original in (None, "/host/lib"):
            values = {"LD_LIBRARY_PATH": "/bundle/lib"}
            if original:
                values["LD_LIBRARY_PATH_ORIG"] = original
            with self.subTest(original=original), patch.object(replies.sys, "platform", "linux"), \
                    patch.object(replies.sys, "frozen", True, create=True), \
                    patch.dict(replies.os.environ, values, clear=True):
                self.join(self.play("Done", "system", ""))
                env = self.spawn.call_args.kwargs["env"]
                self.assertEqual(env.get("LD_LIBRARY_PATH"), original)
                self.assertNotIn("LD_LIBRARY_PATH_ORIG", env)
                self.assertEqual(replies.os.environ["LD_LIBRARY_PATH"], "/bundle/lib")

    def test_system_text_is_only_utf8_stdin_and_never_imports_hosted_backends(self):
        text = '--help "quotes" $name <xml> & café 完了'
        with patch.dict(sys.modules, {"cloudy_portable.openai_speech": None, "sounddevice": None}):
            for platform in ("win32", "linux"):
                with self.subTest(platform=platform), patch.object(replies.sys, "platform", platform):
                    self.join(self.play(text, "system", "--ignored-voice"))
                    args, options = self.spawn.call_args
                    command, = args
                    self.assertNotIn(text, repr(args))
                    self.assertNotIn("--ignored-voice", repr(args))
                    self.assertFalse(options["shell"])
                    self.assertEqual(options["stdin"], replies.subprocess.PIPE)
                    self.assertEqual(options["stdout"], replies.subprocess.DEVNULL)
                    self.assertEqual(options["stderr"], replies.subprocess.DEVNULL)
                    self.assertEqual(self.child.communicate.call_args.kwargs["input"], text.encode("utf-8"))
                    if platform == "win32":
                        self.assertTrue(command[0].endswith("powershell.exe"))
                        self.assertIn("-NonInteractive", command)
                        self.assertIn("SAPI.SpVoice", command[-1])
                        self.assertIn("ReadToEnd()", command[-1])
                        self.assertIn("Speak($text, 16)", command[-1])
                    else:
                        self.which.assert_called_once_with("espeak-ng")
                        self.assertEqual(command[0], "/bin/espeak-ng")
                        self.assertIn("--stdin", command)
                    self.assertEqual(self.messages.pop(), "Spoken reply finished.")
                    self.assertFalse(self.replies.is_playing)

    def test_missing_system_voice_and_failed_process_never_try_hosted(self):
        self.which.return_value = None
        self.join(self.play(model="system"))
        self.spawn.assert_not_called()
        self.which.return_value = "/bin/espeak-ng"
        self.child.returncode = 1
        self.join(self.play(model="system"))
        self.child.returncode = None
        self.child.communicate.side_effect = replies.subprocess.TimeoutExpired("private", 30)
        self.join(self.play(model="system"))
        self.child.kill.assert_called_once()
        self.assertEqual(self.messages, ["System voice unavailable."] * 3)
        self.synthesize.assert_not_called()

    def test_stop_while_system_process_is_starting_never_writes_text(self):
        opening, release = Event(), Event()

        def delayed(*args, **kwargs):
            opening.set()
            release.wait(3)
            return self.child

        self.spawn.side_effect = delayed
        self.child.returncode = None
        worker = self.play(model="system")
        self.assertTrue(opening.wait(3))
        self.replies.stop()
        self.assertFalse(self.replies.is_playing)
        release.set()
        self.join(worker)
        self.child.communicate.assert_not_called()
        self.child.kill.assert_called_once()
        self.assertEqual(self.messages, [])

    def test_replacing_system_speech_kills_only_child_and_stop_aborts_new_stream(self):
        speaking, killed = Event(), Event()

        def communicate(**kwargs):
            speaking.set()
            killed.wait(3)
            self.child.returncode = -1

        self.child.returncode = None
        self.child.communicate.side_effect = communicate
        self.child.kill.side_effect = killed.set
        old = self.play(model="system")
        self.assertTrue(speaking.wait(3))
        fresh = self.play()
        self.assertTrue(killed.wait(3))
        stream = self.started.get(timeout=3)
        self.join(old)
        self.assertTrue(self.replies.is_playing)
        self.replies.stop()
        self.assertFalse(self.replies.is_playing)
        self.replies.stop()
        self.join(fresh)
        stream.abort.assert_called_once()
        stream.close.assert_called_once()
        self.child.kill.assert_called_once()
        # Even a driver callback already queued at stop must produce silence.
        out = bytearray(b"\xff" * 8)
        with self.assertRaises(CallbackAbort):
            stream.fill(out)
        self.assertEqual(out, bytes(8))
        self.assertEqual(self.messages, [])

    def test_hosted_raw_mono_audio_and_completion_after_drain(self):
        pcm = b"\x01\x02" * 480 + b"\xfe\xff"
        self.synthesize.return_value = pcm
        worker = self.play("A" * 100, _FULL, "cedar")
        stream = self.started.get(timeout=3)
        self.assertTrue(self.replies.is_playing)
        text, model, voice, cancel = self.synthesize.call_args.args
        self.assertEqual((text, model, voice), ("A" * 100, _FULL, "cedar"))
        self.assertIsInstance(cancel, Event)
        self.assertFalse(cancel.is_set())
        self.assertEqual(stream.options["samplerate"], 24000)
        self.assertEqual(stream.options["channels"], 1)
        self.assertEqual(stream.options["dtype"], "int16")
        self.audio.check_output_settings.assert_called_once_with(
            **{key: stream.options[key] for key in ("samplerate", "channels", "dtype")})
        first = bytearray(960)
        stream.fill(first)
        self.assertEqual(first, pcm[:960])
        last = bytearray(b"\xff" * 960)
        with self.assertRaises(CallbackStop):
            stream.fill(last)
        self.assertEqual(last, pcm[-2:] + bytes(958))
        self.assertEqual(self.messages, [])
        stream.options["finished_callback"]()
        self.join(worker)
        self.assertFalse(self.replies.is_playing)
        self.assertEqual(self.messages, ["Spoken reply finished."])
        stream.abort.assert_not_called()
        stream.close.assert_called_once()
        self.spawn.assert_not_called()

    def test_switching_to_system_aborts_active_hosted_audio_before_child_speaks(self):
        old = self.play()
        stream = self.started.get(timeout=3)
        closed_at_spawn = []

        def spawn(*args, **kwargs):
            closed_at_spawn.append((stream.abort.called, stream.close.called))
            return self.child

        self.spawn.side_effect = spawn
        self.join(self.play(model="system"))
        self.join(old)
        self.assertEqual(closed_at_spawn, [(True, True)])
        self.assertEqual(self.messages, ["Spoken reply finished."])

    def test_driver_finish_before_any_frames_is_not_a_success(self):
        worker = self.play()
        stream = self.started.get(timeout=3)
        stream.options["finished_callback"]()
        self.join(worker)
        stream.close.assert_called_once()
        self.assertEqual(self.messages, ["Could not play the spoken reply."])

    def test_stop_retires_pending_synthesis_even_if_provider_returns_audio_later(self):
        pending, release = Event(), Event()

        def slow(text, model, voice, cancel):
            pending.set()
            release.wait(3)
            return b"\x01\x00"

        self.synthesize.side_effect = slow
        worker = self.play()
        self.assertTrue(pending.wait(3))
        self.assertTrue(self.replies.is_playing)
        self.replies.stop()
        self.assertFalse(self.replies.is_playing)
        self.assertTrue(self.synthesize.call_args.args[3].is_set())
        release.set()
        self.join(worker)
        self.audio.RawOutputStream.assert_not_called()
        self.assertEqual(self.messages, [])

    def test_late_synthesis_cannot_block_or_retire_new_reply(self):
        pending, release = Event(), Event()

        def synthesize(text, model, voice, cancel):
            if text == "Old":
                pending.set()
                release.wait(3)
            return b"\x01\x00"

        self.synthesize.side_effect = synthesize
        old = self.play("Old")
        self.assertTrue(pending.wait(3))
        new = self.play("New")
        stream = self.started.get(timeout=3)
        self.assertTrue(self.synthesize.call_args_list[0].args[3].is_set())
        release.set()
        self.join(old)
        self.assertTrue(self.replies.is_playing)
        self.assertEqual(self.messages, [])
        self.audio.RawOutputStream.assert_called_once()
        with self.assertRaises(CallbackStop):
            stream.fill(bytearray(2))
        stream.options["finished_callback"]()
        self.join(new)
        self.assertEqual(self.messages, ["Spoken reply finished."])

    def test_stop_during_audio_open_never_starts_stream(self):
        opening, release = Event(), Event()
        stream = Stream(self.started)

        def open_stream(**kwargs):
            opening.set()
            release.wait(3)
            return stream

        self.audio.RawOutputStream.side_effect = open_stream
        worker = self.play()
        self.assertTrue(opening.wait(3))
        self.replies.stop()
        self.assertFalse(self.replies.is_playing)
        release.set()
        self.join(worker)
        stream.start.assert_not_called()
        stream.close.assert_called_once()
        self.assertEqual(self.messages, [])

    def test_bad_status_or_model_stays_off_all_backends(self):
        for text in ("", "  ", "one\ntwo", "x" * 101, "a\0b"):
            self.join(self.play(text))
        self.join(self.play(model="not-a-model"))
        self.assertEqual(len(self.messages), 6)
        self.assertFalse(self.replies.is_playing)
        self.spawn.assert_not_called()
        self.synthesize.assert_not_called()
        self.audio.RawOutputStream.assert_not_called()

    def test_unsupported_output_skips_each_paid_request_without_leaking_driver_details(self):
        self.audio.check_output_settings.side_effect = OSError("private device name")
        self.synthesize.side_effect = AssertionError("Unexpected synthesis")
        for model in (_MINI, _FULL):
            self.join(self.play(model=model))
            self.assertFalse(self.replies.is_playing)
            message = self.messages.pop()
            self.assertIn("No GPT reply requested", message)
            self.assertNotIn("private", message)
        self.assertEqual(self.audio.check_output_settings.call_count, 2)
        self.audio.check_output_settings.assert_called_with(samplerate=24000, channels=1, dtype="int16")
        self.synthesize.assert_not_called()
        self.audio.RawOutputStream.assert_not_called()
        self.spawn.assert_not_called()

    def test_stop_during_output_check_prevents_synthesis_and_stale_status(self):
        checking, release = Event(), Event()

        def check(**settings):
            checking.set()
            release.wait(3)

        self.audio.check_output_settings.side_effect = check
        worker = self.play()
        try:
            self.assertTrue(checking.wait(3))
            self.replies.stop()
        finally:
            release.set()
        self.join(worker)
        self.synthesize.assert_not_called()
        self.audio.RawOutputStream.assert_not_called()
        self.assertEqual(self.messages, [])

    def test_missing_driver_skips_synthesis_and_invalid_pcm_never_plays(self):
        with patch.dict(sys.modules, {"sounddevice": None}):
            self.join(self.play())
        self.synthesize.assert_not_called()
        self.assertIn("sounddevice", self.messages.pop())
        for pcm in (b"", b"\x00"):
            self.synthesize.return_value = pcm
            self.join(self.play())
        self.assertEqual(self.messages, ["Could not play the spoken reply."] * 2)
        self.audio.RawOutputStream.assert_not_called()
        self.spawn.assert_not_called()

    def test_errors_and_callback_exceptions_do_not_leak_text_or_trigger_fallback(self):
        self.synthesize.side_effect = RuntimeError("private diagnostic")
        with redirect_stderr(StringIO()) as errors:
            self.join(self.play("private status"))
            self.join(self.play(on_status=Mock(side_effect=RuntimeError("private callback"))))
        self.assertEqual(self.messages, ["OpenAI spoken reply unavailable."])
        self.assertEqual(errors.getvalue(), "")
        self.spawn.assert_not_called()
        self.audio.RawOutputStream.assert_not_called()
        self.assertFalse(self.replies.is_playing)

    def test_provider_displayable_error_is_actionable_without_fallback(self):
        self.synthesize.side_effect = SpeechError("OpenAI speech timed out.")
        self.join(self.play())
        self.assertEqual(self.messages, ["OpenAI speech timed out."])
        self.audio.RawOutputStream.assert_not_called()
        self.spawn.assert_not_called()

    def test_thread_start_failure_does_not_leave_a_pending_reply(self):
        with patch.object(Thread, "start", side_effect=RuntimeError("private diagnostic")):
            self.replies.play("Done.", _MINI, "marin", self.messages.append)
        self.assertFalse(self.replies.is_playing)
        self.assertEqual(self.messages, ["Could not start spoken reply."])
        self.synthesize.assert_not_called()


if __name__ == "__main__":
    unittest.main()

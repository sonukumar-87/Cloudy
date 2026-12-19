"""Offline wire contracts. All credentials, events, PCM and sockets are synthetic."""

import base64
import importlib.util
import json
from pathlib import Path
import queue
import sys
import threading
from types import SimpleNamespace
import unittest
from unittest.mock import Mock, patch

_PATH = Path(__file__).resolve().parents[1] / "cloudy_portable" / "openai_speech.py"
_SPEC = importlib.util.spec_from_file_location("openai_speech", _PATH)
speech = importlib.util.module_from_spec(_SPEC)
_SPEC.loader.exec_module(speech)

_KEY = "synthetic-test-only"
_PRIVATE = "private test phrase"
_BASE = "wss://api.openai.com/v1/realtime?"
_CREATED = {"type": "session.created"}
_UPDATED = {"type": "session.updated"}
_RATE = {"type": "rate_limits.updated"}
_PCM = b"\x00\x80\xff\x7f"
_FORMAT = {"type": "audio/pcm", "rate": 24_000}


def ack(item="a"):
    return {"type": "input_audio_buffer.committed", "item_id": item}


def trans(kind, item="a", **fields):
    return {"type": "conversation.item.input_audio_transcription." + kind,
            "item_id": item, "content_index": 0, **fields}


def final(text="ready", item="a"):
    return trans("completed", item, transcript=text)


def audio(pcm=_PCM, **fields):
    return {"type": "response.output_audio.delta", "delta": base64.b64encode(pcm).decode(), **fields}


def caption(text=_PRIVATE, **fields):
    return {"type": "response.output_audio_transcript.done", "transcript": text, **fields}


def done(status="completed", **fields):
    return {"type": "response.done", "response": {"status": status, **fields}}


class PollTimeout(Exception):
    pass


class Socket:
    def __init__(self, *messages):
        self.status = 101
        self.inbox = queue.Queue()
        self.feed(*messages)
        self.sent = []
        self.closes = 0
        self.on_send = None
        self.receiving = threading.Event()

    def feed(self, *messages):
        for message in messages:
            self.inbox.put(message)

    def getstatus(self):
        return self.status

    def settimeout(self, seconds):
        self.timeout = seconds

    def send(self, payload):
        event = json.loads(payload)
        self.sent.append(event)
        if self.on_send:
            self.on_send(event)

    def recv(self):
        self.receiving.set()
        try:
            message = self.inbox.get(timeout=0.025)
        except queue.Empty:
            raise PollTimeout() from None
        if callable(message):
            message = message()
        if isinstance(message, Exception):
            raise message
        if isinstance(message, (str, bytes)):
            return message
        return json.dumps(message)

    def shutdown(self):
        self.closes += 1
        self.feed("")

    @property
    def types(self):
        return [message["type"] for message in self.sent]


class Offline(unittest.TestCase):
    def setUp(self):
        self.cancel = threading.Event()
        self.ws = Socket()
        self.env = {"OPENAI_API_KEY": _KEY}
        environment = patch.object(speech, "os", SimpleNamespace(environ=self.env))
        environment.start()
        self.addCleanup(environment.stop)
        self.ws_module = SimpleNamespace(
            create_connection=Mock(return_value=self.ws),
            WebSocketTimeoutException=PollTimeout,
            enableTrace=Mock(),
        )
        modules = patch.dict(sys.modules, {"websocket": self.ws_module})
        modules.start()
        self.addCleanup(modules.stop)
        self.connect = self.ws_module.create_connection

    def turn(self, *messages, partial=None):
        self.ws.feed(_CREATED, _UPDATED, *messages)
        turn = speech.LiveTurn(self.cancel, partial)
        self.addCleanup(turn.close)
        return turn

    def reply(self, text=_PRIVATE, model="gpt-realtime-2.1-mini", voice="marin"):
        return speech.synthesize(text, model, voice, self.cancel)

    def safe_failure(self, operation):
        with self.assertRaises(speech.SpeechError) as result:
            operation()
        self.assertNotIsInstance(result.exception, speech.NoSpeech)
        self.assertNotIn(_KEY, str(result.exception))
        self.assertNotIn(_PRIVATE, str(result.exception))
        self.assertIsNone(result.exception.__context__)
        self.assertIsNone(result.exception.__cause__)


class ConnectionTests(Offline):
    def test_no_key_or_unsafe_header_never_connects(self):
        for value in ("", " ", "a b", "x\r\nInjected: y", "z\x00", "á", "x" * 4097):
            with self.subTest(key_length=len(value)):
                self.env["OPENAI_API_KEY"] = value
                self.safe_failure(lambda: speech.LiveTurn(self.cancel))
                self.safe_failure(self.reply)
        self.env.clear()
        self.safe_failure(self.reply)
        self.connect.assert_not_called()

    def test_dependency_is_optional_and_error_is_actionable(self):
        with patch.dict(sys.modules, {"websocket": None}):
            with self.assertRaisesRegex(speech.SpeechError, "websocket-client"):
                speech.LiveTurn(self.cancel)
        self.connect.assert_not_called()

    def test_cancelled_before_connect(self):
        self.cancel.set()
        for operation in (self.reply, lambda: speech.LiveTurn(self.cancel)):
            with self.assertRaises(InterruptedError) as result:
                operation()
            self.assertEqual(str(result.exception), "")
        self.connect.assert_not_called()

    def test_fixed_endpoint_header_only_no_redirect_or_trace(self):
        self.turn().close()
        self.connect.assert_called_once()
        args, kwargs = self.connect.call_args
        self.assertEqual(args, (_BASE + "intent=transcription",))
        self.assertEqual(kwargs["header"], {"Authorization": "Bearer " + _KEY})
        self.assertEqual(kwargs["http_no_proxy"], ["*"])
        self.assertEqual(kwargs["redirect_limit"], 0)
        self.assertTrue(kwargs["enable_multithread"])
        self.assertTrue(0 < kwargs["timeout"] <= 12)
        self.assertTrue(0 < self.ws.timeout <= 0.5)
        self.ws_module.enableTrace.assert_called_once_with(False)
        self.assertNotIn(_KEY, str(self.ws.sent))

    def test_redirect_and_non_upgrade_never_send(self):
        for status in (None, 200, 301, 302, 307, 308, 401, "101"):
            for operation in (self.reply, lambda: speech.LiveTurn(self.cancel)):
                with self.subTest(status=status):
                    self.ws = Socket(_CREATED, _UPDATED)
                    self.ws.status = status
                    self.connect.return_value = self.ws
                    self.connect.reset_mock()
                    self.safe_failure(operation)
                    self.connect.assert_called_once()
                    self.assertEqual(self.ws.sent, [])
                    self.assertEqual(self.ws.closes, 1)

    def test_cancel_during_connection_shuts_down_before_greeting(self):
        def connect(*args, **kwargs):
            self.cancel.set()
            return self.ws

        self.connect.side_effect = connect
        with self.assertRaises(InterruptedError):
            self.reply()
        self.assertFalse(self.ws.receiving.is_set())
        self.assertEqual(self.ws.closes, 1)

    def test_transport_failure_does_not_replay_or_expose_header(self):
        self.connect.side_effect = OSError(_KEY + _PRIVATE)
        self.safe_failure(self.reply)
        self.connect.assert_called_once()

    def test_cancel_during_import_prevents_authentication(self):
        self.ws_module.enableTrace.side_effect = lambda enabled: self.cancel.set()
        with self.assertRaises(InterruptedError):
            self.reply()
        self.connect.assert_not_called()

    def test_cancel_during_shutdown_discards_both_kinds_of_result(self):
        for live in (True, False):
            with self.subTest(live=live):
                self.cancel.clear()
                self.ws = Socket()
                self.connect.return_value = self.ws
                self.ws.shutdown = Mock(side_effect=self.cancel.set)
                if live:
                    turn = self.turn(ack(), final())
                    turn.append(_PCM)
                    operation = turn.finish
                else:
                    self.ws.feed(_CREATED, audio(), caption(), done())
                    operation = self.reply
                with self.assertRaises(InterruptedError):
                    operation()
                self.ws.shutdown.assert_called_once()

    def test_cancel_wins_over_socket_failures_without_chaining(self):
        def interrupted(*args, **kwargs):
            self.cancel.set()
            raise OSError(_KEY + _PRIVATE)

        for operation in ("connect", "send", "recv"):
            with self.subTest(operation=operation):
                self.cancel.clear()
                self.ws = Socket(_CREATED)
                self.connect.return_value = self.ws
                self.connect.side_effect = interrupted if operation == "connect" else None
                if operation == "send":
                    self.ws.on_send = interrupted
                if operation == "recv":
                    self.ws.feed(interrupted)
                with self.assertRaises(InterruptedError) as error:
                    self.reply()
                self.assertEqual(str(error.exception), "")
                self.assertIsNone(error.exception.__context__)
                self.assertEqual(self.ws.closes, int(operation != "connect"))

    def test_malformed_greeting_and_server_details_stay_private(self):
        for message in ("", [], {}, {"type": 2}, _UPDATED, _PRIVATE + _KEY, OSError(_PRIVATE + _KEY),
                        {"type": "error", "error": {"message": _PRIVATE + _KEY}}, b"\xff",
                        "a" * 262_145, "é" * 131_073):
            self.ws = Socket(message)
            self.connect.return_value = self.ws
            self.safe_failure(lambda: speech.LiveTurn(self.cancel))
            self.assertEqual(self.ws.sent, [])
            self.assertEqual(self.ws.closes, 1)

    def test_missing_session_update_and_unexpected_vad_rejected(self):
        for update in (_CREATED, "", {"type": "error"},
                       {"type": "session.updated", "session": {"audio": {"input": {
                           "turn_detection": {"type": "server_vad"}}}}}):
            self.ws = Socket(_CREATED, update)
            self.connect.return_value = self.ws
            self.safe_failure(lambda: speech.LiveTurn(self.cancel))
            self.assertEqual(self.ws.types, ["session.update"])
            self.assertEqual(self.ws.closes, 1)

    def test_conflicting_session_settings_block_audio(self):
        for session in (None, {"type": "realtime"}, {"audio": {"input": {"format": {"rate": 16000}}}},
                        {"audio": {"input": {"transcription": {"model": "other"}}}},
                        {"audio": {"input": {"format": {"type": "audio/pcmu"}}}}):
            self.ws = Socket(_CREATED, dict(_UPDATED, session=session))
            self.connect.return_value = self.ws
            self.safe_failure(lambda: speech.LiveTurn(self.cancel))
            self.assertEqual(self.ws.types, ["session.update"])
            self.assertEqual(self.ws.closes, 1)

    def test_bounded_greeting_noise(self):
        self.ws.feed(*([_RATE] * 8), _CREATED, _UPDATED)
        self.safe_failure(lambda: speech.LiveTurn(self.cancel))
        self.assertEqual(self.ws.sent, [])

    def test_timeout_uses_absolute_handshake_deadline(self):
        clock = SimpleNamespace(monotonic=Mock(return_value=0.0))

        def stalled():
            clock.monotonic.return_value = 13.0
            return PollTimeout()

        self.ws.feed(_CREATED, stalled, _UPDATED)
        with patch.object(speech, "time", clock):
            with self.assertRaisesRegex(speech.SpeechError, "timed out"):
                speech.LiveTurn(self.cancel)
        self.assertEqual(self.ws.closes, 1)


class TranscriptionTests(Offline):
    def test_handshake_exact_pcm_order_single_commit_fresh_session(self):
        self.ws.feed(_RATE, _CREATED, _RATE, _UPDATED, PollTimeout(), ack(), final(" ready \n"))
        turn = speech.LiveTurn(self.cancel)
        self.addCleanup(turn.close)
        self.assertEqual(self.ws.sent, [{"type": "session.update", "session": {
            "type": "transcription", "audio": {"input": {"format": _FORMAT,
            "transcription": {"model": "gpt-live-transcribe"}, "turn_detection": None}}}}])
        turn.append(b"")
        turn.append(_PCM)
        turn.append(_PCM * 12_001)
        self.assertEqual(turn.finish(), "ready")
        self.safe_failure(turn.finish)
        self.safe_failure(lambda: turn.append(_PCM))
        turn.close()
        self.assertEqual(self.ws.types, ["session.update"] + ["input_audio_buffer.append"] * 3 +
                         ["input_audio_buffer.commit"])
        sent = [base64.b64decode(event["audio"]) for event in self.ws.sent[1:-1]]
        self.assertEqual(b"".join(sent), _PCM * 12_002)
        self.assertTrue(all(len(chunk) <= 48_000 for chunk in sent))
        self.assertEqual(self.ws.closes, 1)
        self.assertFalse(self.cancel.is_set())

    def test_final_before_ack_unrelated_finals_and_failure_ignored(self):
        turn = self.turn(final("wrong", "b"), trans("failed", "c"), final(), final(), ack())
        turn.append(_PCM)
        self.assertEqual(turn.finish(), "ready")

    def test_ack_before_final_ignores_other_item(self):
        turn = self.turn(ack(), ack(), final("wrong", "b"), trans("failed", "b"),
                         {"type": "conversation.item.added"}, final())
        turn.append(_PCM)
        self.assertEqual(turn.finish(), "ready")

    def test_acknowledged_blank_without_deltas_is_no_speech_in_either_order(self):
        for messages in ((ack(), final("")), (final(" \t\n\u2003"), ack())):
            with self.subTest(first=messages[0]["type"]):
                self.ws = Socket()
                self.connect.return_value = self.ws
                turn = self.turn(*messages)
                turn.append(_PCM)
                with self.assertRaises(speech.NoSpeech) as result:
                    turn.finish()
                self.assertIsInstance(result.exception, speech.SpeechError)
                self.assertEqual(str(result.exception), "No speech was recognized.")
                self.assertEqual(self.ws.types.count("input_audio_buffer.commit"), 1)
                self.assertEqual(self.ws.closes, 1)
                self.assertFalse(self.cancel.is_set())
                self.safe_failure(turn.finish)

    def test_acknowledged_blank_after_live_delta_preserves_no_speech(self):
        preview = Mock()
        turn = self.turn(trans("delta", delta=_PRIVATE), partial=preview)
        turn.append(_PCM)
        self.ws.on_send = lambda event: self.ws.feed(final(" \n"), ack())
        with self.assertRaises(speech.NoSpeech) as result:
            turn.finish()
        preview.assert_called_once_with(_PRIVATE)
        self.assertEqual(str(result.exception), "No speech was recognized.")
        self.assertIsNone(result.exception.__context__)
        self.assertFalse(turn._reader.is_alive())
        self.assertFalse(self.cancel.is_set())
        self.assertEqual(self.ws.types.count("input_audio_buffer.commit"), 1)
        self.assertEqual(self.ws.closes, 1)

    def test_unrelated_blank_does_not_displace_matching_final(self):
        turn = self.turn(final("", "b"), ack(), final(" ", "c"), final("ready"))
        turn.append(_PCM)
        self.assertEqual(turn.finish(), "ready")

    def test_live_delta_and_blank_final_cannot_hide_failed_item(self):
        preview = Mock()
        turn = self.turn(trans("delta", delta=_PRIVATE), partial=preview)
        turn.append(_PCM)
        self.ws.on_send = lambda event: self.ws.feed(final(" "), trans("failed"), ack())
        self.safe_failure(turn.finish)
        preview.assert_called_once_with(_PRIVATE)
        self.assertFalse(turn._reader.is_alive())
        self.assertEqual(self.ws.closes, 1)

    def test_cancel_during_blank_final_shutdown_wins_over_no_speech(self):
        turn = self.turn(ack(), final(" "))
        turn.append(_PCM)
        self.ws.shutdown = Mock(side_effect=self.cancel.set)
        with self.assertRaises(InterruptedError):
            turn.finish()
        self.ws.shutdown.assert_called_once()

    def test_never_promote_partial_or_unacknowledged_text(self):
        for events in ((final(),), (ack(), final("wrong", "b")), (ack(), trans("delta", delta=_PRIVATE)),
                       (final(" "),), (ack(), final("", "b")), (final("\t"), ack("b")),
                       (trans("failed"), final(" "), ack()), (final(""), {"type": "error"}, ack()),
                       (ack(), dict(final(" "), content_index=1)), (ack(), trans("completed")),
                       (trans("failed"), final(), ack()), (ack(), trans("failed")),
                       (ack(), ack("b"), final()), (final(), final("conflict"), ack()),
                       (ack(""), final()), (ack("a" * 257),), (ack(), final("é" * 32769)),
                       (ack(), dict(final(), content_index=1)), (ack(), dict(final(), transcript=None)),
                       (ack(), {"type": "error", "error": {"message": _PRIVATE}})):
            with self.subTest(types=[event["type"] for event in events]):
                self.ws = Socket()
                self.connect.return_value = self.ws
                turn = self.turn(*events, "")
                turn.append(_PCM)
                self.safe_failure(turn.finish)
                self.assertEqual(self.ws.closes, 1)

    def test_out_of_order_cache_bounded(self):
        turn = self.turn(*(final(item=str(i)) for i in range(5)), ack("0"))
        turn.append(_PCM)
        self.safe_failure(turn.finish)

    def test_empty_cancelled_or_abandoned_turn_never_commits(self):
        turn = self.turn()
        turn.append(b"")
        self.safe_failure(turn.finish)
        self.assertEqual(self.ws.types, ["session.update"])
        self.ws = Socket()
        self.connect.return_value = self.ws
        turn = self.turn()
        turn.append(_PCM)
        turn.close()
        turn.close()
        self.safe_failure(turn.finish)
        self.assertNotIn("input_audio_buffer.commit", self.ws.types)
        self.assertEqual(self.ws.closes, 1)

    def test_pcm_type_alignment_and_duration_fail_closed(self):
        for chunk in ("text", b"\x00", bytearray(_PCM), b"\x00" * (45 * 48_000)):
            self.ws = Socket()
            self.connect.return_value = self.ws
            turn = self.turn()
            turn.append(_PCM)
            self.safe_failure(lambda: turn.append(chunk))
            self.safe_failure(turn.finish)
            self.assertEqual(self.ws.types, ["session.update", "input_audio_buffer.append"])

    def test_cancel_between_chunks_stops_before_next_write(self):
        turn = self.turn()
        self.ws.on_send = lambda event: self.cancel.set()
        with self.assertRaises(InterruptedError):
            turn.append(_PCM * 12_001)
        self.assertEqual(self.ws.types, ["session.update", "input_audio_buffer.append"])
        self.assertEqual(self.ws.closes, 1)

    def test_cancel_before_commit(self):
        turn = self.turn()
        turn.append(_PCM)
        self.cancel.set()
        with self.assertRaises(InterruptedError):
            turn.finish()
        self.assertNotIn("input_audio_buffer.commit", self.ws.types)
        self.assertEqual(self.ws.closes, 1)

    def test_overlapping_finish_and_append_do_not_repeat_or_interleave_commit(self):
        turn = self.turn(ack(), final())
        turn.append(_PCM)

        def while_sending(event):
            self.safe_failure(turn.finish)
            self.safe_failure(lambda: turn.append(_PCM))

        self.ws.on_send = while_sending
        self.assertEqual(turn.finish(), "ready")
        self.assertEqual(self.ws.types, ["session.update", "input_audio_buffer.append",
                                       "input_audio_buffer.commit"])

    def test_capture_deadline_does_not_roll_forward_on_append(self):
        clock = SimpleNamespace(monotonic=Mock(return_value=0.0))
        with patch.object(speech, "time", clock):
            turn = self.turn()
            clock.monotonic.return_value = 40.0
            turn.append(_PCM)
            clock.monotonic.return_value = 61.0
            with self.assertRaisesRegex(speech.SpeechError, "timed out"):
                turn.finish()
        self.assertNotIn("input_audio_buffer.commit", self.ws.types)
        self.assertEqual(self.ws.closes, 1)

    def test_cancel_wins_over_final(self):
        def last():
            self.cancel.set()
            return final()

        turn = self.turn(ack(), last)
        turn.append(_PCM)
        with self.assertRaises(InterruptedError):
            turn.finish()
        self.assertEqual(self.ws.closes, 1)

    def test_commit_timeout_not_reset_by_other_events(self):
        clock = SimpleNamespace(monotonic=Mock(return_value=0.0))

        def delayed():
            clock.monotonic.return_value += 7.0
            return _RATE

        with patch.object(speech, "time", clock):
            turn = self.turn(delayed, delayed, ack(), final())
            turn.append(_PCM)
            with self.assertRaisesRegex(speech.SpeechError, "timed out"):
                turn.finish()
        self.assertEqual(self.ws.types.count("input_audio_buffer.commit"), 1)

    def test_failed_write_not_retried_or_exposed(self):
        turn = self.turn()
        turn.append(_PCM)
        self.ws.on_send = Mock(side_effect=OSError(_KEY + _PRIVATE))
        self.safe_failure(turn.finish)
        self.safe_failure(turn.finish)
        self.assertEqual(self.ws.types.count("input_audio_buffer.commit"), 1)
        self.assertEqual(self.ws.closes, 1)
        self.connect.assert_called_once()

    def test_cumulative_previews_while_recording_are_separate_from_final(self):
        previews = []
        seen = threading.Event()

        def preview(text):
            previews.append(text)
            if len(previews) == 2:
                seen.set()

        turn = self.turn(trans("delta", delta="hi"), trans("delta", "b", delta="wrong"),
                         trans("delta", delta=" there"), partial=preview)
        turn.append(_PCM)
        self.assertTrue(seen.wait(2))
        self.assertNotIn("input_audio_buffer.commit", self.ws.types)
        turn.append(_PCM)
        self.ws.on_send = lambda event: self.ws.feed(final("corrected"), ack())
        self.assertEqual(turn.finish(), "corrected")
        self.assertEqual(previews, ["hi", "hi there"])
        self.assertFalse(turn._reader.is_alive())

    def test_stalled_preview_does_not_block_another_append(self):
        entered, release = threading.Event(), threading.Event()

        def preview(text):
            entered.set()
            release.wait(2)

        turn = self.turn(trans("delta", delta="draft"), partial=preview)
        try:
            turn.append(_PCM)
            self.assertTrue(entered.wait(1))
            turn.append(_PCM)
            self.assertEqual(self.ws.types.count("input_audio_buffer.append"), 2)
        finally:
            release.set()
            turn.close()
        self.assertFalse(turn._reader.is_alive())
        self.assertNotIn("input_audio_buffer.commit", self.ws.types)

    def test_cancel_while_reader_waits_for_final(self):
        turn = self.turn(partial=lambda text: None)
        turn.append(_PCM)

        def on_commit(event):
            self.ws.feed(lambda: self.cancel.set() or PollTimeout())

        self.ws.on_send = on_commit
        with self.assertRaises(InterruptedError):
            turn.finish()
        self.assertFalse(turn._reader.is_alive())
        self.assertEqual(self.ws.closes, 1)

    def test_no_callback_exception_or_oversize_preview_escapes(self):
        for delta in (_PRIVATE, "x" * 65537):
            self.ws = Socket()
            self.connect.return_value = self.ws
            callback = Mock(side_effect=ValueError(_KEY + _PRIVATE))
            turn = self.turn(trans("delta", delta=delta), partial=callback)
            turn.append(_PCM)
            turn._reader.join(2)
            self.safe_failure(turn.finish)
            self.assertEqual(callback.call_count, int(delta == _PRIVATE))
            self.assertNotIn("input_audio_buffer.commit", self.ws.types)


class ReplyTests(Offline):
    def test_text_only_request_verified_raw_pcm_and_all_choices(self):
        self.assertEqual(speech.MODELS, ("gpt-realtime-2.1-mini", "gpt-realtime-2.1"))
        self.assertEqual(speech.VOICES, ("marin", "cedar", "alloy", "ash", "ballad",
                                         "coral", "echo", "sage", "shimmer", "verse"))
        for i, voice in enumerate(speech.VOICES):
            model = speech.MODELS[i % 2]
            self.ws = Socket(_CREATED, {"type": "response.created", "response": {"id": "r"}},
                             audio(response_id="r", item_id="i"), _RATE,
                             caption("PRIVATE, test phrase!", response_id="r", item_id="i"),
                             audio(b"\x03\x00", response_id="r", item_id="i"), done(id="r"))
            self.connect.return_value = self.ws
            self.assertEqual(self.reply(model=model, voice=voice), _PCM + b"\x03\x00")
            self.assertEqual(self.connect.call_args.args, (_BASE + "model=" + model,))
            self.assertEqual(self.connect.call_args.kwargs["redirect_limit"], 0)
            self.assertEqual(self.ws.types, ["response.create"])
            response = self.ws.sent[0]["response"]
            self.assertEqual(response["conversation"], "none")
            self.assertEqual(response["output_modalities"], ["audio"])
            self.assertEqual(response["audio"], {"output": {"voice": voice, "format": _FORMAT}})
            self.assertEqual(response["input"], [{"type": "message", "role": "user",
                             "content": [{"type": "input_text", "text": _PRIVATE}]}])
            self.assertEqual(response["max_output_tokens"], 512)
            self.assertNotIn(_PRIVATE, response["instructions"])
            self.assertEqual(self.ws.closes, 1)
        self.assertEqual(self.connect.call_count, len(speech.VOICES))

    def test_model_voice_and_text_rejected_before_connect(self):
        for text in ("", "  ", "?!", "x" * 101, None, b"words", "bad\ud800"):
            self.safe_failure(lambda: self.reply(text=text))
        for model in ("gpt-realtime-2.1&key=bad", "OTHER", None, []):
            self.safe_failure(lambda: self.reply(model=model))
        for voice in ("MARIN", "", "custom", None, []):
            self.safe_failure(lambda: self.reply(voice=voice))
        self.connect.assert_not_called()

    def test_unicode_normalization_and_exact_length_boundary(self):
        text = "é" * 100
        self.ws.feed(_CREATED, audio(), caption("E\u0301" * 100), done())
        self.assertEqual(self.reply(text=text), _PCM)

    def test_different_combining_marks_are_not_a_match(self):
        self.ws.feed(_CREATED, audio(), caption("की"), done())
        self.safe_failure(lambda: self.reply(text="कि"))

    def test_mismatch_missing_or_unfinished_reply_never_releases_audio(self):
        for events in ((audio(), caption("added " + _PRIVATE), done()), (audio(), done()),
                       (audio(), caption("phrase private test"), done()), (caption(), done()),
                       (audio(), caption(), done("cancelled")), (audio(), caption(), done("incomplete")),
                       (audio(), caption(), {"type": "response.done"}), (audio(), caption(), ""),
                       (audio(), caption(), {"type": "error", "message": _KEY + _PRIVATE}),
                       (audio(), caption("wrong"), caption(), done()), (audio(), caption(None), done()),
                       (audio(response_id="1"), caption(response_id="2"), done()),
                       (audio(item_id="1"), caption(item_id="2"), done()),
                       (audio(response_id="1"), caption(), done(id="2"))):
            self.ws = Socket(_CREATED, *events)
            self.connect.return_value = self.ws
            self.safe_failure(self.reply)
            self.assertEqual(self.ws.closes, 1)
            self.assertEqual(self.ws.types, ["response.create"])

    def test_invalid_base64_empty_odd_and_excess_audio_rejected(self):
        block = audio(b"\x00" * 320_000)
        for parts in ((dict(audio(), delta="%%%%"),), (audio(b""),), (audio(b"x"),),
                      (block, block, block, audio()), ("x" * 524_289,)):
            self.ws = Socket(_CREATED, *parts, caption(), done())
            self.connect.return_value = self.ws
            self.safe_failure(self.reply)
            self.assertEqual(self.ws.closes, 1)

    def test_one_audio_segment_cannot_verify_another(self):
        for field in ("output_index", "content_index"):
            for other in (1, False, -1, None):
                self.ws = Socket(_CREATED, audio(**{field: 0}), caption(**{field: other}), done())
                self.connect.return_value = self.ws
                self.safe_failure(self.reply)
                self.assertEqual(self.ws.closes, 1)

    def test_cancel_before_reply_release_discards_verified_audio(self):
        def last():
            self.cancel.set()
            return done()

        self.ws.feed(_CREATED, audio(), caption(), last)
        with self.assertRaises(InterruptedError):
            self.reply()
        self.assertEqual(self.ws.closes, 1)

    def test_reply_deadline_includes_handshake(self):
        clock = SimpleNamespace(monotonic=Mock(return_value=0.0))

        def wait():
            clock.monotonic.return_value += 9.0
            return PollTimeout()

        self.ws.feed(wait, _CREATED, audio(), wait, caption(), done())
        with patch.object(speech, "time", clock):
            with self.assertRaisesRegex(speech.SpeechError, "timed out"):
                self.reply()
        self.assertEqual(self.ws.closes, 1)

    def test_reply_send_exception_never_contains_key_or_text(self):
        self.ws.feed(_CREATED)
        self.ws.on_send = Mock(side_effect=RuntimeError(_KEY + _PRIVATE))
        self.safe_failure(self.reply)
        self.connect.assert_called_once()
        self.assertEqual(self.ws.closes, 1)


if __name__ == "__main__":
    unittest.main()

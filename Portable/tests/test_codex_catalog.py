"""Codex catalog exchanges through the real bridge with in-memory pipes only."""

from contextlib import redirect_stderr, redirect_stdout
import io
import json
from pathlib import Path
import sys
import threading
from types import SimpleNamespace
import unittest
from unittest.mock import patch

with patch.object(sys, "path", [str(Path(__file__).resolve().parents[1]), *sys.path]):
    from cloudy_portable import planners


def page(number, entries, cursor=None):
    return {"id": 3 + number, "result": {"data": entries, "nextCursor": cursor}}


class CodexCatalogTests(unittest.TestCase):
    def setUp(self):
        self.stop = threading.Event()
        self.path = self.enterContext(patch.object(planners, "command_path", return_value="/fixture/codex"))
        self.enterContext(patch.object(planners, "os", SimpleNamespace(environ={})))
        folder = self.enterContext(patch.object(planners.tempfile, "TemporaryDirectory"))
        self.folder = folder.return_value
        self.folder.name = "/fixture/empty"
        self.launch = self.enterContext(patch.object(planners.subprocess, "Popen"))
        self.proc = self.launch.return_value
        self.enterContext(patch.object(threading, "Thread"))
        self.inbox = self.enterContext(patch.object(planners.queue, "Queue")).return_value
        self.frames = [{"id": 1, "result": {}}, {"id": 2, "result": {"account": {"type": "chatgpt"}}}]
        self.inbox.get.side_effect = lambda timeout: self.frames.pop(0)

    def sent(self):
        return [json.loads(call.args[0]) for call in self.proc.stdin.write.call_args_list]

    def assert_closed(self):
        self.proc.terminate.assert_called_once()
        self.proc.stdin.close.assert_called_once()
        self.proc.stdout.close.assert_called_once()
        self.folder.cleanup.assert_called_once()
        self.assertFalse({"thread/start", "turn/start"} & {frame["method"] for frame in self.sent()})

    def test_lists_only_wire_ids_in_server_order_without_resolving_the_default(self):
        self.frames.extend([
            page(0, [{"model": "z-1", "id": "picker-only", "inputModalities": ["image", "text"]},
                     {"model": "hidden", "hidden": True}, {"model": "text", "inputModalities": ["text"]},
                     {"model": "image", "inputModalities": ["image"]}, {"model": "codex-default"},
                     {"model": "invalid", "inputModalities": "text,image"}, {"id": "no-model"}], "p+/="),
            {"method": "account/updated", "params": {"authMode": "chatgpt"}},
            page(1, [{"model": "z-1"}, {"model": "a/B_c:1.0", "isDefault": True}]),
        ])
        self.assertEqual(planners.codex_models(), ("z-1", "a/B_c:1.0"))
        self.assertEqual(planners.planner_for("codex").model, "")
        frames = self.sent()
        self.assertEqual([frame["method"] for frame in frames],
                         ["initialize", "initialized", "account/read", "model/list", "model/list"])
        self.assertEqual(frames[2]["params"], {"refreshToken": False})
        params = {"modelProvider": "openai", "includeHidden": False, "limit": 100}
        self.assertEqual(frames[3]["params"], params)
        self.assertEqual(frames[4]["params"], dict(params, cursor="p+/="))
        self.launch.assert_called_once()
        self.assert_closed()

    def test_filters_malformed_overrides_and_accepts_legacy_entries(self):
        invalid = ["", "bad id", "id\n", "é", "x" * 129, "a|b", None, 1]
        self.frames.append(page(0, [{"model": value} for value in invalid] + [
            {"model": "hidden", "hidden": "true"}, {"model": "null", "inputModalities": None},
            {"model": "wrong", "inputModalities": ["text", "image", 1]}, {"model": "x" * 128}], ""))
        self.assertEqual(planners.codex_models(), ("x" * 128,))

    def test_empty_catalog_does_not_invent_a_default(self):
        self.frames.append({"id": 3, "result": {"data": []}})
        self.assertEqual(planners.codex_models(), ())
        self.assert_closed()

    def test_missing_cli_and_failed_launch_are_actionable_and_private(self):
        self.path.return_value = None
        with self.assertRaisesRegex(planners.PlannerReplyError, "Install.*Codex CLI"):
            planners.codex_models()
        self.launch.assert_not_called()
        self.path.return_value = "/fixture/codex"
        self.launch.side_effect = OSError("private path")
        with self.assertRaises(planners.PlannerReplyError) as failure:
            planners.codex_models()
        self.assertEqual(str(failure.exception), planners._CODEX_UNAVAILABLE)
        self.folder.cleanup.assert_called_once()

    def test_wrong_account_stops_before_model_list(self):
        self.frames[1]["result"]["account"] = {"type": "apiKey"}
        with self.assertRaisesRegex(planners.PlannerReplyError, "codex login.*ChatGPT"):
            planners.codex_models()
        self.assertEqual(self.sent()[-1]["method"], "account/read")
        self.assert_closed()

    def test_account_change_during_pagination_discards_all_choices(self):
        self.frames.extend([page(0, [{"model": "first"}], "next"),
                            {"method": "account/updated", "params": {"authMode": None}},
                            page(1, [{"model": "last"}])])
        with self.assertRaisesRegex(planners.PlannerReplyError, "codex login"):
            planners.codex_models()
        self.assert_closed()

    def test_no_partial_list_or_output_for_bad_pages_and_cli_errors(self):
        handshake = self.frames.copy()
        for bad in ({"id": 4, "error": {"message": "private body"}}, {"id": 4, "result": {}},
                    page(1, "private body"), page(1, [None]), page(1, [{}] * 101),
                    page(1, [], 123), page(1, [], "repeated")):
            with self.subTest(frame=bad):
                self.frames = handshake + [page(0, [{"model": "first"}], "repeated"), bad]
                self.proc.reset_mock()
                self.folder.reset_mock()
                output = io.StringIO()
                with redirect_stdout(output), redirect_stderr(output):
                    with self.assertRaises(planners.PlannerReplyError) as failure:
                        planners.codex_models()
                self.assertEqual(str(failure.exception), planners._CODEX_CATALOG)
                self.assertIsNone(failure.exception.__context__)
                self.assertEqual(output.getvalue(), "")
                self.assertEqual(len(self.sent()), 5)
                self.assert_closed()

    def test_first_page_plus_at_most_twenty_continuations(self):
        self.frames.extend(page(i, [], str(i)) for i in range(21))
        self.frames.append(page(21, [{"model": "past-limit"}]))
        with self.assertRaises(planners.PlannerReplyError):
            planners.codex_models()
        self.assertEqual(sum(f["method"] == "model/list" for f in self.sent()), 21)
        self.assert_closed()

    def test_one_deadline_covers_account_and_all_pages(self):
        clock = self.enterContext(patch.object(planners, "time"))
        clock.monotonic.return_value = 0
        self.frames.extend([page(0, [], "more"), page(1, [{"model": "late"}])])

        def receive(timeout):
            clock.monotonic.return_value += 3
            return self.frames.pop(0)

        self.inbox.get.side_effect = receive
        with self.assertRaises(planners.PlannerReplyError):
            planners.codex_models()
        self.assertEqual(self.frames, [])
        self.assert_closed()

    def test_already_cancelled_does_not_even_locate_cli(self):
        self.stop.set()
        with self.assertRaisesRegex(RuntimeError, "^Stopped$"):
            planners.codex_models(self.stop)
        self.path.assert_not_called()
        self.launch.assert_not_called()

    def test_cancel_during_setup_stops_before_listing_and_closes_pipes(self):
        self.proc.stdin.flush.side_effect = self.stop.set
        with self.assertRaisesRegex(RuntimeError, "^Stopped$"):
            planners.codex_models(self.stop)
        self.assertEqual([frame["method"] for frame in self.sent()], ["initialize"])
        self.assert_closed()

    def test_stop_during_page_read_prevents_another_request_and_closes_bridge(self):
        self.frames.append(page(0, [{"model": "first"}], "more"))

        def receive(timeout):
            if len(self.frames) == 1:
                self.stop.set()
            return self.frames.pop(0)

        self.inbox.get.side_effect = receive
        with self.assertRaisesRegex(RuntimeError, "^Stopped$"):
            planners.codex_models(self.stop)
        self.assertEqual(len(self.sent()), 4)
        self.assert_closed()

    def test_stop_during_cleanup_wins_over_completed_catalog(self):
        self.frames.append(page(0, [{"model": "ready"}]))
        self.proc.terminate.side_effect = self.stop.set
        with self.assertRaisesRegex(RuntimeError, "^Stopped$"):
            planners.codex_models(self.stop)
        self.assert_closed()

    def test_teardown_failure_does_not_expose_details_or_return_choices(self):
        self.frames.append(page(0, [{"model": "ready"}]))
        self.proc.terminate.side_effect = OSError("private process details")
        with self.assertRaises(planners.PlannerReplyError) as failure:
            planners.codex_models()
        self.assertEqual(str(failure.exception), planners._CODEX_CATALOG)
        self.assertIsNone(failure.exception.__context__)
        self.assert_closed()

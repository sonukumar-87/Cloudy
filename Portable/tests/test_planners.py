"""Planner protocols over in-memory HTTP and JSON-lines fixtures only."""

import base64
import http.client
import io
import json
from pathlib import Path
import queue
import subprocess
import sys
import threading
from types import SimpleNamespace
import unittest
from unittest.mock import Mock, call, patch

with patch.object(sys, "path", [str(Path(__file__).resolve().parents[1]), *sys.path]):
    from cloudy_portable import planners
    from cloudy_portable.engine import Engine
    from cloudy_portable.commands import Action, decode_action


GOAL = 'Explain “café”\nwithout changing the document.'
REPLY = '{"action":"done","value":"Ready"}'
FRAME = b"\xff\xd8fixture\xff\xd9"
ENCODED = base64.b64encode(FRAME).decode("ascii")
HISTORY = tuple(f"Step {n}" for n in range(16))


def connection(payload, *, status=200):
    conn = Mock(spec_set=["connect", "timeout", "sock", "request", "getresponse", "close"])
    response = conn.getresponse.return_value
    response.status = status
    response.read.return_value = payload if isinstance(payload, bytes) else json.dumps(payload).encode()
    return conn


class OfflineCase(unittest.TestCase):
    def replace(self, owner, field, **kwargs):
        change = patch.object(owner, field, **kwargs)
        mock = change.start()
        self.addCleanup(change.stop)
        return mock

    def setUp(self):
        self.cancel = threading.Event()
        self.env = {"PATH": "/fixture/bin", "HOME": "/fixture/home", "OPENAI_API_KEY": "fixture-only"}
        self.replace(planners, "os", new=SimpleNamespace(environ=self.env))
        self.http = self.replace(http.client, "HTTPConnection")
        self.https = self.replace(http.client, "HTTPSConnection")
        self.which = self.replace(planners.shutil, "which", return_value=None)
        self.process = self.replace(subprocess, "Popen")
        self.folder = self.replace(planners.tempfile, "TemporaryDirectory")
        self.folder.return_value.name = "/fixture/empty"
        self.thread = self.replace(threading, "Thread")

    def question(self, raw, *, image=False, app="chrome"):
        self.assertEqual(json.loads(raw), {
            "platform": sys.platform, "goal": GOAL, "app": app,
            "sent": list(HISTORY[-12:]), "current_image": image,
        })


class ConfigurationTests(OfflineCase):
    def test_prompt_requires_visual_state_check_before_toggling(self):
        self.assertIn("Check the current image for the toggle's state before pressing it", planners.PROMPT)
        self.assertIn("Leave it unchanged if it already matches the request", planners.PROMPT)
        self.assertIn("Ask if the state is unclear", planners.PROMPT)

    def test_prompt_key_list_matches_planner_parser_and_excludes_native_browser_commands(self):
        advertised = set(planners.PROMPT.split("; key=")[1].split(";")[0].split(","))
        self.assertTrue({"close_tab", "reopen_tab", "reload"}.isdisjoint(advertised))
        allowed = set()
        for key in planners.KEYS:
            try:
                decode_action(json.dumps({"action": "key", "value": key}), False)
            except ValueError:
                continue
            allowed.add(key)
        self.assertEqual(advertised, allowed)

    def test_hosted_prepare_checks_only_the_selected_key_and_never_contacts_a_provider(self):
        for provider, variable in (("openai", "OPENAI_API_KEY"), ("openrouter", "OPENROUTER_API_KEY")):
            self.env.update(OPENAI_API_KEY="ai-fixture", OPENROUTER_API_KEY="router-fixture")
            client = planners.planner_for(provider, "model")
            client.prepare(self.cancel)
            self.env.pop(variable)
            for invalid in (None, "  ", "private\nvalue"):
                if invalid is not None:
                    self.env[variable] = invalid
                with self.subTest(provider=provider, invalid=invalid), \
                        self.assertRaises(planners.PlannerSetupError) as error:
                    client.prepare(self.cancel)
                self.assertIn(variable, str(error.exception))
                self.assertNotIn("private", str(error.exception))
        self.http.assert_not_called()
        self.https.assert_not_called()
        self.which.assert_not_called()
        self.process.assert_not_called()

    def test_prepare_cancellation_precedes_all_setup(self):
        self.cancel.set()
        self.env.clear()
        for name in ("codex", "openai", "openrouter", "ollama"):
            with self.subTest(name=name), self.assertRaisesRegex(RuntimeError, "Stopped"):
                planners.planner_for(name, "model").prepare(self.cancel)
        self.which.assert_not_called()
        self.process.assert_not_called()
        self.http.assert_not_called()
        self.https.assert_not_called()

    def test_ollama_preparation_cannot_authorize_a_different_model_or_task(self):
        for change in ("model", "task", "close"):
            with self.subTest(change=change):
                planner = planners.planner_for("ollama", "local")
                tags = connection({"models": [{"name": "local"}]})
                removed = connection({"models": []})
                self.http.side_effect = [tags, removed]
                planner.prepare(self.cancel)
                if change == "model":
                    planner.model = "other"
                elif change == "close":
                    planner.close()
                cancel = threading.Event() if change == "task" else self.cancel
                with self.assertRaisesRegex(planners.PlannerReplyError, "Find models"):
                    planner.next(GOAL, "", (), FRAME, cancel)
                removed.request.assert_called_once_with("GET", "/api/tags", None, {"Content-Type": "application/json"})
        self.https.assert_not_called()

    def test_codex_missing_and_launch_failure_are_distinct_and_safe(self):
        client = planners.planner_for("codex")
        with self.assertRaisesRegex(planners.PlannerSetupError, "Install.*Codex CLI"):
            client.prepare(self.cancel)
        self.process.assert_not_called()
        self.replace(planners, "command_path", return_value="/fixture/bin/codex")
        self.process.side_effect = OSError("private path")
        with self.assertRaises(planners.PlannerSetupError) as error:
            client.prepare(self.cancel)
        self.assertIn("Codex CLI unavailable", str(error.exception))
        self.assertNotIn("private", str(error.exception))
        self.folder.return_value.cleanup.assert_called_once()
        self.http.assert_not_called()
        self.https.assert_not_called()

    def test_reader_start_failure_closes_the_new_cli(self):
        self.replace(planners, "command_path", return_value="/fixture/bin/codex")
        self.thread.return_value.start.side_effect = RuntimeError("private thread detail")
        with self.assertRaisesRegex(planners.PlannerSetupError, "Codex CLI unavailable"):
            planners.planner_for("codex").prepare(self.cancel)
        self.process.return_value.terminate.assert_called_once()
        self.process.return_value.stdin.write.assert_not_called()
        self.folder.return_value.cleanup.assert_called_once()

    def test_native_and_provider_selection_do_not_touch_transports(self):
        self.assertIsNone(planners.planner_for("native"))
        for name, model in (("ollama", "local:7b"), ("openai", "x" * 160), ("codex", ""),
                            ("codex", "selected-model"), ("openrouter", "vendor/model:free")):
            planner = planners.planner_for(name, model)
            self.assertEqual((planner.provider, planner.model), (name, model))
            planner.close()
        for name, model in (("other", "model"), ("ollama", ""), ("openai", " "),
                            ("openrouter", ""), ("openrouter", "wrong model"),
                            ("openai", "x" * 161), ("codex", "with spaces"),
                            ("ollama", "two\nlines"), ("codex", "model\0")):
            with self.subTest(name=name, model=model), self.assertRaises(ValueError):
                planners.planner_for(name, model)
        self.which.assert_not_called()
        self.process.assert_not_called()
        self.http.assert_not_called()
        self.https.assert_not_called()

    def test_cancel_before_next_does_not_even_discover_a_model(self):
        self.cancel.set()
        for provider in ("codex", "openai", "ollama", "openrouter"):
            with self.subTest(provider=provider), self.assertRaises(RuntimeError):
                planners.planner_for(provider, "fixture").next(GOAL, "", (), FRAME, self.cancel)
        self.which.assert_not_called()
        self.process.assert_not_called()
        self.http.assert_not_called()
        self.https.assert_not_called()

    def test_cli_resolution_uses_resolved_file_outside_working_directory(self):
        self.assertIsNone(planners.command_path())
        self.which.return_value = "fixture"
        paths = self.replace(planners, "Path")
        path = paths.return_value.resolve.return_value
        for platform, suffix, regular, cwd, allowed in (
            ("linux", "", True, False, True), ("linux", "", False, False, False),
            ("linux", "", True, True, False), ("win32", ".cmd", True, False, False),
            ("win32", ".EXE", True, False, True), ("win32", ".exe", True, True, False),
        ):
            with self.subTest(platform=platform, suffix=suffix, cwd=cwd), patch.object(sys, "platform", platform):
                path.is_file.return_value = regular
                path.parent = paths.cwd.return_value if cwd else "elsewhere"
                path.suffix = suffix
                self.assertEqual(planners.command_path(), str(path) if allowed else None)
                self.which.assert_called_with("codex.exe" if platform == "win32" else "codex")

    def test_missing_cli_and_missing_key_do_not_fall_through_to_a_different_provider(self):
        self.env.clear()
        for provider in ("codex", "openai", "unknown"):
            with self.subTest(provider=provider), self.assertRaises(RuntimeError):
                planners.Planner(provider, "fixture").next(GOAL, "", (), None, self.cancel)
        self.http.assert_not_called()
        self.https.assert_not_called()
        self.process.assert_not_called()


class TransportTests(OfflineCase):
    def test_short_http_body_cannot_finish_a_step_or_trigger_a_retry(self):
        self.env["OPENROUTER_API_KEY"] = "fixture"
        for status, payload in ((400, {"error": {"message": "Reasoning is mandatory"}}),
                                (200, {"choices": [{"finish_reason": "stop", "message": {"content": REPLY}}]})):
            with self.subTest(status=status):
                conn = connection(payload, status=status)
                response = conn.getresponse.return_value
                response.length = len(response.read.return_value) + 1
                self.https.side_effect = [conn]
                with self.assertRaisesRegex(planners.PlannerReplyError, "cut short"):
                    planners.planner_for("openrouter", "fixture").next(GOAL, "", (), FRAME, self.cancel)
                conn.request.assert_called_once()
                conn.close.assert_called_once()

    def test_response_at_the_size_boundary_and_authorization(self):
        conn = connection(b'{"ok":true}'.ljust(1_048_576))
        self.assertEqual(planners._json(conn, "POST", "/test", {"q": "Ω"}, "fixture"), {"ok": True})
        method, path, body, headers = conn.request.call_args.args
        self.assertEqual((method, path, json.loads(body)), ("POST", "/test", {"q": "Ω"}))
        self.assertEqual(headers, {"Content-Type": "application/json", "Authorization": "Bearer fixture"})
        conn.getresponse.return_value.read.assert_called_once_with(1_048_577)
        conn.close.assert_called_once()

    def test_invalid_responses_close_once_without_following_redirects_or_retrying(self):
        for status, raw, error in (
            (302, b"redirect", RuntimeError), (401, b"private", RuntimeError),
            (500, b"private", RuntimeError), (200, b"{}", None),
            (200, b"[]", ValueError), (200, b"null", ValueError), (200, b"{", ValueError),
            (200, b"\xff", RuntimeError), (200, b"{}" + b" " * 1_048_575, RuntimeError),
        ):
            with self.subTest(status=status, length=len(raw)):
                conn = connection(raw, status=status)
                if error:
                    with self.assertRaises(error) as raised:
                        planners._json(conn, "GET", "/test")
                    self.assertNotIn("private", str(raised.exception))
                else:
                    self.assertEqual(planners._json(conn, "GET", "/test"), {})
                if status != 200:
                    conn.getresponse.return_value.read.assert_not_called()
                conn.request.assert_called_once_with("GET", "/test", None, {"Content-Type": "application/json"})
                conn.close.assert_called_once()

    def test_transport_errors_close_the_connection_at_each_stage(self):
        for phase, error, expected in (("request", TimeoutError(), TimeoutError),
                                       ("getresponse", http.client.BadStatusLine("private"), RuntimeError),
                                       ("read", http.client.IncompleteRead(b"private"), RuntimeError)):
            with self.subTest(phase=phase):
                conn = connection({})
                owner = conn.getresponse.return_value if phase == "read" else conn
                getattr(owner, phase).side_effect = error
                with self.assertRaises(expected) as raised:
                    planners._json(conn, "GET", "/test")
                self.assertNotIn("private", str(raised.exception))
                conn.close.assert_called_once()


class HostedConnectionTests(unittest.TestCase):
    """Real HTTP framing and Stop watchers over in-memory sockets only."""

    def setUp(self):
        self.enterContext(patch.object(planners, "_provider_key", return_value="fixture"))
        self.enterContext(patch.object(planners.socket, "create_connection", side_effect=AssertionError))
        self.probe = self.enterContext(patch.object(planners.select, "select", return_value=([], [], [])))
        self.https = self.enterContext(patch.object(http.client, "HTTPSConnection", side_effect=self.connection))
        self.sockets = []

    def connection(self, host, timeout):
        conn = http.client.HTTPConnection(host, 443, timeout=timeout)
        conn.default_port = 443
        sock = Mock()

        def connect():
            self.sockets.append(sock)
            conn.sock = sock

        conn.connect = connect
        sock.pending.return_value = 0
        answer = ({"choices": [{"finish_reason": "stop", "message": {"content": REPLY}}]}
                  if host == "openrouter.ai" else {"status": "completed", "output": [
                      {"type": "message", "content": [{"type": "output_text", "text": REPLY}]}]})
        data = json.dumps(answer).encode()
        if host == "openrouter.ai":
            reply = b"Transfer-Encoding: chunked\r\n\r\n%X\r\n" % len(data) + data + b"\r\n0\r\n\r\n"
        else:
            reply = b"Content-Length: %d\r\n\r\n" % len(data) + data
        sock.makefile.side_effect = lambda _: io.BytesIO(b"HTTP/1.1 200 OK\r\n" + reply)
        return conn

    def start(self, provider="openai"):
        self.cancel = threading.Event()
        self.sockets.clear()
        self.https.reset_mock()
        client = planners.planner_for(provider, "fixture")
        self.addCleanup(client.close)
        client.prepare(self.cancel)
        self.https.assert_not_called()
        self.assertEqual(client.next(GOAL, "chrome", (), FRAME, self.cancel), REPLY)
        return client, self.sockets[0]

    def posts(self):
        return [c.args[0] for sock in self.sockets for c in sock.sendall.call_args_list
                if c.args[0].startswith(b"POST ")]

    def test_reuse_only_within_one_prepared_task_and_refresh_timeout(self):
        for provider, host in (("openai", "api.openai.com"), ("openrouter", "openrouter.ai")):
            with self.subTest(provider=provider):
                client, sock = self.start(provider)
                self.cancel.deadline = planners.time.monotonic() + 10
                self.assertEqual(client.next(GOAL, "chrome", HISTORY, None, self.cancel), REPLY)
                self.https.assert_called_once()
                self.assertEqual(len(self.sockets), 1)
                self.assertEqual(len(self.posts()), 2)
                self.assertTrue(all(b"Host: " + host.encode() + b"\r\n" in p for p in self.posts()))
                self.assertNotIn(ENCODED.encode(), sock.sendall.call_args.args[0])
                self.assertTrue(0 < sock.settimeout.call_args.args[0] <= 10)
                sock.close.assert_not_called()
                client.close()
                client.close()
                sock.close.assert_called_once()

    def test_model_provider_budget_prepare_and_close_end_reuse(self):
        for change in ("model", "provider", "budget", "prepare", "close"):
            with self.subTest(change=change):
                client, sock = self.start()
                cancel = self.cancel
                if change == "model":
                    client.model = "another"
                elif change == "provider":
                    client.provider = "openrouter"
                elif change == "budget":
                    cancel = threading.Event()
                elif change == "prepare":
                    client.prepare(cancel)
                else:
                    client.close()
                self.assertEqual(client.next(GOAL, "chrome", (), FRAME, cancel), REPLY)
                self.assertEqual((len(self.sockets), len(self.posts())), (2, 2))
                sock.close.assert_called_once()

    def test_stale_socket_replaced_before_post_only(self):
        for stale in ("readable", "pending", "closed", "host", "port"):
            with self.subTest(stale=stale):
                client, sock = self.start()
                self.probe.return_value = ([sock], [], []) if stale == "readable" else ([], [], [])
                if stale == "pending":
                    sock.pending.return_value = 1
                if stale == "closed":
                    sock.pending.side_effect = OSError()
                if stale == "host":
                    client._idle.host = "other.invalid"
                if stale == "port":
                    client._idle.port = 444
                self.assertEqual(client.next(GOAL, "chrome", (), FRAME, self.cancel), REPLY)
                self.assertEqual((len(self.sockets), len(self.posts())), (2, 2))
                sock.close.assert_called_once()

    def test_server_close_retires_socket_before_next_step(self):
        client, sock = self.start()
        body = sock.makefile.side_effect("rb").getvalue()
        sock.makefile.side_effect = lambda _: io.BytesIO(body.replace(
            b"Content-Length:", b"Connection: close\r\nContent-Length:", 1))
        self.assertEqual(client.next(GOAL, "chrome", HISTORY, None, self.cancel), REPLY)
        sock.close.assert_called_once()
        self.assertEqual(client.next(GOAL, "chrome", HISTORY, FRAME, self.cancel), REPLY)
        self.assertEqual((len(self.sockets), len(self.posts())), (2, 3))

    def test_only_explicit_reasoning_rejection_reposts_on_a_fresh_connection(self):
        client, sock = self.start("openrouter")
        error = b'{"error":{"message":"Reasoning is mandatory"}}'
        sock.makefile.side_effect = lambda _: io.BytesIO(
            b"HTTP/1.1 400 Bad Request\r\nContent-Length: %d\r\n\r\n" % len(error) + error)
        self.assertEqual(client.next(GOAL, "chrome", HISTORY, FRAME, self.cancel), REPLY)
        self.assertEqual((len(self.sockets), len(self.posts()), client.retry_count), (2, 3, 1))
        sock.close.assert_called_once()

    def test_reused_transport_failure_never_replays_a_post(self):
        for error in (TimeoutError(), http.client.RemoteDisconnected(), BrokenPipeError()):
            with self.subTest(error=type(error)):
                client, sock = self.start("openrouter")
                operation = sock.sendall if isinstance(error, BrokenPipeError) else sock.makefile
                operation.side_effect = error
                with self.assertRaises(planners.PlannerReplyError):
                    client.next(GOAL, "chrome", (), FRAME, self.cancel)
                self.assertEqual((len(self.sockets), len(self.posts()), client.retry_count), (1, 2, 0))
                sock.close.assert_called_once()

    def test_stop_between_steps_closes_idle_connection_before_another_post(self):
        client, sock = self.start()
        self.cancel.set()
        with self.assertRaisesRegex(RuntimeError, "^Stopped$"):
            client.next(GOAL, "chrome", (), FRAME, self.cancel)
        sock.close.assert_called_once()
        self.assertEqual(len(self.posts()), 1)

    def test_stop_or_deadline_interrupts_reused_socket_without_another_post(self):
        for reason in ("stop", "deadline"):
            with self.subTest(reason=reason), patch.object(planners, "time") as clock:
                clock.monotonic.return_value = 100
                client, sock = self.start()
                self.cancel.deadline = 101
                interrupted = threading.Event()
                sock.shutdown.side_effect = lambda _: interrupted.set()

                def stall(_):
                    if reason == "stop":
                        self.cancel.set()
                    else:
                        clock.monotonic.return_value = 101
                    self.assertTrue(interrupted.wait(2))
                    raise OSError()

                sock.makefile.side_effect = stall
                with self.assertRaisesRegex(RuntimeError, "^Stopped$" if reason == "stop" else "timed out"):
                    client.next(GOAL, "chrome", (), FRAME, self.cancel)
                sock.shutdown.assert_called_once_with(planners.socket.SHUT_RDWR)
                sock.close.assert_called_once()
                self.assertEqual((len(self.sockets), len(self.posts())), (1, 2))


class InterruptTests(unittest.TestCase):
    """Use real scoped watchers, but no sockets, processes or HTTP clients."""

    def setUp(self):
        self.watchers = []
        thread = threading.Thread

        def track(*args, **kwargs):
            watcher = thread(*args, **kwargs)
            self.watchers.append(watcher)
            return watcher

        change = patch.object(threading, "Thread", side_effect=track)
        change.start()
        self.addCleanup(change.stop)

    def tearDown(self):
        self.assertTrue(self.watchers)
        for watcher in self.watchers:
            self.assertFalse(watcher.is_alive())

    def test_stop_interrupts_headers_body_and_rejection_without_reposting(self):
        for stage in ("headers", "body", "rejection"):
            with self.subTest(stage=stage):
                stop = threading.Event()
                conn = connection({}, status=500 if stage == "rejection" else 200)
                sock = conn.sock
                interrupted = threading.Event()
                sock.shutdown.side_effect = lambda _: interrupted.set()

                def block(*args):
                    # http.client may detach the socket before a body read.
                    if stage != "headers":
                        conn.sock = None
                    stop.set()
                    self.assertTrue(interrupted.wait(2), "Stop did not interrupt the read")
                    raise http.client.IncompleteRead(b"private")

                response = conn.getresponse.return_value
                if stage == "headers":
                    conn.getresponse.side_effect = block
                else:
                    response.read.side_effect = block
                with self.assertRaisesRegex(RuntimeError, "^Stopped$"):
                    planners._json(conn, "POST", "/api/chat", {}, cancel=stop)
                sock.shutdown.assert_called_once_with(planners.socket.SHUT_RDWR)
                conn.request.assert_called_once()
                conn.close.assert_called_once()
                if stage != "headers":
                    response.close.assert_called_once()

    def test_absolute_deadline_interrupts_a_stalled_read_without_manual_stop(self):
        stop = threading.Event()
        stop.deadline = 101
        conn = connection({})
        interrupted = threading.Event()
        conn.sock.shutdown.side_effect = lambda _: interrupted.set()
        with patch.object(planners, "time") as clock:
            clock.monotonic.return_value = 100

            def block(n):
                clock.monotonic.return_value = 101
                self.assertTrue(interrupted.wait(2))
                return b'{"late":true}'

            conn.getresponse.return_value.read.side_effect = block
            with self.assertRaisesRegex(planners.PlannerReplyError, "timed out"):
                planners._json(conn, "POST", "/api/chat", {}, cancel=stop)
        self.assertFalse(stop.is_set())
        conn.request.assert_called_once()
        conn.close.assert_called_once()

    def test_success_and_transport_failure_join_without_shutdown_or_retry(self):
        for fail in (False, True):
            conn = connection({})
            if fail:
                conn.getresponse.side_effect = TimeoutError()
                with self.assertRaises(TimeoutError):
                    planners._json(conn, "GET", "/test", cancel=threading.Event())
            else:
                self.assertEqual(planners._json(conn, "GET", "/test", cancel=threading.Event()), {})
            conn.request.assert_called_once()
            conn.close.assert_called_once()
            conn.sock.shutdown.assert_not_called()

    def test_stop_breaks_stalled_cli_write_and_retires_the_exchange(self):
        bridge = planners.CodexBridge.__new__(planners.CodexBridge)
        bridge.closed, bridge.failed = threading.Event(), threading.Event()
        bridge.proc, bridge.folder, bridge.reader = Mock(), Mock(), None
        bridge.folder.name = "/fixture/empty"
        bridge.proc.poll.return_value = None
        bridge.count, bridge._prepared = 0, True
        stopped, aborted = threading.Event(), threading.Event()
        bridge.proc.kill.side_effect = aborted.set

        def block(row):
            stopped.set()
            self.assertTrue(aborted.wait(2))
            raise BrokenPipeError("private")

        bridge.proc.stdin.write.side_effect = block
        planner = planners.planner_for("codex")
        planner._codex = bridge
        with patch.object(planners, "CodexBridge", side_effect=AssertionError("replayed turn")), \
                self.assertRaisesRegex(RuntimeError, "^Stopped$"):
            planner.next(GOAL, "", (), FRAME, stopped)
        bridge.proc.stdin.write.assert_called_once()
        bridge.proc.kill.assert_called_once()
        self.assertTrue(bridge.closed.is_set())
        self.assertIsNone(planner._codex)


class EngineProviderTests(OfflineCase):
    def test_wayland_rejects_missing_or_remote_ollama_before_window_picker(self):
        desktop = Mock()
        desktop.launch_only.return_value = True
        planner = planners.planner_for("ollama", "fixture")
        task = Engine(desktop, visual=True, guide=True, planner=planner)
        for models in ([], [{"name": "fixture", "remote_host": "remote"}],
                       [{"name": "fixture", "remote_model": "other"}]):
            with self.subTest(models=models), \
                    patch("cloudy_portable.engine.portal_frame", return_value=FRAME) as portal:
                tags = connection({"models": models})
                self.http.reset_mock()
                self.http.side_effect = [tags]
                result = task.run(GOAL, self.cancel)
                portal.assert_not_called()
                self.assertEqual((result.outcome, result.calls, result.captures, result.actions),
                                 ("failed", 0, 0, 0))
                self.assertIn("Find models", result.text)
                self.http.assert_called_once_with("127.0.0.1", 11434, timeout=2)
                tags.request.assert_called_once_with("GET", "/api/tags", None, {"Content-Type": "application/json"})
        self.https.assert_not_called()

    def test_wayland_checks_ollama_once_before_capture_and_again_on_a_new_run(self):
        desktop = Mock()
        desktop.launch_only.return_value = True
        tags = connection({"models": [{"name": "fixture"}]})
        chat = connection({"done": True, "message": {"content": REPLY}})
        removed = connection({"models": []})
        self.http.side_effect = [tags, chat, removed]
        task = Engine(desktop, visual=True, guide=True, planner=planners.planner_for("ollama", "fixture"))

        def capture(cancel):
            tags.close.assert_called_once()
            chat.request.assert_not_called()
            return FRAME

        with patch("cloudy_portable.engine.portal_frame", side_effect=capture) as portal:
            first = task.run(GOAL, self.cancel)
            self.assertEqual((first.outcome, first.calls, first.captures), ("answer", 1, 1))
            self.assertEqual(chat.request.call_args.args[:2], ("POST", "/api/chat"))
            second = task.run(GOAL, self.cancel)
            self.assertEqual((second.outcome, second.calls, second.captures), ("failed", 0, 0))
            portal.assert_called_once()
        self.assertEqual(self.http.call_count, 3)
        self.https.assert_not_called()

    def test_engine_budget_stops_expired_discovery_and_preserves_manual_stop(self):
        from cloudy_portable import engine
        clock = self.replace(planners, "time")
        self.replace(engine, "time", new=clock)
        desktop = Mock()
        desktop.launch_only.return_value = False
        desktop.active.return_value = "editor"
        desktop.identity.return_value = ("editor", 12, 13)
        for manual in (False, True):
            with self.subTest(manual=manual):
                clock.monotonic.return_value = 10
                stop = threading.Event()

                def expire():
                    clock.monotonic.return_value = 11
                    if manual:
                        stop.set()

                tags = connection({"models": [{"name": "fixture"}]})
                tags.close.side_effect = expire
                self.http.reset_mock()
                self.http.side_effect = [tags]
                planner = planners.planner_for("ollama", "fixture")
                result = Engine(desktop, planner=planner, seconds=1).run(GOAL, stop)
                self.assertEqual(result.outcome, "stopped" if manual else "timeout")
                self.assertEqual((result.calls, result.captures, result.actions), (0, 0, 0))
                self.http.assert_called_once_with("127.0.0.1", 11434, timeout=1)
                tags.request.assert_called_once_with("GET", "/api/tags", None, {"Content-Type": "application/json"})

    def test_only_explicit_blank_content_can_request_a_fresh_look(self):
        with self.assertRaises(planners.EmptyPlan):
            planners._chat_text({"content": "  "})
        for data in [{}, {"content": None}, {"content": "", "refusal": "blocked"},
                     {"content": "", "tool_calls": [{}]}]:
            with self.assertRaises(planners.PlannerReplyError) as caught:
                planners._chat_text(data)
            self.assertNotIsInstance(caught.exception, planners.EmptyPlan)

    def test_empty_reply_stops_after_one_frame_without_a_second_step(self):
        desktop = Mock()
        desktop.active.return_value = "chrome"
        desktop.identity.return_value = (10, 11)
        desktop.bounds.return_value = (0, 0, 320, 200)
        self.env["OPENROUTER_API_KEY"] = "fixture"
        for provider, payload in (
                ("openai", {"status": "completed", "output": [{"type": "reasoning"}]}),
                ("openrouter", {"choices": [{"finish_reason": "stop", "message": {"content": " "}}]}),
                ("ollama", {"done": True, "message": {"content": ""}})):
            with self.subTest(provider=provider):
                conn = connection(payload)
                if provider == "ollama":
                    self.http.side_effect = [connection({"models": [{"name": "fixture"}]}), conn]
                else:
                    self.https.side_effect = [conn]
                grab = Mock(return_value=FRAME)
                client = planners.planner_for(provider, "fixture")
                task = Engine(desktop, visual=True, grab=grab, planner=client, settle=0)
                result = task.run(GOAL, self.cancel)
                self.assertEqual((result.outcome, result.actions, result.calls, result.captures),
                                 ("failed", 0, 1, 1))
                grab.assert_called_once()
                conn.request.assert_called_once()
                self.assertEqual(client.retry_count, 0)

    def test_corrected_local_reply_yields_one_action_and_one_new_observation(self):
        desktop = Mock()
        desktop.active.return_value = "chrome"
        desktop.identity.return_value = (10, 11)
        desktop.bounds.return_value = (0, 0, 320, 200)
        tags = connection({"models": [{"name": "fixture"}]})
        rejected = connection({"error": "tool call parsing failed"}, status=500)
        click = connection({"done": True, "message": {"content": '{"action":"click","x":500,"y":500}'}})
        done = connection({"done": True, "message": {"content": REPLY}})
        self.http.side_effect = [tags, rejected, tags, click, tags, done]
        planner = planners.planner_for("ollama", "fixture")
        task = Engine(desktop, visual=True, grab=Mock(side_effect=[FRAME, b"next"]), planner=planner, settle=0)
        result = task.run("Choose the middle option in the displayed list.", self.cancel)
        self.assertEqual((result.outcome, result.actions, result.captures), ("answer", 1, 2))
        self.assertEqual(planner.retry_count, 1)
        desktop.click.assert_called_once_with(160, 100, expected="chrome")
        self.assertEqual(tags.request.call_count, 3)
        self.https.assert_not_called()

    def test_configured_provider_never_sees_a_local_request(self):
        desktop = Mock()
        desktop.active.return_value = "chrome"
        desktop.launch_only.return_value = False
        grab = Mock(side_effect=AssertionError("Local commands must not capture"))
        for name in ("ollama", "openai", "codex", "openrouter"):
            with self.subTest(name=name):
                desktop.reset_mock()
                client = planners.planner_for(name, "fixture")
                task = Engine(desktop, visual=True, grab=grab, planner=client, settle=0)
                result = task.run("open a new tab", self.cancel)
                self.assertEqual((result.outcome, result.actions, result.calls, result.captures),
                                 ("sent", 1, 0, 0))
                desktop.shortcut.assert_called_once_with("new_tab", expected="chrome")
                client.close()
        self.http.assert_not_called()
        self.https.assert_not_called()
        self.which.assert_not_called()
        self.process.assert_not_called()

    def test_cancel_while_http_reply_is_in_flight_discards_the_click(self):
        response = connection({})
        click = '{"action":"click","x":10,"y":20}'

        def finish_read(limit):
            self.cancel.set()
            return json.dumps({"status": "completed", "output": [
                {"type": "message", "content": [{"type": "output_text", "text": click}]}
            ]}).encode()

        response.getresponse.return_value.read.side_effect = finish_read
        self.https.return_value = response
        desktop = Mock()
        desktop.launch_only.return_value = False
        desktop.active.return_value = "chrome"
        desktop.identity.return_value = (10, 11)
        desktop.bounds.return_value = (0, 0, 320, 200)
        task = Engine(desktop, visual=True, grab=lambda surface: FRAME,
                      planner=planners.planner_for("openai", "fixture"), settle=0)
        result = task.run(GOAL, self.cancel)
        self.assertEqual((result.outcome, result.actions, result.calls, result.captures),
                         ("stopped", 0, 1, 1))
        desktop.click.assert_not_called()
        response.close.assert_called_once()
        self.https.assert_called_once()


class OpenRouterTests(OfflineCase):
    def test_mandatory_reasoning_corrects_one_rejection_then_remembers_only_this_model(self):
        self.env["OPENROUTER_API_KEY"] = "router-fixture"
        planner = planners.planner_for("openrouter", "vendor/first")
        refusal = connection({"error": {"message": "Reasoning is mandatory for this model"}}, status=400)
        ok = {"choices": [{"finish_reason": "stop", "message": {"content": REPLY}}]}
        requests = [refusal, connection(ok), connection(ok), connection(ok)]
        self.https.side_effect = requests
        for image in (FRAME, None):
            self.assertEqual(planner.next(GOAL, "chrome", HISTORY, image, self.cancel), REPLY)
        self.assertEqual(planner.retry_count, 1)
        planner.prepare(self.cancel)
        self.assertEqual(planner.retry_count, 0)
        planner.model = "vendor/second"
        self.assertEqual(planner.next(GOAL, "chrome", (), None, self.cancel), REPLY)
        first, corrected, later, changed = [json.loads(c.request.call_args.args[2]) for c in requests]
        self.assertEqual(first["reasoning"], {"enabled": False})
        self.assertEqual(corrected, dict(first, reasoning={"effort": "low", "exclude": True}))
        self.assertEqual(later["reasoning"], corrected["reasoning"])
        self.assertNotIn(ENCODED, str(later))
        self.assertEqual(changed["reasoning"], first["reasoning"])
        self.assertEqual(self.https.call_args_list, [call("openrouter.ai", timeout=30)] * 4)
        for conn in requests:
            self.assertEqual(conn.request.call_args.args[3]["Authorization"], "Bearer router-fixture")
            conn.close.assert_called_once()
        self.http.assert_not_called()

    def test_reasoning_retry_is_bounded_and_cancelable(self):
        self.env["OPENROUTER_API_KEY"] = "fixture"
        payload = {"error": {"message": "Reasoning is mandatory"}}
        for stop in (False, True):
            with self.subTest(stop=stop):
                planner = planners.planner_for("openrouter", "vendor/model")
                first, second = connection(payload, status=400), connection(payload, status=400)
                if stop:
                    first.close.side_effect = self.cancel.set
                self.https.side_effect = [first, second]
                with self.assertRaises(RuntimeError):
                    planner.next(GOAL, "", (), FRAME, self.cancel)
                self.assertEqual(planner.retry_count, int(not stop))
                self.assertEqual(second.request.call_count, int(not stop))
                first.getresponse.return_value.read.assert_called_once_with(8193)

    def test_no_repost_for_unrelated_errors_timeouts_or_ambiguous_replies(self):
        self.env["OPENROUTER_API_KEY"] = "fixture"
        mandatory = {"error": {"message": "Reasoning is mandatory"}}
        for status, payload in ((400, {"error": {"message": "private"}}), (400, b"<html>"),
                                (400, dict(mandatory, choices=[])), (400, json.dumps(mandatory).encode().ljust(8193)),
                                (403, mandatory), (429, mandatory), (503, mandatory), (200, mandatory), (None, {})):
            with self.subTest(status=status):
                conn = connection(payload, status=status)
                if status is None:
                    conn.getresponse.side_effect = TimeoutError("private")
                self.https.return_value = conn
                planner = planners.planner_for("openrouter", "vendor/model")
                with self.assertRaises(planners.PlannerReplyError) as error:
                    planner.next(GOAL, "", (), FRAME, self.cancel)
                self.assertNotIn("private", str(error.exception))
                self.assertEqual(planner.retry_count, 0)
                conn.request.assert_called_once()
                conn.close.assert_called_once()

    def test_catalog_is_public_bounded_and_filters_image_inputs_only_when_requested(self):
        self.env["OPENROUTER_API_KEY"] = "unused"
        visual = {"id": "vendor/vision:free", "architecture": {"input_modalities": ["text", "image"],
                                                              "output_modalities": ["text"]}}
        catalog = {"data": [
            {"id": "vendor/text", "architecture": {"input_modalities": ["text"], "output_modalities": ["text"]}},
            {"id": "vendor/image-only", "architecture": {"input_modalities": ["text"],
                                                    "output_modalities": ["image"]}},
            visual, None, {}, {"id": ""}, {"id": 1}, {"id": "bad id"},
            {"id": "vendor/unknown"}, {"id": "vendor/string", "architecture": {"input_modalities": "image"}},
            visual,
        ]}
        raw = json.dumps(catalog).encode().ljust(5 * 1024 * 1024)
        response = connection(raw)
        self.https.return_value = response
        self.assertEqual(planners.openrouter_models(), ["vendor/text", "vendor/vision:free"])
        self.env.clear()
        self.assertEqual(planners.openrouter_models(visual=True), ["vendor/vision:free"])
        self.assertEqual(self.https.call_args_list, [call("openrouter.ai", timeout=15)] * 2)
        self.assertEqual(response.request.call_args_list,
                         [call("GET", "/api/v1/models", None, {"Content-Type": "application/json"})] * 2)
        self.assertEqual(response.close.call_count, 2)
        self.http.assert_not_called()

    def test_catalog_requires_text_input_and_output_even_with_images(self):
        def model(name, inputs, outputs=("text",)):
            return {"id": name, "architecture": {"input_modalities": inputs, "output_modalities": outputs}}

        both = model("vendor/both", ["image", "text"])
        response = connection({"data": [
            model("vendor/image", ["image"]), both, model("vendor/text", ["text"]), both,
            model("vendor/output", ["text", "image"], ["image"]),
            model("bad id", ["text", "image"]), model("vendor/invalid", "text"),
        ]})
        self.https.return_value = response
        self.assertEqual(planners.openrouter_catalog(),
                         {False: ("vendor/both", "vendor/text"), True: ("vendor/both",)})
        self.https.assert_called_once_with("openrouter.ai", timeout=15)
        response.request.assert_called_once_with("GET", "/api/v1/models", None,
                                                 {"Content-Type": "application/json"})
        response.close.assert_called_once()

    def test_visual_catalog_does_not_combine_modalities_from_separate_entries(self):
        self.https.return_value = connection({"data": [
            {"id": "vendor/split", "architecture": {"input_modalities": inputs, "output_modalities": ["text"]}}
            for inputs in (["text"], ["image", "audio"])
        ]})
        self.assertEqual(planners.openrouter_catalog(), {False: ("vendor/split",), True: ()})

    def test_catalog_limit_and_bad_envelopes(self):
        for payload in (b"{}" + b" " * (planners._CATALOG_LIMIT - 1), {"data": {}}, {"error": "private"},
                        {"data": [], "error": "private"}):
            response = connection(payload)
            self.https.return_value = response
            with self.assertRaises((ValueError, RuntimeError)):
                planners.openrouter_models()
            response.getresponse.return_value.read.assert_called_once_with(planners._CATALOG_LIMIT + 1)
            response.close.assert_called_once()

    def test_credentials_are_never_interchangeable(self):
        for provider, env in (("openrouter", {"OPENAI_API_KEY": "other"}),
                              ("openrouter", {"OPENROUTER_API_KEY": "   "}),
                              ("openai", {"OPENROUTER_API_KEY": "other"})):
            self.env.clear()
            self.env.update(env)
            with self.assertRaises(RuntimeError):
                planners.planner_for(provider, "vendor/model").next(GOAL, "", (), None, self.cancel)
        self.http.assert_not_called()
        self.https.assert_not_called()
        self.process.assert_not_called()

    def test_rejected_key_never_retries_with_openai_or_local_credentials(self):
        self.env["OPENROUTER_API_KEY"] = "rejected"
        response = connection({"error": "private"}, status=401)
        self.https.return_value = response
        with self.assertRaises(RuntimeError) as raised:
            planners.planner_for("openrouter", "vendor/model").next(GOAL, "", (), None, self.cancel)
        self.assertNotIn("rejected", str(raised.exception))
        self.https.assert_called_once_with("openrouter.ai", timeout=30)
        response.request.assert_called_once()
        response.close.assert_called_once()
        self.http.assert_not_called()
        self.process.assert_not_called()

    def test_chat_and_current_image_only_use_the_selected_provider(self):
        self.env["OPENROUTER_API_KEY"] = "router-fixture"
        planner = planners.planner_for("openrouter", "vendor/model")
        for frame in (FRAME, None):
            reply = '{"action":"click","x":25,"y":40}' if frame else REPLY
            response = connection({"choices": [{"finish_reason": "stop",
                                                "message": {"role": "assistant", "content": reply}}]})
            self.https.reset_mock()
            self.https.return_value = response
            result = planner.next(GOAL, "chrome", HISTORY, frame, self.cancel)
            self.assertEqual(decode_action(result, bool(frame)),
                             Action("click", x=25, y=40) if frame else Action("done", "Ready"))
            self.https.assert_called_once_with("openrouter.ai", timeout=30)
            method, path, raw, headers = response.request.call_args.args
            self.assertEqual((method, path), ("POST", "/api/v1/chat/completions"))
            self.assertEqual(headers["Authorization"], "Bearer router-fixture")
            self.assertNotIn(b"router-fixture", raw)
            body = json.loads(raw)
            self.assertEqual(body["model"], "vendor/model")
            self.assertIs(body["stream"], False)
            self.assertEqual(body["response_format"], {"type": "json_object"})
            system, user = body["messages"]
            self.assertEqual(system, {"role": "system", "content": planners.PROMPT})
            self.assertEqual(user["role"], "user")
            if frame:
                text, image = user["content"]
                self.assertEqual(text["type"], "text")
                self.question(text["text"], image=True)
                self.assertEqual(image, {"type": "image_url",
                                         "image_url": {"url": "data:image/jpeg;base64," + ENCODED}})
            else:
                self.question(user["content"])
                self.assertNotIn(ENCODED.encode(), raw)
            response.getresponse.return_value.read.assert_called_once_with(1_048_577)
            response.close.assert_called_once()
        self.http.assert_not_called()

    def test_invalid_completions_never_become_actions(self):
        self.env["OPENROUTER_API_KEY"] = "router-fixture"
        planner = planners.planner_for("openrouter", "vendor/model")
        good = {"finish_reason": "stop", "message": {"content": REPLY}}
        for payload in (
            {"error": "private", "choices": [good]}, {"choices": []}, {"choices": [good, good]},
            {"choices": [dict(good, error={"message": "private"})]},
            *({"choices": [dict(good, finish_reason=reason)]}
              for reason in (None, "length", "content_filter", "tool_calls", "error")),
            *({"choices": [dict(good, message=message)]} for message in (
                None, {"content": []}, {"content": " "}, {"content": REPLY, "refusal": "private"},
                {"content": REPLY, "tool_calls": [{}]}, {"content": REPLY, "role": "user"},
                {"content": REPLY + REPLY}, {"content": '{"action":"click","x":1,"y":2}'},
            )),
        ):
            with self.subTest(payload=payload):
                response = connection(payload)
                self.https.return_value = response
                with self.assertRaises((ValueError, RuntimeError)) as raised:
                    decode_action(planner.next(GOAL, "", (), None, self.cancel), False)
                self.assertNotIn("private", str(raised.exception))
                response.close.assert_called_once()


class ProviderTests(OfflineCase):
    def test_loopback_discovery_filters_cloud_remote_and_malformed_entries(self):
        tags = connection({"models": [
            {"name": "local:7b"}, {"name": "CLOUD:latest"}, {"name": "remote", "remote_host": "host"},
            None, 4, {"name": 7}, {}, {"name": "vision:latest"}, {"name": " "},
            {"name": "alias:latest", "remote_model": "upstream"},
        ]})
        self.http.return_value = tags
        self.assertEqual(planners.installed_models(), ["local:7b", "vision:latest"])
        self.http.assert_called_once_with("127.0.0.1", 11434, timeout=2)
        tags.request.assert_called_once_with("GET", "/api/tags", None, {"Content-Type": "application/json"})
        tags.close.assert_called_once()
        self.https.assert_not_called()

    def test_local_chat_extends_only_with_budget_and_spends_discovery_time(self):
        clock = self.replace(planners, "time")
        for seconds, expected in ((180, 179), (600, 300), (1.5, .5)):
            with self.subTest(seconds=seconds):
                clock.monotonic.return_value = 10
                self.cancel.deadline = 10 + seconds
                tags = connection({"models": [{"name": "local"}]})
                chat = connection({"message": {"content": REPLY}, "done": True})
                tags.close.side_effect = lambda: setattr(clock.monotonic, "return_value", 11)
                self.http.reset_mock()
                self.http.side_effect = [tags, chat]
                result = planners.planner_for("ollama", "local").next(GOAL, "", (), FRAME, self.cancel)
                self.assertEqual(result, REPLY)
                self.assertEqual([c.kwargs["timeout"] for c in self.http.call_args_list],
                                 [min(2, seconds), expected])
                self.assertEqual(chat.timeout, min(2, expected))
                chat.sock.settimeout.assert_called_once_with(expected)

    def test_deadline_after_discovery_prevents_chat_and_after_rejection_prevents_retry(self):
        clock = self.replace(planners, "time")
        self.cancel.deadline = 2
        for stage in ("before", "discovery", "rejection"):
            with self.subTest(stage=stage):
                clock.monotonic.return_value = 2 if stage == "before" else 1
                tags = connection({"models": [{"name": "local"}]})
                chat = connection({"error": "XML syntax error"}, status=500)
                last = tags if stage == "discovery" else chat
                last.close.side_effect = lambda: setattr(clock.monotonic, "return_value", 2)
                self.http.reset_mock()
                self.http.side_effect = [tags, chat]
                planner = planners.planner_for("ollama", "local")
                with self.assertRaisesRegex(planners.PlannerReplyError, "timed out"):
                    planner.next(GOAL, "", (), FRAME, self.cancel)
                self.assertEqual(self.http.call_count, {"before": 0, "discovery": 1, "rejection": 2}[stage])
                self.assertEqual(planner.retry_count, 0)

    def test_hosted_replies_and_corrections_cannot_outlive_budget(self):
        clock = self.replace(planners, "time")
        self.env["OPENROUTER_API_KEY"] = "fixture"
        self.cancel.deadline = 10
        for provider in ("openai", "openrouter"):
            with self.subTest(provider=provider):
                clock.monotonic.return_value = 9.75
                response = connection({"error": {"message": "Reasoning is mandatory"}}, status=400)
                response.getresponse.return_value.close.side_effect = lambda: setattr(clock.monotonic, "return_value", 10)
                self.https.reset_mock()
                self.https.side_effect = [response]
                planner = planners.planner_for(provider, "fixture")
                with self.assertRaisesRegex(planners.PlannerReplyError, "timed out"):
                    planner.next(GOAL, "", (), None, self.cancel)
                self.assertEqual(self.https.call_args.kwargs["timeout"], .25)
                self.https.assert_called_once()
                self.assertEqual(planner.retry_count, 0)

    def test_stop_during_connection_wins_over_deadline_and_prevents_post(self):
        clock = self.replace(planners, "time")
        clock.monotonic.return_value = 1
        self.cancel.deadline = 2

        def stop():
            clock.monotonic.return_value = 2
            self.cancel.set()

        conn = self.https.return_value = connection({})
        conn.connect.side_effect = stop
        with self.assertRaisesRegex(RuntimeError, "^Stopped$"):
            planners.planner_for("openai", "fixture").next(GOAL, "", (), FRAME, self.cancel)
        conn.request.assert_not_called()
        conn.close.assert_called_once()

    def test_local_chat_absolute_cap_discards_a_late_valid_reply(self):
        clock = self.replace(planners, "time")
        clock.monotonic.return_value = 10
        self.cancel.deadline = 610
        tags = connection({"models": [{"name": "local"}]})
        chat = connection({"message": {"content": REPLY}, "done": True})
        chat.getresponse.return_value.close.side_effect = lambda: setattr(clock.monotonic, "return_value", 311)
        self.http.side_effect = [tags, chat]
        with self.assertRaisesRegex(planners.PlannerReplyError, "Ollama timed out"):
            planners.planner_for("ollama", "local").next(GOAL, "", (), FRAME, self.cancel)
        chat.request.assert_called_once()
        chat.close.assert_called_once()
        self.assertFalse(self.cancel.is_set())

    def test_local_timeout_has_specific_guidance_and_no_retry(self):
        tags = connection({"models": [{"name": "local"}]})
        chat = connection({})
        chat.getresponse.side_effect = TimeoutError("private")
        self.http.side_effect = [tags, chat]
        with self.assertRaisesRegex(planners.PlannerReplyError, "Ollama timed out") as error:
            planners.planner_for("ollama", "local").next(GOAL, "", (), FRAME, self.cancel)
        self.assertNotIn("private", str(error.exception))
        chat.request.assert_called_once()
        self.assertEqual(self.http.call_count, 2)

    def test_missing_model_never_starts_a_pull_or_sends_the_goal(self):
        tags = connection({"models": [{"name": "other:7b"}]})
        self.http.return_value = tags
        with self.assertRaises(RuntimeError):
            planners.planner_for("ollama", "local:7b").next(GOAL, "chrome", HISTORY, FRAME, self.cancel)
        self.http.assert_called_once()
        tags.request.assert_called_once_with("GET", "/api/tags", None, {"Content-Type": "application/json"})
        self.https.assert_not_called()

    def test_ollama_rechecks_installed_model_and_attaches_only_the_current_frame(self):
        planner = planners.planner_for("ollama", "local:7b")
        for image in (FRAME, None):
            with self.subTest(visual=bool(image)):
                tags = connection({"models": [{"name": "local:7b"}]})
                chat = connection({"done": True, "message": {"content": REPLY}})
                self.http.reset_mock()
                self.http.side_effect = [tags, chat]
                result = planner.next(GOAL, "chrome", HISTORY, image, self.cancel)
                self.assertEqual(decode_action(result, bool(image)), Action("done", "Ready"))
                self.assertEqual(self.http.call_args_list, [call("127.0.0.1", 11434, timeout=2),
                                                            call("127.0.0.1", 11434, timeout=30)])
                method, path, raw, headers = chat.request.call_args.args
                self.assertEqual((method, path), ("POST", "/api/chat"))
                self.assertNotIn("Authorization", headers)
                body = json.loads(raw)
                self.assertEqual((body["model"], body["format"], body["stream"]), ("local:7b", "json", False))
                self.assertEqual(body["options"]["temperature"], 0)
                self.assertIs(body["think"], False)
                self.assertEqual(body["keep_alive"], "5m")
                system, user = body["messages"]
                self.assertEqual(system, {"role": "system", "content": planners.PROMPT})
                self.assertEqual(user["role"], "user")
                self.question(user["content"], image=bool(image))
                if image:
                    self.assertEqual(user["images"], [ENCODED])
                else:
                    self.assertNotIn("images", user)
                tags.close.assert_called_once()
                chat.close.assert_called_once()
        self.https.assert_not_called()

    def test_stop_during_ollama_discovery_never_sends_prompt_or_frame(self):
        tags = connection({"models": [{"name": "local"}]})
        tags.close.side_effect = self.cancel.set
        self.http.side_effect = [tags]
        with self.assertRaisesRegex(RuntimeError, "Stopped"):
            planners.planner_for("ollama", "local").next(GOAL, "", (), FRAME, self.cancel)
        self.http.assert_called_once()
        tags.request.assert_called_once_with("GET", "/api/tags", None, {"Content-Type": "application/json"})

    def test_ollama_parser_rejection_rechecks_locality_then_corrects_only_the_format(self):
        for status, reason in ((500, "XML syntax error on line 3"), (200, "Qwen tool call parsing failed")):
            with self.subTest(status=status):
                tags = connection({"models": [{"name": "local"}]})
                first = connection({"error": reason}, status=status)
                second = connection({"done": True, "done_reason": "stop", "message": {"content": REPLY}})
                self.http.side_effect = [tags, first, tags, second]
                planner = planners.planner_for("ollama", "local")
                self.assertEqual(planner.next(GOAL, "chrome", HISTORY, FRAME, self.cancel), REPLY)
                self.assertEqual((planner.retry_count, tags.request.call_count), (1, 2))
                sent, retried = [json.loads(c.request.call_args.args[2]) for c in (first, second)]
                self.assertIn("XML", retried["messages"][0]["content"])
                retried["messages"][0] = sent["messages"][0]
                self.assertEqual(sent, retried)
                self.assertEqual(sent["messages"][1]["images"], [ENCODED])
                for conn in (first, second):
                    conn.request.assert_called_once()
                    self.assertNotIn("Authorization", conn.request.call_args.args[3])
                    conn.close.assert_called_once()
                self.https.assert_not_called()

    def test_ollama_retry_stops_on_second_failure_removed_model_or_cancel(self):
        for case in ("twice", "removed", "stop"):
            with self.subTest(case=case):
                tags = connection({"models": [{"name": "local"}]})
                error = connection({"error": "tool call parsing failed: private"}, status=500)
                again = connection({"models": []}) if case == "removed" else tags
                if case == "stop":
                    error.close.side_effect = self.cancel.set
                self.http.reset_mock()
                self.http.side_effect = [tags, error, again, error]
                planner = planners.planner_for("ollama", "local")
                with self.assertRaises(RuntimeError) as raised:
                    planner.next(GOAL, "", (), FRAME, self.cancel)
                self.assertNotIn("private", str(raised.exception))
                self.assertEqual(self.http.call_count, {"twice": 4, "removed": 3, "stop": 2}[case])
                self.assertEqual(planner.retry_count, int(case == "twice"))

    def test_ollama_never_accepts_or_retries_a_conflicting_or_truncated_result(self):
        good = {"done": True, "message": {"role": "assistant", "content": REPLY}}
        for payload in (dict(good, error="XML syntax error"), dict(good, done_reason="length"),
                        dict(good, done_reason="load"), {"error": "unknown failure"},
                        *(dict(good, message=msg) for msg in (
                            {"content": "  "}, {"content": REPLY, "role": "user"},
                            {"tool_calls": [{}], "content": REPLY}, {"content": REPLY, "refusal": "private"}))):
            with self.subTest(payload=payload):
                chat = connection(payload)
                self.http.side_effect = [connection({"models": [{"name": "local"}]}), chat]
                with self.assertRaises(planners.PlannerReplyError):
                    planners.planner_for("ollama", "local").next(GOAL, "", (), FRAME, self.cancel)
                chat.close.assert_called_once()

    def test_openai_rejects_mixed_refusal_incomplete_and_spliced_output(self):
        part = {"type": "output_text", "text": REPLY}
        message = {"type": "message", "content": [part]}
        good = {"status": "completed", "output": [message]}
        for payload in (dict(good, error={"message": "private"}), dict(good, incomplete_details={}),
                        dict(good, output=[{"type": "reasoning"}]),
                        dict(good, output=[{"type": "function_call"}, message]),
                        dict(good, output=[dict(message, content=[dict(part, text=REPLY[:10])]),
                                           dict(message, content=[dict(part, text=REPLY[10:])])]),
                        *(dict(good, output=[msg]) for msg in (
                            dict(message, status="incomplete"), dict(message, role="user"),
                            dict(message, phase="commentary"), dict(message, content=[dict(part, text=" ")]),
                            dict(message, content=[part, {"type": "refusal", "refusal": "private"}])))):
            with self.subTest(payload=payload):
                conn = connection(payload)
                self.https.return_value = conn
                with self.assertRaises(planners.PlannerReplyError) as raised:
                    planners.planner_for("openai", "fixture").next(GOAL, "", (), None, self.cancel)
                self.assertNotIn("private", str(raised.exception))
                conn.request.assert_called_once()

    def test_openai_text_and_image_requests_and_output_parts(self):
        planner = planners.planner_for("openai", "fixture-model")
        for image in (FRAME, None):
            with self.subTest(visual=bool(image)):
                response = connection({"status": "completed", "output": [
                    {"type": "reasoning", "content": []},
                    {"type": "message", "content": [{"type": "output_text", "text": REPLY[:10]},
                                                    {"type": "output_text", "text": REPLY[10:]}]},
                ]})
                self.https.reset_mock()
                self.https.return_value = response
                self.assertEqual(planner.next(GOAL, "", HISTORY, image, self.cancel), REPLY)
                self.https.assert_called_once_with("api.openai.com", timeout=30)
                method, path, raw, headers = response.request.call_args.args
                self.assertEqual((method, path), ("POST", "/v1/responses"))
                self.assertEqual(headers["Authorization"], "Bearer fixture-only")
                self.assertNotIn(b"fixture-only", raw)
                body = json.loads(raw)
                self.assertEqual(body["model"], "fixture-model")
                self.assertIs(body["store"], False)
                self.assertEqual(body["instructions"], planners.PROMPT)
                self.assertEqual(body["text"], {"format": {"type": "json_object"}})
                user, = body["input"]
                self.assertEqual(user["role"], "user")
                first, *attachments = user["content"]
                self.assertEqual(first["type"], "input_text")
                self.question(first["text"], image=bool(image), app="unknown")
                self.assertEqual(attachments, [{"type": "input_image",
                                                "image_url": "data:image/jpeg;base64," + ENCODED}] if image else [])
                response.close.assert_called_once()
        self.http.assert_not_called()

    def test_incomplete_malformed_and_empty_results_cannot_become_actions(self):
        for provider, payload in (
            ("ollama", {"done": 1, "message": {"content": REPLY}}),
            ("ollama", {"done": True}), ("ollama", {"done": True, "message": {"content": None}}),
            ("openai", {"status": "incomplete", "output": []}), ("openai", {"status": "completed"}),
            ("openai", {"status": "completed", "output": [{"type": "message", "content": None}]}),
            ("openai", {"status": "completed", "output": [{"type": "reasoning"}]}),
            ("openai", {"status": "completed", "output": [{"type": "message", "content": [
                {"type": "output_text", "text": REPLY}, {"type": "output_text", "text": REPLY}]}]}),
        ):
            with self.subTest(provider=provider, payload=payload):
                response = connection(payload)
                if provider == "ollama":
                    self.http.side_effect = [connection({"models": [{"name": "local"}]}), response]
                else:
                    self.https.return_value = response
                planner = planners.planner_for(provider, "local")
                with self.assertRaises((ValueError, RuntimeError)):
                    decode_action(planner.next(GOAL, "", (), None, self.cancel), False)
                response.close.assert_called_once()

    def test_codex_is_lazy_reuses_the_bridge_and_closes_once(self):
        factory = self.replace(planners, "CodexBridge")
        factory.return_value.propose.return_value = REPLY
        client = planners.planner_for("codex")
        factory.assert_not_called()
        for image in (None, FRAME):
            self.assertEqual(client.next(GOAL, "chrome", HISTORY, image, self.cancel), REPLY)
            model, question, data, event = factory.return_value.propose.call_args.args
            self.assertEqual(model, "")
            self.assertIs(event, self.cancel)
            self.assertEqual(data, ENCODED if image else None)
            self.question(question, image=bool(image))
        factory.assert_called_once_with()
        client.close()
        client.close()
        factory.return_value.close.assert_called_once()
        self.http.assert_not_called()
        self.https.assert_not_called()


def started(thread="t"):
    return {"thread": {"id": thread, "ephemeral": True}, "modelProvider": "openai",
            "approvalPolicy": "never", "sandbox": {"type": "readOnly", "networkAccess": False}}


def start_events(thread="t", turn="u", *, first=True):
    offset = 2 if first else 5
    initialize = [{"id": 1, "result": {}}] if first else []
    return initialize + [
        {"id": offset, "result": {"account": {"type": "chatgpt"}}},
        {"id": offset + 1, "result": started(thread)},
        {"id": offset + 2, "result": {"turn": {"id": turn}}},
    ]


def item(kind="agentMessage", *, text=REPLY, phase="final_answer", thread="t", turn="u"):
    return {"method": "item/completed", "params": {
        "threadId": thread, "turnId": turn, "item": {"type": kind, "text": text, "phase": phase}}}


def completed(status="completed", *, thread="t", turn="u"):
    return {"method": "turn/completed", "params": {
        "threadId": thread, "turn": {"id": turn, "status": status}}}


class CodexBridgeTests(OfflineCase):
    def setUp(self):
        super().setUp()
        self.replace(planners, "command_path", return_value="/fixture/bin/codex")
        self.bridge = planners.CodexBridge()
        self.proc = self.process.return_value

    def feed(self, *messages):
        # These exchanges model a live CLI. EOF is terminal and is covered
        # separately by the reader and replacement tests.
        for message in messages:
            self.bridge.events.put_nowait(message)

    def sent(self):
        return [json.loads(c.args[0]) for c in self.proc.stdin.write.call_args_list]

    def test_fast_notifications_before_turn_ack_require_matching_ids_and_a_complete_reply(self):
        *before, ack = start_events()
        self.feed(*before, item(turn="old"), item(thread="other"), item(), completed(), ack)
        self.assertEqual(self.bridge.propose("", GOAL, None, self.cancel), REPLY)
        self.assertEqual([f["method"] for f in self.sent()].count("turn/start"), 1)

    def test_codex_internal_retry_discards_failed_attempt_without_resending_the_turn(self):
        retry = {"method": "error", "params": {"threadId": "t", "turnId": "u",
                 "willRetry": True, "error": {"message": "private"}}}
        stale = item(text='{"action":"key","value":"new_tab"}')
        self.feed(*start_events(), stale, retry, item(), completed(),
                  *start_events(first=False), stale, retry, completed())
        self.assertEqual(self.bridge.propose("", GOAL, ENCODED, self.cancel), REPLY)
        with self.assertRaisesRegex(planners.PlannerReplyError, "no text"):
            self.bridge.propose("", GOAL, None, self.cancel)
        self.assertEqual([f["method"] for f in self.sent()].count("turn/start"), 2)

    def test_terminal_codex_errors_beat_queued_success_and_hide_provider_text(self):
        detail = {"message": 'private {"error":{"code":"model_not_found"}}'}
        failed = completed("failed")
        failed["params"]["turn"]["error"] = detail
        for event in ({"method": "error", "params": {"threadId": "t", "turnId": "u", "willRetry": False,
                                                    "error": detail}}, failed):
            with self.subTest(event=event):
                self.proc.reset_mock()
                self.bridge = planners.CodexBridge()
                self.feed(*start_events(), item(), event, completed())
                with self.assertRaisesRegex(planners.PlannerReplyError, "model blank") as raised:
                    self.bridge.propose("fixture", GOAL, None, self.cancel)
                self.assertNotIn("private", str(raised.exception))
                self.assertEqual([f["method"] for f in self.sent()].count("turn/start"), 1)

    def test_unexpected_selected_model_stops_before_sharing_input(self):
        events = start_events()
        events[2]["result"]["model"] = "replacement"
        self.feed(*events, item(), completed())
        with self.assertRaisesRegex(planners.PlannerReplyError, "model blank"):
            self.bridge.propose("selected", GOAL, ENCODED, self.cancel)
        self.assertNotIn("turn/start", [f["method"] for f in self.sent()])
        self.assertNotIn(ENCODED, str(self.sent()))

    def test_failed_warm_account_restarts_only_on_next_request(self):
        client = planners.planner_for("codex")
        client._codex = self.bridge
        self.feed(*start_events(), item(), completed(), {"id": 5, "result": {"account": None}})
        client.prepare(self.cancel)
        self.assertEqual(client.next(GOAL, "", (), None, self.cancel), REPLY)
        with self.assertRaisesRegex(planners.PlannerReplyError, "codex login"):
            client.next(GOAL, "", (), FRAME, self.cancel)
        self.proc.terminate.assert_called_once()
        self.assertEqual([f["method"] for f in self.sent()].count("turn/start"), 1)
        self.assertNotIn(ENCODED, str(self.sent()))
        self.process.assert_called_once()
        self.bridge = planners.CodexBridge()
        self.feed(*start_events(), item(), completed())
        factory = self.replace(planners, "CodexBridge", return_value=self.bridge)
        client.prepare(self.cancel)
        self.assertEqual(client.next(GOAL, "", (), None, self.cancel), REPLY)
        factory.assert_called_once()
        self.assertEqual([f["method"] for f in self.sent()].count("initialize"), 2)
        self.http.assert_not_called()
        self.https.assert_not_called()

    def test_exited_prepared_cli_is_replaced_before_input_and_rechecks_account(self):
        client = planners.planner_for("codex")
        client._codex = self.bridge
        self.feed(*start_events()[:2])
        client.prepare(self.cancel)
        old = self.proc
        old.poll.return_value = 1
        self.proc = self.process.return_value = Mock()
        self.bridge = planners.CodexBridge()
        self.feed(*start_events(), item(), completed())
        self.replace(planners, "CodexBridge", return_value=self.bridge)
        self.assertEqual(client.next(GOAL, "", (), FRAME, self.cancel), REPLY)
        old.terminate.assert_called_once()
        self.assertEqual(old.stdin.write.call_count, 3)
        self.assertEqual([f["method"] for f in self.sent()],
                         ["initialize", "initialized", "account/read", "thread/start", "turn/start"])

    def test_dead_reader_with_live_process_is_replaced_before_new_input(self):
        client = planners.planner_for("codex")
        old = client._codex = self.bridge
        self.thread.side_effect = lambda **kwargs: Mock()  # distinct watchers and replacement reader
        self.feed(*start_events()[:2])
        client.prepare(self.cancel)
        old.proc.poll.return_value = None
        old.proc.stdout.readline.side_effect = [b'{"method":"notice"}\n', b""]
        old._reader()
        self.assertTrue(old.failed.is_set())
        self.assertEqual(old.events.get_nowait(), {"method": "notice"})
        self.proc = self.process.return_value = Mock()
        self.bridge = planners.CodexBridge()
        self.feed(*start_events(), item(), completed())
        factory = self.replace(planners, "CodexBridge", return_value=self.bridge)
        self.assertEqual(client.next(GOAL, "", (), FRAME, self.cancel), REPLY)
        factory.assert_called_once()
        old.proc.terminate.assert_called_once()
        old.reader.join.assert_called_once()
        self.assertEqual(old.proc.stdin.write.call_count, 3)
        self.assertEqual([f["method"] for f in self.sent()],
                         ["initialize", "initialized", "account/read", "thread/start", "turn/start"])

    def test_reader_failure_mid_exchange_never_replays_the_turn(self):
        client = planners.planner_for("codex")
        client._codex = self.bridge
        self.feed(*start_events())

        def lose_reader():
            if self.sent()[-1]["method"] == "turn/start":
                self.bridge.failed.set()

        self.proc.stdin.flush.side_effect = lose_reader
        factory = self.replace(planners, "CodexBridge", side_effect=AssertionError("replayed turn"))
        with self.assertRaisesRegex(planners.PlannerReplyError, "closed"):
            client.next(GOAL, "", (), FRAME, self.cancel)
        self.assertEqual([f["method"] for f in self.sent()].count("turn/start"), 1)
        factory.assert_not_called()
        self.assertIsNone(client._codex)
        self.proc.terminate.assert_called_once()

    def test_cli_preparation_and_turn_use_remaining_task_time(self):
        clock = self.replace(planners, "time")
        clock.monotonic.return_value = 10
        self.cancel.deadline = 12
        self.feed(*start_events(), item(), completed())
        self.bridge.prepare(self.cancel)
        self.assertEqual(self.bridge.deadline, 12)
        clock.monotonic.return_value = 11.75
        self.assertEqual(self.bridge.propose("", GOAL, None, self.cancel), REPLY)
        self.assertEqual(self.bridge.deadline, 12)
        clock.monotonic.return_value = 12
        with self.assertRaisesRegex(planners.PlannerReplyError, "timed out"):
            self.bridge.propose("", GOAL, None, self.cancel)
        self.assertEqual([f["method"] for f in self.sent()].count("turn/start"), 1)

    def test_stop_as_final_event_arrives_retires_bridge_without_returning_a_reply(self):
        client = planners.planner_for("codex")
        client._codex = self.bridge
        events = iter([*start_events(), item(), completed()])

        def read(timeout):
            event = next(events)
            if event.get("method") == "turn/completed":
                self.cancel.set()
            return event

        self.replace(self.bridge.events, "get", side_effect=read)
        with self.assertRaisesRegex(RuntimeError, "Stopped"):
            client.next(GOAL, "", (), None, self.cancel)
        self.assertTrue(self.bridge.closed.is_set())
        self.proc.terminate.assert_called_once()
        self.assertEqual([f["method"] for f in self.sent()].count("turn/start"), 1)

    def test_prepare_reuses_handshake_and_first_account_read_only(self):
        factory = self.replace(planners, "CodexBridge", return_value=self.bridge)
        client = planners.planner_for("codex")
        self.feed(*start_events(), item(), completed(), *start_events("t2", "u2", first=False),
                  item(thread="t2", turn="u2"), completed(thread="t2", turn="u2"))
        client.prepare(self.cancel)
        client.prepare(self.cancel)
        self.assertEqual([f["method"] for f in self.sent()], ["initialize", "initialized", "account/read"])
        self.assertEqual(self.sent()[-1]["params"], {"refreshToken": False})
        self.assertNotIn(ENCODED, str(self.sent()))
        self.assertNotIn(planners.PROMPT, str(self.sent()))
        for image in (FRAME, None):
            self.assertEqual(client.next(GOAL, "chrome", HISTORY, image, self.cancel), REPLY)
        self.assertEqual([f["method"] for f in self.sent()], [
            "initialize", "initialized", "account/read", "thread/start", "turn/start",
            "account/read", "thread/start", "turn/start"])
        factory.assert_called_once_with()
        self.process.assert_called_once()
        self.http.assert_not_called()
        self.https.assert_not_called()
        client.close()
        self.proc.terminate.assert_called_once()

    def test_prepare_rejects_signed_out_account_before_starting_a_turn(self):
        self.replace(planners, "CodexBridge", return_value=self.bridge)
        client = planners.planner_for("codex")
        self.feed({"id": 1, "result": {}}, {"id": 2, "result": {"account": None}})
        with self.assertRaisesRegex(planners.PlannerSetupError, "codex login.*ChatGPT"):
            client.prepare(self.cancel)
        self.assertEqual([f["method"] for f in self.sent()], ["initialize", "initialized", "account/read"])
        client.close()
        self.proc.terminate.assert_called_once()

    def test_prepare_disallows_an_api_key_session_even_with_provider_key_set(self):
        self.replace(planners, "CodexBridge", return_value=self.bridge)
        self.feed({"id": 1, "result": {}}, {"id": 2, "result": {"account": {"type": "apiKey"}}})
        with self.assertRaisesRegex(planners.PlannerSetupError, "ChatGPT"):
            planners.planner_for("codex").prepare(self.cancel)
        self.assertEqual(self.sent()[-1]["method"], "account/read")
        self.https.assert_not_called()
        self.proc.terminate.assert_called_once()

    def test_prepare_does_not_expose_protocol_or_teardown_errors(self):
        self.replace(planners, "CodexBridge", return_value=self.bridge)
        self.feed({"id": 1, "result": {}}, {"id": 2, "error": {"message": "private account"}})
        self.proc.terminate.side_effect = OSError("private process")
        client = planners.planner_for("codex")
        with self.assertRaises(planners.PlannerSetupError) as error:
            client.prepare(self.cancel)
        self.assertIn("Codex CLI unavailable", str(error.exception))
        self.assertNotIn("private", str(error.exception))
        client.close()
        self.proc.terminate.assert_called_once()
        self.proc.stdout.close.assert_called_once()
        self.folder.return_value.cleanup.assert_called_once()

    def test_cancel_during_prepare_retires_bridge_without_starting_a_turn(self):
        self.replace(planners, "CodexBridge", return_value=self.bridge)
        self.proc.stdin.flush.side_effect = self.cancel.set
        self.feed(*start_events())
        with self.assertRaisesRegex(RuntimeError, "Stopped"):
            planners.planner_for("codex").prepare(self.cancel)
        self.assertEqual([f["method"] for f in self.sent()], ["initialize"])
        self.proc.terminate.assert_called_once()

    def test_prepare_timeout_does_not_wait_for_a_model_turn(self):
        self.replace(planners, "CodexBridge", return_value=self.bridge)
        clock = self.replace(planners, "time")
        clock.monotonic.return_value = 0
        self.proc.stdin.flush.side_effect = lambda: setattr(clock.monotonic, "return_value", 9)
        with self.assertRaisesRegex(planners.PlannerSetupError, "Codex CLI unavailable"):
            planners.planner_for("codex").prepare(self.cancel)
        self.assertEqual([f["method"] for f in self.sent()], ["initialize"])
        self.proc.terminate.assert_called_once()
        self.folder.return_value.cleanup.assert_called_once()

    def test_process_is_isolated_and_never_inherits_provider_credentials(self):
        self.process.assert_called_once()
        args, = self.process.call_args.args
        kwargs = self.process.call_args.kwargs
        self.assertEqual(args[:4], ["/fixture/bin/codex", "app-server", "--listen", "stdio://"])
        self.assertTrue(all(flag == "-c" for flag in args[4::2]))
        for option in ('history.persistence="none"', 'web_search="disabled"', "mcp_servers={}",
                       "project_doc_max_bytes=0", "include_environment_context=false",
                       "features.shell_tool=false", "features.computer_use=false", "features.plugins=false"):
            self.assertIn(option, args[5::2])
        self.assertEqual(kwargs["cwd"], "/fixture/empty")
        self.assertEqual(kwargs["env"], {"HOME": "/fixture/home", "PATH": "/fixture/bin"})
        self.assertFalse(kwargs["shell"])
        self.assertEqual((kwargs["stdin"], kwargs["stdout"], kwargs["stderr"]),
                         (subprocess.PIPE, subprocess.PIPE, subprocess.DEVNULL))
        self.thread.return_value.start.assert_called_once_with()

    def test_one_handshake_but_fresh_ephemeral_thread_and_account_check_per_step(self):
        self.feed(*start_events(), item("userMessage"), item("reasoning"),
                  item(text="ignore", phase="commentary"), item(thread="other"), item(turn="old"),
                  completed(turn="old"), item(), completed(),
                  *start_events("t2", "u2", first=False), item(thread="t2", turn="u2", phase=None),
                  completed(thread="t2", turn="u2"))
        self.assertEqual(self.bridge.propose("fixture", "one", ENCODED, self.cancel), REPLY)
        self.assertEqual(self.bridge.propose("", "two", None, self.cancel), REPLY)
        frames = self.sent()
        self.assertEqual([f["method"] for f in frames], [
            "initialize", "initialized", "account/read", "thread/start", "turn/start",
            "account/read", "thread/start", "turn/start"])
        self.assertEqual([f.get("id") for f in frames], [1, None, 2, 3, 4, 5, 6, 7])
        self.assertEqual(self.proc.stdin.flush.call_count, len(frames))
        for index in (2, 5):
            self.assertEqual(frames[index]["params"], {"refreshToken": False})
            params = frames[index + 1]["params"]
            self.assertIs(params["ephemeral"], True)
            self.assertEqual(params["sandbox"], "read-only")
            self.assertEqual(params["approvalPolicy"], "never")
            self.assertEqual(params["modelProvider"], "openai")
            self.assertEqual(params["baseInstructions"], planners.PROMPT)
            self.assertEqual((params["dynamicTools"], params["environments"]), ([], []))
            turn = frames[index + 2]["params"]
            self.assertEqual(turn["approvalPolicy"], "never")
            self.assertEqual(turn["sandboxPolicy"], {"type": "readOnly", "networkAccess": False})
            self.assertEqual(turn["environments"], [])
        self.assertEqual(frames[3]["params"]["model"], "fixture")
        self.assertNotIn("model", frames[6]["params"])
        self.assertEqual(frames[4]["params"]["threadId"], "t")
        self.assertEqual(frames[4]["params"]["input"], [
            {"type": "text", "text": "one"}, {"type": "image", "url": "data:image/jpeg;base64," + ENCODED}])
        self.assertEqual(frames[7]["params"]["threadId"], "t2")
        self.assertEqual(frames[7]["params"]["input"], [{"type": "text", "text": "two"}])

    def test_wrong_account_or_weakened_thread_settings_stop_before_turn(self):
        for override in (None, {"thread": {"id": "", "ephemeral": True}},
                         {"thread": {"id": "t", "ephemeral": False}},
                         {"modelProvider": "different"}, {"approvalPolicy": "on-request"},
                         {"sandbox": {"type": "workspaceWrite"}},
                         {"sandbox": {"type": "readOnly", "networkAccess": True}}):
            with self.subTest(override=override):
                self.proc.reset_mock()
                self.bridge = planners.CodexBridge()
                events = start_events()[:3]
                if override is None:
                    events[1]["result"]["account"]["type"] = "other"
                else:
                    events[2]["result"].update(override)
                self.feed(*events)
                with self.assertRaises(RuntimeError):
                    self.bridge.propose("", "never send this", ENCODED, self.cancel)
                self.assertNotIn("turn/start", [f["method"] for f in self.sent()])
                self.assertNotIn("never send this", str(self.sent()))
                self.assertNotIn(ENCODED, str(self.sent()))

    def test_completion_requires_exactly_one_final_message_and_no_side_effects(self):
        for events in ((completed(),), (item(), item(), completed()), (item(text=""), completed()),
                       (item(text=" \n"), completed()), (item(text=7), completed()),
                       (dict(item("commandExecution"), method="item/started"), item(), completed()),
                       (item(), completed("failed")), (item("commandExecution"), completed()),
                       ({"method": "account/updated", "params": {"authMode": "other"}},),
                       ({"method": "requestApproval", "id": 45},), ({"error": "private"},),
                       ({"method": "turn/completed", "params": {"threadId": "t"}},), ([],)):
            with self.subTest(events=events):
                self.proc.reset_mock()
                self.bridge = planners.CodexBridge()
                self.feed(*start_events(), *events)
                with self.assertRaises((ValueError, RuntimeError)) as raised:
                    self.bridge.propose("", GOAL, None, self.cancel)
                self.assertNotIn("private", str(raised.exception))
                self.assertEqual([f["method"] for f in self.sent()].count("turn/start"), 1)

    def test_reader_stops_on_invalid_oversize_or_full_queue(self):
        for raw in (b"{", b"x" * 1_048_577, b"{}", b""):
            with self.subTest(size=len(raw)):
                self.bridge = planners.CodexBridge()
                self.bridge.events = queue.Queue(maxsize=1)
                if raw == b"{}":
                    self.bridge.events.put_nowait("already full")
                self.proc.stdout.readline.reset_mock()
                self.proc.stdout.readline.side_effect = [raw]
                self.bridge._reader()
                self.assertTrue(self.bridge.failed.is_set())
                self.proc.stdout.readline.assert_called_once_with(1_048_577)
                self.assertEqual(self.bridge.events.qsize(), int(raw == b"{}"))

    def test_cancellation_and_deadline_win_over_queued_events(self):
        self.bridge.cancel = self.cancel
        self.bridge.events.put_nowait(item())
        self.bridge.deadline = 0
        with self.assertRaises(RuntimeError):
            self.bridge._event()
        self.bridge.deadline = float("inf")
        self.cancel.set()
        with self.assertRaises(RuntimeError):
            self.bridge._event()
        self.assertEqual(self.bridge.events.qsize(), 1)
        self.proc.stdin.write.assert_not_called()

    def test_close_releases_pipes_and_folder_even_if_termination_times_out(self):
        self.proc.wait.side_effect = [subprocess.TimeoutExpired("fixture", 1), 0]
        self.bridge.close()
        self.assertTrue(self.bridge.closed.is_set())
        self.proc.terminate.assert_called_once()
        self.proc.kill.assert_called_once()
        self.assertEqual(self.proc.wait.call_args_list, [call(timeout=1), call(timeout=2)])
        self.proc.stdin.close.assert_called_once()
        self.proc.stdout.close.assert_called_once()
        self.folder.return_value.cleanup.assert_called_once()

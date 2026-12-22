"""Fake window tree and message queue. Native checks require an explicit opt-in."""

from concurrent.futures import ThreadPoolExecutor
from contextlib import contextmanager, nullcontext
import ctypes as C
import multiprocessing
import os
from pathlib import Path
import sys
import threading
import time
import unittest
from unittest.mock import Mock, patch

sys.path.insert(0, str(Path(__file__).resolve().parents[1]))
try:
    from cloudy_portable import engine, gui
    from cloudy_portable import windows_background as bg
finally:
    sys.path.pop(0)


def units(text):
    return len(text.encode("utf-16-le")) // 2


class Background(unittest.TestCase):
    def setUp(self):
        self.editor = editor = object.__new__(bg._Editor)
        self.api = api = editor.api = Mock()
        self.window, self.edit = 10, 11
        self.classes = {10: "Notepad", 11: "Edit", 12: "msctls_statusbar32"}
        self.children = [11, 12]
        self.caption = "Example - Notepad"
        self.contents = "existing"
        self.limit, self.password, self.selection = 32767, 0, None
        self.writes, self.messages = [], []
        self.foreground = 20
        api.operation.side_effect = nullcontext
        api._identify.return_value = (44, "notes")
        api._owner.return_value = (22, 44)
        api.visible.return_value = api.enabled.return_value = True
        api.minimized.return_value = False
        api.root.side_effect = lambda hwnd, kind: 10 if hwnd in self.children else hwnd
        api.foreground.side_effect = lambda: self.foreground
        api.frame.return_value = 0
        api.child.side_effect = self.child
        editor.windows = Mock(return_value=[10])
        editor._class = lambda h: self.classes[h].casefold()
        editor._process = Mock(return_value=55)
        editor.owner = Mock(return_value=0)
        editor.popup = lambda hwnd: hwnd
        editor.monitor = editor.unicode = Mock(return_value=True)
        editor.affinity = Mock(return_value=True)
        editor.style = Mock(side_effect=lambda hwnd, index: 0x50000004 if hwnd == 11 else 0)
        editor.title = Mock(side_effect=self.title)
        editor.send = Mock(side_effect=self.send)
        for p in (patch.object(bg, "_Editor", return_value=editor), patch.object(bg, "_issued", {})):
            p.start()
            self.addCleanup(p.stop)

    def child(self, parent, last, *unused):
        if parent != self.window:
            return None
        idx = self.children.index(last) + 1 if last else 0
        return self.children[idx] if idx < len(self.children) else None

    def title(self, hwnd, buf, size):
        buf.value = self.caption
        return len(self.caption)

    def send(self, hwnd, msg, param, ptr, flags, ms, result):
        self.assertEqual(hwnd, self.edit)
        self.assertTrue(0 < ms <= 500)
        self.messages.append(msg)
        length = units(self.contents)
        if msg == 0x00C2:
            self.assertEqual(param, 1)
            value = C.wstring_at(ptr)
            self.writes.append(value)
            self.contents += value
            if not self.caption.startswith("*"):
                self.caption = "*" + self.caption
            result._obj.value = 0  # EM_REPLACESEL has no result.
        else:
            self.assertEqual((param, ptr), (0, 0))
            result._obj.value = {
                0x000E: length, 0x00D2: self.password, 0x00D5: self.limit,
                0x00B0: length * 65537 if self.selection is None else self.selection,
            }[msg]
        return 1

    def pick(self):
        [(token, label)] = bg.targets()
        self.assertIn(self.caption, label)
        self.assertNotIn(self.caption, repr(token))
        self.assertNotIn(self.caption, repr(bg._issued))
        return token

    def test_append_preserves_prefix_order_unicode_and_picker_identity(self):
        token = self.pick()
        self.assertEqual(bg.process_key(token), 44)
        self.assertIs(self.pick(), token)
        self.assertIsNone(bg.append(token, "  α🙂 "))
        self.assertIs(self.pick(), token)
        bg.append(token, "next")
        self.assertEqual(self.contents, "existing  α🙂 next")
        self.assertEqual(self.writes, ["  α🙂 ", "next"])
        self.assertNotIn(0x000D, self.messages)  # No WM_GETTEXT on the document.
        self.assertNotIn(0x000C, self.messages)  # No WM_SETTEXT.
        self.assertNotIn(0x00B1, self.messages)  # No EM_SETSEL.

    def test_process_key_only_accepts_current_picker_objects_without_native_calls(self):
        token = self.pick()
        self.messages.clear()
        with patch.object(bg, "_Editor", side_effect=AssertionError("unexpected native call")):
            for bad in (None, object(), 10, [10], "Example - Notepad"):
                with self.assertRaises(ValueError):
                    bg.process_key(bad)
            self.assertEqual(bg.process_key(token), 44)
            pin = bg._issued[token]
            for pid in (0, -1, True, "44"):
                bg._issued[token] = pin._replace(pid=pid)
                with self.assertRaises(ValueError):
                    bg.process_key(token)
                with self.assertRaises(RuntimeError):
                    bg.append(token, "wrong")
            bg._issued[token] = pin
        self.editor.windows.return_value = []
        self.assertEqual(bg.targets(), [])
        with self.assertRaises(ValueError):
            bg.process_key(token)
        self.assertEqual(self.messages, [])

    def test_stop_during_last_selection_check_prevents_delivery_and_allows_reselection(self):
        token = self.pick()
        selections = 0

        def cancel(*args):
            nonlocal selections
            if args[1] == bg._EM_GETSEL:
                selections += 1
                if selections == 2:
                    bg.cancel_pending(token)
            return self.send(*args)

        self.editor.send.side_effect = cancel
        with self.assertRaises(RuntimeError):
            bg.append(token, "cancelled")
        self.assertEqual(self.writes, [])
        with self.assertRaises(ValueError):
            bg.process_key(token)
        replacement = self.pick()
        self.assertIsNot(replacement, token)
        bg.append(replacement, "later")
        self.assertEqual(self.writes, ["later"])

    def test_stop_during_final_caption_check_prevents_dispatch(self):
        token = self.pick()
        self.messages.clear()

        def cancel(*args):
            if self.messages.count(bg._EM_GETSEL) == 2:
                bg.cancel_pending(token)
            return self.title(*args)

        self.editor.title.side_effect = cancel
        with self.assertRaisesRegex(RuntimeError, "^background-changed$"):
            bg.append(token, "cancelled")
        self.assertNotIn(bg._EM_REPLACESEL, self.messages)
        self.assertFalse(self.writes)

    def test_refresh_revocation_after_dispatch_does_not_restore_a_token(self):
        token = self.pick()

        def hide(*args):
            result = self.send(*args)
            if args[1] == bg._EM_REPLACESEL:
                self.editor.windows.return_value = []
                self.assertEqual(bg.targets(), [])
            return result

        self.editor.send.side_effect = hide
        bg.append(token, "once")
        with self.assertRaises(ValueError):
            bg.process_key(token)
        with self.assertRaises(RuntimeError):
            bg.append(token, "again")
        self.assertEqual(self.writes, ["once"])

    def test_scan_cannot_reissue_stale_pin_after_unknown_delivery(self):
        token = self.pick()
        inspecting, finish = threading.Event(), threading.Event()
        inspect = self.editor.inspect

        def pause_scan(hwnd, extra=0):
            result = inspect(hwnd, extra)
            if extra == 1:
                inspecting.set()
                self.assertTrue(finish.wait(3))
            return result

        def timeout(*args):
            result = self.send(*args)
            return 0 if args[1] == bg._EM_REPLACESEL else result

        self.editor.inspect = pause_scan
        self.editor.send.side_effect = timeout
        with ThreadPoolExecutor(1) as pool:
            refresh = pool.submit(bg.targets)
            try:
                self.assertTrue(inspecting.wait(2))
                with self.assertRaises(RuntimeError):
                    bg.append(token, "once")
            finally:
                finish.set()
            self.assertEqual(refresh.result(timeout=2), [])
        self.assertEqual(self.writes, ["once"])
        with self.assertRaises(ValueError):
            bg.process_key(token)
        self.assertIsNot(self.pick(), token)

    def test_invalid_token_or_text_never_touches_editor(self):
        token = self.pick()
        self.messages.clear()
        for bad in (None, object(), 10, [10], "Example - Notepad"):
            with self.assertRaises(RuntimeError):
                bg.append(bad, "test")
        for text in ("", None, "a\n", "\t", "\0", "\ud800", "x" * 4097, "🙂" * 2049):
            with self.assertRaisesRegex(RuntimeError, "^background-invalid$"):
                bg.append(token, text)
        self.assertEqual(self.messages, [])
        bg.append(token, "🙂" * 2048)
        self.assertEqual(len(self.writes), 1)

    def test_unsupported_controls_and_nonempty_selections(self):
        for bit in (8, 16, 32, 0x400, 0x800, 0x2000):
            with self.subTest(style=bit):
                self.editor.style.side_effect = lambda h, i: (0x50000004 | bit) if h == 11 else 0
                self.assertEqual(bg.targets(), [])
        self.editor.style.side_effect = lambda h, i: 0x50000000
        self.assertEqual(bg.targets(), [])
        self.editor.style.side_effect = lambda h, i: 0x50000004
        self.password = 42
        self.assertEqual(bg.targets(), [])
        self.password = 0
        for position in (0, 1 | (8 << 16), 0xFFFFFFFF):
            self.selection = position
            self.assertEqual(bg.targets(), [])
        self.selection = None
        self.classes[11] = "RichEditD2DPT"
        self.assertEqual(bg.targets(), [])
        self.classes[11] = "edit"
        self.classes[12] = "edit"
        self.assertEqual(bg.targets(), [])
        self.assertEqual(self.writes, [])

    def test_excludes_unverified_private_and_offscreen_windows_before_title(self):
        for obj, key, result in [
            (self.api, "visible", False), (self.api, "enabled", False),
            (self.api, "minimized", True), (self.api, "_identify", (44, "editor")),
            (self.api, "frame", 1), (self.editor, "owner", 77),
            (self.editor, "monitor", 0), (self.editor, "affinity", 0),
            (self.editor, "_process", None),
        ]:
            with self.subTest(api=key), patch.object(obj, key, return_value=result) as fn:
                if key == "_process":
                    fn.side_effect = RuntimeError("other user")
                self.assertEqual(bg.targets(), [])
        self.editor.affinity.side_effect = lambda hwnd, out: setattr(out._obj, "value", 17) or 1
        self.assertEqual(bg.targets(), [])
        self.editor.affinity.side_effect = None
        self.api.frame.side_effect = lambda hwnd, attr, out, n: setattr(out._obj, "value", 1) or 0
        self.assertEqual(bg.targets(), [])
        self.editor.title.assert_not_called()

    def test_picker_rechecks_display_protection_after_edit_replies_before_title(self):
        token = self.pick()
        self.editor.title.reset_mock()

        def protect(*args):
            result = self.send(*args)
            if args[1] == bg._EM_GETSEL:
                self.editor.affinity.side_effect = lambda hwnd, out: setattr(out._obj, "value", 17) or 1
            return result

        self.editor.send.side_effect = protect
        self.assertEqual(bg.targets(), [])
        self.editor.title.assert_not_called()
        with self.assertRaises(ValueError):
            bg.process_key(token)

    def test_lost_target_during_final_verification_is_unverified_and_never_replayed(self):
        for obj, name, changed in (
            (self.api, "visible", lambda hwnd: hwnd != self.window),
            (self.editor, "_process", lambda pid: 56),
            (self.api, "child", lambda *args: None),
        ):
            with self.subTest(check=name), patch.object(obj, name, wraps=getattr(obj, name)) as query:
                token = self.pick()
                self.writes.clear()

                def lose_target(*args):
                    result = self.send(*args)
                    if args[1] == bg._EM_GETSEL and self.writes:
                        self.editor.title.reset_mock()
                        query.side_effect = changed
                    return result

                with patch.object(self.editor, "send", side_effect=lose_target):
                    with self.assertRaisesRegex(RuntimeError, "^background-unverified$"):
                        bg.append(token, "once")
                self.editor.title.assert_not_called()
                with self.assertRaises(ValueError):
                    bg.process_key(token)
                self.assertEqual(self.writes, ["once"])

    def test_foreground_change_during_final_selection_check_aborts(self):
        token = self.pick()
        selections = 0

        def switch(*args):
            nonlocal selections
            if args[1] == 0xB0:
                selections += 1
                if selections == 2:
                    self.foreground = self.window
            return self.send(*args)

        self.editor.send.side_effect = switch
        with self.assertRaisesRegex(RuntimeError, "^background-changed$"):
            bg.append(token, "never")
        self.assertFalse(self.writes)
        self.assertEqual(bg.targets(), [])

    def _reject_late_change(self, change, message=bg._EM_GETSEL):
        token = self.pick()
        self.messages.clear()

        def during_probe(*args):
            if args[1] == message and self.messages.count(message) == 1:
                change()
            return self.send(*args)

        with patch.object(self.editor, "send", side_effect=during_probe):
            with self.assertRaisesRegex(RuntimeError, "^background-changed$"):
                bg.append(token, "never")
        self.assertGreaterEqual(self.messages.count(message), 2)
        self.assertNotIn(bg._EM_REPLACESEL, self.messages)
        self.assertFalse(self.writes)
        with self.assertRaises(ValueError):
            bg.process_key(token)

    def test_equal_length_document_switch_during_final_length_query(self):
        def switch():
            self.caption = "Another - Notepad"
            self.contents = "new-file"

        self.assertEqual(units(self.contents), units("new-file"))
        self._reject_late_change(switch, bg._WM_GETTEXTLENGTH)
        self.assertEqual(self.contents, "new-file")
        bg.append(self.pick(), " approved")
        self.assertEqual(self.contents, "new-file approved")

    def test_window_becomes_ineligible_during_final_caret_query(self):
        for obj, name, changed in (
            (self.api, "visible", lambda hwnd: hwnd != self.window),
            (self.api, "enabled", lambda hwnd: hwnd != self.window),
            (self.api, "minimized", lambda hwnd: True),
            (self.editor, "monitor", lambda *_: 0),
            (self.editor, "affinity", lambda hwnd, out: setattr(out._obj, "value", 17) or 1),
            (self.api, "_owner", lambda hwnd: (22, 45 if hwnd == self.window else 44)),
            (self.editor, "_process", lambda pid: 56),
        ):
            with self.subTest(check=name), patch.object(obj, name, wraps=getattr(obj, name)) as query:
                self._reject_late_change(lambda: setattr(query, "side_effect", changed))

    def test_edit_becomes_read_only_during_final_caret_query(self):
        def lock():
            self.editor.style.side_effect = lambda hwnd, index: 0x50000804 if hwnd == self.edit else 0

        self._reject_late_change(lock)

    def test_stale_or_ambiguous_identity_requires_reselection(self):
        for changed in ("created", "title", "length", "control", "capacity", "selection", "disabled"):
            with self.subTest(changed=changed):
                token = self.pick()
                if changed == "created":
                    self.editor._process.return_value += 1
                elif changed == "title":
                    self.caption = "Different - Notepad"
                elif changed == "length":
                    self.contents += "."
                elif changed == "control":
                    self.classes[12] = "edit"
                elif changed == "capacity":
                    self.limit = units(self.contents) + 2
                elif changed == "selection":
                    self.selection = 1 | (8 << 16)
                else:
                    self.api.enabled.return_value = False
                with self.assertRaisesRegex(RuntimeError, "^background-changed$"):
                    bg.append(token, "never")
                self.classes[12] = "msctls_statusbar32"
                self.limit, self.selection = 32767, None
                self.api.enabled.return_value = True
                with self.assertRaisesRegex(RuntimeError, "^background-changed$"):
                    bg.append(token, "still invalid")
        self.assertEqual(self.writes, [])

    def test_picker_refresh_revokes_missing_or_duplicate_labels(self):
        token = self.pick()
        self.editor.windows.return_value = [10, 10]
        self.assertEqual(bg.targets(), [])
        with self.assertRaises(RuntimeError):
            bg.append(token, "never")
        self.editor.windows.return_value = [10]
        self.assertIsNot(self.pick(), token)

    def test_distinct_processes_with_identical_titles_still_require_disambiguation(self):
        token = self.pick()
        first = bg._issued[token]
        second = first._replace(window=30, edit=31, pid=45, thread=26, created=56)
        self.editor.windows.return_value = [first.window, second.window]
        self.editor.inspect = Mock(side_effect=[(first, self.caption), (second, self.caption.upper())])
        self.assertEqual(bg.targets(), [])
        with self.assertRaises(ValueError):
            bg.process_key(token)
        self.assertFalse(self.writes)

    def test_failure_leaving_operation_revokes_delivered_token(self):
        token = self.pick()

        @contextmanager
        def failing_operation():
            yield
            raise OSError("session cleanup failed")

        self.api.operation.side_effect = failing_operation
        with self.assertRaisesRegex(RuntimeError, "^background-unverified$"):
            bg.append(token, "once")
        self.api.operation.side_effect = nullcontext
        with self.assertRaises(RuntimeError):
            bg.append(token, "again")
        self.assertEqual(self.writes, ["once"])

    def test_delivery_failure_is_not_retried_or_reported_as_success(self):
        token = self.pick()

        def timeout(*args):
            ok = self.send(*args)
            return 0 if args[1] == 0xC2 else ok

        self.editor.send.side_effect = timeout
        with self.assertRaisesRegex(RuntimeError, "^background-unverified$"):
            bg.append(token, "once")
        with self.assertRaisesRegex(RuntimeError, "^background-changed$"):
            bg.append(token, "once")
        self.assertEqual(self.writes, ["once"])
        self.editor.send.side_effect = self.send
        token = self.pick()
        self.editor.send.side_effect = lambda *args: 1 if args[1] == 0xC2 else self.send(*args)
        with self.assertRaisesRegex(RuntimeError, "^background-unverified$"):
            bg.append(token, "missing")
        self.assertEqual(self.contents, "existingonce")

    def test_gui_worker_distinguishes_closed_target_from_loss_after_dispatch(self):
        def run(token):
            job = gui._Job("Type once", False, "native", "", False, False, target=token, process=44)
            events = Mock()
            with patch.object(gui.sys, "platform", "win32"):
                gui._execute(None, job, events)
            events.put.assert_called_once()
            kind, completed, result = events.put.call_args.args[0]
            self.assertEqual((kind, completed), ("done", job))
            return result.outcome, result.actions

        token = self.pick()
        with patch.object(self.api, "visible", return_value=False):
            self.assertEqual(run(token), ("changed", 0))
        self.assertNotIn(bg._EM_REPLACESEL, self.messages)

        def close_after_write(*args):
            result = self.send(*args)
            if args[1] == bg._EM_REPLACESEL:
                self.api.visible.return_value = False
            return result

        token = self.pick()
        self.editor.send.side_effect = close_after_write
        self.assertEqual(run(token), ("unverified", 0))
        self.assertEqual(self.writes, ["once"])
        with self.assertRaises(ValueError):
            bg.process_key(token)

    def test_native_error_message_cannot_claim_no_dispatch(self):
        token = self.pick()

        def fail_after_write(*args):
            result = self.send(*args)
            if args[1] == bg._EM_REPLACESEL:
                raise RuntimeError("background-changed")
            return result

        self.editor.send.side_effect = fail_after_write
        with self.assertRaisesRegex(RuntimeError, "^background-unverified$"):
            bg.append(token, "once")
        self.assertEqual(self.writes, ["once"])
        with self.assertRaises(ValueError):
            bg.process_key(token)


class ParallelBackground(unittest.TestCase):
    def setUp(self):
        # Handles 1 and 6 are distinct top-level windows of process 101.
        pids = {1: 101, 2: 102, 3: 103, 4: 104, 5: 105, 6: 101}
        ready = self.ready = {pid: threading.Event() for pid in set(pids.values())}
        release = self.release = threading.Event()
        workers = self.workers = {}
        writes = self.writes = {}

        class Editor(bg._Editor):
            def __init__(self):
                self.api = Mock()
                self.api.operation.side_effect = nullcontext
                self.api._owner.side_effect = lambda edit: (21, pids[edit - 10])
                self.api.foreground.return_value = self.api.root.return_value = 999

            def windows(self):
                return list(pids)

            def _caption(self, hwnd):
                return f"Document {hwnd}"

            def inspect(self, hwnd, extra=0):
                title = self._caption(hwnd)
                length = units(writes.get(hwnd, ""))
                return bg._Pin(hwnd, hwnd + 10, pids[hwnd], 21, 22, hash(title), length), title

            def _public(self, hwnd):
                self._inactive(hwnd)

            def _notepad(self, hwnd):
                return 21, pids[hwnd]

            def _process(self, pid):
                return 22

            def _document(self, hwnd, tid, pid):
                return hwnd + 10

            def _end(self, edit, extra):
                pid = pids[edit - 10]
                workers[pid] = self
                ready[pid].set()
                if not release.wait(3):
                    raise AssertionError("independent processes were serialized")
                return units(writes.get(edit - 10, ""))

            def _message(self, edit, message, payload=None):
                if message != bg._EM_REPLACESEL:
                    raise AssertionError("unexpected delivery")
                hwnd = edit - 10
                writes[hwnd] = writes.get(hwnd, "") + C.wstring_at(payload)

        for p in (patch.object(bg, "_Editor", Editor), patch.object(bg, "_issued", {})):
            p.start()
            self.addCleanup(p.stop)
        self.tokens = [token for token, _ in bg.targets()]
        self.assertEqual([bg.process_key(t) for t in self.tokens], list(pids.values()))

    @contextmanager
    def paused(self, count):
        with ThreadPoolExecutor(count) as pool:
            jobs = [pool.submit(bg.append, token, str(i))
                    for i, token in enumerate(self.tokens[:count], 1)]
            try:
                for pid in range(101, 101 + count):
                    self.assertTrue(self.ready[pid].wait(2))
                yield jobs
            finally:
                self.release.set()

    def test_four_distinct_pids_overlap_without_foreground_lock_and_fifth_is_refused(self):
        with bg.win._LOCK, self.paused(4) as jobs:
            self.assertEqual(len(set(self.workers.values())), 4)
            self.assertEqual([token for token, _ in bg.targets()], self.tokens)
            with self.assertRaisesRegex(RuntimeError, "^background-busy$"):
                bg.append(self.tokens[4], "fifth")
            self.assertFalse(self.ready[105].is_set())
        for job in jobs:
            job.result()
        self.assertEqual(self.writes, {i: str(i) for i in range(1, 5)})
        bg.append(self.tokens[4], "later")
        self.assertEqual(self.writes[5], "later")

    def test_same_pid_excludes_both_same_and_different_windows_until_completion(self):
        with self.paused(1) as jobs:
            for token in (self.tokens[0], self.tokens[5]):
                self.assertEqual(bg.process_key(token), 101)
                with self.assertRaisesRegex(RuntimeError, "^background-busy$"):
                    bg.append(token, "overlap")
        jobs[0].result()
        self.assertEqual(self.writes, {1: "1"})
        bg.append(self.tokens[5], "second")
        self.assertEqual(self.writes[6], "second")

    def test_stop_and_focus_loss_do_not_cancel_unrelated_editor(self):
        with self.paused(3) as jobs:
            bg.cancel_pending(self.tokens[0])
            self.workers[102].api.foreground.return_value = 2
            self.assertEqual(bg.process_key(self.tokens[2]), 103)
        for i in (0, 1):
            with self.assertRaises(RuntimeError):
                jobs[i].result()
            with self.assertRaises(ValueError):
                bg.process_key(self.tokens[i])
        jobs[2].result()
        self.assertEqual(self.writes, {3: "3"})
        self.assertEqual(bg.process_key(self.tokens[2]), 103)


class Platform(unittest.TestCase):
    def test_no_non_windows_fallback(self):
        with patch.object(bg.sys, "platform", "other"), patch.object(bg.win, "_dll") as dll:
            with self.assertRaises(RuntimeError):
                bg.targets()
            dll.assert_not_called()


_SMOKE = sys.platform == "win32" and os.environ.get("CLOUDY_PORT_SMOKE") == "1"


@contextmanager
def _owned_foreground(api, user):
    """Keep a separate, non-editable window on the test thread until editor teardown."""
    win = bg.win
    p, d, i, s = win._P, win._D, win._I, win._S
    create = win._bind(user, "CreateWindowExW", p, d, s, s, d, i, i, i, i, p, p, p, p)
    destroy = win._bind(user, "DestroyWindow", i, p)
    activate = win._bind(user, "SetForegroundWindow", i, p)
    focus = win._bind(user, "SetFocus", p, p)
    peek = win._bind(user, "PeekMessageW", i, p, p, d, d, d)
    dispatch = win._bind(user, "DispatchMessageW", C.c_ssize_t, p)
    msg = (C.c_size_t * 16)()
    owner = api.thread(), os.getpid()

    def pump():
        for _ in range(32):
            if not peek(msg, hwnd, 0, 0, 1):
                break
            dispatch(msg)

    def check(expected_focus=None):
        pump()
        # The negative append expects RuntimeError. A failed focus query must
        # never satisfy that assertion, even inside the adapter's inspection.
        try:
            if (api.foreground() != hwnd or api._owner(hwnd) != owner or not api.visible(hwnd)
                    or api.minimized(hwnd) or api._focus(hwnd, owner[1]) != (expected_focus or hwnd)):
                raise AssertionError("disposable foreground or keyboard focus changed")
        except (RuntimeError, OSError) as exc:
            raise AssertionError("cannot verify disposable foreground") from exc

    with api.pixels():
        hwnd = create(0, "STATIC", "Cloudy foreground test", 0x10CF0000,
                      80, 260, 340, 100, None, None, None, None)
        if not hwnd:
            raise RuntimeError("cannot create disposable foreground")
        try:
            if api._owner(hwnd) != owner or api.root(hwnd, 2) != hwnd:
                raise AssertionError("unexpected foreground window owner")
            # One setup attempt on our own HWND. Never reacquire lost focus.
            if api.foreground() != hwnd:
                activate(hwnd)
            deadline = time.monotonic() + 2
            while api.foreground() != hwnd:
                if time.monotonic() >= deadline:
                    raise AssertionError("disposable window did not receive foreground")
                pump()
                time.sleep(0.01)
            focus(hwnd)
            check()
            yield hwnd, check
            check()
        finally:
            if not destroy(hwnd):
                raise RuntimeError("cannot destroy disposable foreground")


def _cancel_after_prefix(api, deliver):
    """Exercise Engine, the Windows typing loop and its guards without global SendInput."""
    desktop = bg.win.Desktop()
    desktop._api = api
    stop = threading.Event()

    def first_batch(count, records, stride):
        down = bg.win._UNICODE
        if (stop.is_set() or count != 2 or stride != C.sizeof(bg.win._Input)
                or [(r.kind, r.key.vk, r.key.scan, r.key.flags) for r in records]
                != [(1, 0, ord("Ω"), down), (1, 0, ord("Ω"), down | bg.win._UP)]):
            raise AssertionError("unexpected input batch during cancellation")
        deliver(records[0].key.scan)
        stop.set()
        return count

    with patch.object(api, "inject", first_batch):
        result = engine.Engine(desktop).run("Type Ωsuffix", stop)
    if (not stop.is_set() or not result.typing_started or result.text != engine.EDIT_WARNING
            or (result.outcome, result.actions, result.calls, result.captures) != ("stopped", 0, 0, 0)):
        raise AssertionError("interrupted typing did not report a possible partial edit")


class ForegroundFixture(unittest.TestCase):
    """Exercise setup, focus loss and cleanup without loading Win32."""

    def setUp(self):
        self.api, self.user = api, user = Mock(), Mock()
        api.pixels.side_effect = nullcontext
        api.thread.return_value = 42
        api._owner.return_value = (42, os.getpid())
        api.foreground.return_value = None
        api.root.return_value = api._focus.return_value = user.CreateWindowExW.return_value = 101
        api.visible.return_value = user.DestroyWindow.return_value = True
        api.minimized.return_value = user.PeekMessageW.return_value = False
        user.SetForegroundWindow.side_effect = lambda hwnd: setattr(api.foreground, "return_value", hwnd)

    def test_null_foreground_then_loss_never_reactivates(self):
        with self.assertRaisesRegex(AssertionError, "focus changed"):
            with _owned_foreground(self.api, self.user) as (hwnd, check):
                self.assertEqual(hwnd, 101)
                check()
                self.api.foreground.return_value = 202
                check()
                self.fail("accepted another foreground")
        self.user.SetForegroundWindow.assert_called_once_with(101)
        self.user.SetFocus.assert_called_once_with(101)
        self.user.DestroyWindow.assert_called_once_with(101)

    def test_keyboard_focus_loss_or_query_error_fails_with_same_foreground(self):
        self.api.foreground.return_value = 101
        for changed in (None, 102, RuntimeError("busy")):
            self.api._focus.side_effect = [101, changed]
            with self.subTest(changed=changed), self.assertRaises(AssertionError):
                with _owned_foreground(self.api, self.user):
                    pass  # Final check must still run after the editor exits.
        self.user.SetForegroundWindow.assert_not_called()
        self.assertEqual(self.user.DestroyWindow.call_count, 3)

    def test_activation_denied_fails_before_editor_start_and_cleans_up(self):
        self.user.SetForegroundWindow.side_effect = None
        with patch.object(time, "monotonic", side_effect=[0, 3]), self.assertRaisesRegex(
                AssertionError, "did not receive foreground"):
            with _owned_foreground(self.api, self.user):
                self.fail("started without a foreground")
        self.user.SetFocus.assert_not_called()
        self.user.DestroyWindow.assert_called_once_with(101)

    def test_cancel_probe_requires_exactly_the_first_scalar(self):
        api = object.__new__(bg.win._Win32)
        target = bg.win._Target(101, 41, 42, 41, 102, "notes", 1, 1)
        api.target = Mock(return_value=target)
        api.guard, api.inject = Mock(), Mock()
        deliver = Mock()
        _cancel_after_prefix(api, deliver)
        deliver.assert_called_once_with(ord("Ω"))
        api.guard.assert_called_once_with(target, None, None, (0x1B,))
        api.inject.assert_not_called()

        # Both pinned input and legacy typing support supply a budget. Drop
        # only that argument at the adapter boundary and keep the pin intact.
        type_text = bg.win.Desktop.type_text

        def without_budget(desktop, text, *, expected, identity, cancel):
            self.assertEqual(identity, tuple(target))
            self.assertIsNotNone(cancel)
            return type_text(desktop, text, expected=expected, identity=identity)

        deliver.reset_mock()
        api.guard.reset_mock()
        with patch.object(bg.win.Desktop, "type_text", without_budget), \
                patch.object(bg.win, "time"), self.assertRaisesRegex(AssertionError, "unexpected input batch"):
            _cancel_after_prefix(api, deliver)
        self.assertEqual(api.guard.call_count, 2)
        deliver.assert_called_once_with(ord("Ω"))
        api.inject.assert_not_called()


def _own_editor(pipe, foreground, title="Cloudy background test", expected="Cloudy Ω"):
    """The spawned process alone creates, reads and destroys the fixture."""
    if not _SMOKE:
        raise RuntimeError("native editor disabled")
    win = bg.win
    api = win._Win32()
    api.session()
    u = win._dll("user32")
    p, d, i, s = win._P, win._D, win._I, win._S
    create = win._bind(u, "CreateWindowExW", p, d, s, s, d, i, i, i, i, p, p, p, p)
    destroy = win._bind(u, "DestroyWindow", i, p)
    get_text = win._bind(u, "GetWindowTextW", i, p, s, i)
    send = win._bind(u, "SendMessageW", C.c_ssize_t, p, d, C.c_size_t, C.c_ssize_t)
    peek = win._bind(u, "PeekMessageW", i, p, p, d, d, d)
    dispatch = win._bind(u, "DispatchMessageW", C.c_ssize_t, p)
    msg = (C.c_size_t * 16)()
    with pipe, api.pixels():
        # WS_EX_NOACTIVATE. Show explicitly without activation once EDIT exists.
        root = create(0x08000000, "STATIC", title, 0x00CF0000,
                      80, 80, 420, 160, None, None, None, None)
        if not root:
            raise RuntimeError("cannot create fixture window")
        try:
            edit = create(0, "EDIT", "", 0x50800004, 10, 10, 350, 72, root, None, None, None)
            # SWP_SHOWWINDOW | SWP_NOACTIVATE | SWP_NOZORDER | SWP_NOMOVE | SWP_NOSIZE
            if (not edit or not api.position_window(root, None, 0, 0, 0, 0, 0x57)
                    or not api.visible(root) or api.foreground() != foreground):
                raise RuntimeError("inactive editor unavailable")
            pipe.send((root, edit, api.thread()))
            deadline = time.monotonic() + 30
            for stage in ("select", "finish"):
                # Pump cross-process SendMessageTimeout requests, including
                # the marshalled EM_REPLACESEL text, until the next barrier.
                while not pipe.poll():
                    if time.monotonic() >= deadline:
                        raise RuntimeError("fixture timed out")
                    if api.foreground() != foreground:
                        raise AssertionError("foreground changed during background edit")
                    if peek(msg, None, 0, 0, 1):
                        dispatch(msg)
                    else:
                        time.sleep(0.005)
                if pipe.recv() != stage:
                    raise RuntimeError("unexpected fixture step")
                buf = C.create_unicode_buffer(64)
                if (get_text(edit, buf, len(buf)) != units(expected) or buf.value != expected
                        or api.foreground() != foreground):
                    raise RuntimeError("fixture text or focus changed")
                if stage == "select":
                    send(edit, 0x00B1, 0, 2)  # EM_SETSEL in our disposable EDIT only
                if send(edit, 0x00B0, 0, 0) != 2 << 16:
                    raise RuntimeError("fixture selection changed")
                pipe.send(stage)
        finally:
            if not destroy(root):
                raise RuntimeError("cannot destroy fixture window")


@unittest.skipUnless(_SMOKE, "requires Windows and CLOUDY_PORT_SMOKE=1")
class NativeBackground(unittest.TestCase):
    def test_owned_inactive_multiline_edit(self):
        api = bg.win._Win32()
        try:
            api.session()
        except bg.win._NoConsole:
            self.skipTest("requires an interactive Windows console")
        user = bg.win._dll("user32")
        with _owned_foreground(api, user) as (foreground, check):
            self._exercise(api, foreground, check)
            self._partial_edit(api, user, foreground, check)

    def _partial_edit(self, api, user, foreground, check):
        # Background append is one indivisible request. Test interruptible
        # typing separately, after the inactive editor process has exited.
        win = bg.win
        p, d, i, s = win._P, win._D, win._I, win._S
        create = win._bind(user, "CreateWindowExW", p, d, s, s, d, i, i, i, i, p, p, p, p)
        destroy = win._bind(user, "DestroyWindow", i, p)
        focus = win._bind(user, "SetFocus", p, p)
        send = win._bind(user, "SendMessageW", C.c_ssize_t, p, d, C.c_size_t, C.c_ssize_t)
        read = win._bind(user, "GetWindowTextW", i, p, s, i)
        check()
        edit = create(0, "EDIT", "", 0x50800004, 10, 10, 240, 36, foreground, None, None, None)
        self.assertTrue(edit, "cannot create disposable foreground edit")
        try:
            self.assertEqual(api._owner(edit), (api.thread(), os.getpid()))
            self.assertEqual(api.root(edit, 2), foreground)
            check()
            focus(edit)
            check(edit)

            def identify(hwnd, pid):
                self.assertEqual((hwnd, pid), (foreground, os.getpid()))
                return pid, "notes"

            def verify_prefix():
                check(edit)
                buf = C.create_unicode_buffer(32)
                self.assertEqual(read(edit, buf, len(buf)), 1)
                self.assertEqual(buf.value, "Ω")
                self.assertEqual(send(edit, 0x00B0, 0, 0), 1 | (1 << 16))  # EM_GETSEL

            def deliver(unit):
                check(edit)
                # Synchronous WM_CHAR to this thread's EDIT only. Read back
                # the exact prefix and caret before signalling Stop.
                send(edit, 0x0102, unit, 1)
                verify_prefix()

            with patch.object(api, "_identify", identify):
                _cancel_after_prefix(api, deliver)
            verify_prefix()
            focus(foreground)
            check()
        finally:
            self.assertTrue(destroy(edit), "cannot destroy disposable foreground edit")

    def _exercise(self, api, foreground, check):
        context = multiprocessing.get_context("spawn")
        pipe, other = context.Pipe()
        process = context.Process(target=_own_editor, args=(other, foreground))

        def receive(timeout):
            deadline = time.monotonic() + timeout
            while not pipe.poll(0.02):
                check()
                self.assertLess(time.monotonic(), deadline, "fixture response timed out")
            check()
            return pipe.recv()

        process.start()
        other.close()
        try:
            root, edit, thread = receive(10)
            self.assertNotIn(foreground, (root, edit))
            self.assertNotEqual(process.pid, os.getpid())
            self.assertEqual(api._owner(root), (thread, process.pid))
            self.assertEqual(api._owner(edit), (thread, process.pid))

            class OwnEditor(bg._Editor):
                def windows(self):
                    return [root]

                def _notepad(self, hwnd):
                    # Only replace the app allowlist. Check the actual child
                    # process, thread and handles on every inspection.
                    check()
                    bg._check(hwnd == root and process.is_alive()
                              and self.api._owner(hwnd) == (thread, process.pid)
                              and self.api.child(hwnd, None, "EDIT", None) == edit)
                    return thread, process.pid

            with patch.object(bg, "_Editor", OwnEditor), patch.object(bg, "_issued", {}):
                [(original, _)] = bg.targets()
                self.assertEqual(bg.process_key(original), process.pid)
                # Stop after the second real EM_GETSEL, just before delivery.
                # The child verifies the cancelled prefix never reached EDIT.
                end = OwnEditor._end
                probes = 0

                def cancel_at_end(editor, hwnd, extra):
                    nonlocal probes
                    length = end(editor, hwnd, extra)
                    probes += 1
                    if probes == 2:
                        bg.cancel_pending(original)
                    return length

                with patch.object(OwnEditor, "_end", cancel_at_end), \
                        self.assertRaisesRegex(RuntimeError, "^background-changed$"):
                    bg.append(original, "cancelled")
                self.assertEqual(probes, 2)
                with self.assertRaises(ValueError):
                    bg.process_key(original)
                check()
                [(token, _)] = bg.targets()
                self.assertIsNot(token, original)
                self.assertEqual(bg.process_key(token), process.pid)
                check()
                bg.append(token, "Cloudy")
                check()
                bg.append(token, " Ω")
                check()
                pipe.send("select")
                self.assertEqual(receive(3), "select")
                with self.assertRaisesRegex(RuntimeError, "^background-changed$"):
                    bg.append(token, "must not replace")
                check()
                self.assertNotIn(token, bg._issued)
                with self.assertRaises(ValueError):
                    bg.process_key(token)
                pipe.send("finish")
                self.assertEqual(receive(3), "finish")
            process.join(3)
            self.assertEqual(process.exitcode, 0)
        finally:
            pipe.close()
            process.join(1)
            if process.is_alive():
                process.terminate()
                process.join(3)
            process.close()

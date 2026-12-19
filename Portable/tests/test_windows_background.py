"""Fake window tree and message queue. Native checks require an explicit opt-in."""

from contextlib import contextmanager, nullcontext
import ctypes as C
import os
from pathlib import Path
import sys
import unittest
from unittest.mock import Mock, patch

sys.path.insert(0, str(Path(__file__).resolve().parents[1]))
try:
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
        self.assertIs(self.pick(), token)
        self.assertIsNone(bg.append(token, "  α🙂 "))
        self.assertIs(self.pick(), token)
        bg.append(token, "next")
        self.assertEqual(self.contents, "existing  α🙂 next")
        self.assertEqual(self.writes, ["  α🙂 ", "next"])
        self.assertNotIn(0x000D, self.messages)  # No WM_GETTEXT on the document.
        self.assertNotIn(0x000C, self.messages)  # No WM_SETTEXT.
        self.assertNotIn(0x00B1, self.messages)  # No EM_SETSEL.

    def test_invalid_token_or_text_never_touches_editor(self):
        token = self.pick()
        self.messages.clear()
        for bad in (None, object(), 10, [10], "Example - Notepad"):
            with self.assertRaises(RuntimeError):
                bg.append(bad, "test")
        for text in ("", None, "a\n", "\t", "\0", "\ud800", "x" * 4097, "🙂" * 2049):
            with self.assertRaises(RuntimeError):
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
        with self.assertRaises(RuntimeError):
            bg.append(token, "never")
        self.assertFalse(self.writes)
        self.assertEqual(bg.targets(), [])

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
                with self.assertRaises(RuntimeError):
                    bg.append(token, "never")
                self.classes[12] = "msctls_statusbar32"
                self.limit, self.selection = 32767, None
                self.api.enabled.return_value = True
                with self.assertRaises(RuntimeError):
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

    def test_failure_leaving_operation_revokes_delivered_token(self):
        token = self.pick()

        @contextmanager
        def failing_operation():
            yield
            raise OSError("session cleanup failed")

        self.api.operation.side_effect = failing_operation
        with self.assertRaises(RuntimeError):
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
        for _ in range(2):
            with self.assertRaises(RuntimeError):
                bg.append(token, "once")
        self.assertEqual(self.writes, ["once"])
        self.editor.send.side_effect = self.send
        token = self.pick()
        self.editor.send.side_effect = lambda *args: 1 if args[1] == 0xC2 else self.send(*args)
        with self.assertRaises(RuntimeError):
            bg.append(token, "missing")
        self.assertEqual(self.contents, "existingonce")


class Platform(unittest.TestCase):
    def test_no_non_windows_fallback(self):
        with patch.object(bg.sys, "platform", "other"), patch.object(bg.win, "_dll") as dll:
            with self.assertRaises(RuntimeError):
                bg.targets()
            dll.assert_not_called()


@unittest.skipUnless(sys.platform == "win32" and os.environ.get("CLOUDY_PORT_SMOKE") == "1",
                     "requires Windows and CLOUDY_PORT_SMOKE=1")
class NativeBackground(unittest.TestCase):
    def test_owned_inactive_multiline_edit(self):
        # Only the disposable STATIC container stands in for Notepad. Never
        # enumerate a user's windows or allow any other PID through this test.
        win = bg.win
        api = win._Win32()
        try:
            api.session()
        except win._NoConsole:
            self.skipTest("requires an interactive Windows console")
        if not api.foreground():
            self.skipTest("no separate foreground window")
        u = win._dll("user32")
        p, d, i, s = win._P, win._D, win._I, win._S
        create = win._bind(u, "CreateWindowExW", p, d, s, s, d, i, i, i, i, p, p, p, p)
        destroy = win._bind(u, "DestroyWindow", i, p)
        get_text = win._bind(u, "GetWindowTextW", i, p, s, i)
        # WS_EX_NOACTIVATE. Do not hide, activate, focus or move other windows.
        root = create(0x08000000, "STATIC", "Cloudy background test", 0x10CF0000,
                      80, 80, 420, 160, None, None, None, None)
        self.assertTrue(root)
        try:
            edit = create(0, "EDIT", "", 0x50800004, 10, 10, 350, 72, root, None, None, None)
            self.assertTrue(edit)
            self.assertNotEqual(api.foreground(), root)

            class OwnEditor(bg._Editor):
                def windows(self):
                    return [root]

                def _notepad(self, hwnd):
                    bg._check(hwnd == root)
                    tid, pid = self.api._owner(hwnd)
                    bg._check(pid == os.getpid() and tid == api.thread())
                    return tid, pid

            with patch.object(bg, "_Editor", OwnEditor), patch.object(bg, "_issued", {}):
                [(token, _)] = bg.targets()
                bg.append(token, "Cloudy")
                bg.append(token, " Ω")
                self.assertNotEqual(api.foreground(), root)
                buf = C.create_unicode_buffer(64)
                get_text(edit, buf, len(buf))
                self.assertEqual(buf.value, "Cloudy Ω")
        finally:
            destroy(root)

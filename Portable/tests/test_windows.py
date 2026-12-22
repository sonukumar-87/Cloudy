"""Portable mocks, a Windows-only ABI check and an opt-in disposable window."""

import ctypes as C
from contextlib import contextmanager
import os
from pathlib import Path
import subprocess
import sys
import threading
import time
import unittest
from unittest.mock import Mock, patch


# Load the adapter with its shared display selector under isolated Python.
sys.path.insert(0, str(Path(__file__).resolve().parents[1]))
try:
    from cloudy_portable import windows as w
    from cloudy_portable.engine import Engine
finally:
    sys.path.pop(0)


def fake_api():
    """Mock the OS boundary, preserving the actual policy, ABI and dispatch logic."""
    api = object.__new__(w._Win32)
    api._folders = {
        36: r"C:\Windows", 37: r"C:\Windows\System32", 28: r"C:\Local",
        38: r"C:\Program Files", 42: r"C:\Program Files (x86)",
    }
    api.process = api.thread = api.desktop = lambda *a: 7
    api.console = lambda: 2
    api.session_id = lambda pid, out: setattr(out._obj, "value", 2) or 1

    def desktop_info(handle, key, buf, *unused):
        if key == 6:
            buf._obj.value = 1
        else:
            buf.value = "Default"
        return 1

    api.object_info = desktop_info
    api.dpi = Mock(side_effect=lambda context: 123 if context == -4 else -4)
    api.hwnd, api.pid, api.focus = C.c_void_p(0x100000011).value, 37, 52
    api.foreground = lambda: api.hwnd
    api.visible = api.enabled = lambda hwnd: 1
    api.minimized = lambda hwnd: 0
    api.tid = lambda hwnd, out: setattr(out._obj, "value", api.pid) or 27
    api.root = lambda hwnd, kind: api.hwnd
    api.style = lambda hwnd, index: 0
    api.open_process = lambda rights, inherit, pid: pid
    api.created = {}
    api.wait = lambda handle, timeout: 0x102

    def process_times(handle, created, *_):
        created._obj[0] = api.created.get(handle, (1 << 40) + handle)
        return 1

    api.times = process_times
    api.close = Mock()
    api.image = r"C:\Windows\System32\notepad.exe"
    api.image_name = lambda handle, kind, buf, n: setattr(buf, "value", api.image) or 1
    api.family = "Microsoft.WindowsCalculator_8wekyb3d8bbwe"
    api.family_name = lambda handle, size, buf: setattr(buf, "value", api.family) or 0
    api.cls = "Notepad"
    api.class_name = lambda hwnd, buf, n: setattr(buf, "value", api.cls) or 1
    api.child = lambda *a: None
    api.capture = None

    def gui(thread, ptr):
        info = ptr._obj
        info.active, info.focus, info.capture = api.hwnd, api.focus, api.capture
        return 1

    def window_rect(hwnd, out):
        rect = out._obj
        rect.left, rect.top, rect.right, rect.bottom = -640, -30, 500, 390
        return 1

    def frame(hwnd, attr, out, size):
        if attr == 14:
            out._obj.value = 0
        else:
            window_rect(hwnd, out)
        return 0

    api.gui, api.frame, api.window_rect = gui, frame, window_rect
    api.hit = lambda p: api.hwnd
    api.position = (-150, 35)
    api.move = Mock(side_effect=lambda x, y: setattr(api, "position", (x, y)) or 1)

    def cursor(out):
        out._obj.x, out._obj.y = api.position
        return 1

    api.cursor = cursor
    api.pressed = lambda v: 0
    api.default = r"C:\Program Files\Google\Chrome\Application\chrome.exe"
    api.assoc = lambda flags, what, protocol, verb, buf, n: setattr(buf, "value", api.default) or 0
    api.system_command = Mock(return_value=1)
    api.inject = Mock(side_effect=lambda n, array, stride: n)
    return api


class Platform(unittest.TestCase):
    @unittest.skipUnless(sys.platform == "win32", "requires Windows system DLLs")
    def test_native_exports_and_current_worker_without_desktop_access(self):
        # No session, foreground, process image, keyboard or window queries.
        # Windows CI can catch missing exports even on a service runner.
        api = w._Win32()
        self.assertEqual(api.process(), os.getpid())
        self.assertEqual(api.thread(), threading.get_native_id())
        with api.running(api.process()) as (_, started):
            self.assertGreater(started, 1 << 32)
        # Exercise the actual Windows calling convention and INPUT array stride.
        # This callback is the only destination, never user32.SendInput.
        batches = []

        @C.WINFUNCTYPE(api.inject.restype, *api.inject.argtypes)
        def sink(count, records, stride):
            batches.append((stride, [(records[i].key.vk, records[i].key.scan,
                                      records[i].key.flags) for i in range(count)]))
            return count

        desktop = w.Desktop()
        desktop._api = fake_api()
        desktop._api.inject = sink
        desktop.shortcut("left", "notes")
        desktop.type_text("\U0001F642", "notes")
        self.assertEqual(batches, [
            (C.sizeof(w._Input), [(0x25, 0, 1), (0x25, 0, 3)]),
            (C.sizeof(w._Input), [(0, 0xD83D, 4), (0, 0xD83D, 6),
                                  (0, 0xDE42, 4), (0, 0xDE42, 6)]),
        ])

    def test_inert_construction_and_unsupported_platform(self):
        with patch.object(w, "_Win32") as factory, patch.object(w.sys, "platform", "other"):
            d = w.Desktop()
            self.assertEqual(set(d.doctor().values()), {"unsupported-platform"})
            self.assertEqual(d.active(), "")
            for method, args in [(d.identity, ()), (d.bounds, ()), (d.launch, ("browser",)),
                                 (d.click, (2, 1)), (d.scroll, (1,)), (d.shortcut, ("save",)),
                                 (d.type_text, ("test",))]:
                with self.assertRaises(RuntimeError):
                    method(*args)
            factory.assert_not_called()

    def test_native_binding_unavailable(self):
        with patch.object(w.sys, "platform", "win32"), patch.object(w, "_dll", side_effect=OSError):
            self.assertEqual(set(w.Desktop().doctor().values()), {"win32-unavailable"})

    def test_abi(self):
        wide = C.sizeof(C.c_void_p) == 8
        self.assertEqual(C.sizeof(w._MonitorInfo), 40)
        self.assertEqual(C.sizeof(w._Input), 40 if wide else 28)
        self.assertEqual(C.sizeof(w._GUI), 72 if wide else 48)
        self.assertEqual(w._Input.event.offset, 8 if wide else 4)
        self.assertEqual(C.sizeof(w._Key), 24 if wide else 16)
        self.assertEqual(C.sizeof(w._Mouse), 32 if wide else 24)
        self.assertEqual(C.sizeof(w._TrustFile), 32 if wide else 16)
        self.assertEqual(C.sizeof(w._TrustData), 88 if wide else 52)
        self.assertEqual(w._TrustData.state.offset, 56 if wide else 32)
        self.assertEqual(w._CertPrefix.cert.offset, 8 if wide else 4)

    def test_exports_are_pointer_sized_and_physical(self):
        exports = Mock()
        with patch.object(w, "_dll", return_value=exports):
            api = w._Win32()
        for fn in (api.foreground, api.open_process, api.desktop, api.child, api.root,
                   api.hit, api.dpi):
            self.assertIs(fn.restype, C.c_void_p)
        self.assertEqual(api.dpi.argtypes, (C.c_void_p,))
        self.assertEqual(api.enumerate_windows.argtypes, (w._WindowProc, C.c_ssize_t))
        self.assertEqual(api.frame.argtypes[0], C.c_void_p)
        self.assertEqual(api.image_name.argtypes[0], C.c_void_p)
        self.assertIs(api.hit, exports.WindowFromPhysicalPoint)
        self.assertIs(api.cursor, exports.GetPhysicalCursorPos)
        self.assertIs(api.move, exports.SetPhysicalCursorPos)
        self.assertEqual(api.position_window.argtypes[:2], (C.c_void_p, C.c_void_p))
        self.assertEqual(api.enumerate_monitors.argtypes[2], w._MonitorProc)
        self.assertEqual(api.system_command.restype, C.c_ssize_t)

    def test_packaged_activation_keeps_full_com_pointers(self):
        ole = Mock()
        release, activate = Mock(return_value=0), Mock(return_value=0)
        ole.CoInitializeEx.return_value = 0
        address = C.c_void_p(0x100002000).value
        methods = {address: release, address + 8: activate}
        table = (C.c_void_p * 4)(None, None, *methods)
        interface = C.pointer(C.cast(table, C.POINTER(C.c_void_p)))

        def create(clsid, outer, server, iid, out):
            self.assertEqual((len(clsid), server, len(iid)), (16, 4, 16))
            out._obj.value = C.cast(interface, C.c_void_p).value
            return 0

        ole.CoCreateInstance.side_effect = create
        with patch.object(w, "_dll", return_value=ole), \
             patch.object(w.C, "WINFUNCTYPE", create=True, side_effect=lambda *a: methods.__getitem__):
            w._activate(w._NOTEPAD_ID)
            self.assertEqual(activate.call_args.args[0].value, C.cast(interface, C.c_void_p).value)
            self.assertEqual(activate.call_args.args[1], w._NOTEPAD_ID)
            # An already initialized MTA belongs to the caller.
            ole.CoInitializeEx.return_value = -2147417850
            activate.return_value = -1
            with self.assertRaises(RuntimeError):
                w._activate(w._NOTEPAD_ID)
            self.assertEqual(release.call_count, 2)
            ole.CoUninitialize.assert_called_once()

    def test_trust_offline_and_provider_release(self):
        dll = Mock()
        high = C.c_void_p(0x100001234).value
        leaf = w._CertPrefix(C.sizeof(w._CertPrefix), high)
        dll.WTHelperGetProvCertFromChain.return_value = C.pointer(leaf)
        actions = []

        def verify(hwnd, policy, ptr):
            data = ptr._obj
            actions.append(data.action)
            self.assertEqual((hwnd, data.flags, data.ui, data.choice), (-1, 0x1000, 2, 1))
            self.assertEqual(data.file.contents.file, high)
            data.state = high
            return 0

        def name(cert, kind, flags, oid, buf, count):
            self.assertEqual((cert, kind, flags, oid), (high, 3, 0, b"2.5.4.10"))
            buf.value = "Google LLC"
            return len(buf.value) + 1

        dll.WinVerifyTrust.side_effect = verify
        dll.CertGetNameStringW.side_effect = name
        with patch.object(w, "_dll", return_value=dll):
            self.assertEqual(w._publisher("mock.exe", high), "Google LLC")
            self.assertEqual(actions, [1, 2])
            dll.WinVerifyTrust.side_effect = [1, 0]  # Any nonzero LONG is failure.
            with self.assertRaises(RuntimeError):
                w._publisher("mock.exe", high)
            self.assertEqual(dll.WinVerifyTrust.call_count, 4)
            dll.CertGetNameStringW.assert_called_once()

    def test_untrusted_or_redirected_file_never_admitted(self):
        dll = Mock()
        path = r"C:\Local\Google\Chrome\Application\chrome.exe"
        dll.CreateFileW.return_value = C.c_void_p(0x100001234).value
        with patch.object(w, "_dll", return_value=dll), \
             patch.object(w, "_publisher", return_value="Other") as publisher:
            for dest in (r"C:\Temp\chrome.exe", path):
                def resolve(handle, buf, n, flags):
                    buf.value = "\\\\?\\" + dest
                    return len(buf.value)
                dll.GetFinalPathNameByHandleW.side_effect = resolve
                with self.assertRaises(RuntimeError), w._signed_image(path, "Google LLC"):
                    self.fail("bad image accepted")
            self.assertEqual(dll.CloseHandle.call_count, 2)
            publisher.assert_called_once()
            dll.CreateFileW.return_value = C.c_void_p(-1).value
            with self.assertRaises(RuntimeError), w._signed_image(path, "Google LLC"):
                self.fail("invalid handle accepted")
            self.assertEqual(dll.CloseHandle.call_count, 2)


class Windows(unittest.TestCase):
    actions = (("shortcut", ("save",)), ("type_text", ("a",)), ("click", (10, 10)),
               ("scroll", (-1,)), ("arrange", ("left",)))

    def setUp(self):
        self.d = w.Desktop()
        self.a = self.d._api = fake_api()
        # Guard against any accidental call to a real OS or process launcher.
        for obj, name in [(w, "_dll"), (w.subprocess, "Popen"), (w, "_activate")]:
            guard = patch.object(obj, name, side_effect=AssertionError("live call"))
            guard.start()
            self.addCleanup(guard.stop)

    def test_doctor_static_no_personal_content(self):
        result = self.d.doctor()
        self.assertEqual(set(result.values()), {"ok"})
        self.assertIn("type_text", result)
        self.a.dpi.side_effect = lambda _: 0
        self.assertEqual(self.d.doctor()["click"], "dpi-unavailable")
        self.assertEqual(self.d.doctor()["bounds"], "dpi-unavailable")
        self.assertEqual(self.d.doctor()["arrange"], "dpi-unavailable")
        with self.assertRaises(RuntimeError):
            self.d.bounds()
        self.a.console = lambda: 3
        self.assertEqual(set(self.d.doctor().values()), {"interactive-console-required"})
        self.assertEqual(self.d.active(), "")
        with self.assertRaises(RuntimeError):
            self.d.launch("camera")
        with self.assertRaises(RuntimeError):
            self.d.identity()
        with self.assertRaises(RuntimeError):
            self.d.shortcut("copy")
        self.a.inject.assert_not_called()

    def test_secure_desktop_and_lost_access(self):
        self.a.object_info = lambda *unused: 1  # UOI_IO is false
        self.assertEqual(self.d.active(), "")
        self.a.object_info = fake_api().object_info
        self.a.image_name = lambda *args: 0
        self.assertEqual(self.d.active(), "")
        self.assertEqual([c.args for c in self.a.close.call_args_list], [(37,), (37,)])

    def test_inventory_keeps_hidden_and_minimized_handles_without_reading_their_content(self):
        handles = (self.a.hwnd, self.a.hwnd + 1, self.a.hwnd + 2)
        self.a.enumerate_windows = lambda callback, arg: all(callback(h, arg) for h in handles)
        self.a.visible = lambda hwnd: hwnd != handles[1]
        self.a.minimized = lambda hwnd: hwnd == handles[2]
        self.a._identify = Mock(side_effect=AssertionError("unexpected process inspection"))
        self.assertEqual(self.d.window_inventory(), frozenset(handles))
        self.a.console = lambda: 3
        with self.assertRaises(RuntimeError):
            self.d.window_inventory()

    def test_partial_window_enumeration_stops_before_the_shortcut(self):
        def partial(callback, arg):
            callback(self.a.hwnd, arg)
            return 0
        self.a.enumerate_windows = partial
        result = Engine(self.d, settle=0).run("new window")
        self.assertEqual((result.outcome, result.actions), ("changed", 0))
        self.a.inject.assert_not_called()

    def test_new_window_does_not_send_backspace_to_an_existing_notepad(self):
        source = self.a.hwnd
        existing, fresh = source + 1, source + 2
        for destination in (existing, fresh):
            with self.subTest(destination=destination):
                self.a.hwnd = source
                windows = {source, existing}
                self.a.enumerate_windows = lambda callback, arg: all(callback(h, arg) for h in windows)
                def switch(n, batch, size):
                    windows.add(fresh)
                    self.a.hwnd = destination
                    return n
                self.a.inject.reset_mock()
                self.a.inject.side_effect = switch
                result = Engine(self.d, settle=0).run("new window then press backspace")
                expected = ("changed", 1) if destination == existing else ("sent", 2)
                self.assertEqual((result.outcome, result.actions), expected)
                self.assertEqual(self.a.inject.call_count, expected[1])
                self.a.move.assert_not_called()

    def test_editor_new_window_chord_opens_a_separate_window_before_following_keys(self):
        for image in (r"C:\Windows\System32\notepad.exe", r"C:\Program Files\Microsoft VS Code\Code.exe"):
            with self.subTest(image=image):
                self.a.image = image
                source = self.a.hwnd
                windows = {source}
                self.a.enumerate_windows = lambda callback, arg: all(callback(h, arg) for h in windows)
                sent = []

                def deliver(n, group, stride):
                    keys = tuple(e.key.vk for e in group if not e.key.flags & w._UP)
                    sent.append((self.a.hwnd, keys))
                    if keys == (w._CTRL, w._SHIFT, ord("N")):
                        self.a.hwnd = source + 1
                        windows.add(self.a.hwnd)
                        self.a.focus += 1
                    elif keys == (w._CTRL, ord("N")):
                        self.a.focus += 1  # New document in the original window.
                    return n

                self.a.inject.side_effect = deliver
                result = Engine(self.d, settle=0).run("new window then press left then press right")
                self.assertEqual((result.outcome, result.actions, result.calls, result.captures),
                                 ("sent", 3, 0, 0))
                self.assertEqual(sent, [(source, (17, 16, ord("N"))),
                                        (source + 1, (0x25,)), (source + 1, (0x27,))])

    def test_new_window_shortcut_uses_the_verified_app_even_without_a_requested_slug(self):
        for image, cls, chord in (
                (r"C:\Windows\System32\notepad.exe", "Notepad", (17, 16, 78)),
                (r"C:\Program Files\Microsoft VS Code\Code.exe", "Chrome_WidgetWin_1", (17, 16, 78)),
                (self.a.default, "Chrome_WidgetWin_1", (17, 78)),
                (r"C:\Windows\explorer.exe", "CabinetWClass", (17, 78))):
            with self.subTest(image=image):
                self.a.image, self.a.cls = image, cls
                self.d.shortcut("new_window")
                batch = self.a.inject.call_args.args[1]
                self.assertEqual(tuple(e.key.vk for e in batch), chord + chord[::-1])
                self.assertEqual([e.key.flags for e in batch], [0] * len(chord) + [w._UP] * len(chord))

    def test_new_window_rejects_owned_and_tool_popups_before_following_keys(self):
        source = self.a.hwnd
        for owned in (True, False):
            with self.subTest(owned=owned):
                self.a.hwnd = source
                windows = {source}
                self.a.enumerate_windows = lambda callback, arg: all(callback(h, arg) for h in windows)
                self.a.root = lambda hwnd, mode: source if mode == 3 and owned else self.a.hwnd
                self.a.style = lambda hwnd, index: 0x80 if index == -20 and hwnd != source and not owned else 0

                def popup(n, group, stride):
                    self.a.hwnd = source + 1
                    windows.add(self.a.hwnd)
                    self.a.focus += 1
                    return n

                self.a.inject.reset_mock()
                self.a.inject.side_effect = popup
                result = Engine(self.d, settle=0).run("new window then press backspace")
                self.assertEqual((result.outcome, result.actions), ("changed", 1))
                self.a.inject.assert_called_once()

    def test_new_window_waits_for_keyboard_focus_and_stop_never_replays_a_key(self):
        runner = Engine(self.d, settle=0)
        windows = {self.a.hwnd}
        self.a.enumerate_windows = lambda callback, arg: all(callback(h, arg) for h in windows)
        sent = []

        def deliver(n, group, stride):
            key = group[n // 2 - 1].key.vk
            sent.append((self.a.hwnd, self.a.focus, key))
            if key == ord("N"):
                self.a.hwnd += 1
                windows.add(self.a.hwnd)
                self.a.focus = None
            return n

        self.a.inject.side_effect = deliver
        source = self.a.hwnd
        stop = threading.Event()

        def wait(delay=0):
            if delay and self.a.focus is None:
                if self.a.hwnd == source + 1:
                    stop.set()
                else:
                    self.a.focus = 72
            return stop.is_set()

        with patch.object(stop, "wait", side_effect=wait):
            result = runner.run("new window then press backspace", stop)
            self.assertEqual((result.outcome, result.actions), ("stopped", 1))
            self.a.focus = 62
            stop.clear()
            result = runner.run("new window then press left then press right", stop)
        self.assertEqual((result.outcome, result.actions), ("sent", 3))
        self.assertEqual(sent, [(source, 52, ord("N")), (source + 1, 62, ord("N")),
                                (source + 2, 72, 0x25), (source + 2, 72, 0x27)])

    def test_browser_without_keyboard_focus_does_not_redirect_new_tab_to_default(self):
        self.a.image = r"C:\Program Files\Mozilla Firefox\firefox.exe"
        self.a.focus = None
        with patch.object(self.d, "launch", side_effect=RuntimeError) as launch:
            result = Engine(self.d, settle=0).run("new tab")
        launch.assert_not_called()
        self.a.inject.assert_not_called()
        self.assertEqual((result.outcome, result.actions), ("changed", 0))

    def test_identity_stable_then_changes_without_title(self):
        before = self.d.identity()
        self.assertIs(type(before), tuple)
        self.assertEqual(before, self.d.identity())
        self.assertIn("notes", before)
        self.assertIn(self.a.focus, before)
        self.assertIn(self.a.hwnd, before)
        self.assertFalse(any(isinstance(v, str) and v != "notes" for v in before))
        self.a.focus += 1
        other = self.d.identity()
        self.assertNotEqual(before, other)
        self.a.hwnd += 1
        self.assertNotEqual(other, self.d.identity())
        self.a.focus = None
        with self.assertRaises(RuntimeError):
            self.d.identity()
        with self.assertRaises(RuntimeError):
            self.d.type_text("x")

    def test_unstable_snapshot(self):
        target = self.a.target()
        for method in (self.d.identity, self.d.bounds):
            self.a.target = Mock(side_effect=[target, target._replace(pid=7)])
            with self.assertRaises(RuntimeError):
                method()

    def test_all_actions_require_the_full_supplied_identity_before_dispatch(self):
        self.assertIs(w.Desktop.supports_pinned_input, True)
        original = self.d.identity()
        self.a.created[self.a.pid] = 123456  # Same HWND, PID and focused control.
        for name, args in self.actions:
            for identity in (original, original[:2], ()):
                with self.subTest(name=name, identity=identity), self.assertRaisesRegex(
                        RuntimeError, "^foreground changed$"):
                    getattr(self.d, name)(*args, expected="notes", identity=identity)
        self.a.system_command.assert_not_called()
        self.a.move.assert_not_called()
        self.a.inject.assert_not_called()

    def test_focus_changes_while_waiting_for_input_lock(self):
        for name, args in self.actions:
            identity = self.d.identity()
            with self.subTest(name=name), patch.object(w, "_LOCK") as lock:
                lock.acquire.side_effect = lambda **kw: setattr(self.a, "focus", self.a.focus + 1) or True
                with self.assertRaisesRegex(RuntimeError, "^foreground changed$"):
                    getattr(self.d, name)(*args, expected="notes", identity=identity)
                lock.release.assert_called_once()
        self.a.move.assert_not_called()
        self.a.inject.assert_not_called()

    def test_stop_on_lock_acquisition_blocks_every_action_and_releases_lock(self):
        for name, args in self.actions:
            stop = threading.Event()
            with self.subTest(name=name), patch.object(w, "_LOCK") as lock, \
                    patch.object(self.d, "_native") as native:
                lock.acquire.side_effect = lambda **kw: stop.set() or True
                with self.assertRaises(InterruptedError):
                    getattr(self.d, name)(*args, expected="notes", cancel=stop)
                native.assert_not_called()
                lock.release.assert_called_once()

    def test_matching_identity_accepts_keyboard_and_pointer_input(self):
        identity, stop = self.d.identity(), threading.Event()
        self.d.shortcut("save", "notes", identity=identity, cancel=stop)
        self.d.type_text("🙂", "notes", identity=identity, cancel=stop)
        self.d.click(10, 10, "notes", identity=identity, cancel=stop)
        self.d.scroll(1, "notes", identity=identity, cancel=stop)
        self.assertEqual([c.args[0] for c in self.a.inject.call_args_list], [4, 4, 2, 1])

    def test_process_instance_and_cloaking_block_stale_foreground(self):
        before = self.d.identity()
        self.a.created[self.a.pid] = 123456
        self.assertNotEqual(before, self.d.identity())

        def replace_process(n, records, size):
            self.a.created[self.a.pid] += 1
            return n

        self.a.inject.side_effect = replace_process
        with self.assertRaisesRegex(RuntimeError, "foreground changed"):
            self.d.type_text("ab", "notes")
        self.a.inject.assert_called_once()
        self.a.frame = lambda h, attr, out, size: setattr(out._obj, "value", 1) or 0
        self.assertEqual(self.d.active(), "")
        with self.assertRaises(RuntimeError):
            self.d.shortcut("save", "notes")
        self.a.inject.assert_called_once()

    def test_running_requires_live_process_and_closes_on_all_paths(self):
        for waits, created in (([0], 9), ([0xFFFFFFFF], 9), ([0x102, 0], 9), ([0x102], 0)):
            with self.subTest(waits=waits, created=created):
                self.a.created[37] = created
                self.a.wait = Mock(side_effect=waits)
                self.a.close.reset_mock()
                with self.assertRaises(RuntimeError), self.a.running(37):
                    pass
                self.a.close.assert_called_once_with(37)
                self.assertTrue(all(call.args == (37, 0) for call in self.a.wait.call_args_list))

    def test_recognition_filters_non_apps_and_foreign_focus(self):
        for image, cls, expected in [
            (r"C:\tmp\notepad.exe", "Notepad", ""),
            (r"C:\Windows\explorer.exe", "Shell_TrayWnd", ""),
            (r"C:\Windows\explorer.exe", "CabinetWClass", "files"),
            (r"C:\Windows\System32\notepad.exe", "#32770", ""),
            (r"C:\Program Files\WindowsApps\Microsoft.WindowsCalculator_1_x64__8wekyb3d8bbwe\CalculatorApp.exe",
             "ApplicationFrameWindow", "calculator"),
            (r"C:\Program Files\Microsoft VS Code\Code.exe", "Chrome_WidgetWin_1", "editor"),
            (r"C:\Windows\ImmersiveControlPanel\SystemSettings.exe", "x", "settings"),
            (r"C:\Windows\System32\cmd.exe", "ConsoleWindowClass", ""),
        ]:
            self.a.image, self.a.cls = image, cls
            self.assertEqual(self.d.active(), expected)
        self.a.image = self.a.default
        self.a.root = lambda *unused: 99
        with self.assertRaises(RuntimeError):
            self.d.type_text("x", "chrome")
        self.a.inject.assert_not_called()

    def test_hosted_camera_requires_unique_child(self):
        self.a.cls = "ApplicationFrameWindow"
        self.a.family = "Microsoft.WindowsCamera_8wekyb3d8bbwe"
        self.a._image = lambda pid: (
            r"c:\windows\system32\applicationframehost.exe" if pid == self.a.pid else
            r"c:\program files\windowsapps\microsoft.windowscamera_1_x64__8wekyb3d8bbwe\windowscamera.exe")
        self.a.child = lambda hwnd, prev, *unused: None if prev else 72
        self.a.tid = lambda hwnd, out: setattr(out._obj, "value", 48 if hwnd in (72, 52) else self.a.pid) or 1
        self.assertEqual(self.d.active(), "camera")
        first = self.d.identity()
        self.a.created[48] = 999
        self.assertNotEqual(first, self.d.identity())
        self.a.focus = self.a.hwnd  # frame host rather than the application's control
        self.assertEqual(self.d.active(), "")
        self.a.focus = 52
        with patch.object(self.a, "cls", "Other"):
            self.assertEqual(self.d.active(), "")
        with patch.object(self.a, "visible", side_effect=lambda h: h != 72):
            self.assertEqual(self.d.active(), "")
        self.a.child = lambda *unused: 72
        self.assertEqual(self.d.active(), "")

    def test_notepad_windows_root_and_packaged_fallback(self):
        self.a.image = r"C:\Windows\NOTEPAD.EXE"
        self.assertEqual(self.d.active(), "notes")
        with patch.object(w.os.path, "isfile", side_effect=lambda p: p == r"C:\Windows\notepad.exe"), \
             patch.object(w.subprocess, "Popen") as start, patch.object(w, "_activate") as activate:
            self.d.launch("notes")
            self.assertEqual(start.call_args.args[0], [r"C:\Windows\notepad.exe"])
            activate.assert_not_called()
        with patch.object(w.os.path, "isfile", return_value=False), patch.object(w, "_activate") as activate:
            self.d.launch("notes")
            activate.assert_called_once_with("Microsoft.WindowsNotepad_8wekyb3d8bbwe!App")
        self.a.image = (r"C:\Program Files\WindowsApps\Microsoft.WindowsNotepad_11_x64__8wekyb3d8bbwe"
                        r"\Notepad\Notepad.exe")
        self.assertEqual(self.d.active(), "")  # Directory alone is insufficient.
        self.a.family = "Microsoft.WindowsNotepad_8wekyb3d8bbwe"
        self.assertEqual(self.d.active(), "notes")
        self.a.family_name = lambda *args: 15700  # APPMODEL_ERROR_NO_PACKAGE
        self.assertEqual(self.d.active(), "")

    def test_local_install_signature_is_checked_once_per_action(self):
        path = r"C:\Local\Google\Chrome\Application\chrome.exe"
        self.a.image = self.a.default = path
        checks = []

        @contextmanager
        def approved(file, publisher):
            self.assertEqual((file, publisher), (path, "Google LLC"))
            checks.append("open")
            try:
                yield
            finally:
                checks.append("close")

        def during(*args, **kwargs):
            self.assertEqual(checks[-1], "open")

        with patch.object(w, "_signed_image", approved), \
             patch.object(w.os.path, "isfile", side_effect=lambda p: p == path), \
             patch.object(w.subprocess, "Popen", side_effect=during) as start:
            self.d.launch("chrome")
            self.d.launch("browser")
            self.assertEqual(start.call_count, 2)
            self.assertEqual(start.call_args.kwargs["executable"], path)
            self.assertEqual(self.d.active(), "chrome")
            self.a.inject.side_effect = lambda n, *unused: during() or n
            self.d.type_text("sample", "browser")
            self.assertEqual(self.a.inject.call_count, 6)
            self.assertEqual(checks, ["open", "close"] * 4)
        with patch.object(w, "_signed_image", side_effect=RuntimeError("denied")), \
             patch.object(w.os.path, "isfile", side_effect=lambda p: p == path):
            self.assertEqual(self.d.active(), "")
            with self.assertRaises(RuntimeError):
                self.d.launch("chrome")
            with self.assertRaises(RuntimeError):
                self.d.shortcut("copy", "browser")
            self.assertEqual(self.a.inject.call_count, 6)

    def test_default_edge_does_not_require_local_appdata_for_chrome(self):
        del self.a._folders[w._LOCAL]
        self.a.folder_path = Mock(return_value=-1)
        self.a.default = r"C:\Program Files\Microsoft\Edge\Application\msedge.exe"
        with patch.object(w.os.path, "isfile", return_value=True), \
             patch.object(w.subprocess, "Popen") as start:
            self.d.launch("browser")
        self.assertEqual(start.call_args.args[0], [self.a.default])

    def test_missing_x86_folder_still_requires_verified_user_install(self):
        del self.a._folders[w._X86]
        self.a.folder_path = Mock(return_value=-1)
        self.a.image = r"C:\Local\Google\Chrome\Application\chrome.exe"
        with patch.object(w.os.path, "isfile", side_effect=lambda p: p == self.a.image), \
             patch.object(w, "_signed_image") as check, patch.object(w.subprocess, "Popen") as start:
            self.d.launch("chrome")
            self.assertEqual(self.d.active(), "chrome")
            check.assert_called_with(self.a.image, "Google LLC")
            check.side_effect = RuntimeError("denied")
            with self.assertRaisesRegex(RuntimeError, "denied"):
                self.d.launch("chrome")
            start.assert_called_once()

    def test_user_editor_publisher_and_default_browser_exact_install(self):
        self.a.image = r"C:\Local\Programs\Microsoft VS Code\Code.exe"
        with patch.object(w, "_signed_image") as check:
            self.assertEqual(self.d.active(), "editor")
            check.assert_called_once_with(self.a.image, "Microsoft Corporation")
        self.a.image = r"C:\Program Files (x86)\Google\Chrome\Application\chrome.exe"
        self.assertEqual(self.d.active(), "chrome")
        with self.assertRaises(RuntimeError):
            self.d.shortcut("new_tab", "browser")
        self.a.inject.assert_not_called()

    def test_physical_geometry_and_dpi_restore_on_frame_change(self):
        old = C.c_void_p(-2).value
        self.a.dpi.side_effect = lambda context: old if context == -4 else C.c_void_p(-4).value
        self.assertEqual(self.d.bounds(), (-640, -30, 1140, 420))
        self.assertEqual([call.args for call in self.a.dpi.call_args_list], [(-4,), (old,)])
        for fn, args in [(self.d.bounds, ()), (self.d.click, (0, 0))]:
            # Both rectangles contain the point, but the frame changed while dispatching.
            self.a.bounds = Mock(side_effect=[(-640, -30, 1140, 420), (-639, -30, 1140, 420)])
            with self.assertRaisesRegex(RuntimeError, "window moved"):
                fn(*args)
            self.assertEqual(self.a.dpi.call_args.args, (old,))
        self.a.inject.assert_not_called()

    def test_session_zero_skip_is_distinct_from_api_failure(self):
        self.a.session_id = lambda pid, out: setattr(out._obj, "value", 0) or 1
        with self.assertRaises(w._NoConsole):
            self.a.session()
        self.a.session_id = lambda *args: 0
        with self.assertRaises(RuntimeError) as caught:
            self.a.session()
        self.assertNotIsInstance(caught.exception, w._NoConsole)

    def test_expected_mismatch_and_launch_only_terminal(self):
        for expected in ("chrome", "terminal", "Notes", None):
            for fn, args in [(self.d.shortcut, ("save",)), (self.d.type_text, ("",)),
                             (self.d.click, (10, 10)), (self.d.scroll, (1,))]:
                with self.assertRaises((ValueError, RuntimeError)):
                    fn(*args, expected=expected)
        self.a.move.assert_not_called()
        self.a.inject.assert_not_called()

    def test_input_rejected_for_unsupported_or_busy_even_without_expected(self):
        self.a.capture = 6
        with self.assertRaises(RuntimeError):
            self.d.shortcut("select_all")
        self.a.capture = None
        self.a.pressed = lambda v: -32768 if v == 0x5B else 0
        with self.assertRaises(RuntimeError):
            self.d.shortcut("save")
        self.a.pressed = lambda v: 0
        self.a.image = r"C:\Windows\System32\WindowsPowerShell\v1.0\powershell.exe"
        with self.assertRaises(RuntimeError):
            self.d.type_text("x")
        self.a.inject.assert_not_called()

    def test_named_chords(self):
        self.a.image = self.a.default
        for name, chord in w._CHORDS.items():
            self.d.shortcut(name, "chrome")
            n, group, stride = self.a.inject.call_args.args
            self.assertEqual(stride, C.sizeof(w._Input))
            self.assertEqual(n, len(chord) * 2)
            self.assertEqual([e.key.vk for e in group], list(chord + chord[::-1]))
            self.assertEqual([bool(e.key.flags & 2) for e in group],
                             [False] * len(chord) + [True] * len(chord))
        self.d.shortcut("back")
        self.assertEqual([e.key.flags for e in self.a.inject.call_args.args[1]], [0, 1, 3, 2])
        with self.assertRaises(ValueError):
            self.d.shortcut("alt+f4")

    def test_reload_and_reopen_tab_require_browser_focus(self):
        for action in w._BROWSER_KEYS:
            with self.assertRaises(RuntimeError):
                self.d.shortcut(action)
        self.a.inject.assert_not_called()
        self.a.image = self.a.default
        for action, chord in (("reload", [17, 82]), ("reopen_tab", [17, 16, 84])):
            self.d.shortcut(action, expected="browser")
            batch = self.a.inject.call_args.args[1]
            self.assertEqual([e.key.vk for e in batch], chord + chord[::-1])
        self.assertEqual(self.a.inject.call_count, 2)

    def test_browser_command_chain_rechecks_target_between_shortcuts(self):
        self.a.image = self.a.default

        def lose_browser(count, events, size):
            self.a.image = r"C:\Windows\System32\notepad.exe"
            return count

        self.a.inject.side_effect = lose_browser
        result = Engine(self.d, settle=0).run("refresh this page then reopen the last tab")
        self.assertEqual((result.outcome, result.actions, result.calls), ("changed", 1, 0))
        self.a.inject.assert_called_once()
        self.assertEqual([e.key.vk for e in self.a.inject.call_args.args[1]], [17, 82, 82, 17])

    def test_unicode_no_clipboard_or_physical_enter(self):
        self.d.type_text("a界🙂\n")
        groups = [call.args[1] for call in self.a.inject.call_args_list]
        self.assertEqual([len(g) for g in groups], [2, 2, 4, 2])
        self.assertEqual([e.key.scan for g in groups for e in g if e.key.flags == 4],
                         [97, 0x754C, 0xD83D, 0xDE42, 10])
        self.assertTrue(all(e.kind == 1 and e.key.vk == 0 and e.key.flags in (4, 6)
                            for g in groups for e in g))
        for bad in ("bad\0", "bad\ud800", 3):
            with self.assertRaises(ValueError):
                self.d.type_text(bad)
        self.assertEqual(self.a.inject.call_count, 4)

    def test_stop_while_another_operation_holds_desktop_lock(self):
        started, stop, finished = threading.Event(), threading.Event(), threading.Event()
        errors = []

        class Cancel:
            def is_set(self):
                value = stop.is_set()
                started.set()
                return value

        def type_one():
            try:
                self.d.type_text("a", "notes", cancel=Cancel())
            except InterruptedError as exc:
                errors.append(exc.args)
            finally:
                finished.set()

        worker = threading.Thread(target=type_one)
        with w._LOCK:
            worker.start()
            began = started.wait(2)
            stop.set()
            cancelled = finished.wait(1)
        worker.join(2)
        self.assertTrue(began and cancelled)
        self.assertEqual(errors, [()])
        self.a.inject.assert_not_called()

    def test_stalled_editor_stops_before_next_scalar(self):
        self.a.system_command.side_effect = [1, 0]
        with patch.object(w.time, "sleep"), self.assertRaisesRegex(RuntimeError, "not responding"):
            self.d.type_text("abc", "notes")
        self.assertEqual(self.a.system_command.call_args.args[:6], (self.a.focus, 0, 0, 0, 0x23, 250))
        self.a.inject.assert_called_once()

    def test_stop_during_response_check_blocks_shortcut_and_cursor_movement(self):
        for name, args in (("shortcut", ("save",)), ("click", (10, 10))):
            stop = threading.Event()
            self.a.system_command.side_effect = lambda *unused: stop.set() or 1
            with self.subTest(name=name), self.assertRaises(InterruptedError):
                getattr(self.d, name)(*args, expected="notes", identity=self.d.identity(), cancel=stop)
        self.a.move.assert_not_called()
        self.a.inject.assert_not_called()
        self.assertEqual(self.a.dpi.call_args.args, (123,))

    def test_stop_during_final_cursor_read_blocks_button_and_wheel(self):
        cursor = self.a.cursor
        for name, args in (("click", (10, 10)), ("scroll", (-1,))):
            stop = threading.Event()
            self.a.system_command.reset_mock()

            def read(out):
                if self.a.system_command.called:
                    stop.set()
                return cursor(out)

            self.a.cursor = read
            with self.subTest(name=name), self.assertRaises(InterruptedError):
                getattr(self.d, name)(*args, expected="notes", identity=self.d.identity(), cancel=stop)
            self.assertEqual(self.a.dpi.call_args.args, (123,))
        self.a.move.assert_called_once_with(10, 10)
        self.a.inject.assert_not_called()

    def test_stalled_window_receives_no_shortcut_or_pointer_input(self):
        self.a.system_command.return_value = 0
        for action, args in ((self.d.shortcut, ("save",)), (self.d.click, (-150, 35)),
                             (self.d.scroll, (1,))):
            with self.subTest(action=action), self.assertRaisesRegex(RuntimeError, "not responding"):
                action(*args, expected="notes")
        self.a.move.assert_not_called()
        self.a.inject.assert_not_called()

    def test_focus_changed_during_response_check_blocks_input(self):
        self.a.system_command.side_effect = lambda *args: setattr(self.a, "focus", 77) or 1
        with self.assertRaisesRegex(RuntimeError, "changed"):
            self.d.shortcut("save", "notes")
        self.a.inject.assert_not_called()

    def test_capture_during_response_check_blocks_pointer_motion_and_wheel(self):
        for action, args in ((self.d.click, (10, 10)), (self.d.scroll, (1,))):
            with self.subTest(action=action.__name__):
                self.a.capture = None
                self.a.move.reset_mock()
                self.a.inject.reset_mock()
                self.a.system_command.side_effect = lambda *args: setattr(self.a, "capture", 77) or 1
                with self.assertRaisesRegex(RuntimeError, "foreground busy"):
                    action(*args, expected="notes")
                self.a.move.assert_not_called()
                self.a.inject.assert_not_called()

    def test_capture_during_second_response_check_blocks_click_after_motion(self):
        def capture_after_motion(*args):
            if self.a.move.called:
                self.a.capture = 77
            return 1

        self.a.system_command.side_effect = capture_after_motion
        with self.assertRaisesRegex(RuntimeError, "foreground busy"):
            self.d.click(10, 10, expected="notes")
        self.a.move.assert_called_once_with(10, 10)
        self.a.inject.assert_not_called()

    def test_pointer_can_use_stable_window_without_keyboard_focus(self):
        self.a.focus = None
        self.d.click(10, 10, expected="notes")
        self.d.scroll(1, expected="notes")
        self.assertEqual(self.a.inject.call_count, 2)
        with self.assertRaisesRegex(RuntimeError, "no keyboard focus"):
            self.d.shortcut("save", "notes")

    def test_typing_cancel_before_first_input_and_during_guard(self):
        self.assertIs(w.Desktop.supports_typing_cancel, True)
        stop = threading.Event()
        stop.set()
        with patch.object(self.d, "_native") as native, self.assertRaises(InterruptedError) as caught:
            self.d.type_text("sample", "notes", cancel=stop)
        self.assertEqual(caught.exception.args, ())
        native.assert_not_called()

        def pressed(key):
            if key == 0x1B:  # Last held-key check, inside the real send guard.
                stop.set()
            return 0

        stop.clear()
        self.a.pressed = pressed
        with self.assertRaises(InterruptedError) as caught:
            self.d.type_text("sample", "notes", cancel=stop)
        self.assertEqual(caught.exception.args, ())
        self.a.inject.assert_not_called()

    def test_stop_after_first_scalar_balances_input(self):
        stop = threading.Event()

        def interrupt(count, group, stride):
            stop.set()
            return count

        self.a.inject.side_effect = interrupt
        for first, units in (("A", [65]), ("🙂", [0xD83D, 0xDE42])):
            with self.subTest(first=first):
                self.a.inject.reset_mock()
                stop.clear()
                with patch.object(w.time, "sleep") as pause, self.assertRaises(InterruptedError) as caught:
                    self.d.type_text(first + "suffix", expected="notes", cancel=stop)
                self.assertEqual(caught.exception.args, ())
                pause.assert_not_called()
                self.a.inject.assert_called_once()
                count, records, stride = self.a.inject.call_args.args
                self.assertEqual((count, stride), (2 * len(units), C.sizeof(w._Input)))
                self.assertEqual([(e.kind, e.key.vk, e.key.scan, e.key.flags) for e in records],
                                 [(1, 0, unit, flags) for unit in units for flags in (4, 6)])

    def test_typing_deadline_expires_during_pacing(self):
        # Only is_set() is part of the budget contract. Advance a fake clock.
        now = 0.0
        budget = Mock(spec_set=["is_set"])
        budget.is_set.side_effect = lambda: now >= 0.01

        def advance(delay):
            nonlocal now
            now += delay

        with patch.object(w.time, "sleep", side_effect=advance), self.assertRaises(InterruptedError) as caught:
            self.d.type_text("a🙂b", cancel=budget)
        self.assertEqual(caught.exception.args, ())
        self.a.inject.assert_called_once()
        self.assertEqual(self.a.inject.call_args.args[1][0].key.scan, ord("a"))

    def test_stop_during_final_scalar_raises_and_next_request_can_run(self):
        stop = threading.Event()

        def interrupt_last(count, group, stride):
            if count == 4:
                stop.set()
            return count

        self.a.inject.side_effect = interrupt_last
        with patch.object(w.time, "sleep"), self.assertRaises(InterruptedError) as caught:
            self.d.type_text("a🙂", "notes", cancel=stop)
        self.assertEqual(caught.exception.args, ())
        self.assertEqual([c.args[0] for c in self.a.inject.call_args_list], [2, 4])
        self.d.type_text("Z", "notes", cancel=threading.Event())
        self.assertEqual([c.args[1][0].key.scan for c in self.a.inject.call_args_list],
                         [ord("a"), 0xD83D, ord("Z")])

    def test_text_stops_on_same_app_focus_change(self):
        def change(n, group, stride):
            self.a.focus += 1
            return n
        self.a.inject.side_effect = change
        with self.assertRaises(RuntimeError):
            self.d.type_text("ab", "notes")
        self.a.inject.assert_called_once()

    def test_interrupted_request_reenters_original_editor_once(self):
        runner = Engine(self.d, settle=0)
        first = self.a.hwnd, self.a.focus
        identity = self.d.identity()

        def switch():
            self.a.hwnd += 1
            self.a.focus += 1

        _interrupt_typing(runner, self.a, switch)
        self.assertEqual(self.d.active(), "notes")
        self.assertNotEqual(self.d.identity(), identity)
        self.a.hwnd, self.a.focus = first
        self.assertEqual(self.d.identity(), identity)
        result = runner.run("Type Z")
        self.assertEqual((result.outcome, result.actions), ("sent", 1))
        self.assertEqual([call.args[1][0].key.scan for call in self.a.inject.call_args_list],
                         [ord("A"), ord("Z")])

    def test_interruption_fixture_fails_if_backend_attempts_suffix(self):
        # Negative control. Even a missing production guard must not let the
        # regression test submit a second batch through the native boundary.
        with patch.object(self.a, "guard", return_value=None), self.assertRaisesRegex(
                AssertionError, "unexpected input batch"):
            _interrupt_typing(Engine(self.d), self.a, lambda: setattr(self.a, "hwnd", self.a.hwnd + 1))
        self.a.inject.assert_called_once()

    def test_interruption_fixture_rejects_unrelated_failure(self):
        with patch.object(w.time, "sleep", side_effect=RuntimeError("unrelated failure")), \
                self.assertRaisesRegex(AssertionError, "foreground refusal"):
            _interrupt_typing(Engine(self.d), self.a, lambda: setattr(self.a, "hwnd", self.a.hwnd + 1))
        self.a.inject.assert_called_once()

    def test_typing_pauses_between_scalars_and_stops_on_held_escape(self):
        with patch.object(w.time, "sleep") as pause:
            self.d.type_text("a🙂b", "notes")
        self.assertEqual([call.args for call in pause.call_args_list], [(0.015,), (0.015,)])
        self.assertEqual([call.args[0] for call in self.a.inject.call_args_list], [2, 4, 2])
        self.a.inject.reset_mock()
        self.a.pressed = lambda vk: -32768 if self.a.inject.called and vk == 0x1B else 0
        with patch.object(w.time, "sleep"), self.assertRaises(RuntimeError):
            self.d.type_text("abc", "notes")
        self.a.inject.assert_called_once()
        with self.assertRaises(ValueError):
            self.d.type_text("x" * 1001, "notes")
        self.a.inject.assert_called_once()

    def test_partial_input_not_replayed(self):
        self.a.inject.side_effect = lambda *a: 1
        with self.assertRaises(RuntimeError):
            self.d.type_text("ab")
        self.a.inject.assert_called_once()

    def test_stop_does_not_hide_or_retry_a_partial_unicode_batch(self):
        stop = threading.Event()

        def partial(count, group, stride):
            self.assertEqual(count, 4)
            stop.set()
            return 2

        self.a.inject.side_effect = partial
        with self.assertRaisesRegex(RuntimeError, "^input incomplete or blocked$"):
            self.d.type_text("🙂b", "notes", cancel=stop)
        self.a.inject.assert_called_once()

    def test_partial_chord_releases_only_unmatched_keys(self):
        self.a.image = self.a.default
        for sent in (2, 4):
            self.a.inject.reset_mock()
            self.a.inject.side_effect = [sent, 2]
            with self.assertRaises(RuntimeError):
                self.d.shortcut("previous_tab")
            self.assertEqual(self.a.inject.call_count, 2)
            releases = self.a.inject.call_args.args[1]
            self.assertEqual([(e.key.vk, e.key.flags) for e in releases], [(16, 2), (17, 2)])

    def test_partial_chord_never_releases_into_new_target(self):
        def changed(*args):
            self.a.hwnd += 1
            return 1
        self.a.inject.side_effect = changed
        with self.assertRaises(RuntimeError):
            self.d.shortcut("save")
        self.a.inject.assert_called_once()

    def test_stop_during_partial_shortcut_still_releases_the_modifier(self):
        stop = threading.Event()
        self.a.inject.side_effect = lambda *args: stop.set() or 1
        with self.assertRaisesRegex(RuntimeError, "^input incomplete or blocked$"):
            self.d.shortcut("save", "notes", identity=self.d.identity(), cancel=stop)
        self.assertEqual([call.args[0] for call in self.a.inject.call_args_list], [4, 1])
        release = self.a.inject.call_args.args[1][0]
        self.assertEqual((release.kind, release.key.vk, release.key.flags), (1, w._CTRL, w._UP))

    def test_recovered_partial_click_still_reports_incomplete_without_replay(self):
        self.a.inject.side_effect = [1, 1]
        with self.assertRaisesRegex(RuntimeError, "^input incomplete or blocked$"):
            self.d.click(10, 10, "notes")
        self.assertEqual([call.args[0] for call in self.a.inject.call_args_list], [2, 1])
        release = self.a.inject.call_args.args[1][0]
        self.assertEqual((release.kind, release.mouse.flags), (0, w._LEFT_UP))
        self.a.move.assert_called_once_with(10, 10)

    def test_partial_click_releases_only_left_button_even_on_stop_and_capture(self):
        stop = threading.Event()

        def partial(count, records, stride):
            if count == 2:
                self.a.capture = self.a.focus  # Button-down itself can take capture.
                stop.set()
                return 1
            return 0  # Even a blocked release must not start another attempt.

        self.a.inject.side_effect = partial
        with self.assertRaisesRegex(RuntimeError, "^input incomplete or blocked$"):
            self.d.click(10, 10, "notes", identity=self.d.identity(), cancel=stop)
        self.assertEqual([[(e.kind, e.mouse.flags) for e in call.args[1]]
                          for call in self.a.inject.call_args_list],
                         [[(0, w._LEFT_DOWN), (0, w._LEFT_UP)], [(0, w._LEFT_UP)]])
        self.a.move.assert_called_once_with(10, 10)
        self.assertEqual(self.a.dpi.call_args.args, (123,))

    def test_blocked_click_never_synthesizes_a_release(self):
        self.a.inject.side_effect = lambda *args: 0
        with self.assertRaisesRegex(RuntimeError, "^input incomplete or blocked$"):
            self.d.click(10, 10, "notes")
        self.a.inject.assert_called_once()

    def _guide_snapshot(self):
        # A window straddles two staggered displays. The upper right corner
        # of its frame is not on either physical display.
        self.a.displays = lambda: (
            w._Display(1, (-800, -60, 800, 700), (-800, -60, 800, 660), False),
            w._Display(2, (0, 0, 1024, 768), (0, 32, 1024, 736), True))
        self.a.cursor = Mock(side_effect=AssertionError("unexpected cursor read"))
        for operation in (self.a.move, self.a.inject, self.a.system_command):
            self.addCleanup(operation.assert_not_called)
        return dict(identity=self.d.identity(), expected_bounds=self.d.bounds())

    def test_guide_checks_only_the_physical_center_before_drawing_and_on_refresh(self):
        snapshot = self._guide_snapshot()
        self.a.dpi.reset_mock()
        # The click-through ring has a transparent center. A child under it
        # need not be the control with keyboard focus.
        self.a.hit = Mock(return_value=81)
        for _ in range(2):
            self.assertIsNone(self.d.validate_guide_point(-70, -10, **snapshot))
        self.assertEqual({(p.x, p.y) for (p,), _ in self.a.hit.call_args_list}, {(-70, -10)})
        self.assertEqual([c.args for c in self.a.dpi.call_args_list], [(-4,), (123,)] * 2)
        # An unrelated topmost window can cover the point without taking focus.
        self.a.root = lambda hwnd, mode: 99 if hwnd == 99 else self.a.hwnd
        self.a.hit.return_value = 99
        with self.assertRaisesRegex(RuntimeError, "obscured"):
            self.d.validate_guide_point(-70, -10, **snapshot)
        self.assertEqual(self.a.dpi.call_args.args, (123,))

    def test_guide_rejects_display_gaps_invalid_points_and_missing_snapshots(self):
        snapshot = self._guide_snapshot()
        self.d.validate_guide_point(0, 0, **snapshot)  # Screen, not work area.
        for point in ((0, -1), (500, 10), (-641, 0), (True, 0), (0, 1.5), (2**32, 0)):
            with self.subTest(point=point), self.assertRaises((RuntimeError, ValueError)):
                self.d.validate_guide_point(*point, **snapshot)
        for key in snapshot:
            with self.subTest(key=key), self.assertRaises((RuntimeError, ValueError)):
                self.d.validate_guide_point(5, 5, **(snapshot | {key: None}))

    def test_guide_rejects_changed_focus_capture_frame_and_unusable_hits(self):
        snapshot = self._guide_snapshot()
        for attr, value in (("focus", 88), ("capture", 81), ("hwnd", 123),
                            ("pressed", lambda k: 0x8000 if k == 1 else 0),
                            ("bounds", lambda _: (-639, -30, 1140, 420)), ("hit", lambda p: None)):
            with self.subTest(attr=attr), patch.object(self.a, attr, value), self.assertRaises(RuntimeError):
                self.d.validate_guide_point(-70, 180, **snapshot)
        self.a.hit = lambda p: 81
        for attr in ("visible", "enabled"):
            with (self.subTest(attr=attr), patch.object(self.a, attr, lambda h: h != 81),
                  self.assertRaises(RuntimeError)):
                self.d.validate_guide_point(-70, 180, **snapshot)
        owner = self.a._owner
        with (patch.object(self.a, "_owner", lambda h: (27, 99) if h == 81 else owner(h)),
              self.assertRaisesRegex(RuntimeError, "obscured")):
            self.d.validate_guide_point(-70, 180, **snapshot)

    def test_guide_rechecks_the_hit_and_focus_during_validation(self):
        snapshot = self._guide_snapshot()
        self.a.hit = Mock(side_effect=[81, 82])
        with self.assertRaisesRegex(RuntimeError, "pointer target changed"):
            self.d.validate_guide_point(-70, 180, **snapshot)

        def hit_changed(point):
            if self.a.hit.call_count == 2:
                self.a.focus = 91
            return self.a.hwnd

        self.a.hit = Mock(side_effect=hit_changed)
        with self.assertRaises(RuntimeError):
            self.d.validate_guide_point(-70, 180, **snapshot)

    def test_bounds_click_and_wheel(self):
        self.assertEqual(self.d.bounds(), (-640, -30, 1140, 420))
        self.d.click(-640, -30, "notes")
        self.a.move.assert_called_once_with(-640, -30)
        self.assertEqual([e.mouse.flags for e in self.a.inject.call_args.args[1]], [2, 4])
        for delta in (-2, 1):
            self.d.scroll(delta, "notes")
            event = self.a.inject.call_args.args[1][0]
            self.assertEqual((event.kind, event.mouse.flags), (0, 0x800))
            self.assertEqual(C.c_int32(event.mouse.data).value, 120 * delta)
        for invalid in (True, 0, 274, -274, 2.1):
            with self.assertRaises(ValueError):
                self.d.scroll(invalid)
        self.assertEqual(self.a.inject.call_count, 3)

    def test_click_invalid_obscured_and_cursor_race(self):
        for point in ((True, 0), (2**32, 0), (0, 1.2), (500, 20), (0, 390), (-641, 0)):
            with self.assertRaises((RuntimeError, ValueError)):
                self.d.click(*point)
        self.a.hit = lambda pt: 0
        with self.assertRaises(RuntimeError):
            self.d.click(0, 0)
        with self.assertRaises(RuntimeError):
            self.d.scroll(-1)
        self.a.move.assert_not_called()
        self.a.hit = lambda pt: self.a.hwnd
        self.a.move.side_effect = lambda x, y: 1  # cursor did not end at requested point
        with self.assertRaises(RuntimeError):
            self.d.click(0, 0)
        self.assertEqual(self.a.dpi.call_args.args, (123,))
        self.a.inject.assert_not_called()

    def test_click_rechecks_window_after_moving(self):
        def moved(x, y):
            self.a.hwnd += 1
            self.a.position = (x, y)
            return 1
        self.a.move.side_effect = moved
        with self.assertRaises(RuntimeError):
            self.d.click(10, 10)
        self.a.inject.assert_not_called()

    def test_visual_pointer_input_rejects_shifted_bounds_even_when_the_point_is_inside(self):
        identity, frame = self.d.identity(), self.d.bounds()
        shifted = (frame[0] + 100, *frame[1:])
        planner = Mock(spec_set=["next"])
        runner = Engine(self.d, planner=planner, visual=True, grab=lambda surface: b"fixture", settle=0, max_steps=1)
        for reply in ('{"action":"click","x":500,"y":500}', '{"action":"scroll","value":"-1"}'):
            planner.next.return_value = reply
            with self.subTest(reply=reply), patch.object(w, "_LOCK") as lock, \
                    patch.object(self.a, "bounds", return_value=frame) as bounds:
                # Shift only as the native input lock is acquired, after all
                # engine checks. The app, focused child and cursor stay put.
                lock.acquire.side_effect = lambda **kw: setattr(bounds, "return_value", shifted) or True
                result = runner.run("Use this control.")
                lock.acquire.assert_called_once()
                self.assertEqual((result.actions, result.calls, result.captures), (0, 1, 1))
        self.a.move.assert_not_called()
        self.a.inject.assert_not_called()
        self.d.click(-70, 180, "notes", identity=identity, expected_bounds=frame)
        self.d.scroll(-1, "notes", identity=identity, expected_bounds=frame)
        self.a.move.assert_called_once_with(-70, 180)
        self.assertEqual([c.args[0] for c in self.a.inject.call_args_list], [2, 1])

    def test_final_cursor_read_cannot_redirect_a_click_or_wheel(self):
        identity, frame = self.d.identity(), self.d.bounds()
        for action, args in ((self.d.click, (-70, 180)), (self.d.scroll, (-1,))):
            for field, value, reason in (
                    ("bounds", lambda _: (frame[0] + 100, *frame[1:]), "window moved"),
                    ("hit", lambda _: 82, "pointer target changed"),
                    ("capture", 77, "foreground busy")):
                api = fake_api()
                with self.subTest(action=action.__name__, field=field), patch.object(self.d, "_api", api):
                    api.hit = lambda _: 81
                    cursor = api.cursor

                    def read(out):
                        # Leave the physical pixel unchanged. A wheel also
                        # reads the cursor before pinning its destination.
                        if api.system_command.called:
                            setattr(api, field, value)
                        return cursor(out)

                    api.cursor = read
                    with self.assertRaisesRegex(RuntimeError, reason):
                        action(*args, expected="notes", identity=identity, expected_bounds=frame)
                    api.inject.assert_not_called()

    def test_click_does_not_follow_a_sibling_control_revealed_by_hover(self):
        # Same process, thread, frame and keyboard focus. Only the child at
        # the destination changes when the mouse arrives.
        self.a.hit = lambda point: 82 if self.a.position == (10, 10) else 81
        with self.assertRaisesRegex(RuntimeError, "pointer target changed"):
            self.d.click(10, 10, "notes")
        self.a.move.assert_called_once_with(10, 10)
        self.a.inject.assert_not_called()
        self.assertEqual(self.a.dpi.call_args.args, (123,))

    def test_control_replaced_during_response_check_blocks_motion_and_wheel(self):
        for action, args in ((self.d.click, (10, 10)), (self.d.scroll, (-1,))):
            with self.subTest(action=action.__name__):
                self.a.system_command.reset_mock()
                self.a.hit = lambda point: 82 if self.a.system_command.called else 81
                with self.assertRaisesRegex(RuntimeError, "pointer target changed"):
                    action(*args, expected="notes")
                self.a.move.assert_not_called()
                self.a.inject.assert_not_called()

    def test_scroll_rejects_child_that_moves_under_a_stationary_pointer(self):
        self.a.hit = lambda point: 81

        def child_rect(hwnd, out):
            self.assertEqual(hwnd, 81)
            rect = out._obj
            rect.left = -220 if self.a.system_command.called else -200
            rect.top, rect.right, rect.bottom = 0, 100, 100
            return 1

        self.a.window_rect = child_rect
        with self.assertRaisesRegex(RuntimeError, "pointer target changed"):
            self.d.scroll(1, "notes")
        self.a.inject.assert_not_called()

    def test_click_rejects_child_handle_reused_on_another_thread(self):
        self.a.hit = lambda point: 81

        def thread(hwnd, out):
            out._obj.value = self.a.pid
            return 28 if hwnd == 81 and self.a.move.called else 27

        self.a.tid = thread
        with self.assertRaisesRegex(RuntimeError, "pointer target changed"):
            self.d.click(10, 10, "notes")
        self.a.move.assert_called_once_with(10, 10)
        self.a.inject.assert_not_called()

    def test_click_requires_readable_child_bounds_containing_the_point(self):
        self.a.hit = lambda point: 81

        def child_rect(hwnd, out):
            rect = out._obj
            rect.left, rect.top, rect.right, rect.bottom = 0, 0, 10, 20
            return 1

        self.a.window_rect = child_rect
        with self.assertRaisesRegex(RuntimeError, "outside control"):
            self.d.click(10, 10, "notes")  # right edge is exclusive
        self.a.window_rect = lambda hwnd, out: 0
        with self.assertRaisesRegex(RuntimeError, "rectangle unavailable"):
            self.d.click(5, 10, "notes")
        self.a.move.assert_not_called()
        self.a.inject.assert_not_called()

    def test_stable_unfocused_child_receives_one_click_and_one_wheel_batch(self):
        self.a.hit = lambda point: 81
        self.d.click(-150, 35, "notes")
        self.d.scroll(-1, "notes")
        self.a.move.assert_called_once_with(-150, 35)
        self.assertEqual([[e.mouse.flags for e in call.args[1]] for call in self.a.inject.call_args_list],
                         [[w._LEFT_DOWN, w._LEFT_UP], [w._WHEEL]])

    def test_launch_fixed_paths_and_default(self):
        with patch.object(w.subprocess, "Popen") as start, patch.object(w.os.path, "isfile", return_value=True):
            for invalid in ("notepad.exe", "cmd", "../notes", "CHROME", "", [], "notes&x"):
                with self.assertRaises(ValueError):
                    self.d.launch(invalid)
            start.assert_not_called()
            self.d.launch("browser")
            start.assert_called_once_with([self.a.default], executable=self.a.default,
                                          cwd=r"C:\Program Files\Google\Chrome\Application", shell=False)
            self.a.image = self.a.default
            self.d.shortcut("location", "browser")
            self.a.default = r"C:\Other\chrome.exe"
            with self.assertRaises(RuntimeError):
                self.d.launch("browser")
            with self.assertRaises(RuntimeError):
                self.d.shortcut("location", "browser")
            start.assert_called_once()
        with patch.object(w, "_activate") as activate:
            self.d.launch("terminal")
            activate.assert_called_once_with("Microsoft.WindowsTerminal_8wekyb3d8bbwe!App")

    def test_web_uses_selected_executable_and_one_unchanged_https_argument(self):
        url = "https://example.org:443/search?q=tea+%26+caf%C3%A9&lang=en#top"
        self.a.foreground = Mock(side_effect=AssertionError("web launch queried focus"))
        self.a.default = r"C:\Program Files (x86)\Mozilla Firefox\firefox.exe"
        with patch.object(w.os.path, "isfile", return_value=True), patch.object(w.subprocess, "Popen") as start:
            for name, path in (
                ("browser", self.a.default),
                ("chrome", r"C:\Program Files\Google\Chrome\Application\chrome.exe"),
                ("edge", r"C:\Program Files\Microsoft\Edge\Application\msedge.exe"),
                ("firefox", r"C:\Program Files\Mozilla Firefox\firefox.exe"),
            ):
                self.assertIsNone(self.d.open_web(url, browser=name))
                start.assert_called_once_with([path, url], executable=path,
                                              cwd=w.ntpath.dirname(path), shell=False)
                start.reset_mock()
        self.a.inject.assert_not_called()
        self.a.move.assert_not_called()

    def test_explicit_web_requests_reach_windows_without_foreground_or_planner(self):
        self.a.foreground = Mock(side_effect=AssertionError("queried focus"))
        runner = Engine(self.d, settle=0)
        with patch.object(w.os.path, "isfile", return_value=True), patch.object(w.subprocess, "Popen") as start:
            for request, program, address in (
                ("open example.org in Edge", "msedge.exe", "https://example.org"),
                ("search Google for mountain bikes in Firefox", "firefox.exe",
                 "https://www.google.com/search?q=mountain+bikes"),
            ):
                with self.subTest(request=request):
                    result = runner.run(request)
                    self.assertEqual((result.outcome, result.actions, result.calls, result.captures),
                                     ("sent", 1, 0, 0))
                    args, = start.call_args.args
                    self.assertEqual(args, [start.call_args.kwargs["executable"], address])
                    self.assertEqual(w.ntpath.basename(args[0]), program)
            self.assertEqual(start.call_count, 2)
        self.a.inject.assert_not_called()

    def test_web_invalid_arguments_never_reach_windows(self):
        url = "https://example.org"
        invalid = (None, [], "", "http://example.org", "file:///example", "--new-window",
                   "https:///missing", "https://user:pass@example.org", "https://@example.org",
                   "https://example.org:65536", "https://example.org:", "https://[::1]other",
                   "https://bad-.test", "https://bad..test", "https://exa%40mple.org",
                   url + "\\path", url + "/x y", url + "/%0a", url + "/%xz", url + '/"arg',
                   url + "\n", " " + url, url + "/\ud800", url + "/" + "x" * 8192)
        with patch.object(self.d, "_native", side_effect=AssertionError("unexpected native call")):
            for bad in invalid:
                with self.subTest(url=bad), self.assertRaises(ValueError):
                    self.d.open_web(bad, browser="edge")
            for name in (None, [], "notes", "Chrome", "chrome.exe", ""):
                with self.assertRaises(ValueError):
                    self.d.open_web(url, browser=name)

    def test_web_requires_trusted_install_and_reports_launch_failure(self):
        path = r"C:\Local\Google\Chrome\Application\chrome.exe"
        self.a.default = path
        url = "https://example.org/?q=sample"
        with patch.object(w.os.path, "isfile", side_effect=lambda p: p == path), \
             patch.object(w, "_signed_image", side_effect=RuntimeError("denied")) as sign, \
             patch.object(w.subprocess, "Popen") as start:
            with self.assertRaises(RuntimeError):
                self.d.open_web(url, browser="browser")
            sign.assert_called_once_with(path, "Google LLC")
            with self.assertRaises(RuntimeError):
                self.d.open_web(url, browser="edge")
            self.a.default = r"C:\Other\Chrome.exe"
            with self.assertRaises(RuntimeError):
                self.d.open_web(url, browser="browser")
            start.assert_not_called()
            sign.side_effect = None
            start.side_effect = OSError(url)
            with self.assertRaisesRegex(RuntimeError, "^browser launch failed$"):
                self.d.open_web(url, browser="chrome")
            start.assert_called_once()

    def test_editor_launch_pins_install_process_and_first_focused_control(self):
        with patch.object(w.os.path, "isfile", return_value=True), patch.object(w.subprocess, "Popen"):
            self.d.launch("editor")
        self.assertEqual(self.d.active(), "")
        self.a.image = r"C:\Program Files (x86)\Microsoft VS Code\Code.exe"
        self.assertEqual(self.d.active(), "")
        self.a.image = r"C:\Program Files\Microsoft VS Code\Code.exe"
        self.assertEqual(self.d.active(), "editor")
        with patch.object(self.a, "focus", 999), self.assertRaises(RuntimeError):
            self.d.type_text("x", expected="editor")
        self.a.created[self.a.pid] = 777
        with self.assertRaises(RuntimeError):
            self.d.type_text("x", expected="editor")
        self.a.inject.assert_not_called()
        self.a.created.clear()
        self.d.type_text("x", expected="editor")
        self.a.focus = 999
        self.d.shortcut("left", "editor")
        self.assertEqual(self.a.inject.call_count, 2)

    def test_default_launch_does_not_send_repeated_commands_to_previous_browser(self):
        previous = r"C:\Program Files\Mozilla Firefox\firefox.exe"
        other_install = r"C:\Program Files (x86)\Google\Chrome\Application\chrome.exe"
        self.a.image = previous
        arrivals = iter((other_install, self.a.default))
        sent = []

        def wait(delay=0):
            # The engine polls active() during launch. Simulate two unrelated
            # windows before the requested browser actually becomes foreground.
            if delay:
                self.a.image = next(arrivals, self.a.default)
            return False

        def inject(n, group, stride):
            sent.append((self.a.image, [e.key.vk for e in group if not e.key.flags & 2]))
            return n

        # Simulate launch polling but keep the real is_set() used by input.
        stop = threading.Event()
        self.a.inject.side_effect = inject
        with patch.object(stop, "wait", side_effect=wait), patch.object(w.subprocess, "Popen") as start, \
                patch.object(w.os.path, "isfile", return_value=True):
            result = Engine(self.d, settle=0).run(
                "open browser then new tab then next tab then previous tab", stop)
        self.assertEqual((result.outcome, result.actions, result.calls), ("sent", 4, 0))
        start.assert_called_once()
        self.assertEqual(sent, [(self.a.default, chord) for chord in
                                ([17, ord("T")], [17, 9], [17, 16, 9])])

    def test_terminal_launch_is_observable_but_never_an_input_target(self):
        self.a.image = (r"C:\Program Files\WindowsApps\Microsoft.WindowsTerminal_1_x64__8wekyb3d8bbwe"
                        r"\WindowsTerminal.exe")
        self.assertEqual(self.d.active(), "")
        self.a.family = "Microsoft.WindowsTerminal_8wekyb3d8bbwe"
        self.assertEqual(self.d.active(), "terminal")
        with patch.object(w, "_activate") as activate:
            result = Engine(self.d, settle=0).run("open terminal")
            activate.assert_called_once_with("Microsoft.WindowsTerminal_8wekyb3d8bbwe!App")
            self.assertEqual((result.outcome, result.actions), ("sent", 1))
        for method, args in ((self.d.type_text, ("x",)), (self.d.shortcut, ("enter",)),
                             (self.d.click, (0, 0)), (self.d.scroll, (1,)),
                             (self.d.identity, ()), (self.d.bounds, ())):
            with self.assertRaises(RuntimeError):
                method(*args)
        self.a.move.assert_not_called()
        self.a.inject.assert_not_called()

    def test_keyboard_rejects_disabled_focus_and_held_action_key(self):
        self.a.enabled = lambda handle: handle != self.a.focus
        with self.assertRaises(RuntimeError):
            self.d.type_text("sample", "notes")
        self.a.enabled = lambda handle: True
        self.a.pressed = lambda vk: -32768 if vk == ord("S") else 0
        with self.assertRaises(RuntimeError):
            self.d.shortcut("save", "notes")
        self.a.inject.assert_not_called()

    def test_focus_switch_in_last_keyboard_check_stops_remaining_text(self):
        def pressed(key):
            if key == w._CTRL and self.a.inject.call_count:
                self.a.focus += 1
            return 0

        self.a.pressed = pressed
        with self.assertRaisesRegex(RuntimeError, "keyboard focus changed"):
            self.d.type_text("ab", "notes")
        self.a.inject.assert_called_once()
        self.assertEqual(self.a.inject.call_args.args[1][0].key.scan, ord("a"))

    def test_browser_handoff_pins_confirmed_window_until_first_input(self):
        self.a.image = self.a.default
        with patch.object(w.os.path, "isfile", return_value=True), patch.object(w.subprocess, "Popen"):
            self.d.launch("browser")
        self.a.focus = None
        self.assertEqual(self.d.active(), "")
        self.a.focus = 100
        self.assertEqual(self.d.active(), "chrome")
        for attr in ("hwnd", "pid", "focus"):
            with self.subTest(changed=attr), patch.object(self.a, attr, getattr(self.a, attr) + 1):
                with self.assertRaises(RuntimeError):
                    self.d.shortcut("new_tab", "chrome")
        self.a.inject.assert_not_called()
        self.d.shortcut("new_tab", "chrome")
        # A successful tab change may legitimately move focus inside the app.
        self.a.focus += 1
        self.d.shortcut("location", "chrome")
        self.assertEqual(self.a.inject.call_count, 2)

    def test_launch_guard_expires_is_worker_local_and_new_launch_supersedes_it(self):
        with patch.object(w.os.path, "isfile", return_value=True), \
             patch.object(w.subprocess, "Popen"), patch.object(w, "time") as clock:
            clock.monotonic.return_value = 10
            self.d.launch("chrome")
            self.assertEqual(self.d.active(), "")
            with self.assertRaises(RuntimeError):
                self.d.shortcut("enter")
            other = []
            thread = threading.Thread(target=lambda: other.append(self.d.active()))
            thread.start()
            thread.join(2)
            self.assertEqual(other, ["notes"])
            self.assertEqual(self.d.active(), "")
            clock.monotonic.return_value = 16
            self.assertEqual(self.d.active(), "notes")
            self.d.launch("browser")
            self.d.launch("notes")
            self.assertEqual(self.d.active(), "notes")
            self.a.inject.assert_not_called()

    def test_reused_worker_follows_current_browser_after_standalone_launch(self):
        from concurrent.futures import ThreadPoolExecutor

        runner = Engine(self.d, settle=0)
        self.a.image = self.a.default
        with ThreadPoolExecutor(max_workers=1) as worker, \
                patch.object(self.a, "launch", return_value=self.a.default.casefold()) as launch:
            first = worker.submit(runner.run, "open browser").result()
            self.assertEqual((first.outcome, first.actions), ("sent", 1))
            self.a.image = r"C:\Program Files\Mozilla Firefox\firefox.exe"
            self.a.hwnd += 1
            self.a.focus += 1
            launch.side_effect = RuntimeError("unexpected second launch")
            second = worker.submit(runner.run, "new tab").result()
        launch.assert_called_once_with("browser")
        self.assertEqual((second.outcome, second.actions), ("sent", 1))
        self.a.inject.assert_called_once()
        self.assertEqual([e.key.vk for e in self.a.inject.call_args.args[1] if not e.key.flags], [17, ord("T")])

    def test_cancelled_window_poll_cannot_hide_unfocused_browser_on_next_request(self):
        runner = Engine(self.d, settle=0)
        self.a.image = r"C:\Program Files\Mozilla Firefox\firefox.exe"
        self.a.enumerate_windows = lambda callback, arg: callback(self.a.hwnd, arg)
        stop = threading.Event()

        def interrupt(n, group, stride):
            self.a.focus = None
            stop.set()
            return n

        self.a.inject.side_effect = interrupt
        first = runner.run("new window", stop)
        self.assertEqual((first.outcome, first.actions), ("stopped", 1))
        stop.clear()
        with patch.object(self.d, "launch", side_effect=RuntimeError) as launch:
            second = runner.run("new tab", stop)
        launch.assert_not_called()
        self.assertEqual((second.outcome, second.actions), ("changed", 0))
        self.a.inject.assert_called_once()

    def test_no_key_replay_when_browser_never_takes_focus(self):
        self.a.image = r"C:\Program Files\Mozilla Firefox\firefox.exe"
        stop = Mock()
        polls = []

        def wait(delay=0):
            if delay:
                polls.append(delay)
            return len(polls) >= 3

        stop.wait.side_effect = wait
        with patch.object(w.subprocess, "Popen") as start, patch.object(w.os.path, "isfile", return_value=True):
            result = Engine(self.d, settle=0).run("open browser then new tab", stop)
        self.assertEqual(result.outcome, "stopped")
        start.assert_called_once()
        self.a.inject.assert_not_called()

    def test_missing_app_and_blender_version(self):
        with patch.object(w.os.path, "isfile", return_value=False):
            with self.assertRaises(RuntimeError):
                self.d.launch("chess")
        with patch.object(w.os.path, "isdir", return_value=True), \
             patch.object(w.os, "listdir", return_value=["Blender 4.9", "Blender 4.10", "Blender tmp"]):
            self.assertTrue(next(self.a.paths("blender"))[0].endswith(r"Blender 4.10\blender.exe"))


class Arrangement(unittest.TestCase):
    def setUp(self):
        self.desktop = w.Desktop()
        api = self.api = self.desktop._api = fake_api()
        self.primary = C.c_void_p(0x100000020).value
        # Deliberately out of order. Negative origins, a top taskbar on the
        # primary, and a narrower portrait display with a side taskbar.
        self.screens = {
            3: ((1201, -200, 1801, 900), (1241, -200, 1801, 900)),
            self.primary: ((0, 0, 1201, 900), (0, 40, 1201, 900)),
            1: ((-1000, -100, 0, 800), (-1000, -100, 0, 760)),
        }
        self.rect = (100, 120, 700, 420)
        self.maximized = False
        self.cloaked = 0
        api.enumerate_monitors = lambda dc, rect, cb, data: all(
            cb(h, None, None, data) for h in self.screens)
        api.monitor_info = self.monitor
        api.style = lambda h, index: 0x10CF0000 if index == -16 else 0
        api.zoomed = lambda h: self.maximized
        api.frame = self.frame
        api.window_rect = self.outer
        api.position_window = Mock(side_effect=self.position)
        api.system_command = Mock(side_effect=self.command)

    def tearDown(self):
        self.api.inject.assert_not_called()
        self.api.move.assert_not_called()

    def monitor(self, handle, out):
        info = out._obj
        self.assertEqual(info.size, 40)
        bounds, work = self.screens[handle]
        info.screen, info.work = w._Rect(*bounds), w._Rect(*work)
        info.flags = int(handle == self.primary)
        return 1

    def frame(self, hwnd, attr, out, size):
        if attr == 14:
            out._obj.value = self.cloaked
        else:
            self.assertEqual(attr, 9)
            r = out._obj
            x, y, width, height = self.rect
            r.left, r.top, r.right, r.bottom = x, y, x + width, y + height
        return 0

    def outer(self, hwnd, out):
        r = out._obj
        x, y, width, height = self.rect
        r.left, r.top, r.right, r.bottom = x - 8, y, x + width + 8, y + height + 8
        return 1

    def position(self, hwnd, after, x, y, width, height, flags):
        self.assertEqual((hwnd, after, flags), (self.api.hwnd, None, 0x4214))
        self.rect = x + 8, y, width - 16, height - 8
        return 1

    def command(self, hwnd, msg, code, param, flags, timeout, result):
        self.assertEqual((hwnd, msg, param), (self.api.hwnd, 0x112, 0))
        self.assertIn(code, (0xF030, 0xF120))
        self.maximized = code == 0xF030
        return 1

    def arrange(self, layout):
        self.desktop.arrange(layout, expected="notes")

    def test_pinned_placement_with_live_budget(self):
        self.desktop.arrange("left", expected="notes", identity=self.desktop.identity(),
                             cancel=threading.Event())
        self.assertEqual(self.rect, (0, 40, 600, 860))
        self.api.position_window.assert_called_once()

    def test_stop_in_final_guard_blocks_placement_and_zoom_commands(self):
        for layout in ("left", "maximize", "restore"):
            stop = threading.Event()
            self.maximized = layout == "restore"
            self.api.pressed = lambda key: stop.set() or 0
            with self.subTest(layout=layout), self.assertRaises(InterruptedError):
                self.desktop.arrange(layout, expected="notes", identity=self.desktop.identity(), cancel=stop)
            self.api.position_window.assert_not_called()
            self.api.system_command.assert_not_called()
            self.assertEqual(self.api.dpi.call_args.args, (123,))

    def test_stop_after_restore_skips_move_and_remaximize(self):
        self.maximized = True
        stop = threading.Event()

        def restore(*args):
            result = self.command(*args)
            stop.set()
            return result

        self.api.system_command.side_effect = restore
        with self.assertRaises(InterruptedError):
            self.desktop.arrange("next_display", expected="notes", cancel=stop)
        self.api.system_command.assert_called_once()
        self.assertFalse(self.maximized)
        self.api.position_window.assert_not_called()

    def test_stop_during_post_move_validation_blocks_remaximize(self):
        self.maximized = True
        stop = threading.Event()
        style = self.api.style

        def read_style(hwnd, index):
            if self.api.position_window.called:
                stop.set()
            return style(hwnd, index)

        self.api.style = read_style
        with self.assertRaises(InterruptedError):
            self.desktop.arrange("next_display", expected="notes", cancel=stop)
        self.api.position_window.assert_called_once()
        self.api.system_command.assert_called_once()
        self.assertFalse(self.maximized)

    def test_stop_while_waiting_for_move_skips_remaining_polling_and_remaximize(self):
        self.maximized = True
        stop = threading.Event()
        self.api.position_window.side_effect = lambda *args: 1  # DWM still shows the old frame.
        with patch.object(w.time, "sleep", side_effect=lambda _: stop.set()) as wait, \
                self.assertRaises(InterruptedError):
            self.desktop.arrange("next_display", expected="notes", cancel=stop)
        wait.assert_called_once()
        self.api.position_window.assert_called_once()
        self.api.system_command.assert_called_once()
        self.assertFalse(self.maximized)
        self.assertEqual(self.api.dpi.call_args.args, (123,))

    def test_visible_halves_share_cut_and_center_preserves_size(self):
        self.arrange("left")
        self.assertEqual(self.rect, (0, 40, 600, 860))
        self.arrange("right")
        self.assertEqual(self.rect, (600, 40, 601, 860))
        self.arrange("center")
        self.assertEqual(self.rect, (300, 40, 601, 860))
        self.assertEqual(self.api.dpi.call_args.args, (123,))

    def test_display_cycle_wraps_clamps_and_keeps_main_in_place(self):
        self.arrange("main_display")
        self.api.position_window.assert_not_called()
        self.arrange("previous_display")
        self.assertEqual(self.rect, (-850, 120, 700, 420))
        self.arrange("previous_display")
        self.assertEqual(self.rect, (1241, 140, 560, 420))
        self.arrange("next_display")
        self.assertEqual(self.rect, (-780, 120, 560, 420))
        self.arrange("main_display")
        self.assertEqual(self.rect, (320, 260, 560, 420))

    def test_other_display_moves_both_ways_even_when_screens_only_touch_at_a_corner(self):
        self.screens = {
            self.primary: self.screens[self.primary],
            5: ((-600, -900, 0, 0), (-560, -900, 0, -40)),
        }
        self.arrange("other_display")
        self.assertEqual(self.rect, (-560, -680, 560, 420))
        self.arrange("other_display")
        self.assertEqual(self.rect, (320, 260, 560, 420))
        self.assertEqual(self.api.position_window.call_count, 2)
        self.api.system_command.assert_not_called()

    def test_other_display_requires_exactly_two_before_restore_or_placement(self):
        single = {self.primary: self.screens[self.primary]}
        four = {**self.screens, 4: ((0, -800, 1201, 0),) * 2}
        before = self.rect
        for screens in (single, self.screens, four):
            self.screens = screens
            for zoomed in (False, True):
                with self.subTest(count=len(screens), maximized=zoomed):
                    self.maximized = zoomed
                    with patch.object(w, "_placement", side_effect=AssertionError("unexpected placement")):
                        with self.assertRaisesRegex(RuntimeError, "exactly two displays"):
                            self.arrange("other_display")
                    self.assertEqual((self.rect, self.maximized), (before, zoomed))
        self.api.system_command.assert_not_called()
        self.api.position_window.assert_not_called()

    def test_other_display_uses_maximized_source_when_restore_crosses_monitors(self):
        del self.screens[1]
        self.maximized = True
        self.rect = (0, 40, 1201, 860)

        def command(*args):
            if args[2] == 0xF120:
                self.rect = (1300, 100, 400, 320)  # Restore already lands on the other screen.
            return self.command(*args)

        self.api.system_command.side_effect = command
        self.arrange("other_display")
        self.assertEqual(self.rect, (1321, 190, 400, 320))
        self.assertTrue(self.maximized)
        self.assertEqual([c.args[2] for c in self.api.system_command.call_args_list], [0xF120, 0xF030])
        self.api.position_window.assert_called_once()

    def test_other_display_rejects_tied_source_and_revalidates_before_mutation(self):
        three = self.api.displays()
        del self.screens[3]
        self.rect = (-100, 100, 200, 100)
        self.maximized = True
        with self.assertRaisesRegex(RuntimeError, "ambiguous window display"):
            self.arrange("other_display")
        self.rect = (100, 120, 700, 420)
        two = self.api.displays()
        for zoomed in (False, True):
            self.maximized = zoomed
            with self.subTest(maximized=zoomed), patch.object(self.api, "displays", side_effect=[two, three]):
                with self.assertRaisesRegex(RuntimeError, "display layout changed"):
                    self.arrange("other_display")
        self.api.system_command.assert_not_called()
        self.api.position_window.assert_not_called()

    def test_horizontal_display_moves_use_screen_geometry_then_destination_work_area(self):
        with patch.object(w.display_target, "directional_index",
                          wraps=w.display_target.directional_index) as choose:
            self.arrange("left_display")
        choose.assert_called_once_with([(-1000, -100, 1000, 900), (0, 0, 1201, 900),
                                        (1201, -200, 600, 1100)], 1, "left_display")
        self.assertEqual(self.rect, (-850, 120, 700, 420))
        self.arrange("right_display")
        self.assertEqual(self.rect, (250, 260, 700, 420))
        self.arrange("right_display")
        self.assertEqual(self.rect, (1241, 140, 560, 420))
        self.api.system_command.assert_not_called()

    def test_directional_request_moves_then_tiles_and_missing_neighbor_stops_chain(self):
        runner = Engine(self.desktop, settle=0)
        result = runner.run("Move this window to the right monitor then tile it on the left")
        self.assertEqual((result.outcome, result.actions, result.captures, result.calls), ("sent", 2, 0, 0))
        self.assertEqual(self.rect, (1241, -200, 280, 1100))
        self.api.position_window.reset_mock()
        result = runner.run("Move it to the display on the right then save")
        self.assertEqual((result.outcome, result.actions), ("changed", 0))
        self.api.position_window.assert_not_called()
        self.api.system_command.assert_not_called()

    def test_vertical_display_moves_ignore_horizontal_sort_order(self):
        # The bottom display sorts first by x, the top one last.
        self.screens = {
            1: ((40, -800, 1241, 0), (40, -800, 1241, -40)),
            self.primary: self.screens[self.primary],
            3: ((-100, 900, 1101, 1600), (-100, 936, 1101, 1600)),
        }
        self.arrange("above_display")
        self.assertEqual(self.rect, (290, -630, 700, 420))
        self.arrange("below_display")
        self.assertEqual(self.rect, (250, 260, 700, 420))
        self.arrange("below_display")
        self.assertEqual(self.rect, (150, 1058, 700, 420))
        self.api.system_command.assert_not_called()

    def test_direction_is_resolved_before_restore_even_when_normal_frame_is_elsewhere(self):
        self.maximized = True
        self.rect = (0, 40, 1201, 860)

        def command(*args):
            if args[2] == 0xF120:
                self.rect = (-850, 120, 700, 420)
            return self.command(*args)

        self.api.system_command.side_effect = command
        self.arrange("right_display")
        self.assertTrue(self.maximized)
        self.assertEqual(self.rect, (1241, 140, 560, 420))
        self.assertEqual([c.args[2] for c in self.api.system_command.call_args_list], [0xF120, 0xF030])
        self.api.position_window.assert_called_once()

    def test_missing_or_tied_direction_never_wraps_or_restores(self):
        self.maximized = True
        for layout, frame in (("left_display", (-1000, -100, 1000, 860)),
                              ("right_display", (1241, -200, 560, 1100))):
            with self.subTest(layout=layout):
                self.rect = frame
                with self.assertRaisesRegex(RuntimeError, "no unambiguous display"):
                    self.arrange(layout)
                self.assertEqual(self.rect, frame)
        self.rect = (0, 40, 1201, 860)
        self.screens = {self.primary: self.screens[self.primary]}
        with self.assertRaisesRegex(RuntimeError, "no unambiguous display"):
            self.arrange("above_display")
        # Two equally aligned neighbors. The primary's taskbar must not break the tie.
        self.screens[1] = ((1201, 0, 1801, 450),) * 2
        self.screens[3] = ((1201, 450, 1801, 900),) * 2
        with self.assertRaisesRegex(RuntimeError, "no unambiguous display"):
            self.arrange("right_display")
        self.assertTrue(self.maximized)
        self.assertEqual(self.rect, (0, 40, 1201, 860))
        self.api.position_window.assert_not_called()
        self.api.system_command.assert_not_called()

    def test_directional_move_rechecks_display_layout_before_restore(self):
        self.maximized = True
        original = self.api.displays()
        del self.screens[3]
        with patch.object(self.api, "displays", side_effect=[original, self.api.displays()]):
            with self.assertRaisesRegex(RuntimeError, "display layout changed"):
                self.arrange("right_display")
        self.api.position_window.assert_not_called()
        self.api.system_command.assert_not_called()

    def test_zoom_restore_and_move_maximized(self):
        self.arrange("maximize")
        self.arrange("maximize")
        self.assertTrue(self.maximized)
        self.api.system_command.assert_called_once()
        self.arrange("next_display")
        self.assertTrue(self.maximized)
        self.assertEqual(self.rect, (1241, 140, 560, 420))
        self.arrange("restore")
        self.assertFalse(self.maximized)
        self.assertEqual([c.args[2] for c in self.api.system_command.call_args_list],
                         [0xF030, 0xF120, 0xF030, 0xF120])

    def test_rejects_invalid_targets_layout_and_unsafe_window(self):
        for layout, expected in [("left", ""), ("left", "terminal"), ("left", "cloudy"),
                                 ("minimize", "notes"), ("display_2", "notes"), (None, "notes")]:
            with self.assertRaises(ValueError):
                self.desktop.arrange(layout, expected=expected)
        with self.assertRaises(RuntimeError):
            self.desktop.arrange("left", expected="editor")
        self.cloaked = 1
        with self.assertRaises(RuntimeError):
            self.arrange("maximize")
        self.cloaked = 0
        self.api.style = lambda *a: 0
        with self.assertRaises(RuntimeError):
            self.arrange("left")
        self.api.position_window.assert_not_called()
        self.api.system_command.assert_not_called()

    def test_ambiguous_single_missing_and_changing_displays(self):
        self.rect = (-100, 100, 200, 100)
        with self.assertRaises(RuntimeError):
            self.arrange("left")
        self.rect = (100, 120, 700, 420)
        screens = self.api.displays()
        self.screens = {self.primary: self.screens[self.primary]}
        with self.assertRaises(RuntimeError):
            self.arrange("next_display")
        with patch.object(self.api, "displays", side_effect=[screens, self.api.displays()]):
            with self.assertRaises(RuntimeError):
                self.arrange("next_display")
        self.api.monitor_info = lambda *a: 0
        with self.assertRaises(RuntimeError):
            self.arrange("center")
        self.api.position_window.assert_not_called()
        self.api.system_command.assert_not_called()

    def test_focus_change_before_move_or_between_restore_and_move(self):
        self.api.window_rect = lambda *a: setattr(self.api, "focus", 99) or self.outer(*a)
        with self.assertRaises(RuntimeError):
            self.arrange("left")
        self.maximized = True
        self.api.system_command.side_effect = lambda *a: setattr(self.api, "focus", 75) or self.command(*a)
        with self.assertRaises(RuntimeError):
            self.arrange("right")
        self.api.position_window.assert_not_called()
        self.api.system_command.assert_called_once()

    def test_geometry_change_and_missing_dpi_stop_before_mutation(self):
        def moving_window(hwnd, out):
            self.outer(hwnd, out)
            self.rect = (99, 120, 700, 420)
            return 1

        self.api.window_rect = moving_window
        with self.assertRaisesRegex(RuntimeError, "window changed"):
            self.arrange("center")
        self.api.dpi.side_effect = lambda context: 0
        with self.assertRaisesRegex(RuntimeError, "DPI"):
            self.arrange("maximize")
        self.api.position_window.assert_not_called()
        self.api.system_command.assert_not_called()

    def arrange_during_lookup(self, layout, change):
        identify = self.api._identify

        def lookup(*args):
            # The first lookup pins the app. The next runs after the adapter
            # has picked a monitor and read the original window geometry.
            if probe.call_count == 2:
                change()
            return identify(*args)

        with patch.object(self.api, "_identify", side_effect=lookup) as probe:
            self.arrange(layout)

    def test_user_move_during_app_recheck_is_not_overwritten(self):
        moved = (-850, 70, 620, 520)
        with self.assertRaisesRegex(RuntimeError, "window changed"):
            self.arrange_during_lookup("right_display", lambda: setattr(self, "rect", moved))
        self.assertEqual(self.rect, moved)
        self.api.position_window.assert_not_called()
        self.api.system_command.assert_not_called()
        self.assertEqual(self.api.dpi.call_args.args, (123,))

    def test_unplug_during_app_recheck_stops_before_move(self):
        with self.assertRaisesRegex(RuntimeError, "display layout changed"):
            self.arrange_during_lookup("right_display", lambda: self.screens.pop(3))
        self.api.position_window.assert_not_called()
        self.api.system_command.assert_not_called()

    def test_unplug_during_app_recheck_keeps_maximized_window_intact(self):
        self.maximized = True
        with self.assertRaisesRegex(RuntimeError, "display layout changed"):
            self.arrange_during_lookup("right_display", lambda: self.screens.pop(3))
        self.assertTrue(self.maximized)
        self.api.position_window.assert_not_called()
        self.api.system_command.assert_not_called()

    def test_outer_rectangle_changed_while_dwm_still_reports_old_frame(self):
        def resized(hwnd, out):
            self.outer(hwnd, out)
            out._obj.right += 120
            return 1

        with self.assertRaisesRegex(RuntimeError, "window changed"):
            self.arrange_during_lookup("left", lambda: setattr(self.api, "window_rect", resized))
        self.api.position_window.assert_not_called()

    def test_stale_dwm_cannot_authorize_zoom_transfer_or_primary_noop(self):
        def moved(hwnd, out):
            self.outer(hwnd, out)
            out._obj.left -= 1000
            out._obj.right -= 1000
            return 1

        for layout, zoomed in (("maximize", False), ("restore", True),
                               ("right_display", True), ("main_display", False),
                               ("main_display", True)):
            with self.subTest(layout=layout, zoomed=zoomed), patch.object(self.api, "window_rect", self.outer):
                self.maximized = zoomed
                with self.assertRaisesRegex(RuntimeError, "window changed"):
                    self.arrange_during_lookup(layout, lambda: setattr(self.api, "window_rect", moved))
                self.api.system_command.assert_not_called()
                self.api.position_window.assert_not_called()
                self.assertEqual(self.maximized, zoomed)

    def test_losing_maximize_box_during_lookup_prevents_system_command(self):
        def lose_maximize_box():
            style = self.api.style
            self.api.style = lambda hwnd, index: style(hwnd, index) & ~0x10000

        with self.assertRaisesRegex(RuntimeError, "maximize unavailable"):
            self.arrange_during_lookup("maximize", lose_maximize_box)
        self.api.system_command.assert_not_called()
        self.api.position_window.assert_not_called()
        self.assertFalse(self.maximized)

    def test_user_restore_during_transfer_does_not_trigger_a_move_or_remaximize(self):
        self.maximized = True
        with self.assertRaisesRegex(RuntimeError, "window changed"):
            self.arrange_during_lookup("right_display", lambda: setattr(self, "maximized", False))
        self.assertFalse(self.maximized)
        self.api.system_command.assert_not_called()
        self.api.position_window.assert_not_called()

    def test_primary_noop_preserves_stable_maximized_window(self):
        self.maximized = True
        self.rect = (0, 40, 1201, 860)
        self.arrange("main_display")
        self.assertTrue(self.maximized)
        self.api.system_command.assert_not_called()
        self.api.position_window.assert_not_called()

    def test_maximize_during_app_recheck_stops_before_placement(self):
        with self.assertRaisesRegex(RuntimeError, "window changed"):
            self.arrange_during_lookup("center", lambda: setattr(self, "maximized", True))
        self.api.position_window.assert_not_called()
        self.api.system_command.assert_not_called()

    def test_focus_console_and_window_must_remain_valid_through_final_geometry_read(self):
        for name, changed in (("focus", 77), ("console", lambda: 3),
                              ("enabled", lambda hwnd: hwnd != self.api.hwnd)):
            with self.subTest(change=name), patch.object(self.api, name, getattr(self.api, name)):
                def read(hwnd, out):
                    result = self.outer(hwnd, out)
                    if probe.call_count == 2:
                        setattr(self.api, name, changed)
                    return result

                with patch.object(self.api, "window_rect", side_effect=read) as probe:
                    with self.assertRaises(RuntimeError):
                        self.arrange("left")
                self.api.position_window.assert_not_called()
                self.api.system_command.assert_not_called()

    def test_delayed_dwm_frame_after_restore_and_move_never_replays(self):
        self.maximized = True
        stale = (0, 40, 1201, 860)
        normal = self.rect
        desired = (0, 40, 600, 860)
        self.api.bounds = Mock(side_effect=[
            stale, stale,  # initial frame and pre-restore guard
            stale, normal, normal,  # restored outer rectangle precedes DWM
            w._FrameUnavailable("not ready"), normal, desired, desired,
        ])
        with patch.object(w.time, "sleep") as wait:
            self.arrange("left")
        self.assertEqual(self.rect, desired)
        self.assertEqual(wait.call_count, 3)
        self.api.position_window.assert_called_once()
        self.api.system_command.assert_called_once()

    def test_pending_move_fails_immediately_on_focus_loss(self):
        self.api.position_window.side_effect = lambda *a: setattr(self.api, "focus", 99) or 1
        with patch.object(w.time, "sleep") as wait:
            with self.assertRaisesRegex(RuntimeError, "foreground changed"):
                self.arrange("left")
        wait.assert_not_called()
        self.api.position_window.assert_called_once()

    def test_invalid_outer_or_persistent_missing_frame_is_an_error(self):
        self.api.window_rect = lambda *args: 1  # no rectangle written
        with self.assertRaisesRegex(RuntimeError, "rectangle unavailable"):
            self.arrange("left")
        self.api.position_window.assert_not_called()
        self.api.window_rect = self.outer
        self.api.frame = lambda hwnd, attr, *args: -1 if attr == 9 else 0
        with patch.object(w.time, "monotonic", side_effect=[10, 11]):
            with self.assertRaises(w._FrameUnavailable):
                self.api._wait_frame(self.api.target())
        self.assertEqual(self.api.dpi.call_args.args, (123,))

    def test_ignored_or_failed_request_does_not_retry(self):
        self.api.position_window.side_effect = lambda *a: 1
        with patch.object(w.time, "monotonic", side_effect=[10, 11]):
            with self.assertRaises(RuntimeError):
                self.arrange("left")
        self.api.position_window.assert_called_once()
        self.api.system_command.side_effect = lambda *a: 0
        with self.assertRaises(RuntimeError):
            self.arrange("maximize")
        self.api.system_command.assert_called_once()
        self.assertEqual(self.api.dpi.call_args.args, (123,))


_SMOKE = sys.platform == "win32" and os.environ.get("CLOUDY_PORT_SMOKE") == "1"
_NO_CONSOLE = 77


def _interrupt_typing(runner, api, switch):
    """Switch only after the real first scalar. Keep the runtime guard intact."""
    original = api.target()
    inject, guard = api.inject, api.guard
    switched = refused = False

    def observe_guard(target, *args, **kwargs):
        nonlocal refused
        try:
            return guard(target, *args, **kwargs)
        except RuntimeError as exc:
            # Engine converts adapter errors into a generic failed result.
            refused = switched and target == original and str(exc) == "foreground changed"
            raise

    def first_batch(count, records, stride):
        nonlocal switched
        if switched or api.target() != original or count != 2 or any(
            e.kind != 1 or e.key.vk or e.key.scan != ord("A") or e.key.flags != flags
            for e, flags in zip(records, (w._UNICODE, w._UNICODE | w._UP))
        ):
            # AssertionError propagates past Engine's runtime-error handling.
            raise AssertionError("unexpected input batch during interrupted typing")
        sent = inject(count, records, stride)
        if sent != count:
            raise AssertionError("first scalar was not dispatched")
        switch()
        other = api.target()
        if other.window == original.window or (other.app, other.pid) != (original.app, original.pid):
            raise AssertionError("expected another window of the same app")
        switched = True
        return sent

    with patch.object(api, "inject", first_batch), patch.object(api, "guard", observe_guard):
        result = runner.run("Type AB")
    if not refused or (result.outcome, result.actions, result.captures, result.calls) != ("failed", 0, 0, 0):
        raise AssertionError("missing foreground refusal after the first scalar")


@contextmanager
def _editor_window(create, destroy, area, initial=""):
    x, y, width, height = area
    window = create(0, "STATIC", "Cloudy disposable test", 0x10CF0000,
                    x + max(0, (width - 420) // 2), y + max(0, (height - 150) // 2),
                    420, 150, None, None, None, None)
    if not window:
        raise RuntimeError("cannot create disposable window")
    try:
        edit = create(0, "EDIT", initial, 0x50800080, 10, 10, 350, 36, window, None, None, None)
        if not edit:
            raise RuntimeError("cannot create disposable edit")
        yield window, edit
    finally:
        if not destroy(window):
            raise RuntimeError("cannot destroy disposable window")


@contextmanager
def _smoke_window(api, create, destroy):
    # Only this preflight can skip. Losing the desktop during the test fails.
    try:
        api.session()
    except w._NoConsole:
        raise SystemExit(_NO_CONSOLE) from None
    # Keep the same physical coordinate system for creation, message handling
    # and destruction. Destroy the parent before attempting to restore DPI.
    with api.pixels():
        area = next(d.work for d in api.displays() if d.primary)
        with _editor_window(create, destroy, area) as (window, edit):
            yield window, edit, area


class FixtureLifecycle(unittest.TestCase):
    """Exercise the child's preflight and cleanup with no Win32 calls."""

    def setUp(self):
        self.api = fake_api()
        self.api.displays = lambda: [w._Display(1, (0, 0, 1280, 800), (0, 40, 1280, 760), True)]
        self.create = Mock(side_effect=[101, 102])
        self.destroy = Mock(return_value=1)

    def fixture(self):
        return _smoke_window(self.api, self.create, self.destroy)

    def test_only_confirmed_missing_console_skips(self):
        self.api.console = lambda: 4
        with self.assertRaises(SystemExit) as exit_code, self.fixture():
            self.fail("created a window without a console")
        self.assertEqual(exit_code.exception.code, 77)
        self.api.console = lambda: 2
        self.api.object_info = lambda *a: 1  # no desktop name
        with self.assertRaisesRegex(RuntimeError, "desktop query failed"), self.fixture():
            self.fail("invalid desktop response")
        self.api.session_id = lambda *a: 1  # no session ID
        with self.assertRaisesRegex(RuntimeError, "session query failed"), self.fixture():
            self.fail("invalid session response")
        self.create.assert_not_called()
        self.api.dpi.assert_not_called()

    def test_dpi_entry_and_exit_failures_do_not_leak_window_or_skip(self):
        self.api.dpi.side_effect = [0, 123, 0]
        with self.assertRaisesRegex(RuntimeError, "DPI unavailable"), self.fixture():
            self.fail("unavailable DPI")
        self.create.assert_not_called()
        with self.assertRaisesRegex(RuntimeError, "DPI context restore failed"), self.fixture():
            self.destroy.assert_not_called()
        self.destroy.assert_called_once_with(101)
        self.assertEqual(self.api.dpi.call_args.args, (123,))

    def test_child_creation_failure_cleans_parent_before_restoring_dpi(self):
        self.create.side_effect = [101, 0]
        self.destroy.side_effect = lambda hwnd: self.api.dpi.call_count == 1
        with self.assertRaisesRegex(RuntimeError, "cannot create disposable edit"), self.fixture():
            self.fail("missing control")
        self.destroy.assert_called_once_with(101)
        self.assertEqual(self.api.dpi.call_args.args, (123,))

    def test_console_loss_after_creation_and_destroy_errors_are_failures(self):
        with self.assertRaises(w._NoConsole), self.fixture():
            raise w._NoConsole("console lost")
        self.destroy.assert_called_once_with(101)
        self.create.side_effect = [201, 202]
        self.destroy.return_value = 0
        with self.assertRaisesRegex(RuntimeError, "cannot destroy"), self.fixture():
            pass
        self.destroy.assert_called_with(201)
        self.assertEqual(self.api.dpi.call_args.args, (123,))


@unittest.skipUnless(_SMOKE, "requires Windows and CLOUDY_PORT_SMOKE=1")
class NativeSmoke(unittest.TestCase):
    def test_disposable_edit_process(self):
        result = subprocess.run([sys.executable, "-IB", str(Path(__file__).resolve()), "--own-edit"],
                                shell=False, check=False, timeout=30)
        if result.returncode == _NO_CONSOLE:
            self.skipTest("requires an unlocked local Windows console, runner has no input desktop")
        result.check_returncode()


def _smoke_child():
    """Use only this child process's disposable Win32 EDIT controls."""
    if not _SMOKE:
        raise RuntimeError("native smoke test disabled")
    u = w._dll("user32")
    p, i, d, s = w._P, w._I, w._D, w._S
    create = w._bind(u, "CreateWindowExW", p, d, s, s, d, i, i, i, i, p, p, p, p)
    destroy = w._bind(u, "DestroyWindow", i, p)
    activate = w._bind(u, "SetActiveWindow", p, p)
    focus = w._bind(u, "SetFocus", p, p)
    focused = w._bind(u, "GetFocus", p)
    peek = w._bind(u, "PeekMessageW", i, p, p, d, d, d)
    translate = w._bind(u, "TranslateMessage", i, p)
    dispatch = w._bind(u, "DispatchMessageW", C.c_ssize_t, p)
    get_text = w._bind(u, "GetWindowTextW", i, p, s, i)
    send_message = w._bind(u, "SendMessageW", C.c_ssize_t, p, d, C.c_size_t, C.c_ssize_t)
    msg = (C.c_size_t * 16)()

    def pump():
        # A busy paint queue must not prevent the deadline checks below.
        for _ in range(128):
            if not peek(msg, None, 0, 0, 1):
                break
            translate(msg)
            dispatch(msg)
        time.sleep(0.01)

    editors = {}

    class OwnWindow(w._Win32):
        def _identify(self, hwnd, pid):
            if hwnd not in editors or pid != os.getpid():
                raise RuntimeError("smoke window not foreground")
            return pid, "notes"

        def target(self):
            result = super().target()
            if result.focus != editors[result.window]:
                raise RuntimeError("smoke edit lost focus")
            return result

    desktop = w.Desktop()
    api = desktop._api = OwnWindow()
    with _smoke_window(api, create, destroy) as (window, edit, area):
        editors[window] = edit
        deadline = time.monotonic() + 2
        while api.foreground() != window and time.monotonic() < deadline:
            pump()
        api.session()
        owner = (api.thread(), os.getpid())
        if (api._owner(window) != owner or api._owner(edit) != owner or
                api.root(edit, 2) != window or api.foreground() != window):
            raise RuntimeError("smoke window did not receive foreground")
        focus(edit)  # SetFocus returns the previous HWND, which can be null.
        if focused() != edit:
            raise RuntimeError("cannot focus disposable edit")
        pump()
        identity = desktop.identity()
        # The compositor may not have published the first frame at creation.
        api._wait_frame(api.target())
        before = desktop.bounds()
        outer_before = api.outer_bounds(window)
        if os.environ.get("RUNNER_ENVIRONMENT") == "github-hosted":
            from cloudy_portable import windows_marker

            left, top, width, height = api.outer_bounds(edit)
            center = left + width // 2, top + height // 2
            pointer = api.pointer()

            def check_center():
                desktop.validate_guide_point(*center, identity=identity, expected_bounds=before)
                if (api.hit(w._Point(*center)) != edit or api.foreground() != window
                        or focused() != edit or api.pointer() != pointer):
                    raise AssertionError("Guide changed the disposable editor hit, focus or pointer")

            check_center()
            dismiss = windows_marker.show(*center)
            try:
                pump()
                check_center()
            finally:
                dismiss()
            check_center()

        # Exercise the actual request parser and dispatcher on the disposable
        # Win32 window. A native placement must never hit a visual planner.
        runner = Engine(desktop, visual=True, planner=Mock(spec_set=[]),
                        grab=Mock(side_effect=AssertionError("local request captured a frame")))
        def send_local(request):
            result = runner.run(request)
            if (result.outcome, result.actions, result.captures, result.calls) != ("sent", 1, 0, 0):
                raise RuntimeError("native request failed: " + result.text)
            pump()
        send_local("Put this window on the left")
        after = desktop.bounds()
        if (desktop.identity() != identity or after[2:] == before[2:] or
                api.outer_bounds(window)[2:] == outer_before[2:] or
                after != (area[0], area[1], area[2] // 2, area[3])):
            raise RuntimeError("disposable window resize or focus mismatch")
        send_local("Move the window to the right half of the screen")
        if (desktop.identity() != identity or
                desktop.bounds() != (area[0] + area[2] // 2, area[1], area[2] - area[2] // 2, area[3])):
            raise RuntimeError("right half or focus mismatch")
        right_half = desktop.bounds()
        send_local("Maximize the window")
        if not api.zoomed(window) or desktop.identity() != identity:
            raise RuntimeError("maximize or focus mismatch")
        send_local("Restore it")
        if api.zoomed(window) or desktop.identity() != identity or api._wait_frame(api.target(), right_half) != right_half:
            raise RuntimeError("restore or focus mismatch")
        buf = C.create_unicode_buffer(64)

        def expect_edit(text, caret):
            # Wait for the child to consume the input. Never re-send it.
            deadline = time.monotonic() + 1.5
            while time.monotonic() < deadline:
                pump()
                # Also used while the first SendInput call is returning,
                # inside an existing adapter operation.
                if tuple(api.target()) != identity:
                    raise RuntimeError("smoke target changed")
                count = get_text(edit, buf, len(buf))
                selection = send_message(edit, 0x00B0, 0, 0)  # EM_GETSEL on our own EDIT
                if count == len(text) and buf.value == text and selection == (caret | (caret << 16)):
                    return
            raise RuntimeError("disposable edit content or caret mismatch")

        send_local("Type Cloudy \u03a9")
        expect_edit("Cloudy \u03a9", 8)
        for caret in (7, 6):
            desktop.shortcut("left", expected="notes")
            expect_edit("Cloudy \u03a9", caret)
        desktop.type_text("!", expected="notes")
        expect_edit("Cloudy! \u03a9", 7)
        desktop.shortcut("backspace", expected="notes")
        expect_edit("Cloudy \u03a9", 6)
        desktop.shortcut("delete", expected="notes")
        expect_edit("Cloudy\u03a9", 6)

        # Both windows must be eligible as the same app. The production
        # per-scalar target comparison must reject the changed HWND itself.
        seed = "Untouched"
        with _editor_window(create, destroy, area, seed) as (other, second):
            editors[other] = second

            def switch_to(hwnd):
                control = editors[hwnd]
                api.session()
                if (api.foreground() not in editors or api._owner(hwnd) != owner or
                        api._owner(control) != owner or api.root(control, 2) != hwnd):
                    raise AssertionError("lost disposable foreground or ownership")
                # Same thread only. Never force another process to the front.
                activate(hwnd)
                focus(control)
                pump()
                if api.target().window != hwnd or focused() != control:
                    raise AssertionError("disposable editor switch failed")

            def check_documents():
                for control, text in ((edit, "CloudyA\u03a9"), (second, seed)):
                    if get_text(control, buf, len(buf)) != len(text) or buf.value != text:
                        raise AssertionError("interrupted request changed unexpected text")

            def after_prefix():
                # Wait for WM_CHAR and the caret, not an arbitrary delay.
                expect_edit("CloudyA\u03a9", 7)
                switch_to(other)

            switch_to(window)
            expect_edit("Cloudy\u03a9", 6)
            _interrupt_typing(runner, api, after_prefix)
            pump()
            if desktop.active() != "notes" or desktop.identity()[0] != other:
                raise AssertionError("second editor did not retain foreground")
            check_documents()
            switch_to(window)
            del editors[other]
            if desktop.identity() != identity:
                raise AssertionError("original editor identity changed")
            expect_edit("CloudyA\u03a9", 7)
            send_local("Type Z")
            expect_edit("CloudyAZ\u03a9", 8)
            if get_text(second, buf, len(buf)) != len(seed) or buf.value != seed:
                raise AssertionError("recovery reached the other editor")

            # One Left would land at the same caret. Observe all three real
            # SendInput batches, including each matching release.
            with patch.object(api, "inject", wraps=api.inject) as inject:
                result = runner.run("press left twice then right")
            if (result.outcome, result.actions, result.calls, result.captures) != ("sent", 3, 0, 0):
                raise AssertionError("counted arrow sequence did not run locally")
            batches = [(count, [(r.kind, r.key.vk, r.key.flags) for r in records])
                       for count, records, _ in (call.args for call in inject.call_args_list)]
            if batches != [(2, [(1, vk, w._EXTENDED), (1, vk, w._EXTENDED | w._UP)])
                           for vk in (0x25, 0x25, 0x27)]:
                raise AssertionError("expected separate Left, Left, Right key pairs")
            expect_edit("CloudyAZ\u03a9", 7)


if __name__ == "__main__":
    if sys.argv[1:] == ["--own-edit"]:
        try:
            _smoke_child()
        except Exception as exc:
            # The parent can see only a numeric exit code. Expose a fixture
            # line on the check page, never the request or window contents.
            import traceback
            sites = [str(number) for frame, number in traceback.walk_tb(exc.__traceback__)
                     if Path(frame.f_code.co_filename).name == "test_windows.py"]
            marker = ", ".join(sites[-3:])
            print(f"::error::Disposable Windows editor at test_windows.py lines {marker}", flush=True)
            raise
    else:
        unittest.main()

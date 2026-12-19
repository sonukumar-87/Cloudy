"""Offline protocol and adapter tests. Only the last test can open a window."""

from contextlib import nullcontext
import ctypes as ct
import importlib.util
import os
from pathlib import Path
import struct
import sys
import unittest
from unittest.mock import Mock, call, patch


# Load this single file in isolated mode, independently of package initialization.
_path = Path(__file__).resolve().parents[1] / "cloudy_portable" / "linux.py"
_spec = importlib.util.spec_from_file_location("_cloudy_linux_test", _path)
linux = importlib.util.module_from_spec(_spec)
with patch.object(ct, "CDLL", side_effect=AssertionError("native I/O on import")):
    _spec.loader.exec_module(linux)
    linux.Desktop()


class SessionTests(unittest.TestCase):
    def test_unsupported_sessions_cannot_launch_or_inject(self):
        desktop = linux.Desktop()
        for platform, session, display, extra, reason in (
            ("darwin", "x11", ":0", {}, "not-linux"),
            ("linux", "x11", ":0", {"WAYLAND_DISPLAY": "wayland-0"}, "wayland"),
            ("linux", "x11", ":0", {"WAYLAND_SOCKET": "3"}, "wayland"),
            ("linux", "", ":0", {}, "unknown-session"),
            ("linux", "tty", ":1", {}, "unknown-session"),
            ("linux", "x11", "", {}, "no-local-display"),
            ("linux", "x11", "host:1", {}, "no-local-display"),
            ("linux", "x11", ":0.1", {}, "no-local-display"),
        ):
            env = dict(extra, XDG_SESSION_TYPE=session, DISPLAY=display)
            with self.subTest(reason=reason), patch.object(sys, "platform", platform), \
                    patch.dict(os.environ, env, clear=True), patch.object(ct, "CDLL") as load:
                self.assertFalse(desktop.launch_only())
                self.assertEqual(set(desktop.doctor().values()), {reason})
                self.assertEqual(desktop.active(), "")
                for op in (desktop.identity, desktop.bounds, lambda: desktop.launch("terminal"),
                           lambda: desktop.type_text("a"), lambda: desktop.click(1, 1),
                           lambda: desktop.scroll(-1), lambda: desktop.shortcut("enter")):
                    with self.assertRaisesRegex(RuntimeError, reason):
                        op()
                load.assert_not_called()

    def test_native_wayland_allows_only_gio_launch_even_with_x_display(self):
        desktop = linux.Desktop()
        for extra in ({}, {"DISPLAY": ":0"}, {"WAYLAND_DISPLAY": "wayland-1", "DISPLAY": ":1"}):
            env = dict(extra, XDG_SESSION_TYPE="wayland")
            with self.subTest(extra=extra), patch.object(sys, "platform", "linux"), \
                    patch.dict(os.environ, env, clear=True), patch.object(linux, "_X11") as x11, \
                    patch.object(ct, "CDLL") as load:
                self.assertTrue(desktop.launch_only())
                load.assert_not_called()
                status = desktop.doctor()
                self.assertEqual(status.pop("launch"), "ok")
                self.assertEqual(set(status.values()), {"wayland"})
                self.assertEqual(desktop.active(), "")
                for op in (desktop.identity, desktop.bounds, lambda: desktop.type_text("a"),
                           lambda: desktop.click(1, 1), lambda: desktop.scroll(-1),
                           lambda: desktop.shortcut("enter")):
                    with self.assertRaisesRegex(RuntimeError, "wayland"):
                        op()
                with self.assertRaises(ValueError):
                    desktop.launch("editor --other")
                desktop.launch("terminal")
                desktop.launch("browser")
                gio = load.return_value
                gio.g_desktop_app_info_new.assert_called_once_with(b"org.gnome.Terminal.desktop")
                gio.g_app_info_get_default_for_uri_scheme.assert_called_once_with(b"https")
                self.assertEqual(gio.g_app_info_launch.call_count, 2)
                self.assertEqual(set(c.args[0] for c in load.call_args_list), {"libgio-2.0.so.0"})
                x11.assert_not_called()

    def test_wayland_missing_gio_never_attempts_x11(self):
        env = {"XDG_SESSION_TYPE": "wayland", "DISPLAY": ":0"}
        with patch.object(sys, "platform", "linux"), patch.dict(os.environ, env, clear=True), \
                patch.object(ct, "CDLL", side_effect=OSError), patch.object(linux, "_X11") as x11:
            desktop = linux.Desktop()
            self.assertEqual(desktop.doctor()["launch"], "missing-libgio-2.0.so.0")
            with self.assertRaisesRegex(RuntimeError, "missing-libgio"):
                desktop.launch("editor")
            x11.assert_not_called()

    def test_library_errors_are_fixed_and_sanitized(self):
        env = {"XDG_SESSION_TYPE": "x11", "DISPLAY": ":0.0"}
        with patch.object(sys, "platform", "linux"), patch.dict(os.environ, env, clear=True), \
                patch.object(ct, "CDLL", side_effect=OSError("private sentinel")):
            self.assertEqual(set(linux.Desktop().doctor().values()), {"missing-libxcb.so.1"})

    def test_validation_happens_before_io(self):
        desktop = linux.Desktop()
        with patch.object(linux, "_connect") as connect:
            for value in ("execute", "", "Chrome", "editor --args", "../firefox", "x;z", None, []):
                for op in (desktop.launch, desktop.shortcut):
                    with self.assertRaises(ValueError):
                        op(value)
            for value in (False, -1, 32768, "3", 1.0):
                with self.assertRaises(ValueError):
                    desktop.click(1, value)
            for amount in (True, 0, -101, 101, 1.0):
                with self.assertRaises(ValueError):
                    desktop.scroll(amount)
            for value in ("", "\0", "first\nsecond", "\t", "\x1b", "x" * 4097, False):
                with self.assertRaises(ValueError):
                    desktop.type_text(value)
            for app in ("terminal", "not-an-app", None, 0):
                with self.assertRaises(ValueError):
                    desktop.type_text("a", app)
            connect.assert_not_called()


def _property(data, kind, bits):
    return struct.pack("=BBHIIII12x", 1, bits, 0, (len(data) + 3) // 4, kind, 0,
                       len(data) * 8 // bits) + data


class FakeX(linux._X11):
    """Exercise real validation, translation and event packing over synthetic replies."""
    def __init__(self):
        self.conn = 11
        self.disconnect = Mock()
        self.active_atom = 101
        self.root = 42
        self.size = (1920, 1080)
        self.id_mask = 0xFFFF
        self.window = 0x10003
        self.focus = 0x10005
        self.parent = self.window
        self.wm_class = b"instance\0Firefox\0"
        self.viewable = True
        self.frame, self.control = 300, 0x10006
        self.children = {self.root: self.frame, self.frame: self.window, self.window: self.control}
        self.cursor = (70, 90)
        self.calls = []
        self.send = Mock(return_value=17)
        self.check = Mock(return_value=None)
        self.error = Mock(return_value=0)
        self.free = Mock()

    def _reply(self, name, *args):
        self.calls.append((name, args))
        if name == "get_property":
            _, xid, atom, kind, _, _ = args
            if (xid, atom, kind) == (self.root, self.active_atom, 33):
                return _property(struct.pack("=I", self.window), 33, 32)
            if (xid, atom, kind) == (self.window, 67, 31):
                return _property(self.wm_class, 31, 8)
        if name == "get_input_focus":
            return struct.pack("=8xI20x", self.focus)
        if name == "query_tree":
            return struct.pack("=8xII16x", self.root, self.parent)
        if name == "get_window_attributes":
            return struct.pack("=26xB5x", 2 if self.viewable else 0)
        if name == "get_geometry":
            return struct.pack("=8xIhhHH12x", self.root, 5, 8, 800, 600)
        if name == "translate_coordinates":
            src, dst, x, y = args
            if src == self.window and dst == self.root:
                return struct.pack("=xB6xIhh16x", 1, 0, -10, 20)
            if src == self.root:
                return struct.pack("=xB6xIhh16x", 1, self.children.get(dst, 0), x + 10, y - 20)
        if name == "query_pointer":
            return struct.pack("=xB14xhh12x", 1, *self.cursor)
        raise AssertionError((name, args))

    def events(self):
        result = []
        for invoke in self.send.call_args_list:
            conn, propagate, dest, mask, raw = invoke.args
            event = struct.unpack("=BBHIIIIhhhhHBx", raw)
            if (conn, propagate, dest, mask) != (self.conn, 0, event[5], 0):
                raise AssertionError("event was not directed solely to the target")
            result.append(event)
        return result


class SwitchingX(FakeX):
    """Change one ID while the last viewability reply is in flight."""

    def __init__(self, field, walk):
        super().__init__()
        self.field = field
        self.walk = walk

    def _reply(self, name, *args):
        reply = super()._reply(name, *args)
        if name == "get_window_attributes" and args == (self.window,):
            self.walk -= 1
            if self.walk == 0:
                setattr(self, self.field, getattr(self, self.field) + 1)
        return reply


class DesktopTests(unittest.TestCase):
    def setUp(self):
        self.desktop = linux.Desktop()
        self.x = FakeX()
        self.table = {"a": (38, 0), "A": (38, 1), "Tab": (23, 0), "+": (21, 1)}
        keyboard = nullcontext((self.table, Mock()))
        for name, value in (("_display", b":0"), ("_X11", self.x), ("_keyboard", keyboard)):
            replacement = patch.object(linux, name, return_value=value)
            replacement.start()
            self.addCleanup(replacement.stop)

    def test_x11_launch_still_requires_session(self):
        with patch.dict(os.environ, {"XDG_SESSION_TYPE": "x11"}, clear=True), \
                patch.object(linux, "_Launcher") as launcher:
            self.assertFalse(self.desktop.launch_only())
            self.desktop.launch("browser")
            launcher.return_value.launch.assert_called_once_with("browser")
            self.x.disconnect.assert_called_once_with(self.x.conn)

    def test_doctor_reports_independent_backends(self):
        with patch.object(linux, "_Launcher", side_effect=linux._Unavailable("launch-failed")):
            status = self.desktop.doctor()
            self.assertEqual(status["launch"], "launch-failed")
            self.assertEqual(status["type_text"], "ok")
            with patch.object(linux, "_keyboard", side_effect=linux._Unavailable("keyboard-busy")):
                status = self.desktop.doctor()
                self.assertEqual(status["shortcut"], "keyboard-busy")
                self.assertEqual(status["click"], "ok")
            self.x.active_atom = 0
            self.assertEqual(self.desktop.doctor()["identity"], "no-ewmh")
        self.x.send.assert_not_called()

    def test_identity_is_immutable_and_distinguishes_window_and_focus(self):
        before = self.desktop.identity()
        self.assertIs(type(before), tuple)
        self.assertEqual(before, ("firefox", self.x.window, self.x.focus))
        self.assertEqual(self.desktop.active(), "firefox")
        self.assertEqual(self.desktop.identity(), before)
        self.x.focus += 1
        self.assertNotEqual(self.desktop.identity(), before)
        self.x.focus -= 1
        self.x.window += 1
        self.x.parent = self.x.window
        self.assertNotEqual(self.desktop.identity(), before)
        self.assertEqual(self.desktop.bounds(), (-10, 20, 800, 600))
        self.assertTrue(all(args[2] in (67, 101) for op, args in self.x.calls if op == "get_property"))

    def test_unstable_foreground_is_not_reported(self):
        for field in ("focus", "window"):
            for read, walk in ((self.desktop.active, 1), (self.desktop.identity, 1),
                               (self.desktop.bounds, 2)):
                x = SwitchingX(field, walk)
                with self.subTest(field=field, read=read.__name__), patch.object(linux, "_X11", return_value=x):
                    if read == self.desktop.active:
                        self.assertEqual(read(), "")
                    else:
                        with self.assertRaisesRegex(RuntimeError, "^target-changed$"):
                            read()
                    x.send.assert_not_called()
                    x.disconnect.assert_called_once_with(x.conn)

    def test_switch_during_final_validation_stops_before_the_pair(self):
        for field in ("focus", "window"):
            for action, args, completed in (
                ("shortcut", ("tab", "firefox"), 0),
                ("click", (70, 90, "browser"), 0),
                ("type_text", ("aa", "browser"), 1),
                ("scroll", (2, "firefox"), 1),
            ):
                # Initial pin, then one validation per pair. On the final walk
                # the old ancestor is still viewable after the focus switch.
                x = SwitchingX(field, 2 + completed)
                with self.subTest(field=field, action=action), patch.object(linux, "_X11", return_value=x):
                    with self.assertRaisesRegex(RuntimeError, "^target-changed$"):
                        getattr(self.desktop, action)(*args)
                    self.assertEqual(len(x.events()), completed * 2)
                    x.disconnect.assert_called_once_with(x.conn)

    def test_unknown_or_ambiguous_targets_fail_closed_even_without_expected(self):
        for field, invalid in (
            ("wm_class", b"Firefox\0xterm\0"), ("wm_class", b"i\0FakeFirefox\0"),
            ("wm_class", b"i\0Firefox"), ("wm_class", b"i\0Firefox\0extra\0"),
            ("wm_class", b"i\0Gnome-terminal\0"), ("focus", 1), ("focus", 0),
            ("focus", 0x20001), ("parent", self.x.root), ("viewable", False), ("window", 0),
        ):
            with self.subTest(field=field, invalid=invalid), patch.object(self.x, field, invalid):
                self.assertEqual(self.desktop.active(), "")
                for op in (self.desktop.identity, self.desktop.bounds, lambda: self.desktop.type_text("a")):
                    with self.assertRaises(RuntimeError):
                        op()
        self.x.send.assert_not_called()

    def test_expected_is_enforced_for_all_inputs(self):
        for action in (lambda: self.desktop.shortcut("enter", "chrome"),
                       lambda: self.desktop.type_text("a", "editor"),
                       lambda: self.desktop.click(40, 50, "edge"),
                       lambda: self.desktop.scroll(1, "notes")):
            with self.assertRaisesRegex(RuntimeError, "wrong-app"):
                action()
        self.x.send.assert_not_called()
        self.desktop.type_text("aA", "browser")
        self.assertEqual([(e[0], e[1], e[5], e[11]) for e in self.x.events()],
                         [(kind, 38, self.x.focus, mod) for mod in (0, 1) for kind in (2, 3)])

    def test_shortcuts_are_fixed_and_shift_is_preserved(self):
        self.desktop.shortcut("previous_tab", "firefox")
        self.desktop.shortcut("zoom_in")
        self.assertEqual([(e[1], e[11]) for e in self.x.events()[::2]], [(23, 5), (21, 5)])

    def test_entire_text_preflight_and_stop_on_focus_change(self):
        with self.assertRaisesRegex(RuntimeError, "unmapped-key"):
            self.desktop.type_text("a☃")
        self.x.send.assert_not_called()
        self.x.send.side_effect = lambda *_: setattr(self.x, "focus", self.x.window)
        with self.assertRaisesRegex(RuntimeError, "target-changed"):
            self.desktop.type_text("aa", "firefox")
        self.assertEqual([event[5] for event in self.x.events()], [0x10005, 0x10005])
        self.assertEqual(self.x.disconnect.call_count, 2)

    def test_click_translates_and_scroll_uses_pointer_in_both_directions(self):
        self.desktop.click(100, 40, "browser")
        self.desktop.scroll(2, "firefox")
        self.desktop.scroll(-1)
        events = self.x.events()
        self.assertEqual(events[0][5:11], (self.x.control, 0, 100, 40, 110, 20))
        self.assertEqual(events[2][7:11], (70, 90, 80, 70))
        self.assertEqual([(e[0], e[1], e[11]) for e in events],
                         [(4, 1, 0), (5, 1, 256), (4, 4, 0), (5, 4, 2048),
                          (4, 4, 0), (5, 4, 2048), (4, 5, 0), (5, 5, 4096)])

    def test_off_window_covered_or_foreign_child(self):
        for pos in ((790, 40), (40, 620), (50, 19)):
            with self.assertRaisesRegex(RuntimeError, "outside-window"):
                self.desktop.click(*pos)
        for parent in (self.x.root, self.x.window):
            with patch.dict(self.x.children, {parent: 0x40001}):
                with self.assertRaisesRegex(RuntimeError, "obscured-window"):
                    self.desktop.click(40, 40)
        self.x.cursor = (1200, 800)
        with self.assertRaises(RuntimeError):
            self.desktop.scroll(1)
        self.x.send.assert_not_called()

    def test_no_retarget_during_scroll_or_after_protocol_error(self):
        self.x.send.side_effect = lambda *_: setattr(self.x, "cursor", (71, 91))
        with self.assertRaisesRegex(RuntimeError, "pointer-moved"):
            self.desktop.scroll(2)
        self.assertEqual(len(self.x.events()), 2)
        self.x.check.return_value = 55
        with self.assertRaisesRegex(RuntimeError, "event-failed"):
            self.desktop.type_text("aa")
        self.x.free.assert_called_once_with(55)
        self.assertEqual(len(self.x.events()), 3)


class LibraryTests(unittest.TestCase):
    def test_launcher_uses_default_or_fixed_ids_and_no_files(self):
        gio = Mock()
        with patch.object(linux, "_library", return_value=gio):
            launcher = linux._Launcher()
            gio.g_app_info_get_default_for_uri_scheme.return_value = 1
            gio.g_desktop_app_info_new.side_effect = [None, 2, 3]
            launcher.launch("browser")
            launcher.launch("editor")
            gio.g_app_info_launch.return_value = 0
            with self.assertRaisesRegex(RuntimeError, "launch-failed"):
                launcher.launch("terminal")
            gio.g_app_info_get_default_for_uri_scheme.assert_called_once_with(b"https")
            self.assertEqual(gio.g_desktop_app_info_new.call_args_list, [
                call(b"org.gnome.TextEditor.desktop"), call(b"org.gnome.gedit.desktop"),
                call(b"org.gnome.Terminal.desktop")])
            self.assertEqual(gio.g_app_info_launch.call_args_list,
                             [call(i, None, None, None) for i in (1, 2, 3)])
            self.assertEqual(gio.g_object_unref.call_args_list, [call(i) for i in (1, 2, 3)])

    def test_repeat_launch_resolves_each_handler_once_without_assuming_focus(self):
        for session in ("x11", "wayland"):
            x, gio = FakeX(), Mock()
            env = {"XDG_SESSION_TYPE": session, "DISPLAY": ":0"}
            gio.g_app_info_get_default_for_uri_scheme.side_effect = [11, 12, 13]
            gio.g_app_info_launch.side_effect = [1, 0, 1]
            with self.subTest(session=session), patch.object(sys, "platform", "linux"), \
                    patch.dict(os.environ, env, clear=True), patch.object(linux, "_X11", return_value=x) as connect, \
                    patch.object(linux, "_library", return_value=gio):
                desktop = linux.Desktop()
                desktop.launch("browser")
                with self.assertRaisesRegex(RuntimeError, "^launch-failed$"):
                    desktop.launch("browser")
                desktop.launch("browser")
                self.assertEqual(gio.g_app_info_get_default_for_uri_scheme.call_args_list, [call(b"https")] * 3)
                self.assertEqual(gio.g_app_info_launch.call_args_list,
                                 [call(entry, None, None, None) for entry in (11, 12, 13)])
                self.assertEqual(gio.g_object_unref.call_args_list, [call(11), call(12), call(13)])
                self.assertEqual(connect.call_count, 3 if session == "x11" else 0)
                self.assertEqual(x.disconnect.call_count, connect.call_count)
                self.assertEqual(x.calls, [])
                x.send.assert_not_called()

    def test_missing_application_does_not_launch(self):
        gio = Mock()
        gio.g_desktop_app_info_new.return_value = None
        with patch.object(linux, "_library", return_value=gio):
            with self.assertRaisesRegex(RuntimeError, "app-unavailable"):
                linux._Launcher().launch("files")
        gio.g_app_info_launch.assert_not_called()

    @staticmethod
    def keyboard_library():
        lib = Mock()
        lib.xkb_x11_get_core_keyboard_device_id.return_value = 3
        lib.xkb_state_serialize_layout.return_value = 1
        lib.xkb_state_serialize_mods.return_value = 16
        lib.xkb_keysym_to_utf32.side_effect = lambda sym: sym

        def sym_for_code(_, code):
            shift = lib.xkb_state_update_mask.call_args.args[1]
            return {38: ord("A" if shift else "a"), 23: 0xFF09, 24: 0xFFB1}.get(code, 0)

        lib.xkb_state_key_get_one_sym.side_effect = sym_for_code
        return lib

    def test_one_map_per_action_and_a_fresh_state_for_every_pair(self):
        x, lib = FakeX(), self.keyboard_library()
        lib.xkb_x11_state_new_from_device.side_effect = range(10, 16)
        with patch.object(linux, "_display", return_value=b":0"), patch.object(linux, "_X11", return_value=x), \
                patch.object(linux, "_library", return_value=lib):
            desktop = linux.Desktop()
            desktop.type_text("aaA", "firefox")
            lib.xkb_state_serialize_layout.return_value = 0
            desktop.shortcut("previous_tab", "firefox")
        self.assertEqual([(e[0], e[1], e[11]) for e in x.events()],
                         [(kind, code, state) for code, state in ((38, 8208), (38, 8208), (38, 8209), (23, 21))
                          for kind in (2, 3)])
        self.assertEqual(lib.xkb_x11_keymap_new_from_device.call_count, 2)
        self.assertEqual(lib.xkb_keymap_unref.call_count, 2)
        self.assertCountEqual(lib.xkb_state_unref.call_args_list, [call(i) for i in range(10, 16)])
        self.assertEqual(x.disconnect.call_count, 2)

    def test_keyboard_change_during_preflight_blocks_the_first_shortcut(self):
        x, lib = FakeX(), self.keyboard_library()
        lib.xkb_state_serialize_layout.side_effect = [1, 2]
        with patch.object(linux, "_display", return_value=b":0"), patch.object(linux, "_X11", return_value=x), \
                patch.object(linux, "_library", return_value=lib):
            with self.assertRaisesRegex(RuntimeError, "^keyboard-changed$"):
                linux.Desktop().shortcut("tab", "firefox")
        x.send.assert_not_called()
        x.disconnect.assert_called_once_with(x.conn)

    def test_keyboard_drift_stops_repeated_text_without_replaying_the_prefix(self):
        for api, new_value, reason in (
            ("xkb_state_serialize_layout", 2, "keyboard-changed"),
            ("xkb_state_serialize_mods", 0, "keyboard-changed"),
            ("xkb_state_serialize_mods", 4, "keyboard-busy"),
            ("xkb_x11_state_new_from_device", None, "xkb-unavailable"),
        ):
            x, lib = FakeX(), self.keyboard_library()

            def change_after_release(*args):
                if args[-1][0] == 3:
                    getattr(lib, api).return_value = new_value
                return 17

            x.send.side_effect = change_after_release
            with self.subTest(api=api, value=new_value), patch.object(linux, "_display", return_value=b":0"), \
                    patch.object(linux, "_X11", return_value=x), patch.object(linux, "_library", return_value=lib):
                with self.assertRaisesRegex(RuntimeError, "^" + reason + "$"):
                    linux.Desktop().type_text("aaa", "browser")
                self.assertEqual([(e[0], e[1], e[11]) for e in x.events()], [(2, 38, 8208), (3, 38, 8208)])
                self.assertEqual(lib.xkb_state_unref.call_count, 2 if new_value is None else 3)
                lib.xkb_keymap_unref.assert_called_once()
                lib.xkb_context_unref.assert_called_once()
                x.disconnect.assert_called_once_with(x.conn)

    def test_keyboard_uses_current_group_and_releases_all_handles(self):
        lib = self.keyboard_library()
        with patch.object(linux, "_library", return_value=lib):
            with linux._keyboard(11) as (table, _):
                self.assertEqual(table, {"a": (38, 8208), "A": (38, 8209), "Tab": (23, 8208)})
            lib.xkb_state_serialize_mods.return_value = 4
            with self.assertRaisesRegex(RuntimeError, "keyboard-busy"), linux._keyboard(11):
                self.fail("busy keyboard was accepted")
        for kind in ("state", "keymap", "context"):
            self.assertEqual(getattr(lib, "xkb_" + kind + "_unref").call_count, 2)

    def test_server_side_xwayland_detection_closes_connection(self):
        lib = Mock()
        lib.xcb_connection_has_error.return_value = 0
        setup = ct.create_string_buffer(40)
        screen = (ct.c_uint32 * 10)(42)
        lib.xcb_get_setup.return_value = ct.addressof(setup)
        lib.xcb_setup_roots_iterator.return_value = linux._Screens(screen, 1, 0)
        reply = ct.create_string_buffer(struct.pack("=8xB23x", 1))
        lib.xcb_query_extension_reply.return_value = ct.addressof(reply)
        with patch.object(ct, "CDLL", return_value=lib):
            with self.assertRaisesRegex(RuntimeError, "wayland"):
                linux._X11(b":0")
        lib.xcb_disconnect.assert_called_once_with(lib.xcb_connect.return_value)
        lib.free.assert_called_once_with(ct.addressof(reply))


@unittest.skipUnless(sys.platform == "linux" and os.environ.get("CLOUDY_PORT_SMOKE") == "1",
                     "requires explicit opt-in on a disposable native X11 desktop")
class LinuxSmoke(unittest.TestCase):
    def test_only_this_tk_window_receives_events(self):
        import secrets
        import time
        import tkinter as tk

        class Fixture(tk.Tk):
            def readprofile(self, *args):
                pass  # Do not source an existing Tk profile.

        with linux._connect() as x:
            self.assertTrue(x.active_atom, "Smoke test requires an EWMH window manager")
        name = "CloudySmoke" + secrets.token_hex(12)
        root = Fixture(className=name)
        self.addCleanup(root.destroy)
        root.geometry("340x90")
        entry = tk.Entry(root, exportselection=False)
        entry.pack(fill="both", expand=True)
        clicks = []
        entry.bind("<Button-1>", lambda _: clicks.append(True))
        root.update()
        entry.focus_set()  # local focus only, never force focus or activate another app
        desktop = linux.Desktop()
        own_ids = {root.winfo_id(), entry.winfo_id()}
        with linux._connect() as x:
            tree = x._reply("query_tree", root.winfo_id())
            wrapper = struct.unpack_from("=I", tree, 12)[0]
        own_ids.add(wrapper)
        original = linux._X11.pair

        def only_fixture(connection, destination, *args):
            self.assertIn(destination, own_ids)
            return original(connection, destination, *args)

        with patch.dict(linux._CLASSES, {name.lower().encode(): "editor"}, clear=True), \
                patch.object(linux._X11, "pair", only_fixture):
            deadline = time.monotonic() + 3
            while desktop.active() != "editor" and time.monotonic() < deadline:
                root.update()
                time.sleep(0.02)
            self.assertEqual(desktop.active(), "editor", "Disposable window did not gain focus")
            _, window, focus = desktop.identity()
            self.assertIn(window, own_ids)
            self.assertIn(focus, own_ids)
            left, top, w, h = desktop.bounds()
            desktop.click(left + w // 2, top + h // 2, "editor")
            root.update()
            self.assertEqual(clicks, [True])
            desktop.type_text("aa", "editor")
            root.update()
            self.assertEqual(entry.get(), "aa")
            for remaining in ("a", ""):
                desktop.shortcut("backspace", "editor")
                root.update()
                self.assertEqual(entry.get(), remaining)

"""Offline ring geometry and XCB checks, plus one opt-in disposable Xvfb test."""

import ctypes as ct
import os
from pathlib import Path
import socket
import struct
import sys
import unittest
from unittest.mock import Mock, call, patch

with patch.object(sys, "path", [str(Path(__file__).resolve().parents[1]), *sys.path]), \
        patch.object(ct, "CDLL", side_effect=AssertionError("desktop access on import")):
    from cloudy_portable import linux, linux_marker as marker


class MarkerTests(unittest.TestCase):
    def setUp(self):
        self.lib = lib = Mock()
        self.server = server = Mock(conn=7, root=42, size=(800, 600))
        server.check.return_value = None
        server.error.return_value = 0
        server.requests = {}
        server.monitors.return_value = []
        self.replies = {
            "query_extension": struct.pack("=8xB23x", 1),
            "shape_query_version": struct.pack("=8xHH20x", 1, 1),
            "shape_get_rectangles": bytes(32),
            "get_window_attributes": struct.pack("=28xI", 81),
            "query_pointer": struct.pack("=xB14xhh12x", 1, 144, 99),
        }

        def reply(name, *args):
            if name == "alloc_color":
                self.assertEqual(args[0], 81)
                pixel = int.from_bytes(bytes(channel // 257 for channel in args[1:]), "big")
                return struct.pack("=16xI12x", pixel)
            return self.replies[name]

        server._reply.side_effect = reply
        lib.xcb_generate_id.side_effect = [91, 92]
        for item in (patch.object(sys, "platform", "linux"),
                     patch.dict(os.environ, {"XDG_SESSION_TYPE": "x11", "DISPLAY": ":1"}, clear=True),
                     patch.object(linux, "_X11", return_value=server),
                     patch.object(marker, "_library", return_value=lib)):
            item.start()
            self.addCleanup(item.stop)

    def test_both_visible_strokes_have_empty_input_shapes_before_mapping(self):
        close = marker.show(200, 120)
        self.addCleanup(close)
        self.server.disconnect.assert_not_called()
        windows = self.lib.xcb_create_window_checked.call_args_list
        self.assertEqual([c.args[2:10] for c in windows],
                         [(91, 42, 174, 94, 53, 53, 0, 1), (92, 91, 0, 0, 53, 53, 0, 1)])
        for item in windows:
            self.assertEqual(item.args[10:12], (0, 514))  # inherited visual, background and override-redirect
            self.assertEqual(item.args[12][1], 1)
        self.assertNotEqual(windows[0].args[12][0], windows[1].args[12][0])
        shapes = self.lib.xcb_shape_rectangles_checked.call_args_list
        self.assertEqual(len(shapes), 4)
        for wid, inner, outer in ((91, 17, 26), (92, 19, 24)):
            by_kind = {c.args[2]: c.args for c in shapes if c.args[4] == wid}
            self.assertEqual(by_kind[2], (7, 0, 2, 0, wid, 0, 0, 0, None))
            _, op, _, _, _, dx, dy, count, rects = by_kind[0]
            self.assertEqual((op, dx, dy, count), (0, 0, 0, len(rects)))
            pixels = {(col, row) for r in rects for row in range(r.y, r.y + r.height)
                      for col in range(r.x, r.x + r.width)}
            self.assertEqual(pixels, {(x, y) for x in range(53) for y in range(53)
                                      if (inner + .5)**2 < (x - 26)**2 + (y - 26)**2 < (outer + .5)**2})
        calls = [name for name, _, _ in self.lib.method_calls if name.endswith("_checked")]
        self.assertEqual(calls[-2:], ["xcb_map_window_checked"] * 2)
        self.assertEqual(self.lib.xcb_map_window_checked.call_args_list, [call(7, 92), call(7, 91)])
        self.assertFalse(any(c.args[0] == "query_pointer" for c in self.server._reply.call_args_list))
        close()
        close()
        self.lib.xcb_destroy_window_checked.assert_called_once_with(7, 91)
        self.server.disconnect.assert_called_once_with(7)

    def test_cursor_and_clipped_corner_stay_centered_on_the_requested_pixel(self):
        for point, origin in (((None, None), (118, 73)), ((0, 0), (-26, -26)), ((799, 599), (773, 573))):
            with self.subTest(point=point):
                self.lib.xcb_generate_id.side_effect = [91, 92]
                self.lib.xcb_create_window_checked.reset_mock()
                marker.show(*point)()
                self.assertEqual(self.lib.xcb_create_window_checked.call_args_list[0].args[4:6], origin)
        self.server.send.assert_not_called()

    def test_bad_points_and_wayland_never_open_a_display(self):
        with patch.object(linux, "_X11") as opened:
            for point in ((True, 3), (1.0, 2), (None, 2), (2, None)):
                with self.assertRaises(ValueError):
                    marker.show(*point)
            # A valid Guide surface may extend past the root screen. Fail
            # like other unavailable overlays so the text guidance survives.
            for point in ((-1, 0), (0, 32768)):
                with self.assertRaisesRegex(RuntimeError, "outside-screen"):
                    marker.show(*point)
            for env in ({"XDG_SESSION_TYPE": "wayland"}, {"WAYLAND_DISPLAY": "wayland-0"}, {"WAYLAND_SOCKET": "5"}):
                with patch.dict(os.environ, env), self.assertRaisesRegex(RuntimeError, "wayland"):
                    marker.show(None, None)
            opened.assert_not_called()
        with patch.object(linux, "_X11", side_effect=linux._Unavailable("wayland")), self.assertRaises(RuntimeError):
            marker.show(20, 30)
        self.lib.xcb_create_window_checked.assert_not_called()

    def test_gap_between_displays_is_not_a_visible_pixel(self):
        self.server.monitors.return_value = [((0, 0, 450, 600), True), ((450, 120, 350, 480), False)]
        with self.assertRaisesRegex(RuntimeError, "outside-screen"):
            marker.show(450, 119)
        self.lib.xcb_create_window_checked.assert_not_called()
        marker.show(450, 120)()
        self.assertEqual(self.lib.xcb_create_window_checked.call_args_list[0].args[4:6], (424, 94))

    def test_unavailable_shape_failed_mask_or_outside_screen_never_maps(self):
        for name, value in (("query_extension", bytes(32)), ("shape_query_version", struct.pack("=8xHH20x", 1, 0)),
                            ("shape_get_rectangles", struct.pack("=4xII20x", 2, 1)), ("query_pointer", bytes(32))):
            with self.subTest(name=name), patch.dict(self.replies, {name: value}), self.assertRaises(RuntimeError):
                self.lib.xcb_generate_id.side_effect = [91, 92]
                marker.show(None, None)
        with self.assertRaises(RuntimeError):
            marker.show(800, 0)
        self.lib.xcb_generate_id.side_effect = [91, 92]
        self.server.check.side_effect = [None, 55]
        with self.assertRaises(RuntimeError):
            marker.show(1, 1)
        self.server.free.assert_called_once_with(55)
        self.lib.xcb_map_window_checked.assert_not_called()
        self.assertEqual(self.server.disconnect.call_count, 6)


@unittest.skipUnless(sys.platform == "linux" and os.environ.get("CLOUDY_PORT_SMOKE") == "1",
                     "requires opt-in on a disposable Xvfb display")
class MarkerSmoke(unittest.TestCase):
    def test_visible_at_target_and_transparent_to_the_stationary_pointer(self):
        # Require xvfb-run's private authority and verify the actual server
        # before inspecting even a single pixel. No pointer motion or clicks.
        self.assertIn("xvfb-run.", os.environ.get("XAUTHORITY", ""))
        with linux._connect() as obs:
            core = linux._library("libxcb.so.1")
            fd = linux._bind(core, "xcb_get_file_descriptor", ct.c_int, linux._P)(obs.conn)
            with socket.fromfd(fd, socket.AF_UNIX, socket.SOCK_STREAM) as peer:
                pid, = struct.unpack_from("=i", peer.getsockopt(socket.SOL_SOCKET, socket.SO_PEERCRED, 12))
            self.assertEqual(Path(f"/proc/{pid}/comm").read_text().strip(), "Xvfb")

            def data(name, *args):
                request, reply = obs.requests[name]
                ptr = reply(obs.conn, request(obs.conn, *args), None)
                self.assertTrue(ptr)
                try:
                    n = linux._U.from_address(ptr + 4).value
                    return struct.unpack("=" + "I" * n, ct.string_at(ptr + 32, n * 4))
                finally:
                    obs.free(ptr)

            obs.requests["get_image"] = (
                linux._bind(core, "xcb_get_image", linux._Cookie, linux._P, linux._B, linux._U,
                            linux._S, linux._S, ct.c_uint16, ct.c_uint16, linux._U),
                linux._bind(core, "xcb_get_image_reply", linux._P, linux._P, linux._Cookie, linux._P))

            def pixel(x, y):
                color, = data("get_image", 2, obs.root, x, y, 1, 1, 0xFFFFFF)
                return color & 0xFFFFFF

            def state():
                pointer = obs._reply("query_pointer", obs.root)
                return obs._id("get_input_focus"), struct.unpack_from("=Ihh", pointer, 12)

            before = state()
            _, px, py = before[1]
            original = set(data("query_tree", obs.root))
            for offset in (0, 22, 26):
                cx = px - offset
                center = pixel(cx, py)
                dismiss = marker.show(cx, py) if offset else marker.show(None, None)
                try:
                    window, = set(data("query_tree", obs.root)) - original
                    self.assertEqual(obs.bounds(window), (cx - 26, py - 26, 53, 53))
                    self.assertEqual(obs._reply("get_window_attributes", window)[26:28], bytes((2, 1)))
                    self.assertEqual(pixel(cx, py), center)
                    self.assertEqual(pixel(cx + 22, py), 0x92FFE0)
                    self.assertEqual(pixel(cx + 26, py), 0x282052)
                    self.assertEqual(state(), before)  # same focus, underlying child and pointer at all three radii
                finally:
                    dismiss()
                    dismiss()
                self.assertEqual(set(data("query_tree", obs.root)), original)
                self.assertEqual(state(), before)

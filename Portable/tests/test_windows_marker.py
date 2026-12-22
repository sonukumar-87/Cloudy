"""Offline Guide marker tests and one opt-in, hosted Win32 compositor check."""

from contextlib import ExitStack, contextmanager, nullcontext
import ctypes as C
import os
from pathlib import Path
import struct
import sys
import unittest
from unittest.mock import Mock, call, patch

with patch.object(sys, "path", [str(Path(__file__).resolve().parents[1]), *sys.path]):
    from cloudy_portable import windows_marker as marker

win = marker.win


class MarkerTests(unittest.TestCase):
    def setUp(self):
        self.api = Mock(spec=["session", "pixels", "pointer", "position_window", "visible", "outer_bounds"])
        self.user = Mock(spec=["MonitorFromPoint", "CreateWindowExW", "UpdateLayeredWindow", "DestroyWindow"])
        self.gdi = Mock(spec=["CreateCompatibleDC", "CreateDIBSection", "SelectObject", "DeleteObject", "DeleteDC"])
        self.api.pixels.side_effect = nullcontext
        self.api.pointer.return_value = (-43, 7)
        self.hwnd = C.c_void_p(0x100000015).value
        self.user.CreateWindowExW.return_value = self.hwnd
        self.api.outer_bounds.side_effect = lambda hwnd: self.user.CreateWindowExW.call_args.args[4:8]
        self.gdi.CreateCompatibleDC.return_value = 10
        self.gdi.SelectObject.return_value = 12
        self.bits = C.create_string_buffer(53 * 53 * 4)

        def dib(dc, header, mode, bits, section, offset):
            self.assertEqual(struct.unpack("<IiiHHIIiiII", header), (40, 53, -53, 1, 32, 0, 0, 0, 0, 0, 0))
            bits._obj.value = C.addressof(self.bits)
            return 11

        self.gdi.CreateDIBSection.side_effect = dib
        for p in (patch.object(sys, "platform", "win32"), patch.object(win, "_Win32", return_value=self.api),
                  patch.object(win, "_dll", side_effect={"user32": self.user, "gdi32": self.gdi}.__getitem__)):
            p.start()
            self.addCleanup(p.stop)

    def test_negative_origin_exact_center_and_premultiplied_two_tone_ring(self):
        dismiss = marker.show(-907, -52)
        self.api.pointer.assert_not_called()
        point, mode = self.user.MonitorFromPoint.call_args.args
        self.assertEqual((point.x, point.y, mode), (-907, -52, 0))
        style, cls, _, popup, *rest = self.user.CreateWindowExW.call_args.args
        self.assertEqual((style, cls, popup), (0x080800A0, "STATIC", 0x80000000))
        self.assertEqual(rest[:4], [-933, -78, 53, 53])
        hwnd, _, dest, size, dc, src, _, blend, mode = self.user.UpdateLayeredWindow.call_args.args
        self.assertEqual((hwnd, dc, bytes(blend._obj), mode), (self.hwnd, 10, b"\0\0\xff\1", 2))
        self.assertEqual([(p._obj.x, p._obj.y) for p in (dest, size, src)], [(-933, -78), (53, 53), (0, 0)])
        self.api.position_window.assert_called_once_with(self.hwnd, -1, 0, 0, 0, 0, 0x53)
        pixels = list(struct.iter_unpack("4B", self.bits.raw))
        center = len(pixels) // 2
        self.assertEqual(pixels[0], (0, 0, 0, 0))
        self.assertEqual(pixels[center], (0, 0, 0, 0))
        self.assertEqual(pixels[center + 22], (220, 252, 156, 255))
        self.assertEqual(pixels[center + 25], (96, 36, 42, 255))
        self.assertEqual(pixels, pixels[::-1])
        self.assertTrue(any(0 < a < 255 for _, _, _, a in pixels))
        self.assertTrue(all(max(b, g, r) <= a for b, g, r, a in pixels))
        self.assertEqual(self.gdi.method_calls[-3:],
                         [call.SelectObject(10, 12), call.DeleteObject(11), call.DeleteDC(10)])
        self.user.DestroyWindow.assert_not_called()
        dismiss()
        dismiss()
        self.user.DestroyWindow.assert_called_once_with(self.hwnd)

    def test_cursor_sampled_once_and_never_clamped_to_primary(self):
        dismiss = marker.show(None, None)
        self.api.pointer.assert_called_once_with()
        self.assertEqual(self.user.CreateWindowExW.call_args.args[4:8], (-69, -19, 53, 53))
        dismiss()
        self.user.MonitorFromPoint.return_value = None
        with self.assertRaises(RuntimeError):
            marker.show(10, -100)
        self.user.CreateWindowExW.assert_called_once()

    def test_invalid_or_unsupported_never_creates_a_window(self):
        for point in ((None, 2), (1, None), (True, 1), (1, 1.0), (2**31, 0), (0, -2**31 - 1)):
            with self.subTest(point=point), self.assertRaises(ValueError):
                marker.show(*point)
        with patch.object(sys, "platform", "linux"), self.assertRaises(RuntimeError):
            marker.show(None, None)
        self.api.session.assert_not_called()
        self.user.CreateWindowExW.assert_not_called()

    def test_failed_render_releases_bitmap_dc_and_hidden_window(self):
        self.user.UpdateLayeredWindow.return_value = 0
        with self.assertRaises(RuntimeError):
            marker.show(10, 10)
        self.api.position_window.assert_not_called()
        self.gdi.DeleteObject.assert_called_once_with(11)
        self.gdi.DeleteDC.assert_called_once_with(10)
        self.user.DestroyWindow.assert_called_once_with(self.hwnd)

    def test_missing_pixel_buffer_never_draws_or_shows_a_window(self):
        self.gdi.CreateDIBSection.side_effect = None
        self.gdi.CreateDIBSection.return_value = 11
        with patch.object(C, "memmove", side_effect=AssertionError("missing DIB")), self.assertRaises(RuntimeError):
            marker.show(10, 10)
        self.gdi.DeleteObject.assert_called_once_with(11)
        self.gdi.DeleteDC.assert_called_once_with(10)
        self.user.UpdateLayeredWindow.assert_not_called()
        self.api.position_window.assert_not_called()
        self.user.DestroyWindow.assert_called_once_with(self.hwnd)

    def test_cleanup_after_dpi_restore_failure_and_wrong_physical_placement(self):
        @contextmanager
        def failed_restore():
            yield
            raise OSError("fixture")

        self.api.pixels.side_effect = failed_restore
        with self.assertRaisesRegex(RuntimeError, "^Windows marker unavailable$"):
            marker.show(10, 10)
        self.api.pixels.side_effect = nullcontext
        self.api.outer_bounds.side_effect = lambda hwnd: (0, 0, 53, 53)
        with self.assertRaises(RuntimeError):
            marker.show(10, 10)
        self.assertEqual(self.user.DestroyWindow.call_args_list, [call(self.hwnd)] * 2)


_HOSTED = (sys.platform == "win32" and os.getenv("CLOUDY_PORT_SMOKE") == "1"
           and os.getenv("RUNNER_ENVIRONMENT") == "github-hosted")


@unittest.skipUnless(_HOSTED, "requires explicit opt-in on disposable hosted Windows")
class MarkerSmoke(unittest.TestCase):
    def test_layered_ring_over_our_button_without_input(self):
        api = win._Win32()
        api.session()
        u, g = win._dll("user32"), win._dll("gdi32")
        p, i, d, s = win._P, win._I, win._D, win._S
        create = win._bind(u, "CreateWindowExW", p, d, s, s, d, i, i, i, i, p, p, p, p)
        destroy = win._bind(u, "DestroyWindow", i, p)
        exists = win._bind(u, "IsWindow", i, p)
        update = win._bind(u, "UpdateWindow", i, p)
        flush = win._bind(win._dll("dwmapi"), "DwmFlush", i)
        get_dc = win._bind(u, "GetDC", p, p)
        release = win._bind(u, "ReleaseDC", i, p, p)
        memory = win._bind(g, "CreateCompatibleDC", p, p)
        bitmap = win._bind(g, "CreateCompatibleBitmap", p, p, i, i)
        select = win._bind(g, "SelectObject", p, p, p)
        blit = win._bind(g, "BitBlt", i, p, i, i, i, i, p, i, i, d)
        pixel = win._bind(g, "GetPixel", d, p, i, i)

        def focus():
            state = win._GUI(C.sizeof(win._GUI))
            self.assertTrue(api.gui(0, C.byref(state)))
            return api.foreground(), state.active, state.focus, api.pointer()

        with api.pixels(), ExitStack() as cleanup:
            left, top, width, height = next(m.work for m in api.displays() if m.primary)
            x, y = left + width // 2, top + height // 2
            button = create(0x08000080, "BUTTON", "", 0x80000000, x - 70, y - 50, 140, 100,
                            None, None, None, None)
            self.assertTrue(button)
            cleanup.callback(destroy, button)
            self.assertTrue(api.position_window(button, -1, 0, 0, 0, 0, 0x53))
            self.assertTrue(update(button))
            screen = get_dc(None)
            self.assertTrue(screen)
            cleanup.callback(release, None, screen)
            dc = memory(screen)
            self.assertTrue(dc)
            cleanup.callback(win._bind(g, "DeleteDC", i, p), dc)
            strip = bitmap(screen, 26, 1)
            self.assertTrue(strip)
            cleanup.callback(win._bind(g, "DeleteObject", i, p), strip)
            old = select(dc, strip)
            self.assertTrue(old)
            cleanup.callback(select, dc, old)

            def samples():
                self.assertEqual(flush(), 0)
                for dx in (0, 22, 25):
                    self.assertEqual(api.hit(win._Point(x + dx, y)), button)
                # Only a 26x1 strip over this test's button, in memory. Include layered windows.
                self.assertTrue(blit(dc, 0, 0, 26, 1, screen, x, y, 0x40CC0020))
                return tuple(pixel(dc, dx, 0) for dx in (0, 22, 25))

            before, original = focus(), samples()
            with patch.object(marker, "_paint", wraps=marker._paint) as paint:
                dismiss = marker.show(x, y)
            cleanup.callback(dismiss)
            hwnd = paint.call_args.args[1]
            self.assertTrue(api.visible(hwnd))
            self.assertEqual(api.outer_bounds(hwnd), (x - 26, y - 26, 53, 53))
            self.assertEqual(samples(), (original[0], 0xDCFC9C, 0x60242A))
            self.assertEqual(focus(), before)
            dismiss()
            dismiss()
            self.assertFalse(exists(hwnd))
            self.assertEqual(samples(), original)
            self.assertEqual(focus(), before)

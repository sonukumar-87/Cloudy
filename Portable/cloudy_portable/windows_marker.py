"""One click-through Guide ring in physical desktop coordinates."""

from __future__ import annotations

from contextlib import ExitStack
import ctypes as C
from math import hypot
import struct
import sys
from typing import Callable

from . import windows as win


_P, _I, _D, _S = win._P, win._I, win._D, win._S
_RADIUS = 26
_SIZE = 2 * _RADIUS + 1  # An exact center pixel, including on scaled displays.
# WS_EX_NOACTIVATE | WS_EX_LAYERED | WS_EX_TOOLWINDOW | WS_EX_TRANSPARENT
_STYLE = 0x08000000 | 0x80000 | 0x80 | 0x20


def _ring() -> bytes:
    """Antialiased mint stroke outlined in indigo. DIB uses premultiplied BGRA."""
    pixels = bytearray()
    for y in range(-_RADIUS, _RADIUS + 1):
        for x in range(-_RADIUS, _RADIUS + 1):
            distance = abs(hypot(x, y) - 22)
            alpha = min(1, max(0, 4.5 - distance))
            mint = min(1, max(0, 2.5 - distance))
            for dark, light in ((96, 220), (36, 252), (42, 156)):
                pixels.append(round(alpha * (dark + mint * (light - dark))))
            pixels.append(round(255 * alpha))
    return bytes(pixels)


def _paint(user, hwnd, left, top):
    gdi = win._dll("gdi32")
    create_dc = win._bind(gdi, "CreateCompatibleDC", _P, _P)
    delete_dc = win._bind(gdi, "DeleteDC", _I, _P)
    create_dib = win._bind(gdi, "CreateDIBSection", _P, _P, _P, _D, _P, _P, _D)
    delete = win._bind(gdi, "DeleteObject", _I, _P)
    select = win._bind(gdi, "SelectObject", _P, _P, _P)
    update = win._bind(user, "UpdateLayeredWindow", _I, _P, _P, _P, _P, _P, _P, _D, _P, _D)
    # BITMAPINFOHEADER for a top-down, 32-bit BI_RGB surface.
    header = struct.pack("<IiiHHIIiiII", 40, _SIZE, -_SIZE, 1, 32, 0, 0, 0, 0, 0, 0)
    with ExitStack() as resources:
        dc = create_dc(None)
        win._require(dc)
        resources.callback(delete_dc, dc)
        bits = _P()
        bitmap = create_dib(dc, header, 0, C.byref(bits), None, 0)
        win._require(bitmap)
        resources.callback(delete, bitmap)
        win._require(bits.value)
        pixels = _ring()
        C.memmove(bits, pixels, len(pixels))
        previous = select(dc, bitmap)
        win._require(previous and previous != _P(-1).value)
        resources.callback(select, dc, previous)
        blend = (C.c_ubyte * 4)(0, 0, 255, 1)  # AC_SRC_OVER, AC_SRC_ALPHA
        win._require(update(hwnd, None, C.byref(win._Point(left, top)), C.byref(win._Point(_SIZE, _SIZE)),
                            dc, C.byref(win._Point()), 0, C.byref(blend), 2))  # ULW_ALPHA


def show(x: int | None, y: int | None) -> Callable[[], None]:
    """Mark a physical pixel or (None, None) for the cursor. Dismiss on the same GUI thread."""
    if x is not None or y is not None:
        if any(type(v) is not int or not -(2**31) <= v < 2**31 for v in (x, y)):
            raise ValueError("Invalid marker coordinates")
    try:
        win._require(sys.platform == "win32")
        api = win._Win32()
        api.session()
        user = win._dll("user32")
        monitor = win._bind(user, "MonitorFromPoint", _P, win._Point, _D)
        create = win._bind(user, "CreateWindowExW", _P, _D, _S, _S, _D, _I, _I, _I, _I, _P, _P, _P, _P)
        destroy = win._bind(user, "DestroyWindow", _I, _P)
        with ExitStack() as window:
            with api.pixels():
                if x is None:
                    x, y = api.pointer()
                win._require(monitor(win._Point(x, y), 0))  # Reject gaps between monitors.
                rect = (x - _RADIUS, y - _RADIUS, _SIZE, _SIZE)
                hwnd = create(_STYLE, "STATIC", None, 0x80000000, *rect, None, None, None, None)
                win._require(hwnd)
                window.callback(destroy, hwnd)
                _paint(user, hwnd, *rect[:2])
                # Publish the finished layer topmost, without activating it.
                win._require(api.position_window(hwnd, -1, 0, 0, 0, 0, 0x53))
                win._require(api.visible(hwnd) and api.outer_bounds(hwnd) == rect)
            return window.pop_all().close
    except (AttributeError, OSError, RuntimeError, C.ArgumentError):
        raise RuntimeError("Windows marker unavailable") from None

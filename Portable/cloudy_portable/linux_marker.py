"""A temporary, input-transparent X11 Guide ring. No toolkit or event loop."""

from collections.abc import Callable
from contextlib import ExitStack, suppress
import ctypes as ct
from math import isqrt
import struct

from .linux import _B, _Cookie, _P, _S, _U, _Unavailable, _bind, _connect, _library


_RADIUS = 26
_SIZE = 2 * _RADIUS + 1
_H = ct.c_uint16


class _Rect(ct.Structure):
    _fields_ = [("x", _S), ("y", _S), ("width", _H), ("height", _H)]


def _ring(inner, outer):
    # Pixel centers strictly inside the half-pixel outer boundary, excluding
    # the inner disk. Each scan line takes at most two one-pixel-high spans.
    rows = []
    for dy in range(-outer, outer + 1):
        y = _RADIUS + dy
        edge = isqrt(outer * (outer + 1) - dy * dy)
        if abs(dy) <= inner:
            gap = isqrt(inner * (inner + 1) - dy * dy)
            rows.extend(((_RADIUS - edge, y, edge - gap, 1), (_RADIUS + gap + 1, y, edge - gap, 1)))
        else:
            rows.append((_RADIUS - edge, y, 2 * edge + 1, 1))
    return (_Rect * len(rows))(*rows)


def show(x: int | None, y: int | None) -> Callable[[], None]:
    """Mark a root pixel, or the pointer for (None, None). Call the returned closer to dismiss."""
    if x is not None or y is not None:
        if type(x) is not int or type(y) is not int:
            raise ValueError("invalid-point")
        if not (0 <= x <= 32767 and 0 <= y <= 32767):
            raise _Unavailable("outside-screen")

    # This connection owns both windows and colors. Disconnect also cleans
    # up incomplete construction, including a failure between the two maps.
    with ExitStack() as stack:
        display = stack.enter_context(_connect())
        if x is None:
            pointer = display._reply("query_pointer", display.root)
            if not pointer[1]:
                raise _Unavailable("wrong-screen")
            x, y = struct.unpack_from("=hh", pointer, 16)
        if not (0 <= x < display.size[0] and 0 <= y < display.size[1]):
            raise _Unavailable("outside-screen")
        monitors = display.monitors()  # RandR, when available, also identifies gaps.
        if monitors and not any(left <= x < left + w and top <= y < top + h for (left, top, w, h), _ in monitors):
            raise _Unavailable("outside-screen")
        if not display._reply("query_extension", 5, b"SHAPE")[8]:
            raise _Unavailable("shape-unavailable")

        core = _library("libxcb.so.1")
        shape = _library("libxcb-shape.so.0")
        for lib, name, args in ((shape, "shape_query_version", ()), (shape, "shape_get_rectangles", (_U, _B)),
                                (core, "alloc_color", (_U, _H, _H, _H))):
            display.requests[name] = (
                _bind(lib, "xcb_" + name, _Cookie, _P, *args),
                _bind(lib, "xcb_" + name + "_reply", _P, _P, _Cookie, _P))
        if struct.unpack_from("=HH", display._reply("shape_query_version"), 8) < (1, 1):
            raise _Unavailable("shape-input-unavailable")

        generate = _bind(core, "xcb_generate_id", _U, _P)
        create = _bind(core, "xcb_create_window_checked", _Cookie, _P, _B, _U, _U, _S, _S,
                       _H, _H, _H, _H, _U, _U, _P)
        rectangles = _bind(shape, "xcb_shape_rectangles_checked", _Cookie, _P, _B, _B, _B, _U,
                           _S, _S, _U, ct.POINTER(_Rect))
        reveal = _bind(core, "xcb_map_window_checked", _Cookie, _P, _U)
        destroy = _bind(core, "xcb_destroy_window_checked", _Cookie, _P, _U)
        colormap, = struct.unpack_from("=I", display._reply("get_window_attributes", display.root), 28)

        def checked(fn, *args):
            error = display.check(display.conn, fn(display.conn, *args))
            if error:
                display.free(error)
                raise _Unavailable("marker-unavailable")
            if display.error(display.conn):
                raise _Unavailable("display-unavailable")

        def layer(parent, left, top, color, spans):
            rgb = (channel * 257 for channel in color)
            pixel, = struct.unpack_from("=I", display._reply("alloc_color", colormap, *rgb), 16)
            window = generate(display.conn)
            # Copy parent depth/visual, zero border, background pixel and
            # override-redirect. No WM activation or selected input events.
            checked(create, 0, window, parent, left, top, _SIZE, _SIZE, 0, 1, 0, 2 | 512, (_U * 2)(pixel, 1))
            checked(rectangles, 0, 0, 0, window, 0, 0, len(spans), spans)  # ShapeBounding
            checked(rectangles, 0, 2, 0, window, 0, 0, 0, None)  # ShapeInput = empty
            reply = display._reply("shape_get_rectangles", window, 2)
            if struct.unpack_from("=II", reply, 4) != (0, 0):
                raise _Unavailable("shape-input-unavailable")
            return window

        outline = layer(display.root, x - _RADIUS, y - _RADIUS, b"\x28\x20\x52", _ring(17, 26))
        mint = layer(outline, 0, 0, b"\x92\xff\xe0", _ring(19, 24))
        checked(reveal, mint)  # remains invisible until its parent is mapped
        checked(reveal, outline)

        def dismiss():
            with suppress(_Unavailable):
                checked(destroy, outline)  # destroys the child and synchronizes before disconnect

        stack.callback(dismiss)
        return stack.pop_all().close

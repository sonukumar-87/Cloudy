"""Synchronous X11 controls and GIO launches on X11 or Wayland. Native libraries load on demand."""

from __future__ import annotations

import ctypes as ct
import os
import re
import struct
import sys
from contextlib import ExitStack, contextmanager
from typing import NamedTuple


# GIO desktop IDs, in preference order. No command line or document arguments.
_APPS = {
    "browser": (),  # default HTTPS handler
    "chrome": ("google-chrome", "com.google.Chrome", "chromium", "chromium-browser", "org.chromium.Chromium"),
    "edge": ("microsoft-edge", "com.microsoft.Edge"),
    "firefox": ("firefox", "org.mozilla.firefox", "firefox_firefox", "firefox-esr"),
    "notes": ("org.gnome.Notes", "org.gnome.Gnote", "org.xfce.notes"),
    "calculator": ("org.gnome.Calculator", "org.kde.kcalc", "mate-calc", "galculator"),
    "files": ("org.gnome.Nautilus", "org.kde.dolphin", "thunar", "nemo"),
    "settings": ("org.gnome.Settings", "gnome-control-center", "systemsettings", "xfce-settings-manager"),
    "terminal": ("org.gnome.Terminal", "org.gnome.Console", "org.kde.konsole", "xfce4-terminal", "xterm"),
    "blender": ("blender", "org.blender.Blender"),
    "chess": ("org.gnome.Chess", "gnome-chess", "org.kde.knights"),
    "camera": ("org.gnome.Snapshot", "org.gnome.Cheese", "cheese", "org.kde.kamoso"),
    "editor": ("org.gnome.TextEditor", "org.gnome.gedit", "gedit", "org.kde.kate", "mousepad", "xed"),
}

# Match only the class (second WM_CLASS string), never the instance or title.
_CLASSES = {
    name.lower().encode("ascii"): slug
    for slug, names in _APPS.items() if slug != "terminal"
    for name in names
}
_CLASSES.update({
    b"google-chrome-stable": "chrome", b"microsoft-edge-stable": "edge",
    b"brave-browser": "browser", b"vivaldi-stable": "browser", b"epiphany": "browser",
    b"org.gnome.epiphany": "browser", b"bijiben": "notes", b"gnote": "notes",
    b"gnome-calculator": "calculator", b"kcalc": "calculator", b"nautilus": "files",
    b"dolphin": "files", b"systemsettings5": "settings", b"knights": "chess",
    b"snapshot": "camera", b"kamoso": "camera", b"gnome-text-editor": "editor",
    b"kate": "editor",
})
_BROWSERS = frozenset(("browser", "chrome", "edge", "firefox"))

_SHIFT, _CTRL, _ALT = 1, 4, 8
_SHORTCUTS = {
    "new_tab": ("t", _CTRL), "next_tab": ("Tab", _CTRL),
    "previous_tab": ("Tab", _CTRL | _SHIFT), "close_tab": ("w", _CTRL),
    "location": ("l", _CTRL), "zoom_in": ("+", _CTRL), "zoom_out": ("-", _CTRL),
    "zoom_reset": ("0", _CTRL), "find": ("f", _CTRL),
    "back": ("Left", _ALT), "forward": ("Right", _ALT),
    "new_window": ("n", _CTRL), "undo": ("z", _CTRL),
    "redo": ("z", _CTRL | _SHIFT), "select_all": ("a", _CTRL),
    "copy": ("c", _CTRL), "paste": ("v", _CTRL), "save": ("s", _CTRL),
    "enter": ("Return", 0), "escape": ("Escape", 0), "tab": ("Tab", 0),
    "left": ("Left", 0), "right": ("Right", 0), "up": ("Up", 0),
    "down": ("Down", 0), "space": (" ", 0), "delete": ("Delete", 0),
    "backspace": ("BackSpace", 0),
}
_SPECIAL = {0xFF08: "BackSpace", 0xFF09: "Tab", 0xFF0D: "Return", 0xFF1B: "Escape",
            0xFF51: "Left", 0xFF52: "Up", 0xFF53: "Right", 0xFF54: "Down", 0xFFFF: "Delete"}
_CAPABILITIES = ("session", "active", "identity", "bounds", "launch", "shortcut", "type_text", "click", "scroll")


class _Unavailable(RuntimeError):
    """Only fixed reasons may escape the adapter."""


def _display() -> bytes:
    if sys.platform != "linux":
        raise _Unavailable("not-linux")
    session = os.environ.get("XDG_SESSION_TYPE", "").lower()
    if session == "wayland" or os.environ.get("WAYLAND_DISPLAY") or os.environ.get("WAYLAND_SOCKET"):
        raise _Unavailable("wayland")
    if session != "x11":
        raise _Unavailable("unknown-session")
    display = os.environ.get("DISPLAY", "")
    if not re.fullmatch(r":[0-9]{1,5}(?:\.0)?", display):
        raise _Unavailable("no-local-display")
    return display.encode("ascii")


_P, _U, _I, _B, _S = ct.c_void_p, ct.c_uint32, ct.c_int, ct.c_uint8, ct.c_int16


def _library(name):
    try:
        return ct.CDLL(name)
    except OSError:
        raise _Unavailable("missing-" + name) from None


def _bind(lib, name, result, *args):
    try:
        fn = getattr(lib, name)
    except AttributeError:
        raise _Unavailable("incompatible-library") from None
    fn.argtypes, fn.restype = args, result
    return fn


class _Launcher:
    def __init__(self):
        gio = _library("libgio-2.0.so.0")
        self.default = _bind(gio, "g_app_info_get_default_for_uri_scheme", _P, ct.c_char_p)
        self.lookup = _bind(gio, "g_desktop_app_info_new", _P, ct.c_char_p)
        self.start = _bind(gio, "g_app_info_launch", _I, _P, _P, _P, _P)
        self.unref = _bind(gio, "g_object_unref", None, _P)

    def launch(self, app):
        if app == "browser":
            entry = self.default(b"https")
        else:
            for name in _APPS[app]:
                entry = self.lookup((name + ".desktop").encode("ascii"))
                if entry:
                    break
        if not entry:
            raise _Unavailable("app-unavailable")
        try:
            if not self.start(entry, None, None, None):
                raise _Unavailable("launch-failed")
        finally:
            self.unref(entry)


class _Cookie(ct.Structure):
    _fields_ = [("sequence", _U)]


class _Screens(ct.Structure):
    _fields_ = [("data", ct.POINTER(_U)), ("rem", _I), ("index", _I)]


class _Target(NamedTuple):
    app: str
    window: int
    focus: int


class _X11:
    """One XCB connection per operation. No global Xlib handlers or input grabs."""

    def __init__(self, display):
        lib = _library("libxcb.so.1")
        self.free = _bind(ct.CDLL(None), "free", None, _P)
        connect = _bind(lib, "xcb_connect", _P, ct.c_char_p, _P)
        self.disconnect = _bind(lib, "xcb_disconnect", None, _P)
        self.error = _bind(lib, "xcb_connection_has_error", _I, _P)
        setup = _bind(lib, "xcb_get_setup", _P, _P)
        screens = _bind(lib, "xcb_setup_roots_iterator", _Screens, _P)
        self.send = _bind(lib, "xcb_send_event_checked", _Cookie, _P, _B, _U, _U, ct.c_char_p)
        self.check = _bind(lib, "xcb_request_check", _P, _P, _Cookie)
        self.requests = {}
        for name, types in {
            "query_extension": (ct.c_uint16, ct.c_char_p),
            "intern_atom": (_B, ct.c_uint16, ct.c_char_p),
            "get_property": (_B, _U, _U, _U, _U, _U),
            "get_input_focus": (), "get_window_attributes": (_U,), "query_tree": (_U,),
            "get_geometry": (_U,), "translate_coordinates": (_U, _U, _S, _S),
            "query_pointer": (_U,),
        }.items():
            self.requests[name] = (
                _bind(lib, "xcb_" + name, _Cookie, _P, *types),
                _bind(lib, "xcb_" + name + "_reply", _P, _P, _Cookie, _P),
            )
        self.conn = connect(display, None)
        if not self.conn:
            raise _Unavailable("display-unavailable")
        try:
            if self.error(self.conn):
                raise _Unavailable("display-unavailable")
            info = setup(self.conn)
            roots = screens(info)
            if roots.rem < 1:
                raise _Unavailable("no-screen")
            self.root = roots.data[0]
            self.size = struct.unpack_from("=HH", ct.string_at(roots.data, 24), 20)
            self.id_mask = _U.from_address(info + 16).value  # setup.resource_id_mask
            if self._reply("query_extension", 8, b"XWAYLAND")[8]:
                raise _Unavailable("wayland")
            atom = b"_NET_ACTIVE_WINDOW"
            self.active_atom = self._id("intern_atom", 1, len(atom), atom)
        except BaseException:
            self.disconnect(self.conn)
            raise

    def _reply(self, name, *args):
        request, reply = self.requests[name]
        data = reply(self.conn, request(self.conn, *args), None)
        if not data:
            raise _Unavailable("x11-request-failed")
        try:
            # X11 replies have a fixed 32-byte header and a length in four-byte units.
            size = 32 + 4 * _U.from_address(data + 4).value
            if name == "get_property" and size > 1056:
                raise _Unavailable("invalid-property")
            return ct.string_at(data, size if name == "get_property" else 32)
        finally:
            self.free(data)

    def _id(self, name, *args):
        return struct.unpack_from("=I", self._reply(name, *args), 8)[0]

    def _property(self, window, atom, kind, bits):
        data = self._reply("get_property", 0, window, atom, kind, 0, 256)
        actual, remaining, count = struct.unpack_from("=III", data, 8)
        length = count * (bits // 8)
        if actual != kind or data[1] != bits or remaining or length > len(data) - 32:
            raise _Unavailable("invalid-property")
        return data[32:32 + length]

    def _foreground(self):
        if not self.active_atom:
            raise _Unavailable("no-ewmh")
        raw = self._property(self.root, self.active_atom, 33, 32)  # WINDOW
        if len(raw) != 4 or (window := int.from_bytes(raw, sys.byteorder)) <= 1 or window == self.root:
            raise _Unavailable("no-foreground")
        return window

    def target(self, expected):
        window = self._foreground()
        parts = self._property(window, 67, 31, 8).split(b"\0")  # WM_CLASS, STRING
        if len(parts) != 3 or parts[-1]:
            raise _Unavailable("unknown-app")
        app = _CLASSES.get(parts[1].lower())
        if not app:
            raise _Unavailable("unknown-app")
        if expected and app != expected and not (expected == "browser" and app in _BROWSERS):
            raise _Unavailable("wrong-app")
        focus = self._id("get_input_focus")
        current = focus
        for _ in range(32):
            if current <= 1 or current == self.root or (current ^ window) & ~self.id_mask:
                break
            if self._reply("get_window_attributes", current)[26] != 2:  # map_state: Viewable
                break
            if current == window:
                # A viewable parent chain can survive a focus switch. Bracket
                # the walk with both IDs, leaving keyboard focus as the last
                # read. Never adopt a new target partway through an action.
                if self._foreground() != window or self._id("get_input_focus") != focus:
                    raise _Unavailable("target-changed")
                return _Target(app, window, focus)
            current = struct.unpack_from("=I", self._reply("query_tree", current), 12)[0]
        raise _Unavailable("focus-mismatch")

    def _translate(self, src, dst, x, y):
        data = self._reply("translate_coordinates", src, dst, x, y)
        if not data[1]:
            raise _Unavailable("wrong-screen")
        return struct.unpack_from("=Ihh", data, 8)

    def bounds(self, window):
        geo = self._reply("get_geometry", window)
        w, h = struct.unpack_from("=HH", geo, 16)
        _, x, y = self._translate(window, self.root, 0, 0)
        if not w or not h:
            raise _Unavailable("invalid-geometry")
        return x, y, w, h

    def pointer(self):
        data = self._reply("query_pointer", self.root)
        if not data[1]:
            raise _Unavailable("wrong-screen")
        return struct.unpack_from("=hh", data, 16)

    def hit(self, window, x, y):
        left, top, w, h = self.bounds(window)
        if not (0 <= x < self.size[0] and 0 <= y < self.size[1]
                and left <= x < left + w and top <= y < top + h):
            raise _Unavailable("outside-window")
        # Walk the visible stack from root through any WM frame to the actual child.
        current, inside = self.root, False
        for _ in range(32):
            inside |= current == window
            if inside and (current ^ window) & ~self.id_mask:
                break
            child, local_x, local_y = self._translate(self.root, current, x, y)
            if not child:
                if inside:
                    return current, local_x, local_y
                break
            current = child
        raise _Unavailable("obscured-window")

    def pair(self, window, kind, code, state=0, point=(0, 0, 0, 0)):
        # Empty event mask sends only to this window's creator. Never propagate,
        # use the X11 special destinations (0/1), move focus or retry globally.
        if window <= 1 or window == self.root:
            raise _Unavailable("invalid-target")
        for event_type in (kind, kind + 1):
            data = struct.pack("=BBHIIIIhhhhHBx", event_type, code, 0, 0, self.root,
                               window, 0, *point, state, 1)
            cookie = self.send(self.conn, 0, window, 0, data)
            error = self.check(self.conn, cookie)
            if error:
                self.free(error)
                raise _Unavailable("event-failed")
            if self.error(self.conn):
                raise _Unavailable("display-unavailable")
            if kind == 4:
                state |= 1 << (7 + code)  # ButtonNMask on release


@contextmanager
def _connect():
    x = _X11(_display())
    try:
        yield x
    finally:
        x.disconnect(x.conn)


@contextmanager
def _keyboard(conn):
    """Build one key table and keep its device and map alive for state checks."""
    lib = _library("libxkbcommon-x11.so.0")
    setup = _bind(lib, "xkb_x11_setup_xkb_extension", _I, _P, ct.c_uint16,
                  ct.c_uint16, _I, _P, _P, _P, _P)
    device_id = _bind(lib, "xkb_x11_get_core_keyboard_device_id", _I, _P)
    make_context = _bind(lib, "xkb_context_new", _P, _I)
    make_map = _bind(lib, "xkb_x11_keymap_new_from_device", _P, _P, _P, _I, _I)
    make_state = _bind(lib, "xkb_x11_state_new_from_device", _P, _P, _P, _I)
    release_state = _bind(lib, "xkb_state_unref", None, _P)
    layout = _bind(lib, "xkb_state_serialize_layout", _U, _P, _I)
    mods = _bind(lib, "xkb_state_serialize_mods", _U, _P, _I)
    update = _bind(lib, "xkb_state_update_mask", _I, _P, _U, _U, _U, _U, _U, _U)
    symbol = _bind(lib, "xkb_state_key_get_one_sym", _U, _P, _U)
    unicode_value = _bind(lib, "xkb_keysym_to_utf32", _U, _U)

    with ExitStack() as stack:
        def own(kind, create, *args):
            release = _bind(lib, "xkb_" + kind + "_unref", None, _P)
            obj = create(*args)
            if not obj:
                raise _Unavailable("xkb-unavailable")
            stack.callback(release, obj)
            return obj

        if not setup(conn, 1, 0, 0, None, None, None, None):
            raise _Unavailable("xkb-unavailable")
        device = device_id(conn)
        if device < 0:
            raise _Unavailable("xkb-unavailable")
        context = own("context", make_context, 3)  # no includes or environment defaults
        keymap = own("keymap", make_map, context, conn, device, 0)

        @contextmanager
        def device_state():
            state = make_state(keymap, conn, device)
            if not state:
                raise _Unavailable("xkb-unavailable")
            try:
                group = layout(state, 1 << 7)  # XKB_STATE_LAYOUT_EFFECTIVE
                locks = mods(state, 1 << 3) & 0xFF  # XKB_STATE_MODS_EFFECTIVE
                if group > 3 or locks & ~16:  # conventional Mod2/NumLock only
                    raise _Unavailable("keyboard-busy")
                yield state, group, locks
            finally:
                release_state(state)

        state, group, locks = stack.enter_context(device_state())

        def check_state():
            # update_mask below only changes our local copy. Read the live
            # device before each pair without rebuilding the entire keymap.
            with device_state() as (_, current_group, current_locks):
                if (current_group, current_locks) != (group, locks):
                    raise _Unavailable("keyboard-changed")

        table = {}
        for shift in (0, _SHIFT):
            update(state, shift, 0, locks, 0, 0, group)
            for code in range(8, 256):
                sym = symbol(state, code)
                key = _SPECIAL.get(sym)
                if key is None:
                    if 0xFF00 <= sym <= 0xFFFF:  # exclude keypad and function keys
                        continue
                    value = unicode_value(sym)
                    if not 32 <= value <= 0x10FFFF:
                        continue
                    key = chr(value)
                table.setdefault(key, (code, (group << 13) | locks | shift))
        if not table:
            raise _Unavailable("xkb-unavailable")
        yield table, check_state


def _validate_expected(expected):
    if type(expected) is not str or (expected and (expected not in _APPS or expected == "terminal")):
        raise ValueError("unsupported-target")


def _verify(x, pinned):
    if x.target(pinned.app) != pinned:
        raise _Unavailable("target-changed")


class Desktop:
    """Linux desktop contract. Construction has no side effects."""

    def launch_only(self) -> bool:
        """An explicitly identified Wayland desktop can only send launch requests."""
        return sys.platform == "linux" and os.environ.get("XDG_SESSION_TYPE", "").lower() == "wayland"

    def doctor(self) -> dict[str, str]:
        if self.launch_only():
            status = dict.fromkeys(_CAPABILITIES, "wayland")
            try:
                _Launcher()
                status["launch"] = "ok"
            except _Unavailable as exc:
                status["launch"] = str(exc)
            return status
        status = dict.fromkeys(_CAPABILITIES, "ok")
        try:
            with _connect() as x:
                if not x.active_atom:
                    for key in ("active", "identity", "bounds", "shortcut", "type_text", "click", "scroll"):
                        status[key] = "no-ewmh"
                else:
                    try:
                        with _keyboard(x.conn):
                            pass
                    except _Unavailable as exc:
                        status["shortcut"] = status["type_text"] = str(exc)
                try:
                    _Launcher()
                except _Unavailable as exc:
                    status["launch"] = str(exc)
        except _Unavailable as exc:
            return dict.fromkeys(_CAPABILITIES, str(exc))
        return status

    def active(self) -> str:
        try:
            with _connect() as x:
                return x.target("").app
        except _Unavailable:
            return ""

    def identity(self) -> tuple:
        with _connect() as x:
            return tuple(x.target(""))

    def launch(self, app: str) -> None:
        if type(app) is not str or app not in _APPS:
            raise ValueError("unsupported-app")
        if self.launch_only():
            _Launcher().launch(app)
            return
        with _connect():
            _Launcher().launch(app)

    def bounds(self) -> tuple[int, int, int, int]:
        with _connect() as x:
            pinned = x.target("")
            rect = x.bounds(pinned.window)
            _verify(x, pinned)
            return rect

    def shortcut(self, action: str, expected: str = "") -> None:
        if type(action) is not str or action not in _SHORTCUTS:
            raise ValueError("unsupported-shortcut")
        key, modifiers = _SHORTCUTS[action]
        self._keys((key,), modifiers, expected)

    def type_text(self, text: str, expected: str = "") -> None:
        # Never turn untrusted text into Enter, Tab or an accelerator.
        if type(text) is not str or not 1 <= len(text) <= 4096 or not text.isprintable():
            raise ValueError("unsupported-text")
        self._keys(text, 0, expected)

    def _keys(self, keys, modifiers, expected):
        _validate_expected(expected)
        with _connect() as x:
            pinned = x.target(expected)
            with _keyboard(x.conn) as (table, check_state):
                if any(key not in table for key in keys):
                    raise _Unavailable("unmapped-key")
                for key in keys:
                    code, state = table[key]
                    check_state()
                    _verify(x, pinned)
                    x.pair(pinned.focus, 2, code, state | modifiers)

    def click(self, x: int, y: int, expected: str = "") -> None:
        if any(type(n) is not int or not 0 <= n <= 32767 for n in (x, y)):
            raise ValueError("invalid-point")
        self._buttons(1, 1, (x, y), expected)

    def scroll(self, amount: int, expected: str = "") -> None:
        if type(amount) is not int or not 1 <= abs(amount) <= 100:
            raise ValueError("invalid-scroll")
        self._buttons(4 if amount > 0 else 5, abs(amount), None, expected)

    def _buttons(self, button, count, point, expected):
        _validate_expected(expected)
        with _connect() as x:
            pinned = x.target(expected)
            pos = x.pointer() if point is None else point
            hit = x.hit(pinned.window, *pos)
            for _ in range(count):
                if point is None and x.pointer() != pos:
                    raise _Unavailable("pointer-moved")
                if x.hit(pinned.window, *pos) != hit:
                    raise _Unavailable("target-changed")
                _verify(x, pinned)
                window, local_x, local_y = hit
                x.pair(window, 4, button, 0, (*pos, local_x, local_y))

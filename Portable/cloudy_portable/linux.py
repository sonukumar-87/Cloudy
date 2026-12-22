"""Synchronous X11 controls and GIO launches on X11 or Wayland. Native libraries load on demand."""

from __future__ import annotations

import ctypes as ct
import os
import re
import struct
import sys
import threading
import time
from contextlib import ExitStack, contextmanager
from functools import cached_property
from typing import NamedTuple
from urllib.parse import urlsplit

from . import display_target
from .commands import StoppedAfterDispatch


# GIO desktop IDs, in preference order. No command line or document arguments.
_APPS = {
    "browser": (),  # default HTTPS handler
    "chrome": ("google-chrome", "com.google.Chrome"),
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
    "editor": ("org.gnome.TextEditor", "org.gnome.gedit", "gedit", "org.kde.kate", "mousepad", "org.xfce.mousepad", "xed"),
}

# Match only the class (second WM_CLASS string), never the instance or title.
_CLASSES = {
    name.lower().encode("ascii"): slug
    for slug, names in _APPS.items() if slug != "terminal"
    for name in names
}
_CLASSES.update({
    b"google-chrome-stable": "chrome", b"microsoft-edge-stable": "edge",
    # Generic browser commands work in Chromium. A named Chrome command
    # must never open or close a tab in a different browser.
    b"chromium": "browser", b"chromium-browser": "browser", b"org.chromium.chromium": "browser",
    b"brave-browser": "browser", b"vivaldi-stable": "browser", b"epiphany": "browser",
    b"org.gnome.epiphany": "browser", b"bijiben": "notes", b"gnote": "notes",
    b"gnome-calculator": "calculator", b"kcalc": "calculator", b"nautilus": "files",
    b"dolphin": "files", b"systemsettings5": "settings", b"knights": "chess",
    b"snapshot": "camera", b"kamoso": "camera", b"gnome-text-editor": "editor",
    b"kate": "editor",
})
_BROWSERS = frozenset(("browser", "chrome", "edge", "firefox"))

# A generic browser request can launch a different app from the browser
# already in front. Match the chosen desktop entry, including Ubuntu's Snap
# Firefox ID. Terminal classes are for launch acknowledgement only.
_LAUNCH_GROUPS = {
    "browser": (
        (*_APPS["chrome"], "google-chrome-stable"),
        (*_APPS["edge"], "microsoft-edge-stable"),
        _APPS["firefox"],
        ("chromium", "chromium-browser", "org.chromium.chromium", "chromium_chromium"),
        ("epiphany", "org.gnome.epiphany"), ("brave-browser",), ("vivaldi-stable",),
    ),
    "terminal": (
        ("org.gnome.Terminal", "gnome-terminal", "gnome-terminal-server"),
        ("org.gnome.Console", "kgx"), ("org.kde.konsole", "konsole"),
        ("xfce4-terminal",), ("xterm",),
    ),
}


def _launch_classes(app, desktop_id):
    if not isinstance(desktop_id, bytes) or not desktop_id.endswith(b".desktop"):
        return frozenset()
    name = desktop_id.removesuffix(b".desktop").lower()
    for group in _LAUNCH_GROUPS[app]:
        names = frozenset(alias.lower().encode("ascii") for alias in group)
        if name in names:
            return names
    return frozenset()


_SHIFT, _CTRL, _ALT = 1, 4, 8
_BROWSER_KEYS = frozenset(("new_tab", "next_tab", "previous_tab", "close_tab", "location",
                           "back", "forward", "reload", "reopen_tab"))
_SHORTCUTS = {
    "reload": ("r", _CTRL), "reopen_tab": ("t", _CTRL | _SHIFT),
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
_CAPABILITIES = ("session", "active", "identity", "bounds", "launch", "shortcut", "type_text",
                 "click", "scroll", "arrange")
_CYCLIC = frozenset(("next_display", "previous_display"))
_TRANSFERS = _CYCLIC | {"main_display", "other_display"} | display_target.DIRECTIONAL
_LAYOUTS = _TRANSFERS | {"left", "right", "maximize", "restore", "center"}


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


def _valid_web_url(url):
    # Validate the original text before parsing. urlsplit drops some whitespace.
    if (type(url) is not str or not 1 <= len(url) <= 2048
            or not re.fullmatch(r"[a-zA-Z0-9._~:/?#\[\]@!$&'()*+,;=%-]+", url)
            or re.search(r"%(?![0-9a-fA-F]{2})|%(?:[01][0-9a-fA-F]|7[fF])", url)):
        return False
    try:
        parts = urlsplit(url)
    except ValueError:
        return False
    # The user-only web dispatcher accepts a DNS name without credentials,
    # a port or a local address. Preserve the original path and query bytes.
    host = parts.netloc.lower()
    labels = host.split(".")
    return (parts.scheme == "https" and len(host) <= 253 and len(labels) >= 2
            and re.fullmatch("[a-z]{2,24}", labels[-1]) is not None
            and labels[-1] not in {"local", "localdomain", "localhost", "test", "invalid", "lan", "internal"}
            and all(re.fullmatch(r"[a-z0-9](?:[a-z0-9-]{0,61}[a-z0-9])?", label) for label in labels))


class _Uri(ct.Structure):
    """One borrowed GList node kept alive through the synchronous GIO call."""
    _fields_ = [("data", ct.c_char_p), ("next", _P), ("prev", _P)]


class _Launcher:
    def __init__(self):
        self.gio = gio = _library("libgio-2.0.so.0")
        self.default = _bind(gio, "g_app_info_get_default_for_uri_scheme", _P, ct.c_char_p)
        self.lookup = _bind(gio, "g_desktop_app_info_new", _P, ct.c_char_p)
        self.start = _bind(gio, "g_app_info_launch", _I, _P, _P, _P, _P)
        self.unref = _bind(gio, "g_object_unref", None, _P)

    def _entry(self, app):
        if app == "browser":
            entry = self.default(b"https")
        else:
            for name in _APPS[app]:
                entry = self.lookup((name + ".desktop").encode("ascii"))
                if entry:
                    break
        if not entry:
            raise _Unavailable("app-unavailable")
        return entry

    @contextmanager
    def _launch_context(self):
        # PyInstaller prepends its libraries to LD_LIBRARY_PATH. Restore the
        # host search path for the launched desktop app only, never process-wide.
        if not (getattr(sys, "frozen", False) and getattr(sys, "_MEIPASS", None)):
            yield None
            return
        create = _bind(self.gio, "g_app_launch_context_new", _P)
        unset = _bind(self.gio, "g_app_launch_context_unsetenv", None, _P, ct.c_char_p)
        context = create()
        if not context:
            raise _Unavailable("launch-failed")
        try:
            original = os.environ.get("LD_LIBRARY_PATH_ORIG")
            if original:
                setenv = _bind(self.gio, "g_app_launch_context_setenv", None, _P, ct.c_char_p, ct.c_char_p)
                setenv(context, b"LD_LIBRARY_PATH", os.fsencode(original))
            else:
                unset(context, b"LD_LIBRARY_PATH")
            unset(context, b"LD_LIBRARY_PATH_ORIG")
            yield context
        finally:
            self.unref(context)

    def open_web(self, url, browser):
        supports = _bind(self.gio, "g_app_info_supports_uris", _I, _P)
        launch = _bind(self.gio, "g_app_info_launch_uris", _I, _P, ct.POINTER(_Uri), _P, _P)
        entry = self._entry(browser)
        try:
            if not supports(entry):
                raise _Unavailable("browser-uri-unsupported")
            uri = _Uri(url.encode("ascii"), None, None)
            with self._launch_context() as context:
                if not launch(entry, ct.pointer(uri), context, None):
                    raise _Unavailable("launch-failed")
        finally:
            self.unref(entry)

    def launch(self, app, *, identify=True):
        entry = self._entry(app)
        try:
            desktop_id = None
            if identify and app in _LAUNCH_GROUPS:
                desktop_id = _bind(self.gio, "g_app_info_get_id", ct.c_char_p, _P)(entry)
            with self._launch_context() as context:
                if not self.start(entry, None, context, None):
                    raise _Unavailable("launch-failed")
            return desktop_id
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


class _Launch(NamedTuple):
    app: str
    classes: frozenset[bytes]
    expires: float
    confirmed: _Target | None = None


class _Hit(NamedTuple):
    window: int
    local: tuple[int, int]
    bounds: tuple[int, int, int, int]


class _X11:
    """One XCB connection per operation. No global Xlib handlers or input grabs."""

    launch_classes = None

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
            self._atoms = {}
            self.active_atom = self.atom("_NET_ACTIVE_WINDOW")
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
            if name == "randr_get_monitors" and size > 65536:
                raise _Unavailable("invalid-monitors")
            return ct.string_at(data, size if name in ("get_property", "randr_get_monitors") else 32)
        finally:
            self.free(data)

    def _id(self, name, *args):
        return struct.unpack_from("=I", self._reply(name, *args), 8)[0]

    def _property(self, window, atom, kind, bits, *, optional=False):
        data = self._reply("get_property", 0, window, atom, kind, 0, 256)
        actual, remaining, count = struct.unpack_from("=III", data, 8)
        if optional and not (actual or remaining or count or data[1]):
            return b""
        length = count * (bits // 8)
        if actual != kind or data[1] != bits or remaining or length > len(data) - 32:
            raise _Unavailable("invalid-property")
        return data[32:32 + length]

    def atom(self, name):
        if name in self._atoms:
            return self._atoms[name]
        value = self._id("intern_atom", 1, len(name), name.encode("ascii"))
        if value:  # A missing atom can appear between keystrokes.
            self._atoms[name] = value
        return value

    def _client_window(self, window):
        # File choosers and prompts can inherit the editor/browser WM_CLASS.
        # Re-read the window properties on each check, even for the same XID.
        if self._property(window, 68, 33, 32, optional=True):  # WM_TRANSIENT_FOR
            raise _Unavailable("unsupported-window-state")
        kind = self.atom("_NET_WM_WINDOW_TYPE")
        if kind:
            types = self._property(window, kind, 4, 32, optional=True)
            if types and types != struct.pack("=I", self.atom("_NET_WM_WINDOW_TYPE_NORMAL")):
                raise _Unavailable("unsupported-window-state")
        state = self.atom("_NET_WM_STATE")
        if state:
            flags = self._property(window, state, 4, 32, optional=True)
            if flags:
                blocked = {self.atom("_NET_WM_STATE_" + suffix) for suffix in ("HIDDEN", "SHADED", "MODAL")}
                if any(value in blocked for value, in struct.iter_unpack("=I", flags)):
                    raise _Unavailable("unsupported-window-state")

    def _foreground(self):
        if not self.active_atom:
            raise _Unavailable("no-ewmh")
        raw = self._property(self.root, self.active_atom, 33, 32)  # WINDOW
        if len(raw) != 4 or (window := int.from_bytes(raw, sys.byteorder)) <= 1 or window == self.root:
            raise _Unavailable("no-foreground")
        return window

    def window_inventory(self):
        # Managed client XIDs include minimized windows. Root children can
        # instead be window-manager frames, which cannot prove a new client.
        atom = self.atom("_NET_CLIENT_LIST")
        if not atom:
            raise _Unavailable("no-client-list")
        raw = self._property(self.root, atom, 33, 32)  # WINDOW, rejects truncated lists
        clients = frozenset(xid for xid, in struct.iter_unpack("=I", raw))
        if not clients or len(clients) * 4 != len(raw) or clients.intersection((0, 1, self.root)):
            raise _Unavailable("invalid-client-list")
        return clients

    def _client_class(self, window):
        parts = self._property(window, 67, 31, 8).split(b"\0")  # WM_CLASS, STRING
        if len(parts) != 3 or parts[-1]:
            raise _Unavailable("unknown-app")
        return parts[1].lower()

    def _client_app(self, window):
        name = self._client_class(window)
        if self.launch_classes is not None and name not in self.launch_classes:
            raise _Unavailable("wrong-app")
        app = _CLASSES.get(name)
        if not app:
            raise _Unavailable("unknown-app")
        return app

    def target(self, expected):
        window = self._foreground()
        app = self._client_app(window)
        if expected and app != expected and not (expected == "browser" and app in _BROWSERS):
            raise _Unavailable("wrong-app")
        return _Target(app, window, self._focused_child(window))

    def controller_active(self):
        # Tk need not appear on the accessibility bus. Only attest our own
        # process here. This is never an alternate way to obtain an input target.
        window = self._foreground()
        atom = self.atom("_NET_WM_PID")
        if not atom or self._property(window, atom, 6, 32) != struct.pack("=I", os.getpid()):
            return False
        self._focused_child(window)
        return True

    def _focused_child(self, window):
        focus = self._id("get_input_focus")
        current = focus
        for _ in range(32):
            if current <= 1 or current == self.root or (current ^ window) & ~self.id_mask:
                break
            attrs = self._reply("get_window_attributes", current)
            if attrs[26] != 2:  # map_state: Viewable
                break
            if current == window:
                if attrs[27]:  # override_redirect
                    raise _Unavailable("unsupported-window-state")
                self._client_window(window)
                # A viewable parent chain can survive a focus switch. Bracket
                # the walk with both IDs, leaving keyboard focus as the last
                # read. Never adopt a new target partway through an action.
                if self._foreground() != window or self._id("get_input_focus") != focus:
                    raise _Unavailable("target-changed")
                return focus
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
        x, y, mask = struct.unpack_from("=hh4xH", data, 16)
        # QueryPointer includes the five core buttons and eight modifiers.
        # Leave drags and chords alone. Ignore Lock, conventional NumLock
        # (Mod2) and the XKB group bits above Button5.
        if mask & 0x1FFF & ~(2 | 16):
            raise _Unavailable("pointer-busy")
        return x, y

    def hit(self, window, x, y):
        bounds = self.bounds(window)
        left, top, w, h = bounds
        if not (0 <= x < self.size[0] and 0 <= y < self.size[1]
                and left <= x < left + w and top <= y < top + h):
            raise _Unavailable("outside-window")
        # A client can span a gap between offset monitors inside the root.
        monitors = self.monitors()
        if monitors and not any(mx <= x < mx + mw and my <= y < my + mh for (mx, my, mw, mh), _ in monitors):
            raise _Unavailable("outside-screen")
        # Walk the visible stack from root through any WM frame to the actual child.
        current, inside = self.root, False
        for _ in range(32):
            inside |= current == window
            if inside and (current ^ window) & ~self.id_mask:
                break
            child, local_x, local_y = self._translate(self.root, current, x, y)
            if not child:
                if inside:
                    return _Hit(current, (local_x, local_y), bounds)
                break
            current = child
        raise _Unavailable("obscured-window")

    @cached_property
    def _has_monitors(self):
        # Cache only the connection's RandR support, never the live layout.
        if not self._reply("query_extension", 5, b"RANDR")[8]:
            return False
        try:
            lib = _library("libxcb-randr.so.0")
            for name, types in (("randr_query_version", (_U, _U)), ("randr_get_monitors", (_U, _B))):
                self.requests[name] = (
                    _bind(lib, "xcb_" + name, _Cookie, _P, *types),
                    _bind(lib, "xcb_" + name + "_reply", _P, _P, _Cookie, _P),
                )
        except _Unavailable:
            return False
        version = struct.unpack_from("=II", self._reply("randr_query_version", 1, 5), 8)
        return version >= (1, 5)

    def monitors(self):
        if not self._has_monitors:
            return []
        return _monitor_rows(self._reply("randr_get_monitors", self.root, 1))

    def _send_checked(self, destination, mask, data):
        cookie = self.send(self.conn, 0, destination, mask, data)
        error = self.check(self.conn, cookie)
        if error:
            self.free(error)
            raise _Unavailable("event-failed")
        if self.error(self.conn):
            raise _Unavailable("display-unavailable")

    def wm_message(self, window, atom, fields):
        # EWMH ClientMessage, format 32, addressed to the root for the WM.
        data = struct.pack("=BBHII5I", 33, 32, 0, window, atom, *fields)
        self._send_checked(self.root, (1 << 19) | (1 << 20), data)

    def pair(self, window, kind, code, state=0, point=(0, 0, 0, 0)):
        # Empty event mask sends only to this window's creator. Never propagate,
        # use the X11 special destinations (0/1), move focus or retry globally.
        if window <= 1 or window == self.root:
            raise _Unavailable("invalid-target")
        for event_type in (kind, kind + 1):
            data = struct.pack("=BBHIIIIhhhhHBx", event_type, code, 0, 0, self.root,
                               window, 0, *point, state, 1)
            self._send_checked(window, 0, data)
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


def _validate_point(x, y):
    if any(type(n) is not int or not 0 <= n <= 32767 for n in (x, y)):
        raise ValueError("invalid-point")


def _check_cancel(cancel):
    if cancel is not None and cancel.is_set():
        raise InterruptedError()


@contextmanager
def _input_target(desktop, expected, identity, cancel):
    # Resolve on the dispatch connection. A different child of the same app
    # must not inherit an action planned for the original keyboard focus.
    _check_cancel(cancel)
    with _connect() as x:
        _check_cancel(cancel)
        pinned = desktop._target(x, expected)
        _check_cancel(cancel)
        if identity is not None and tuple(pinned) != identity:
            raise _Unavailable("target-changed")
        yield x, pinned
        desktop._worker.launch = None
    # Reached only if every pair completed, including the last release.
    # Earlier interruptions still raise a plain InterruptedError.
    if cancel is not None and cancel.is_set():
        raise StoppedAfterDispatch()


def _verify(x, pinned, *, before_send=None, expected_bounds=None):
    if x.target(pinned.app) != pinned:
        raise _Unavailable("target-changed")
    if before_send is not None:
        # Recheck placement or hit after the slow focus walk. The extra
        # queries can themselves outlive a change of client or focus.
        before_send()
        x._client_window(pinned.window)
        # The final pointer and property reads can outlive a resize. Check
        # the captured frame again before the last foreground/focus reads.
        if (x._client_app(pinned.window) != pinned.app
                or (expected_bounds is not None and x.bounds(pinned.window) != expected_bounds)
                or x._foreground() != pinned.window
                or x._id("get_input_focus") != pinned.focus):
            raise _Unavailable("target-changed")


def _verify_hit(x, pinned, pos, hit, expected_bounds, *, cursor=None):
    def check_hit():
        if x.hit(pinned.window, *pos) != hit:
            raise _Unavailable("target-changed")
        # Only Act observes the physical pointer to detect user takeover.
        if cursor is not None and x.pointer() != cursor:
            raise _Unavailable("pointer-moved")

    _verify(x, pinned, before_send=check_hit, expected_bounds=expected_bounds)


def _monitor_rows(data):
    # RandR 1.5 GetMonitors: each 24-byte record has its own output ID list.
    count, outputs = struct.unpack_from("=II", data, 12)
    if not 1 <= count <= 64 or len(data) != 32 + count * 24 + outputs * 4:
        raise _Unavailable("invalid-monitors")
    offset, rows = 32, []
    for _ in range(count):
        if offset + 24 > len(data):
            raise _Unavailable("invalid-monitors")
        primary, n, x, y, w, h = struct.unpack_from("=BxHhhHH", data, offset + 4)
        if primary > 1 or not w or not h:
            raise _Unavailable("invalid-monitors")
        rows.append(((x, y, w, h), bool(primary)))
        offset += 24 + 4 * n
    if offset != len(data):
        raise _Unavailable("invalid-monitors")
    return rows


def _intersection(a, b):
    x, y = max(a[0], b[0]), max(a[1], b[1])
    w = min(a[0] + a[2], b[0] + b[2]) - x
    h = min(a[1] + a[3], b[1] + b[3]) - y
    return x, y, max(0, w), max(0, h)


def _destination(rows, bounds, layout):
    if layout in _CYCLIC:
        rows = sorted(rows)
    areas = []
    for rect, _ in rows:
        _, _, w, h = _intersection(rect, bounds)
        areas.append(w * h)
    if not areas or not max(areas) or areas.count(max(areas)) != 1:
        raise _Unavailable("ambiguous-display")
    current = areas.index(max(areas))
    dest = current
    if layout == "main_display":
        primary = [i for i, (_, main) in enumerate(rows) if main]
        if len(primary) != 1:
            raise _Unavailable("no-primary-display")
        dest = primary[0]
    elif layout == "other_display":
        if len(rows) != 2:
            raise _Unavailable("no-other-display" if len(rows) < 2 else "ambiguous-display")
        dest = 1 - current
    elif layout in display_target.DIRECTIONAL:
        # Resolve physical neighbors before any restore or move. Never wrap.
        dest = display_target.directional_index([rect for rect, _ in rows], current, layout)
        if dest is None:
            raise _Unavailable("no-directional-display")
    elif layout in _CYCLIC:
        if len(rows) < 2:
            raise _Unavailable("no-other-display")
        dest = (current + (1 if layout == "next_display" else -1)) % len(rows)
    # A unique source can still point at a mirrored or overlapping output.
    # Reject it before restoring a maximized client or asking the WM to move.
    if dest != current:
        for index, (rect, _) in enumerate(rows):
            if index != dest and all(_intersection(rows[dest][0], rect)[2:]):
                raise _Unavailable("ambiguous-display")
    return rows[dest][0], dest == current


class _WindowManager:
    """One local EWMH operation. Query existing atoms only, never set properties."""

    def __init__(self, x, *, cancel=None):
        self.x = x
        self.cancel = cancel
        self.supported = set(self.values(x.root, "_NET_SUPPORTED", 4))
        self.state_atom = self.require("_NET_WM_STATE")
        self.axes = (self.require("_NET_WM_STATE_MAXIMIZED_HORZ"),
                     self.require("_NET_WM_STATE_MAXIMIZED_VERT"))
        self.excluded = {self.x.atom("_NET_WM_STATE_" + flag)
                         for flag in ("HIDDEN", "FULLSCREEN", "SHADED")}

    def require(self, name):
        atom = self.x.atom(name)
        if not atom or atom not in self.supported:
            raise _Unavailable("unsupported-window-manager")
        return atom

    def values(self, window, name, kind=6, *, optional=False):
        atom = self.x.atom(name)
        if not atom:
            raise _Unavailable("unsupported-window-manager")
        data = self.x._property(window, atom, kind, 32, optional=optional)
        return struct.unpack("=" + "I" * (len(data) // 4), data)

    def state(self, window):
        states = set(self.values(window, "_NET_WM_STATE", 4, optional=True))
        if self.excluded & states or self.x._reply("get_window_attributes", window)[27]:
            raise _Unavailable("unsupported-window-state")
        return states.intersection(self.axes)

    def extents(self, window):
        edges = self.values(window, "_NET_FRAME_EXTENTS")
        if len(edges) != 4 or max(edges) > 32767:
            raise _Unavailable("invalid-frame-extents")
        return edges

    def work_area(self, monitor):
        desktop = self.values(self.x.root, "_NET_CURRENT_DESKTOP")
        areas = self.values(self.x.root, "_NET_WORKAREA")
        if len(desktop) != 1 or len(areas) % 4 or desktop[0] >= len(areas) // 4:
            raise _Unavailable("invalid-work-area")
        offset = 4 * desktop[0]
        rect = _intersection(monitor, areas[offset:offset + 4])
        if not rect[2] or not rect[3]:
            raise _Unavailable("invalid-work-area")
        return rect

    def request(self, pinned, atom, fields, confirmed, *, before_send=None):
        _check_cancel(self.cancel)
        self.state(pinned.window)  # Recheck hidden/fullscreen after monitor queries.
        _verify(self.x, pinned, before_send=before_send)
        _check_cancel(self.cancel)
        self.x.wm_message(pinned.window, atom, fields)
        # A checked SendEvent only confirms delivery to the X server.
        deadline = time.monotonic() + 1.0
        while True:
            _check_cancel(self.cancel)
            _verify(self.x, pinned)
            if confirmed():
                _verify(self.x, pinned)
                _check_cancel(self.cancel)
                return
            _check_cancel(self.cancel)
            if time.monotonic() >= deadline:
                raise _Unavailable("arrange-unverified")
            time.sleep(0.025)

    def maximize(self, pinned, enable, *, before_send=None):
        wanted = set(self.axes) if enable else set()
        self.request(pinned, self.state_atom, (int(enable), *self.axes, 1, 0),
                     lambda: self.state(pinned.window) == wanted, before_send=before_send)

    def arrange(self, pinned, layout):
        window = pinned.window
        bounds = self.x.bounds(window)
        root = (0, 0, *self.x.size)
        if 0 in _intersection(bounds, root)[2:]:
            raise _Unavailable("outside-screen")
        state = self.state(window)
        if layout in ("maximize", "restore"):
            enable = layout == "maximize"
            if state != (set(self.axes) if enable else set()):
                self.maximize(pinned, enable)
            return

        mover = self.require("_NET_MOVERESIZE_WINDOW")
        rows = sorted(self.x.monitors())
        if not rows and layout in _TRANSFERS:
            raise _Unavailable("monitors-unavailable")
        monitor, same = _destination(rows or [(root, True)], bounds, layout)

        def check_displays():
            # RandR can reorder records. Compare geometry and primary flags,
            # and reread the root size because XCB's setup size is a snapshot.
            current = sorted(self.x.monitors())
            screen = self.x._reply("get_geometry", self.x.root)
            if current != rows or struct.unpack_from("=HH", screen, 16) != root[2:]:
                raise _Unavailable("arrange-unverified")

        if layout in _TRANSFERS and same:
            check_displays()
            if self.x.bounds(window) != bounds or self.state(window) != state:
                raise _Unavailable("arrange-unverified")
            return
        region = _intersection(root, monitor)
        area = self.work_area(region)
        edges = self.extents(window)

        def check_layout():
            check_displays()
            if self.work_area(region) != area:
                raise _Unavailable("arrange-unverified")

        def check_source(expected_state):
            check_layout()
            if (self.state(window) != expected_state or self.extents(window) != edges
                    or self.x.bounds(window) != bounds):
                raise _Unavailable("arrange-unverified")

        def placement():
            x, y, width, height = area
            if layout in ("left", "right"):
                half = width // 2
                if layout == "right":
                    x += half
                    width -= half
                else:
                    width = half
            else:
                w = min(bounds[2] + edges[0] + edges[1], width)
                h = min(bounds[3] + edges[2] + edges[3], height)
                x, y = x + (width - w) // 2, y + (height - h) // 2
                width, height = w, h
            outer = (x, y, width, height)
            # Even within the source monitor, a tile or centered frame can
            # land on a mirrored region. Leave the unshared half available.
            if same and any(rect != monitor and all(_intersection(outer, rect)[2:]) for rect, _ in rows):
                raise _Unavailable("ambiguous-display")
            return outer

        outer = placement()
        if state:
            self.maximize(pinned, False, before_send=lambda: check_source(state))
            # Restoring can legitimately change both size and decoration.
            bounds = self.x.bounds(window)
            edges = self.extents(window)
            outer = placement()
        x, y, width, height = outer
        left, right, top, bottom = edges
        width -= left + right
        height -= top + bottom
        if not (0 < width <= 65535 and 0 < height <= 65535 and 0 <= x <= 32767 and 0 <= y <= 32767):
            raise _Unavailable("invalid-geometry")

        def placed():
            # The WM may redecorate during a resize. Check the actual outer
            # rectangle, including when the initial snapshot looked correct.
            cx, cy, cw, ch = self.x.bounds(window)
            left, right, top, bottom = self.extents(window)
            frame = (cx - left, cy - top, cw + left + right, ch + top + bottom)
            return frame == outer and not self.state(window)

        def check_placed():
            check_layout()
            if not placed():
                raise _Unavailable("arrange-unverified")

        # NorthWestGravity positions the outer corner. Sizes are client pixels.
        if bounds != (x + left, y + top, width, height):
            self.request(pinned, mover, (1 | (15 << 8) | (1 << 12), x, y, width, height), placed,
                         before_send=lambda: check_source(set()))
        check_placed()
        if layout in _TRANSFERS and state == set(self.axes):
            self.maximize(pinned, True, before_send=check_placed)
            check_layout()
        if layout in _TRANSFERS:
            actual, _ = _destination(rows, self.x.bounds(window), "center")
            if actual != monitor:
                raise _Unavailable("arrange-unverified")


class Desktop:
    """Linux desktop contract. Construction has no side effects."""

    supports_typing_cancel = True
    supports_pinned_input = True
    supports_pinned_bounds = True

    def __init__(self):
        self._worker = threading.local()

    def end_request(self) -> None:
        # A launch can finish or stop before any input consumes its guard.
        # A reused worker must resolve the next request's foreground afresh.
        self._worker.launch = None

    def _pending(self):
        launch = getattr(self._worker, "launch", None)
        if launch is not None and time.monotonic() >= launch.expires:
            self._worker.launch = launch = None
        return launch

    def _target(self, x, expected=""):
        launch = self._pending()
        # Keep the filter on this operation's connection for every _verify,
        # including browser classes that share the generic "browser" slug.
        x.launch_classes = launch.classes if launch is not None else None
        target = x.target(expected)
        if launch is None:
            return target
        if launch.confirmed is None:
            self._worker.launch = launch._replace(confirmed=target)
        elif target != launch.confirmed:
            raise _Unavailable("target-changed")
        return target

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
                    for key in ("active", "identity", "bounds", "shortcut", "type_text", "click", "scroll", "arrange"):
                        status[key] = "no-ewmh"
                else:
                    try:
                        _WindowManager(x).require("_NET_MOVERESIZE_WINDOW")
                    except _Unavailable as exc:
                        status["arrange"] = str(exc)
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
                launch = self._pending()
                if launch is not None and launch.app == "terminal":
                    window = x._foreground()
                    if x._client_class(window) not in launch.classes:
                        return ""
                    x._focused_child(window)
                    self._worker.launch = None
                    return "terminal"
                return self._target(x).app
        except _Unavailable:
            return ""

    def identity(self) -> tuple:
        with _connect() as x:
            return tuple(self._target(x))

    def window_inventory(self) -> frozenset[int]:
        with _connect() as x:
            return x.window_inventory()

    def launch(self, app: str) -> None:
        if type(app) is not str or app not in _APPS:
            raise ValueError("unsupported-app")
        self._worker.launch = None
        if self.launch_only():
            _Launcher().launch(app, identify=False)
            return
        with _connect():
            desktop_id = _Launcher().launch(app)
            if app in _LAUNCH_GROUPS:
                # Cover the engine's four-second poll and first input on
                # this worker. Never infer focus from GIO accepting a launch.
                self._worker.launch = _Launch(app, _launch_classes(app, desktop_id), time.monotonic() + 5)

    def open_web(self, url: str, *, browser: str) -> None:
        """Request one HTTPS URI from GIO. No input, activation check or retry."""
        if type(browser) is not str or browser not in _BROWSERS:
            raise ValueError("unsupported-browser")
        if not _valid_web_url(url):
            raise ValueError("unsupported-url")
        self._worker.launch = None
        if self.launch_only():
            _Launcher().open_web(url, browser)
            return
        with _connect():
            _Launcher().open_web(url, browser)

    def bounds(self) -> tuple[int, int, int, int]:
        with _connect() as x:
            pinned = self._target(x)
            rect = x.bounds(pinned.window)
            _verify(x, pinned)
            return rect

    def arrange(self, layout: str, *, expected: str, identity=None, cancel=None) -> None:
        if type(layout) is not str or layout not in _LAYOUTS:
            raise ValueError("unsupported-layout")
        _validate_expected(expected)
        if not expected:
            raise ValueError("unsupported-target")
        with _input_target(self, expected, identity, cancel) as (x, pinned):
            _WindowManager(x, cancel=cancel).arrange(pinned, layout)
            _check_cancel(cancel)
            _verify(x, pinned)

    def shortcut(self, action: str, expected: str = "", *, identity=None, cancel=None) -> None:
        if type(action) is not str or action not in _SHORTCUTS:
            raise ValueError("unsupported-shortcut")
        key, modifiers = _SHORTCUTS[action]
        self._keys((key,), modifiers, expected, browser_only=action in _BROWSER_KEYS,
                   identity=identity, cancel=cancel)

    def type_text(self, text: str, expected: str = "", *, identity=None, cancel=None) -> None:
        # Never turn untrusted text into Enter, Tab or an accelerator.
        if type(text) is not str or not 1 <= len(text) <= 4096 or not text.isprintable():
            raise ValueError("unsupported-text")
        self._keys(text, 0, expected, identity=identity, cancel=cancel)

    def _keys(self, keys, modifiers, expected, *, browser_only=False, identity=None, cancel=None):
        _validate_expected(expected)
        with _input_target(self, expected, identity, cancel) as (x, pinned):
            if browser_only and pinned.app not in _BROWSERS:
                raise _Unavailable("wrong-app")
            with _keyboard(x.conn) as (table, check_state):
                _check_cancel(cancel)
                if any(key not in table for key in keys):
                    raise _Unavailable("unmapped-key")
                for key in keys:
                    _check_cancel(cancel)
                    code, state = table[key]
                    check_state()
                    _verify(x, pinned)
                    # Recheck after the X round trips. Once started, always
                    # send both press and release to the same pinned child.
                    _check_cancel(cancel)
                    x.pair(pinned.focus, 2, code, state | modifiers)

    def validate_guide_point(self, x: int, y: int, *, identity, expected_bounds) -> None:
        """Check the captured client under the ring's open center without dispatching input."""
        _validate_point(x, y)
        if identity is None or expected_bounds is None:
            raise ValueError("missing-guide-target")
        with _connect() as display:
            pinned = display.target("")
            if tuple(pinned) != identity:
                raise _Unavailable("target-changed")
            hit = display.hit(pinned.window, x, y)
            if hit.bounds != expected_bounds:
                raise _Unavailable("target-changed")
            _verify_hit(display, pinned, (x, y), hit, expected_bounds)

    def click(self, x: int, y: int, expected: str = "", *, identity=None, cancel=None, expected_bounds=None) -> None:
        _validate_point(x, y)
        self._buttons(1, 1, (x, y), expected, identity=identity, cancel=cancel, expected_bounds=expected_bounds)

    def scroll(self, amount: int, expected: str = "", *, identity=None, cancel=None, expected_bounds=None) -> None:
        if type(amount) is not int or not 1 <= abs(amount) <= 100:
            raise ValueError("invalid-scroll")
        self._buttons(4 if amount > 0 else 5, abs(amount), None, expected, identity=identity, cancel=cancel,
                      expected_bounds=expected_bounds)

    def _buttons(self, button, count, point, expected, *, identity=None, cancel=None, expected_bounds=None):
        _validate_expected(expected)
        with _input_target(self, expected, identity, cancel) as (x, pinned):
            cursor = x.pointer()
            pos = cursor if point is None else point
            hit = x.hit(pinned.window, *pos)
            if expected_bounds is not None and hit.bounds != expected_bounds:
                raise _Unavailable("target-changed")

            for _ in range(count):
                _check_cancel(cancel)
                _verify_hit(x, pinned, pos, hit, expected_bounds, cursor=cursor)
                _check_cancel(cancel)
                x.pair(hit.window, 4, button, 0, (*pos, *hit.local))

"""Opt-in append to one visible, inactive classic Notepad EDIT. No foreground fallback."""

from __future__ import annotations

import ctypes as C
import sys
from typing import NamedTuple

from . import windows as win


_D, _I, _P, _S = win._D, win._I, win._P, win._S
_WM_GETTEXTLENGTH = 0x000E
_EM_GETSEL, _EM_REPLACESEL = 0x00B0, 0x00C2
_EM_GETPASSWORDCHAR, _EM_GETLIMITTEXT = 0x00D2, 0x00D5
_MAX_APPEND, _MAX_DOCUMENT = 4096, 32767  # UTF-16 units, well within packed EM_GETSEL
_UNAVAILABLE = "Background editor unavailable or changed. Choose the window again."


class _Pin(NamedTuple):
    window: int
    edit: int
    pid: int
    thread: int
    created: int
    title_id: int
    length: int


# Keys are picker-issued objects, never caller-supplied HWNDs. Retain no label,
# document text or append payload. The foreground adapter shares this lock.
_issued: dict[object, _Pin] = {}


def _check(ok):
    if not ok:
        raise RuntimeError(_UNAVAILABLE)


class _Editor:
    def __init__(self):
        _check(sys.platform == "win32")
        self.api = win._Win32()
        u, k, adv = win._dll("user32"), win._dll("kernel32"), win._dll("advapi32")
        self.callback = C.WINFUNCTYPE(_I, _P, C.c_ssize_t)
        self.enum = win._bind(u, "EnumWindows", _I, self.callback, C.c_ssize_t)
        self.style = win._bind(u, "GetWindowLongW", _I, _P, _I)
        self.unicode = win._bind(u, "IsWindowUnicode", _I, _P)
        self.owner = win._bind(u, "GetWindow", _P, _P, _D)
        self.popup = win._bind(u, "GetLastActivePopup", _P, _P)
        self.monitor = win._bind(u, "MonitorFromWindow", _P, _P, _D)
        self.affinity = win._bind(u, "GetWindowDisplayAffinity", _I, _P, _P)
        self.title = win._bind(u, "GetWindowTextW", _I, _P, _S, _I)
        self.send = win._bind(u, "SendMessageTimeoutW", C.c_ssize_t, _P, _D, C.c_size_t,
                              C.c_ssize_t, _D, _D, _P)
        self.times = win._bind(k, "GetProcessTimes", _I, _P, _P, _P, _P, _P)
        self.current = win._bind(k, "GetCurrentProcess", _P)
        self.open_token = win._bind(adv, "OpenProcessToken", _I, _P, _D, _P)
        self.token_info = win._bind(adv, "GetTokenInformation", _I, _P, _I, _P, _D, _P)
        self.equal_sid = win._bind(adv, "EqualSid", _I, _P, _P)

    def windows(self):
        handles = []

        @self.callback
        def collect(hwnd, unused):
            handles.append(hwnd)
            return 1

        _check(self.enum(collect, 0))
        return handles

    def _user(self, process):
        token, used = _P(), _D()
        _check(self.open_token(process, 8, C.byref(token)))  # TOKEN_QUERY
        try:
            # TOKEN_USER starts with a pointer into this buffer. Keep the
            # buffer alive only until EqualSid has compared the two users.
            data = C.create_string_buffer(128)
            _check(self.token_info(token, 1, data, C.sizeof(data), C.byref(used)))
            return data
        finally:
            self.api.close(token)

    def _process(self, pid):
        handle = self.api.open_process(0x1000, False, pid)
        _check(handle)
        try:
            mine, theirs = self._user(self.current()), self._user(handle)
            _check(self.equal_sid(_P.from_buffer(mine), _P.from_buffer(theirs)))
            stamps = (C.c_uint64 * 4)()
            _check(self.times(handle, *(C.byref(stamps, i * 8) for i in range(4))) and stamps[0])
            return stamps[0]
        finally:
            self.api.close(handle)

    def _class(self, hwnd):
        name = C.create_unicode_buffer(256)
        _check(self.api.class_name(hwnd, name, len(name)))
        return name.value.casefold()

    def _notepad(self, hwnd):
        _check(self._class(hwnd) == "notepad")
        tid, pid = self.api._owner(hwnd)
        _check(self.api._identify(hwnd, pid) == (pid, "notes"))
        return tid, pid

    def _inactive(self, hwnd):
        foreground = self.api.foreground()
        _check(foreground and foreground != hwnd)
        root = self.api.root(foreground, 3)  # GA_ROOTOWNER, including owned dialogs
        _check(root and root != hwnd)

    def _public(self, hwnd):
        api = self.api
        _check(api.visible(hwnd) and api.enabled(hwnd) and not api.minimized(hwnd)
               and api.root(hwnd, 2) == hwnd and not self.owner(hwnd, 4)  # GW_OWNER
               and self.popup(hwnd) == hwnd and self.monitor(hwnd, 0)
               and not self.style(hwnd, -20) & 0x80)  # WS_EX_TOOLWINDOW
        cloaked, protected = _D(), _D()
        _check(api.frame(hwnd, 14, C.byref(cloaked), C.sizeof(cloaked)) == 0
               and not cloaked.value and self.affinity(hwnd, C.byref(protected))
               and not protected.value)
        self._inactive(hwnd)

    def _document(self, hwnd, tid, pid):
        # Classic Notepad has one direct EDIT plus an optional status bar.
        # Reject additional controls even if hidden, including tab containers.
        previous = edit = None
        for _ in range(3):
            child = self.api.child(hwnd, previous, None, None)
            if not child:
                break
            previous = child
            kind = self._class(child)
            if kind == "msctls_statusbar32":
                continue
            _check(kind == "edit" and edit is None)
            edit = child
        else:
            raise RuntimeError(_UNAVAILABLE)
        _check(edit and self.api._owner(edit) == (tid, pid) and self.api.root(edit, 2) == hwnd
               and self.api.visible(edit) and self.api.enabled(edit) and self.unicode(edit)
               and not self.api.child(edit, None, None, None))
        style = self.style(edit, -16)  # GWL_STYLE
        # WS_CHILD + ES_MULTILINE, no case conversion, password, OEM conversion,
        # read-only or numeric filtering.
        _check(style & 0x40000004 == 0x40000004 and not style & 0x2C38)
        _check(self._message(edit, _EM_GETPASSWORDCHAR) == 0)
        return edit

    def _message(self, edit, message, payload=None):
        if payload is None:
            _check(message in (_WM_GETTEXTLENGTH, _EM_GETSEL, _EM_GETPASSWORDCHAR, _EM_GETLIMITTEXT))
        else:
            _check(message == _EM_REPLACESEL)
        result = C.c_size_t()
        # SMTO_BLOCK | SMTO_ABORTIFHUNG | SMTO_ERRORONEXIT. No retry on timeout.
        _check(self.send(edit, message, int(payload is not None),
                         C.addressof(payload) if payload is not None else 0,
                         0x23, 250, C.byref(result)))
        return result.value

    def _end(self, edit, extra):
        length = self._message(edit, _WM_GETTEXTLENGTH)
        limit = self._message(edit, _EM_GETLIMITTEXT)
        _check(0 < limit and length + extra <= min(limit, _MAX_DOCUMENT))
        # Never change the selection to manufacture a writable target.
        _check(self._message(edit, _EM_GETSEL) == (length | (length << 16)))
        return length

    def inspect(self, hwnd, extra=0):
        _check(self.api.visible(hwnd) and not self.api.minimized(hwnd))
        tid, pid = self._notepad(hwnd)
        self._public(hwnd)
        created = self._process(pid)
        edit = self._document(hwnd, tid, pid)
        length = self._end(edit, extra)
        caption = C.create_unicode_buffer(513)
        n = self.title(hwnd, caption, len(caption))
        title = caption.value
        _check(0 < n < len(caption) - 1 and title.strip() and title.isprintable())
        self._inactive(hwnd)
        return _Pin(hwnd, edit, pid, tid, created, hash(title), length), title

    def append(self, pin, text, units):
        before, title = self.inspect(pin.window, units)
        _check(before == pin)
        payload = C.create_unicode_buffer(text, units + 1)
        self.api.session()
        self._public(pin.window)
        _check(self._notepad(pin.window) == (pin.thread, pin.pid) and self._process(pin.pid) == pin.created)
        _check(self._document(pin.window, pin.thread, pin.pid) == pin.edit)
        _check(self._end(pin.edit, units) == pin.length)
        self._inactive(pin.window)
        # The only mutation. EM_REPLACESEL with an empty selection at EOF
        # inserts one undoable string, without selecting or replacing a range.
        self._message(pin.edit, _EM_REPLACESEL, payload)
        after, current_title = self.inspect(pin.window)
        _check(current_title in (title, "*" + title))
        _check(after == pin._replace(title_id=hash(current_title), length=pin.length + units))
        return after


def targets() -> list[tuple[object, str]]:
    """Explicit picker refresh. Return only verified, distinguishable editors."""
    with win._LOCK:
        prior = {pin: token for token, pin in _issued.items()}
        _issued.clear()
        try:
            editor = _Editor()
            with editor.api.operation():
                editor.api.session()
                candidates = {}
                for hwnd in editor.windows():
                    try:
                        pin, title = editor.inspect(hwnd, 1)
                    except (RuntimeError, OSError):
                        continue
                    key = title.casefold()
                    candidates[key] = None if key in candidates else (pin, title)
                result = []
                for item in candidates.values():
                    if item is not None:
                        pin, title = item
                        token = prior.get(pin, object())
                        _issued[token] = pin
                        result.append((token, "Notepad · " + title))
                return result
        except (OSError, AttributeError, RuntimeError, C.ArgumentError):
            _issued.clear()
            raise RuntimeError(_UNAVAILABLE) from None


def append(token, text: str) -> None:
    """Append once to a picker-issued target. A failed target must be reselected."""
    _check(type(token) is object and type(text) is str and 0 < len(text) <= _MAX_APPEND
           and text.isprintable())
    units = len(text.encode("utf-16-le")) // 2
    _check(units <= _MAX_APPEND)
    with win._LOCK:
        pin = _issued.pop(token, None)
        _check(pin is not None)
        try:
            editor = _Editor()
            with editor.api.operation():
                editor.api.session()
                updated = editor.append(pin, text, units)
            _issued[token] = updated
        except (OSError, AttributeError, RuntimeError, C.ArgumentError):
            # A timeout after delivery has an unknown outcome. Never retry.
            raise RuntimeError(_UNAVAILABLE) from None

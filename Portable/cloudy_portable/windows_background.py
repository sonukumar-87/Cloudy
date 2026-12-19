"""Opt-in append to one visible, inactive classic Notepad EDIT. No foreground fallback."""

from __future__ import annotations

import ctypes as C
import sys
import threading
from typing import NamedTuple

from . import windows as win


_D, _I, _P, _S = win._D, win._I, win._P, win._S
_WM_GETTEXTLENGTH = 0x000E
_EM_GETSEL, _EM_REPLACESEL = 0x00B0, 0x00C2
_EM_GETPASSWORDCHAR, _EM_GETLIMITTEXT = 0x00D2, 0x00D5
_MAX_APPEND, _MAX_DOCUMENT = 4096, 32767  # UTF-16 units, well within packed EM_GETSEL
_UNAVAILABLE = "Background editor unavailable or changed. Choose the window again."


class _TargetChanged(RuntimeError):
    """The pinned editor failed validation before any write was attempted."""


class _Pin(NamedTuple):
    window: int
    edit: int
    pid: int
    thread: int
    created: int
    title_id: int
    length: int


# Never retain labels, document text or append payloads. Only picker refreshes
# serialize with each other. No worker holds the registry lock over a Win32 call.
_scan = threading.Lock()
_state = threading.Lock()
_issued: dict[object, _Pin] = {}
_busy: dict[int, object] = {}
_MAX_JOBS = 4


def _check(ok):
    if not ok:
        raise RuntimeError(_UNAVAILABLE)


def process_key(token) -> int:
    """Read the picker-pinned PID without probing the desktop on the UI thread."""
    with _state:
        pin = _issued.get(token) if type(token) is object else None
        if pin is None or type(pin.pid) is not int or pin.pid <= 0:
            raise ValueError(_UNAVAILABLE)
        return pin.pid


def cancel_pending(token) -> None:
    """Revoke this selection before dispatch. A sent edit cannot be recalled."""
    if type(token) is object:
        with _state:
            _issued.pop(token, None)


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
        with self.api.running(pid) as (handle, created):
            mine, theirs = self._user(self.current()), self._user(handle)
            _check(self.equal_sid(_P.from_buffer(mine), _P.from_buffer(theirs)))
            return created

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
        # Keep all potentially blocking EDIT queries together, with the
        # empty selection at EOF as the last reply before dispatch.
        _check(self._message(edit, _EM_GETPASSWORDCHAR) == 0)
        length = self._message(edit, _WM_GETTEXTLENGTH)
        limit = self._message(edit, _EM_GETLIMITTEXT)
        _check(0 < limit and length + extra <= min(limit, _MAX_DOCUMENT))
        # Never change the selection to manufacture a writable target.
        _check(self._message(edit, _EM_GETSEL) == (length | (length << 16)))
        return length

    def _caption(self, hwnd):
        caption = C.create_unicode_buffer(513)
        n = self.title(hwnd, caption, len(caption))
        title = caption.value
        _check(0 < n < len(caption) - 1 and title.strip() and title.isprintable())
        return title

    def inspect(self, hwnd, extra=0):
        _check(self.api.visible(hwnd) and not self.api.minimized(hwnd))
        tid, pid = self._notepad(hwnd)
        self._public(hwnd)
        created = self._process(pid)
        edit = self._document(hwnd, tid, pid)
        length = self._end(edit, extra)
        # Picker scans and post-write verification can also outlive the
        # original window. Recheck before reading or publishing its caption.
        self._eligible(hwnd, edit, pid, tid, created)
        title = self._caption(hwnd)
        self._inactive(hwnd)
        return _Pin(hwnd, edit, pid, tid, created, hash(title), length), title

    def _eligible(self, hwnd, edit, pid, tid, created):
        self.api.session()
        _check(self._notepad(hwnd) == (tid, pid) and self._process(pid) == created)
        self._public(hwnd)
        _check(self._document(hwnd, tid, pid) == edit)

    def _preflight(self, pin, units):
        before, title = self.inspect(pin.window, units)
        _check(before == pin)
        identity = pin.window, pin.edit, pin.pid, pin.thread, pin.created
        self._eligible(*identity)
        _check(self._end(pin.edit, units) == pin.length)
        # The window may have changed while waiting for the EDIT replies.
        # Recheck the live window and control without another EDIT round trip.
        self._eligible(*identity)
        _check(self._caption(pin.window) == title)
        self._inactive(pin.window)
        # A picker refresh or Stop may have revoked this worker's token while
        # we were waiting for the other process. Never queue a delayed write.
        with _state:
            _check(_issued.get(_busy.get(pin.pid)) == pin)
        return title

    def append(self, pin, text, units):
        payload = C.create_unicode_buffer(text, units + 1)
        try:
            title = self._preflight(pin, units)
        except (OSError, RuntimeError):
            raise _TargetChanged from None
        # The only mutation. EM_REPLACESEL with an empty selection at EOF
        # inserts one undoable string, without selecting or replacing a range.
        self._message(pin.edit, _EM_REPLACESEL, payload)
        after, current_title = self.inspect(pin.window)
        _check(current_title in (title, "*" + title))
        _check(after == pin._replace(title_id=hash(current_title), length=pin.length + units))
        return after


def targets() -> list[tuple[object, str]]:
    """Explicit picker refresh. Return only verified, distinguishable editors."""
    with _scan:
        with _state:
            before = _issued.copy()
            changed = set(_busy)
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
        except (OSError, AttributeError, RuntimeError, C.ArgumentError):
            with _state:
                _issued.clear()
            raise RuntimeError(_UNAVAILABLE) from None
        with _state:
            # A scan can straddle a delivery, a timeout or cancellation. For
            # those PIDs only an already verified, still-current pin can survive.
            changed.update(_busy)
            changed.update(pin.pid for token, pin in before.items() if _issued.get(token) != pin)
            current = {pin: token for token, pin in _issued.items()}
            result = []
            _issued.clear()
            for item in candidates.values():
                if item is None:
                    continue
                pin, title = item
                token = current.get(pin)
                if token is None:
                    if pin.pid in changed:
                        continue
                    token = object()
                _issued[token] = pin
                result.append((token, "Notepad · " + title))
            return result


def append(token, text: str) -> None:
    """Append once to a picker-issued target. A failed target must be reselected."""
    if (type(token) is not object or type(text) is not str or not 0 < len(text) <= _MAX_APPEND
            or not text.isprintable()):
        raise RuntimeError("background-invalid")
    units = len(text.encode("utf-16-le")) // 2
    if units > _MAX_APPEND:
        raise RuntimeError("background-invalid")
    with _state:
        pin = _issued.get(token)
        if pin is None or type(pin.pid) is not int or pin.pid <= 0:
            raise RuntimeError("background-changed")
        if pin.pid in _busy or len(_busy) >= _MAX_JOBS:
            raise RuntimeError("background-busy")
        _busy[pin.pid] = token
    completed = False
    try:
        # Each worker owns its bindings, process handles and operation stack.
        editor = _Editor()
        with editor.api.operation():
            editor.api.session()
            updated = editor.append(pin, text, units)
        completed = True
    except _TargetChanged:
        raise RuntimeError("background-changed") from None
    except (OSError, AttributeError, RuntimeError, C.ArgumentError):
        # Dispatch, verification and operation cleanup can all fail after
        # insertion. Never retry or treat native error text as a result code.
        raise RuntimeError("background-unverified") from None
    finally:
        with _state:
            del _busy[pin.pid]
            if _issued.get(token) == pin:
                if completed:
                    _issued[token] = updated
                else:
                    del _issued[token]

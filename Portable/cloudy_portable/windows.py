"""Local, foreground-only Windows adapter. No native calls until first use."""

from __future__ import annotations

import ctypes as C
import ipaddress
import ntpath
import os
import re
import subprocess
import sys
import threading
import time
from contextlib import ExitStack, contextmanager
from typing import NamedTuple
from urllib.parse import urlsplit

from . import display_target
from .commands import StoppedAfterDispatch


# Windows uses LLP64. Fixed-width fields also let the ABI tests run on Unix.
_D, _I, _W = C.c_uint32, C.c_int32, C.c_uint16
_P, _S = C.c_void_p, C.c_wchar_p


class _Point(C.Structure):
    _fields_ = [("x", _I), ("y", _I)]


class _Rect(C.Structure):
    _fields_ = [(k, _I) for k in ("left", "top", "right", "bottom")]

    def box(self):
        return self.left, self.top, self.right - self.left, self.bottom - self.top


class _MonitorInfo(C.Structure):
    _fields_ = [("size", _D), ("screen", _Rect), ("work", _Rect), ("flags", _D)]


_MonitorProc = getattr(C, "WINFUNCTYPE", C.CFUNCTYPE)(_I, _P, _P, C.POINTER(_Rect), C.c_ssize_t)
_WindowProc = getattr(C, "WINFUNCTYPE", C.CFUNCTYPE)(_I, _P, C.c_ssize_t)


class _Display(NamedTuple):
    handle: int
    screen: tuple
    work: tuple
    primary: bool


class _GUI(C.Structure):
    _fields_ = [
        ("size", _D), ("flags", _D), ("active", _P), ("focus", _P),
        ("capture", _P), ("menu", _P), ("move", _P), ("caret", _P),
        ("rect", _Rect),
    ]


class _Key(C.Structure):
    _fields_ = [("vk", _W), ("scan", _W), ("flags", _D),
                ("time", _D), ("extra", C.c_size_t)]


class _Mouse(C.Structure):
    _fields_ = [("dx", _I), ("dy", _I), ("data", _D), ("flags", _D),
                ("time", _D), ("extra", C.c_size_t)]


class _Payload(C.Union):
    _fields_ = [("key", _Key), ("mouse", _Mouse)]


class _Input(C.Structure):
    _anonymous_ = ("event",)
    _fields_ = [("kind", _D), ("event", _Payload)]


_CTRL, _SHIFT, _ALT = 0x11, 0x10, 0x12
# Modifiers, Windows keys and pointer buttons that can change an action.
_BLOCKING_KEYS = (_CTRL, _SHIFT, _ALT, 0x5B, 0x5C, 1, 2, 4, 5, 6)
_EXTENDED, _UP, _UNICODE = 1, 2, 4
_LEFT_DOWN, _LEFT_UP, _WHEEL = 2, 4, 0x800
_CHORDS = {
    "new_tab": (_CTRL, ord("T")), "next_tab": (_CTRL, 9),
    "reload": (_CTRL, ord("R")), "reopen_tab": (_CTRL, _SHIFT, ord("T")),
    "previous_tab": (_CTRL, _SHIFT, 9), "close_tab": (_CTRL, ord("W")),
    "location": (_CTRL, ord("L")), "zoom_in": (_CTRL, 0x6B),
    "zoom_out": (_CTRL, 0x6D), "zoom_reset": (_CTRL, ord("0")),
    "find": (_CTRL, ord("F")), "back": (_ALT, 0x25), "forward": (_ALT, 0x27),
    "new_window": (_CTRL, ord("N")), "undo": (_CTRL, ord("Z")),
    "redo": (_CTRL, ord("Y")), "select_all": (_CTRL, ord("A")),
    "copy": (_CTRL, ord("C")), "paste": (_CTRL, ord("V")),
    "save": (_CTRL, ord("S")), "enter": (13,), "escape": (27,), "tab": (9,),
    "left": (0x25,), "right": (0x27,), "up": (0x26,), "down": (0x28,),
    "space": (32,), "delete": (0x2E,), "backspace": (8,),
}


def _key(vk: int, scan: int = 0, flags: int = 0) -> _Input:
    if vk in (0x25, 0x26, 0x27, 0x28, 0x2E):
        flags |= _EXTENDED
    return _Input(1, _Payload(key=_Key(vk, scan, flags)))


def _mouse(flags: int, data: int = 0) -> _Input:
    return _Input(0, _Payload(mouse=_Mouse(0, 0, data, flags)))


def _unicode(text: str):
    # One scalar per dispatch, keeping both halves of a surrogate pair together.
    for char in text:
        encoded = char.encode("utf-16-le")
        yield [_key(0, encoded[i] | (encoded[i+1] << 8), flag)
               for i in range(0, len(encoded), 2) for flag in (_UNICODE, _UNICODE | _UP)]


def _check_cancel(cancel):
    if cancel is not None and cancel.is_set():
        raise InterruptedError()


_NOTEPAD_ID = "Microsoft.WindowsNotepad_8wekyb3d8bbwe!App"
_PACKAGED = {
    "camera": "Microsoft.WindowsCamera_8wekyb3d8bbwe!App",
    "settings": "windows.immersivecontrolpanel_cw5n1h2txyewy!Microsoft.Windows.ImmersiveControlPanel",
    "terminal": "Microsoft.WindowsTerminal_8wekyb3d8bbwe!App",
    "calculator": "Microsoft.WindowsCalculator_8wekyb3d8bbwe!App",
}
# CSIDLs from ShlObj. No executable search via PATH, current directory or user input.
_PROGRAMS, _X86, _LOCAL, _WINDOWS, _SYSTEM = 38, 42, 28, 36, 37
_ROOTS = (_PROGRAMS, _X86)
_FIXED = {
    "notes": ((_SYSTEM, _WINDOWS), "notepad.exe"),
    "files": ((_WINDOWS,), "explorer.exe"),
    "chrome": (_ROOTS, r"Google\Chrome\Application\chrome.exe"),
    "edge": (_ROOTS, r"Microsoft\Edge\Application\msedge.exe"),
    "firefox": (_ROOTS, r"Mozilla Firefox\firefox.exe"),
    "editor": ((_PROGRAMS, _X86), r"Microsoft VS Code\Code.exe"),
    "chess": ((_PROGRAMS,), r"Microsoft Games\Chess\Chess.exe"),
}
# User-writable locations require both an exact path and an offline trust check.
_USER_INSTALLS = {
    "chrome": (_FIXED["chrome"][1], "Google LLC"),
    "edge": (_FIXED["edge"][1], "Microsoft Corporation"),
    "firefox": (_FIXED["firefox"][1], "Mozilla Corporation"),
    "editor": (r"Programs\Microsoft VS Code\Code.exe", "Microsoft Corporation"),
}
_BROWSERS = ("chrome", "edge", "firefox")
_BROWSER_KEYS = {"new_tab", "next_tab", "previous_tab", "close_tab", "location",
                 "back", "forward", "reload", "reopen_tab"}
_APPS = set(_FIXED) | set(_PACKAGED) | {"browser", "blender"}
# Packaged app executables can live under a versioned WindowsApps directory.
_PACKAGES = {
    "notes": ("Microsoft.WindowsNotepad", ("notepad.exe",)),
    "camera": ("Microsoft.WindowsCamera", ("windowscamera.exe",)),
    "calculator": ("Microsoft.WindowsCalculator", ("calculatorapp.exe", "calculator.exe")),
    # Recognition lets the engine confirm activation. The input gate still
    # excludes Terminal, even for an empty expected slug.
    "terminal": ("Microsoft.WindowsTerminal", ("windowsterminal.exe",)),
}
_CAPABILITIES = ("active", "launch", "open_web", "shortcut", "type_text", "click", "scroll",
                 "bounds", "arrange")
_LAYOUTS = ("left", "right", "maximize", "restore", "center",
            "next_display", "previous_display", "main_display", "other_display", *display_target.DIRECTIONAL)
_LOCK = threading.RLock()


class _Target(NamedTuple):
    window: int
    pid: int
    thread: int
    owner: int
    focus: int | None
    app: str
    created: int
    owner_created: int


class _PointerTarget(NamedTuple):
    frame: tuple
    window: int
    thread: int
    pid: int
    bounds: tuple


class _Launch(NamedTuple):
    app: str
    path: str | None
    expires: float
    confirmed: _Target | None = None


def _require(ok, reason="Windows operation unavailable"):
    if not ok:
        raise RuntimeError(reason)


def _web_url(url):
    # Validate the exact argument before urlsplit can strip whitespace. Never
    # rebuild the path or query, or echo a submitted search in a diagnostic.
    if (type(url) is not str or not 0 < len(url) <= 8192 or not url.isprintable()
            or re.search(r'[\s"<>\\`{}|^]|%(?![0-9a-f]{2})|%(?:[01][0-9a-f]|7f)', url, re.I)):
        return False
    try:
        parts = urlsplit(url)
        if (parts.scheme != "https" or not parts.hostname or "@" in parts.netloc
                or "%" in parts.netloc or parts.netloc.endswith(":") or parts.port == 0):
            return False
        if "[" in parts.netloc or "]" in parts.netloc:
            return bool(re.fullmatch(r"\[[0-9A-Fa-f:.]+\](?::[0-9]{1,5})?", parts.netloc)
                        and ipaddress.IPv6Address(parts.hostname))
        host = parts.hostname.encode("idna").decode("ascii").removesuffix(".")
        if re.fullmatch(r"[0-9.]+", host):
            return bool(ipaddress.IPv4Address(host))
        labels = host.split(".")
        return (len(host) <= 253 and len(labels) >= 2 and not labels[-1].isdigit()
                and all(re.fullmatch(r"[A-Za-z0-9](?:[A-Za-z0-9-]{0,61}[A-Za-z0-9])?", label)
                        for label in labels))
    except ValueError:
        return False


def _contains(rect, point):
    left, top, width, height = rect
    x, y = point
    return left <= x < left + width and top <= y < top + height


def _overlap(a, b):
    x, y, w, h = a
    u, v, width, height = b
    return (max(0, min(x + w, u + width) - max(x, u)) *
            max(0, min(y + h, v + height) - max(y, v)))


def _source(displays, frame):
    areas = [_overlap(d.screen, frame) for d in displays]
    largest = max(areas)
    _require(largest and areas.count(largest) == 1, "ambiguous window display")
    return displays[areas.index(largest)]


def _placement(layout, work, frame):
    x, y, width, height = work
    cut = width // 2
    if layout == "left":
        return x, y, cut, height
    if layout == "right":
        return x + cut, y, width - cut, height
    w, h = min(width, frame[2]), min(height, frame[3])
    return x + (width - w) // 2, y + (height - h) // 2, w, h


def _dll(name: str):
    return C.WinDLL(name, winmode=0x800)  # LOAD_LIBRARY_SEARCH_SYSTEM32


def _bind(dll, name, result, *args):
    fn = getattr(dll, name)
    fn.restype, fn.argtypes = result, args
    return fn


class _TrustFile(C.Structure):
    _fields_ = [("size", _D), ("path", _S), ("file", _P), ("subject", _P)]


class _TrustData(C.Structure):
    _fields_ = [
        ("size", _D), ("policy", _P), ("client", _P), ("ui", _D),
        ("revocation", _D), ("choice", _D), ("file", C.POINTER(_TrustFile)),
        ("action", _D), ("state", _P), ("url", _P), ("flags", _D),
        ("context", _D), ("settings", _P),
    ]


class _CertPrefix(C.Structure):
    # Only the first two fields of the borrowed CRYPT_PROVIDER_CERT are used.
    _fields_ = [("size", _D), ("cert", _P)]


def _publisher(path, handle):
    """Get the organization of the actual Authenticode signer, with no UI or network."""
    from uuid import UUID

    trust = _dll("wintrust")
    verify = _bind(trust, "WinVerifyTrust", _I, _P, _P, _P)
    provider = _bind(trust, "WTHelperProvDataFromStateData", _P, _P)
    signer = _bind(trust, "WTHelperGetProvSignerFromChain", _P, _P, _D, _I, _D)
    leaf = _bind(trust, "WTHelperGetProvCertFromChain", C.POINTER(_CertPrefix), _P, _D)
    name = _bind(_dll("crypt32"), "CertGetNameStringW", _D, _P, _D, _D, _P, _S, _D)
    policy = UUID("00aac56b-cd44-11d0-8cc2-00c04fc295ee").bytes_le
    file = _TrustFile(C.sizeof(_TrustFile), path, handle)
    # WTD_UI_NONE, WTD_CHOICE_FILE, WTD_STATEACTION_VERIFY, cache-only URLs.
    data = _TrustData(size=C.sizeof(_TrustData), ui=2, choice=1, file=C.pointer(file),
                      action=1, flags=0x1000)
    try:
        _require(verify(-1, policy, C.byref(data)) == 0 and data.state,
                 "app signature unavailable")
        chain = provider(data.state)
        primary = chain and signer(chain, 0, False, 0)
        cert = primary and leaf(primary, 0)
        _require(cert and cert.contents.size >= C.sizeof(_CertPrefix) and cert.contents.cert,
                 "app signer unavailable")
        buf = C.create_unicode_buffer(256)
        # CERT_NAME_ATTR_TYPE with the organizationName OID in the subject.
        count = name(cert.contents.cert, 3, 0, b"2.5.4.10", buf, len(buf))
        _require(1 < count < len(buf) and count == len(buf.value) + 1,
                 "app publisher unavailable")
        return buf.value
    finally:
        data.action = 2  # WTD_STATEACTION_CLOSE, including failed verifications
        verify(-1, policy, C.byref(data))


@contextmanager
def _signed_image(path, expected):
    """Keep the checked local image open without write/delete sharing for one action."""
    kernel = _dll("kernel32")
    open_file = _bind(kernel, "CreateFileW", _P, _S, _D, _D, _P, _D, _D, _P)
    final_path = _bind(kernel, "GetFinalPathNameByHandleW", _D, _P, _S, _D, _D)
    close = _bind(kernel, "CloseHandle", _I, _P)
    handle = open_file(path, 0x80000000, 1, None, 3, 0, None)
    _require(handle and handle != _P(-1).value, "app file unavailable")
    try:
        buf = C.create_unicode_buffer(32768)
        size = final_path(handle, buf, len(buf), 0)
        _require(0 < size < len(buf) and buf.value.casefold() == "\\\\?\\" + path.casefold(),
                 "redirected app path")
        _require(_publisher(path, handle) == expected, "unexpected app publisher")
        yield
    finally:
        close(handle)


def _activate(app_id: str) -> None:
    """Activate one package by AUMID through the documented local COM server."""
    from uuid import UUID

    ole = _dll("ole32")
    init = _bind(ole, "CoInitializeEx", _I, _P, _D)(None, 2)
    # RPC_E_CHANGED_MODE means the host already initialized this thread as MTA.
    _require(init >= 0 or init == -2147417850, "COM unavailable")
    try:
        create = _bind(ole, "CoCreateInstance", _I, _P, _P, _D, _P, _P)
        clsid = UUID("45ba127d-10a8-46ea-8ab7-56ea9078943c").bytes_le
        iid = UUID("2e941141-7f97-4756-ba1d-9decde894a3d").bytes_le
        manager = _P()
        _require(create(clsid, None, 4, iid, C.byref(manager)) >= 0 and manager.value,
                 "package activation unavailable")
        table = C.cast(manager, C.POINTER(C.POINTER(_P)))[0]
        release = C.WINFUNCTYPE(_D, _P)(table[2])
        try:
            activate = C.WINFUNCTYPE(_I, _P, _S, _S, _D, _P)(table[3])
            pid = _D()
            _require(activate(manager, app_id, None, 0, C.byref(pid)) >= 0,
                     "packaged app unavailable")
        finally:
            release(manager)
    finally:
        if init >= 0:
            _bind(ole, "CoUninitialize", None)()


class _NoConsole(RuntimeError):
    """The current Windows session cannot host the interactive smoke test."""


class _FrameUnavailable(RuntimeError):
    """DWM has not supplied a usable visible rectangle."""


class _Win32:
    def __init__(self):
        u, k = _dll("user32"), _dll("kernel32")
        self._folders = {}
        self.process = _bind(k, "GetCurrentProcessId", _D)
        self.thread = _bind(k, "GetCurrentThreadId", _D)
        self.console = _bind(k, "WTSGetActiveConsoleSessionId", _D)
        self.session_id = _bind(k, "ProcessIdToSessionId", _I, _D, _P)
        self.open_process = _bind(k, "OpenProcess", _P, _D, _I, _D)
        self.times = _bind(k, "GetProcessTimes", _I, _P, _P, _P, _P, _P)
        self.wait = _bind(k, "WaitForSingleObject", _D, _P, _D)
        self.close = _bind(k, "CloseHandle", _I, _P)
        self.image_name = _bind(k, "QueryFullProcessImageNameW", _I, _P, _D, _S, _P)
        self.family_name = _bind(k, "GetPackageFamilyName", _I, _P, _P, _S)
        self.desktop = _bind(u, "GetThreadDesktop", _P, _D)
        self.object_info = _bind(u, "GetUserObjectInformationW", _I, _P, _I, _P, _D, _P)
        self.foreground = _bind(u, "GetForegroundWindow", _P)
        self.enumerate_windows = _bind(u, "EnumWindows", _I, _WindowProc, C.c_ssize_t)
        self.gui = _bind(u, "GetGUIThreadInfo", _I, _D, _P)
        self.tid = _bind(u, "GetWindowThreadProcessId", _D, _P, _P)
        self.visible = _bind(u, "IsWindowVisible", _I, _P)
        self.minimized = _bind(u, "IsIconic", _I, _P)
        self.enabled = _bind(u, "IsWindowEnabled", _I, _P)
        self.root = _bind(u, "GetAncestor", _P, _P, _D)
        self.child = _bind(u, "FindWindowExW", _P, _P, _P, _S, _S)
        self.class_name = _bind(u, "GetClassNameW", _I, _P, _S, _I)
        self.dpi = _bind(u, "SetThreadDpiAwarenessContext", _P, _P)
        self.frame = _bind(_dll("dwmapi"), "DwmGetWindowAttribute", _I, _P, _D, _P, _D)
        self.enumerate_monitors = _bind(u, "EnumDisplayMonitors", _I, _P, _P, _MonitorProc, C.c_ssize_t)
        self.monitor_info = _bind(u, "GetMonitorInfoW", _I, _P, _P)
        self.window_rect = _bind(u, "GetWindowRect", _I, _P, _P)
        self.style = _bind(u, "GetWindowLongW", _I, _P, _I)
        self.zoomed = _bind(u, "IsZoomed", _I, _P)
        self.position_window = _bind(u, "SetWindowPos", _I, _P, _P, _I, _I, _I, _I, _D)
        self.system_command = _bind(u, "SendMessageTimeoutW", C.c_ssize_t, _P, _D,
                                    C.c_size_t, C.c_ssize_t, _D, _D, _P)
        self.hit = _bind(u, "WindowFromPhysicalPoint", _P, _Point)
        self.move = _bind(u, "SetPhysicalCursorPos", _I, _I, _I)
        self.cursor = _bind(u, "GetPhysicalCursorPos", _I, _P)
        self.pressed = _bind(u, "GetAsyncKeyState", C.c_int16, _I)
        self.inject = _bind(u, "SendInput", _D, _D, C.POINTER(_Input), _I)
        self.folder_path = _bind(_dll("shell32"), "SHGetFolderPathW", _I, _P, _I, _P, _D, _S)
        self.assoc = _bind(_dll("shlwapi"), "AssocQueryStringW", _I, _D, _I, _S, _S, _S, _P)

    def session(self):
        sid, current = _D(0xFFFFFFFF), _I()
        name = C.create_unicode_buffer(64)
        _require(self.session_id(self.process(), C.byref(sid)) and sid.value != 0xFFFFFFFF,
                 "session query failed")
        if sid.value == 0 or self.console() != sid.value:
            raise _NoConsole("interactive console required")
        desktop = self.desktop(self.thread())
        _require(desktop and self.object_info(desktop, 6, C.byref(current), C.sizeof(current), None)
                 and self.object_info(desktop, 2, name, C.sizeof(name), None) and name.value,
                 "desktop query failed")
        if not current.value or name.value.casefold() != "default":
            raise _NoConsole("interactive console required")

    @contextmanager
    def operation(self):
        # Recheck the foreground for every scalar without re-verifying a large
        # program on disk for every keystroke. No trust decision outlives the call.
        with ExitStack() as stack:
            self._files = stack
            self._approved = set()
            try:
                yield self
            finally:
                self._approved.clear()
                self._files = None

    def approve(self, path, publisher):
        if publisher and (path, publisher) not in self._approved:
            try:
                self._files.enter_context(_signed_image(path, publisher))
            except (AttributeError, OSError):
                raise RuntimeError("app trust check unavailable") from None
            self._approved.add((path, publisher))

    @contextmanager
    def pixels(self):
        previous = self.dpi(-4)  # DPI_AWARENESS_CONTEXT_PER_MONITOR_AWARE_V2
        _require(previous, "per-monitor DPI unavailable")
        try:
            yield
        finally:
            _require(self.dpi(previous), "DPI context restore failed")

    def folder(self, key):
        if key not in self._folders:
            buf = C.create_unicode_buffer(260)
            _require(self.folder_path(None, key, None, 0, buf) == 0
                     and re.match(r"^[a-zA-Z]:\\", buf.value), "local folder unavailable")
            self._folders[key] = buf.value
        return self._folders[key]

    def paths(self, app):
        if app == "blender":
            base = ntpath.join(self.folder(_PROGRAMS), "Blender Foundation")
            if os.path.isdir(base):
                versions = [p for p in os.listdir(base) if re.fullmatch(r"Blender \d+(?:\.\d+)*", p)]
                for p in sorted(versions, key=lambda v: tuple(map(int, v[8:].split("."))), reverse=True):
                    yield ntpath.join(base, p, "blender.exe"), None
            return
        roots, suffix = _FIXED[app]
        candidates = [(key, suffix, None) for key in roots]
        if app in _USER_INSTALLS:
            candidates.append((_LOCAL, *_USER_INSTALLS[app]))
        for key, suffix, publisher in candidates:
            try:
                base = self.folder(key)
            except (OSError, RuntimeError):
                # Optional install roots are independent. Never skip a failed
                # publisher check or substitute an environment-derived path.
                if key not in (_X86, _LOCAL):
                    raise
                continue
            yield ntpath.join(base, suffix), publisher

    def browser(self):
        buf = C.create_unicode_buffer(32768)
        size = _D(len(buf))
        # ASSOCF_IS_PROTOCOL, ASSOCSTR_EXECUTABLE. Never execute the registry string.
        _require(self.assoc(0x1000, 2, "https", "open", buf, C.byref(size)) == 0,
                 "default browser unavailable")
        for app in _BROWSERS:
            for path, publisher in self.paths(app):
                if path.casefold() == buf.value.casefold():
                    self.approve(path, publisher)
                    return app, path
        raise RuntimeError("unsupported default browser")

    def executable(self, app):
        if app == "browser":
            _, path = self.browser()
            _require(os.path.isfile(path), "default browser unavailable")
            return path
        for path, publisher in self.paths(app):
            if os.path.isfile(path):
                self.approve(path, publisher)
                return path
        _require(app == "notes", "app unavailable")

    def launch(self, app):
        if app in _PACKAGED:
            _activate(_PACKAGED[app])
            return
        path = self.executable(app)
        self.session()
        if not path:
            _activate(_NOTEPAD_ID)
            return
        subprocess.Popen([path], executable=path, cwd=ntpath.dirname(path), shell=False)
        # System Notepad may delegate to its Store package.
        if app != "notes":
            return path.casefold()

    @contextmanager
    def running(self, pid):
        # Keep the process object alive while reading its identity. A queryable
        # process can already have exited. Only WAIT_TIMEOUT means still live.
        handle = self.open_process(0x101000, False, pid)  # SYNCHRONIZE | QUERY_LIMITED_INFORMATION
        _require(handle, "process unavailable")
        try:
            times = (C.c_uint64 * 4)()
            _require(self.wait(handle, 0) == 0x102 and
                     self.times(handle, *(C.byref(times, 8 * i) for i in range(4))) and times[0],
                     "process identity unavailable")
            yield handle, times[0]
            _require(self.wait(handle, 0) == 0x102, "process exited")
        finally:
            self.close(handle)

    def _owner(self, hwnd):
        pid = _D()
        tid = self.tid(hwnd, C.byref(pid))
        _require(tid and pid.value, "window owner unavailable")
        return tid, pid.value

    def _image(self, pid):
        handle = self.open_process(0x1000, False, pid)  # PROCESS_QUERY_LIMITED_INFORMATION
        _require(handle, "process unavailable")
        try:
            buf = C.create_unicode_buffer(32768)
            length = _D(len(buf))
            _require(self.image_name(handle, 0, buf, C.byref(length)), "process unavailable")
            return buf.value.casefold()
        finally:
            self.close(handle)

    def _package_family(self, pid):
        handle = self.open_process(0x1000, False, pid)
        _require(handle, "app package unavailable")
        try:
            buf = C.create_unicode_buffer(128)
            length = _D(len(buf))
            _require(self.family_name(handle, C.byref(length), buf) == 0, "app package unavailable")
            return buf.value.casefold()
        finally:
            self.close(handle)

    def _identify(self, hwnd, pid):
        path = self._image(pid)
        cls = C.create_unicode_buffer(256)
        _require(self.class_name(hwnd, cls, len(cls)), "window class unavailable")
        _require(cls.value != "#32770", "dialog not supported")
        owner = pid
        if path == ntpath.join(self.folder(_SYSTEM), "ApplicationFrameHost.exe").casefold():
            _require(cls.value == "ApplicationFrameWindow", "unsupported app frame")
            core = "Windows.UI.Core.CoreWindow"
            child = self.child(hwnd, None, core, None)
            _require(child and not self.child(hwnd, child, core, None) and self.visible(child)
                     and self.enabled(child) and self.root(child, 2) == hwnd, "ambiguous app frame")
            _, owner = self._owner(child)
            _require(owner != pid, "app owner unavailable")
            path = self._image(owner)
        if path == ntpath.join(self.folder(_WINDOWS), r"ImmersiveControlPanel\SystemSettings.exe").casefold():
            return owner, "settings"
        store = ntpath.join(self.folder(_PROGRAMS), "WindowsApps").casefold() + "\\"
        if path.startswith(store):
            family = self._package_family(owner)
            for app, (name, images) in _PACKAGES.items():
                if family == name.casefold() + "_8wekyb3d8bbwe" and ntpath.basename(path) in images:
                    return owner, app
        if owner == pid:
            for app in (*_FIXED, "blender"):
                exe = "blender.exe" if app == "blender" else ntpath.basename(_FIXED[app][1])
                if ntpath.basename(path) != exe.casefold():
                    continue
                if app == "files" and cls.value not in ("CabinetWClass", "ExploreWClass"):
                    break
                for candidate, publisher in self.paths(app):
                    if path == candidate.casefold():
                        self.approve(candidate, publisher)
                        return owner, app
        raise RuntimeError("unsupported foreground app")

    def _focus(self, hwnd, owner):
        info = _GUI(C.sizeof(_GUI))
        _require(self.gui(0, C.byref(info)) and info.active == hwnd and not info.capture
                 and not info.menu and not info.move and not (info.flags & 0x1E),
                 "foreground busy")
        if info.focus:
            _require(self.enabled(info.focus) and self.visible(info.focus)
                     and self.root(info.focus, 2) == hwnd
                     and self._owner(info.focus)[1] == owner, "foreign focus")
        return info.focus

    def _foreground_window(self):
        self.session()
        hwnd = self.foreground()
        cloaked = _D()
        _require(hwnd and self.visible(hwnd) and self.enabled(hwnd)
                 and not self.minimized(hwnd)
                 and self.frame(hwnd, 14, C.byref(cloaked), C.sizeof(cloaked)) == 0
                 and not cloaked.value, "foreground unavailable")
        return hwnd

    def target(self):
        hwnd = self._foreground_window()
        tid, pid = self._owner(hwnd)
        with ExitStack() as stack:
            _, created = stack.enter_context(self.running(pid))
            owner, app = self._identify(hwnd, pid)
            owner_created = created
            if owner != pid:
                _, owner_created = stack.enter_context(self.running(owner))
            focus = self._focus(hwnd, owner)
            _require(self._owner(hwnd) == (tid, pid) and self.foreground() == hwnd, "foreground changed")
            return _Target(hwnd, pid, tid, owner, focus, app, created, owner_created)

    def window_inventory(self):
        # Include hidden and minimized top levels. A restored window is not
        # new. No titles, document data or other process details are needed.
        handles = set()

        @_WindowProc
        def collect(hwnd, data):
            if not hwnd or hwnd in handles or len(handles) >= 4096:
                return 0
            handles.add(hwnd)
            return 1

        _require(self.enumerate_windows(collect, 0) and handles, "window enumeration failed")
        # EnumWindows includes owned popups and tool palettes. Keep every
        # handle in the baseline, but neither can prove a document handoff.
        hwnd = self.foreground()
        _require(hwnd in handles and self.root(hwnd, 3) == hwnd and not self.style(hwnd, -20) & 0x80,
                 "unsupported window")
        return frozenset(handles)

    def bounds(self, target):
        r = _Rect()
        if (self.frame(target.window, 9, C.byref(r), C.sizeof(r)) != 0
                or r.right <= r.left or r.bottom <= r.top):
            raise _FrameUnavailable("window bounds unavailable")
        return r.box()

    def outer_bounds(self, hwnd):
        r = _Rect()
        _require(self.window_rect(hwnd, C.byref(r)) and r.right > r.left and r.bottom > r.top,
                 "window rectangle unavailable")
        return r.box()

    def displays(self):
        handles = []

        @_MonitorProc
        def collect(handle, dc, rect, data):
            handles.append(handle)
            return 1

        _require(self.enumerate_monitors(None, None, collect, 0) and handles
                 and len(set(handles)) == len(handles), "display enumeration failed")
        result = []
        for handle in handles:
            info = _MonitorInfo(C.sizeof(_MonitorInfo))
            _require(handle and self.monitor_info(handle, C.byref(info)), "display unavailable")
            screen, work = info.screen.box(), info.work.box()
            _require(work[2] >= 2 and work[3] > 0 and _overlap(screen, work) == work[2] * work[3]
                     and not any(_overlap(screen, d.screen) for d in result), "invalid display layout")
            result.append(_Display(handle, screen, work, bool(info.flags & 1)))
        _require(sum(d.primary for d in result) == 1, "primary display unavailable")
        return sorted(result, key=lambda d: d.screen[:2])

    def _arrange_guard(self, target, displays, frame=None, *, outer=None, zoomed=False):
        # Resolving the process and executable can take time. Recheck the
        # monitor snapshot and placement after that lookup, before mutation.
        _require(self.target() == target, "foreground changed")
        _require(self.displays() == displays, "display layout changed")
        hwnd = target.window
        _require(frame is None or self.bounds(target) == frame, "window changed")
        if outer is not None:
            # USER32 can already have resized the window while DWM still
            # reports the old frame used to calculate the invisible borders.
            _require(self.outer_bounds(hwnd) == outer and bool(self.zoomed(hwnd)) == zoomed,
                     "window changed")
        # Keep the last console, window and focus checks after the geometry
        # queries without resolving the executable a second time.
        _require(self._foreground_window() == hwnd and self._owner(hwnd) == (target.thread, target.pid),
                 "foreground changed")
        style = self.style(hwnd, -16)
        _require(self.root(hwnd, 3) == hwnd and style & 0x40000 and not style & 0x40000000
                 and not self.style(hwnd, -20) & 0x80, "unsupported window")
        self._input_state(target)

    def _set_zoom(self, target, displays, maximize, frame, *, cancel=None):
        hwnd = target.window
        _require(not maximize or self.style(hwnd, -16) & 0x10000, "maximize unavailable")
        zoomed = bool(self.zoomed(hwnd))
        self._arrange_guard(target, displays, frame, outer=self.outer_bounds(hwnd), zoomed=zoomed)
        if zoomed == maximize:
            return
        # WM_SYSCOMMAND, SC_MAXIMIZE or SC_RESTORE. Never activate via ShowWindow.
        _require(not maximize or self.style(hwnd, -16) & 0x10000, "maximize unavailable")
        result = C.c_size_t()
        _check_cancel(cancel)
        _require(self.system_command(hwnd, 0x112, 0xF030 if maximize else 0xF120,
                                     0, 0x23, 750, C.byref(result)), "window command failed")
        self._arrange_guard(target, displays)
        _require(bool(self.zoomed(hwnd)) == maximize, "window state unchanged")

    def _wait_frame(self, target, desired=None, *, cancel=None):
        # USER32 can commit a resize before DWM publishes the new frame.
        # Only poll observations, and stop immediately on lost ownership.
        deadline = time.monotonic() + 0.75
        while True:
            _check_cancel(cancel)
            self.guard(target)
            try:
                frame = self.bounds(target)
            except _FrameUnavailable:
                if time.monotonic() >= deadline:
                    raise
            else:
                if desired is not None:
                    if frame == desired:
                        return frame
                elif _overlap(self.outer_bounds(target.window), frame) == frame[2] * frame[3]:
                    return frame
                _require(time.monotonic() < deadline, "window placement unconfirmed")
            time.sleep(0.01)

    def arrange(self, target, layout, *, cancel=None):
        hwnd = target.window
        displays = self.displays()
        frame = self.bounds(target)
        source = destination = _source(displays, frame)
        if layout in ("maximize", "restore"):
            self._set_zoom(target, displays, layout == "maximize", frame, cancel=cancel)
            return
        if layout == "main_display":
            destination = next(d for d in displays if d.primary)
            if source == destination:
                self._arrange_guard(target, displays, frame, outer=self.outer_bounds(hwnd),
                                    zoomed=bool(self.zoomed(hwnd)))
                return
        elif layout == "other_display":
            _require(len(displays) == 2, "other display requires exactly two displays")
            destination = next(d for d in displays if d != source)
        elif layout in ("next_display", "previous_display"):
            _require(len(displays) > 1, "another display required")
            step = 1 if layout == "next_display" else -1
            destination = displays[(displays.index(source) + step) % len(displays)]
        elif layout in display_target.DIRECTIONAL:
            # Taskbars affect placement, not which monitors are neighbors.
            index = display_target.directional_index(
                [d.screen for d in displays], displays.index(source), layout)
            _require(index is not None, "no unambiguous display in that direction")
            destination = displays[index]

        # Resolve the destination only once, before restoring a maximized window.
        maximized = bool(self.zoomed(hwnd))
        if maximized:
            self._set_zoom(target, displays, False, frame, cancel=cancel)
            frame = self._wait_frame(target, cancel=cancel)
        desired = _placement(layout, destination.work, frame)
        # GetWindowRect includes invisible resize borders. SetWindowPos expects
        # those same outer coordinates, while placement uses the visible frame.
        raw = self.outer_bounds(hwnd)
        _require(_overlap(raw, frame) == frame[2] * frame[3], "inconsistent window frame")
        rect = tuple(n + r - f for n, r, f in zip(desired, raw, frame))
        _require(all(-2**31 <= v < 2**31 for v in rect), "invalid window rectangle")
        self._arrange_guard(target, displays, frame, outer=raw)
        if desired != frame:
            # NOZORDER | NOACTIVATE | NOOWNERZORDER | ASYNCWINDOWPOS. Bound
            # the wait for a foreign queue and never reissue a delayed move.
            _check_cancel(cancel)
            _require(self.position_window(hwnd, None, *rect, 0x4214), "window move failed")
            self._wait_frame(target, desired, cancel=cancel)
            self._arrange_guard(target, displays)
            _require(not self.zoomed(hwnd) and self.bounds(target) == desired,
                     "window placement changed")
        if maximized and destination != source:
            self._set_zoom(target, displays, True, desired, cancel=cancel)
            _require(_source(displays, self.bounds(target)) == destination,
                     "maximized display changed")

    def pointer(self):
        pos = _Point()
        _require(self.cursor(C.byref(pos)), "cursor unavailable")
        return pos.x, pos.y

    def _pointer_target(self, target, point, expected_bounds=None):
        frame = self.bounds(target)
        # A window can move between screenshot validation and acquiring the
        # input lock while still containing the requested physical pixel.
        _require(expected_bounds is None or frame == expected_bounds, "window moved")
        _require(_contains(frame, point), "outside foreground")
        hit = self.hit(_Point(*point))
        _require(hit and self.root(hit, 2) == target.window and self.visible(hit)
                 and self.enabled(hit), "point obscured")
        thread, pid = self._owner(hit)
        _require(pid in (target.pid, target.owner), "point obscured")
        # A child can move within a stationary frame, changing the local
        # coordinates of the click or wheel even when its handle survives.
        bounds = frame
        if hit != target.window:
            bounds = self.outer_bounds(hit)
            _require(_contains(bounds, point), "outside control")
        return _PointerTarget(frame, hit, thread, pid, bounds)

    def _verify_pointer(self, target, point, pinned):
        current = self._pointer_target(target, point, pinned.frame)
        _require(current == pinned, "pointer target changed")

    def guard(self, target, point=None, pinned=None, keys=()):
        # Pin the actual hit before native lookups can block. A click keeps
        # this same snapshot across cursor motion, which can reveal a sibling.
        if point is not None and pinned is None:
            pinned = self._pointer_target(target, point)
        _require(self.target() == target, "foreground changed")
        if keys or point is not None:
            # A live process can have a stalled input queue. Probe with WM_NULL
            # before the final hit, key and focus checks. Never retry input.
            hwnd = target.focus if keys else target.window
            _require(self.system_command(hwnd, 0, 0, 0, 0x23, 250, C.byref(C.c_size_t())),
                     "foreground not responding")
        if point is not None:
            self._verify_pointer(target, point, pinned)
        self._input_state(target, keys=keys, pointer=point is not None)
        return pinned

    def _input_state(self, target, *, keys=(), pointer=False):
        # A process or publisher check can take time. Sample physical keys late
        # and never synthesize a key-up for an already held shortcut key.
        _require(not any(self.pressed(k) & 0x8000 for k in _BLOCKING_KEYS + keys),
                 "key or mouse button held")
        # A control can capture the pointer while WM_NULL is outstanding.
        # A hit test still reports the window under the pointer in that case.
        # Pointer operations allow a stable absence of keyboard focus.
        _require((pointer or target.focus)
                 and self._focus(target.window, target.owner) == target.focus,
                 "keyboard focus changed")
        _require(self.foreground() == target.window, "foreground changed")

    def send(self, target, events, point=None, pinned=None, *, cancel=None):
        _check_cancel(cancel)
        batch = (_Input * len(events))(*events)
        keys = tuple(e.key.vk for e in events if e.kind == 1 and e.key.vk
                     and not e.key.flags & _UP and e.key.vk not in _BLOCKING_KEYS)
        if batch[0].kind == 1 and batch[0].key.flags & _UNICODE:
            keys += (0x1B,)  # Stop on held Escape even when the same field still has focus.
        pinned = self.guard(target, point, pinned, keys)
        if point is not None:
            _require(self.pointer() == point, "cursor moved")
            _check_cancel(cancel)
            # The pixel can stay fixed while the final cursor read outlives
            # a window move, a control replacement or a change of capture.
            self._verify_pointer(target, point, pinned)
            self._input_state(target, keys=keys, pointer=True)
        # Target verification can take time. Check again at the batch boundary.
        _check_cancel(cancel)
        sent = self.inject(len(batch), batch, C.sizeof(_Input))
        if sent == len(batch):
            return
        # Button-down can itself change focus or take capture. Balance the
        # global button even on Stop, without moving the cursor or retrying.
        if (sent == 1 and len(batch) == 2 and batch[0].kind == batch[1].kind == 0
                and batch[0].mouse.flags == _LEFT_DOWN and batch[1].mouse.flags == _LEFT_UP):
            self.inject(1, (_Input * 1)(_mouse(_LEFT_UP)), C.sizeof(_Input))
        # A chord is downs followed by matching ups in reverse order. If only a
        # prefix landed, release just the unmatched keys on the same target.
        # Never replay text, clicks or the missing key-down portion.
        if 0 < sent < len(batch) and batch[0].kind == 1 and batch[0].key.vk:
            pending = min(sent, len(batch) - sent)
            releases = (_Input * pending)(*batch[-pending:])
            if self.target() == target:
                self.inject(pending, releases, C.sizeof(_Input))
        raise RuntimeError("input incomplete or blocked")


class Desktop:
    """Synchronous actions on the current local desktop. Never raise or refocus windows."""

    supports_typing_cancel = True
    supports_pinned_input = True
    supports_pinned_bounds = True

    def __init__(self):
        self._api = None
        # Engine.run is synchronous. Never carry one worker's pending launch
        # over to a different worker using the same Desktop.
        self._worker = threading.local()

    def end_request(self) -> None:
        # A finished launch or interrupted window poll can leave a guard
        # behind. Retire only this worker's state before its next request.
        self._worker.launch = None
        self._worker.opening = None

    def _native(self):
        if self._api is None:
            _require(sys.platform == "win32", "unsupported platform")
            try:
                self._api = _Win32()
            except (AttributeError, OSError):
                raise RuntimeError("Win32 unavailable") from None
        return self._api

    def doctor(self) -> dict[str, str]:
        with _LOCK:
            try:
                api = self._native()
            except RuntimeError:
                status = "unsupported-platform" if sys.platform != "win32" else "win32-unavailable"
                return dict.fromkeys(_CAPABILITIES, status)
            try:
                api.session()
            except (OSError, RuntimeError):
                return dict.fromkeys(_CAPABILITIES, "interactive-console-required")
            result = dict.fromkeys(_CAPABILITIES, "ok")
            try:
                with api.pixels():
                    pass
            except (OSError, RuntimeError):
                for name in ("bounds", "click", "scroll", "arrange"):
                    result[name] = "dpi-unavailable"
            return result

    def active(self) -> str:
        with _LOCK:
            try:
                with self._native().operation() as api:
                    target = self._observed(api)
                    # During new-window polling, the top level may appear
                    # before its child has keyboard focus. Keep reporting the
                    # actual app for unrelated requests such as "new tab".
                    opening = getattr(self._worker, "opening", None)
                    if opening:
                        app, expires, stop = opening
                        if target.app != app or time.monotonic() >= expires or stop.is_set():
                            self._worker.opening = None
                        elif not target.focus:
                            return ""
                    return target.app
            except (OSError, RuntimeError):
                return ""

    def identity(self) -> tuple:
        """Opaque snapshot for equality checks across planner delays."""
        with _LOCK, self._native().operation() as api:
            target = self._target(api, "", keyboard=True)
            _require(api.target() == target, "foreground changed")
            return tuple(target)

    def window_inventory(self) -> frozenset[int]:
        with _LOCK:
            self._worker.opening = None  # Baseline or final confirmation.
            api = self._native()
            api.session()
            return api.window_inventory()

    def launch(self, app: str) -> None:
        if type(app) is not str or app not in _APPS:
            raise ValueError("unsupported app")
        with _LOCK, self._native().operation() as api:
            api.session()
            self._worker.launch = None
            try:
                path = api.launch(app)
            except OSError:
                raise RuntimeError("launch failed") from None
            # Cover the engine's four-second poll and first action. Terminal
            # is launch-only, so it can never receive a follow-up action.
            if app != "terminal":
                self._worker.launch = _Launch(app, path, time.monotonic() + 5)

    def open_web(self, url: str, *, browser: str) -> None:
        """Ask the selected browser to open exactly one explicit HTTPS URL."""
        if type(browser) is not str or browser not in ("browser", *_BROWSERS) or not _web_url(url):
            raise ValueError("invalid browser or HTTPS URL")
        with _LOCK, self._native().operation() as api:
            api.session()
            try:
                path = api.executable(browser)
                api.session()
                subprocess.Popen([path, url], executable=path, cwd=ntpath.dirname(path), shell=False)
            except OSError:
                raise RuntimeError("browser launch failed") from None
            self._worker.launch = None

    def _observed(self, api):
        pending = getattr(self._worker, "launch", None)
        if pending and time.monotonic() >= pending.expires:
            self._worker.launch = pending = None
        target = api.target()
        if pending:
            matches = target.app in _BROWSERS if pending.app == "browser" else target.app == pending.app
            _require(matches and target.focus and
                     (pending.path is None or api._image(target.owner) == pending.path), "app launch pending")
            if pending.confirmed is None:
                self._worker.launch = pending._replace(confirmed=target)
            else:
                _require(target == pending.confirmed, "launched app focus changed")
        return target

    def _target(self, api, expected, *, keyboard=False, identity=None):
        if type(expected) is not str or expected not in (_APPS | {""}) or expected == "terminal":
            raise ValueError("unsupported target")
        target = self._observed(api)
        # Compare the complete caller snapshot under the input lock. Even the
        # same window and process can have a different focused editor now.
        _require(identity is None or tuple(target) == identity, "foreground changed")
        _require(target.app in _APPS - {"terminal", "browser"}, "unsupported target")
        if expected == "browser":
            expected, path = api.browser()
            _require(target.app == expected and api._image(target.owner) == path.casefold(),
                     "default browser mismatch")
        _require(not expected or target.app == expected, "foreground mismatch")
        _require(not keyboard or target.focus, "no keyboard focus")
        return target

    @contextmanager
    def _input(self, cancel=None):
        _check_cancel(cancel)
        while not _LOCK.acquire(timeout=0.05 if cancel is not None else -1):
            _check_cancel(cancel)
        try:
            _check_cancel(cancel)
            with self._native().operation() as api:
                yield api
                # A successful shortcut can itself change focus, e.g. a new tab.
                self._worker.launch = None
        finally:
            _LOCK.release()

    def shortcut(self, action: str, expected: str = "", *, identity=None, cancel=None) -> None:
        if type(action) is not str or action not in _CHORDS:
            raise ValueError("unsupported shortcut")
        with self._input(cancel) as api:
            target = self._target(api, expected, keyboard=True, identity=identity)
            _require(action not in _BROWSER_KEYS or target.app in _BROWSERS, "browser required")
            chord = _CHORDS[action]
            # Ctrl+N creates a document in Notepad and VS Code. Only these
            # editors need Shift for a separate top-level window.
            if action == "new_window" and target.app in ("notes", "editor"):
                chord = (_CTRL, _SHIFT, ord("N"))
            events = [_key(v) for v in chord] + [_key(v, flags=_UP) for v in reversed(chord)]
            api.send(target, events, cancel=cancel)
            if action == "new_window" and cancel is not None:
                self._worker.opening = (target.app, time.monotonic() + 1.2, cancel)

    def type_text(self, text: str, expected: str = "", *, identity=None, cancel=None) -> None:
        if (type(text) is not str or len(text) > 1000 or
                re.search(r"[\x00-\x08\x0b\x0c\x0e-\x1f\x7f\ud800-\udfff]", text)):
            raise ValueError("unsupported text")
        with self._input(cancel) as api:
            target = self._target(api, expected, keyboard=True, identity=identity)
            for index, events in enumerate(_unicode(text)):
                # Keep each scalar's down/up pairs together, even on Stop.
                if index:
                    _check_cancel(cancel)
                    time.sleep(0.015)
                _check_cancel(cancel)
                api.send(target, events, cancel=cancel)
        if cancel is not None and cancel.is_set():
            raise StoppedAfterDispatch()

    def validate_guide_point(self, x: int, y: int, *, identity, expected_bounds) -> None:
        """Check the ring's transparent center in physical desktop pixels without sending input."""
        point = (x, y)
        if any(type(v) is not int or not -(2**31) <= v < 2**31 for v in point):
            raise ValueError("invalid screen coordinates")
        if identity is None or expected_bounds is None:
            raise ValueError("missing Guide target")
        with _LOCK, self._native().operation() as api, api.pixels():
            target = self._target(api, "", keyboard=True, identity=identity)
            pinned = api._pointer_target(target, point, expected_bounds)
            _require(any(_contains(d.screen, point) for d in api.displays()), "outside displays")
            # Monitor and process lookups can outlive a focus or stacking change.
            # Avoid guard(), which sends WM_NULL to the application.
            _require(api.target() == target, "foreground changed")
            api._verify_pointer(target, point, pinned)
            api._input_state(target)

    def click(self, x: int, y: int, expected: str = "", *, identity=None, cancel=None, expected_bounds=None) -> None:
        if any(type(v) is not int or not -(2**31) <= v < 2**31 for v in (x, y)):
            raise ValueError("invalid screen coordinates")
        with self._input(cancel) as api, api.pixels():
            target = self._target(api, expected, identity=identity)
            pinned = api._pointer_target(target, (x, y), expected_bounds)
            api.guard(target, (x, y), pinned)
            _check_cancel(cancel)
            _require(api.move(x, y), "cursor move failed")
            api.send(target, [_mouse(_LEFT_DOWN), _mouse(_LEFT_UP)], (x, y), pinned, cancel=cancel)

    def scroll(self, amount: int, expected: str = "", *, identity=None, cancel=None, expected_bounds=None) -> None:
        # WM_MOUSEWHEEL encodes the signed delta in a 16-bit word.
        if type(amount) is not int or not 1 <= abs(amount) <= 273:
            raise ValueError("invalid wheel amount")
        with self._input(cancel) as api, api.pixels():
            target = self._target(api, expected, identity=identity)
            point = api.pointer()
            pinned = api._pointer_target(target, point, expected_bounds)
            api.send(target, [_mouse(_WHEEL, amount * 120)], point, pinned, cancel=cancel)

    def arrange(self, layout: str, *, expected: str, identity=None, cancel=None) -> None:
        """Arrange only the verified foreground window in physical desktop pixels."""
        if type(layout) is not str or layout not in _LAYOUTS:
            raise ValueError("unsupported window layout")
        if type(expected) is not str or not expected:
            raise ValueError("expected app required")
        with self._input(cancel) as api, api.pixels():
            target = self._target(api, expected, keyboard=True, identity=identity)
            api.arrange(target, layout, cancel=cancel)

    def bounds(self) -> tuple[int, int, int, int]:
        with _LOCK, self._native().operation() as api, api.pixels():
            target = self._target(api, "")
            rect = api.bounds(target)
            _require(api.target() == target, "foreground changed")
            _require(api.bounds(target) == rect, "window moved")
            return rect

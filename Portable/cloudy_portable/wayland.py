"""One user-requested Guide frame via ScreenCast. No desktop input or fallback."""

from __future__ import annotations

import ctypes as ct
from contextlib import ExitStack
import os
import signal
import stat
import struct
import subprocess
import sys
import threading
import time
import zlib


_MAX_BYTES = 32 * 1024 * 1024
_MAX_EDGE = 4096
_WINDOW = 2
_ACTIVE = 1
_FROZEN_ARG = "--cloudy-wayland-one-window"
_WORKER_ENV = "_CLOUDY_WAYLAND_WORKER"
_TIMEOUT = 90
_pickers = threading.Condition()
_pending = []
_ERRORS = {
    20: "portal-dependencies-unavailable",
    21: "portal-unavailable",
    22: "portal-cancelled-or-denied",
    23: "single-window-required",
    24: "portal-session-closed",
    25: "portal-stream-unavailable",
    26: "portal-frame-unavailable",
}


class _Failure(Exception):
    pass


def _valid_png(data):
    if not (45 <= len(data) <= _MAX_BYTES and
            data.startswith(b"\x89PNG\r\n\x1a\n\0\0\0\rIHDR") and
            data.endswith(b"\0\0\0\0IEND\xaeB\x60\x82")):
        return False
    width, height = struct.unpack_from(">II", data, 16)
    if not (0 < width <= _MAX_EDGE and 0 < height <= _MAX_EDGE):
        return False
    # The helper's encoder emits a single RGB8 PNG. Check chunk boundaries,
    # checksums and the presence of pixels before handing it to the decoder.
    if data[24:29] != bytes((8, 2, 0, 0, 0)):
        return False
    view = memoryview(data)
    offset, image_bytes = 8, 0
    while offset + 12 <= len(data):
        size, kind = struct.unpack_from(">I4s", data, offset)
        end = offset + 8 + size
        if end + 4 > len(data) or zlib.crc32(view[offset + 4:end]) != struct.unpack_from(">I", data, end)[0]:
            return False
        if kind == b"IHDR" and offset != 8:
            return False
        if kind == b"IDAT":
            image_bytes += size
        if kind == b"IEND":
            return size == 0 and image_bytes > 0 and end + 4 == len(data)
        offset = end + 4
    return False


def _wayland():
    return sys.platform == "linux" and os.environ.get("XDG_SESSION_TYPE", "").lower() == "wayland"


def wait_for_picker(stop):
    """After cancelling a GUI job, let its worker reap the helper before Tk exits."""
    with _pickers:
        _pickers.wait_for(lambda: stop not in _pending, timeout=0.5)


def _one_window(command, cancel, until, **options):
    """Reap our own portal helper promptly when Stop is pressed, even inside the picker."""
    if cancel.is_set():
        raise RuntimeError("portal-cancelled-or-denied")
    if time.monotonic() >= until:
        raise RuntimeError("portal-timeout")
    process = subprocess.Popen(command, stdin=subprocess.DEVNULL, stdout=subprocess.PIPE,
                               stderr=subprocess.DEVNULL, shell=False, **options)
    try:
        while True:
            if cancel.is_set():
                raise RuntimeError("portal-cancelled-or-denied")
            remaining = until - time.monotonic()
            if remaining <= 0:
                raise RuntimeError("portal-timeout")
            try:
                data, _ = process.communicate(timeout=min(.1, remaining))
            except subprocess.TimeoutExpired:
                continue
            if cancel.is_set():
                raise RuntimeError("portal-cancelled-or-denied")
            if time.monotonic() >= until:
                raise RuntimeError("portal-timeout")
            return subprocess.CompletedProcess(command, process.returncode, data)
    finally:
        if process.poll() is None:
            process.kill()
            process.communicate()


def capture_window(cancel=None) -> bytes:
    """Call only on a user's explicit Guide request. Returns one PNG or raises RuntimeError."""
    if not _wayland():
        raise RuntimeError("wayland-required")
    if not sys.executable:
        raise RuntimeError("portal-helper-unavailable")
    # A separate process owns the GLib event loop, bus connection and plugin
    # state. A timeout also ends the bus client's lifetime and its portal grant.
    options = {}
    if getattr(sys, "frozen", False):
        # A PyInstaller executable has no interpreter CLI or loose module file.
        # Re-enter this bundle with its loader environment intact, once.
        if not getattr(sys, "_MEIPASS", None) or not os.path.isabs(sys.executable):
            raise RuntimeError("portal-helper-unavailable")
        command = [sys.executable, _FROZEN_ARG]
        options["env"] = {**os.environ, _WORKER_ENV: "1"}
    else:
        if not os.path.isfile(__file__):
            raise RuntimeError("portal-helper-unavailable")
        command = [sys.executable, "-ISB", os.path.abspath(__file__), "--one-window"]
    try:
        if cancel is not None:
            # Register before the first cancellation check, including time in
            # Popen. Only the owning worker ever reads or reaps this process.
            stop = getattr(cancel, "event", cancel)
            with _pickers:
                _pending.append(stop)
            try:
                # Plain stop events have no task deadline. The independent
                # helper limit still applies, including final frame validation.
                until = time.monotonic() + _TIMEOUT
                deadline = getattr(cancel, "deadline", None)
                if deadline is not None:
                    until = min(until, deadline)
                result = _one_window(command, cancel, until, **options)
            finally:
                with _pickers:
                    _pending.remove(stop)
                    _pickers.notify_all()
        else:
            result = subprocess.run(command, stdin=subprocess.DEVNULL, stdout=subprocess.PIPE,
                                    stderr=subprocess.DEVNULL, timeout=_TIMEOUT, check=False, shell=False, **options)
    except subprocess.TimeoutExpired:
        raise RuntimeError("portal-timeout") from None
    except OSError:
        raise RuntimeError("portal-helper-unavailable") from None
    if result.returncode:
        if -result.returncode == getattr(signal, "SIGALRM", None):
            raise RuntimeError("portal-timeout")
        raise RuntimeError(_ERRORS.get(result.returncode, "portal-capture-failed"))
    if not _valid_png(result.stdout):
        raise RuntimeError("portal-frame-unavailable")
    # Verification can process up to 32 MiB after the helper has exited.
    if cancel is not None:
        if cancel.is_set():
            raise RuntimeError("portal-cancelled-or-denied")
        if time.monotonic() >= until:
            raise RuntimeError("portal-timeout")
    return result.stdout


# All native code below runs only in the one-shot helper. The portal is the
# sole source of both the PipeWire connection and the selected stream.
_P, _S, _I, _N, _U64 = ct.c_void_p, ct.c_char_p, ct.c_int, ct.c_size_t, ct.c_uint64
_Ready = ct.CFUNCTYPE(None, _P, _P, _P)


def _bind(lib, name, restype, *argtypes):
    fn = getattr(lib, name)
    fn.argtypes = argtypes
    fn.restype = restype
    return fn


class _Portal:
    def __init__(self):
        lib = ct.CDLL("libportal.so.1")
        self.new = _bind(lib, "xdp_portal_initable_new", _P, _P)
        self.create = _bind(lib, "xdp_portal_create_screencast_session", None,
                            _P, _I, _I, _I, _I, _S, _P, _Ready, _P)
        self.created = _bind(lib, "xdp_portal_create_screencast_session_finish", _P, _P, _P, _P)
        self.start = _bind(lib, "xdp_session_start", None, _P, _P, _P, _Ready, _P)
        self.started = _bind(lib, "xdp_session_start_finish", _I, _P, _P, _P)
        self.state = _bind(lib, "xdp_session_get_session_state", _I, _P)
        self.streams = _bind(lib, "xdp_session_get_streams", _P, _P)
        self.remote = _bind(lib, "xdp_session_open_pipewire_remote", _I, _P)
        self.close = _bind(lib, "xdp_session_close", None, _P)
        self.unref = _bind(lib, "g_object_unref", None, _P)
        self.iterate = _bind(lib, "g_main_context_iteration", _I, _P, _I)
        self.kind = _bind(lib, "g_variant_get_type_string", _S, _P)
        self.count = _bind(lib, "g_variant_n_children", _N, _P)
        self.child = _bind(lib, "g_variant_get_child_value", _P, _P, _N)
        self.lookup = _bind(lib, "g_variant_lookup_value", _P, _P, _S, _S)
        self.uint = _bind(lib, "g_variant_get_uint32", ct.c_uint32, _P)
        self.uint64 = _bind(lib, "g_variant_get_uint64", _U64, _P)
        self.release = _bind(lib, "g_variant_unref", None, _P)

    def wait(self, begin, finish, *args):
        result = []

        @_Ready
        def ready(source, response, _):
            result.append(finish(source, response, None))

        begin(*args, ready, None)
        while not result:
            self.iterate(None, 1)
        return result[0]

    def check_active(self, session):
        # Process queued Closed notifications before accepting any pixels.
        for _ in range(64):
            if not self.iterate(None, 0):
                if self.state(session) == _ACTIVE:
                    return
                break
        raise _Failure(24)

    def selected(self, session):
        with ExitStack() as refs:
            def own(value):
                if not value:
                    raise _Failure(23)
                refs.callback(self.release, value)
                return value

            streams = own(self.streams(session))
            if self.kind(streams) != b"a(ua{sv})" or self.count(streams) != 1:
                raise _Failure(23)
            row = own(self.child(streams, 0))
            props = own(self.child(row, 1))
            source = own(self.lookup(props, b"source_type", b"u"))
            if self.uint(source) != _WINDOW:
                raise _Failure(23)
            # Only monitors have a compositor position. Reject contradictions.
            position = self.lookup(props, b"position", None)
            if position:
                own(position)
                raise _Failure(23)
            node = self.uint(own(self.child(row, 0)))
            serial = self.lookup(props, b"pipewire-serial", None)
            if serial:
                own(serial)
                if self.kind(serial) != b"t":
                    raise _Failure(23)
                serial = self.uint64(serial)
            return node, serial


def _pipeline(fd, node, serial):
    if type(fd) is not int or not 3 <= fd <= 0x7FFFFFFF:
        raise _Failure(25)
    if type(node) is not int or not 0 < node < 0x7FFFFFFF:
        raise _Failure(23)
    # Older ScreenCast portals supply only a node ID. This connection exposes
    # only the selected stream, is opened once and is never reconnected.
    if serial is None:
        target = f"path={node}"
    elif type(serial) is int and 0 < serial < 2**64:
        target = f"target-object={serial}"
    else:
        raise _Failure(23)
    # Ask the session manager to stop if the selected target disappears.
    # A plugin that cannot set these properties must not get a second pipeline.
    return (f"pipewiresrc fd={fd} {target} num-buffers=1 "
            'stream-properties="props,node.dont-fallback=(string)true,node.dont-reconnect=(string)true" ! '
            f"video/x-raw,width=(int)[1,{_MAX_EDGE}],height=(int)[1,{_MAX_EDGE}] ! "
            "videoconvert ! video/x-raw,format=RGB ! pngenc snapshot=true ! "
            "appsink name=frame max-buffers=1 sync=false wait-on-eos=false").encode("ascii")


class _Media:
    def __init__(self):
        lib = ct.CDLL("libgstapp-1.0.so.0")
        init = _bind(lib, "gst_init_check", _I, _P, _P, _P)
        find = _bind(lib, "gst_element_factory_find", _P, _S)
        self.parse = _bind(lib, "gst_parse_launch", _P, _S, ct.POINTER(_P))
        self.free_error = _bind(lib, "g_error_free", None, _P)
        self.sink = _bind(lib, "gst_bin_get_by_name", _P, _P, _S)
        self.state = _bind(lib, "gst_element_set_state", _I, _P, _I)
        self.pull = _bind(lib, "gst_app_sink_try_pull_sample", _P, _P, _U64)
        self.bus = _bind(lib, "gst_element_get_bus", _P, _P)
        self.pop = _bind(lib, "gst_bus_pop_filtered", _P, _P, _I)
        self.eos = _bind(lib, "gst_app_sink_is_eos", _I, _P)
        self.buffer = _bind(lib, "gst_sample_get_buffer", _P, _P)
        self.size = _bind(lib, "gst_buffer_get_size", _N, _P)
        self.extract = _bind(lib, "gst_buffer_extract", _N, _P, _N, _P, _N)
        self.unref = _bind(lib, "gst_object_unref", None, _P)
        self.release = _bind(lib, "gst_mini_object_unref", None, _P)
        if not init(None, None, None):
            raise _Failure(20)
        for plugin in (b"pipewiresrc", b"videoconvert", b"capsfilter", b"pngenc", b"appsink"):
            factory = find(plugin)
            if not factory:
                raise _Failure(20)
            self.unref(factory)

    def frame(self, description, check_active):
        with ExitStack() as stack:
            error = _P()
            pipeline = self.parse(description, ct.byref(error))
            if pipeline:
                stack.callback(self.unref, pipeline)
            # A partial pipeline can exist even if the fd or target was rejected.
            if error:
                self.free_error(error)
                raise _Failure(25)
            if not pipeline:
                raise _Failure(25)
            sink = self.sink(pipeline, b"frame")
            if not sink:
                raise _Failure(25)
            stack.callback(self.unref, sink)
            bus = self.bus(pipeline)
            if not bus:
                raise _Failure(25)
            stack.callback(self.unref, bus)
            stack.callback(self.state, pipeline, 1)  # GST_STATE_NULL
            if not self.state(pipeline, 4):  # GST_STATE_PLAYING
                raise _Failure(25)
            # The chooser may return before the first frame exists. Keep
            # dispatching Closed notifications during negotiation and fail
            # promptly on a GStreamer error, without exposing native messages.
            deadline = time.monotonic_ns() + 5_000_000_000
            for _ in range(50):
                remaining = deadline - time.monotonic_ns()
                if remaining <= 0:
                    raise _Failure(26)
                sample = self.pull(sink, min(100_000_000, remaining))
                if sample:
                    stack.callback(self.release, sample)
                check_active()
                message = self.pop(bus, 2)  # GST_MESSAGE_ERROR
                if message:
                    self.release(message)
                    raise _Failure(25)
                if sample:
                    break
                if self.eos(sink):
                    raise _Failure(26)
            else:
                raise _Failure(26)
            buffer = self.buffer(sample)
            size = self.size(buffer) if buffer else 0
            if not 0 < size <= _MAX_BYTES:
                raise _Failure(26)
            data = ct.create_string_buffer(size)
            if self.extract(buffer, 0, data, size) != size or not _valid_png(data.raw):
                raise _Failure(26)
            return data.raw


def _capture():
    try:
        portal, media = _Portal(), _Media()
    except (AttributeError, OSError):
        raise _Failure(20) from None
    with ExitStack() as stack:
        handle = portal.new(None)
        if not handle:
            raise _Failure(21)
        stack.callback(portal.unref, handle)
        # WINDOW, no MULTIPLE, cursor hidden, no persistence or restore token.
        session = portal.wait(portal.create, portal.created, handle, _WINDOW, 0, 1, 0, None, None)
        if not session:
            raise _Failure(21)
        stack.callback(portal.unref, session)
        stack.callback(portal.close, session)
        if not portal.wait(portal.start, portal.started, session, None, None):
            raise _Failure(22)
        portal.check_active(session)
        node, serial = portal.selected(session)
        fd = portal.remote(session)
        if fd < 0:
            raise _Failure(25)
        stack.callback(os.close, fd)
        frame = media.frame(_pipeline(fd, node, serial), lambda: portal.check_active(session))
        portal.check_active(session)
        return frame


def _worker():
    if not _wayland():
        return 21
    if getattr(sys, "frozen", False):
        # The private entry point only writes to the parent's capture pipe.
        if not getattr(sys, "_MEIPASS", None) or os.environ.pop(_WORKER_ENV, None) != "1":
            return 21
        try:
            if not stat.S_ISFIFO(os.fstat(1).st_mode):
                return 21
        except OSError:
            return 21
    # Isolate binary output from any native diagnostics. The parent has
    # redirected stderr to /dev/null. No image files or persisted tokens.
    # This process alone owns the alarm. The kernel can terminate even a
    # blocked native picker or pipe write after the parent has disappeared.
    signal.signal(signal.SIGALRM, signal.SIG_DFL)
    signal.pthread_sigmask(signal.SIG_UNBLOCK, {signal.SIGALRM})
    signal.alarm(_TIMEOUT)
    try:
        with os.fdopen(os.dup(1), "wb") as output:
            os.dup2(2, 1)
            try:
                output.write(_capture())
            except _Failure as exc:
                return exc.args[0]
            return 0
    finally:
        signal.alarm(0)


if __name__ == "__main__" and sys.argv[1:] == ["--one-window"]:
    raise SystemExit(_worker())

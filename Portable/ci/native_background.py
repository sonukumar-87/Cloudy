"""Hosted-only concurrent appends to disposable, independently owned native editors."""

from concurrent.futures import ThreadPoolExecutor, wait
from contextlib import ExitStack, contextmanager
import multiprocessing
import os
from pathlib import Path
import subprocess
import sys
import threading
import time
import unittest
from unittest.mock import patch


HERE = Path(__file__).resolve()
PORTABLE = HERE.parents[1]


def _gate(system):
    if (sys.platform != system or os.getenv("CLOUDY_PORT_SMOKE") != "1"
            or os.getenv("RUNNER_ENVIRONMENT") != "github-hosted"):
        raise RuntimeError("Explicit hosted desktop opt-in required")
    if system == "linux" and (os.getenv("XDG_SESSION_TYPE") != "x11" or not os.getenv("XAUTHORITY")
                              or not os.getenv("DISPLAY", "").startswith(":")
                              or os.getenv("WAYLAND_DISPLAY") or os.getenv("WAYLAND_SOCKET")):
        raise RuntimeError("Private Xvfb session required")


@contextmanager
def _child(target, *args):
    context = multiprocessing.get_context("spawn")
    parent, child = context.Pipe()
    process = context.Process(target=target, args=(child, *args))
    process.start()
    child.close()
    try:
        yield process, parent
        process.join(5)
        if process.exitcode != 0:
            raise RuntimeError("Native fixture did not exit cleanly")
    finally:
        parent.close()
        if process.is_alive():
            process.terminate()
            process.join(3)
            if process.is_alive():
                process.kill()
                process.join()
        process.close()


def _receive(pipe, check, seconds=10):
    deadline = time.monotonic() + seconds
    while not pipe.poll(0.02):
        check()
        if time.monotonic() >= deadline:
            raise RuntimeError("Native fixture did not respond")
    check()
    return pipe.recv()


def _parallel(bg, rows, expected, check, *, admitted=None):
    # Bind by picker label, independently compare each process key with the
    # child we started, then release the callers together. Never retry a write.
    if len(rows) != len(expected) or len(expected) < 2 or {label for _, label in rows} != set(expected):
        raise AssertionError("Missing or ambiguous native editor")
    pids = set()
    jobs = []
    for token, label in rows:
        pid, suffix = expected[label]
        key = bg.process_key(token)
        if type(key) is not int or key != pid or pid <= 0 or pid == os.getpid() or key in pids:
            raise AssertionError("Picker did not bind a distinct child PID")
        pids.add(key)
        jobs.append((token, suffix))

    start = threading.Barrier(len(jobs), timeout=5)

    def write(token, suffix):
        start.wait()
        bg.append(token, suffix)

    check()
    with ThreadPoolExecutor(max_workers=len(jobs)) as workers:
        with ExitStack() as stack:
            if admitted:
                verify = stack.enter_context(admitted(pids))
            futures = [workers.submit(write, *job) for job in jobs]
            if admitted:
                verify()
        while wait(futures, timeout=0.01).not_done:
            check()
        for future in futures:
            future.result()
    check()


class WindowsParallelBackground(unittest.TestCase):
    def test_four_processes_keep_the_foreground_and_their_own_text(self):
        _gate("win32")
        with patch.object(sys, "path", [str(PORTABLE / "tests"), *sys.path]):
            from test_windows_background import _own_editor, _owned_foreground, bg

            api = bg.win._Win32()
            api.session()
            with _owned_foreground(api, bg.win._dll("user32")) as (front, check), ExitStack() as stack:
                owners = {}
                expected = {}
                pipes = []
                for index in range(4):
                    title, text = f"Cloudy editor {index}", f"Only {index} Ω"
                    child, pipe = stack.enter_context(_child(_own_editor, front, title, text))
                    root, edit, thread = _receive(pipe, check)
                    self.assertNotIn(front, (root, edit))
                    self.assertEqual(api._owner(root), (thread, child.pid))
                    self.assertEqual(api._owner(edit), (thread, child.pid))
                    owners[root] = child, thread, edit
                    expected["Notepad · " + title] = child.pid, text
                    pipes.append(pipe)

                overlap = threading.Barrier(len(pipes), timeout=5)

                class OwnEditor(bg._Editor):
                    def windows(self):
                        return list(reversed(owners))

                    def _notepad(self, hwnd):
                        # Same substitution as NativeBackground. No unrelated
                        # HWND can qualify. All EDIT and message checks are real.
                        child, thread, edit = owners[hwnd]
                        bg._check(child.is_alive() and self.api.foreground() == front
                                  and self.api._owner(hwnd) == (thread, child.pid)
                                  and self.api.child(hwnd, None, "EDIT", None) == edit)
                        return thread, child.pid

                    def append(self, pin, text, units):
                        # Already inside the real adapter's per-PID reservation.
                        overlap.wait()
                        return super().append(pin, text, units)

                with patch.object(bg, "_Editor", OwnEditor), patch.object(bg, "_issued", {}):
                    _parallel(bg, bg.targets(), expected, check)
                    # Each process checks its own EDIT before and after selecting
                    # a prefix. Crossed, missing and duplicate writes all fail.
                    for stage in ("select", "finish"):
                        for pipe in pipes:
                            pipe.send(stage)
                        for pipe in pipes:
                            self.assertEqual(_receive(pipe, check), stage)


class LinuxParallelBackground(unittest.TestCase):
    def test_private_bus_and_real_gtk_editors(self):
        _gate("linux")
        # Ubuntu's pyatspi, GTK and GI bindings belong to the distro interpreter.
        # Never carry an existing accessibility bus into the disposable session.
        env = dict(os.environ, GDK_BACKEND="x11", GSETTINGS_BACKEND="memory", GTK_CSD="0")
        for name in ("AT_SPI_BUS_ADDRESS", "DBUS_SESSION_BUS_ADDRESS", "NO_AT_BRIDGE"):
            env.pop(name, None)
        subprocess.run(["dbus-run-session", "--", "/usr/bin/python3", "-IB", str(HERE)],
                       env=env, check=True, timeout=60, stdin=subprocess.DEVNULL)


def _gtk_bounds(index):
    # Keep the foreground and four editors apart on the hosted 1280x900
    # Xvfb display, with room for Openbox decorations around each client.
    row, column = divmod(index, 3)
    return 40 + 300 * column, 90 + 240 * row, 260, 140


def _gtk_window(pipe, index):
    """One real GtkTextView per process. A separate non-editor holds focus."""
    _gate("linux")
    import gi
    gi.require_version("Gtk", "3.0")
    gi.require_version("Atk", "1.0")
    from gi.repository import GLib

    controller = index == 0
    name = "cloudy-ci-front" if controller else "cloudy-ci-editor"
    GLib.set_prgname(name)
    GLib.set_application_name(name)
    from gi.repository import Atk, Gtk
    window = Gtk.Window(title=f"Fixture {index}")
    Atk.get_root().set_name(name)
    x, y, width, height = _gtk_bounds(index)
    window.set_default_size(width, height)
    window.move(x, y)
    if controller:
        window.add(Gtk.Label(label="Foreground"))
    else:
        window.set_accept_focus(False)
        window.set_focus_on_map(False)
        pane = Gtk.ScrolledWindow()
        view = Gtk.TextView()
        buffer = view.get_buffer()
        buffer.set_text(f"Prefix {index}")
        pane.add(view)
        window.add(pane)
    window.show_all()
    if controller:
        window.present()
    ready = False
    lost = False

    def changed(*unused):
        nonlocal lost
        if ready and window.is_active() != controller:
            lost = True

    window.connect("notify::is-active", changed)

    def poll():
        nonlocal ready
        if not ready and window.get_mapped() and window.is_active() == controller:
            ready = True
            pipe.send("ready")
        if pipe.poll():
            valid = (pipe.recv() == "verify" and not lost and window.get_mapped()
                     and window.is_active() == controller)
            if not controller:
                actual = buffer.get_text(*buffer.get_bounds(), True)
                valid = valid and actual == f"Prefix {index} only {index}"
            pipe.send(valid)
            Gtk.main_quit()
            return False
        return True

    GLib.timeout_add(15, poll)
    GLib.timeout_add_seconds(40, Gtk.main_quit)
    with pipe:
        Gtk.main()
        window.destroy()


def _linux_group():
    _gate("linux")
    if not os.getenv("DBUS_SESSION_BUS_ADDRESS"):
        raise RuntimeError("Missing private session bus")
    sys.path.insert(0, str(PORTABLE))
    from cloudy_portable import linux, linux_background as bg
    from gi.repository import Gio

    # Start the accessibility service on this private session bus before
    # mapping any windows. No changes to desktop accessibility preferences.
    session = Gio.bus_get_sync(Gio.BusType.SESSION, None)
    address, = session.call_sync("org.a11y.Bus", "/org/a11y/bus", "org.a11y.Bus", "GetAddress",
                                 None, None, Gio.DBusCallFlags.NONE, 5000, None).unpack()
    os.environ["AT_SPI_BUS_ADDRESS"] = address
    _exercise_gtk(linux, bg)


def _exercise_gtk(linux, bg):
    with ExitStack() as stack:
        front, control = stack.enter_context(_child(_gtk_window, 0))
        if _receive(control, lambda: None) != "ready":
            raise RuntimeError("Foreground unavailable")
        x = stack.enter_context(linux._connect())
        window = x._foreground()
        focus = x._focused_child(window)
        pid = x.atom("_NET_WM_PID")

        def check():
            owner = int.from_bytes(x._property(window, pid, 6, 32), sys.byteorder)
            if not front.is_alive() or owner != front.pid or x._foreground() != window or x._focused_child(window) != focus:
                raise AssertionError("X11 foreground or keyboard focus changed")

        check()
        # Spawn every editor before waiting for registration. Each has its
        # own GTK main loop, PID, buffer and independent activation history.
        editors = [stack.enter_context(_child(_gtk_window, index)) for index in range(1, 5)]
        expected = {}
        for index, (child, pipe) in enumerate(editors, 1):
            if _receive(pipe, check) != "ready":
                raise RuntimeError("Editor unavailable")
            expected[f"Fixture — Fixture {index}"] = child.pid, f" only {index}"

        def check_group():
            check()
            if any(not child.is_alive() or child.pid == front.pid for child, _ in editors):
                raise AssertionError("GTK editor process unavailable")

        @contextmanager
        def admitted(pids):
            # AT-SPI calls share a bus. Hold it only until all four workers have
            # reserved their distinct PIDs, then let the real inserts proceed.
            def verify():
                until = time.monotonic() + 5
                while time.monotonic() < until:
                    with bg._lock:
                        ready = bg._busy == pids
                    check_group()
                    if ready:
                        return
                    time.sleep(0.01)
                raise AssertionError("Expected concurrent editor reservations")

            with bg._native:
                try:
                    yield verify
                except Exception:
                    # Revoke pending pins before releasing workers on a failed
                    # focus, process or reservation check.
                    for token, _ in rows:
                        bg.cancel_pending(token)
                    raise

        # Only the disposable GTK app name is eligible on this private bus.
        # Keep the real registry, process IDs, document checks and readback.
        with patch.dict(bg._EDITORS, {"cloudy-ci-editor": "Fixture"}, clear=True):
            until = time.monotonic() + 10
            while True:
                check_group()
                try:
                    rows = bg.targets()
                except RuntimeError:
                    rows = []
                if len(rows) == len(expected):
                    break
                if time.monotonic() >= until:
                    raise RuntimeError("AT-SPI did not expose four inactive editors")
                time.sleep(0.1)
            _parallel(bg, rows, expected, check_group, admitted=admitted)
        for _, pipe in editors:
            pipe.send("verify")
            if _receive(pipe, check) is not True:
                raise AssertionError("GTK editor text or activation changed")
        check()
        control.send("verify")
        if _receive(control, lambda: None) is not True:
            raise AssertionError("GTK foreground lost activation")


if __name__ == "__main__":
    _linux_group()

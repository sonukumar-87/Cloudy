"""Mock-only ScreenCast tests. No D-Bus, media plugins, display or helper launch."""

import ctypes as ct
import importlib.util
import os
from pathlib import Path
import stat
import struct
import subprocess
import sys
import threading
import unittest
from unittest.mock import Mock, call, patch
import zlib


_path = Path(__file__).resolve().parents[1] / "cloudy_portable" / "wayland.py"
_spec = importlib.util.spec_from_file_location("_cloudy_wayland_test", _path)
wl = importlib.util.module_from_spec(_spec)
with patch.object(ct, "CDLL", side_effect=AssertionError("native I/O on import")), \
        patch.object(subprocess, "run", side_effect=AssertionError("helper on import")):
    _spec.loader.exec_module(wl)

with patch.object(sys, "path", [str(_path.parents[1]), *sys.path]):
    from cloudy_portable import __main__ as cli, wayland as packaged


def _chunk(tag, data):
    return struct.pack(">I", len(data)) + tag + data + struct.pack(">I", zlib.crc32(tag + data))


# Synthetic RGB pixel, no fixture files.
_PNG = (b"\x89PNG\r\n\x1a\n" + _chunk(b"IHDR", struct.pack(">IIBBBBB", 1, 1, 8, 2, 0, 0, 0))
        + _chunk(b"IDAT", zlib.compress(b"\0\x00\x01\x02")) + _chunk(b"IEND", b""))


class PublicTests(unittest.TestCase):
    def setUp(self):
        patches = (patch.object(subprocess, "run"), patch.object(sys, "platform", "linux"),
                   patch.dict(os.environ, {"XDG_SESSION_TYPE": "wayland"}, clear=True),
                   patch.object(ct, "CDLL", side_effect=AssertionError("native I/O in parent")))
        self.run = patches[0].start()
        self.addCleanup(patches[0].stop)
        for item in patches[1:]:
            item.start()
            self.addCleanup(item.stop)

    def test_only_explicit_native_wayland(self):
        for platform, session in (("linux", ""), ("linux", "x11"), ("darwin", "wayland")):
            with patch.object(sys, "platform", platform), patch.dict(os.environ, XDG_SESSION_TYPE=session):
                with self.assertRaisesRegex(RuntimeError, "wayland-required"):
                    wl.capture_window()
        with patch.object(sys, "frozen", True, create=True):
            with self.assertRaisesRegex(RuntimeError, "portal-helper-unavailable"):
                wl.capture_window()
        self.run.assert_not_called()

    def test_fixed_command_bounded_wait_png_only(self):
        self.run.return_value = subprocess.CompletedProcess([], 0, _PNG)
        self.assertEqual(wl.capture_window(), _PNG)
        self.run.assert_called_once_with(
            [sys.executable, "-ISB", str(_path), "--one-window"],
            stdin=subprocess.DEVNULL, stdout=subprocess.PIPE, stderr=subprocess.DEVNULL,
            shell=False, timeout=90, check=False)
        for invalid in (b"", b"noise" + _PNG, _PNG[:-1], _PNG[:16] + b"\xff" * 4 + _PNG[20:]):
            self.run.return_value = subprocess.CompletedProcess([], 0, invalid)
            with self.assertRaisesRegex(RuntimeError, "portal-frame-unavailable"):
                wl.capture_window()

    def test_frozen_helper_reenters_only_this_bundle_and_checks_the_same_frame(self):
        with patch.object(sys, "frozen", True, create=True), \
                patch.object(sys, "_MEIPASS", str(_path.parent), create=True), \
                patch.object(os.path, "isfile", side_effect=AssertionError("no loose source")), \
                patch.dict(os.environ, LD_LIBRARY_PATH="bundle"):
            self.run.return_value = subprocess.CompletedProcess([], 0, _PNG)
            self.assertEqual(wl.capture_window(), _PNG)
            self.run.assert_called_once_with(
                [sys.executable, "--cloudy-wayland-one-window"], stdin=subprocess.DEVNULL,
                stdout=subprocess.PIPE, stderr=subprocess.DEVNULL, shell=False, timeout=90,
                check=False, env={**os.environ, wl._WORKER_ENV: "1"})
            self.assertNotIn(wl._WORKER_ENV, os.environ)
            for code, data, reason in ((23, _PNG, "single-window-required"),
                                       (0, _PNG + _PNG, "portal-frame-unavailable")):
                self.run.reset_mock()
                self.run.return_value = subprocess.CompletedProcess([], code, data)
                with self.assertRaisesRegex(RuntimeError, reason):
                    wl.capture_window()
                self.run.assert_called_once()
            with patch.object(sys, "executable", "cloudy"):
                self.run.reset_mock()
                with self.assertRaisesRegex(RuntimeError, "portal-helper-unavailable"):
                    wl.capture_window()
                self.run.assert_not_called()

    def test_frozen_entry_requires_exact_arguments_wayland_marker_and_pipe(self):
        with patch.object(sys, "frozen", True, create=True), \
                patch.object(sys, "_MEIPASS", str(_path.parent), create=True), \
                patch.object(sys, "argv", [sys.executable, wl._FROZEN_ARG]), \
                patch.object(cli, "desktop", side_effect=AssertionError("started desktop")), \
                patch.object(packaged, "_capture", return_value=_PNG) as capture, \
                patch.object(packaged, "signal") as signals, \
                patch.object(os, "fstat") as info, patch.object(os, "dup", return_value=12), \
                patch.object(os, "dup2") as redirect, patch.object(os, "fdopen") as output:
            self.assertEqual(cli.main(), 21)  # no worker marker
            with patch.dict(os.environ, {wl._WORKER_ENV: "1", "XDG_SESSION_TYPE": "x11"}):
                self.assertEqual(cli.main(), 21)
            with patch.dict(os.environ, {wl._WORKER_ENV: "1"}), patch.object(sys, "stderr"):
                with self.assertRaises(SystemExit):
                    cli.main([wl._FROZEN_ARG, "--doctor"])
            info.return_value.st_mode = stat.S_IFREG
            with patch.dict(os.environ, {wl._WORKER_ENV: "1"}):
                self.assertEqual(cli.main(), 21)
            capture.assert_not_called()
            signals.alarm.assert_not_called()
            redirect.assert_not_called()
            info.return_value.st_mode = stat.S_IFIFO
            with patch.dict(os.environ, {wl._WORKER_ENV: "1"}):
                self.assertEqual(cli.main(), 0)
                self.assertNotIn(wl._WORKER_ENV, os.environ)
            redirect.assert_called_once_with(2, 1)
            capture.assert_called_once_with()
            signals.signal.assert_called_once_with(signals.SIGALRM, signals.SIG_DFL)
            signals.pthread_sigmask.assert_called_once_with(signals.SIG_UNBLOCK, {signals.SIGALRM})
            self.assertEqual(signals.alarm.call_args_list, [call(90), call(0)])
            output.return_value.__enter__.return_value.write.assert_called_once_with(_PNG)
            self.run.assert_not_called()

    def test_worker_alarm_covers_native_wait_and_timeout_discards_output(self):
        with patch.object(wl, "signal") as signals, patch.object(os, "fdopen") as output, \
                patch.object(os, "dup", return_value=12), patch.object(os, "dup2"), \
                patch.object(wl, "_capture") as capture:
            def denied():
                signals.alarm.assert_called_once_with(90)
                raise wl._Failure(22)

            capture.side_effect = denied
            self.assertEqual(wl._worker(), 22)
            self.assertEqual(signals.alarm.call_args_list, [call(90), call(0)])
            output.return_value.__enter__.return_value.write.assert_not_called()
            signals.SIGALRM = 14
            self.run.return_value = subprocess.CompletedProcess([], -14, _PNG)
            with self.assertRaisesRegex(RuntimeError, "^portal-timeout$"):
                wl.capture_window()
            self.run.assert_called_once()

    def test_shutdown_during_spawn_waits_for_owner_to_reap_picker(self):
        entered, stop, reaped = threading.Event(), threading.Event(), threading.Event()
        token = Mock(event=stop, deadline=wl.time.monotonic() + 10)
        token.is_set = stop.is_set
        process = Mock()
        process.poll.return_value = None
        process.communicate.side_effect = lambda: (reaped.set(), None)

        def spawn(*args, **kwargs):
            entered.set()
            stop.wait(2)
            return process

        def request():
            try:
                wl.capture_window(token)
            except RuntimeError as error:
                errors.append(str(error))

        errors = []
        with patch.object(subprocess, "Popen", side_effect=spawn):
            owner = threading.Thread(target=request)
            owner.start()
            try:
                self.assertTrue(entered.wait(2))
                stop.set()
                wl.wait_for_picker(stop)
                self.assertTrue(reaped.is_set())
            finally:
                stop.set()
                owner.join(2)
        self.assertFalse(owner.is_alive())
        self.assertEqual(errors, ["portal-cancelled-or-denied"])
        process.kill.assert_called_once_with()
        process.communicate.assert_called_once_with()
        self.assertNotIn(stop, wl._pending)

    def test_frozen_request_honors_deadline_before_picker_and_after_read(self):
        token = Mock(deadline=5)
        token.is_set.return_value = False
        with patch.object(sys, "frozen", True, create=True), \
                patch.object(sys, "_MEIPASS", str(_path.parent), create=True), \
                patch.object(subprocess, "Popen") as spawn:
            with patch.object(wl.time, "monotonic", return_value=5), \
                    self.assertRaisesRegex(RuntimeError, "portal-timeout"):
                wl.capture_window(token)
            spawn.assert_not_called()
            task = spawn.return_value
            task.returncode = task.poll.return_value = 0
            task.communicate.return_value = (_PNG, None)
            with patch.object(wl.time, "monotonic", side_effect=[1, 1, 2, 5]), \
                    self.assertRaisesRegex(RuntimeError, "portal-timeout"):
                wl.capture_window(token)
            spawn.assert_called_once_with([sys.executable, wl._FROZEN_ARG],
                                          stdin=subprocess.DEVNULL, stdout=subprocess.PIPE,
                                          stderr=subprocess.DEVNULL, shell=False,
                                          env={**os.environ, wl._WORKER_ENV: "1"})
            self.run.assert_not_called()

    def test_incomplete_or_corrupt_first_frame_does_not_count_as_capture(self):
        for png in (_PNG[:33] + _PNG[-12:], _PNG[:-13] + b"x" + _PNG[-12:], _PNG + _PNG):
            self.run.return_value = subprocess.CompletedProcess([], 0, png)
            with self.assertRaisesRegex(RuntimeError, "portal-frame-unavailable"):
                wl.capture_window()

    def test_stop_reaps_the_chooser_and_drops_late_pixels(self):
        token = Mock(deadline=wl.time.monotonic() + 10)
        with patch.object(subprocess, "Popen") as spawn:
            task = spawn.return_value
            token.is_set.return_value = True
            with self.assertRaisesRegex(RuntimeError, "cancelled-or-denied"):
                wl.capture_window(token)
            spawn.assert_not_called()
            token.is_set.side_effect = [False, False, True]
            task.poll.return_value = None
            task.communicate.side_effect = [subprocess.TimeoutExpired("window", .1), (_PNG, None)]
            with self.assertRaisesRegex(RuntimeError, "cancelled-or-denied"):
                wl.capture_window(token)
            spawn.assert_called_once()
            task.kill.assert_called_once()
            self.assertEqual(task.communicate.call_count, 2)
            self.run.assert_not_called()

    def test_portal_short_poll_keeps_one_request_until_completion(self):
        token = Mock(deadline=wl.time.monotonic() + 10)
        token.is_set.return_value = False
        with patch.object(subprocess, "Popen") as spawn:
            task = spawn.return_value
            task.communicate.side_effect = [subprocess.TimeoutExpired("window", .1), (_PNG, None)]
            task.returncode = task.poll.return_value = 0
            self.assertEqual(wl.capture_window(token), _PNG)
            spawn.assert_called_once()
            task.kill.assert_not_called()
            self.run.assert_not_called()

    def test_plain_stop_event_keeps_the_independent_helper_timeout(self):
        stop = threading.Event()
        with patch.object(subprocess, "Popen") as spawn, \
                patch.object(wl.time, "monotonic", side_effect=[0, 0, 0, wl._TIMEOUT]):
            task = spawn.return_value
            task.poll.return_value = None
            task.communicate.side_effect = [subprocess.TimeoutExpired("window", .1), (b"", None)]
            with self.assertRaisesRegex(RuntimeError, "^portal-timeout$"):
                wl.capture_window(stop)
            spawn.assert_called_once()
            task.kill.assert_called_once_with()
            self.assertEqual(task.communicate.call_count, 2)
        self.assertNotIn(stop, wl._pending)
        self.run.assert_not_called()

    def test_stop_or_deadline_during_final_validation_discards_completed_frame(self):
        for reason in ("portal-cancelled-or-denied", "portal-timeout"):
            stop = threading.Event()
            token = Mock(event=stop, deadline=5, is_set=stop.is_set)
            validate = wl._valid_png

            def validate_then_stop(data):
                valid = validate(data)
                if reason == "portal-timeout":
                    clock.return_value = token.deadline
                else:
                    stop.set()
                return valid

            with self.subTest(reason=reason), patch.object(subprocess, "Popen") as spawn, \
                    patch.object(wl.time, "monotonic", return_value=1) as clock, \
                    patch.object(wl, "_valid_png", side_effect=validate_then_stop):
                task = spawn.return_value
                task.returncode = task.poll.return_value = 0
                task.communicate.return_value = (_PNG, None)
                with self.assertRaisesRegex(RuntimeError, "^" + reason + "$"):
                    wl.capture_window(token)
                spawn.assert_called_once()
                task.kill.assert_not_called()
                self.assertNotIn(stop, wl._pending)
        self.run.assert_not_called()

    def test_errors_are_sanitized_and_never_retried(self):
        for code, reason in ((20, "portal-dependencies-unavailable"), (22, "portal-cancelled-or-denied"),
                             (23, "single-window-required"), (-1, "portal-capture-failed")):
            self.run.reset_mock()
            self.run.return_value = subprocess.CompletedProcess([], code, b"private")
            with self.assertRaisesRegex(RuntimeError, "^" + reason + "$"):
                wl.capture_window()
            self.run.assert_called_once()
        self.run.side_effect = subprocess.TimeoutExpired("private", 90, b"private")
        with self.assertRaisesRegex(RuntimeError, "^portal-timeout$"):
            wl.capture_window()


class PortalTests(unittest.TestCase):
    def setUp(self):
        # Native mock values stand for references, never real pointers or FDs.
        self.lib = lib = Mock()
        lib.xdp_portal_initable_new.return_value = 11
        lib.xdp_portal_create_screencast_session.side_effect = lambda *a: a[-2](11, 12, None)
        lib.xdp_portal_create_screencast_session_finish.return_value = 13
        lib.xdp_session_start.side_effect = lambda *a: a[-2](13, 14, None)
        lib.xdp_session_start_finish.return_value = 1
        lib.g_main_context_iteration.return_value = 0
        lib.xdp_session_get_session_state.return_value = 1
        lib.xdp_session_get_streams.return_value = 21
        lib.g_variant_get_type_string.side_effect = {21: b"a(ua{sv})", 26: b"t"}.__getitem__
        lib.g_variant_n_children.return_value = 1
        lib.g_variant_get_child_value.side_effect = lambda obj, i: {
            (21, 0): 22, (22, 0): 23, (22, 1): 24}[(obj, i)]
        self.props = {b"source_type": 25, b"pipewire-serial": 26}
        lib.g_variant_lookup_value.side_effect = lambda _, key, kind: self.props.get(key)
        self.values = {25: 2, 23: 81}
        lib.g_variant_get_uint32.side_effect = self.values.__getitem__
        lib.g_variant_get_uint64.return_value = 9876543210
        lib.xdp_session_open_pipewire_remote.return_value = 42
        lib.gst_init_check.return_value = 1
        lib.gst_element_factory_find.return_value = 30
        lib.gst_parse_launch.return_value = 31
        lib.gst_bin_get_by_name.return_value = 32
        lib.gst_element_set_state.return_value = 1
        lib.gst_element_get_bus.return_value = 35
        lib.gst_bus_pop_filtered.return_value = None
        lib.gst_app_sink_is_eos.return_value = 0
        lib.gst_app_sink_try_pull_sample.return_value = 33
        lib.gst_sample_get_buffer.return_value = 34
        lib.gst_buffer_get_size.return_value = len(_PNG)

        def extract(buf, offset, out, size):
            self.assertEqual((buf, offset, size), (34, 0, len(_PNG)))
            out.raw = _PNG
            return size

        lib.gst_buffer_extract.side_effect = extract
        load = patch.object(ct, "CDLL", return_value=lib)
        self.load = load.start()
        self.addCleanup(load.stop)
        close = patch.object(os, "close")
        self.close = close.start()
        self.addCleanup(close.stop)

    def test_single_nonpersistent_selection_and_cleanup(self):
        self.assertEqual(wl._capture(), _PNG)
        lib = self.lib
        self.assertEqual(self.load.call_args_list, [call("libportal.so.1"), call("libgstapp-1.0.so.0")])
        self.assertEqual(lib.xdp_portal_create_screencast_session.call_args.args[:-2],
                         (11, 2, 0, 1, 0, None, None))
        self.assertEqual(lib.xdp_session_start.call_args.args[:-2], (13, None, None))
        lib.xdp_session_open_pipewire_remote.assert_called_once_with(13)
        description = lib.gst_parse_launch.call_args.args[0]
        self.assertIn(b"pipewiresrc fd=42 target-object=9876543210 num-buffers=1", description)
        self.assertIn(b"pngenc snapshot=true", description)
        self.assertNotIn(b"path=", description)
        self.assertIn(b"node.dont-fallback=(string)true", description)
        self.assertIn(b"node.dont-reconnect=(string)true", description)
        lib.gst_app_sink_try_pull_sample.assert_called_once_with(32, 100_000_000)
        self.assertEqual(lib.gst_element_set_state.call_args_list, [call(31, 4), call(31, 1)])
        lib.gst_mini_object_unref.assert_called_once_with(33)
        self.close.assert_called_once_with(42)
        lib.xdp_session_close.assert_called_once_with(13)
        self.assertEqual(lib.g_object_unref.call_args_list, [call(13), call(11)])
        self.assertCountEqual([c.args[0] for c in lib.g_variant_unref.call_args_list], range(21, 27))

    def test_missing_portal_size_waits_for_first_sample_without_reconnecting(self):
        lib = self.lib
        lib.gst_app_sink_try_pull_sample.side_effect = [None, None, 33]
        self.assertEqual(wl._capture(), _PNG)
        self.assertEqual(lib.gst_app_sink_try_pull_sample.call_count, 3)
        lib.xdp_session_open_pipewire_remote.assert_called_once_with(13)
        lib.gst_parse_launch.assert_called_once()
        lib.gst_buffer_extract.assert_called_once()

    def test_stream_error_stops_without_waiting_out_the_frame_timeout(self):
        lib = self.lib
        lib.gst_app_sink_try_pull_sample.return_value = None
        lib.gst_bus_pop_filtered.return_value = 36
        with self.assertRaisesRegex(wl._Failure, "25"):
            wl._capture()
        lib.gst_bus_pop_filtered.assert_called_once_with(35, 2)
        lib.gst_mini_object_unref.assert_called_once_with(36)
        lib.gst_app_sink_try_pull_sample.assert_called_once()
        lib.gst_object_unref.assert_any_call(35)
        lib.gst_buffer_extract.assert_not_called()
        lib.xdp_session_close.assert_called_once_with(13)
        self.close.assert_called_once_with(42)

    def test_closed_during_wait_or_early_eos_discards_the_stream(self):
        lib = self.lib
        lib.gst_app_sink_try_pull_sample.return_value = None
        lib.xdp_session_get_session_state.side_effect = [1, 2]
        with self.assertRaisesRegex(wl._Failure, "24"):
            wl._capture()
        lib.xdp_session_get_session_state.side_effect = None
        lib.gst_app_sink_is_eos.return_value = 1
        with self.assertRaisesRegex(wl._Failure, "26"):
            wl._capture()
        self.assertEqual(lib.gst_app_sink_try_pull_sample.call_count, 2)
        self.assertEqual(self.close.call_count, 2)
        lib.gst_buffer_extract.assert_not_called()

    def test_older_portal_uses_only_node_on_restricted_connection(self):
        del self.props[b"pipewire-serial"]
        self.assertEqual(wl._capture(), _PNG)
        description = self.lib.gst_parse_launch.call_args.args[0]
        self.assertIn(b"fd=42 path=81 num-buffers=1", description)
        self.assertIn(b"node.dont-fallback=(string)true", description)
        self.assertIn(b"node.dont-reconnect=(string)true", description)

    def test_no_plugins_no_portal(self):
        self.lib.gst_element_factory_find.return_value = None
        with self.assertRaisesRegex(wl._Failure, "20"):
            wl._capture()
        self.lib.xdp_portal_initable_new.assert_not_called()

    def test_cancelled_or_closed_never_opens_pipewire(self):
        self.lib.xdp_session_start_finish.return_value = 0
        with self.assertRaisesRegex(wl._Failure, "22"):
            wl._capture()
        self.lib.xdp_session_start_finish.return_value = 1
        self.lib.xdp_session_get_session_state.return_value = 2
        with self.assertRaisesRegex(wl._Failure, "24"):
            wl._capture()
        self.assertEqual(self.lib.xdp_session_close.call_count, 2)
        self.lib.xdp_session_open_pipewire_remote.assert_not_called()
        self.lib.gst_parse_launch.assert_not_called()

    def test_monitor_virtual_missing_or_multiple_streams_fail_before_fd(self):
        for value in (0, 1, 3, 4):
            self.values[25] = value
            with self.assertRaisesRegex(wl._Failure, "23"):
                wl._capture()
        self.values[25] = 2
        for props in ({}, {b"source_type": 25, b"position": 27}):
            with patch.dict(self.props, props, clear=True), self.assertRaisesRegex(wl._Failure, "23"):
                wl._capture()
        for count in (0, 2):
            self.lib.g_variant_n_children.return_value = count
            with self.assertRaisesRegex(wl._Failure, "23"):
                wl._capture()
        self.lib.xdp_session_open_pipewire_remote.assert_not_called()
        self.lib.gst_parse_launch.assert_not_called()

    def test_revocation_discards_even_a_complete_frame(self):
        self.lib.xdp_session_get_session_state.side_effect = [1, 1, 2]
        with self.assertRaisesRegex(wl._Failure, "24"):
            wl._capture()
        self.lib.gst_buffer_extract.assert_called_once()
        self.close.assert_called_once_with(42)
        self.lib.xdp_session_close.assert_called_once_with(13)

    def test_sample_racing_stream_error_is_discarded_and_released(self):
        self.lib.gst_bus_pop_filtered.return_value = 36
        with self.assertRaisesRegex(wl._Failure, "25"):
            wl._capture()
        self.lib.gst_buffer_extract.assert_not_called()
        self.assertCountEqual(self.lib.gst_mini_object_unref.call_args_list, [call(33), call(36)])
        self.close.assert_called_once_with(42)

    def test_bad_fd_and_injected_or_wildcard_selection_never_start(self):
        for args in ((-1, 1, None), (3, 0xFFFFFFFF, None), (10, 1, 0),
                     (10, 1, "3 ! filesink"), (10, True, None), (10, 1, 2**64)):
            with self.assertRaises(wl._Failure):
                wl._pipeline(*args)
        self.lib.xdp_session_open_pipewire_remote.return_value = -1
        with self.assertRaisesRegex(wl._Failure, "25"):
            wl._capture()
        self.lib.gst_parse_launch.assert_not_called()
        self.close.assert_not_called()

    def test_partial_pipeline_is_rejected_without_playing(self):
        def partial(_, error):
            ct.cast(error, ct.POINTER(ct.c_void_p))[0] = 123
            return 31

        self.lib.gst_parse_launch.side_effect = partial
        with self.assertRaisesRegex(wl._Failure, "25"):
            wl._capture()
        self.lib.gst_element_set_state.assert_not_called()
        self.lib.gst_object_unref.assert_called_with(31)
        self.close.assert_called_once_with(42)
        self.lib.xdp_session_close.assert_called_once_with(13)

    def test_timeout_and_oversize_release_stream_without_extraction(self):
        self.lib.gst_app_sink_try_pull_sample.return_value = None
        with self.assertRaisesRegex(wl._Failure, "26"):
            wl._capture()
        self.lib.gst_app_sink_try_pull_sample.return_value = 33
        self.lib.gst_buffer_get_size.return_value = wl._MAX_BYTES + 1
        with self.assertRaisesRegex(wl._Failure, "26"):
            wl._capture()
        self.lib.gst_buffer_extract.assert_not_called()
        self.assertEqual(self.close.call_count, 2)
        self.assertEqual(self.lib.xdp_session_close.call_count, 2)

"""Offline model setup using tiny synthetic files and an in-memory HTTP double."""

from contextlib import redirect_stderr, redirect_stdout
import hashlib
import importlib.util
import io
from pathlib import Path
import sys
import tempfile
import threading
import unittest
from unittest.mock import Mock, patch
import urllib.request


_ROOT = Path(__file__).resolve().parents[1]
_spec = importlib.util.spec_from_file_location("_install_under_test", _ROOT / "cloudy_portable/voice.py")
voice = importlib.util.module_from_spec(_spec)
_spec.loader.exec_module(voice)


class ModelInstallTests(unittest.TestCase):
    def setUp(self):
        scratch = tempfile.TemporaryDirectory(dir=_ROOT)
        self.addCleanup(scratch.cleanup)
        self.root = Path(scratch.name)
        self.folder = self.root / "model"
        self.cancel = threading.Event()
        self.names = list(voice._FILES)
        self.data = {name: ("fixture-" + name).encode() for name in self.names}
        pins = {name: hashlib.sha256(data).hexdigest() for name, data in self.data.items()}
        self.directory = Mock(return_value=self.folder)
        self.builder = Mock()
        self.open = self.builder.return_value.open
        self.open.side_effect = self.response
        self.reads = []
        self.progress = []
        self.expected = [(i, len(pins)) for i in range(1, len(pins) + 1)]
        for item in (patch.object(voice, "_FILES", pins),
                     patch.object(voice, "_model_dir", self.directory),
                     patch.object(voice, "_READ_SIZE", 5),
                     patch.object(urllib.request, "build_opener", self.builder)):
            item.start()
            self.addCleanup(item.stop)

    def response(self, url, *, timeout):
        self.assertTrue(url.startswith(voice._BASE))
        self.assertTrue(0 < timeout <= 60)
        source = io.BytesIO(self.data[url.removeprefix(voice._BASE)])
        read = source.read

        def bounded(size):
            self.assertTrue(0 < size <= voice._READ_SIZE)
            self.reads.append(size)
            return read(size)

        source.read = bounded
        return source

    def seed(self, contents):
        self.folder.mkdir()
        for name, data in contents.items():
            (self.folder / name).write_bytes(data)

    def assert_installation(self, expected):
        # No leftover scratch or backup trees in the normal failure cases.
        self.assertEqual(list(self.root.iterdir()), [] if expected is None else [self.folder])
        if expected is not None:
            self.assertEqual({p.name: p.read_bytes() for p in self.folder.iterdir()}, expected)

    def install(self):
        return voice.install_model(lambda done, total: self.progress.append((done, total)), self.cancel)

    def test_fresh_install_and_fully_cached_recheck_without_network(self):
        self.assertIsNone(self.install())
        self.assert_installation(self.data)
        self.assertEqual(self.progress, self.expected)
        self.assertEqual(self.open.call_count, len(self.data))
        self.assertGreater(len(self.reads), len(self.data))
        self.builder.reset_mock()
        self.progress.clear()
        self.assertIsNone(self.install())
        self.builder.assert_not_called()
        self.assertEqual(self.progress, self.expected)
        self.assert_installation(self.data)

    def test_repair_counts_cached_hits_and_replaces_only_after_verification(self):
        a, b, c, d = self.names
        original = {a: self.data[a], b: b"old", d: self.data[d]}
        self.seed(original)

        def progress(done, total):
            self.assertEqual({p.name: p.read_bytes() for p in self.folder.iterdir()}, original)
            self.progress.append((done, total))

        voice.install_model(progress, self.cancel)
        self.assertEqual(self.progress, self.expected)
        self.assertEqual([c.args[0] for c in self.open.call_args_list], [voice._BASE + b, voice._BASE + c])
        self.assert_installation(self.data)

    def test_cached_copy_fallback_without_hardlinks(self):
        self.seed({self.names[0]: self.data[self.names[0]]})
        with patch.object(Path, "hardlink_to", side_effect=OSError):
            self.install()
        self.assert_installation(self.data)
        self.assertEqual(self.progress, self.expected)
        self.assertEqual(self.open.call_count, len(self.data) - 1)

    def test_precancelled_never_resolves_a_path_or_opens_a_connection(self):
        self.cancel.set()
        with self.assertRaises(InterruptedError):
            self.install()
        self.directory.assert_not_called()
        self.builder.assert_not_called()
        self.assertEqual(self.progress, [])

    def test_overlapping_install_is_refused_without_duplicate_requests(self):
        def progress(done, total):
            if done == 1:
                with self.assertRaisesRegex(RuntimeError, "already in progress"):
                    voice.install_model()

        voice.install_model(progress)
        self.assertEqual(self.open.call_count, len(self.data))
        self.assert_installation(self.data)

    def test_oversized_stream_stops_at_limit_plus_one_without_writing_excess(self):
        # One reusable block stands in for a response that never reaches EOF.
        block = bytes(256 * 1024)
        source = Mock()
        source.read.side_effect = lambda size: block[:size]
        dest = Mock()
        dest.write.side_effect = len
        with patch.object(voice, "_READ_SIZE", len(block)):
            self.assertFalse(voice._verified_stream(source, "config.json", self.cancel, dest))
        reads = [c.args[0] for c in source.read.call_args_list]
        self.assertTrue(all(0 < size <= len(block) for size in reads))
        self.assertEqual(sum(reads), 32_000_001)
        self.assertEqual(dest.write.call_count, len(reads) - 1)

    def test_cancel_during_cache_hash_never_downloads(self):
        self.seed(self.data)
        path = self.folder / self.names[0]
        source = io.BytesIO(self.data[path.name])
        read = source.read

        def cancel_read(size):
            self.cancel.set()
            return read(size)

        source.read = Mock(side_effect=cancel_read)
        with patch.object(Path, "open", return_value=source), self.assertRaises(InterruptedError):
            self.install()
        source.read.assert_called_once_with(voice._READ_SIZE)
        self.assertTrue(source.closed)
        self.builder.assert_not_called()
        self.assertEqual(self.progress, [])
        self.assert_installation(self.data)

    def test_cancel_during_network_read_discards_staged_files(self):
        source = io.BytesIO(b"unfinished")
        read = source.read

        def cancel_read(size):
            self.cancel.set()
            return read(size)

        source.read = Mock(side_effect=cancel_read)
        self.open.side_effect = [io.BytesIO(self.data[self.names[0]]), source]
        with self.assertRaises(InterruptedError):
            self.install()
        self.assertEqual(self.progress, self.expected[:1])
        source.read.assert_called_once_with(voice._READ_SIZE)
        self.assertTrue(source.closed)
        self.assert_installation(None)

    def test_cancel_during_blocking_open_takes_priority_over_network_error(self):
        def timeout(*args, **kwargs):
            self.cancel.set()
            raise TimeoutError("private fixture detail")

        self.open.side_effect = timeout
        with self.assertRaises(InterruptedError) as caught:
            self.install()
        self.assertEqual(caught.exception.args, ())
        self.assertEqual(self.progress, [])
        self.assert_installation(None)

    def test_cancelling_last_progress_prevents_publication(self):
        original = {self.names[0]: self.data[self.names[0]]}
        self.seed(original)

        def progress(done, total):
            if done == total:
                self.cancel.set()

        with self.assertRaises(InterruptedError):
            voice.install_model(progress, self.cancel)
        self.assertTrue(self.cancel.is_set())
        self.assert_installation(original)

    def test_late_integrity_failure_leaves_existing_installation_intact(self):
        original = {self.names[0]: self.data[self.names[0]], self.names[2]: b"old"}
        self.seed(original)
        self.open.side_effect = [io.BytesIO(self.data[name]) for name in self.names[1:3]] + [io.BytesIO(b"bad")]
        with self.assertRaises(RuntimeError) as caught:
            self.install()
        self.assertEqual(str(caught.exception), voice._INSTALL_FAILED)
        self.assertEqual(self.progress, self.expected[:-1])
        self.assert_installation(original)

    def test_download_error_or_callback_failure_is_sanitized_and_cleans_up(self):
        for location in ("open", "callback"):
            with self.subTest(location=location):
                private = OSError("private fixture information")
                self.open.side_effect = private if location == "open" else self.response
                progress = Mock(side_effect=private) if location == "callback" else None
                with self.assertRaises(RuntimeError) as caught:
                    voice.install_model(progress)
                self.assertEqual(str(caught.exception), voice._INSTALL_FAILED)
                self.assertTrue(caught.exception.__suppress_context__)
                self.assert_installation(None)

    def test_failed_or_cancelled_directory_switch_restores_previous_files(self):
        original = {self.names[1]: b"old"}
        self.seed(original)
        rename = Path.rename
        for fault in ("cancel", "failure"):
            with self.subTest(fault=fault):
                self.cancel.clear()

                def switch(path, target):
                    if path.name == "new" and fault == "failure":
                        raise PermissionError("private path")
                    result = rename(path, target)
                    if path == self.folder and fault == "cancel":
                        self.cancel.set()
                    return result

                with patch.object(Path, "rename", switch), self.assertRaises(
                        InterruptedError if fault == "cancel" else RuntimeError):
                    self.install()
                self.assert_installation(original)

    def test_unexpected_or_concurrently_changed_contents_never_removed(self):
        original = {"keep.txt": b"untouched"}
        self.seed(original)
        with self.assertRaises(RuntimeError):
            self.install()
        self.builder.assert_not_called()
        self.assert_installation(original)
        self.folder.joinpath("keep.txt").unlink()

        def change(done, total):
            if done == total:
                self.folder.joinpath("keep.txt").write_bytes(original["keep.txt"])

        with self.assertRaises(RuntimeError):
            voice.install_model(change)
        self.assert_installation(original)

    def test_cli_requires_explicit_install_and_retains_status_and_exit_codes(self):
        out, err = io.StringIO(), io.StringIO()
        with redirect_stdout(out), redirect_stderr(err), patch.object(voice, "doctor", return_value={}), \
                patch.object(sys, "argv", ["voice"]):
            self.assertEqual(voice._main(), 0)
            self.builder.assert_not_called()
            sys.argv.append("--install-model")
            self.open.side_effect = TimeoutError("private URL")
            self.assertEqual(voice._main(), 1)
            self.open.side_effect = self.response
            self.assertEqual(voice._main(), 0)
        self.assertEqual(err.getvalue().strip(), voice._INSTALL_FAILED)
        self.assertEqual(out.getvalue().strip(), "Parakeet v3 int8 verified.")
        self.assert_installation(self.data)

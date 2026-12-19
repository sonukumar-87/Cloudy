import hashlib
from pathlib import Path
import tempfile
import unittest

from verify_downloads import verify


class ReleaseTest(unittest.TestCase):
    def setUp(self):
        temp = tempfile.TemporaryDirectory()
        self.addCleanup(temp.cleanup)
        self.folder = Path(temp.name)
        self.tag = "v1.1.0-preview.7"
        for suffix in ("arm64.dmg", "windows-x64.exe", "linux-x64.tar.gz"):
            name = f"Cloudy-{self.tag[1:]}-{suffix}"
            data = name.encode()
            (self.folder / name).write_bytes(data)
            mode = " *" if suffix.endswith(".exe") else "  "
            line = hashlib.sha256(data).hexdigest() + mode + name
            (self.folder / (name + ".sha256")).write_bytes((line + "\r\n").encode())
        self.sidecar = next(self.folder.glob("*.exe.sha256"))

    def test_windows_binary_and_unix_text_markers(self):
        verify(self.folder, self.tag)
        for checksum in self.folder.glob("*.sha256"):
            file = checksum.with_suffix("")
            digest = hashlib.sha256(file.read_bytes()).hexdigest()
            self.assertEqual(checksum.read_bytes(), f"{digest}  {file.name}\n".encode())

    def test_wrong_filename_marker_or_extra_line(self):
        line = self.sidecar.read_text()
        for bad in (line.replace(".exe", ".bin"), line.replace("*", "-"), line + line):
            self.sidecar.write_text(bad)
            with self.assertRaises(ValueError):
                verify(self.folder, self.tag)

    def test_bad_data_preserves_original_checksums(self):
        original = self.sidecar.read_bytes()
        next(self.folder.glob("*.tar.gz")).write_bytes(b"damaged")
        with self.assertRaises(ValueError):
            verify(self.folder, self.tag)
        self.assertEqual(original, self.sidecar.read_bytes())

    def test_tag_and_exact_set(self):
        for tag in ("main", "v1.1.0-preview.6"):
            with self.assertRaises(ValueError):
                verify(self.folder, tag)
        extra = self.folder / "other"
        extra.touch()
        with self.assertRaises(ValueError):
            verify(self.folder, self.tag)
        extra.unlink()
        self.sidecar.unlink()
        with self.assertRaises(ValueError):
            verify(self.folder, self.tag)

"""Validate the three tagged packages, then write portable SHA-256 files."""
import hashlib
from pathlib import Path
import re
import sys


def verify(folder: Path, tag: str) -> None:
    if not re.fullmatch(r"v[0-9]+\.[0-9]+\.[0-9]+-preview\.[0-9]+", tag):
        raise ValueError("Expected a preview tag")
    names = [f"Cloudy-{tag[1:]}-{suffix}" for suffix in
             ("arm64.dmg", "windows-x64.exe", "linux-x64.tar.gz")]
    expected = {name + ext for name in names for ext in ("", ".sha256")}
    if {p.name for p in folder.iterdir()} != expected:
        raise ValueError("Expected three matching desktop packages and their checksums")
    checks = {}
    for name in names:
        package = folder / name
        sidecar = folder / (name + ".sha256")
        if (package.is_symlink() or sidecar.is_symlink() or
                not package.is_file() or not sidecar.is_file() or not package.stat().st_size):
            raise ValueError(f"Missing or invalid package for {name}")
        digest = hashlib.sha256()
        with package.open("rb") as stream:
            for block in iter(lambda: stream.read(1024 * 1024), b""):
                digest.update(block)
        # sha256sum defaults to binary mode (*) on Windows and text mode on Linux.
        lines = sidecar.read_text(encoding="ascii").splitlines()
        if lines not in ([digest.hexdigest() + " *" + name], [digest.hexdigest() + "  " + name]):
            raise ValueError(f"SHA-256 or filename mismatch for {name}")
        checks[sidecar] = digest.hexdigest() + "  " + name + "\n"
    for sidecar, value in checks.items():
        sidecar.write_bytes(value.encode("ascii"))
        print(value, end="")


if __name__ == "__main__":
    verify(Path(sys.argv[1]), sys.argv[2])

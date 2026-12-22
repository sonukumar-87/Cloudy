"""Build a reproducible Windows/Linux source preview, without importing the app."""

from __future__ import annotations

import argparse
import hashlib
import io
import os
from pathlib import Path, PurePosixPath
import re
import tempfile
import warnings
import zipfile


ROOT = Path(__file__).resolve().parent
OUTPUT = ROOT / "ci" / "dist" / "Cloudy-Portable-preview.zip"
PREFIX = "Cloudy-Portable/"
_ICON = "cloudy_portable/CloudMark.png"
_NOTICES = ("LICENSE", "LICENSE-MIT", "LICENSE-APACHE", "THIRD_PARTY.md",
            "tools/local-speech/NOTICE.md")
_REQUIRED = (*_NOTICES, "cloudy_portable/__init__.py", "cloudy_portable/__main__.py",
             "cloudy_portable/commands.py", "cloudy_portable/engine.py", "cloudy_portable/planners.py",
             "cloudy_portable/display_target.py", "cloudy_portable/scroll_feedback.py",
             "cloudy_portable/web_requests.py", "cloudy_portable/tray.py",
             "cloudy_portable/gui.py", "cloudy_portable/welcome.py", "tests/test_welcome.py",
             "cloudy_portable/speech_options.py", "cloudy_portable/live_input.py",
             "cloudy_portable/openai_speech.py", "cloudy_portable/replies.py", "cloudy_portable/voice.py",
             "README.md", "requirements-optional.txt", "docs/voice.md", "docs/tray.md",
             "cloudy_portable/linux.py", "cloudy_portable/windows.py",
             "cloudy_portable/linux_marker.py", "cloudy_portable/windows_marker.py",
             "tests/test_linux_marker.py", "tests/test_windows_marker.py",
             "cloudy_portable/linux_background.py", "cloudy_portable/windows_background.py",
             "cloudy_portable/wayland.py", "tests/test_wayland.py",
             "tests/test_linux.py", "tests/test_windows.py", "docs/linux.md", "docs/windows.md", _ICON)
_LICENSE = re.compile(r"(?:licen[cs]e|copying|notice|copyright|third[-_]party[-_](?:licen[cs]es|notices))"
                      r"(?:[-_][a-z0-9.-]+)?(?:\.(?:md|txt|rst))?", re.I)
# Only for a preview assembled before the application CLI has landed.
# Never write this into the source package or replace its actual entry point.
_PREVIEW_ENTRY = b'''"""Launch the Cloudy source preview."""

import argparse
import sys


def main():
    parser = argparse.ArgumentParser(prog="python -m cloudy_portable", description=__doc__)
    parser.parse_args()
    if sys.platform == "win32":
        from .windows import Desktop
    elif sys.platform == "linux":
        from .linux import Desktop
    else:
        parser.error("This preview supports Windows and Linux.")
    from .gui import run
    run(Desktop())


if __name__ == "__main__":
    main()
'''
_START = b"""# Cloudy portable source preview

Extract the complete ZIP and open a terminal in the Cloudy-Portable folder.
Use Python 3.12 on Windows or Linux. The entry point is `python -m cloudy_portable`.
See the included docs for platform requirements and limitations.

Run the offline tests with `python -IB -m unittest discover -s tests`.
Leave CLOUDY_PORT_SMOKE unset for normal use. The opt-in native tests require
an isolated disposable desktop. No Python interpreter, models or OS libraries
are bundled.

## Licenses and credits

See [LICENSE](LICENSE) for the [MIT](LICENSE-MIT) and [Apache 2.0](LICENSE-APACHE)
options. The Cloudy mark is outside that grant.

[Third-party credits](THIRD_PARTY.md) cover the whole repository. For links
to files outside this ZIP, use the [online credits](https://github.com/sonukumar-87/Cloudy/blob/main/THIRD_PARTY.md).
The [Parakeet notice](tools/local-speech/NOTICE.md) credits the optional
model. Use the [voice guide](docs/voice.md#install-the-model) and
requirements-optional.txt for Windows and Linux setup.
"""


def _regular(path):
    if path.is_symlink() or (hasattr(path, "is_junction") and path.is_junction()):
        raise ValueError(f"refusing linked input or output: {path.name}")
    return path


def _sources(folder, extension):
    """Only walk visible source paths. Never traverse a symlink or a cache."""
    for item in sorted(_regular(folder).iterdir()):
        if item.name.startswith(".") or item.name == "__pycache__":
            continue
        if item.is_dir():
            yield from _sources(item, extension)
        elif item.suffix == extension and _regular(item).is_file():
            yield item


def _name(name):
    # Keep the same names when extracting on Windows and Linux.
    parts = PurePosixPath(name).parts
    if not parts or "/".join(parts) != name:
        raise ValueError("invalid archive path")
    for part in parts:
        if (not re.fullmatch(r"[A-Za-z0-9_][A-Za-z0-9_. -]*", part) or part.endswith((".", " "))
                or re.fullmatch(r"(?:CON|PRN|AUX|NUL|COM[1-9]|LPT[1-9])", part.split(".")[0], re.I)):
            raise ValueError(f"nonportable archive path: {name}")


def lint(name, content):
    with warnings.catch_warnings():
        warnings.simplefilter("error", SyntaxWarning)
        compile(content, name, "exec", dont_inherit=True)


def collect(root=ROOT):
    """Allowlist package code, test sources, docs, the app mark and license texts."""
    files = {"START-HERE.md": _START}
    for folder, extension in (("cloudy_portable", ".py"), ("tests", ".py"), ("docs", ".md")):
        for path in _sources(root / folder, extension):
            files[path.relative_to(root).as_posix()] = path.read_bytes()
    files.setdefault("cloudy_portable/__main__.py", _PREVIEW_ENTRY)
    for name in ("README.md", "requirements.txt", "requirements-optional.txt"):
        path = root / name
        if _regular(path).is_file():
            files[name] = path.read_bytes()
    # Preserve the links from LICENSE to the credits and from there to the
    # Parakeet notice. Never walk the repository's tools tree.
    for name in _NOTICES:
        path = root.parent
        for part in PurePosixPath(name).parts:
            path = _regular(path / part)
        if path.is_file():
            files[name] = path.read_bytes()
    for path in root.parent.iterdir():
        if path.name in _NOTICES:
            continue
        if _LICENSE.fullmatch(path.name) and _regular(path).is_file():
            files[path.name] = path.read_bytes()
        elif path.name.lower() == "licenses" and _regular(path).is_dir():
            for license_path in path.iterdir():
                if (not license_path.name.startswith(".") and license_path.suffix.lower() in (".md", ".txt")
                        and _regular(license_path).is_file()):
                    files["LICENSES/" + license_path.name] = license_path.read_bytes()
    app = _regular(root.parent / "App")
    resources = _regular(app / "Resources")
    icon = _regular(resources / "CloudMark.png").read_bytes()
    if not icon.startswith(b"\x89PNG\r\n\x1a\n"):
        raise ValueError("CloudMark.png is not a PNG")
    files[_ICON] = icon
    return files


def archive(files):
    missing = sorted(set(_REQUIRED) - files.keys())
    if missing:
        raise ValueError("missing source preview inputs: " + ", ".join(missing))
    for name in _NOTICES:
        if not files[name].strip():
            raise ValueError(f"empty source preview notice: {name}")
    seen = set()
    data = io.BytesIO()
    with zipfile.ZipFile(data, "w") as output:
        for name, content in sorted(files.items()):
            _name(name)
            if name.casefold() in seen:
                raise ValueError(f"case-insensitive path collision: {name}")
            seen.add(name.casefold())
            if name.endswith(".py"):
                lint(name, content)
            entry = zipfile.ZipInfo(PREFIX + name, date_time=(1980, 1, 1, 0, 0, 0))
            entry.create_system = 3
            entry.external_attr = 0o100644 << 16
            output.writestr(entry, content, compress_type=zipfile.ZIP_DEFLATED, compresslevel=9)
    with zipfile.ZipFile(data) as check:
        if check.testzip() or check.namelist() != [PREFIX + name for name in sorted(files)]:
            raise ValueError("archive verification failed")
        for name, content in files.items():
            if check.read(PREFIX + name) != content:
                raise ValueError(f"member verification failed: {name}")
    return data.getvalue()


def write(data):
    _regular(OUTPUT.parent.parent)
    _regular(OUTPUT.parent).mkdir(exist_ok=True)
    _regular(OUTPUT)
    with tempfile.NamedTemporaryFile(dir=OUTPUT.parent, delete=False) as temp:
        path = Path(temp.name)
        try:
            temp.write(data)
            temp.close()
            os.replace(path, OUTPUT)
        finally:
            path.unlink(missing_ok=True)


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--check", action="store_true", help="compare the existing ZIP with current sources")
    args = parser.parse_args()
    try:
        files = collect()
        if files["cloudy_portable/__main__.py"] is _PREVIEW_ENTRY:
            print("Using archive-only GUI launcher because the source entry point is absent.")
        data = archive(files)
        if args.check:
            if _regular(OUTPUT).read_bytes() != data:
                raise ValueError("preview ZIP is stale or modified")
        else:
            write(data)
    except (OSError, ValueError, SyntaxError, zipfile.BadZipFile) as exc:
        parser.error(str(exc))
    print(f"{OUTPUT.name}  {len(files)} files  {len(data)} bytes  SHA256 {hashlib.sha256(data).hexdigest()}")


if __name__ == "__main__":
    main()

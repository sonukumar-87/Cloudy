"""Compile all preview and CI Python code in memory, with syntax warnings as errors."""

from pathlib import Path
import runpy


def main():
    folder = Path(__file__).resolve().parent
    package = folder.parent / "package.py"
    build = runpy.run_path(str(package))
    files = build["collect"]()
    files["package.py"] = package.read_bytes()
    for path in folder.glob("*.py"):
        files["ci/" + path.name] = path.read_bytes()
    sources = [name for name in files if name.endswith(".py")]
    for name in sorted(sources):
        build["lint"](name, files[name])
    print(f"Syntax checked {len(sources)} Python files")


if __name__ == "__main__":
    main()

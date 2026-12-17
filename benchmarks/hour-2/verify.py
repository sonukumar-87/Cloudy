"""Recompute the published hour summary offline with Python 3. No inference or desktop input."""
from collections import Counter
import csv
from pathlib import Path
from statistics import median

def read(filename):
    with Path(__file__).with_name(filename).open(encoding="utf-8", newline="") as fd:
        return list(csv.DictReader(fd))

def mid(rows, key):
    data = [float(row[key]) for row in rows if row[key]]
    return f"{median(data):.1f}" if data else "n/a"

def result(group, rows):
    wins = [row for row in rows if row["pass"] == "1"]
    print(f"{group:<32} {len(wins):>3} / {len(rows):>3}   "
          f"median elapsed {mid(rows, 'total_ms')} ms   "
          f"first action on successes {mid(wins, 'first_ms')} ms")
    missed = Counter(r["id"] for r in rows if r["pass"] != "1")
    if missed:
        print("  Misses", dict(missed))

def main():
    controls = read("controls.csv")
    assert Counter(int(r["minute"]) for r in controls) == {
        m: 52 if m % 20 == 0 else 12 for m in range(61)
    }
    assert len({r["batch"] for r in controls}) == 346
    ends = [int(r["batch_end_ms"]) for r in controls]
    assert ends == sorted(ends) and ends[-1] >= 3_600_000
    assert all(r["keys_released"] == "1" for r in controls)
    assert all((r["pass"] == "1") == (r["state_ok"] == r["behavior_ok"] == "1") for r in controls)
    print(f"Elapsed {ends[-1]/1000:.3f} s. {len(set(r['id'] for r in controls))} case IDs.")
    result("All control checks", controls)
    for mode in sorted({r["planner_input"] for r in controls}):
        result(mode, [r for r in controls if r["planner_input"] == mode])
    for phase in ("checkpoint", "mixed"):
        result(phase, [r for r in controls if r["phase"] == phase])
    for m in range(0, 61, 20):
        result(f"Checkpoint at minute {m}", [r for r in controls if int(r["minute"]) == m])

    pair = read("pair.csv")
    assert len(pair) == 40
    for name in ("qwen", "terra"):
        items = [r for r in pair if r["run"] == name]
        assert len(items) == len({r["id"] for r in items}) == 20
        assert all(r["balanced"] == "1" for r in items)
        assert all(r["state_ok"] == "1" for r in items if r["pass"] == "1")
        assert sum(int(r["calls"]) for r in items) <= 60
        result(name, items)
        result(name+" with inference", [r for r in items if int(r["calls"]) > 0])
        result(name+" direct", [r for r in items if int(r["calls"]) == 0])
    assert [r["id"] for r in pair if r["run"] == "qwen"] == [r["id"] for r in pair if r["run"] == "terra"]

    replay = read("recheck.csv")
    assert len(replay) == 32 and len({r["run"] for r in replay}) == 2
    for name in sorted({r["run"] for r in replay}):
        items = [r for r in replay if r["run"] == name]
        assert len(items) == len({r["id"] for r in items}) == 16
        result(name, items)
        result(name+" text only", [r for r in items if r["calls"] == "1" and r["images"] == "0"])

    readings = read("readings.csv")
    assert len(readings) == 72
    for name in ("Words", "Visual", "WordsLong", "VisualLong", "Labels", "Camera"):
        cases = [r for r in readings if r["run"] == name]
        assert len(cases) == len({r["id"] for r in cases}) == 12
        assert all(r["calls"] == "1" for r in cases)
        assert all(int(r["images"]) == int(name in ("Visual", "VisualLong", "Camera")) for r in cases)
        result(name, cases)

    for name in ("before", "after"):
        cases = [r for r in read("window-guard.csv") if r["run"] == name]
        assert len(cases) == len({r["id"] for r in cases}) == 104
        print("Window replay", name, Counter(r["result"] for r in cases))

if __name__ == "__main__":
    main()

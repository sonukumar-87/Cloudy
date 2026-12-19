"""Summarize the published trials or raw CSVs from tools/benchmark-planners."""
import argparse
import csv
from collections import defaultdict
from math import ceil
from pathlib import Path
from statistics import median

ROOT = Path(__file__).resolve().parents[1]
FIELDS = "provider,scenario,trial,pass,first_ms,total_ms,calls".split(",")
ARCHIVE = ["run", *FIELDS[:-1], "attempts"]
EXPECTED = {("color", n) for n in range(1, 4)} | {("largest", 1), ("sum", 1), ("wizard", 1)}
PUBLISHED = {("repeat1", "qwen"), ("repeat2", "qwen"), ("repeat3", "qwen"), ("planner-after", "codex")}


def read_runs(paths):
    runs = {}
    for path in paths:
        file_runs = defaultdict(dict)
        with path.open(newline="", encoding="utf-8") as stream:
            data = csv.DictReader(stream, strict=True)
            if data.fieldnames not in (FIELDS, ARCHIVE):
                raise ValueError(f"{path} has an unknown header")
            for row in data:
                line = data.line_num
                if None in row or None in row.values():
                    raise ValueError(f"{path} line {line} has the wrong field count")
                trial = row["scenario"], int(row["trial"])
                run = row.get("run", str(path.resolve())), row["provider"]
                first, total = int(row["first_ms"]), int(row["total_ms"])
                calls = int(row.get("calls", row.get("attempts")))
                if (not run[0] or run[1] not in ("codex", "qwen") or trial not in EXPECTED
                        or run in runs or trial in file_runs[run] or row["pass"] not in ("true", "false")
                        or first < -1 or first > total or total < 0 or calls < 0
                        or (row["pass"] == "true" and (calls == 0 or
                            (trial[0] in ("color", "wizard") and first < 0)))):
                    raise ValueError(f"{path} line {line} is invalid or duplicated")
                file_runs[run][trial] = (row["pass"] == "true", first, total)
        if not file_runs:
            raise ValueError(f"{path} is empty")
        for run, trials in file_runs.items():
            if trials.keys() != EXPECTED:
                raise ValueError(f"{path} has incomplete run {run}, missing {EXPECTED - trials.keys()}")
        runs.update(file_runs)
    return runs


def timing(values):
    if not values:
        return "—"
    values.sort()
    p95 = str(values[ceil(.95 * len(values)) - 1]) if len(values) >= 20 else "—"
    return f"{median(values):g} / {p95}"


def groups(runs, published=False):
    if published and not PUBLISHED.issubset(runs):
        raise ValueError(f"Missing published runs {sorted(PUBLISHED - runs.keys())}")
    rows = defaultdict(list)
    for (run, provider), trials in runs.items():
        if published and (run, provider) not in PUBLISHED:
            continue
        for (scenario, index), result in trials.items():
            if scenario == "color":
                scenario = "first image" if index == 1 else "repeated image"
            rows[provider, scenario].append(result)
    return rows


def compare(paths):
    baseline = groups(read_runs([ROOT / "benchmarks/planner.csv"]), published=True)
    current = groups(read_runs(paths or [ROOT / "benchmarks/recheck.csv"]))
    if not baseline or not current or not set(current).issubset(baseline):
        raise ValueError("Missing comparable benchmark rows")
    # The bundled comparison has the same run counts per planner. User CSVs may cover just one.
    if not paths and any(len(current.get(key, ())) != len(rows) for key, rows in baseline.items()):
        raise ValueError("Recheck run counts do not match the published comparison cohorts")

    def center(rows, column):
        samples = [row[column] for row in rows if row[0] and row[column] >= 0]
        return median(samples) if samples else None

    def pair(before, after, column):
        a, b = center(before, column), center(after, column)
        if a is None or b is None:
            return "—"
        return f"{a:g} → {b:g} ({b-a:+g})"

    def passes(rows):
        return f"{sum(int(row[0]) for row in rows)}/{len(rows)}"

    print("Published → recheck. Medians of successful timings in ms (change in ms).")
    print("A negative change means less time. A dash means no comparable timing.")
    print("| Planner | Task | Passed | First output or press | Completion |")
    print("|---|---|---:|---:|---:|")
    for (provider, name), after in sorted(current.items()):
        before = baseline[provider, name]
        print(f"| {provider} | {name} | {passes(before)} → {passes(after)} | "
              f"{pair(before, after, 1)} | {pair(before, after, 2)} |")


def report(paths):
    runs = read_runs(paths or [ROOT / "benchmarks/planner.csv"])
    rows = groups(runs, published=not paths)
    results = [v for trials in runs.values() for v in trials.values()]
    failures = sum(not v[0] for v in results)
    scope = "" if paths else " in the full archive"
    print(f"{len(results)} recorded trials, {failures} failures{scope}")
    heading = "New runs"
    if not paths:
        shown = [v for trials in rows.values() for v in trials]
        heading = f"Published comparison cohorts ({len(shown)} trials, {sum(not v[0] for v in shown)} failures)"
    print(f"\n{heading}. Timings use successful trials only, in ms. P95 needs at least 20 samples.\n")
    print("| Planner | Task | Passed | First median / p95 | Total median / p95 |")
    print("|---|---|---:|---:|---:|")
    for (provider, label), trials in sorted(rows.items()):
        first = [t for ok, t, _ in trials if ok and t >= 0]
        total = [t for ok, _, t in trials if ok]
        print(f"| {provider} | {label} | {len(total)}/{len(trials)} | {timing(first)} | {timing(total)} |")


if __name__ == "__main__":
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--compare", action="store_true", help="Compare the published medians with the recheck or supplied CSV files")
    parser.add_argument("csv", type=Path, nargs="*", help="Complete raw run files, one per invocation")
    try:
        args = parser.parse_args()
        (compare if args.compare else report)(args.csv)
    except (OSError, ValueError, csv.Error) as error:
        parser.error(str(error))

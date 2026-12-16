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


def read_runs(paths):
    runs = defaultdict(dict)
    for path in paths:
        with path.open(newline="", encoding="utf-8") as stream:
            data = csv.DictReader(stream)
            if data.fieldnames not in (FIELDS, ARCHIVE):
                raise ValueError(f"{path} has an unknown header")
            for line, row in enumerate(data, 2):
                if None in row or None in row.values():
                    raise ValueError(f"{path} line {line} has the wrong field count")
                trial = row["scenario"], int(row["trial"])
                run = row.get("run", str(path.resolve())), row["provider"]
                first, total = int(row["first_ms"]), int(row["total_ms"])
                calls = int(row.get("calls", row.get("attempts")))
                if (not run[0] or run[1] not in ("codex", "qwen") or trial not in EXPECTED
                        or trial in runs[run] or row["pass"] not in ("true", "false")
                        or first < -1 or first > total or total < 0 or calls < 0
                        or (row["pass"] == "true" and (calls == 0 or
                            (trial[0] in ("color", "wizard") and first < 0)))):
                    raise ValueError(f"{path} line {line} is invalid or duplicated")
                runs[run][trial] = (row["pass"] == "true", first, total)
            if data.line_num < 2:
                raise ValueError(f"{path} is empty")
    for run, trials in runs.items():
        if trials.keys() != EXPECTED:
            raise ValueError(f"Incomplete run {run}, missing {EXPECTED - trials.keys()}")
    return runs


def timing(values):
    if not values:
        return "—"
    values.sort()
    p95 = str(values[ceil(.95 * len(values)) - 1]) if len(values) >= 20 else "—"
    return f"{median(values):g} / {p95}"


def report(paths):
    runs = read_runs(paths or [ROOT / "benchmarks/planner.csv"])
    rows = defaultdict(list)
    results = [v for trials in runs.values() for v in trials.values()]
    failures = sum(not v[0] for v in results)
    print(f"{len(results)} recorded trials, {failures} failures")
    for (run, provider), trials in runs.items():
        if not paths and (run, provider) not in {
            ("repeat1", "qwen"), ("repeat2", "qwen"), ("repeat3", "qwen"), ("planner-after", "codex")
        }:
            continue
        for (scenario, index), result in trials.items():
            if scenario == "color":
                scenario = "first image" if index == 1 else "repeated image"
            rows[provider, scenario].append(result)
    print("\n" + ("New runs" if paths else "Published comparison cohorts") +
          ". Timings use successful trials only, in ms. P95 needs at least 20 samples.\n")
    print("| Planner | Task | Passed | First median / p95 | Total median / p95 |")
    print("|---|---|---:|---:|---:|")
    for (provider, label), trials in sorted(rows.items()):
        first = [t for ok, t, _ in trials if ok and t >= 0]
        total = [t for ok, _, t in trials if ok]
        print(f"| {provider} | {label} | {len(total)}/{len(trials)} | {timing(first)} | {timing(total)} |")


if __name__ == "__main__":
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("csv", type=Path, nargs="*", help="Complete raw run files, one per invocation")
    try:
        report(parser.parse_args().csv)
    except (OSError, ValueError, csv.Error) as error:
        parser.error(str(error))

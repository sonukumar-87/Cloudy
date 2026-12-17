"""Recompute the published checks from the included rows. No device or model access."""
import collections
import csv
import math
from pathlib import Path
import statistics


def load(name):
    path = Path(__file__).with_name(name + ".csv")
    with path.open(encoding="utf-8", newline="") as stream:
        return list(csv.DictReader(stream))


def passed(value):
    return value.lower() in {"1", "true"}


def report(label, rows, flag="pass", elapsed="total_ms"):
    assert rows
    successes = sum(passed(row[flag]) for row in rows)
    result = f"{label:30} {successes:4}/{len(rows):<4}"
    if elapsed:
        times = sorted(float(row[elapsed]) for row in rows)
        idx = math.ceil(len(times) * .95) - 1
        result += f"  median {statistics.median(times):9.2f} ms   p95 {times[idx]:9.2f} ms"
    print(result)


def main():
    trials = load("continuous")
    rounds = int(trials[-1]["round"])
    seconds = int(trials[-1]["elapsed_ms"]) / 1000
    print(f"{rounds} complete rounds over {seconds:.3f} seconds")
    assert seconds >= 5400
    assert len(trials) == 9 * rounds + 1
    assert all(int(a["elapsed_ms"]) <= int(b["elapsed_ms"]) for a, b in zip(trials, trials[1:]))
    questions = ("largest", "sum", "receipt_max", "receipt_total",
                 "schedule_conflict", "duration", "compare_remaining", "remaining_total")
    grouped = collections.defaultdict(list)
    for sample in trials[1:]:
        grouped[int(sample["round"])].append(sample["case"])
    for i in range(1, rounds + 1):
        cases = grouped[i]
        assert cases[:4] == ["speech"] * 3 + ["color"]
        assert cases[4:6] in [list(questions[j:j+2]) for j in range(0, 8, 2)]
        assert cases[6:] == ["wizard", "chess_plan", "chess_plan"]
    bad = [x for x in trials if x["fixture"] == "invalid-index"]
    corrected = load("corrected-boards")
    assert all(x["case"] == "chess_plan" and int(x["round"]) > 30 for x in bad)
    assert len(corrected) == len(bad) == 2 * (rounds - 30)
    for i, (a, b) in enumerate(zip(bad, corrected)):
        assert (a["round"], a["elapsed_ms"]) == (b["round"], b["original_ms"])
        assert int(b["offset"]) == i % 2 and int(b["max_id"]) <= 4000
    print(f"{len(bad)} invalid inputs recorded and excluded")
    usable = [r for r in trials if r["fixture"] == "usable"]
    for part in ("speech", "color", "wizard", "chess_plan") + questions:
        report(part, [r for r in usable if r["case"] == part])
    report("All repeated questions", [r for r in usable if r["case"] in questions])
    report("Corrected chess boards", corrected, "valid", "planner_ms")
    for policy in ("base", "alternate", "fast"):
        rows = [r for r in load("reading") if r["policy"] == policy]
        assert len(rows) == len({r["id"] for r in rows}) == 24
        report("Reading " + policy, rows, "correct")
    boundary = load("pause-boundaries")
    assert [r["item"] for r in boundary] == [r["item"] for r in load("single-reader")
                                               if 9000 <= int(r["audio_ms"]) <= 12000]
    report("Pause boundaries", boundary, "ok", None)
    for name in ("changing-readers", "single-reader"):
        rows = load(name)
        assert len(rows) == 320 and len({(x["group"], x["clip"]) for x in rows}) == 320
        assert sum(int(x["break_s"]) for x in rows) == 180
        for x in rows:
            ok = int(x["finals"]) > 0 and not int(x["dupes"]) and not int(x["errors"]) and passed(x["idle"])
            assert ok == passed(x["ok"])
        report(name, rows, "ok", None)
    for experiment in ("first", "discarded-echo", "discarded-first-echo", "retest"):
        rows = [r for r in load("app-tasks") if r["run"] == experiment]
        assert len({row["id"] for row in rows}) == len(rows) == 11
        report(experiment, rows, "passed")
    report("Offline controls", load("controls"))
    flows = load("workflows")
    for mode in ("deterministic", "scripted"):
        report("Workshop " + mode, [r for r in flows if r["mode"] == mode], "strict_pass", "elapsed_ms")
    last = {(r["replay"], r["request"]): r for r in flows}
    assert len(flows) == 200 and len(last) == 150
    report("Workshop, last attempt", list(last.values()), "strict_pass", "elapsed_ms")
    report("Two displays", [r for r in load("two-displays") if int(r["writes"])], "checks_passed", "elapsed_ms")
    report("Workspace", load("workspace"), "completed", None)
    report("Button pairs", [r for r in load("button-pairs") if r["run"] != "first"], "complete", "verified_ms")
    for dataset, field, trials in [("codex-vs-qwen", "correct", 24), ("paired-apps", "passed", 11)]:
        pair = load(dataset)
        assert len(pair) == trials * 2
        ids = None
        for p in ("qwen", "gpt-6.1-terra"):
            sample = [r for r in pair if r["provider"] == p]
            current = {r["id"] for r in sample}
            assert len(current) == len(sample) == trials
            assert ids is None or current == ids
            ids = current
            report(dataset + " " + p, sample, field)
            first = [float(r["first_ms"]) for r in sample if r["first_ms"] and float(r["first_ms"]) >= 0]
            print("First response or dispatch", len(first), "median", statistics.median(first), "ms")
            if field == "passed":
                print("Success median", statistics.median(float(r["total_ms"]) for r in sample if passed(r[field])),
                      "ms, planner calls", sum(int(r["calls"]) for r in sample))
    small = load("local-choices")
    assert len(small) == 12
    report("Warm Qwen to test input", [row for row in small if row["category"] == "qwen"], "pass", "first_ms")
    report("Handoff to stand-in", [row for row in small if row["category"] == "provider"], "pass", None)
    labels = load("cli-buttons")
    assert len(labels) == 12 and all(x["effort"] == "low" for x in labels)
    for p in ("gpt-6.1-terra","gpt-6-luna"):
        subset = [row for row in labels if row["provider"] == p]
        assert len(subset) == 6 and {r["case_id"] for r in subset} == set("123456")
        report("Button letters " + p, subset, "correct")
    smart = collections.defaultdict(list)
    for row in load("smart-routing"):
        smart[(row["stage"], row["provider"])].append(row)
    assert len(smart) == 6
    for (stage, provider), sample in smart.items():
        assert len(sample) == (3 if stage == "partial-luna" else 11)
        report(stage + " " + provider, sample, "passed")
        first = [float(x["first_ms"]) for x in sample if x["first_ms"]]
        print("CLI calls", sum(int(x["calls"]) for x in sample), "no CLI", sum(x["calls"] == "0" for x in sample),
              "first input ms", statistics.median(first) if first else None)
    mic = load("mic-starts")[1:]
    print("First input in ms", [int(r["first_input_ms"]) for r in mic])
    for flag in (False, True):
        games = [r for r in load("games") if passed(r["adapter"]) == flag]
        assert all(r["legal_plies"] == r["plies"] for r in games)
        print("Chess with promotion adapter" if flag else "Original games",
              dict(collections.Counter(row["result"] for row in games)))


if __name__ == "__main__":
    main()

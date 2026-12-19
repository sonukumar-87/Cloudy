"""Check comparison arithmetic and malformed run handling without making model calls."""
import contextlib
import csv
import importlib.util
import io
from pathlib import Path
import tempfile
import unittest
from unittest import mock

spec = importlib.util.spec_from_file_location("bench", Path(__file__).with_name("benchmark-report.py"))
bench = importlib.util.module_from_spec(spec)
spec.loader.exec_module(bench)


class BenchmarkComparison(unittest.TestCase):
    def setUp(self):
        self.temp = tempfile.TemporaryDirectory()
        self.addCleanup(self.temp.cleanup)
        self.path = Path(self.temp.name) / "run.csv"
        self.rows = [",".join(bench.FIELDS)] + [
            f"qwen,{scenario},{trial},true,{70 if scenario in ('color', 'wizard') else -1},350,1"
            for scenario, trial in sorted(bench.EXPECTED)
        ]

    def compare(self):
        self.path.write_text("\n".join(self.rows) + "\n")
        buffer = io.StringIO()
        with contextlib.redirect_stdout(buffer):
            bench.compare([self.path])
        return buffer.getvalue()

    def test_one_provider_without_count_task_first_output(self):
        report = self.compare()
        self.assertIn("66 → 70 (+4) | 371 → 350 (-21)", report)
        self.assertIn("sum | 3/3 → 1/1 | — |", report)
        self.assertNotIn("codex", report)

    def test_failed_trials_count_and_cannot_improve_times(self):
        self.rows[-1] = "qwen,wizard,1,false,-1,1,1"
        self.assertIn("wizard | 3/3 → 0/1 | — | —", self.compare())

    def test_failed_trial_with_first_output_is_excluded_from_both_medians(self):
        self.rows[2] = "qwen,color,2,false,1,2,1"
        self.assertIn("repeated image | 6/6 → 1/2 | 13.5 → 70 (+56.5) | 21 → 350 (+329)", self.compare())

    def test_archive_and_comparison_totals_are_distinct(self):
        buffer = io.StringIO()
        with contextlib.redirect_stdout(buffer):
            bench.report([])
        self.assertIn("66 recorded trials, 9 failures", buffer.getvalue())
        self.assertIn("24 trials, 0 failures", buffer.getvalue())

    def test_missing_whole_runs_rejected_before_printing_default_comparison(self):
        folder = self.path.parent / "benchmarks"
        folder.mkdir()
        originals = {name: (bench.ROOT / "benchmarks" / name).read_text().splitlines()
                     for name in ("planner.csv", "recheck.csv")}
        for file, prefix in (("planner.csv", "repeat2,qwen,"),
                             ("recheck.csv", "recheck1,codex,"),
                             ("recheck.csv", "recheck3,qwen,")):
            with self.subTest(missing=prefix), mock.patch.object(bench, "ROOT", self.path.parent):
                for name, rows in originals.items():
                    (folder / name).write_text("\n".join(row for row in rows
                                                       if name != file or not row.startswith(prefix)))
                buffer = io.StringIO()
                with contextlib.redirect_stdout(buffer), self.assertRaises(ValueError):
                    bench.compare([])
                self.assertEqual(buffer.getvalue(), "")

    def test_partial_archives_cannot_combine_into_a_complete_run(self):
        other = self.path.with_name("other.csv")
        for path, rows in ((self.path, self.rows[1:4]), (other, self.rows[4:])):
            path.write_text(",".join(bench.ARCHIVE) + "\n" + "\n".join("sample," + row for row in rows))
        with self.assertRaises(ValueError):
            bench.read_runs([self.path, other])

    def test_truncated_quoted_final_field_is_not_a_complete_trial(self):
        self.rows[-1] = 'qwen,wizard,1,true,70,350,"1'
        with self.assertRaises(csv.Error):
            self.compare()

    def test_duplicated_and_incomplete_trials(self):
        self.rows.append(self.rows[1])
        with self.assertRaises(ValueError):
            self.compare()
        self.rows = self.rows[:-2]
        with self.assertRaises(ValueError):
            self.compare()


if __name__ == "__main__":
    unittest.main()

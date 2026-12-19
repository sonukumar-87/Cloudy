"""Check comparison arithmetic and malformed run handling without making model calls."""
import contextlib
import importlib.util
import io
from pathlib import Path
import tempfile
import unittest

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

    def test_duplicated_and_incomplete_trials(self):
        self.rows.append(self.rows[1])
        with self.assertRaises(ValueError):
            self.compare()
        self.rows = self.rows[:-2]
        with self.assertRaises(ValueError):
            self.compare()


if __name__ == "__main__":
    unittest.main()

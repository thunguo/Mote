"""Synthetic trials only. No device, app, network or sample files required."""
import csv
import io
from pathlib import Path
import runpy
import unittest


TOOL = Path(__file__).resolve().parents[1] / "scripts/workspace-metrics"
module = runpy.run_path(str(TOOL / "report.py"))
HEADER = module["HEADER"]
report = module["report"]


def summary(*rows):
    source = io.StringIO()
    writer = csv.DictWriter(source, fieldnames=HEADER)
    writer.writeheader()
    for row in rows:
        trial = dict(version="4.1", task="switch", path="lan", mode="auto", outcome="ok")
        trial.update(row)
        writer.writerow(trial)
    source.seek(0)
    return "\n".join(report(source))


class WorkspaceMetricsTests(unittest.TestCase):
    def test_example_and_groups(self):
        example = (Path(__file__).parent / "fixtures" / "workspace-metrics.csv").read_text(encoding="utf-8")
        self.assertEqual(3, sum(line.startswith("version=") for line in report(io.StringIO(example))))
        text = summary({}, dict(version="4.2"), dict(task="return"),
                       dict(path="relay"), dict(mode="human"))
        self.assertEqual(5, text.count("attempts=1 ok=1"))

    def test_missing_zero_and_errors_across_outcomes(self):
        text = summary(dict(first_correct_ms=0, extra_actions=0, input_errors=0),
                       dict(input_interruptions=1, corrections=2),
                       dict(outcome="failed", first_correct_ms=70, input_errors=3),
                       dict(outcome="interrupted", input_interruptions=2),
                       dict(outcome="timeout", mis_splits=1), dict(outcome="cancelled"))
        self.assertIn("attempts=6 ok=2 failed=1 interrupted=1 timeout=1 cancelled=1", text)
        self.assertIn("first_correct_ms observed=1/2 median=0", text)
        self.assertIn("extra_actions observed=1/2 median=0", text)
        self.assertIn("recovery_ms observed=0/2\n", text)
        self.assertIn("input_errors observed=2/6 affected=1/2 total=3", text)
        self.assertIn("input_interruptions observed=2/6 affected=2/2 total=3", text)
        self.assertIn("mis_splits observed=1/6 affected=1/1 total=1", text)
        self.assertIn("corrections observed=1/6 affected=1/1 total=2", text)

    def test_independent_tail_threshold(self):
        rows = [dict(first_correct_ms=i, recovery_ms=i + 5) for i in range(1, 20)]
        text = summary(*rows, dict(first_correct_ms=90), dict(outcome="failed", recovery_ms=21))
        self.assertIn("first_correct_ms observed=20/20 median=10.5 p95=19", text)
        self.assertIn("recovery_ms observed=19/20 median=15\n", text)
        self.assertEqual(1, text.count("p95="))

    def test_no_success_exposes_only_measured_incidents(self):
        text = summary(dict(outcome="failed", input_errors=2, recovery_ms=80))
        self.assertIn("recovery_ms observed=0 eligible=0\n", text)
        self.assertIn("input_errors observed=1/1 affected=1/1 total=2", text)
        self.assertNotIn("p95=", text)

    def test_comfort_keeps_duration_and_missing_scores_separate(self):
        text = summary(dict(mode="human", minutes=30, comfort=4),
                       dict(mode="human", minutes=30), dict(mode="human", minutes=60, comfort=2))
        self.assertIn("minutes=30 comfort observed=1/2 median=4", text)
        self.assertIn("minutes=60 comfort observed=1/1 median=2", text)

    def test_reject_sensitive_or_invalid_data_without_echo(self):
        for invalid in (dict(task="PrivateDocument"), dict(version="PrivateDocument"),
                        dict(first_correct_ms=-1), dict(extra_actions="NaN"),
                        dict(path="PrivateDocument"), dict(outcome="unexpected"),
                        dict(minutes=30, comfort=3), dict(mode="human", comfort=3),
                        dict(mode="human", minutes=5, comfort=6)):
            with self.subTest(invalid=invalid), self.assertRaises(ValueError) as error:
                summary({}, invalid)
            self.assertNotIn("PrivateDocument", str(error.exception))
        header = ",".join(HEADER)
        for data in (header, header + ",window_id", header + ",title", header + "\nPrivateDocument"):
            with self.assertRaises(ValueError) as error:
                next(report(io.StringIO(data)))
            self.assertNotIn("PrivateDocument", str(error.exception))


if __name__ == "__main__":
    unittest.main()

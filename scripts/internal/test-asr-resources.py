#!/usr/bin/env python3
import importlib.util
import unittest
from pathlib import Path

spec = importlib.util.spec_from_file_location(
    "resources", Path(__file__).resolve().parents[1] / "measure-asr-resources.py"
)
resources = importlib.util.module_from_spec(spec)
spec.loader.exec_module(resources)


class ResourceChecks(unittest.TestCase):
    def test_cpu_formats(self):
        self.assertAlmostEqual(resources.cpu_seconds("1:02.25"), 62.25)
        self.assertEqual(resources.cpu_seconds("01:02:03"), 3723)
        self.assertEqual(resources.cpu_seconds("2-01:02:03"), 176523)

    def test_peak_and_cpu_delta(self):
        readings = iter([("start", 1024, 10), ("start", 4096, 11), ("start", 2048, 12)])
        now = [0.0]

        def sleep(seconds):
            now[0] += seconds

        result = resources.measure(123, 2, 1, "idle", lambda _: next(readings), lambda: now[0], sleep)
        self.assertEqual(result["sampleCount"], 3)
        self.assertEqual(result["sampledPeakRSSBytes"], 4096)
        self.assertEqual(result["meanCPUPercent"], 100)
        self.assertEqual(result["elapsedSeconds"], 2)

    def test_identity_change_rejected(self):
        readings = iter([("old", 1024, 10), ("new", 2048, 11)])
        now = [0.0]
        with self.assertRaises(ValueError):
            resources.measure(123, 1, 1, "benchmark", lambda _: next(readings), lambda: now[0], lambda t: now.__setitem__(0, now[0] + t))

    def test_invalid_window_rejected(self):
        with self.assertRaises(ValueError):
            resources.measure(123, 0, 1, "idle")
        with self.assertRaises(ValueError):
            resources.measure(123, 1, float("nan"), "idle")


if __name__ == "__main__":
    unittest.main()

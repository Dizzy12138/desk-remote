"""Synthetic two-ended stream coverage and redaction checks."""
import json
from pathlib import Path
import runpy
import tempfile
import unittest

metrics = runpy.run_path(str(Path(__file__).with_name("cadence-metrics.py")))
summarize = metrics["summarize"]


class CadenceTest(unittest.TestCase):
    def setUp(self):
        self.samples = []
        for i in range(1, 6):
            for side in ("mac_rx", "win_tx"):
                frames = 300 if i not in (1, 5) else 80
                self.samples.append(dict(side=side, elapsedMs=i*5000 + int(side=="mac_rx"),
                                         intervalMs=5000, packets=frames*40, frames=frames, unknown=0,
                                         fps=frames/5, maxGapMs=115 if side=="mac_rx" else 18))

    def test_endpoints_and_shards(self):
        result = summarize(self.samples[::-1])
        self.assertEqual(result["interiorWindows"], 3)
        self.assertEqual(result["win_tx"]["observedFrames"], 1060)
        self.assertEqual(result["mac_rx"]["minObservedFps"], 60)
        self.assertEqual(result["mac_rx"]["windowsWithGapAtLeast100Ms"], 3)
        self.assertEqual(result["win_tx"]["windowsWithGapAtLeast100Ms"], 0)

    def test_missing_or_idle_window(self):
        self.assertEqual(summarize(self.samples[:4]+self.samples[5:])["status"], "missing_window")
        self.assertEqual(summarize(self.samples[:4]+self.samples[6:])["status"], "missing_window")
        self.samples[4].update(frames=0, packets=0, fps=0, maxGapMs=0)
        result = summarize(self.samples)
        self.assertEqual(result["mac_rx"]["emptyWindows"], 1)
        self.assertEqual(result["mac_rx"]["minObservedFps"], 0)
        self.assertEqual(summarize([])["status"], "no_video")

    def test_idle_timing_is_separate_from_playback(self):
        self.samples[0].update(intervalMs=5142, elapsedMs=5142)
        for row in self.samples[:2]:
            row.update(packets=0, frames=0, fps=0)
        with self.assertRaises(ValueError):
            summarize(self.samples)
        report = summarize(self.samples, playback=True)
        self.assertEqual(report["offScheduleIdleWindows"], 1)
        self.assertEqual(report["interiorWindows"], 2)
        with self.assertRaises(ValueError):
            summarize(self.samples[:1]+self.samples[2:], playback=True)
        for position in (2, 4, 8):
            jitter = self.samples.copy()
            jitter[position] = dict(jitter[position], elapsedMs=jitter[position]["elapsedMs"] + 142)
            with self.assertRaises(ValueError):
                summarize(jitter, playback=True)

    def test_transport(self):
        for s in self.samples[2:-2]:
            s["socketProfile"] = 5 if s["elapsedMs"] > 15002 else 0
            s["wire"] = ([12000, 108000, 10, 12000, 104250, 9, 3012, 0, 0]
                         if s["side"] == "mac_rx" else [12000, 17500, 0, 0, 0, 0, 0, 0, 0])
        report = summarize(self.samples[::-1])["transport"]
        self.assertEqual(report["default"]["windows"], 2)
        self.assertEqual(report["responsive"]["macMaxArrivalGapMs"], 104.25)
        self.assertEqual(report["default"]["macArrivalGapsOver80Ms"], 18)
        self.assertEqual(report["responsive"]["winMaxSendGapMs"], 17.5)
        self.assertEqual(report["default"]["macMaxArrivalToReadMs"], 3.012)
        row = self.samples[2]
        for i, value, expected in ((3, 11999, "incomplete_timestamps"), (7, 1, "clock_or_socket_error"),
                                   (8, 2, "clock_or_socket_error")):
            before, row["wire"][i] = row["wire"][i], value
            self.assertEqual(summarize(self.samples)["transport"], {"status": expected})
            row["wire"][i] = before
        row["wire"] = [0]*9
        self.assertEqual(summarize(self.samples)["transport"]["status"], "empty_window")
        row["wire"] = [0]*8 + ["private"]
        with self.assertRaises(ValueError):
            summarize(self.samples)
        del row["wire"]
        self.assertEqual(summarize(self.samples)["transport"]["status"], "missing_counters")

    def test_invalid_counters(self):
        with self.assertRaises(ValueError):
            summarize(self.samples + self.samples)
        self.samples[2]["unknown"] = 1
        self.assertEqual(summarize(self.samples)["status"], "unknown_headers")
        for bad in ("60", float("nan"), -1, 60000):
            self.samples[3]["fps"] = bad
            with self.assertRaises(ValueError):
                summarize(self.samples)

    def test_logs_and_json_do_not_echo_unrelated_text(self):
        with tempfile.TemporaryDirectory() as td:
            p = Path(td)/"sensitive"
            for data in (json.dumps(dict(windows=self.samples, private="sensitive")),
                         "sensitive\n"+"".join("VIDEO "+json.dumps(r)+"\n" for r in self.samples)):
                p.write_text(data)
                self.assertEqual(metrics["read"](p), summarize(self.samples))
            p.write_text("VIDEO sensitive")
            self.assertEqual(metrics["read"](p), {"status":"invalid_input"})


if __name__ == "__main__":
    unittest.main()

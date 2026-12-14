"""Offline synthetic checks for connect-timing.py. Never read a log supplied by a running client."""
import hashlib
from pathlib import Path
import runpy
import subprocess
import sys
import tempfile
import unittest

SCRIPT = Path(__file__).with_name("connect-timing.py")
timing = runpy.run_path(str(SCRIPT))

CONTROLLER = ('2026-12-14T10:00:00Z DESK-TIMING {"v":1,"role":"controller","os":"mac","session":"cfdd1a8f",'
              '"outcome":"frame","totalMs":4100,"phases":{"network":300,"lease":650,"direct":1200,"paired":1250,'
              '"player":1500,"rtsp":2900,"input":3200,"packet":3500,"frame":4100},"notes":{"pairing":"skipped"}}')
HOST = ('DESK-TIMING {"v":1,"role":"host","os":"windows","session":"cfdd1a8f","outcome":"encoder","totalMs":2700,'
        '"phases":{"event":0,"sunshine":0,"launch":2150,"rtsp":2300,"connected":2400,"encoder":2700},'
        '"notes":{"origin":"event","sunshine":"warm"}}')


class ConnectTimingTest(unittest.TestCase):
    def test_session_tag_matches_both_clients(self):
        # ConnectPhases.SessionTag / sessionTag("lease-a") in the C# and Swift tests.
        self.assertEqual(hashlib.sha256(b"lease-a").hexdigest()[:8], "cfdd1a8f")

    def test_breakdown_in_schema_order_with_steps(self):
        summary = timing["parse_line"](CONTROLLER)
        self.assertEqual(list(summary["phases"]), timing["PHASES"]["controller"])
        rows = timing["describe"](summary)
        self.assertEqual(rows[0], ("network", 300, 300))
        self.assertEqual(rows[4], ("player", 1500, 250))
        self.assertEqual(rows[-1], ("frame", 4100, 600))
        # Moonlight starts its input stream before the first packet: rows follow time, never negative steps.
        self.assertEqual([name for name, _, _ in rows][5:8], ["rtsp", "input", "packet"])
        self.assertTrue(all(step >= 0 for _, _, step in rows))
        text = "\n".join(timing["format_summary"](summary))
        self.assertIn("controller (mac) session cfdd1a8f  outcome frame  total 4100 ms", text)
        self.assertIn("pairing=skipped", text)
        self.assertNotIn("missing", text)

    def test_missing_phases_and_merged_view(self):
        host = timing["parse_line"](HOST)
        text = "\n".join(timing["format_summary"](host))
        self.assertIn("missing   pin, reprobe", text)
        merged = timing["merge"](timing["parse_line"](CONTROLLER), host)
        self.assertIn((650, "host", "event"), merged)
        self.assertIn((2800, "host", "launch"), merged)
        self.assertEqual([at for at, _, _ in merged], sorted(at for at, _, _ in merged))
        report = "\n".join(timing["report"]([timing["parse_line"](CONTROLLER), host]))
        self.assertIn("session cfdd1a8f on the controller clock", report)

    def test_rejects_malformed_or_foreign_fields(self):
        parse = timing["parse_line"]
        for line in ["no summary", "DESK-TIMING {", 'DESK-TIMING {"v":2,"role":"host","phases":{}}',
                     'DESK-TIMING {"v":1,"role":"relay","phases":{}}', 'DESK-TIMING {"v":1,"role":"host"}']:
            self.assertIsNone(parse(line), line)
        odd = parse('DESK-TIMING {"v":1,"role":"host","session":"100.64.0.1","os":"a b","phases":'
                    '{"launch":-1,"rtsp":true,"encoder":12,"bogus":5},"notes":{"addr":"100.64.0.1:47989","ok":"warm"}}')
        self.assertEqual(odd["phases"], {"encoder": 12})
        self.assertEqual(odd["session"], "")
        self.assertEqual(odd["os"], "unknown")
        self.assertEqual(odd["notes"], {"ok": "warm"})

    def test_command_line_reads_files_and_reports_absence(self):
        with tempfile.TemporaryDirectory() as folder:
            path = Path(folder) / "mixed.log"
            path.write_text("noise\n" + CONTROLLER + "\n" + HOST + "\n")
            result = subprocess.run([sys.executable, "-I", str(SCRIPT), str(path)], capture_output=True, text=True)
            self.assertEqual(result.returncode, 0, result.stderr)
            self.assertIn("launch", result.stdout)
            empty = Path(folder) / "empty.log"
            empty.write_text("nothing\n")
            result = subprocess.run([sys.executable, "-I", str(SCRIPT), str(empty)], capture_output=True, text=True)
            self.assertEqual(result.returncode, 1)


if __name__ == "__main__":
    unittest.main()

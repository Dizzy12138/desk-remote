"""Offline synthetic checks. Never read a log supplied by a running client."""
import json
from pathlib import Path
import runpy
import subprocess
import sys
import tempfile
import unittest


class MetricsTest(unittest.TestCase):
    def test_native_requires_actual_rendering_and_released_lease(self):
        check = runpy.run_path(str(Path(__file__).with_name("controller-session.py")))["validate_native"]
        actions = (["acquire", "pair", "list", "paired", "report", "stream"] +
                   ["renew"] * 15 + ["quit", "release"])
        row = dict(configuredWidth=1920, configuredHeight=1080, targetFps=60, durationSeconds=180,
                   status="ok", incomingFps=59.88, decodingFps=59.76, renderingFps=54.98)
        result = check([row], actions, 180)
        self.assertAlmostEqual(result["renderingFps"], 54.98)
        self.assertTrue(result["leaseReleased"])
        self.assertFalse(result["injectedLoss"])
        for invalid in (dict(status="no_stats"), dict(renderingFps=0), dict(configuredWidth=3840),
                        dict(width=1280, height=720), dict(durationSeconds=165), dict(targetFps=30)):
            with self.assertRaises(RuntimeError):
                check([dict(row, **invalid)], actions, 180)
        for missing in ("quit", "renew", "release"):
            with self.assertRaises(RuntimeError):
                check([row], [action for action in actions if action != missing], 180)
        with self.assertRaises(RuntimeError):
            check([row, row], actions, 180)

    def test_whitelist_and_playback_boundary(self):
        probe = """00:00:00 - SDL Info (0): Renderer 'VideoToolbox (Metal)' chosen
V-sync disabled
Test decode successful
Rendering frame rate: 142.00 FPS
"""
        active = """Starting video stream...
Video stream is 3840x2160x60 (format 0x100)
V-sync enabled
Frame pacing disabled: target 60 Hz with 60 FPS stream
Test decode successful
Renderer 'Vulkan (libplacebo)' chosen
00:00:02 - Qt Info: Received first video packet after 480 ms
Global video stats
Video stream: 3840x2160 59.98 FPS (Codec: HEVC)
Incoming frame rate from network: 59.88 FPS
Decoding frame rate: 59.87 FPS
Rendering frame rate: 58.33 FPS
Host processing latency min/max/average: 1.0/4.3/2.2 ms
Frames dropped by your network connection: 0.12%
Frames dropped due to network jitter: 0.30%
Average network latency: 11 ms (variance: 3 ms)
Average decoding time: 5.43 ms
Average frame queue delay: 8.12 ms
Average rendering time (including monitor V-sync latency): 14.82 ms
00:00:12 - Qt Info: Stopping video stream...
"""
        sensitive = "DO_NOT_PRINT"
        malformed = active.replace("Vulkan (libplacebo)", sensitive).replace("HEVC", sensitive)
        failed = probe + "Failed to initialize video capture/encoding. (Error 503)"
        with tempfile.TemporaryDirectory() as folder:
            paths = []
            mac = active.replace("Video stream: 3840x2160 59.98 FPS (Codec: HEVC)", "------------------")
            for index, sample in enumerate([probe, probe + active, failed, malformed, active.replace("58.33", "0.00"),
                                            mac, mac.replace("Received first video packet", "Missing first packet")]):
                path = Path(folder) / (sensitive + str(index))
                path.write_text("https://192.0.2.1/?ticket=" + sensitive + "\n" + sample)
                paths.append(path)
            paths.append(Path(folder) / sensitive)
            result = subprocess.run([sys.executable, Path(__file__).with_name("moonlight-metrics.py"), *paths],
                                    check=True, capture_output=True, text=True)
        self.assertEqual(result.stderr, "")
        for text in [sensitive, "192.0.2.1", folder]:
            self.assertNotIn(text, result.stdout)
        rows = [json.loads(line) for line in result.stdout.splitlines()]
        self.assertEqual([r["status"] for r in rows],
                         ["probe_only", "ok", "capture_failed", "ok", "no_render", "ok", "partial_stats", "read_error"])
        self.assertEqual(rows[5]["streamFormat"], 0x100)
        self.assertEqual(rows[5]["configuredWidth"], 3840)
        self.assertNotIn("streamFps", rows[5])
        self.assertNotIn("width", rows[5])
        self.assertEqual(rows[0], {"status": "probe_only"})
        self.assertEqual((rows[3]["renderer"], rows[3]["codec"]), ("unknown", "unknown"))
        expected = dict(renderer="vulkan", codec="hevc", width=3840, height=2160, vsync="enabled",
                        framePacing="disabled", durationSeconds=10, networkMs=11, networkVarianceMs=3,
                        hostAvgMs=2.2, decodeMs=5.43, queueMs=8.12, renderMs=14.82, renderingFps=58.33)
        for key, value in expected.items():
            self.assertEqual(rows[1][key], value)


if __name__ == "__main__":
    unittest.main()

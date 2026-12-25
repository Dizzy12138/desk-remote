"""Offline synthetic checks for fps-soak.py. Never reads a log from a running client."""
import json
from pathlib import Path
import runpy
import subprocess
import sys
import tempfile
import unittest

HERE = Path(__file__).resolve().parent
soak = runpy.run_path(str(HERE / "fps-soak.py"))
metrics = runpy.run_path(str(HERE / "moonlight-metrics.py"))


def clock(seconds):
    return "%02d:%02d:%02d" % (seconds // 3600, seconds // 60 % 60, seconds % 60)


def mac_stream(start=2, length=300, size="1920x1080x60", rendered="59.81", network="0.04", poor=()):
    """Moonlight Qt 6.2 on macOS: the summary has no "Video stream:" line, continuation lines are unprefixed."""
    lines = [f"{clock(start - 1)} - SDL Info (0): Starting video stream...",
             f"{clock(start - 1)} - SDL Info (0): Video stream is {size} (format 0x100)",
             f"{clock(start - 1)} - SDL Info (0): Renderer 'Vulkan (libplacebo)' chosen",
             f"{clock(start - 1)} - SDL Info (0): V-sync disabled",
             f"{clock(start)} - SDL Info (0): Received first video packet after 480 ms"]
    for at, state in poor:
        lines.append(f"{clock(start + at)} - SDL Info (0): Connection status update: {state}")
    lines += [f"{clock(start + length)} - SDL Info (0): Stopping video stream...",
              f"{clock(start + length)} - SDL Info (0): Global video stats",
              "----------------------------------------------------------",
              "Incoming frame rate from network: 59.95 FPS",
              "Decoding frame rate: 59.95 FPS",
              f"Rendering frame rate: {rendered} FPS",
              "Host processing latency min/max/average: 1.0/4.3/2.2 ms",
              f"Frames dropped by your network connection: {network}%",
              "Frames dropped due to network jitter: 0.10%",
              "Average network latency: 6 ms (variance: 1 ms)",
              "Average decoding time: 3.10 ms",
              "Average frame queue delay: 0.80 ms",
              "Average rendering time (including monitor V-sync latency): 2.40 ms"]
    return lines


def windows_hook(lines, base=12 * 3600):
    """fps-soak hook output: the arrival time prefixed to Moonlight's own (relative) line."""
    out = []
    for line in lines:
        stamp = line[:8]
        offset = int(stamp[:2]) * 3600 + int(stamp[3:5]) * 60 + int(stamp[6:8]) if stamp[2:3] == ":" else 0
        out.append(f"{clock(base + offset)}.250 - {line}")
    return out


def video(side, count=62, fps=60.0, gap=40.0, bad=None):
    rows = []
    for i in range(1, count + 1):
        frames, maxgap = int(fps * 5), gap
        if i in (1, count):
            frames = 120
        if bad and i in bad:
            frames, maxgap = bad[i]
        rows.append("VIDEO " + json.dumps(dict(side=side, intervalMs=5000, elapsedMs=i * 5000, packets=frames * 30,
                                                frames=frames, unknown=0, fps=frames / 5, maxGapMs=maxgap)))
    return rows


class SoakTest(unittest.TestCase):
    def lab(self, bad=None, segments=None):
        segs = segments if segments is not None else metrics["segments"](mac_stream())
        controller = "Device run events: acquire pair\nSoak segments " + json.dumps(segs) + "\n"
        lab = "\n".join(["Ready.", "STREAM READY: direct peer confirmed"] + video("mac_rx", bad=bad) + video("win_tx"))
        return [("controller.log", controller), ("lab.log", lab)]

    def analyze(self, files, tier="1080p60", seconds=300, **kw):
        return soak["analyze"](files, "mac-to-win", tier, seconds, **kw)

    def test_mac_pair_network_cadence_does_not_prove_render_stability(self):
        for direction in ("air-to-pro", "pro-to-air"):
            result = soak["analyze"](self.lab(), direction, "1080p60", 300)
            self.assertEqual(result["direction"], direction)
            self.assertEqual(result["player"]["renderingFps"], 59.81)
            self.assertIsNone(result["windows"])
            self.assertEqual(result["verdict"], "fail")

    def test_mac_lab_pass(self):
        result = self.analyze(self.lab())
        self.assertEqual(result["verdict"], "pass", soak["report"](result))
        self.assertEqual(result["windows"]["source"], "mac-receiver")
        self.assertEqual(result["windows"]["windows"], 60)
        self.assertEqual(result["windows"]["onePercentLowFps"], 60)
        self.assertEqual(result["windows"]["maxFrameGapMs"], 40)
        self.assertIn("windows-sender", result["windowSources"])
        p = result["player"]
        self.assertEqual((p["renderingFps"], p["incomingFps"], p["networkDropPct"]), (59.81, 59.95, 0.04))
        self.assertEqual((p["decodeMs"], p["queueMs"], p["renderMs"]), (3.1, 0.8, 2.4))
        self.assertEqual(p["streamedSeconds"], 300)
        self.assertEqual(result["tiers"]["changes"], 0)
        self.assertIn("RESULT PASS", soak["report"](result))

    def test_stall_and_low_windows_fail(self):
        result = self.analyze(self.lab(bad={10: (150, 1500.0), 11: (260, 300.0), 12: (260, 90.0)}))
        self.assertEqual(result["verdict"], "fail")
        c = result["criteria"]
        self.assertEqual(c["longestStallMs"]["result"], "fail")
        self.assertEqual(c["onePercentLowFps"]["result"], "fail")
        self.assertEqual(c["meanRenderedFps"]["result"], "pass")
        w = result["windows"]
        self.assertEqual((w["windowsBelowLow"], w["longestBelowLowSeconds"], w["minFps"]), (3, 15.0, 30.0))

    def test_player_thresholds(self):
        segs = metrics["segments"](mac_stream(rendered="57.20", network="1.40", length=200))
        c = self.analyze(self.lab(segments=segs))["criteria"]
        self.assertEqual(c["meanRenderedFps"]["result"], "fail")
        self.assertEqual(c["networkDropPct"]["result"], "fail")
        self.assertEqual(c["streamedSeconds"]["result"], "fail")
        relaxed = self.analyze(self.lab(segments=segs), seconds=200,
                               limits=dict(min_mean_fps=57, max_network_drop=2))
        self.assertEqual(relaxed["verdict"], "pass")

    def test_windows_hook_with_presentmon_and_downgrade(self):
        log = windows_hook(["00:00:00 - SDL Info (0): Test decode successful",
                            "Rendering frame rate: 140.00 FPS"]
                           + mac_stream(length=40, size="2560x1440x60", poor=((20, 1), (32, 0)))
                           + mac_stream(start=50, length=250, size="1920x1080x60"))
        frames = ["Application,ProcessID,SwapChainAddress,Runtime,SyncInterval,PresentFlags,Dropped,"
                  "TimeInSeconds,MsBetweenPresents"]
        for i in range(300 * 60):
            step = 900.0 if i == 9000 else 1000 / 60
            frames.append(f"Moonlight.exe,4242,0x1,DXGI,0,0,{int(i % 600 == 7)},{i / 60:.4f},{step:.4f}")
            frames.append(f"Other.exe,7,0x2,DXGI,0,0,0,{i / 60:.4f},5.0")
        files = [("player-1.log", "\n".join(log)), ("presentmon.csv", "\n".join(frames))]
        result = soak["analyze"](files, "win-to-mac", "1440p60", 290)
        self.assertEqual(result["windows"]["source"], "presentmon")
        self.assertEqual(result["windows"]["windowSeconds"], 1)
        self.assertGreaterEqual(result["windows"]["maxFrameGapMs"], 900)
        self.assertEqual(result["criteria"]["longestStallMs"]["result"], "pass")
        self.assertEqual(result["player"]["streams"], 2)
        self.assertEqual(result["player"]["streamedSeconds"], 290)
        self.assertEqual(result["player"]["poorConnectionEvents"], 1)
        self.assertEqual(result["player"]["poorConnectionSeconds"], 12)
        self.assertEqual(result["tiers"]["changes"], 1)
        self.assertEqual(result["criteria"]["unrequestedTierChanges"]["result"], "fail")
        self.assertEqual(result["verdict"], "fail")
        allowed = soak["analyze"](files, "win-to-mac", "1440p60", 290, allow_downgrade=True)
        self.assertEqual(allowed["criteria"]["unrequestedTierChanges"]["result"], "pass")

    def test_unmeasured_fails_unless_allowed(self):
        files = [("player.log", "\n".join(windows_hook(mac_stream())))]
        result = soak["analyze"](files, "win-to-mac", "1080p60", 300)
        self.assertIsNone(result["windows"])
        self.assertEqual(result["criteria"]["onePercentLowFps"]["result"], "unmeasured")
        self.assertEqual(result["verdict"], "fail")
        self.assertEqual(soak["analyze"](files, "win-to-mac", "1080p60", 300, allow_unmeasured=True)["verdict"],
                         "pass")

    def test_motion_sources(self):
        wpf = ["utc_start_ms,start_ms,window_ms,unique_frames,fps,nonincreasing,first_wpf_ticks,last_wpf_ticks,"
               "mean_interval_ms,max_interval_ms,gaps_over_25ms,dwm_refresh,dwm_frame,dwm_confirmed,dwm_late"]
        for i in range(10):
            fps = 40.0 if i == 0 else 60.0
            wpf.append(f"{i * 5000},{i * 5000},5000,{int(fps * 5)},{fps:.3f},0,1,2,16.667,18.0,0,300,300,300,0")
        mac = ["utc_start_ms,start_ms,window_ms,unique_frames,fps,max_interval_ms",
               "0,0,5000,300,60.000,17.0", "5000,5000,5000,250,50.000,40.0",
               "10000,10000,5000,300,60.000,17.0", "15000,15000,1200,72,60.000,17.0"]
        result = self.analyze(self.lab() + [("wpf-1.csv", "\n".join(wpf))])
        self.assertEqual(result["motionSource"]["windows"], 8)
        self.assertEqual(result["criteria"]["sourceMeanFps"]["result"], "pass")
        bad = self.analyze(self.lab() + [("mac-motion.csv", "\n".join(mac))])
        self.assertEqual(bad["motionSource"]["windows"], 2)
        self.assertEqual(bad["criteria"]["sourceMeanFps"]["result"], "fail")

    def test_segments_split_streams(self):
        rows = metrics["segments"](["Rendering frame rate: 142.00 FPS"] + mac_stream(poor=((10, 1),))
                                   + mac_stream(start=400, length=60, size="1280x720x30"))
        self.assertEqual(len(rows), 2)
        self.assertEqual([r["configuredHeight"] for r in rows], [1080, 720])
        self.assertEqual(rows[0]["statsBlocks"], 1)
        self.assertEqual(rows[0]["poorEvents"], 1)
        self.assertEqual(rows[0]["poorSeconds"], 290)  # still poor when the stream stopped
        self.assertNotIn("liveRendering", rows[0])

    def test_native_tier_validation(self):
        check = runpy.run_path(str(HERE / "controller-session.py"))["validate_native"]
        actions = ["acquire", "pair", "paired", "report", "stream"] + ["renew"] * 10 + ["quit", "release"]
        row = dict(configuredWidth=2560, configuredHeight=1440, targetFps=60, durationSeconds=300, status="ok",
                   incomingFps=59.9, decodingFps=59.9, renderingFps=59.8)
        self.assertEqual(check([row], actions, 300, "1440p60")["tier"], "1440p60")
        with self.assertRaises(RuntimeError):
            check([row], actions, 300)

    def test_cli_json_compare_and_redaction(self):
        secret = "DO_NOT_PRINT"
        with tempfile.TemporaryDirectory() as folder:
            paths = []
            for name, text in self.lab():
                path = Path(folder) / (secret + name)
                path.write_text("https://192.0.2.1/?ticket=" + secret + "\n" + text)
                paths.append(path)
            good, bad = Path(folder) / "good.json", Path(folder) / "bad.json"
            run = [sys.executable, "-I", str(HERE / "fps-soak.py"), "analyze", "--direction", "mac-to-win"]
            ok = subprocess.run(run + ["--json", str(good), *map(str, paths)], capture_output=True, text=True)
            self.assertEqual(ok.returncode, 0, ok.stdout + ok.stderr)
            fail = subprocess.run(run + ["--min-mean-fps", "59.9", "--json", str(bad), *map(str, paths)],
                                  capture_output=True, text=True)
            self.assertEqual(fail.returncode, 1)
            for text in (ok.stdout, fail.stdout):
                for hidden in (secret, "192.0.2.1", folder):
                    self.assertNotIn(hidden, text)
            self.assertEqual(json.loads(good.read_text())["schema"], "desk-fps-soak/1")
            diff = subprocess.run([sys.executable, "-I", str(HERE / "fps-soak.py"), "compare", str(good), str(bad)],
                                  capture_output=True, text=True, check=True).stdout
            self.assertIn("rendered FPS (mean)", diff)
            self.assertIn("verdict pass -> fail", diff)
            dry = subprocess.run([sys.executable, "-I", str(HERE / "fps-soak.py"), "run", "mac-to-win", "--dry-run",
                                  "--mac-ip", "192.168.1.2", "--win-ip", "192.168.1.3", "--tier", "2160p60"],
                                 capture_output=True, text=True, check=True).stdout
            self.assertIn("--live-native '<pair dir>' 300 2160p60", dry)


if __name__ == "__main__":
    unittest.main()

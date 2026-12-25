#!/usr/bin/env python3
"""Repeatable 60 FPS soak test: run one direction, analyze its logs, compare two runs.

  fps-soak.py run mac-to-win [--tier 1080p60] [--seconds 300]   (on the Mac; Mac views Windows)
  fps-soak.py run win-to-mac [--tier 1080p60] [--seconds 300]   (on the Mac; Windows views Mac)
  fps-soak.py analyze --direction D --tier T --seconds S FILE...
  Mac pairs: use air-to-pro or pro-to-air (controller first), one log set per direction.
  fps-soak.py compare old.json new.json

analyze reads, by content: controller-session.sh output ("Soak segments"),
lan-lab.mjs output ("VIDEO" 5 s records), raw or hook-filtered Moonlight logs,
motion-source CSVs (wpf-motion.ps1, mac-motion.sh) and PresentMon CSVs. It
prints a summary, writes JSON, and exits 0 on pass, 1 on fail. Output contains
numbers and fixed words only, never log text, paths or addresses.
See docs/direct-only-1.0.1.md, section "60 FPS 持续测试".
"""
import argparse
import csv
import io
import json
import math
import os
import re
import runpy
import shlex
import signal
import subprocess
import sys
import tempfile
import threading
from datetime import datetime, timezone
from pathlib import Path

HERE = Path(__file__).resolve().parent
ROOT = HERE.parent.parent
SCHEMA = "desk-fps-soak/1"
TIERS = {"1080p60": (1920, 1080, 60), "1440p60": (2560, 1440, 60), "2160p60": (3840, 2160, 60)}
DIRECTIONS = ("mac-to-win", "win-to-mac")
MAC_PAIR = ("air-to-pro", "pro-to-air")
DEFAULTS = dict(min_mean_fps=58.0, min_low_fps=50.0, max_stall_ms=1000.0, max_network_drop=1.0,
                low_window_fps=55.0, min_duration_ratio=0.95, min_source_fps=58.0)
_metrics = runpy.run_path(str(HERE / "moonlight-metrics.py"))
_cadence = runpy.run_path(str(HERE / "cadence-metrics.py"))


# --------------------------------------------------------------------------- inputs

def classify(text):
    """Return the kinds of evidence a file holds. One tee'd file may hold several."""
    kinds = set()
    head = text[:4096].lstrip("\ufeff")
    first = head.splitlines()[0] if head else ""
    if first.startswith("utc_start_ms,") or first.startswith("start_ms,"):
        return {"source"}
    if "MsBetweenPresents" in first or ("FrameTime" in first and "Application" in first):
        return {"presentmon"}
    if "Soak segments " in text:
        kinds.add("segments")
    elif "Starting video stream..." in text or "Global video stats" in text or "Video stream is " in text:
        kinds.add("moonlight")
    if re.search(r"^VIDEO \{", text, re.M):
        kinds.add("cadence")
    return kinds


def load_segments(text):
    rows = []
    for line in text.splitlines():
        index = line.find("Soak segments ")
        if index >= 0:
            value = json.loads(line[index + len("Soak segments "):])
            if not isinstance(value, list):
                raise ValueError("segments")
            rows.extend(value)
    return rows


def load_cadence(text):
    samples = []
    for line in text.splitlines():
        if line.startswith("VIDEO {"):
            samples.append(json.loads(line[6:]))
    return samples


def number(value):
    try:
        out = float(value)
    except (TypeError, ValueError):
        return None
    return out if math.isfinite(out) else None


def load_source(text):
    """Motion-source CSV, one row per 5 s window (wpf-motion.ps1 or mac-motion.sh)."""
    rows = []
    for row in csv.DictReader(io.StringIO(text.lstrip("\ufeff"))):
        fps, span = number(row.get("fps")), number(row.get("window_ms"))
        if fps is None or span is None:
            continue
        gap = number(row.get("max_interval_ms"))
        rows.append({"fps": fps, "intervalMs": span, "maxGapMs": gap})
    # The first and last windows are partial (window opening, closing or a short tail).
    return [r for r in rows[1:-1] if r["intervalMs"] >= 4000]


def load_presentmon(text, process="moonlight.exe"):
    """PresentMon CSV (1.x MsBetweenPresents/Dropped or 2.x FrameTime) for the player process.

    The timeline is the running sum of present-to-present intervals, cut into
    1 s windows. Presents flagged Dropped=1 (1.x only) are not counted as shown.
    Returns rows shaped like the other window sources.
    """
    reader = csv.DictReader(io.StringIO(text.lstrip("\ufeff")))
    fields = reader.fieldnames or []
    name = next((f for f in ("Application", "ProcessName") if f in fields), None)
    interval = next((f for f in ("MsBetweenPresents", "FrameTime") if f in fields), None)
    if interval is None:
        return []
    clock, shown_at, windows = 0.0, None, {}
    gaps = {}
    for row in reader:
        if name and (row.get(name) or "").strip().lower() != process:
            continue
        step = number(row.get(interval))
        if step is None or step < 0:
            continue
        clock += step
        if (row.get("Dropped") or "0").strip() == "1":
            continue
        slot = int(clock // 1000)
        windows[slot] = windows.get(slot, 0) + 1
        if shown_at is not None:
            gaps[slot] = max(gaps.get(slot, 0.0), clock - shown_at)
        shown_at = clock
    if len(windows) < 3:
        return []
    first, last = min(windows), max(windows)
    return [{"fps": float(windows.get(i, 0)), "intervalMs": 1000.0, "maxGapMs": round(gaps.get(i, 0.0), 3)}
            for i in range(first + 1, last)]


# --------------------------------------------------------------------------- analysis

def percentile_low(values, pct=1.0):
    """Nearest-rank lower percentile: with fewer than 100 windows this is the minimum."""
    ordered = sorted(values)
    if not ordered:
        return None
    return ordered[max(0, math.ceil(len(ordered) * pct / 100) - 1)]


def window_summary(rows, low):
    if not rows:
        return None
    fps = [r["fps"] for r in rows]
    total = sum(r["intervalMs"] for r in rows)
    longest = run = 0.0
    for r in rows:
        run = run + r["intervalMs"] if r["fps"] < low else 0.0
        longest = max(longest, run)
    gaps = [r["maxGapMs"] for r in rows if r.get("maxGapMs") is not None]
    out = {
        "windows": len(rows),
        "windowSeconds": round(total / len(rows) / 1000, 3),
        "coveredSeconds": round(total / 1000, 1),
        "meanFps": round(sum(r["fps"] * r["intervalMs"] for r in rows) / total, 2) if total else None,
        "onePercentLowFps": round(percentile_low(fps), 2),
        "minFps": round(min(fps), 2),
        "windowsBelowLow": sum(f < low for f in fps),
        "longestBelowLowSeconds": round(longest / 1000, 1),
    }
    if len(gaps) == len(rows):
        out["maxFrameGapMs"] = round(max(gaps), 2)
    return out


def weighted(streams, key):
    pairs = [(s.get("durationSeconds"), s.get(key)) for s in streams if s.get(key) is not None]
    if not pairs:
        return None
    if all(w for w, _ in pairs):
        return round(sum(w * v for w, v in pairs) / sum(w for w, _ in pairs), 3)
    return round(sum(v for _, v in pairs) / len(pairs), 3)


def live_windows(streams):
    """Rows from live 'Rendering frame rate' lines, if a player build prints them."""
    rows = []
    for s in streams:
        samples = s.get("liveRendering") or []
        for (t0, _), (t1, fps) in zip(samples, samples[1:]):
            if t1 > t0:
                rows.append({"fps": fps, "intervalMs": (t1 - t0) * 1000, "maxGapMs": None})
    return rows


def analyze(files, direction, tier, seconds, limits=None, allow_unmeasured=False, allow_downgrade=False):
    """files: list of (label, text). Returns the result dict (see docs)."""
    limits = dict(DEFAULTS, **(limits or {}))
    low = limits["low_window_fps"]
    streams, cadence, source, present, warnings = [], [], [], [], []
    for label, text in files:
        kinds = classify(text)
        if not kinds:
            warnings.append(f"input {label}: no recognized evidence")
        if "segments" in kinds:
            streams.extend(load_segments(text))
        elif "moonlight" in kinds:
            streams.extend(_metrics["segments"](text.splitlines()))
        if "cadence" in kinds:
            cadence.extend(load_cadence(text))
        if "source" in kinds:
            source.extend(load_source(text))
        if "presentmon" in kinds:
            present.extend(load_presentmon(text))

    width, height, fps = TIERS[tier]
    good = [s for s in streams if s.get("status") == "ok"]
    for s in streams:
        if s.get("status") != "ok":
            warnings.append(f"player stream status {s.get('status')}")
        if s.get("statsBlocks", 0) > 1:
            warnings.append("decoder recreated during a stream; player means cover only the last decoder")
    player = {"streams": len(streams), "streamsWithStats": len(good)}
    for key in ("incomingFps", "decodingFps", "renderingFps", "networkDropPct", "jitterDropPct",
                "decodeMs", "queueMs", "renderMs", "networkMs", "hostAvgMs"):
        value = weighted(good, key)
        if value is not None:
            player[key] = round(value, 2)
    durations = [s.get("durationSeconds") for s in streams if s.get("durationSeconds") is not None]
    player["streamedSeconds"] = round(sum(durations), 1) if durations else None
    for key in ("codec", "renderer", "vsync", "framePacing"):
        values = sorted({s[key] for s in streams if s.get(key)})
        if values:
            player[key] = values[0] if len(values) == 1 else values
    player.update(poorConnectionEvents=sum(s.get("poorEvents", 0) for s in streams),
                  poorConnectionSeconds=round(sum(s.get("poorSeconds", 0.0) for s in streams), 1),
                  longestPoorConnectionSeconds=round(max([s.get("longestPoorSeconds", 0.0)
                                                          for s in streams] or [0.0]), 1))

    tiers, changes = [], 0
    for s in streams:
        shape = [s.get("configuredWidth"), s.get("configuredHeight"), s.get("targetFps")]
        if tiers and tiers[-1]["shape"] != shape:
            changes += 1
        if not tiers or tiers[-1]["shape"] != shape:
            tiers.append({"shape": shape, "seconds": 0.0})
        tiers[-1]["seconds"] += s.get("durationSeconds") or 0.0
    mismatched = [t for t in tiers if t["shape"] != [width, height, fps]]
    tier_info = {"requested": tier, "streams": [{"width": t["shape"][0], "height": t["shape"][1],
                                                 "fps": t["shape"][2], "seconds": round(t["seconds"], 1)}
                                                for t in tiers],
                 "changes": changes, "unrequested": len(mismatched)}

    sources = {}
    if present:
        sources["presentmon"] = window_summary(present, low)
    live = live_windows(streams)
    if live:
        sources["player-live"] = window_summary(live, low)
    for side, name in (("mac_rx", "mac-receiver"), ("win_tx", "windows-sender")):
        rows = _cadence["interior"](cadence, side)
        if rows:
            sources[name] = window_summary(rows, low)
    # Packet cadence and Windows presentation data cannot establish Mac rendering stability.
    candidates = ("player-live",) if direction in MAC_PAIR else ("presentmon", "player-live", "mac-receiver")
    primary = next((n for n in candidates if n in sources), None)
    windows = dict(sources[primary], source=primary) if primary else None
    source_info = window_summary(source, low) if source else None

    def check(value, limit, ok, unit):
        if value is None:
            return {"value": None, "limit": limit, "unit": unit, "result": "unmeasured"}
        return {"value": value, "limit": limit, "unit": unit, "result": "pass" if ok(value) else "fail"}

    criteria = {
        "meanRenderedFps": check(player.get("renderingFps"), limits["min_mean_fps"],
                                 lambda v: v >= limits["min_mean_fps"], ">= FPS"),
        "onePercentLowFps": check(windows and windows["onePercentLowFps"], limits["min_low_fps"],
                                  lambda v: v >= limits["min_low_fps"], ">= FPS"),
        "longestStallMs": check(windows and windows.get("maxFrameGapMs"), limits["max_stall_ms"],
                                lambda v: v <= limits["max_stall_ms"], "<= ms"),
        "networkDropPct": check(player.get("networkDropPct"), limits["max_network_drop"],
                                lambda v: v < limits["max_network_drop"], "< %"),
        "unrequestedTierChanges": check(tier_info["unrequested"] if streams else None, 0,
                                        lambda v: allow_downgrade or v == 0, "== count"),
        "streamedSeconds": check(player["streamedSeconds"], round(seconds * limits["min_duration_ratio"], 1),
                                 lambda v: v >= seconds * limits["min_duration_ratio"], ">= s"),
    }
    if source_info:
        criteria["sourceMeanFps"] = check(source_info["meanFps"], limits["min_source_fps"],
                                          lambda v: v >= limits["min_source_fps"], ">= FPS")
    results = [c["result"] for c in criteria.values()]
    verdict = "fail" if "fail" in results or ("unmeasured" in results and not allow_unmeasured) else "pass"
    return {
        "schema": SCHEMA, "direction": direction, "tier": tier, "requestedSeconds": seconds,
        "verdict": verdict, "player": player, "tiers": tier_info, "windows": windows,
        "windowSources": sources, "motionSource": source_info, "criteria": criteria,
        "limits": limits, "allowUnmeasured": allow_unmeasured, "warnings": sorted(set(warnings)),
    }


def fmt(value, digits=2):
    if value is None:
        return "n/a"
    if isinstance(value, float):
        return f"{value:.{digits}f}"
    return str(value)


def report(result):
    p, w = result["player"], result["windows"]
    lines = [
        f"60 FPS soak  {result['direction']}  {result['tier']}  requested {result['requestedSeconds']} s",
        f"  Player (Moonlight end-of-stream stats, {p['streamsWithStats']}/{p['streams']} streams)",
        f"    received / decoded / rendered FPS  {fmt(p.get('incomingFps'))} / {fmt(p.get('decodingFps'))}"
        f" / {fmt(p.get('renderingFps'))}",
        f"    network / jitter drop              {fmt(p.get('networkDropPct'))}% / {fmt(p.get('jitterDropPct'))}%",
        f"    decode / queue / render ms         {fmt(p.get('decodeMs'))} / {fmt(p.get('queueMs'))}"
        f" / {fmt(p.get('renderMs'))}",
        f"    network latency / host ms          {fmt(p.get('networkMs'))} / {fmt(p.get('hostAvgMs'))}",
        f"    streamed                           {fmt(p.get('streamedSeconds'), 1)} s",
        f"    poor-connection reports            {p['poorConnectionEvents']}"
        f" ({fmt(p['poorConnectionSeconds'], 1)} s, longest {fmt(p['longestPoorConnectionSeconds'], 1)} s)",
        "  Tiers  " + (", ".join("%sx%s@%s %s s" % (t["width"], t["height"], t["fps"], t["seconds"])
                                 for t in result["tiers"]["streams"]) or "none")
        + f"  changes {result['tiers']['changes']}, unrequested {result['tiers']['unrequested']}",
    ]
    for name, s in result["windowSources"].items():
        mark = "*" if w and w["source"] == name else " "
        lines.append(
            f" {mark}Windows [{name}] {s['windows']} x {s['windowSeconds']} s: mean {fmt(s['meanFps'])},"
            f" 1% low {fmt(s['onePercentLowFps'])}, min {fmt(s['minFps'])},"
            f" <{fmt(result['limits']['low_window_fps'], 0)}: {s['windowsBelowLow']}"
            f" (longest run {s['longestBelowLowSeconds']} s), max gap {fmt(s.get('maxFrameGapMs'))} ms")
    if not result["windowSources"]:
        lines.append("  Windows: none (no per-window source in the inputs)")
    if result["motionSource"]:
        m = result["motionSource"]
        lines.append(f"  Motion source on host: mean {fmt(m['meanFps'])}, min {fmt(m['minFps'])} over {m['windows']} windows")
    lines.append("  Criteria")
    for name, c in result["criteria"].items():
        lines.append(f"    {c['result'].upper():10} {name:24} {fmt(c['value'])} (limit {c['unit']} {fmt(c['limit'])})")
    for warning in result["warnings"]:
        lines.append(f"  warning: {warning}")
    lines.append(f"RESULT {result['verdict'].upper()}")
    return "\n".join(lines)


COMPARE = [
    ("player.renderingFps", "rendered FPS (mean)"), ("player.incomingFps", "received FPS (mean)"),
    ("player.decodingFps", "decoded FPS (mean)"), ("windows.onePercentLowFps", "1% low FPS (window)"),
    ("windows.minFps", "min window FPS"), ("windows.windowsBelowLow", "windows below low"),
    ("windows.longestBelowLowSeconds", "longest low run s"), ("windows.maxFrameGapMs", "max frame gap ms"),
    ("player.networkDropPct", "network drop %"), ("player.jitterDropPct", "jitter drop %"),
    ("player.decodeMs", "decode ms"), ("player.queueMs", "queue ms"), ("player.renderMs", "render ms"),
    ("player.networkMs", "network latency ms"), ("player.poorConnectionSeconds", "poor connection s"),
    ("tiers.changes", "tier changes"), ("player.streamedSeconds", "streamed s"),
]


def dig(data, path):
    for part in path.split("."):
        if not isinstance(data, dict):
            return None
        data = data.get(part)
    return data


def compare(old, new):
    for data in (old, new):
        if data.get("schema") != SCHEMA:
            raise ValueError("not a fps-soak result")
    lines = [f"{'metric':24} {'old':>10} {'new':>10} {'delta':>10}"]
    for path, label in COMPARE:
        a, b = dig(old, path), dig(new, path)
        delta = round(b - a, 3) if isinstance(a, (int, float)) and isinstance(b, (int, float)) else None
        lines.append(f"{label:24} {fmt(a):>10} {fmt(b):>10} {('+' if delta and delta > 0 else '') + fmt(delta):>10}")
    for key in ("direction", "tier", "requestedSeconds"):
        if old.get(key) != new.get(key):
            lines.append(f"note: {key} differs ({old.get(key)} vs {new.get(key)})")
    if (old.get("windows") or {}).get("source") != (new.get("windows") or {}).get("source"):
        lines.append("note: window sources differ; window metrics are not directly comparable")
    lines.append(f"verdict {old.get('verdict')} -> {new.get('verdict')}")
    return "\n".join(lines)


# --------------------------------------------------------------------------- run

class Tee:
    """Copy a child's combined output to the terminal and a private file; signal on a marker."""

    def __init__(self, proc, path, marker=None):
        self.event = threading.Event()
        self.thread = threading.Thread(target=self._pump, args=(proc, path, marker), daemon=True)
        self.thread.start()

    def _pump(self, proc, path, marker):
        with open(path, "ab") as out:
            for line in iter(proc.stdout.readline, b""):
                sys.stdout.buffer.write(line)
                sys.stdout.flush()
                out.write(line)
                out.flush()
                if marker and marker in line:
                    self.event.set()


def out_dir(args):
    stamp = datetime.now(timezone.utc).strftime("%Y%m%dT%H%M%SZ")
    path = Path(args.out or ROOT / "local" / "soak" / f"{stamp}-{args.direction}-{args.tier}").resolve()
    path.mkdir(parents=True, exist_ok=False, mode=0o700)
    return path


def finish(args, folder, inputs):
    files = []
    for path in inputs:
        files.append((path.name, path.read_text(errors="replace")))
    result = analyze(files, args.direction, args.tier, args.seconds, limits_from(args),
                     args.allow_unmeasured, args.allow_downgrade)
    (folder / "result.json").write_text(json.dumps(result, indent=2, sort_keys=True) + "\n")
    print(report(result))
    print(f"Saved {folder / 'result.json'}")
    return 0 if result["verdict"] == "pass" else 1


def run_mac_to_win(args):
    mac, win = args.mac_ip or os.environ.get("MAC_LAN_IP"), args.win_ip or os.environ.get("WIN_LAN_IP")
    if not mac or not win:
        sys.exit("Set MAC_LAN_IP and WIN_LAN_IP (or --mac-ip/--win-ip).")
    host_seconds = min(660, args.seconds + 300)
    lab = ["node", "scripts/interop/lan-lab.mjs", mac, win, "mac-to-win", "stream"]
    if args.dry_run:
        print("DESK_LAB_PAIR_DIR=<private 0700 dir> DESK_LAB_NATIVE=1 DESK_LAB_ADAPT=0 " + shlex.join(lab))
        print(shlex.join(["scripts/interop/controller-session.sh", "--live-native", "<pair dir>",
                          str(args.seconds), args.tier]))
        return 0
    for need in ("local/interop/desk-stream-host.exe", "local/windows-vendor/Sunshine.zip",
                 "local/vendor/Moonlight.app"):
        if not (ROOT / need).exists():
            sys.exit(f"Missing {need}; see the soak prerequisites in docs/direct-only-1.0.1.md.")
    folder = out_dir(args)
    pair = Path(tempfile.mkdtemp(prefix="desk-soak.", dir="/private/tmp" if Path("/private/tmp").is_dir() else None))
    os.chmod(pair, 0o700)
    env = dict(os.environ, DESK_LAB_PAIR_DIR=str(pair), DESK_LAB_NATIVE="1", DESK_LAB_ADAPT="0")
    lab_log = folder / "lab.log"
    proc = subprocess.Popen(lab, cwd=ROOT, env=env, stdout=subprocess.PIPE, stderr=subprocess.STDOUT,
                            start_new_session=True)
    tee = Tee(proc, lab_log, b"STREAM READY")
    print(f"""
==== On Windows (current user, PowerShell, a new empty folder) ====
1. Wait for "Ready" above, then download and check the three disposable files:
     iwr http://{mac}:18528/host.exe -OutFile host.exe; (Get-FileHash host.exe -Algorithm SHA256).Hash
     iwr http://{mac}:18528/motion.cs -OutFile DeskMotionProbe.cs; (Get-FileHash DeskMotionProbe.cs -Algorithm SHA256).Hash
     iwr http://{mac}:18528/motion.ps1 -OutFile wpf-motion.ps1; (Get-FileHash wpf-motion.ps1 -Algorithm SHA256).Hash
   Compare with "Host utility", "Motion test source" and "Motion script" SHA-256 above. Stop if any differs.
2. Run the host utility (probe SHA-256 = the hash at the end of the "Ready" line), type START when asked:
     .\\host.exe {mac} <probe SHA-256> {host_seconds}
3. In a second PowerShell in the same folder start the motion window and leave it in front, maximized:
     powershell -STA -ExecutionPolicy Bypass -File .\\wpf-motion.ps1 -Seconds {args.seconds + 240}
   It writes wpf-<id>.csv here. Copy it to the Mac afterwards to add the source check:
     python3 -I scripts/interop/fps-soak.py analyze --direction mac-to-win --tier {args.tier} --seconds {args.seconds} {folder}/*.log <wpf csv>
====""", flush=True)
    try:
        while not tee.event.wait(1):
            if proc.poll() is not None:
                sys.exit("Lab coordinator stopped before STREAM READY.")
        input("STREAM READY seen. Start the motion window on Windows, then press Enter to start the soak... ")
        controller = subprocess.Popen(
            ["scripts/interop/controller-session.sh", "--live-native", str(pair), str(args.seconds), args.tier],
            cwd=ROOT, stdout=subprocess.PIPE, stderr=subprocess.STDOUT,
            env=dict(os.environ, DEVELOPER_DIR=os.environ.get("DEVELOPER_DIR",
                                                              "/Applications/Xcode.app/Contents/Developer")))
        Tee(controller, folder / "controller.log").thread.join()
        status = controller.wait()
        print(f"Controller session exited with {status}. Waiting for the last 5 s window...", flush=True)
        try:
            proc.wait(timeout=30)
        except subprocess.TimeoutExpired:
            os.killpg(proc.pid, signal.SIGINT)
            proc.wait(timeout=10)
    finally:
        if proc.poll() is None:
            os.killpg(proc.pid, signal.SIGINT)
        try:
            pair.rmdir()
        except OSError:
            pass
    print("On Windows press Q in the host utility; close the motion window if still open.")
    return finish(args, folder, [folder / "controller.log", lab_log])


def run_win_to_mac(args):
    folder = None if args.dry_run else out_dir(args)
    motion = ["scripts/interop/mac-motion.sh", str(args.seconds + 300), str((folder or Path("<out>")) / "mac-motion.csv")]
    win = (f"powershell -ExecutionPolicy Bypass -File .\\fps-soak.ps1 -Seconds {args.seconds} -Tier {args.tier}"
           " [-PresentMon C:\\path\\PresentMon.exe]")
    if args.dry_run:
        print(shlex.join(motion))
        print(win)
        return 0
    proc = subprocess.Popen(motion, cwd=ROOT, start_new_session=True)
    print(f"""
==== Mac (host) ====
A motion window opens full screen on this Mac (Esc closes it). Leave it in front; come back to
this Terminal (Cmd+Tab) only after the Windows side has finished.
Desk Remote must be installed and allowing connections from the Windows controller.

==== On Windows (controller; Desk Remote installed with the soak hook, same version) ====
1. Copy scripts/interop/fps-soak.ps1 from this checkout. Quit Desk Remote from the tray icon.
2. In PowerShell (not elevated unless using PresentMon):
     {win}
   It restarts Desk Remote with DESK_SOAK_STATS set and tells you when to connect.
3. In Desk Remote choose quality {args.tier} (not Auto), connect to this Mac and do not touch input.
   After the countdown, end the stream from the player with Ctrl+Alt+Shift+Q (this makes the player
   write its statistics; the Desk Remote disconnect button does not).
4. Copy the folder fps-soak.ps1 printed to this Mac.
====""", flush=True)
    try:
        answer = input("Path of the copied Windows soak folder (Enter alone to skip analysis): ").strip()
    finally:
        if proc.poll() is None:
            os.killpg(proc.pid, signal.SIGTERM)
            proc.wait(timeout=10)
    if not answer:
        print(f"Analyze later: python3 -I scripts/interop/fps-soak.py analyze --direction win-to-mac "
              f"--tier {args.tier} --seconds {args.seconds} <windows folder>/* {folder / 'mac-motion.csv'}")
        return 1
    inputs = sorted(p for p in Path(answer).expanduser().iterdir() if p.is_file() and p.suffix in (".log", ".csv"))
    if (folder / "mac-motion.csv").exists():
        inputs.append(folder / "mac-motion.csv")
    return finish(args, folder, inputs)


def limits_from(args):
    return {key: getattr(args, key) for key in DEFAULTS}


def main(argv=None):
    parser = argparse.ArgumentParser(description=__doc__.split("\n\n")[0])
    sub = parser.add_subparsers(dest="command", required=True)

    def common(p, direction=True):
        if direction:
            p.add_argument("--direction", choices=DIRECTIONS + MAC_PAIR, required=True)
        p.add_argument("--tier", choices=sorted(TIERS), default="1080p60")
        p.add_argument("--seconds", type=int, default=300)
        p.add_argument("--allow-unmeasured", action="store_true",
                       help="do not fail on criteria the inputs cannot measure")
        p.add_argument("--allow-downgrade", action="store_true")
        for key, value in DEFAULTS.items():
            p.add_argument("--" + key.replace("_", "-"), type=float, default=value)

    run = sub.add_parser("run", help="run one direction on the Mac")
    run.add_argument("direction", choices=DIRECTIONS)
    common(run, direction=False)
    run.add_argument("--out")
    run.add_argument("--mac-ip")
    run.add_argument("--win-ip")
    run.add_argument("--dry-run", action="store_true")
    ana = sub.add_parser("analyze", help="analyze collected logs")
    common(ana)
    ana.add_argument("--json", help="write the result here")
    ana.add_argument("files", nargs="+")
    cmp_ = sub.add_parser("compare", help="print deltas between two result.json files")
    cmp_.add_argument("old")
    cmp_.add_argument("new")
    args = parser.parse_args(argv)

    if args.command == "compare":
        print(compare(json.loads(Path(args.old).read_text()), json.loads(Path(args.new).read_text())))
        return 0
    if not 60 <= args.seconds <= 420 and args.command == "run":
        parser.error("--seconds must be 60-420 (lab coordinator and host utility limits)")
    if args.command == "analyze":
        files = [(Path(f).name, Path(f).read_text(errors="replace")) for f in args.files]
        result = analyze(files, args.direction, args.tier, args.seconds, limits_from(args),
                         args.allow_unmeasured, args.allow_downgrade)
        if args.json:
            Path(args.json).write_text(json.dumps(result, indent=2, sort_keys=True) + "\n")
        print(report(result))
        return 0 if result["verdict"] == "pass" else 1
    return run_mac_to_win(args) if args.direction == "mac-to-win" else run_win_to_mac(args)


if __name__ == "__main__":
    sys.exit(main())

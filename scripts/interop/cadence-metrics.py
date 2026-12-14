"""Aggregate one isolated stream's paired 5 s VIDEO records. No paths or log text in output.

Input: one JSON object with a windows array, or the corresponding section of
the Mac probe log. Include boundary intervals and allow a full heartbeat for
the final Windows report. Run separately per stream to distinguish idle time.
"""
import json
import math
import os
import stat
import sys

SIDES = ("win_tx", "mac_rx")


def transport(pairs):
    """Large encrypted UDP datagrams only. Do not treat them as video frames."""
    if not any("wire" in sample for pair in pairs for sample in pair.values()):
        return None  # Original, application-only captures.
    profiles = {}
    for pair in pairs:
        if any("wire" not in sample for sample in pair.values()):
            return {"status": "missing_counters"}
        profile = pair["mac_rx"].get("socketProfile")
        if type(profile) is not int or profile not in (0, 5):
            return {"status": "unknown_profile"}
        tx, rx = (pair[side]["wire"] for side in SIDES)
        for counters in (tx, rx):
            if (type(counters) is not list or len(counters) != 9 or
                    any(type(n) is not int or not 0 <= n < 2**32 for n in counters)):
                raise ValueError
            count, gap, stalls, stamped, kernel_gap, kernel_stalls, _, errors, reads = counters
            if (stalls > count or stamped > count or kernel_stalls > stamped or
                    (gap > 80000) != bool(stalls) or (kernel_gap > 80000) != bool(kernel_stalls)):
                raise ValueError
            if errors or reads:
                return {"status": "clock_or_socket_error"}
            if not count:
                return {"status": "empty_window"}
        if any(tx[3:]) or rx[3] != rx[0]:
            return {"status": "incomplete_timestamps"}
        profiles.setdefault("default" if profile == 0 else "responsive", []).append((tx, rx))
    result = {"status": "ok"}
    for name, rows in profiles.items():
        result[name] = {
            "windows": len(rows),
            "winSendPackets": sum(tx[0] for tx, _ in rows),
            "winMaxSendGapMs": max(tx[1] for tx, _ in rows) / 1000,
            "winSendGapsOver80Ms": sum(tx[2] for tx, _ in rows),
            "macStampedPackets": sum(rx[3] for _, rx in rows),
            "macMaxArrivalGapMs": max(rx[4] for _, rx in rows) / 1000,
            "macArrivalGapsOver80Ms": sum(rx[5] for _, rx in rows),
            "macWindowsArrivalGapAtLeast100Ms": sum(rx[4] >= 100000 for _, rx in rows),
            "macMaxReadGapMs": max(rx[1] for _, rx in rows) / 1000,
            "macMaxArrivalToReadMs": max(rx[6] for _, rx in rows) / 1000,
        }
    return result


def summarize(samples, *, playback=False):
    windows = {}
    off_schedule = set()
    for s in samples:
        if not isinstance(s, dict) or s.get("side") not in SIDES:
            raise ValueError
        for field in ("intervalMs", "elapsedMs", "packets", "frames", "unknown"):
            if type(s[field]) is not int or not 0 <= s[field] <= 2**32 - 1:
                raise ValueError
        for field in ("maxGapMs", "fps"):
            if type(s[field]) not in (int, float) or not 0 <= s[field] <= 2**32 - 1:
                raise ValueError
        slot = round(s["elapsedMs"] / 5000)
        if abs(s["elapsedMs"] - slot * 5000) > 100 or abs(s["intervalMs"] - 5000) > 100:
            off_schedule.add(slot)
        if (not s["intervalMs"] or s["frames"] + s["unknown"] > s["packets"]
                or not math.isclose(s["fps"], 1000*s["frames"]/s["intervalMs"], abs_tol=0.05)
                or s["maxGapMs"] > s["elapsedMs"] + 1 or slot <= 0):
            raise ValueError
        pair = windows.setdefault(slot, {})
        if s["side"] in pair:
            raise ValueError
        pair[s["side"]] = s
    live = [i for i, pair in windows.items() if any(s["packets"] for s in pair.values())]
    # In playback mode report late idle ticks outside video separately.
    # Keep both boundaries and all interior stalls subject to strict timing.
    if off_schedule and (not playback or not live):
        raise ValueError
    if not live:
        return {"status": "no_video"}
    first, last = min(live), max(live)
    if any(first <= i <= last or len(windows[i]) != 2 for i in off_schedule):
        raise ValueError
    if last - first < 2:
        return {"status": "too_short"}
    # Never erase an empty interior interval or silently bridge a missing record.
    if last-first+1 > len(windows) or any(len(windows.get(i, {})) != 2 for i in range(first, last+1)):
        return {"status": "missing_window"}
    result = {"status": "ok", "interiorWindows": last-first-1}
    if playback:
        result["offScheduleIdleWindows"] = len(off_schedule)
    for side in SIDES:
        rows = [windows[i][side] for i in range(first, last+1)]
        mid = rows[1:-1]
        if any(r["unknown"] for r in rows):
            return {"status": "unknown_headers"}
        result[side] = {
            "packets": sum(r["packets"] for r in rows),
            "observedFrames": sum(r["frames"] for r in rows),
            "minObservedFps": min(r["fps"] for r in mid),
            "emptyWindows": sum(r["packets"] == 0 for r in mid),
            "windowsWithGapAtLeast100Ms": sum(r["maxGapMs"] >= 100 for r in mid),
            "maxGapMs": max(r["maxGapMs"] for r in mid),
        }
    wire = transport([windows[i] for i in range(first+1, last)])
    if wire is not None:
        result["transport"] = wire
    return result


def interior(samples, side):
    """Per-window rows for one side, for long runs such as fps-soak.py.

    Same boundary rule as summarize(): the first and last windows with packets
    are partial and dropped, interior windows without packets stay in as 0 FPS.
    Returns [] when fewer than three windows carried video.
    """
    rows = sorted((s for s in samples if isinstance(s, dict) and s.get("side") == side),
                  key=lambda s: s["elapsedMs"])
    live = [i for i, s in enumerate(rows) if s.get("packets")]
    if len(live) < 3:
        return []
    return [{"intervalMs": s["intervalMs"], "elapsedMs": s["elapsedMs"], "frames": s["frames"],
             "fps": s["fps"], "maxGapMs": s["maxGapMs"], "packets": s["packets"]}
            for s in rows[live[0] + 1:live[-1]]]


def read(path, *, playback=False):
    try:
        flags = os.O_RDONLY | os.O_NONBLOCK | getattr(os, "O_NOFOLLOW", 0)
        with os.fdopen(os.open(path, flags), "rb") as f:
            info = os.fstat(f.fileno())
            if not stat.S_ISREG(info.st_mode) or info.st_size > 16*1024*1024:
                raise ValueError
            if f.read(1) == b"{":
                f.seek(0)
                return summarize(json.load(f)["windows"], playback=playback)
            f.seek(0)
            return summarize((json.loads(line[6:]) for line in f if line.startswith(b"VIDEO ")), playback=playback)
    except (KeyError, OSError, ValueError, TypeError, RecursionError, OverflowError):
        return {"status": "invalid_input"}


if __name__ == "__main__":
    playback = sys.argv[1:2] == ["--playback"]
    files = sys.argv[2:] if playback else sys.argv[1:]
    if not files:
        sys.exit("Pass one explicit log section or JSON file per trial.")
    for filename in files:
        print(json.dumps(read(filename, playback=playback)))

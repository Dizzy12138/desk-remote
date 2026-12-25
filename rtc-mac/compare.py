"""Summarize actual Metal presentation. No extrapolation from decode/receive rates."""
from collections import Counter
import math
import re
import statistics
import sys
from pathlib import Path


def resolutions(path):
    log = Path(path).read_text()
    # Each sample describes decoded dimensions, not the user's requested preset.
    values = re.findall(r"frameWidth=(\d+) frameHeight=(\d+)", log)
    return dict(Counter(f"{w}x{h}" for w, h in values))


def summary(path):
    log = Path(path).read_text()
    first = re.search(r"first_present_ms=(\d+)", log)
    observed = re.search(r"signal_to_present_observed_ms=([\d.]+)", log)
    ticks = re.findall(r"t_ms=(\d+) presented=(\d+) fps=\S+ gap_ms=(\d+)", log)
    if not (first and "verified=true" in log and len(ticks) >= 3):
        raise ValueError("incomplete or unverified session")
    windows = [(int(t), int(n), int(g)) for t, n, g in ticks if int(t) >= int(first[1])]
    if len(windows) < 2:
        raise ValueError("no complete presentation windows")
    span = (windows[-1][0] - windows[0][0]) / 1000
    fps = sum(n for _, n, _ in windows[1:]) / span
    worst = max(g for _, _, g in windows)
    good = sum(n * 1000 >= 55 * (t - prev[0]) and 900 <= t - prev[0] <= 1100
               for prev, (t, n, _) in zip(windows, windows[1:]))
    return (float(observed[1]) if observed else None, int(first[1]), span,
            fps, good / (len(windows) - 1), worst)


if __name__ == "__main__":
    times = []
    failures = 0
    for path in sys.argv[1:]:
        try:
            observed, first, span, fps, good, worst = summary(path)
        except ValueError as error:
            print(path, error)
            failures += 1
            continue
        print(f"{path} signal_ms={observed} engine_ms={first} seconds={span:.2f} "
              f"fps={fps:.2f} windows_ge55={good:.1%} max_gap_ms={worst} sizes={resolutions(path)}")
        if observed is not None:
            times.append(observed)
    if times:
        print(f"n={len(times)} failed={failures} p50_ms={statistics.median(times)} "
              f"p95_ms={sorted(times)[math.ceil(.95*len(times))-1]}")
    sys.exit(1 if failures else 0)

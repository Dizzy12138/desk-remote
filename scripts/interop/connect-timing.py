#!/usr/bin/env python3
"""Print a per-phase breakdown of DESK-TIMING connection summaries.

Reads the given files (or stdin): host-service.log, Public/connect-timing.log, session-controls.log,
the Mac connect-timing.log, a "复制诊断" paste or controller-session.sh output. Every line that
contains "DESK-TIMING {json}" is one connection. Controller times count from the connect click,
host times from the session-start event. When both sides of one session are present, the host
phases are also shown on the controller's clock, anchored at the controller's lease phase. That
anchor is approximate: the coordinator sends the host event just before it answers the lease.
"""
import json
import re
import sys

PREFIX = "DESK-TIMING "
PHASES = {
    "controller": ["network", "lease", "direct", "paired", "player", "rtsp", "packet", "frame", "input"],
    "host": ["event", "sunshine", "pin", "reprobe", "launch", "rtsp", "connected", "encoder"],
}
LABELS = {
    ("controller", "network"): "managed network ready",
    ("controller", "lease"): "lease granted",
    ("controller", "direct"): "direct path confirmed",
    ("controller", "paired"): "pairing done or skipped",
    ("controller", "player"): "player launched",
    ("controller", "rtsp"): "RTSP handshake started",
    ("controller", "packet"): "first video packet",
    ("controller", "frame"): "rendered frames reported",
    ("controller", "input"): "input stream started",
    ("host", "event"): "session event received",
    ("host", "sunshine"): "Sunshine ready",
    ("host", "pin"): "pairing PIN accepted",
    ("host", "reprobe"): "encoder re-probe for /launch",
    ("host", "launch"): "/launch handled",
    ("host", "rtsp"): "RTSP session started",
    ("host", "connected"): "control stream connected",
    ("host", "encoder"): "session encoder created",
}
WORD = re.compile(r"^[A-Za-z0-9.-]{1,32}$")


def parse_line(text):
    """Return a validated summary dict, or None when the line holds no usable summary."""
    start = text.find(PREFIX)
    if start < 0:
        return None
    try:
        value = json.JSONDecoder().raw_decode(text[start + len(PREFIX):])[0]
    except ValueError:
        return None
    if not isinstance(value, dict) or value.get("v") != 1 or value.get("role") not in PHASES:
        return None
    phases = value.get("phases")
    if not isinstance(phases, dict):
        return None
    known = PHASES[value["role"]]
    clean = {}
    for name, at in phases.items():
        if name in known and isinstance(at, int) and not isinstance(at, bool) and 0 <= at < 86_400_000:
            clean[name] = at
    notes = value.get("notes") if isinstance(value.get("notes"), dict) else {}
    session = value.get("session") if isinstance(value.get("session"), str) else ""
    total = value.get("totalMs")
    return {
        "role": value["role"],
        "os": value.get("os") if isinstance(value.get("os"), str) and WORD.match(value.get("os")) else "unknown",
        "session": session if re.fullmatch("[0-9a-f]{8}", session) else "",
        "outcome": value.get("outcome") if isinstance(value.get("outcome"), str) else "unknown",
        "totalMs": total if isinstance(total, int) and not isinstance(total, bool) and total >= 0 else None,
        "phases": {name: clean[name] for name in known if name in clean},
        "notes": {k: v for k, v in notes.items() if isinstance(k, str) and isinstance(v, str)
                  and WORD.match(k) and WORD.match(v)},
    }


def read(lines):
    return [summary for summary in map(parse_line, lines) if summary]


def describe(summary):
    """Rows of (phase, at, step) in time order (schema order for ties); step is the time since the previous row."""
    rows, previous = [], 0
    for name, at in sorted(summary["phases"].items(), key=lambda item: item[1]):
        rows.append((name, at, at - previous))
        previous = at
    return rows


def format_summary(summary):
    head = f"{summary['role']} ({summary['os']})"
    if summary["session"]:
        head += f" session {summary['session']}"
    head += f"  outcome {summary['outcome']}"
    if summary["totalMs"] is not None:
        head += f"  total {summary['totalMs']} ms"
    out = [head]
    for name, at, step in describe(summary):
        label = LABELS.get((summary["role"], name), name)
        out.append(f"  {name:<10}{at:>8} ms  +{step:>6} ms  {label}")
    if summary["notes"]:
        out.append("  notes     " + ", ".join(f"{k}={v}" for k, v in sorted(summary["notes"].items())))
    missing = [name for name in PHASES[summary["role"]] if name not in summary["phases"]]
    if missing:
        out.append("  missing   " + ", ".join(missing))
    return out


def merge(controller, host):
    """Both sides of one session on the controller's clock, anchored at its lease phase."""
    anchor = controller["phases"].get("lease")
    if anchor is None:
        return []
    rows = [(at, "controller", name) for name, at in controller["phases"].items()]
    rows += [(anchor + at, "host", name) for name, at in host["phases"].items()]
    rows.sort(key=lambda row: (row[0], row[1] == "controller"))
    return rows


def report(summaries):
    out = []
    for summary in summaries:
        out += format_summary(summary) + [""]
    by_session = {}
    for summary in summaries:
        if summary["session"]:
            by_session.setdefault(summary["session"], {})[summary["role"]] = summary
    for session, sides in by_session.items():
        if {"controller", "host"} <= sides.keys():
            rows = merge(sides["controller"], sides["host"])
            if rows:
                out.append(f"session {session} on the controller clock (host anchored at lease, approximate)")
                out += [f"  {at:>8} ms  {side:<10} {name}" for at, side, name in rows]
                out.append("")
    return out


def main(paths):
    lines = []
    if not paths:
        lines = sys.stdin.read().splitlines()
    for path in paths:
        with open(path, encoding="utf-8", errors="replace") as file:
            lines += file.read().splitlines()
    summaries = read(lines)
    if not summaries:
        print("No DESK-TIMING lines found.", file=sys.stderr)
        return 1
    print("\n".join(report(summaries)).rstrip())
    return 0


if __name__ == "__main__":
    sys.exit(main(sys.argv[1:]))

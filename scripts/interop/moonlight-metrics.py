#!/usr/bin/env python3
"""Read explicit Moonlight Qt 6.2 logs in order. Emit one redacted JSON object per path.

Only global playback statistics count as measured FPS, never configuration or
test decoder messages. Missing metrics are omitted rather than reported as zero.
"""
import json
import os
import re
import stat
import sys

RENDERERS = {
    "VideoToolbox (Metal)": "metal",
    "VideoToolbox (AVSampleBufferDisplayLayer)": "avsamplebuffer",
    "Vulkan (libplacebo)": "vulkan",
    "SDL": "sdl", "SDL2": "sdl", "Metal": "metal", "VideoToolbox": "videotoolbox",
}
NUMBER = r"([0-9]{1,6}(?:\.[0-9]{1,4})?)"
METRICS = [
    (re.compile(label + NUMBER + unit + r"$"), key)
    for label, unit, key in [
        ("Incoming frame rate from network: ", " FPS", "incomingFps"),
        ("Decoding frame rate: ", " FPS", "decodingFps"),
        ("Rendering frame rate: ", " FPS", "renderingFps"),
        ("Frames dropped by your network connection: ", "%", "networkDropPct"),
        ("Frames dropped due to network jitter: ", "%", "jitterDropPct"),
        ("Average decoding time: ", " ms", "decodeMs"),
        ("Average frame queue delay: ", " ms", "queueMs"),
        (r"Average rendering time \(including monitor V-sync latency\): ", " ms", "renderMs"),
    ]
]


def timestamp(line):
    found = re.match(r"^\[?([0-9]{2}):([0-5][0-9]):([0-5][0-9](?:\.[0-9]{1,3})?)", line)
    if found:
        h, m, s = found.groups()
        return int(h) * 3600 + int(m) * 60 + float(s)


def parse(lines):
    setup, stats = {}, {}
    live = global_stats = probe = False
    failure = first = bitrate = None
    for raw in lines:
        line = raw.decode("utf-8", errors="replace").strip()
        if "Test decode" in line or "Renderer '" in line:
            probe = True
        rate = re.search(r"Video bitrate: ([0-9]{1,6}) kbps$", line)
        if rate:
            bitrate = int(rate[1])
        size = re.search(r"Video stream is ([0-9]{1,5})x([0-9]{1,5})x([0-9]{1,3}) \(format 0x([0-9a-fA-F]{1,8})\)", line)
        if "Starting video stream..." in line or size and (not live or global_stats):
            setup = {"renderer": "unknown", "vsync": "unknown", "framePacing": "unknown"}
            if bitrate is not None:
                setup["targetKbps"] = bitrate
            stats, live, global_stats, first, failure = {}, True, False, None, None
        if size:
            setup.update(zip(("configuredWidth", "configuredHeight", "targetFps"), map(int, size.groups()[:3])))
            setup["streamFormat"] = int(size[4], 16)
        if "Failed to initialize video capture/encoding" in line:
            failure = "capture_failed"
        elif "Video stream start failed:" in line:
            failure = failure or "start_failed"
        elif "Terminating connection due to lack of a successful video frame" in line:
            failure = failure or "decode_failed"
        if "Global video stats" in line:
            stats, global_stats = {}, True
            continue
        if not live and not global_stats:
            continue
        if "Stopping video stream..." in line:
            end = timestamp(line)
            if first is not None and end is not None and end >= first:
                setup["durationSeconds"] = round(end - first, 3)
            live = False
            continue
        if live and not global_stats:
            match = re.search(r"Renderer '([^']{1,64})'(?: with '([^']{1,64})' backend)? chosen$", line)
            if match:
                setup["renderer"] = RENDERERS.get(match[1], "unknown")
                if match[2]:
                    setup["backend"] = RENDERERS.get(match[2], "unknown")
            sync = re.search(r"V-sync (enabled|disabled)$", line)
            if sync:
                setup["vsync"] = sync[1]
            if "Disabling V-sync because refresh rate limit exceeded" in line:
                setup["vsync"] = "disabled"
            pacing = re.search(r"Frame pacing( disabled)?: target ([0-9]{1,3}) Hz with ([0-9]{1,3}) FPS stream$", line)
            if pacing:
                setup.update(framePacing="disabled" if pacing[1] else "enabled",
                             displayHz=int(pacing[2]), targetFps=int(pacing[3]))
            packet = re.search(r"Received first video packet after ([0-9]{1,6}) ms$", line)
            if packet:
                setup["firstPacketMs"] = int(packet[1])
                first = timestamp(line)
            continue
        if not global_stats:
            continue
        stream = re.search(r"Video stream: ([0-9]{1,5})x([0-9]{1,5}) " + NUMBER + r" FPS \(Codec: ([^)]+)\)$", line)
        if stream:
            codec = stream[4].split(" ", 1)[0]
            stats.update(width=int(stream[1]), height=int(stream[2]), streamFps=float(stream[3]),
                         codec={"H.264": "h264", "HEVC": "hevc", "AV1": "av1"}.get(codec, "unknown"))
        for pattern, key in METRICS:
            match = pattern.search(line)
            if match:
                value = float(match[1])
                if not key.endswith("Pct") or value <= 100:
                    stats[key] = value
                break
        network = re.search(r"Average network latency: " + NUMBER + r" ms(?: \(variance: " + NUMBER + r" ms\))?$", line)
        if network:
            stats["networkMs"] = float(network[1])
            if network[2]:
                stats["networkVarianceMs"] = float(network[2])
        host = re.search("Host processing latency min/max/average: " + "/".join([NUMBER] * 3) + " ms$", line)
        if host:
            stats.update(zip(("hostMinMs", "hostMaxMs", "hostAvgMs"), map(float, host.groups())))

    if failure:
        status = failure
    elif global_stats:
        # Qt 6.2 on macOS omits the overlay's "Video stream:" line from
        # the final summary. Keep negotiated dimensions separate from the
        # overlay rather than reporting a requested FPS as an observation.
        required = {"incomingFps", "decodingFps", "renderingFps"}
        has_stream = ({"width", "height"} <= stats.keys() or
                      first is not None and {"configuredWidth", "configuredHeight"} <= setup.keys())
        status = "ok" if has_stream and required <= stats.keys() else "partial_stats"
        if stats.get("renderingFps") == 0:
            status = "no_render"
    elif setup:
        status = "no_stats"
    else:
        status = "probe_only" if probe else "unrecognized"
    return {"status": status, **setup, **stats}


def read(path):
    try:
        flags = os.O_RDONLY | os.O_NONBLOCK | getattr(os, "O_NOFOLLOW", 0)
        with os.fdopen(os.open(path, flags), "rb") as file:
            if stat.S_ISREG(os.fstat(file.fileno()).st_mode):
                return parse(file)
    except (OSError, ValueError):
        pass
    return {"status": "read_error"}


if __name__ == "__main__":
    if len(sys.argv) < 2:
        sys.exit("Pass one or more explicit Moonlight log paths.")
    for filename in sys.argv[1:]:
        print(json.dumps(read(filename), separators=(",", ":"), allow_nan=False))

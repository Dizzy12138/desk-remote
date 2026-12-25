"""Loopback control-plane fixture for the real macOS ControllerModel probe."""
import hashlib
import json
import os
import re
import runpy
import secrets
import shlex
import shutil
import signal
import stat
import subprocess
import sys
import tempfile
import threading
import time
import uuid
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer
from pathlib import Path


PLAYER = """#!/bin/sh
set -eu
[ -e portable.dat ] && [ -d moonlight-stream.com ] || exit 98
own="$PWD"
cd "$(dirname "$0")"
ln -s "$own" "scope-${own##*/}"
[ "$2" = 100.64.0.42 ] || exit 90
case "$1" in
  list)
    if [ "$(cat scenario)" = settling ] && [ ! -e first-check ]; then
        touch first-check
        echo waiting >> actions
        exit 1
    fi
    if [ "$(cat scenario)" = adapt-retry ] && [ ! -e host-paired ]; then echo unnecessary-list >> actions; fi
    case "$(cat scenario)" in
      no-desktop) echo 'Desktop Backup'; exit 0 ;;
      pre-paired|saved-no-pin) printf 'Other\\r\\n Desktop \\r\\n'; exit 0 ;;
    esac
    [ -e host-paired ] || exit 1
    echo verified >> actions
    echo Desktop ;;
  pair)
    [ "$3" = --pin ] && [ "$4" = 0345 ] || exit 91
    echo pair >> actions
    case "$(cat scenario)" in
      delayed-exit|settling|resume)
        printf '[General]\\ncertificate=x\\nkey=y\\nuniqueid=1\\n[hosts]\\n1\\\\srvcert=test\\n' > "$own/moonlight-stream.com/Moonlight.ini"
        touch host-paired; exec /bin/sleep 24 ;;
      confirmed-after-error) touch host-paired; exit 1 ;;
      unconfirmed) exit 1 ;;
      slow) /bin/sleep 14 ;;
      pair-exit-zero) exit 0 ;;
      cancel|revoked) exec /bin/sleep 4 ;;
    esac
    touch host-paired ;;
  stream)
    [ "$3" = Desktop ] || exit 92
    case "$(cat scenario)" in
      adapt-*)
        case " $* " in
          *" --resolution 3840x2160 --fps 60 --bitrate 50000 "*) h=2160 ;;
          *" --resolution 2560x1440 --fps 60 --bitrate 25000 "*) h=1440 ;;
          *" --resolution 1920x1080 --fps 60 --bitrate 12000 "*) h=1080 ;;
          *) exit 97 ;;
        esac
        echo "play-$h" >> actions
        log="$own/Moonlight-1.log"
        echo '00:00:12 - SDL Info (0): Received first video packet after 700 ms' > "$log"
        case "$(cat scenario)-$h" in
          adapt-loss-2160|adapt-recovery-2160)
            echo '00:00:14 - SDL Info (0): Connection status update: 1' >> "$log" ;;
          adapt-retry-2160|adapt-limit-*|adapt-cancel-2160|adapt-revoke-2160|adapt-route-2160|adapt-manual-2160)
            echo '00:00:15 - SDL Error (0): Failed to recreate decoder after reset' >> "$log"
            exit 1 ;;
          adapt-capture-2160)
            echo 'Failed to initialize video capture/encoding. (Error 503)' >> "$log"
            exit 1 ;;
          adapt-probe-2160)
            echo 'Decoder failed to initialize after successful test' >> "$log" ;;
        esac
        if [ "$(cat scenario)" = adapt-recovery ]; then echo "$log" > location; fi
        exec /bin/sleep 25 ;;
      resume)
        case " $* " in
          *" --resolution 1920x1080 --fps 60 "*" --vsync --frame-pacing "*|*" --resolution 1920x1080 --fps 60 "*" --no-vsync --no-frame-pacing "*) ;;
          *) exit 95 ;;
        esac ;;
      auto-4k|sync-4k)
        case " $* " in
          *" --resolution 3840x2160 --fps 60 --bitrate 50000 --video-codec auto "*) ;;
          *) exit 93 ;;
        esac
        expected=--no-vsync
        if [ "$(cat scenario)" = sync-4k ]; then expected=--vsync; fi
        case " $* " in
          *" $expected --no-frame-pacing "*) ;;
          *) exit 94 ;;
        esac ;;
      *)
        case " $* " in
          *" --resolution 1920x1080 --fps 60 "*" --no-vsync --no-frame-pacing "*) ;;
          *) exit 95 ;;
        esac ;;
    esac
    if [ "$(cat scenario)" = resume ]; then
      echo 'Received first video packet after 8 ms' > "$own/Moonlight-1.log"
      if grep -q '^play$' actions; then
        case " $* " in
          *" --bitrate 6000 "*) echo replay >> actions; exec /bin/sleep 10 ;;
          *) exit 96 ;;
        esac
      fi
      case " $* " in *" --bitrate 12000 "*) ;; *) exit 97 ;; esac
      echo 'Frames dropped by your network connection: 18.86%' >> "$own/Moonlight-1.log"
    fi
    echo play >> actions
    if [ "$(cat scenario)" = capture ]; then
      echo 'Failed to initialize video capture/encoding. (Error 503)' > "$own/Moonlight-1.log"
      exit 0
    fi
    # A forgotten disconnect must not keep a test process alive indefinitely.
    exec /bin/sleep 10 ;;
  *) exit 93 ;;
esac
"""


class Handler(BaseHTTPRequestHandler):
    def handle(self):
        try:
            super().handle()
        except (BrokenPipeError, ConnectionResetError):
            # The controller deliberately cancels its SSE reader before releasing a lease.
            if not getattr(self, "path", "").startswith("/v1/controller/events?"):
                raise

    def log_message(self, *_):
        pass

    def reply(self, value, status=200):
        data = json.dumps(value).encode()
        self.send_response(status)
        self.send_header("Content-Type", "application/json")
        self.send_header("Content-Length", str(len(data)))
        self.end_headers()
        self.wfile.write(data)

    def reject(self):
        self.server.record("unexpected " + self.command + " " + self.path)
        self.reply({"message": "Unexpected request"}, 400)

    def handle_api(self):
        server = self.server
        if self.headers.get("Authorization") != "Bearer " + server.key:
            return self.reject()
        session = "/v1/sessions/" + server.lease
        route = self.command + " " + self.path
        body = json.loads(self.rfile.read(int(self.headers.get("Content-Length", 0))) or b"{}")
        if route == "GET /v1/network":
            return self.reply({"managed": True})
        if route == "GET /v1/devices":
            return self.reply([])
        if route == "POST /v1/direct-session":
            if (body.get("code") != "123456789" or "password" in body or
                    body.get("passwordHash") != hashlib.sha256(b"fixture-password").hexdigest()):
                return self.reject()
            if server.case == "cancel-recovery" or (server.case == "cold-encoder" and time.monotonic() < server.ready_at):
                server.record("starting")
                return self.reply({"code": "DEVICE_UNAVAILABLE", "reason": "starting", "message": "starting"}, 409)
            if server.case == "resume" and server.released.is_set():
                server.released.clear()
                server.lease = str(uuid.uuid4())
                server.snapshot.update(lease=server.lease)
                server.snapshot.pop("pin", None)
            server.record("acquire")
            if server.case in ("approved", "cancel-consent", "missed-consent"):
                return self.reply(server.pending)
            return self.reply(server.snapshot)
        if route == "GET " + session and server.case == "missed-consent":
            if "no-cache" not in self.headers.get("Cache-Control", ""):
                return self.reject()
            server.record("poll")
            return self.reply(server.snapshot)
        if route == "GET " + session and server.case.startswith("adapt-"):
            server.record("verify")
            if server.case == "adapt-cancel":
                server.released.wait(timeout=2)
                return
            if server.case == "adapt-recovery":
                log = Path((server.path / "location").read_text().strip())
                with log.open("a") as f:
                    print("00:00:26 - SDL Info (0): Connection status update: 0", file=f)
            if server.case == "adapt-revoke":
                return self.reply(dict(server.snapshot, state="pending"))
            return self.reply(server.snapshot)
        if route == "GET " + session and server.case.startswith("live-"):
            server.record("verify")
            return self.reply(dict(server.snapshot, expires=int(time.time()*1000)+45000))
        if route == "POST " + session + "/pairing-complete":
            server.record("paired")
        elif route == "POST " + session + "/stream":
            if body.get("path") != "direct" or body.get("quality") != server.snapshot["stream"]["quality"]:
                return self.reject()
            server.record("report")
            return self.reply({"ok": True, "profile": server.snapshot["stream"]["direct"]})
        elif route == "PATCH " + session:
            server.record("renew")
            if server.case == "live-native":
                server.snapshot.update(expires=int(time.time()*1000)+45000)
                return self.reply({"ok": True, "expires": server.snapshot["expires"]})
        elif route == "DELETE " + session:
            if server.case == "release-retry" and "retry" not in server.actions():
                server.record("retry")
                return self.reply({"message": "temporary"}, 503)
            server.record("release")
            server.released.set()
        elif route == "GET /v1/controller/events?lease=" + server.lease:
            self.send_response(200)
            self.send_header("Content-Type", "text/event-stream")
            self.end_headers()
            if server.case in ("approved", "cancel-consent", "missed-consent") and not server.consent_sent:
                server.consent_sent = True
                self.wfile.write(("event: session\ndata: " + json.dumps(server.pending) + "\n\n").encode())
                server.record("consent")
                if server.case in ("cancel-consent", "missed-consent"):
                    server.released.wait(timeout=6)
                    return
                server.record("approved")
            self.wfile.write(("event: session\ndata: " + json.dumps(server.snapshot) + "\n\n").encode())
            if server.case.startswith("live-"):
                # Keep the event stream open during the multi-minute run.
                while not server.released.wait(timeout=10):
                    self.wfile.write(b": heartbeat\n\n")
                    self.wfile.flush()
                return
            if server.case in ("ended", "revoked"):
                trigger = "pair" if server.case == "revoked" else "play"
                deadline = time.monotonic() + 3
                while trigger not in server.actions() and time.monotonic() < deadline:
                    time.sleep(0.02)
                server.record("ended")
                self.wfile.write(b'event: ended\ndata: {"status":409,"message":"TEST_HOST_ENDED"}\n\n')
            return
        else:
            return self.reject()
        self.reply({"ok": True})

    do_GET = do_POST = do_PATCH = do_DELETE = handle_api


def clean_test_players(folder):
    # Foundation can use the Darwin temp root despite TMPDIR. The Swift test
    # process may exit before the async player termination handler runs.
    # Only consider directories recorded by this scenario, never global logs.
    base = (folder / "Library/Application Support/DeskRemote/Players").resolve()
    temp = Path(subprocess.check_output(["/usr/bin/getconf", "DARWIN_USER_TEMP_DIR"], text=True).strip()).resolve()
    for link in folder.glob("scope-desk-player-*"):
        if not link.is_symlink():
            continue
        path = link.readlink()
        if (path.parent.resolve() not in (temp, folder.resolve()) or path.is_symlink() or not path.is_dir()
                or not re.fullmatch(r"desk-player-[0-9A-F-]{36}", path.name) or path.stat().st_uid != os.getuid()):
            continue
        profile = path / "moonlight-stream.com"
        if (profile.is_symlink() and profile.resolve().parent == base
                and re.fullmatch("[a-f0-9]{64}", profile.resolve().name) and (path / "portable.dat").is_file()):
            shutil.rmtree(path, ignore_errors=True)


TIERS = {"1080p60": (1920, 1080, 12000), "1440p60": (2560, 1440, 25000), "2160p60": (3840, 2160, 50000)}


def exercise(binary, case, folder, seconds=0, tier="1080p60"):
    player = folder / ("Moonlight" if case == "resume" else "player")
    live = case in ("live-loss", "live-native")
    if live:
        # Map the fake control-plane address to the disposable Mac tsnet reader. Never
        # create arbitrary forwarding rules or allow a target from the HTTP fixture.
        player.write_text("""#!/bin/sh
set -eu
[ -e portable.dat ] && [ -d moonlight-stream.com ] && [ "$2" = 100.64.0.42 ] || exit 98
ln -s "$PWD" "$(dirname "$0")/scope-${PWD##*/}"
cmd="$1"
shift 2
if [ "$cmd" = stream ]; then ln -s "$PWD" "$(dirname "$0")/active-$$"; fi
case "$cmd" in
  list|pair|stream|quit) echo "$cmd" >> "$(dirname "$0")/actions" ;;
  *) exit 91 ;;
esac
exec """ + shlex.quote(sys.argv[4]) + ' "$cmd" 127.0.0.1:48989 "$@"\n')
    else:
        player.write_text(PLAYER)
    player.chmod(0o700)
    (folder / "scenario").write_text(case)
    actions = folder / "actions"
    actions.touch()

    def record(action):
        with actions.open("a") as file:
            file.write(action + "\n")

    summaries = []

    def watch_video():
        # Keep an open descriptor until the process exits, so the normal player cleanup
        # cannot remove the end-of-stream summary before we read it. Output numbers only.
        metrics = runpy.run_path(str(Path(__file__).with_name("moonlight-metrics.py")))
        parse = metrics["parse"]
        handles = {}
        seen = set()
        while not server.released.wait(0.3):
            for path in folder.glob("active-*/Moonlight-*.log"):
                try:
                    if path not in handles:
                        scope = path.parent.resolve()
                        if not scope.name.startswith("desk-player-") or scope.stat().st_uid != os.getuid():
                            continue
                        if path.is_symlink() or path.stat().st_nlink != 1 or not path.is_file():
                            continue
                        handles[path] = path.open("rb")
                    source = handles[path]
                    source.seek(0)
                    data = source.read(2**20)
                except OSError:
                    continue
                for match in re.finditer(rb"Video stream is \d{1,5}x\d{1,5}x\d{1,3}|"
                                         rb"Connection status update: [01]|"
                                         rb"Starting (?:RTSP handshake|video stream|control stream|audio stream)|"
                                         rb"Received first video packet after \d{1,6} ms", data):
                    ident = (path, match.start())
                    if ident not in seen:
                        stamp = data[data.rfind(b"\n", 0, match.start())+1:][:8]
                        print("player", stamp.decode() if re.fullmatch(rb"\d\d:\d\d:\d\d", stamp) else "-",
                              match[0].decode("ascii"), "log bytes", len(data), flush=True)
                        seen.add(ident)
        for source in handles.values():
            with source:
                source.seek(0)
                summaries.append(parse(source))
                print("Summary", json.dumps(summaries[-1]), flush=True)
                if case == "live-native":
                    # Numbers only, every stream and connection-status change, for fps-soak.py.
                    source.seek(0)
                    print("Soak segments", json.dumps(metrics["segments"](source), separators=(",", ":")),
                          flush=True)

    with ThreadingHTTPServer(("127.0.0.1", 0), Handler) as server:
        server.key = secrets.token_hex(32)
        server.lease = str(uuid.uuid4())
        server.case = case
        server.ready_at = time.monotonic() + 38
        server.consent_sent = False
        server.released = threading.Event()
        server.record = record
        server.actions = lambda: actions.read_text().splitlines()
        server.snapshot = {
            "lease": server.lease, "state": "active", "deviceID": str(uuid.uuid4()),
            "address": "100.64.0.42", "pin": "0345",
            "capabilities": {"directOnly": True, "relayAllowed": case == "old-policy"},
            "stream": {
                "quality": "1080p60", "codec": "hevc", "directOnly": True,
                "direct": {"tier": "1080p60", "width": 1920, "height": 1080, "fps": 60,
                           "codec": "hevc", "bitrateKbps": 12000},
                "relay": {"tier": "disabled", "width": 0, "height": 0, "fps": 0,
                          "codec": "hevc", "bitrateKbps": 0},
            },
        }
        server.path = folder
        if case == "live-loss" or case.startswith("adapt-"):
            stream = server.snapshot["stream"]
            stream["quality"] = "2160p60" if case == "adapt-manual" else "auto"
            stream["ladder"] = {"direct": [
                dict(stream["direct"], tier="2160p60", width=3840, height=2160, bitrateKbps=50000),
                dict(stream["direct"], tier="1440p60", width=2560, height=1440, bitrateKbps=25000),
                stream["direct"],
                dict(stream["direct"], tier="1080p30", fps=30, bitrateKbps=6000),
            ]}
            stream["direct"] = stream["ladder"]["direct"][0]
            server.snapshot.update(expires=int(time.time()*1000)+45000, streamPath="direct")
        if case in ("auto-4k", "sync-4k"):
            server.snapshot["stream"]["quality"] = "auto"
            server.snapshot["stream"]["direct"].update(tier="2160p60", width=3840, height=2160, bitrateKbps=50000)
        if case == "live-native" and tier != "1080p60":
            width, height, bitrate = TIERS[tier]
            server.snapshot["stream"]["quality"] = tier
            server.snapshot["stream"]["direct"].update(tier=tier, width=width, height=height, bitrateKbps=bitrate)
        if live:
            pin = Path(sys.argv[3])
            if pin.is_symlink() or pin.stat().st_mode & 0o077 or pin.stat().st_uid != os.getuid():
                raise RuntimeError("Unsafe test PIN file")
            server.snapshot["pin"] = pin.read_text().strip()
            if not re.fullmatch("[0-9]{4}", server.snapshot["pin"]):
                raise RuntimeError("Invalid test PIN file")
            server.snapshot.update(expires=int(time.time()*1000)+45000, streamPath="direct")
            (folder / "guard").symlink_to(pin, target_is_directory=False)
        if case in ("saved-no-pin", "missing-pin"):
            del server.snapshot["pin"]
        server.pending = {k: v for k, v in server.snapshot.items() if k not in ("address", "pin")}
        server.pending["state"] = "pending"
        thread = threading.Thread(target=server.serve_forever, args=(0.05,), daemon=True)
        thread.start()
        if live:
            watcher = threading.Thread(target=watch_video, daemon=True)
            watcher.start()
        try:
            env = dict(os.environ, TMPDIR=str(folder), HOME=str(folder), CFFIXED_USER_HOME=str(folder),
                       DESK_TEST_OPERATOR=server.key, DESK_TEST_SECONDS=str(seconds), DESK_TEST_TIER=tier)
            with subprocess.Popen([binary, str(server.server_port), case], cwd=folder, env=env,
                                  start_new_session=True) as proc:
                try:
                    status = proc.wait(timeout=115 + seconds if live else 70 if case == "cold-encoder" else 32)
                except (subprocess.TimeoutExpired, KeyboardInterrupt):
                    try:
                        os.killpg(proc.pid, signal.SIGKILL)
                    except ProcessLookupError:
                        pass
                    raise
        finally:
            server.released.set()
            if live:
                watcher.join(timeout=3)
            server.shutdown()
            thread.join()
            clean_test_players(folder)

        expected = {
            "auto-4k": ["acquire", "pair", "verified", "paired", "report", "play", "release"],
            "sync-4k": ["acquire", "pair", "verified", "paired", "report", "play", "release"],
            "pre-paired": ["acquire", "paired", "report", "play", "release"],
            "no-desktop": ["acquire", "release"],
            "missing-pin": ["acquire", "release"],
            "saved-no-pin": ["acquire", "report", "play", "release"],
            "pair-exit-zero": ["acquire", "pair", "release"],
            "missed-consent": ["acquire", "consent", "poll", "pair", "verified", "paired", "report", "play", "release"],
            "resume": ["acquire", "pair", "verified", "paired", "report", "play", "release",
                       "acquire", "report", "replay", "release"],
            "release-retry": ["acquire", "pair", "verified", "paired", "report", "play", "retry", "release"],
            "delayed-exit": ["acquire", "pair", "verified", "paired", "report", "play", "release"],
            "settling": ["acquire", "pair", "waiting", "verified", "paired", "report", "play", "release"],
            "confirmed-after-error": ["acquire", "pair", "verified", "paired", "report", "play", "release"],
            "unconfirmed": ["acquire", "pair", "release"],
            "approved": ["acquire", "consent", "approved", "pair", "verified", "paired", "report", "play", "release"],
            "cancel-consent": ["acquire", "consent", "release"],
            "revoked": ["acquire", "pair", "ended", "release"],
            "slow": ["acquire", "pair", "renew", "verified", "paired", "report", "play", "release"],
            "cancel": ["acquire", "pair", "release"],
            "blocked-udp": ["acquire", "release"],
            "second-probe": ["acquire", "pair", "verified", "paired", "report", "release"],
            "old-policy": ["acquire", "release"],
            "capture": ["acquire", "pair", "verified", "paired", "report", "play", "release"],
            "ended": ["acquire", "pair", "verified", "paired", "report", "play", "ended", "release"],
        }
        actual = server.actions()
        expected["cancel-recovery"] = ["starting"]
        if case == "cold-encoder":
            rejected = actual.count("starting")
            if not 6 <= rejected <= 20:
                raise RuntimeError(f"Unexpected startup attempts: {rejected}")
            expected[case] = ["starting"] * rejected + expected["auto-4k"]
        if case.startswith("adapt-"):
            extra = {"adapt-loss": ["verify", "verify", "play-1440"], "adapt-recovery": ["verify"],
                     "adapt-retry": ["verify", "play-1440"], "adapt-cancel": ["verify"],
                     "adapt-limit": ["verify", "play-1440", "verify", "play-1080"],
                     "adapt-revoke": ["verify"]}.get(case, [])
            expected[case] = ["acquire", "pair", "verified", "paired", "report", "play-2160"] + extra + ["release"]
            if case in ("adapt-loss", "adapt-recovery"):
                actual = [step for step in actual if step != "renew"]
        print_timing(folder)
        if live:
            print("Device run events:", " ".join(actual), flush=True)
            if case == "live-native":
                if status != 0:
                    raise RuntimeError("Controller exited before the native measurement completed")
                result = validate_native(summaries, actual, seconds, tier)
                print("Native result", json.dumps(result, separators=(",", ":")), flush=True)
                return
            if (status != 0 or actual[:2] != ["acquire", "pair"] or actual.count("stream") != 2
                    or actual.count("verify") < 2 or actual[-1] != "release"):
                raise RuntimeError("Live player downgrade did not complete")
            validate_playback(summaries)
            return
        if status != 0 or actual != expected[case]:
            raise RuntimeError(f"{case}: exit={status}, expected={expected[case]}, observed={actual}")
        print(f"PASS {case}  {' → '.join(actual)}", flush=True)


def print_timing(folder):
    """Per-phase breakdown of the controller's DESK-TIMING summaries for this run, if it wrote any."""
    path = folder / "timing"
    try:
        if path.is_symlink() or not path.is_file():
            return
        lines = path.read_text(errors="replace").splitlines()
        path.unlink()
    except OSError:
        return
    timing = runpy.run_path(str(Path(__file__).with_name("connect-timing.py")))
    summaries = timing["read"](lines)
    if summaries:
        print("\n".join(timing["report"](summaries)).rstrip(), flush=True)


def validate_native(summaries, actions, seconds, tier="1080p60"):
    width, height, _ = TIERS[tier]
    if ([a for a in actions if a not in ("renew", "list")] !=
            ["acquire", "pair", "paired", "report", "stream", "quit", "release"] or
            actions.count("renew") < seconds // 30):
        raise RuntimeError("Missing continuous native playback, renewal, quit or lease release")
    if len(summaries) != 1:
        raise RuntimeError("Expected a single native playback session")
    row = summaries[0]
    if ((row.get("configuredWidth"), row.get("configuredHeight"), row.get("targetFps")) != (width, height, 60)
            or (row.get("width", width), row.get("height", height)) != (width, height)
            or row.get("status") != "ok" or row.get("durationSeconds", 0) < seconds - 1
            or any(row.get(field, 0) <= 0 for field in ("renderingFps", "decodingFps", "incomingFps"))):
        raise RuntimeError(f"Missing native {tier} rendering evidence or duration")
    return dict(row, tier=tier, requestedSeconds=seconds, injectedLoss=False, leaseRenewals=actions.count("renew"),
                leaseReleased=True, controlPlane="loopback-fixture")


def validate_playback(summaries):
    sizes = [(row.get("configuredWidth"), row.get("configuredHeight"), row.get("targetFps"))
             for row in summaries]
    if (sizes != [(3840, 2160, 60), (2560, 1440, 60)]
            or any(row["status"] != "ok" or row.get("renderingFps", 0) <= 0 for row in summaries)
            or summaries[-1].get("durationSeconds", 0) < 15):
        raise RuntimeError("Missing playback evidence or unexpected stream size")


if __name__ == "__main__":
    executable = Path(sys.argv[1]).resolve()
    if len(sys.argv) in (6, 7) and sys.argv[2] == "--live-native":
        duration = int(sys.argv[5])
        tier = sys.argv[6] if len(sys.argv) == 7 else "1080p60"
        if tier not in TIERS:
            sys.exit("Unknown tier")
        marker = Path(sys.argv[3]).with_name("native-1080p60.ready")
        original = marker.lstat()
        if (not 60 <= duration <= 420 or not stat.S_ISREG(original.st_mode) or
                original.st_mode & 0o077 or original.st_uid != os.getuid() or
                marker.read_bytes() != b"native-1080p60\n"):
            sys.exit("Expected the current private native lab marker and 60–420 seconds")
        try:
            with tempfile.TemporaryDirectory(prefix="live-") as directory:
                exercise(executable, "live-native", Path(directory), duration, tier)
            # The player and lease are already closed. Let the 5 s sample
            # and 2 s peer heartbeat deliver the final paired window before
            # removing the coordinator marker. Never delay an abort.
            time.sleep(8)
        finally:
            try:
                if os.path.samestat(original, marker.lstat()):
                    marker.unlink()
            except FileNotFoundError:
                pass
        sys.exit(0)
    if len(sys.argv) == 5 and sys.argv[2] == "--live-loss":
        with tempfile.TemporaryDirectory(prefix="live-") as directory:
            exercise(executable, "live-loss", Path(directory))
        sys.exit(0)
    failures = []
    for scenario in ("resume", "cancel-recovery", "cold-encoder", "adapt-retry", "adapt-limit", "adapt-manual", "adapt-probe", "adapt-cancel",
                     "adapt-revoke", "adapt-route", "adapt-capture", "adapt-loss", "adapt-recovery", "auto-4k", "sync-4k", "delayed-exit", "confirmed-after-error", "unconfirmed",
                     "no-desktop", "pre-paired", "missing-pin", "saved-no-pin", "pair-exit-zero", "settling",
                     "cancel", "blocked-udp", "second-probe", "old-policy", "capture", "ended", "revoked",
                     "cancel-consent", "approved", "missed-consent", "release-retry", "slow"):
        with tempfile.TemporaryDirectory(prefix="scenario-") as directory:
            try:
                exercise(executable, scenario, Path(directory))
            except (RuntimeError, subprocess.TimeoutExpired) as error:
                failures.append(scenario)
                print(f"FAIL {error}", file=sys.stderr, flush=True)
    if failures:
        sys.exit("Failed controller scenarios: " + ", ".join(failures))

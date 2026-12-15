#!/usr/bin/env bash
# End-to-end test of the Rust stream client against the pinned headless Sunshine.
#
#   stream/tests/integration.sh            # H.264, then HEVC (restarts Sunshine with hevc_mode = 2)
#   SKIP_HEVC=1 SKIP_ENCRYPTED=1 stream/tests/integration.sh
#
# A third case restarts Sunshine with lan_encryption_mode = 2 (encrypted video) unless SKIP_ENCRYPTED is set.
# The C ABI case (unless SKIP_C_ABI) builds the C11 smoke test (crates/desk-stream-ffi/tests/c) and pairs, streams
# and reports a decode failure through desk_stream.h. The last case cancels a pairing nobody approves
# (`probe pair --timeout`) and checks it returns `cancelled` promptly.
#
# Steps: build desk-stream-probe (release), start headless Sunshine (tests/sunshine/run-headless.sh),
# pair with a fresh identity while approving the PIN in parallel, stream 10 s of 1280x720@60, then check
# the elementary stream with ffprobe (codec, resolution, frame count >= 90 % of seconds x fps) and that all
# stage timings were reported. Needs: cargo, python3, ffprobe, and whatever run-headless.sh install needs.
#
# Env: PROBE (prebuilt probe binary), SECONDS_TO_STREAM (10), FPS (60), WIDTH/HEIGHT (1280/720),
#      PIN (4321), SKIP_HEVC, SKIP_ENCRYPTED, SKIP_C_ABI, KEEP_SUNSHINE (do not stop Sunshine at the end), OUT_DIR.
set -euo pipefail

here=$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)
stream_dir=$(cd "$here/.." && pwd)
hs="$here/sunshine/run-headless.sh"

secs=${SECONDS_TO_STREAM:-10}
fps=${FPS:-60}
width=${WIDTH:-1280}
height=${HEIGHT:-720}
pin=${PIN:-4321}
out_dir=${OUT_DIR:-$(mktemp -d "${TMPDIR:-/tmp}/desk-stream-it.XXXXXX")}
id_dir="$out_dir/identity"
mkdir -p "$out_dir"

log() { printf '[integration] %s\n' "$*" >&2; }
fail() { log "FAIL: $*"; exit 1; }

for tool in python3 ffprobe; do
  command -v "$tool" >/dev/null || fail "$tool is required"
done

if [[ -z "${PROBE:-}" ]]; then
  log "building desk-stream-probe (release)"
  cargo build --quiet --release --manifest-path "$stream_dir/Cargo.toml" -p desk-stream-probe
  PROBE="$stream_dir/target/release/desk-stream-probe"
fi
[[ -x "$PROBE" ]] || fail "probe binary not found: $PROBE"

cleanup() {
  if [[ -z "${KEEP_SUNSHINE:-}" ]]; then
    "$hs" stop >/dev/null 2>&1 || true
  fi
}
trap cleanup EXIT

log "starting headless Sunshine"
"$hs" start >&2

# --- pairing -------------------------------------------------------------------------------------
# approve-pin waits for the pending request and then blocks until the handshake has finished, so it
# must run concurrently with the client.
log "pairing (PIN $pin, identity in $id_dir)"
"$hs" approve-pin "$pin" desk-stream-it >"$out_dir/approve.json" 2>"$out_dir/approve.err" &
approve_pid=$!
if ! "$PROBE" pair --host 127.0.0.1 --pin "$pin" --identity-dir "$id_dir" --name desk-stream-it \
    >"$out_dir/pair.json" 2>"$out_dir/pair.err"; then
  cat "$out_dir/pair.json" "$out_dir/pair.err" >&2 || true
  kill "$approve_pid" 2>/dev/null || true
  fail "pairing failed"
fi
wait "$approve_pid" || { cat "$out_dir/approve.err" >&2; fail "approve-pin failed"; }
log "pair: $(cat "$out_dir/pair.json")"

"$PROBE" serverinfo --host 127.0.0.1 --identity-dir "$id_dir" >"$out_dir/serverinfo.json"
python3 - "$out_dir/serverinfo.json" <<'PY' || fail "serverinfo does not report paired"
import json, sys
d = json.load(open(sys.argv[1]))
assert d.get("ok") and d.get("via") == "https" and d.get("pair_status") in (True, 1), d
PY

# --- streaming -----------------------------------------------------------------------------------
# run_case <label> <expected ffprobe codec_name> <file extension>
run_case() {
  local label=$1 codec=$2 ext=$3
  local es="$out_dir/$label.$ext" json="$out_dir/$label.json"
  log "[$label] streaming ${secs}s ${width}x${height}@${fps}"
  if ! "$PROBE" stream --host 127.0.0.1 --identity-dir "$id_dir" --out "$es" --seconds "$secs" \
      --width "$width" --height "$height" --fps "$fps" --bitrate 10000 --quit-app \
      >"$json" 2>"$out_dir/$label.err"; then
    cat "$json" >&2 || true
    tail -n 20 "$out_dir/$label.err" >&2 || true
    fail "[$label] probe stream failed"
  fi
  ffprobe -v error -count_frames -select_streams v:0 \
    -show_entries stream=codec_name,width,height,nb_read_frames -of json "$es" >"$out_dir/$label.ffprobe.json" \
    || fail "[$label] ffprobe could not parse the stream"
  python3 - "$json" "$out_dir/$label.ffprobe.json" "$codec" "$width" "$height" "$secs" "$fps" "$label" <<'PY'
import json, sys
probe = json.load(open(sys.argv[1]))
ff = json.load(open(sys.argv[2]))["streams"][0]
codec, width, height, secs, fps, label = sys.argv[3], int(sys.argv[4]), int(sys.argv[5]), int(sys.argv[6]), int(sys.argv[7]), sys.argv[8]
min_frames = int(secs * fps * 0.9)
frames = int(ff.get("nb_read_frames", 0))
stages = probe.get("stages_ms", {})
print(f"[{label}] stage timings (ms since start): " + ", ".join(f"{k}={v}" for k, v in stages.items()))
print(f"[{label}] stats: " + json.dumps(probe.get("stats")))
print(f"[{label}] ffprobe: codec={ff.get('codec_name')} {ff.get('width')}x{ff.get('height')} frames={frames} (min {min_frames})")
errors = []
if not probe.get("ok"): errors.append("probe reported ok=false")
if ff.get("codec_name") != codec: errors.append(f"codec {ff.get('codec_name')} != {codec}")
if (ff.get("width"), ff.get("height")) != (width, height): errors.append("resolution mismatch")
if frames < min_frames: errors.append(f"only {frames} frames")
for s in ("network", "paired", "launched", "rtsp", "first_packet", "first_au"):
    if s not in stages: errors.append(f"stage {s} missing")
vals = [stages[s] for s in ("network", "paired", "launched", "rtsp", "first_packet", "first_au") if s in stages]
if vals != sorted(vals): errors.append("stage timings not monotonic")
if errors:
    print(f"[{label}] FAIL: " + "; ".join(errors)); sys.exit(1)
print(f"[{label}] PASS")
PY
}

run_case h264 h264 h264

if [[ -z "${SKIP_C_ABI:-}" ]]; then
  # A fresh identity paired through ds_pair_begin/ds_pair_wait, then a stream pinned by the PEM alone.
  log "[c-abi] C11 smoke test: pair, stream 5 s, decode-failure report"
  "$hs" approve-pin 5678 desk-stream-c-smoke >"$out_dir/c-approve.json" 2>"$out_dir/c-approve.err" &
  approve_pid=$!
  if ! PROFILE=release OUT_DIR="$out_dir/c-smoke" "$stream_dir/crates/desk-stream-ffi/tests/c/run.sh" \
      127.0.0.1 47989 5678 5 2>"$out_dir/c-abi.err"; then
    tail -n 30 "$out_dir/c-abi.err" >&2 || true
    kill "$approve_pid" 2>/dev/null || true
    fail "[c-abi] C ABI smoke test failed"
  fi
  wait "$approve_pid" || { cat "$out_dir/c-approve.err" >&2; fail "[c-abi] approve-pin failed"; }
  grep -F '[c] aus=' "$out_dir/c-abi.err" >&2 || true
  log "[c-abi] PASS"
fi

if [[ -z "${SKIP_HEVC:-}" ]]; then
  log "restarting Sunshine with hevc_mode = 2"
  SUNSHINE_EXTRA_CONFIG='hevc_mode = 2' "$hs" restart >&2
  run_case hevc hevc hevc
fi

if [[ -z "${SKIP_ENCRYPTED:-}" ]]; then
  # Mode 2 makes the host require control, video and audio encryption (resolutions.md R-2).
  log "restarting Sunshine with lan_encryption_mode = 2"
  SUNSHINE_EXTRA_CONFIG='lan_encryption_mode = 2' "$hs" restart >&2
  run_case h264-encrypted h264 h264
fi

# --- cancelled pairing ---------------------------------------------------------------------------
# Nobody enters this PIN: the client must give up promptly when cancelled. Runs last because the host
# keeps the abandoned request pending (resolutions.md R-12), which would confuse a later approve-pin.
log "[pair-cancel] pairing without approval, cancelled after 2 s"
started=$SECONDS
if "$PROBE" pair --host 127.0.0.1 --pin 9999 --identity-dir "$out_dir/identity-cancel" --name desk-stream-cancel \
    --timeout 2 >"$out_dir/pair-cancel.json" 2>"$out_dir/pair-cancel.err"; then
  fail "[pair-cancel] pairing unexpectedly succeeded"
fi
grep -q '"name":"cancelled"' "$out_dir/pair-cancel.json" || { cat "$out_dir/pair-cancel.json" >&2; fail "[pair-cancel] not cancelled"; }
(( SECONDS - started <= 6 )) || fail "[pair-cancel] cancellation took $((SECONDS - started)) s"
log "[pair-cancel] PASS ($((SECONDS - started)) s); host still lists: $("$hs" pending 2>/dev/null | tr -d '\n')"

if [[ -n "${KEEP_SUNSHINE:-}" && ( -z "${SKIP_HEVC:-}" || -z "${SKIP_ENCRYPTED:-}" ) ]]; then
  "$hs" restart >&2 # back to the default configuration
fi

log "all cases passed; artefacts in $out_dir"

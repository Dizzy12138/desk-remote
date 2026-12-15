#!/usr/bin/env bash
# Headless Sunshine for the stream client's integration tests.
#
# Runs a pinned Sunshine release on Xvfb with software (libx264) encoding, a
# PulseAudio null sink and a moving clock window, with every file under one
# state directory. See README.md next to this script.
#
# Usage: run-headless.sh <command> [args]
#   install            download (cached, SHA-256 checked) and apt-install the pinned .deb + deps
#   start              start Xvfb, PulseAudio, the clock window and Sunshine; wait until ready
#   stop               stop everything this script started
#   restart            stop, then start
#   clean              stop, then delete the state dir (paired clients, certs, logs)
#   status             print what is running; exit 0 only if Sunshine answers serverinfo
#   wait               wait until serverinfo answers on HTTP and HTTPS
#   serverinfo         print the HTTP /serverinfo XML
#   serverinfo-https   print the HTTPS /serverinfo XML (uses the test client cert in the state dir)
#   pending            list pairing requests waiting for a PIN (GET /api/pin)
#   approve-pin <PIN> [client-name] [pairing-id]
#                      approve a pending pairing with a PIN (POST /api/pin). Waits up
#                      to $SUNSHINE_PIN_WAIT seconds for a request to show up. The POST
#                      returns only once the client finishes the pairing handshake (or
#                      Sunshine's ping_timeout passes), so run it alongside the client.
#   logs               tail the Sunshine log
#   env                print the settings in shell syntax
#
# Settings (environment):
#   SUNSHINE_STATE_DIR  state, config and logs   (default ${TMPDIR:-/tmp}/desk-remote-sunshine)
#   SUNSHINE_CACHE_DIR  download cache           (default ${XDG_CACHE_HOME:-$HOME/.cache}/desk-remote/sunshine)
#   SUNSHINE_DISPLAY    X display for Xvfb       (default :99)
#   SUNSHINE_RES        Xvfb screen WxH          (default 1280x720)
#   SUNSHINE_USER / SUNSHINE_PASS  web UI credentials (default deskremote / deskremote-test)
#   SUNSHINE_PORT       base port                (default 47989; HTTPS=port-5, web UI=port+1, RTSP=port+21)
#   SUNSHINE_BIND       address Sunshine binds   (default 127.0.0.1; 0.0.0.0 for containers/other hosts)
#   SUNSHINE_BIN        sunshine binary          (default: sunshine on PATH)
#   SUNSHINE_START_TIMEOUT  seconds to wait for serverinfo (default 60)
#   SUNSHINE_PIN_WAIT   seconds approve-pin waits for a pending request (default 30)
#   SUNSHINE_EXTRA_CONFIG  extra 'key = value' lines appended to sunshine.conf
set -euo pipefail

# ---- pinned release --------------------------------------------------------
SUNSHINE_VERSION="2026.914.233613"
SUNSHINE_COMMIT="63d35f702ee9e362e43263742981836ec0710384"
SUNSHINE_DEB="sunshine_${SUNSHINE_VERSION}-1+ubuntu24.04_amd64.deb"
SUNSHINE_DEB_SHA256="c38e9c705f650f8705f61702717e99bec34044c5028fcb8f23a08fe041292c21"
SUNSHINE_DEB_URL="https://github.com/LizardByte/Sunshine/releases/download/v${SUNSHINE_VERSION}/${SUNSHINE_DEB}"

# Runtime helpers besides the .deb's own dependencies.
APT_PACKAGES=(xvfb xterm x11-utils pulseaudio pulseaudio-utils curl ca-certificates openssl)

# ---- settings --------------------------------------------------------------
STATE_DIR="${SUNSHINE_STATE_DIR:-${TMPDIR:-/tmp}/desk-remote-sunshine}"
CACHE_DIR="${SUNSHINE_CACHE_DIR:-${XDG_CACHE_HOME:-$HOME/.cache}/desk-remote/sunshine}"
DISPLAY_NUM="${SUNSHINE_DISPLAY:-:99}"
RES="${SUNSHINE_RES:-1280x720}"
WEB_USER="${SUNSHINE_USER:-deskremote}"
WEB_PASS="${SUNSHINE_PASS:-deskremote-test}"
PORT="${SUNSHINE_PORT:-47989}"
HTTPS_PORT=$((PORT - 5))
WEB_PORT=$((PORT + 1))
RTSP_PORT=$((PORT + 21))
START_TIMEOUT="${SUNSHINE_START_TIMEOUT:-60}"
PIN_WAIT="${SUNSHINE_PIN_WAIT:-30}"
SUNSHINE_BIN="${SUNSHINE_BIN:-sunshine}"

CONF_DIR="$STATE_DIR/config"
LOG_DIR="$STATE_DIR/logs"
RUN_DIR="$STATE_DIR/run"
CONF_FILE="$CONF_DIR/sunshine.conf"
APPS_FILE="$CONF_DIR/apps.json"

log() { printf '[run-headless] %s\n' "$*" >&2; }
die() { log "error: $*"; exit 1; }

as_root() { if [ "$(id -u)" -eq 0 ]; then "$@"; else sudo "$@"; fi; }

pid_alive() { [ -f "$RUN_DIR/$1.pid" ] && kill -0 "$(cat "$RUN_DIR/$1.pid")" 2>/dev/null; }

stop_pid() {
  local name=$1 pid
  [ -f "$RUN_DIR/$name.pid" ] || return 0
  pid=$(cat "$RUN_DIR/$name.pid")
  if kill -0 "$pid" 2>/dev/null; then
    kill -TERM "$pid" 2>/dev/null || true
    for _ in $(seq 1 100); do kill -0 "$pid" 2>/dev/null || break; sleep 0.1; done
    if kill -0 "$pid" 2>/dev/null; then
      log "$name ($pid) did not exit after SIGTERM; sending SIGKILL"
      kill -KILL "$pid" 2>/dev/null || true
    else
      log "stopped $name ($pid)"
    fi
  fi
  rm -f "$RUN_DIR/$name.pid"
}

# Every process gets the same isolated environment.
child_env() {
  export DISPLAY="$DISPLAY_NUM"
  export XDG_CONFIG_HOME="$STATE_DIR/xdg-config"
  export XDG_RUNTIME_DIR="$RUN_DIR/xdg-runtime"
  export PULSE_RUNTIME_PATH="$XDG_RUNTIME_DIR/pulse"
  export PULSE_SERVER="unix:$PULSE_RUNTIME_PATH/native"
  export HOME="${HOME:-$STATE_DIR}"
  mkdir -p "$XDG_CONFIG_HOME" "$XDG_RUNTIME_DIR"
  chmod 700 "$XDG_RUNTIME_DIR"
}

# ---- install ---------------------------------------------------------------
fetch_deb() {
  mkdir -p "$CACHE_DIR"
  local f="$CACHE_DIR/$SUNSHINE_DEB"
  if [ -f "$f" ] && echo "$SUNSHINE_DEB_SHA256  $f" | sha256sum -c --status; then
    log "cached $f (sha256 ok)"
  else
    log "downloading $SUNSHINE_DEB_URL"
    curl -fsSL --retry 3 -o "$f.part" "$SUNSHINE_DEB_URL"
    echo "$SUNSHINE_DEB_SHA256  $f.part" | sha256sum -c --status \
      || { rm -f "$f.part"; die "SHA-256 mismatch for $SUNSHINE_DEB"; }
    mv "$f.part" "$f"
  fi
  printf '%s\n' "$f"
}

cmd_install() {
  local deb installed
  deb=$(fetch_deb)
  installed=$(dpkg-query -W -f='${Version}' sunshine 2>/dev/null || true)
  local missing=()
  local p
  for p in "${APT_PACKAGES[@]}"; do
    dpkg-query -W -f='${Status}' "$p" 2>/dev/null | grep -q 'install ok installed' || missing+=("$p")
  done
  if [ "$installed" = "${SUNSHINE_VERSION}-1+ubuntu24.04" ] && [ ${#missing[@]} -eq 0 ]; then
    log "sunshine $installed and helpers already installed"
    return 0
  fi
  log "installing sunshine ${SUNSHINE_VERSION} and: ${missing[*]:-(no extra packages)}"
  as_root env DEBIAN_FRONTEND=noninteractive apt-get update -qq
  # The .deb's postinst tries modprobe/udevadm/setcap; failures there are harmless here.
  as_root env DEBIAN_FRONTEND=noninteractive apt-get install -y -qq --no-install-recommends \
    "$deb" "${missing[@]}"
}

# ---- config ----------------------------------------------------------------
write_config() {
  mkdir -p "$CONF_DIR" "$LOG_DIR" "$RUN_DIR"
  cat >"$CONF_FILE" <<EOF
# Generated by run-headless.sh; rewritten on every start.
sunshine_name = desk-remote-ci
port = $PORT
address_family = ipv4
bind_address = ${SUNSHINE_BIND:-127.0.0.1}
origin_web_ui_allowed = pc
upnp = disabled
system_tray = disabled
notify_pre_releases = disabled

capture = x11
encoder = software
sw_preset = ultrafast
sw_tune = zerolatency

min_log_level = debug
log_path = $LOG_DIR/sunshine.log

file_apps = $APPS_FILE
file_state = $CONF_DIR/sunshine_state.json
credentials_file = $CONF_DIR/sunshine_state.json
pkey = $CONF_DIR/credentials/cakey.pem
cert = $CONF_DIR/credentials/cacert.pem

# ping_timeout also bounds how long POST /api/pin waits for the client handshake.
ping_timeout = 10000
EOF
  # Extra 'key = value' lines (newline-separated) from the caller win over the above.
  if [ -n "${SUNSHINE_EXTRA_CONFIG:-}" ]; then printf '%s\n' "$SUNSHINE_EXTRA_CONFIG" >>"$CONF_FILE"; fi
  cat >"$APPS_FILE" <<'EOF'
{
  "env": {},
  "apps": [
    { "name": "Desktop", "image-path": "desktop.png" }
  ]
}
EOF
}

# ---- start/stop ------------------------------------------------------------
start_xvfb() {
  if pid_alive xvfb; then return 0; fi
  local n=${DISPLAY_NUM#:}
  if [ -e "/tmp/.X${n}-lock" ]; then
    local other
    other=$(tr -d ' ' <"/tmp/.X${n}-lock" 2>/dev/null || true)
    if [ -n "$other" ] && kill -0 "$other" 2>/dev/null; then
      die "display $DISPLAY_NUM is already used by pid $other (not started by this script); set SUNSHINE_DISPLAY"
    fi
    rm -f "/tmp/.X${n}-lock" "/tmp/.X11-unix/X${n}"
  fi
  log "starting Xvfb $DISPLAY_NUM ${RES}x24"
  Xvfb "$DISPLAY_NUM" -screen 0 "${RES}x24" -nolisten tcp -noreset +extension RANDR \
    >"$LOG_DIR/xvfb.log" 2>&1 &
  echo $! >"$RUN_DIR/xvfb.pid"
  for _ in $(seq 1 50); do
    xdpyinfo -display "$DISPLAY_NUM" >/dev/null 2>&1 && return 0
    pid_alive xvfb || break
    sleep 0.2
  done
  die "Xvfb did not come up; see $LOG_DIR/xvfb.log"
}

start_pulse() {
  if pid_alive pulse; then return 0; fi
  if ! command -v pulseaudio >/dev/null; then log "pulseaudio not installed; audio disabled"; return 0; fi
  log "starting PulseAudio (null sink)"
  # --system is not wanted; root is tolerated in user mode with a warning.
  pulseaudio --daemonize=no --exit-idle-time=-1 --disallow-exit --disable-shm=yes \
    -n --load="module-native-protocol-unix" --load="module-null-sink sink_name=desk_null" \
    --load="module-always-sink" >"$LOG_DIR/pulseaudio.log" 2>&1 &
  echo $! >"$RUN_DIR/pulse.pid"
  for _ in $(seq 1 50); do
    pactl info >/dev/null 2>&1 && { pactl set-default-sink desk_null >/dev/null 2>&1 || true; return 0; }
    pid_alive pulse || break
    sleep 0.2
  done
  log "warning: PulseAudio did not come up (see $LOG_DIR/pulseaudio.log); continuing without audio"
  stop_pid pulse
}

start_clock() {
  if pid_alive clock; then return 0; fi
  log "starting moving clock window"
  # A full-screen xterm printing a fast-changing timestamp, so captured frames change.
  local geom cols rows
  cols=$(( ${RES%x*} / 10 )); rows=$(( ${RES#*x} / 20 ))
  geom="${cols}x${rows}+0+0"
  # shellcheck disable=SC2016  # expanded by the inner bash
  xterm -display "$DISPLAY_NUM" -geometry "$geom" -fa Monospace -fs 14 -bg black -fg green \
    -T desk-remote-clock \
    -e bash -c 'i=0; while :; do printf "%s  frame %08d\n" "$(date +%H:%M:%S.%N)" "$i"; i=$((i+1)); sleep 0.016; done' \
    >"$LOG_DIR/clock.log" 2>&1 &
  echo $! >"$RUN_DIR/clock.pid"
}

http_serverinfo() { curl -fsS --max-time 3 "http://127.0.0.1:${PORT}/serverinfo"; }
# The HTTPS listener demands a client certificate (TLS "certificate required" alert
# without one). A throwaway, unpaired cert gets a <root status_code="401" .../> answer,
# which is enough to prove the listener works; a paired cert gets the full document.
CLIENT_CERT="$CONF_DIR/test-client/cert.pem"
CLIENT_KEY="$CONF_DIR/test-client/key.pem"
ensure_client_cert() {
  [ -f "$CLIENT_CERT" ] && [ -f "$CLIENT_KEY" ] && return 0
  mkdir -p "$(dirname "$CLIENT_CERT")"
  openssl req -x509 -newkey rsa:2048 -nodes -sha256 -days 3650 -subj "/CN=desk-remote-test" \
    -keyout "$CLIENT_KEY" -out "$CLIENT_CERT" >/dev/null 2>&1
}
https_serverinfo_raw() {
  ensure_client_cert
  curl -sSk --max-time 3 --cert "$CLIENT_CERT" --key "$CLIENT_KEY" \
    "https://127.0.0.1:${HTTPS_PORT}/serverinfo"
}
https_serverinfo() { https_serverinfo_raw | grep -q '<root '; }

cmd_wait() {
  local deadline=$((SECONDS + START_TIMEOUT))
  until http_serverinfo >/dev/null 2>&1; do
    if [ -f "$RUN_DIR/sunshine.pid" ] && ! pid_alive sunshine; then
      tail -n 40 "$LOG_DIR/sunshine.stdout.log" >&2 || true
      die "sunshine exited during startup; see $LOG_DIR"
    fi
    [ $SECONDS -lt $deadline ] || die "serverinfo did not answer on port $PORT within ${START_TIMEOUT}s"
    sleep 0.5
  done
  log "HTTP serverinfo answers on 127.0.0.1:$PORT"
  # HTTPS needs the TLS listener; unpaired clients still get a serverinfo document.
  until https_serverinfo >/dev/null 2>&1; do
    [ $SECONDS -lt $deadline ] || die "HTTPS serverinfo did not answer on port $HTTPS_PORT within ${START_TIMEOUT}s"
    sleep 0.5
  done
  log "HTTPS serverinfo answers on 127.0.0.1:$HTTPS_PORT"
}

cmd_start() {
  command -v "$SUNSHINE_BIN" >/dev/null || die "sunshine not found; run '$0 install' first"
  mkdir -p "$LOG_DIR" "$RUN_DIR"
  child_env
  if pid_alive sunshine; then
    log "sunshine already running (pid $(cat "$RUN_DIR/sunshine.pid"))"
    cmd_wait
    return 0
  fi
  write_config
  start_xvfb
  start_pulse
  start_clock

  # Web UI credentials (idempotent: rewrites the hash in the state file).
  "$SUNSHINE_BIN" "$CONF_FILE" --creds "$WEB_USER" "$WEB_PASS" >"$LOG_DIR/creds.log" 2>&1 \
    || { cat "$LOG_DIR/creds.log" >&2; die "setting credentials failed"; }

  log "starting sunshine $SUNSHINE_VERSION (config $CONF_FILE)"
  # setsid: own process group, so the caller's Ctrl-C/job control does not reach it.
  setsid "$SUNSHINE_BIN" "$CONF_FILE" </dev/null >"$LOG_DIR/sunshine.stdout.log" 2>&1 &
  echo $! >"$RUN_DIR/sunshine.pid"
  cmd_wait
  if grep -qE 'Found H\.264 encoder' "$LOG_DIR/sunshine.log" 2>/dev/null; then
    log "encoder: $(grep -m1 -oE 'Found H\.264 encoder.*' "$LOG_DIR/sunshine.log")"
  else
    log "warning: no 'Found H.264 encoder' line in the log yet"
  fi
  log "ready: http=$PORT https=$HTTPS_PORT webui=$WEB_PORT rtsp=$RTSP_PORT display=$DISPLAY_NUM state=$STATE_DIR"
}

cmd_stop() {
  # Reverse order of start.
  stop_pid sunshine
  stop_pid clock
  stop_pid pulse
  stop_pid xvfb
}

cmd_status() {
  local p rc=0
  for p in xvfb pulse clock sunshine; do
    if pid_alive "$p"; then echo "$p: running (pid $(cat "$RUN_DIR/$p.pid"))"; else echo "$p: stopped"; fi
  done
  if http_serverinfo >/dev/null 2>&1; then echo "serverinfo: http ok (port $PORT)"; else echo "serverinfo: http not answering"; rc=1; fi
  if https_serverinfo >/dev/null 2>&1; then echo "serverinfo: https ok (port $HTTPS_PORT)"; else echo "serverinfo: https not answering"; fi
  echo "state: $STATE_DIR"
  return $rc
}

api() {
  # Local web API; Basic auth, no Origin/Referer so no CSRF token is needed.
  curl -sSk --max-time "${API_TIMEOUT:-5}" -u "$WEB_USER:$WEB_PASS" "$@"
}

cmd_pending() { api "https://127.0.0.1:${WEB_PORT}/api/pin"; echo; }

cmd_approve_pin() {
  local pin=${1:-} name=${2:-desk-remote-test} id=${3:-}
  [[ "$pin" =~ ^[0-9]{4}$ ]] || die "usage: $0 approve-pin <4-digit PIN> [client-name] [pairing-id]"
  if [ -z "$id" ]; then
    local deadline=$((SECONDS + PIN_WAIT)) list
    while :; do
      list=$(api "https://127.0.0.1:${WEB_PORT}/api/pin" || true)
      # Take the newest pending request's 32-hex id.
      id=$(printf '%s' "$list" | grep -oE '"id":"[0-9a-f]{32}"' | tail -n1 | cut -d'"' -f4 || true)
      [ -n "$id" ] && break
      [ $SECONDS -lt $deadline ] || die "no pending pairing request within ${PIN_WAIT}s (last: $list)"
      sleep 0.5
    done
  fi
  log "approving pairing $id with PIN $pin as '$name'"
  local out
  out=$(API_TIMEOUT=60 api -H 'Content-Type: application/json' \
    -d "{\"pairing_id\":\"$id\",\"pin\":\"$pin\",\"name\":\"$name\"}" \
    "https://127.0.0.1:${WEB_PORT}/api/pin")
  echo "$out"
  printf '%s' "$out" | grep -q '"status":true'
}

cmd_env() {
  cat <<EOF
SUNSHINE_VERSION=$SUNSHINE_VERSION
SUNSHINE_COMMIT=$SUNSHINE_COMMIT
SUNSHINE_STATE_DIR=$STATE_DIR
SUNSHINE_LOG=$LOG_DIR/sunshine.log
SUNSHINE_DISPLAY=$DISPLAY_NUM
SUNSHINE_HTTP_PORT=$PORT
SUNSHINE_HTTPS_PORT=$HTTPS_PORT
SUNSHINE_WEB_PORT=$WEB_PORT
SUNSHINE_RTSP_PORT=$RTSP_PORT
SUNSHINE_USER=$WEB_USER
SUNSHINE_PASS=$WEB_PASS
EOF
}

main() {
  local cmd=${1:-}
  shift || true
  case "$cmd" in
    install) cmd_install ;;
    start) cmd_start ;;
    stop) cmd_stop ;;
    restart) cmd_stop; cmd_start ;;
    clean) cmd_stop; rm -rf "$STATE_DIR"; log "removed $STATE_DIR" ;;
    status) cmd_status ;;
    wait) cmd_wait ;;
    serverinfo) http_serverinfo; echo ;;
    serverinfo-https) https_serverinfo_raw; echo ;;
    pending) cmd_pending ;;
    approve-pin) cmd_approve_pin "$@" ;;
    logs) tail -n "${1:-100}" "$LOG_DIR/sunshine.log" ;;
    env) cmd_env ;;
    *) sed -n '2,/^set -euo/p' "$0" | sed '$d; s/^# \{0,1\}//'; [ -z "$cmd" ] || exit 2 ;;
  esac
}

main "$@"

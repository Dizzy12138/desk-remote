# Headless Sunshine for stream integration tests

`run-headless.sh` runs the Sunshine release the product ships (v2026.914.233613,
commit `63d35f70`) on a machine with no GPU and no display, so the Rust stream client's
integration tests have something to pair with and stream from. It works in the dev container
(Ubuntu 24.04, root) and on GitHub Actions `ubuntu-24.04` (non-root with sudo). See the
`stream-sunshine-smoke` job in `.github/workflows/stream.yml`.

## Quick start

```sh
stream/tests/sunshine/run-headless.sh install   # once: cached .deb + apt deps (uses sudo if not root)
stream/tests/sunshine/run-headless.sh start     # Xvfb + PulseAudio + clock window + Sunshine; waits for serverinfo
stream/tests/sunshine/run-headless.sh status
stream/tests/sunshine/run-headless.sh serverinfo
python3 stream/tests/sunshine/pair_smoke.py     # optional: full pairing round trip via approve-pin
stream/tests/sunshine/run-headless.sh stop
```

The other commands are `restart`, `clean` (stop, then delete the state dir), `wait`,
`serverinfo-https`, `pending`, `approve-pin <PIN> [name] [pairing-id]`, `logs [n]` and `env`.
Running `start` while everything is already up does nothing, and `stop` only stops processes
that this script started (it tracks them by PID file).

## The binary

| | |
|---|---|
| Source | Official release asset: `https://github.com/LizardByte/Sunshine/releases/download/v2026.914.233613/sunshine_2026.914.233613-1+ubuntu24.04_amd64.deb`. (github.com redirects the repo to `SunshineStream/Sunshine`; the same URL works.) |
| SHA-256 | `c38e9c705f650f8705f61702717e99bec34044c5028fcb8f23a08fe041292c21` (11,001,782 bytes). The script pins this hash and refuses a mismatch. |
| Version check | `sunshine --version` logs `Sunshine version: 2026.914.233613 commit: 63d35f702ee9e362e43263742981836ec0710384` |
| Cache | `${SUNSHINE_CACHE_DIR:-~/.cache/desk-remote/sunshine}`; CI caches `.cache/sunshine` with `actions/cache`. |
| Also available | `Sunshine_2026.914.233613_x86_64.AppImage`, SHA-256 `6f80297a853bcf8cda114ff131b5c0a8c9a4d96a2a9c3dee1f04c39c54206846` (not used). |

The `.deb` needs Ubuntu 24.04 (`libc6 >= 2.38`, `t64` library names). That is why CI pins
`runs-on: ubuntu-24.04` and not `ubuntu-latest`. Its dependencies, which apt installs from the
`.deb`, are: libcap2, libcurl4t64, libdrm2, libgbm1, libevdev2, libnuma1, libopus0, libpulse0,
libpipewire-0.3-0t64, libva2, libva-drm2, libvulkan1, libwayland-client0, libx11-6, libxtst6,
libminiupnpc17, libssl3t64, libglib2.0-0t64, Qt6 core/gui/widgets/svg and miniupnpc.
FFmpeg (with libx264 and libx265) is linked statically. The script also installs
`xvfb xterm x11-utils pulseaudio pulseaudio-utils curl ca-certificates openssl`.
`pair_smoke.py` needs `python3-cryptography`. The `.deb`'s postinst tries
`modprobe uhid`, `setcap` and `udevadm`. In a container those fail harmlessly.

No build from source is needed.

## What `start` sets up

All state is under `${SUNSHINE_STATE_DIR:-${TMPDIR:-/tmp}/desk-remote-sunshine}`:

```
config/sunshine.conf          generated each start (see below)
config/apps.json              one app: "Desktop"
config/sunshine_state.json    web UI credentials + paired clients (persist across restarts; `clean` wipes)
config/credentials/*.pem      Sunshine's server key/cert (generated on first start)
config/test-client/*.pem      throwaway unpaired client cert used to probe HTTPS
logs/sunshine.log             Sunshine log at debug level (+ sunshine.stdout.log, xvfb.log, pulseaudio.log, ...)
run/*.pid, run/xdg-runtime/   PID files, XDG_RUNTIME_DIR, PulseAudio socket
```

- **Display:** `Xvfb :99 -screen 0 1280x720x24` with RANDR. Change it with `SUNSHINE_DISPLAY` and `SUNSHINE_RES`.
  An `xterm` covers the screen and prints a timestamp and frame counter about 60 times a
  second, so captured frames always change.
- **Audio:** a private PulseAudio daemon with a `module-null-sink` (`desk_null`) as the default sink.
- **Web UI credentials:** `sunshine <conf> --creds $SUNSHINE_USER $SUNSHINE_PASS`
  (default `deskremote` / `deskremote-test`).
- **Config:** `port = 47989`, so HTTPS is 47984, the web UI/API is 47990 and RTSP is 48010.
  The video, control and audio stream ports are 47998, 47999 and 48000. The config also sets
  `capture = x11`, `encoder = software` (`sw_preset = ultrafast`, `sw_tune = zerolatency`),
  `min_log_level = debug`, `bind_address = 127.0.0.1` (`SUNSHINE_BIND`), `origin_web_ui_allowed = pc`,
  `upnp`/`system_tray` disabled and `ping_timeout = 10000`. To add or override keys, set
  `SUNSHINE_EXTRA_CONFIG=$'hevc_mode = 2\nav1_mode = 2'`.
- **Readiness:** `start` waits until `http://127.0.0.1:47989/serverinfo` returns 200, then until the HTTPS
  listener on 47984 answers with an XML `<root>`.

## Approving a pairing PIN without a browser

The local web API on port 47990 uses HTTPS (self-signed) and HTTP Basic auth. Requests without an
`Origin` or `Referer` header need no CSRF token. In this Sunshine version, PIN approval targets a
specific pending request:

```sh
curl -sk -u deskremote:deskremote-test https://127.0.0.1:47990/api/pin
# {"pairings":[{"id":"<32 hex>","name":"<devicename>","address":"127.0.0.1"}]}
curl -sk -u deskremote:deskremote-test -H 'Content-Type: application/json' \
     -d '{"pairing_id":"<32 hex>","pin":"1234","name":"my-client"}' https://127.0.0.1:47990/api/pin
# {"status":true}
```

`run-headless.sh approve-pin 1234 [name]` waits up to `SUNSHINE_PIN_WAIT` seconds (default 30)
for a pending request, then approves the newest one. The `POST` returns only when the client
has finished the whole pairing handshake (`status:true`), or fails, or `ping_timeout` passes
(`status:false`). A test should therefore start `approve-pin` in the background *before or while*
its client sends `/pair?phrase=getservercert`, and keep going with the pairing phases.
`pair_smoke.py` shows this end to end. It acts as a minimal pairing client, runs
`approve-pin` from a thread, and checks that HTTPS `/serverinfo` returns `PairStatus=1` for the
new certificate.

The HTTPS port (47984) requires a client certificate in the TLS handshake. Without one the
handshake fails with "certificate required". With an unpaired one the response is
`<root status_code="401" ... "Certificate verification failed."/>`.

## Verified in the dev container (Ubuntu 24.04, root, no GPU, no /dev/dri, /dev/uinput, /dev/uhid)

| Capability | Status |
|---|---|
| Start / serverinfo | Works. Ready about 1 s after `start`. Process stays up. Clean SIGTERM shutdown ("Terminate handler called"). |
| Video encoder | `Found H.264 encoder: libx264 [software]`. The probe captures the Xvfb screen through X11 and encodes it. With the defaults, HEVC and AV1 are not advertised (`ServerCodecModeSupport=262145`: H.264 + H.264 4:4:4). With `hevc_mode = 2`, `Found HEVC encoder: libx265 [software]` appears (and `786689`). AV1 has no software encoder. |
| Pairing approval | Works. `approve-pin` returns `{"status":true}`, and the paired cert gets `PairStatus=1` and `/applist` (`Desktop`). |
| Audio | A PulseAudio null sink runs and `pactl` reaches it. Sunshine opens audio only when a stream is launched, so this is unverified until a client launches a session. |
| Input | Gamepads: `virtualhid-not-available` (no `/dev/uhid` or `/dev/uinput`). Sunshine still starts. Keyboard and mouse are created lazily through libvirtualhid when a session starts, so expect input to be ignored or warned about in this container. CI tries `modprobe uinput uhid` and opens the device permissions. |
| mDNS | `Failed to create client: Daemon not running` (no avahi). Harmless: tests connect by IP. |
| Also logged, harmless | `Failed to drop/gain CAP_SYS_ADMIN` (KMS capture is not used), and libx264 `VBV underflow` during the probe. |
| Not verified here | An actual RTSP/RTP session. That is the Rust client's job. |

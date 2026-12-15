# Desk Remote 安卓控制端

Native Android controller app for Desk Remote. It signs in to the control server, lists your devices, connects by
device code + password, waits for host consent, and walks you through streaming with the **Moonlight** Android app.
It carries its own **direct-only mesh node** (no Tailscale app is needed). It also handles session controls, clipboard
and resumable file send.

```
mobile/android/
├── settings.gradle.kts      # includes :app only when an Android SDK is configured
├── core/                    # pure Kotlin/JVM library: API client, models, transfers, lifecycle, mesh logic (unit-tested)
├── network/                 # Go module bound with gomobile: the embedded direct-only mesh node (deskmesh)
└── app/                     # Jetpack Compose app (minSdk 26, targetSdk 35)
```

## Build

Requirements: JDK 17+ (the build was run with JDK 21). The Gradle wrapper (8.14.3) is included.

```bash
cd mobile/android
./gradlew :core:test                 # works without the Android SDK
```

For the app, install the Android SDK (Android Studio, platform 35), then either open `mobile/android` in Android
Studio or create `local.properties` with `sdk.dir=/path/to/Android/sdk` and run:

```bash
../../scripts/build-android-network.sh   # network/build/deskmesh.aar (needs Go 1.27.4, the SDK and the NDK)
./gradlew :app:assembleDebug             # app/build/outputs/apk/debug/app-debug.apk
```

### The embedded mesh node (`network/`)

`scripts/build-android-network.sh` builds `mobile/android/network/build/deskmesh.aar` (gitignored):

1. It reads the tailscale version (**v1.106.4**) from `scripts/build-desktop-network.sh` and checks that
   `network/go.mod` requires the same version.
2. It copies that source out of the Go module cache and applies the desktop **direct-only patch**. The patch is not
   duplicated: the script runs the magicsock/ipnlocal part of the Python patch inside `build-desktop-network.sh`
   (the part that removes DERP, peer relays and relayed sends), with assertions that fail the build if either file
   drifts. A change to the desktop patch therefore changes the Android node too.
3. It vets, tests and builds the binding for `linux/amd64` and `android/arm64` (no Android toolchain needed), then
   runs `gomobile bind` for `android/arm64,android/amd64,android/arm` (arm64-v8a, x86_64, armeabi-v7a; override with
   `DESK_ANDROID_TARGETS`), API 26, tag `ts_omit_logtail` (no log upload to Tailscale), 16 KB page alignment, and
   version stamp `1.106.4-deskremote-direct-only`. It checks that every ABI is in the AAR and carries the stamp.
4. It writes the AAR, its SHA-256 and the tailscale and Go licences (`notices/`, packaged as app assets).

`build-android-network.sh check` runs steps 1–3 without `gomobile bind`; it needs only Go. gomobile and gobind are
`tool` dependencies of `network/go.mod`, so their version is pinned by `go.sum` (golang.org/x/mobile as in the
Tailscale Android app at the same version). Set `ANDROID_HOME` and `ANDROID_NDK_HOME` (CI uses NDK 27.2.12479018).
`DESK_NETWORK_CA` (a PEM file) embeds a private control-server CA, as for the desktop daemon.

The app compiles with or without the AAR. Without it, `src/nomesh` provides a stub and the app shows
"此安装包未包含组网组件"; `-PrequireMesh=true` (used by CI) makes a missing AAR a build error.

`settings.gradle.kts` adds `:app` only when `local.properties` `sdk.dir`, `ANDROID_HOME` or `ANDROID_SDK_ROOT`
points at an existing directory. To force it, pass `-PwithApp=true`. Plugin repositories are Maven Central, then
Google Maven, then the Gradle Plugin Portal. The Kotlin plugins come from Maven Central and the Android Gradle Plugin
(8.7.3) comes from Google Maven.

## What is verified and what is not

| Part | Status |
| --- | --- |
| `:core` (API client, models, direct peer-to-peer file transfer (no server relay), controller event stream, session lifecycle, hysteresis, stream profile selection, mesh enrollment and path logic) | **Verified**: `./gradlew :core:test` runs 85 JUnit 5 tests, all green. The tests use OkHttp MockWebServer to simulate the server and the host's peer-to-peer file endpoint. |
| `network/` (Go binding on the patched tailscale source) | **Verified without an Android toolchain**: `build-android-network.sh check` applies the patch, vets, unit-tests and builds for linux/amd64 and android/arm64. `gomobile bind` itself (needs the NDK) runs only in CI. |
| `:app` (Compose UI, EncryptedSharedPreferences with a Keystore-failure fallback, SAF picker, foreground session service, VPN service for the mesh node, Moonlight hand-off) | **Not compiled or run** in a full Android build (CI builds it). The build environment could not reach `dl.google.com`, which hosts both the Android SDK and the Android Gradle Plugin. The code is written against the AGP 8.7 / Compose BOM 2024.12 / security-crypto 1.1.0-alpha06 APIs, but it has never been built. Expect small compile fixes on the first Android Studio build. |
| End-to-end against a real server, headscale and Moonlight | Not tested. |

The core tests cover:

- **Upload**: 8 MiB chunks (capped by the server's `chunkLimit`) with `X-Desk-Offset`.
  - An interrupted chunk resumes from the offset the server kept, found by querying `GET .../uploads/:id`.
  - 409 `UPLOAD_OFFSET_MISMATCH` continues from the returned `offset` with no backoff.
  - 502/503/429 back off exponentially; the client gives up after `maxAttempts` attempts without progress.
  - An upload resumes from a saved checkpoint after an app restart, without re-creating it.
  - 409 with an unchanged `offset` (an earlier request still holds the writer claim) backs off instead of failing.
  - If the response to the last chunk is lost, or the app died after the server finished, the upload is resolved
    from `GET .../files` (the upload id becomes the file id) instead of failing or uploading again.
  - Non-transient errors such as 413 `FILE_TOO_LARGE` fail at once. Cancellation stops the upload; an interrupted
    thread is never retried.
- **Download**: writes to `.part` and resumes with `Range` (206 / `Content-Range`).
  - A dropped connection mid-body is resumed.
  - An existing `.part` is continued. If it is already complete (416), it is verified and kept.
  - If the server ignores `Range` (200), the download restarts from zero.
  - The file is checked against `X-Desk-SHA256`. On a mismatch, the `.part` is deleted and an error is raised.
- **Session lifecycle**:
  - While waiting for consent: polls `pending`, rides out transient errors, and stops on rejection or consent timeout.
  - Renews every 15 s, retries quickly on transport errors, and reports host disconnects with the exact reason.
  - Declares the lease lost after 45 s without a successful renewal, counting time spent inside hanging calls;
    renew and poll calls are bounded by a 12 s whole-call timeout.
- **Hysteresis**: a path change needs two identical probe results in a row. Includes the latency dead band and the
  `StreamAdvisor` decision about when to report.
- **Stream profiles**: picks the ladder for the measured path and caps it by the phone's limits.
  - If the phone cannot decode HEVC or AV1, it falls back to H.264 at a higher bitrate.
  - Covers stepping down one rung and the display label.
- **JSON decoding** for sessions (pending, active, no network), devices, capabilities, controls, stream reports,
  upload status, error bodies (`offset`, `organizations`), network tickets and login.
- **Account sign-in**: the cookie is kept and the CSRF token is sent to `/v1/me/mobile-controller`. Also covers the
  bearer header, route shapes, a base-path prefix, the rule that only HTTPS server URLs are accepted, ids that would
  change the route being refused, and 6–64 character connection passwords (Windows hosts generate 8).

## How it authenticates

The server authenticates people only with the `desk_session` cookie, plus the `x-desk-csrf` header on
state-changing requests. There is no user bearer token. The app therefore:

1. Calls `POST /v1/auth/direct/login` with an account and a password or SMS code, using an in-memory cookie jar.
   - It handles `TOTP_REQUIRED` (asks for the 2FA code) and `MULTIPLE_ORGANIZATIONS` (organization picker).
   - It sends an SMS code via `/v1/auth/sms/send` when `/v1/auth/options` reports `smsEnabled`.
2. Calls `POST /v1/me/mobile-controller` with the cookie and CSRF token. This returns the person's personal controller
   key, named "移动端 Web 控制端".
3. Logs the cookie session out and stores only the **server URL + controller key** in EncryptedSharedPreferences.
   Every later call uses `Authorization: Bearer <key>`.

Note: `/v1/me/mobile-controller` **rotates** the key. Signing in on a second phone, or in the web mobile controller,
invalidates the first one. The app returns to the login screen on `CONTROLLER_UNAUTHORIZED`.

## Using the app

1. **Server and login**: enter the server address, for example `desk.example.com`.
   - HTTPS only. `http://` is accepted only for `localhost`, `127.0.0.1` and `10.0.2.2` (emulator): `ServerUrl`
     accepts them, and only **debug** builds allow that cleartext (`src/debug/res/xml/network_security_config.xml`).
2. **Secure connection (安全连接)**: there is nothing to copy or paste. After sign-in the app starts its own mesh node:
   - The only step is **开启安全连接**, shown once: Android asks for VPN consent (`VpnService.prepare`). If consent is
     already given, or after it is, the rest is automatic.
   - The node fetches the login server and a one-time key from `POST /v1/network/controller`, logs in, waits until it
     is running and shows its mesh address on the 安全连接 screen (from the device list).
   - Node state lives in app-private storage (`files/mesh`, excluded from backup). The node resumes without a new key.
   - `NETWORK_NODE_EXISTS` (this controller already has a node, for example from the old Tailscale-app flow or a lost
     state directory) is shown as such. Reinstalling the app creates a new controller, so it enrolls a new node.
   - Sessions answered with `NETWORK_NOT_READY` bring the node up and retry once.
3. **Connect**: tap a device in the list, or enter a device code (9 digits) and the host's connection password
   (6–64 characters) or one-time assistance password. Only its SHA-256 is sent. If the host requires consent, the
   app polls until the host user allows the connection (cancellable from the waiting screen).
4. **Session screen** (three steps):
   - Add the host's mesh IP in Moonlight (`com.limelight`); the IP has a copy button.
   - Enter the 4-digit PIN that Moonlight shows. The app sends it with `PUT /v1/sessions/:id/pairing-pin`.
   - Confirm pairing, which sends `POST .../pairing-complete`, then launch Moonlight. Before launching, the app pings
     the host through its node and launches only on a confirmed **direct** path. A relayed path is reported to the
     server and the session ends; an unconfirmed path shows a message and does not launch.
   - The app shows the recommended Moonlight settings (resolution, FPS, codec, bitrate). Moonlight Android has no
     intent API for stream settings, so you set them by hand.
   - Session controls: 隐私屏 / 屏蔽对方键鼠 / 断开后锁屏 / 立即锁屏. Controls the organization disallows are disabled
     (`capabilities.privacyScreen` / `remoteLock`), but turning a control off is always allowed.
   - Clipboard send, file send (SAF picker, resumable, with progress) and 结束会话.

## The VPN and its route scope

The node needs a VPN interface (`MeshVpnService`, `BIND_VPN_SERVICE`, foreground type `systemExempted`, as in the
Tailscale app). It routes only the mesh ranges `100.64.0.0/10` and `fd7a:115c:a1e0::/48`: no default route and no DNS,
so other traffic is never captured. The VPN is limited to **this app and Moonlight (`com.limelight`)** with
`addAllowedApplication`. Only those two need the mesh, and this keeps other apps' traffic and other mesh peers away
from the rest of the phone. When Moonlight is installed later, the VPN is reconfigured. Moonlight forks with another
package name are not included.

Users will notice:

- No Tailscale app. A node enrolled through the old Tailscale-app flow still occupies this controller's slot
  (`NETWORK_NODE_EXISTS`) until it is removed on the server.
- Android shows the VPN key icon and a "安全连接" notification while the node runs. Android allows one VPN at a time,
  so starting the node displaces another VPN app (and the other way round, which stops the node).
- The node stops when the app goes to the background without a session, and on sign-out.

## Third-party code

`network/deskmesh/multitun.go` is copied from tailscale-android (`libtailscale/multitun.go`, BSD-3-Clause). The AAR
contains tailscale (BSD-3-Clause) and the Go runtime (BSD-3-Clause); their licences are packaged under `notices/`.

## Known limitations and follow-ups

- **Renewal runs in the ViewModel, kept alive by `SessionService`.** While a session exists a `connectedDevice`
  foreground service (ongoing notification, `POST_NOTIFICATIONS` asked on Android 13+) keeps the process from being
  cached and frozen behind Moonlight, so renewals continue. Before switching to Moonlight and in `onStop` the app also
  asks the server to hold the lease for 10 minutes (`holdSeconds: 600`), which covers a process kill. If Android
  refuses to start the service, only the 10-minute hold applies.
- **Uploads also run in the foreground coroutine.** A checkpoint (upload id + content URI) is persisted, so picking
  the same file again in the same session resumes it. WorkManager would make uploads survive process death on their
  own.
- **Path checks use the embedded node.** The app reports `direct` or `relay` from a disco ping through its own node
  (the same rules as the desktop clients' `tailscale ping` parser). With the direct-only patch a relay should never
  appear; if it does, it is reported and the session ends. Builds without the AAR fall back to the TCP connect check.
- **Two notifications during a session**: the session service and the mesh VPN service each show one.
- **No client version header.** `X-Desk-Client-Version` is not sent by default, because `/v1/client/version` has no
  Android platform yet and a desktop minimum version would wrongly return 426.

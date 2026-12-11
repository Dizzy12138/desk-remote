# Desk Remote 安卓控制端

Native Android controller app for Desk Remote. It signs in to the control server, lists your devices, connects by
device code + password, waits for host consent, and walks you through streaming with the **Tailscale** and
**Moonlight** Android apps. It also handles session controls, clipboard and resumable file send.

```
mobile/android/
├── settings.gradle.kts      # includes :app only when an Android SDK is configured
├── core/                    # pure Kotlin/JVM library: API client, models, transfers, lifecycle (unit-tested)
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
./gradlew :app:assembleDebug         # app/build/outputs/apk/debug/app-debug.apk
```

`settings.gradle.kts` adds `:app` only when `local.properties` `sdk.dir`, `ANDROID_HOME` or `ANDROID_SDK_ROOT`
points at an existing directory. To force it, pass `-PwithApp=true`. Plugin repositories are Maven Central, then
Google Maven, then the Gradle Plugin Portal. The Kotlin plugins come from Maven Central and the Android Gradle Plugin
(8.7.3) comes from Google Maven.

## What is verified and what is not

| Part | Status |
| --- | --- |
| `:core` (API client, models, resumable upload/download, peer-to-peer files with relay fallback, controller event stream, session lifecycle, hysteresis, stream profile selection) | **Verified**: `./gradlew :core:test` runs 79 JUnit 5 tests, all green. The tests use OkHttp MockWebServer to simulate the server and the host's peer-to-peer file endpoint. |
| `:app` (Compose UI, EncryptedSharedPreferences with a Keystore-failure fallback, SAF picker, foreground session service, Tailscale/Moonlight hand-off) | **Not compiled or run.** The build environment could not reach `dl.google.com`, which hosts both the Android SDK and the Android Gradle Plugin. The code is written against the AGP 8.7 / Compose BOM 2024.12 / security-crypto 1.1.0-alpha06 APIs, but it has never been built. Expect small compile fixes on the first Android Studio build. |
| End-to-end against a real server, Tailscale and Moonlight | Not tested. |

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
  - If the phone cannot decode HEVC or AV1, it falls back to H.264 at a higher bitrate, while keeping the relay cap.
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
2. **Mesh (组网设置)**: the app gets a one-time key from `POST /v1/network/controller` and shows the login server and
   the key, each with a copy button. "打开 Tailscale" launches `com.tailscale.ipn`, or opens its store page if it is
   not installed. In Tailscale:
   - Choose **Use an alternate server** and paste the login server.
   - Choose **Use an auth key** and paste the key.

   `NETWORK_NODE_EXISTS` means this controller already has a node. Sessions answered with `NETWORK_NOT_READY` send
   you back to this screen.
3. **Connect**: tap a device in the list, or enter a device code (9 digits) and the host's connection password
   (6–64 characters) or one-time assistance password. Only its SHA-256 is sent. If the host requires consent, the
   app polls until the host user allows the connection (cancellable from the waiting screen).
4. **Session screen**:
   - Add the host's mesh IP in Moonlight (`com.limelight`); the IP has a copy button.
   - Enter the 4-digit PIN that Moonlight shows. The app sends it with `PUT /v1/sessions/:id/pairing-pin`.
   - Confirm pairing, which sends `POST .../pairing-complete`, then launch Moonlight.
   - The app shows the recommended Moonlight settings (resolution, FPS, codec, bitrate). Moonlight Android has no
     intent API for stream settings, so you set them by hand.
   - Session controls: 隐私屏 / 屏蔽对方键鼠 / 断开后锁屏 / 立即锁屏. Controls the organization disallows are disabled
     (`capabilities.privacyScreen` / `remoteLock`), but turning a control off is always allowed.
   - Clipboard send, file send (SAF picker, resumable, with progress) and 结束会话.

## Known limitations and follow-ups

- **Renewal runs in the ViewModel, kept alive by `SessionService`.** While a session exists a `connectedDevice`
  foreground service (ongoing notification, `POST_NOTIFICATIONS` asked on Android 13+) keeps the process from being
  cached and frozen behind Moonlight, so renewals continue. Before switching to Moonlight and in `onStop` the app also
  asks the server to hold the lease for 10 minutes (`holdSeconds: 600`), which covers a process kill. If Android
  refuses to start the service, only the 10-minute hold applies.
- **Uploads also run in the foreground coroutine.** A checkpoint (upload id + content URI) is persisted, so picking
  the same file again in the same session resumes it. WorkManager would make uploads survive process death on their
  own.
- **Path detection is a heuristic.** Android apps cannot run `tailscale ping`, so `LatencyPathEstimator` guesses the
  path from the TCP connect latency to Sunshine port 47989: ≥ 80 ms means relay, ≤ 50 ms means direct, with a dead
  band in between. The result is debounced (two identical probes) before it is reported to `POST /v1/sessions/:id/stream`.
- **No download UI.** `ResumableDownloader` exists in `:core` and is tested, but the app does not show it yet.
- **No client version header.** `X-Desk-Client-Version` is not sent by default, because `/v1/client/version` has no
  Android platform yet and a desktop minimum version would wrongly return 426.

# 07: Session lifecycle, errors and version notes

This file ties the other parts together: the order of events, the deadlines, what ends a session, how several
clients interact, the error codes in one place, and the version strings and feature switches a client must use.
`ping_timeout` below is the host setting of that name, **default 10 s**. Operators can change it, so a client should
not cut its own deadlines finer than about half the default.

## 1. Timing rules

| # | Deadline | Starts | Ends | On expiry |
|---|---|---|---|---|
| T1 | Pairing: whole PIN exchange | `getservercert` received | PIN entered on the host | Pairing session expires after **5 min**; the long-poll answers `408` ([01 §3.3](01-pairing-http.md)) |
| T2 | Pairing: phases 2–4 | PIN entered | `clientpairingsecret` answered | Must finish within **`ping_timeout`** of PIN entry ([01 §3.8](01-pairing-http.md)) |
| T3 | **Pending launch** | successful `/launch` or `/resume` | control stream connects (T5) | After **`ping_timeout`** the pending launch is discarded. Later RTSP connections are closed without a response. Call `/resume` again |
| T4 | **Video and audio first ping** | RTSP `ANNOUNCE` answered `200` (the session starts) | first valid ping on each port ([03 §V-2](03-video.md), [04 §A-2](04-audio.md)) | If either stream gets no ping within **`ping_timeout`**, the **whole session stops** |
| T5 | **Control connect** | `ANNOUNCE` answered `200` | ENet connect accepted on `P+10` | Session stops after **`ping_timeout`** ([05 §C-5](05-control.md)) |
| T6 | **Control idle** | each ENet receive/connect/disconnect event from the client | next such event | Session stops after **`ping_timeout`** without one. Send `0x0200` every 100–500 ms ([05 §C-5](05-control.md)) |
| T7 | Host control loop period | — | — | Host-originated control messages (feedback, HDR, termination) can lag up to **150 ms** |
| T8 | Key auto-repeat | key down | key up | Host repeats after 500 ms, then every ≈40 ms ([06 §5.2](06-input.md)) |

Practical consequences:

- Run the whole of RTSP (OPTIONS → … → PLAY) and the control connect **in one go right after `/launch`**. The total
  budget is `ping_timeout` (T3), and the RTSP server keeps the launch only until the control connect.
- Start sending video and audio pings **as soon as the SETUP responses are in**, before or right after ANNOUNCE, and
  keep sending them (once per 0.5–1 s is plenty) until video and audio arrive. They are UDP and can be lost.
- Connect ENet right after `PLAY`.

## 2. Session states

```mermaid
stateDiagram-v2
    [*] --> Paired: PIN pairing (01 §3)
    Paired --> PendingLaunch: /launch or /resume = 200
    PendingLaunch --> Paired: T3 expires (no RTSP or no control connect)
    PendingLaunch --> Starting: RTSP ANNOUNCE = 200
    Starting --> Streaming: video+audio pings (T4) and ENet connect (T5)
    Starting --> Stopped: T4 or T5 expires
    Streaming --> Stopped: control idle (T6), ENet disconnect, decrypt failure, /cancel, app exit, client disabled
    Stopped --> PendingLaunch: /resume (app still running)
    Stopped --> Paired: app no longer running
```

"Stopped" is per **stream session** (one client connection). The **app** on the host has its own life (§3).

## 3. What ends what

| Event | Stream sessions | Running app | Host display config | Virtual input devices | What the client sees |
|---|---|---|---|---|---|
| Client quits gracefully (ENet disconnect) | that session stops | **keeps running** | reverted only if it was the last session and the operator enabled revert-on-disconnect | kept for resume ([06 §10](06-input.md)) | — |
| Control idle timeout (T6), ping timeout (T4/T5) | that session stops | keeps running | as above | kept | ENet disconnect (data `0`) if connected; video and audio simply stop |
| Control decrypt failure or invalid envelope ([05 §C-3](05-control.md)) | that session stops | keeps running | as above | kept | ENet disconnect |
| `/cancel` from **any** paired client | **all** sessions of all clients stop | **terminated** | reverted | destroyed | ENet disconnect, no termination message |
| App exits on its own | all sessions stop | — | reverted when the last session ends | destroyed | **Termination `0x0109` with `0x80030023`** ([05 §C-4.8](05-control.md)), then ENet disconnect |
| Host shutting down | all | (app is terminated) | reverted | destroyed | Termination `0x80030023` if the control loop gets to send it |
| Operator disables the client in the web UI | that client's sessions stop | terminated if no session remains | reverted | that client's destroyed | ENet disconnect; later HTTPS requests fail ([01 §1.2](01-pairing-http.md)) |
| Operator unpairs a client | sessions **continue**; future HTTPS requests fail | terminated only when the last client is unpaired | — | — | Next request: `401` |
| Last session ends with no app running | — | — | reverted | destroyed | — |

Notes:

- **App exit detection.** An app is "running" while its first process (or, if the operator configured it, any process
  in its group) is alive. An app with no command (e.g. a desktop entry) counts as running until `/cancel`. An app that
  exits with code 0 within 5 s of launch can be configured to count as "detached" and stays "running".
- **Termination reason.** Only `0x80030023` (graceful) is ever sent. Treat it as "the app ended, show the app list".
  Treat an ENet disconnect without a termination message as "the stream was lost". Offer *Resume* when `serverinfo`
  still shows `currentgame ≠ 0`.
- **Host hang guard.** If a stopping session does not wind down within **10 s**, the host process aborts on purpose
  (it is expected to be restarted by its service manager). A client that loses the host completely shortly after a
  disconnect should retry discovery and `serverinfo` for up to about a minute.

## 4. Several clients

- **One app at a time.** `/launch` while an app runs → `400 "An app is already running on this host"`. Other clients
  (and the same client after a disconnect) join with **`/resume`**, which needs no `appid`.
- **Several simultaneous streams** are allowed. Each `/resume` that succeeds creates its own stream session with its
  own `rikey`, its own ports-of-origin and its own ENet peer (the host accepts up to 128 ENet peers). All of them see
  the same host display and send input to the same host.
- **Display configuration** (`mode`, `sops`, `hdrMode`) is applied **only when no stream session is active**. A
  client that joins a running stream gets the existing display mode. Its ANNOUNCE resolution and frame rate still
  apply to its own encoded stream.
- `localAudioPlayMode` on `/resume` is honoured only when no other session is active.
- **One pending launch at a time** (for all clients together): see [01 §6.6](01-pairing-http.md). A second
  `/launch`/`/resume` during another client's pending window is answered `200` but ignored. The second client's
  RTSP then fails (`400` on encrypted RTSP). **Retry `/resume` after 1–2 s, up to `ping_timeout` + a margin.**
- **Session binding** of the UDP and ENet flows to the right client uses the ping payload and connect token when the
  client sets the "session id v1" feature bit (§6.3). Without it, two clients behind one NAT address can be confused.
- `/cancel` affects everybody. A client UI should label it "Quit app for all users".

## 5. Error and status codes

### 5.1 nvhttp (`root status_code`, HTTP status line is always 200)

| Code | Request | Meaning | Client action |
|---|---|---|---|
| `200` | any | success | — |
| `400` | `/pair` | wrong phase order, bad parameter, "Salt too short", pairing cancelled by the operator | restart pairing |
| `401` | HTTPS any | client certificate not paired or disabled | show "not paired", offer pairing |
| `403` | `/launch`, `/resume` | host policy requires encryption and `corever < 1` | always send `corever=1` |
| `404` | `/launch` | unknown `appid` | refresh `applist` |
| `408` | `/pair getservercert` | PIN not entered within 5 min | restart pairing |
| `409` | `/pair getservercert` | a pairing session with the same `uniqueid` already pending | wait or use another `uniqueid` |
| `400` | `/launch` | missing parameter, or an app is already running | use `/resume` |
| `400` | `/resume` | missing `rikey`/`rikeyid` | fix the request |
| `503` | `/pair` | more than 32 pairing sessions pending | retry later |
| `503` | `/launch`, `/resume` | encoder probe failed (no display) | show the message, retry |
| `503` | `/resume` | no app running | refresh `serverinfo`, use `/launch` |
| `-1` | `/launch` | app preparation command failed | show the message |

`paired=0` with `status_code=200` in `clientpairingsecret` means the PIN was wrong ([01 §3.6](01-pairing-http.md)).

### 5.2 RTSP

| Status | Meaning |
|---|---|
| `200 OK` | success |
| `400 BAD REQUEST` | ANNOUNCE missing a required attribute, codec disabled, message too large, decryption failed ([02 §5.4](02-rtsp.md)) |
| `403 Forbidden` | host encryption policy is mandatory and the client did not enable video and audio encryption |
| `404 NOT FOUND` | unknown method |
| `500 Internal Server Error` | session could not be started |
| connection closed without a response | no pending launch (T3), or an unparseable or oversized request |

### 5.3 Control stream

| Event | Meaning |
|---|---|
| Termination `0x0109` `0x80030023` | App exited or host shutting down (graceful) |
| ENet disconnect, no termination | Session stopped: timeout, `/cancel`, decrypt failure, client disabled |
| ENet connect refused / immediate disconnect | No session matches this peer (wrong connect token, wrong address in legacy mode, or the session already stopped) |

## 6. Version notes and feature gating

### 6.1 Versions the host reports

| Field | Value | Use |
|---|---|---|
| `serverinfo` `appversion` | `7.1.431.-1` | GameStream protocol generation 7. The negative last component identifies a Sunshine host. A client may use it only to recognise Sunshine |
| `serverinfo` `GfeVersion` | `3.23.0.74` | Informational |

The host **does not read any client version**: there is no client version header or parameter that changes its
behaviour. Every optional behaviour is selected by the explicit switches below. A client must therefore never assume a
feature from the host's version strings. It must use the flags the host advertises (`ServerCodecModeSupport`, the
DESCRIBE attributes).

### 6.2 Switches the client sets

| Where | Switch | Value Desk Stream sends | Effect | Spec |
|---|---|---|---|---|
| `/launch`, `/resume` | `corever` | **`1`** | Encrypted RTSP (`rtspenc://`). Required where the host policy is mandatory | [01 §6.3](01-pairing-http.md), [02 §2](02-rtsp.md) |
| ANNOUNCE | `x-nv-general.useReliableUdp` | **`13`** | Encrypted control stream (the only mode this spec supports) | [05 §C-2](05-control.md) |
| ANNOUNCE | `x-ss-general.encryptionEnabled` | **all bits the host offered** in DESCRIBE `encryptionSupported` (at least everything in `encryptionRequested`) | Encrypts video and/or audio; control-v2 bit must be set | [02 §4.2](02-rtsp.md) |
| ANNOUNCE | `x-ml-general.featureFlags` | **session id v1 bit** (interim: `4294967295`) | Ping-payload and connect-token session binding | [02 §6](02-rtsp.md), U-3 |
| ANNOUNCE | `x-nv-general.featureFlags` | omit, or a value without bit `0x20` | Legacy audio-encryption switch; not needed when `encryptionEnabled` is used | [02 §5.2](02-rtsp.md) |
| ANNOUNCE | `x-nv-vqos[0].bitStreamFormat` and the codec markers | per user choice, only codecs advertised | Codec selection | [02 §5](02-rtsp.md), [03 §V-7](03-video.md) |
| Control | reference-frame invalidation | no ANNOUNCE switch: send `0x0301` only when DESCRIBE advertises `refPicInvalidation`, otherwise `0x0302` | Recovers from loss without a full IDR | [02 §4](02-rtsp.md), [03 §V-8](03-video.md) |
| RTSP | `Host` header of ANNOUNCE | the address used to reach the host (not `0.0.0.0`) | Selects stereo audio quality | [02 §5.3](02-rtsp.md) |

### 6.3 Switches the host advertises

| Where | Switch | Meaning for the client |
|---|---|---|
| `serverinfo` `ServerCodecModeSupport` | codec bits (U-1) | Which codecs and profiles may be requested |
| `serverinfo` `MaxLumaPixelsHEVC` | non-zero | HEVC available |
| DESCRIBE `sprop-parameter-sets=AAAAAU` | present | HEVC available |
| DESCRIBE `a=rtpmap:98 AV1/90000` | present | AV1 available |
| DESCRIBE `x-ss-general.featureFlags` | `0x01`, `0x02` | Pen/touch, controller touch/motion input accepted ([06 §1.5](06-input.md)) |
| DESCRIBE `x-ss-general.encryptionSupported` / `…Requested` | bit mask | Encryption the host offers / demands ([02 §4.2](02-rtsp.md)) |
| DESCRIBE `x-nv-video[0].refPicInvalidation` | present | RFI supported |
| DESCRIBE surround-params lines | present | Audio layouts the host can encode ([04 §A-3.2](04-audio.md)) |

### 6.4 Legacy paths that exist on this host but that Desk Stream must not use

- Plain `rtsp://` (`corever=0`) and any control protocol other than 13.
- The legacy wrapped input message ([05 §C-6](05-control.md)).
- The 4-byte literal ping `PING` and address-only session binding (bit clear in `x-ml-general.featureFlags`).
- `x-nv-general.featureFlags` bit `0x20` to switch on audio encryption.
- `pairchallenge` over plain HTTP (it reports success without proving anything, [01 §3.7](01-pairing-http.md)).

## Provenance

See [provenance.md](provenance.md) §07.

# 05: Control stream

## [C-1] Transport: ENet

- **ENet** reliable-UDP protocol on the control port (`SETUP streamid=control` → `server_port`, default `P+10` =
  47999). The host side is an ENet host with up to 128 peers, the default channel limit, no bandwidth limits, and
  opportunistic DSCP marking on its socket.
- **Connecting:** the client creates an ENet client host and connects to `host:controlPort` with **connect data =
  the u32 from `X-SS-Connect-Data`** (the 32-bit "data" value carried in the ENet connect command). Use a channel
  count of at least 1. The host sends everything on **channel 0** with the **reliable** flag and accepts client
  messages on any channel. Recommendation: send everything reliable on channel 0.
- The host decides which session a new peer belongs to when the peer's first event arrives
  ([02 §6](02-rtsp.md)): by connect data if the client set the "session id v1" flag, otherwise by source IP address.
  A peer that matches no session is disconnected at once (`enet_peer_disconnect_now` semantics: the client sees an
  immediate disconnect).
- **The first control connection ends the pending RTSP launch.** Complete RTSP first.
- `UNRESOLVED U-12`: Sunshine links a **fork** of ENet that ships inside the moonlight-common-c tree. Its API adds
  IPv6 address-family selection, a QoS socket option and per-peer local addresses. These are local API additions;
  whether the wire format differs from upstream ENet 1.3.x is not known. **Test:** connect with stock upstream ENet
  (MIT licence, legal item L-2) over IPv4 and over IPv6, exchange encrypted pings for 10 minutes, and disconnect
  cleanly. Upstream ENet 1.3.x has no IPv6 socket support. IPv6 hosts will need an IPv6-capable ENet build or an
  independent implementation of the ENet protocol.

## [C-2] Required protocol mode

This spec covers only the **encrypted control protocol**: ANNOUNCE `x-nv-general.useReliableUdp:13` together with
`ENC_CONTROL_V2` in `x-ss-general.encryptionEnabled`. In this mode:
- every message in both directions is wrapped in the encrypted envelope [C-3];
- the host **silently drops any client message that is not wrapped**.

The older plaintext control format and the 16-byte-nonce variant ("protocol 13 without CONTROL_V2", whose nonce is
only the low byte of the sequence number, so it repeats after 256 messages) must not be used. They are not
specified.

## [C-3] Encrypted envelope

ENet packet payload, both directions:

| Offset | Size | Endian | Field | Value |
|---|---|---|---|---|
| 0 | 2 | LE | `type` | `0x0001` (encrypted) |
| 2 | 2 | LE | `length` | `4 + 16 + n`: covers `seq`, `tag` and the ciphertext |
| 4 | 4 | LE | `seq` | Sender's message sequence number |
| 8 | 16 | — | `tag` | AES-GCM tag |
| 24 | n | — | ciphertext | Encryption of the inner message [C-3.1] |

ENet payload length = `4 + length` = `24 + n`.

- **Cipher:** AES-128-GCM, key = `rikey`, no AAD, 16-byte tag, ciphertext length = plaintext length.
- **Nonce (12 bytes):**

  | Byte | Value |
  |---|---|
  | 0..3 | `seq`, little-endian (identical to bytes 4..7 of the envelope) |
  | 4..9 | `00` |
  | 10 | `'C'` (0x43) for client→host, `'H'` (0x48) for host→client |
  | 11 | `'C'` (0x43), meaning "control" |

- **Host→client `seq`:** starts at **0** for the session and is incremented for every message the host sends.
- **Client→host `seq`:** the host uses whatever value is sent and does not check order or replay. The client **must**
  use a new value for every message (start at 0 and increment). Never reuse one under the same `rikey`.
- **Host error behaviour (important):**
  - `length < 24` (empty inner message) → message ignored ("runt").
  - **Tag verification failure → the host stops the whole session.**
  - Inner type `0x0001` (nested envelope) → the host stops the session.

### C-3.1 Inner message

| Offset | Size | Endian | Field |
|---|---|---|---|
| 0 | 2 | LE | `innerType` (message id, [C-4]) |
| 2 | 2 | LE | `innerLength`: payload length. Set it correctly. The host ignores it on receipt and uses all remaining bytes |
| 4 | m | — | payload |

## [C-4] Message catalogue

### C-4.1 Client → host

| Id | Name | Payload | Host action |
|---|---|---|---|
| `0x0305` | Start A | any (send 0 bytes) | Logged only. Optional |
| `0x0307` | Start B | any (send 0 bytes) | Logged only. Optional |
| `0x0200` | Periodic ping | any (send 0 bytes) | **Keep-alive** [C-5]. Otherwise ignored |
| `0x0201` | Loss statistics | ≥ 16 bytes, see C-4.5 | Logged only |
| `0x0204` | Frame statistics | — | No handler. Do not send |
| `0x0301` | Invalidate reference frames | 16 bytes, see C-4.3 | Triggers RFI or IDR ([03 §V-8](03-video.md)) |
| `0x0302` | Request IDR frame | any (send 0 bytes) | Next frame is an IDR |
| `0x0206` | Input | one input packet ([06](06-input.md)) | Validated, queued and injected |

Unknown ids are logged and ignored. **Every message counts as keep-alive.**

### C-4.2 Host → client

| Id | Name | Payload size (`innerLength`) |
|---|---|---|
| `0x010b` | Rumble | 10 |
| `0x5500` | Trigger rumble | 6 |
| `0x5501` | Set motion-event rate | 5 |
| `0x5502` | Set RGB LED | 5 |
| `0x5503` | Set adaptive triggers | 25 |
| `0x5504` | Set player-indicator LEDs | 4 |
| `0x010e` | HDR mode | 1 + metadata size (U-10) |
| `0x0109` | Termination | 4 |

All controller ids below are the **client-relative controller number** (the index the client used in its controller
packets, 0–15).

### C-4.3 `0x0301` Invalidate reference frames (client → host)

| Offset | Size | Endian | Field |
|---|---|---|---|
| 0 | 8 | LE (i64) | `firstFrame`: first `frameIndex` to invalidate |
| 8 | 8 | LE (i64) | `lastFrame`: last `frameIndex` to invalidate |

The host reads 16 bytes without checking the length. **Always send exactly 16.**

### C-4.4 `0x0302` Request IDR

No payload is needed.

### C-4.5 `0x0201` Loss statistics (client → host, optional)

An array of i32 LE. The host reads elements 0, 1 and 3 without checking the length. **Send at least 16 bytes.**

| Index | Meaning |
|---|---|
| 0 | Number of packets lost since the last report |
| 1 | Milliseconds since the last report |
| 2 | (not read; send 0) |
| 3 | Last `frameIndex` received intact |

### C-4.6 Controller feedback (host → client)

`0x010b` Rumble:

| Off | Size | Endian | Field |
|---|---|---|---|
| 0 | 4 | LE | filler, value `0x00C0FFEE`. Ignore it |
| 4 | 2 | LE | controller number |
| 6 | 2 | LE | low-frequency (large) motor, 0–65535 |
| 8 | 2 | LE | high-frequency (small) motor, 0–65535 |

`0x5500` Trigger rumble: `u16 LE controller`, `u16 LE leftTrigger`, `u16 LE rightTrigger` (0–65535). The message is defined, but no virtual-controller backend in this host version produces it. Implement it anyway.

`0x5501` Set motion-event rate: `u16 LE controller`, `u16 LE reportRateHz`, `u8 motionType`.
`motionType` is the accelerometer or gyroscope id ([06 §8.4](06-input.md), U-11). This host version only ever sends rate
`100` (Hz), once for the accelerometer and once for the gyroscope, when a controller that advertised motion
capability is created or re-bound. That asks the client to start sending that sensor. Treat `0` as "stop" for
forward compatibility.

`0x5502` Set RGB LED: `u16 LE controller`, `u8 r`, `u8 g`, `u8 b`.

`0x5503` Set adaptive triggers (DualSense-style):

| Off | Size | Field |
|---|---|---|
| 0 | 2 (LE) | controller |
| 2 | 1 | `eventFlags`: which trigger settings are present |
| 3 | 1 | `typeLeft`: left trigger effect type |
| 4 | 1 | `typeRight`: right trigger effect type |
| 5 | 10 | left effect parameters |
| 15 | 10 | right effect parameters |

The effect bytes are passed through from the virtual controller's output report. Interpret them as the DualSense
trigger-effect format (`VERIFY`).

`0x5504` Set player-indicator LEDs: `u16 LE controller`, `u8 solidMask`, `u8 flashingMask`. Bit `i` (0–3) = player
indicator `i+1`.

### C-4.7 `0x010e` HDR mode (host → client)

| Off | Size | Field |
|---|---|---|
| 0 | 1 | `enabled`: 1 = the stream is HDR (BT.2020 PQ), 0 = SDR |
| 1 | M | HDR mastering metadata (`UNRESOLVED U-10`: field order and widths) |

Known metadata fields and their units:

| Field | Unit |
|---|---|
| display primaries R, G, B: (x, y) each | CIE xy × 50 000 (0.00002 steps) |
| white point (x, y) | × 50 000 |
| max display luminance | 1 cd/m² |
| min display luminance | 0.0001 cd/m² |
| max content light level (MaxCLL) | 1 cd/m², 0 = unknown |
| max frame-average light level (MaxFALL) | 1 cd/m², 0 = unknown |
| max full-frame luminance | 1 cd/m² |

Expected: 12 × u16 LE (M = 24) in the order listed. **Test:** `innerLength` gives `1 + M` directly. Stream from a
Linux host with HDR capture, whose metadata is fixed and known (primaries R (0.708, 0.292), G (0.170, 0.797),
B (0.131, 0.046), white (0.3127, 0.3290), max 4000, min 1, the rest 0), and match the values.

When it is sent: each time the host (re)initialises capture or encoding (session start, display change), but only
once the control stream is connected. The latest value replaces any unsent earlier one. Apply it to the display path
together with the next IDR.

### C-4.8 `0x0109` Termination (host → client)

| Off | Size | Endian | Field |
|---|---|---|---|
| 0 | 4 | **BE** | reason code |

This host version sends only **`0x80030023`, graceful termination**: the streamed app exited, or the host is
shutting down. Treat any other value as an abnormal termination. The host disconnects the ENet peer right after.

## [C-5] Keep-alive and timeouts

- **Control connect deadline:** the client must connect the control stream within **`ping_timeout` (default 10 s)**
  of the ANNOUNCE response, or the session is stopped.
- **Idle timeout:** each ENet **receive, connect or disconnect event** from the client's peer pushes the session
  deadline to `now + ping_timeout` (10 s). ENet's own protocol-level pings and acknowledgements do **not** count.
  **The client must send an application message at least every few seconds. Send *Periodic ping* `0x0200` every
  100–500 ms**, which also gives the host steady traffic for ENet's RTT tracking.
- A host-side **ENet disconnect event** (client disconnect or ENet timeout) **stops the session**. The app keeps
  running and can be resumed.
- The host's control loop wakes at least every **150 ms**, so feedback messages (rumble, LEDs, HDR) can take up to
  about 150 ms to go out.

## [C-6] Legacy input message (out of scope)

When the control protocol is not 13, input travels in a `0x0206` message whose payload is a big-endian i32 length
followed by an AES-GCM tag and ciphertext. Its 16-byte nonce starts as the big-endian `rikeyid` followed by 12 zero
bytes, and after each message is replaced by the message's last 16 bytes. **This mode is not supported by Desk
Stream. Do not implement it.**

## Provenance

See [provenance.md](provenance.md) §05.

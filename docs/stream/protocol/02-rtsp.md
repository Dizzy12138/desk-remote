# 02: RTSP session setup

## 1. Transport

- **TCP only**, on the port in `sessionUrl0` (default `P+21` = 48010). This Sunshine version has **no ENet- or
  UDP-based RTSP transport**. The URL scheme only selects the framing: `rtsp://` is plaintext, `rtspenc://` is
  encrypted (§2).
- **One request per TCP connection.** The server reads one request, sends one response, then shuts the connection
  down in both directions. The client opens a new connection for every request and reads the response until EOF.
- An RTSP connection is accepted only while a launch is pending (after a successful `/launch` or `/resume` and
  before the pending launch ends, see [07 §1](07-lifecycle.md)). With no pending launch the server closes the
  connection at once without a response.
- **Size limit:** a request, including headers and body, must fit in a **2048-byte** receive buffer. Encrypted
  messages are limited to **≤ 2023 bytes of ciphertext**. Anything larger gets `400 BAD REQUEST` and the connection
  is closed. ANNOUNCE is the largest message, so keep it compact (§5).
- **Message syntax** is RTSP/1.0 text: request line `METHOD target RTSP/1.0`, `Name: value` headers, CRLF line
  endings, an empty line, then the body. The server echoes the request's `CSeq` in its response.
  `UNRESOLVED U-13`: the parser is a moonlight-common-c component, so its exact tolerance is not specified here
  (header-name case-folding, bare-LF acceptance, whitespace after `:`). Use the templates in §3 exactly, and
  confirm them with the integration test.
- **Plaintext body framing:** after the blank line the server looks for a header spelled exactly **`Content-length`**
  (lower-case `l`, exact case match) and waits for that many body bytes. If the header is spelled any other way, the
  server handles the message as soon as the header block arrives, using whatever body bytes it already has.
  **Rule: spell it `Content-length`, and send each request in a single write.**
- Responses use `RTSP/1.0 <code> <text>` and carry a `CSeq` header. `VERIFY`: whether responses include a
  `Content-Length` header. Do not depend on it, since the connection closes after the response.

## 2. Encrypted RTSP framing (`rtspenc://`, `corever ≥ 1`)

When the launch was made with `corever ≥ 1`, **every** message in both directions is wrapped as follows. A plaintext
request is rejected with `400`. The error response is itself encrypted.

| Offset | Size | Endian | Field | Meaning |
|---|---|---|---|---|
| 0 | 4 | BE | `typeAndLength` | `0x80000000 \| L`, where `L` is the ciphertext length. The top bit marks an encrypted message |
| 4 | 4 | BE | `sequenceNumber` | Sender's message counter, used to build the IV |
| 8 | 16 | — | `tag` | AES-GCM authentication tag |
| 24 | L | — | ciphertext | AES-128-GCM encryption of the complete RTSP message text (request or status line, headers, blank line, body) |

- **Key:** the 16-byte `rikey` from `/launch` or `/resume`.
- **IV / nonce (12 bytes):**

  | IV byte | Value |
  |---|---|
  | 0..3 | `sequenceNumber`, **little-endian** (byte 0 = least significant byte). Note: the header field is BE, the IV copy is LE |
  | 4..9 | `00` |
  | 10 | `'C'` (0x43) for client→host, `'H'` (0x48) for host→client |
  | 11 | `'R'` (0x52) |

- No additional authenticated data. The tag is 16 bytes. Ciphertext length equals plaintext length.
- **Client sequence numbers:** the server accepts any value and does not check order. The client must not reuse a
  value under one `rikey`. Start at 0 or 1 and increment.
- **Server sequence numbers:** a counter per launch session that starts at 0 and is **incremented before each
  response**, so the first response carries 1. It continues across the separate TCP connections of one launch.
  The client should check that the counter increases.
- Read the 24-byte header first, then exactly `L` bytes.

## 3. Request sequence

The server does not enforce an order. Use this one, which is the only order tested:

| # | Request | Purpose |
|---|---|---|
| 1 | `OPTIONS` | Liveness. Reply: `200 OK` with `CSeq` |
| 2 | `DESCRIBE` | Learn server capabilities and encryption flags (§4) |
| 3 | `SETUP streamid=audio/0/0` | Audio port and ping payload |
| 4 | `SETUP streamid=video/0/0` | Video port and ping payload |
| 5 | `SETUP streamid=control/0/0` | Control port and connect data |
| 6 | `ANNOUNCE` | Send stream parameters. **This creates and starts the stream session** (§5) |
| 7 | `PLAY` | Reply: `200 OK` with `CSeq`. No other effect |

Any other method → `404 NOT FOUND`.

**Finish all RTSP requests before connecting the control stream.** The first control connection ends the pending
launch, and after that new RTSP connections are refused.

### 3.1 Templates (plaintext form; in encrypted mode the same text is encrypted per §2)

```
OPTIONS rtsp://<host>:<port> RTSP/1.0\r\n
CSeq: 1\r\n
Host: <host>\r\n
\r\n
```

```
DESCRIBE rtsp://<host>:<port> RTSP/1.0\r\n
CSeq: 2\r\n
Accept: application/sdp\r\n
Host: <host>\r\n
\r\n
```

```
SETUP streamid=video/0/0 RTSP/1.0\r\n
CSeq: 4\r\n
Transport: unicast;X-GS-ClientPort=50000-50001\r\n
Host: <host>\r\n
\r\n
```

The server reads only the stream type in the target: the text between the first `=` and the next `/` must be
`audio`, `video` or `control`. Anything else gets `404`. The `Transport` request header is not read by the server.
Its content above is a harmless placeholder (`VERIFY` that the parser accepts a SETUP without one, then drop it).

```
ANNOUNCE streamid=control/0/0 RTSP/1.0\r\n
CSeq: 6\r\n
Content-type: application/sdp\r\n
Host: <host-address-or-0.0.0.0>\r\n
Content-length: <body bytes>\r\n
\r\n
<body, §5>
```

```
PLAY / RTSP/1.0\r\n
CSeq: 7\r\n
Host: <host>\r\n
\r\n
```

The `Host` header of ANNOUNCE matters for **stereo audio quality** (§5.3). On other requests it is ignored.

## 4. DESCRIBE response

`200 OK` with `CSeq` and a body of attribute lines. **Each line ends with a single LF (`\n`), not CRLF.**
The lines appear in this order (optional ones may be missing):

| Line | Condition | Meaning |
|---|---|---|
| `a=x-ss-general.featureFlags:<u32 decimal>` | always | Host input capability flags (§4.1) |
| `a=x-ss-general.encryptionSupported:<u32>` | always | Encryption features the host supports (§4.2) |
| `a=x-ss-general.encryptionRequested:<u32>` | always | Encryption features the host asks the client to enable (§4.2) |
| `a=x-nv-video[0].refPicInvalidation:1` | encoder supports reference-frame invalidation | The client may send RFI requests ([03 §V-8](03-video.md)) |
| `sprop-parameter-sets=AAAAAU` | HEVC available | **HEVC support marker.** Note: no `a=` prefix |
| `a=rtpmap:98 AV1/90000` | AV1 available | **AV1 support marker** |
| `a=fmtp:97 surround-params=<digits>` (×2) | the launch carried `surroundParams` | Echo of the client's custom layout, sent twice |
| `a=fmtp:97 surround-params=<digits>` (×6) | always | Default Opus layouts, one per configuration ([04 §A-3.2](04-audio.md)) |

### 4.1 `x-ss-general.featureFlags`

| Bit | Meaning |
|---|---|
| `0x01` | Host accepts **pen and touch** input packets (native pen/touch is enabled and a virtual touchscreen or pen is available) |
| `0x02` | Host accepts **controller touch and motion** packets (the configured virtual gamepad supports the extensions) |

These values are defined by Sunshine itself and are resolved. Send touch, pen and controller-extension input only
when the matching bit is set. With `0x01` clear, send touch as mouse input.

### 4.2 Encryption flags

Three independent features, given neutral names here:

| Name | Effect when enabled |
|---|---|
| `ENC_CONTROL_V2` | Control stream uses the 12-byte "v2" nonce format ([05 §C-3](05-control.md)) |
| `ENC_VIDEO` | Video packets are AES-GCM encrypted ([03 §V-6](03-video.md)) |
| `ENC_AUDIO` | Audio packets are AES-CBC encrypted ([04 §A-6](04-audio.md)) |

Host behaviour. Each policy (`lan_encryption_mode`, `wan_encryption_mode`, chosen by the client's address class)
is 0 = never (default for LAN), 1 = opportunistic (default for WAN), or 2 = mandatory:

| Policy | `encryptionSupported` | `encryptionRequested` |
|---|---|---|
| 0 never | CONTROL_V2 \| AUDIO | CONTROL_V2 |
| 1 opportunistic | CONTROL_V2 \| AUDIO \| VIDEO | CONTROL_V2 |
| 2 mandatory | CONTROL_V2 \| AUDIO \| VIDEO | CONTROL_V2 \| VIDEO \| AUDIO |

`UNRESOLVED U-2`: the numeric bit values. They can be derived from the wire. On a LAN test host:
1. With `lan_encryption_mode=0`, `CONTROL_V2 = Requested` and `AUDIO = Supported XOR Requested`.
2. With `lan_encryption_mode=1`, `VIDEO = Supported XOR (CONTROL_V2 | AUDIO)`.
3. With `lan_encryption_mode=2`, check that `Requested = CONTROL_V2 | VIDEO | AUDIO`.
Record the three constants in the client. Each should be a single bit.

**Client policy:** set ANNOUNCE `x-ss-general.encryptionEnabled` to `encryptionSupported` (enable everything the host
offers). In mandatory mode the host refuses the ANNOUNCE (`403`) unless **both** VIDEO and AUDIO are enabled. Always
use the encrypted control protocol (`x-nv-general.useReliableUdp:13`) together with `ENC_CONTROL_V2`.

## 5. ANNOUNCE

The body is SDP-like text. The server splits it into lines at CR or LF and reads only:
- `s=<text>`: client name (unused);
- `a=<name>:<value>`: `name` is the text between `a=` and the first `:`, `value` is everything after it, with one
  trailing space removed if present. **The first occurrence of a name wins.** Values must be **plain decimal integers**
  (optional leading `-`, no `+`, no hex, no surrounding spaces, never empty). The integer parser does not validate,
  so any other character produces a garbage number.

Other SDP lines (`v=`, `o=`, `t=`, `m=`) are ignored and can be left out to save space.

### 5.1 Required attributes (missing any of them → `400 BAD REQUEST`)

| Attribute | Meaning |
|---|---|
| `x-nv-video[0].clientViewportWd` | Encoded stream width, pixels |
| `x-nv-video[0].clientViewportHt` | Encoded stream height, pixels |
| `x-nv-video[0].maxFPS` | Frame rate (integer fps) |
| `x-nv-video[0].packetSize` | Video packet size `S` in bytes: per-packet video header plus payload, without RTP. The host may lower it to its `packetsize` setting. See [03 §V-4](03-video.md). Typical value 1024 (internet) to 1392 (LAN) |
| `x-nv-vqos[0].bw.maximumBitrateKbps` | Video encoder bitrate in kbit/s (see §5.2 for the override) |
| `x-nv-video[0].videoEncoderSlicesPerFrame` | Slices per frame. Send `1` unless the decoder benefits from slices |
| `x-nv-video[0].maxNumReferenceFrames` | Max reference frames for the encoder. `0` lets the encoder choose. A non-zero value is passed to the encoder as its reference count |
| `x-nv-audio.surround.numChannels` | `2`, `6` or `8` |
| `x-nv-audio.surround.channelMask` | Speaker mask. Stored but not used by this version. Send the conventional mask: `3` (stereo), `63` (5.1), `1599` (7.1) |
| `x-nv-audio.surround.AudioQuality` | `1` = high quality, `0` = normal. **Ignored for stereo**, see §5.3 |

### 5.2 Optional attributes (default used when absent)

| Attribute | Default | Meaning |
|---|---|---|
| `x-nv-vqos[0].bitStreamFormat` | 0 | Codec: **0 = H.264, 1 = HEVC, 2 = AV1**. Asking for HEVC or AV1 when that codec is disabled → `400` |
| `x-nv-video[0].dynamicRangeMode` | 0 | 0 = 8-bit SDR, 1 = 10-bit (HDR10 if the host display is HDR, else 10-bit SDR). Falls back to 0 if the encoder cannot do it |
| `x-ss-video[0].chromaSamplingType` | 0 | 0 = 4:2:0, 1 = 4:4:4 |
| `x-nv-video[0].encoderCscMode` | 0 | Bit 0: 1 = full range, 0 = limited range. Bits 1+: colour space for SDR, 0 = Rec.601, 1 = Rec.709, 2 = Rec.2020 (SDR). HDR always uses Rec.2020 PQ. Recommended: `2` (Rec.709 limited) for SDR |
| `x-ss-video[0].intraRefresh` | 0 | 1 = ask the encoder for intra refresh instead of periodic IDR |
| `x-nv-video[0].clientRefreshRateX100` | 0 | Exact refresh × 100 (e.g. 5994). Ignored unless it is within ±1 % of `maxFPS` |
| `x-ml-video.configuredBitrateKbps` | 0 | If non-zero, the host computes the encoder bitrate itself from this total budget (§5.2.1) and **ignores** `maximumBitrateKbps` |
| `x-nv-vqos[0].fec.minRequiredFecPackets` | 0 | Minimum parity packets per FEC block when FEC is on ([03 §V-5](03-video.md)). Recommended `2` |
| `x-nv-aqos.packetDuration` | 5 | Audio packet duration in whole **ms**. It must be a valid Opus frame duration (5, 10, 20, 40, 60). Recommended `5` (LAN) or `10` (low bandwidth). Also sets the audio RTP timestamp step ([04 §A-4](04-audio.md)) |
| `x-nv-general.useReliableUdp` | 1 | Control protocol selector. **`13` = encrypted control stream** (required for a modern client). Any other value means plaintext control messages, with input sent through the legacy encrypted input message ([05 §C-6](05-control.md)) |
| `x-ss-general.encryptionEnabled` | 0 | Encryption feature bits the client enables (§4.2) |
| `x-nv-general.featureFlags` | 135 | Legacy flags. Only bit `0x20` is read: it also enables `ENC_AUDIO`. A modern client should send `x-ss-general.encryptionEnabled` and may omit this |
| `x-ml-general.featureFlags` | 0 | Client feature flags. Only the "session id v1" bit is read (§6) |
| `x-nv-vqos[0].qosTrafficType` | 5 | Non-zero → the host DSCP-tags video packets |
| `x-nv-aqos.qosTrafficType` | 4 | Non-zero → the host DSCP-tags audio packets |

#### 5.2.1 Bitrate override formula (when `configuredBitrateKbps = B > 0`)

In order, using integer kbit/s (results truncated):
1. If the host FEC percentage `F ≤ 80`: `B = B × (100 − F) / 100`.
2. `audio = (HQ ? 256 : 96) × numChannels`. Then `B = B − min(audio, B / 5)`.
3. `B = B − min(500, B / 10)`.
4. The encoder bitrate is `B`, further capped by the host's `max_bitrate` setting if one is configured.

The host's FEC percentage is a server setting (`fec_percentage`, default **20**, range 1–255) and is not visible over
the protocol until video arrives ([03 §V-5](03-video.md)).

### 5.3 Audio quality selection

- **Stereo (`numChannels=2`)**: quality is chosen **only by the ANNOUNCE `Host` header**. If its value contains
  `0.0.0.0`, normal quality is used (Opus 96 kbit/s). Any other value gives high quality (512 kbit/s).
  `AudioQuality` is ignored. **To ask for high-quality stereo, send the host's address in `Host`.**
- **Surround**: `AudioQuality` selects normal or high ([04 §A-3](04-audio.md)). A valid custom `surroundParams` from the
  launch takes precedence.

### 5.4 ANNOUNCE responses

| Code | When |
|---|---|
| `200 OK` | Stream session created and started. The video, audio and control timers start now ([07 §1](07-lifecycle.md)) |
| `400 BAD REQUEST` | A required attribute is missing, HEVC or AV1 was requested but is disabled, the message is too large, or decryption failed |
| `403 Forbidden` | The host's encryption policy is mandatory and the client did not enable both VIDEO and AUDIO encryption |
| `500 Internal Server Error` | The session failed to start |

### 5.5 Minimal recommended ANNOUNCE body

```
v=0
s=DeskStream
a=x-nv-video[0].clientViewportWd:1920
a=x-nv-video[0].clientViewportHt:1080
a=x-nv-video[0].maxFPS:60
a=x-nv-video[0].packetSize:1392
a=x-nv-vqos[0].bw.maximumBitrateKbps:20000
a=x-ml-video.configuredBitrateKbps:20000
a=x-nv-video[0].videoEncoderSlicesPerFrame:1
a=x-nv-video[0].maxNumReferenceFrames:1
a=x-nv-video[0].encoderCscMode:2
a=x-nv-vqos[0].bitStreamFormat:1
a=x-nv-video[0].dynamicRangeMode:0
a=x-ss-video[0].chromaSamplingType:0
a=x-nv-vqos[0].fec.minRequiredFecPackets:2
a=x-nv-audio.surround.numChannels:2
a=x-nv-audio.surround.channelMask:3
a=x-nv-audio.surround.AudioQuality:1
a=x-nv-aqos.packetDuration:5
a=x-nv-general.useReliableUdp:13
a=x-ss-general.encryptionEnabled:<encryptionSupported from DESCRIBE>
a=x-ml-general.featureFlags:<see §6>
```

## 6. SETUP responses, session id and ping payload

`SETUP` → `200 OK` with these headers:

| Header | Value |
|---|---|
| `CSeq` | echoed |
| `Session` | the constant `DEADBEEFCAFE;timeout = 90`. Informational. The client may echo it in later requests (it is ignored) |
| `Transport` | `server_port=<port>`. This is the UDP port for the stream type (video `P+9`, control `P+10`, audio `P+11`) |
| `X-SS-Ping-Payload` | audio and video SETUP only: the **ping payload**, 16 ASCII characters (upper-case hex of 8 random bytes). **The same value is returned for audio and video.** |
| `X-SS-Connect-Data` | control SETUP only: a decimal **u32 connect token** |

Both values are random for each launch or resume.

How the host links incoming UDP and ENet traffic to this session depends on the client's
`x-ml-general.featureFlags` "session id v1" bit:

| | bit set | bit clear |
|---|---|---|
| Video and audio pings | Matched **only** by the ping payload carried in the packet ([03 §V-2](03-video.md)) | Matched by the payload **or** by the source IP address (the RTSP peer address), and the 4-byte legacy literal `PING` is also accepted |
| Control (ENet) connect | Matched by the ENet connect `data` value = `X-SS-Connect-Data` | Matched by the source IP address equal to the RTSP peer address |

With the bit set, sessions keep working when the client's address changes between RTSP and streaming (NAT rebinding,
several clients behind one NAT).

`UNRESOLVED U-3`: the numeric value of the "session id v1" bit. **Interim rule for this pinned host version:**
Sunshine reads **no other bit** of `x-ml-general.featureFlags`, so a client may send `4294967295` (all bits set,
which the host parses as −1). That enables the behaviour for certain. Always send the payload-form ping and the
connect data, which work in both modes. Replace the interim value with the exact bit once U-3 is settled. **Test:**
connect the control stream from a source address different from the RTSP peer address (for example through a second
NAT path). With the bit set the connection is accepted. With it clear, the host logs
`Rejected connection … it's not properly set up`.

## Provenance

See [provenance.md](provenance.md) §02.

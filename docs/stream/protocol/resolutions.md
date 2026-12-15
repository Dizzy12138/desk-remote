# Resolutions of `UNRESOLVED` / `VERIFY` items (实测)

Every entry below was settled by **black-box observation** (实测) of a headless Sunshine v2026.914.233613 on Linux
(software encoder, `127.0.0.1`), driven by the clean-room client in `stream/` (`desk-stream-probe`). Sources used:
HTTP/XML responses, decrypted RTSP responses, UDP datagrams captured by the client itself, and Sunshine's log at
`min_log_level = debug`. No Sunshine or Moonlight source was read. Each entry states what was observed, how, and the
result. Entries reference the spec IDs in [00 §5](00-overview.md).

Date of observation: 2026-12-15 (R-12: 2026-12-15, implementation team, ABI v2 work).

---

## R-1 — `ServerCodecModeSupport` bit values (U-1, partial) — 实测

- **How:** restarted the host with `SUNSHINE_EXTRA_CONFIG='hevc_mode = N'` for N = 0..3 and read `/serverinfo`.
- **Observed:** `hevc_mode` 0 or 1 → `262145` (`0x0004_0001`); `hevc_mode` 2 or 3 → `786689` (`0x000C_0101`). Host
  log for mode 3: `Encoder [software] does not support HEVC Main10`.
- **Result:**

  | Bit | Meaning |
  |---|---|
  | `0x0000_0001` | H.264 |
  | `0x0000_0100` | HEVC Main |
  | `0x0004_0000` | H.264 High 4:4:4 (8-bit) |
  | `0x0008_0000` | HEVC RExt 4:4:4 (8-bit) |

- **Still open:** HEVC Main10, AV1 and 10-bit 4:4:4 bits (need an encoder that supports them; the software encoder
  on the test host does not). The client does not define constants for unobserved bits.

## R-2 — RTSP encryption flag values (U-2) — 实测

- **How:** set `lan_encryption_mode` 0/1/2 and read `x-ss-general.encryptionSupported` / `encryptionRequested` from
  the decrypted DESCRIBE response.
- **Observed:** mode 0 → Supported `5`, Requested `1`; mode 1 → `7` / `1`; mode 2 → `7` / `7`.
- **Result:** control v2 encryption = `0x1`, video encryption = `0x2`, audio encryption = `0x4`. The client echoes the
  offered set in ANNOUNCE `x-ss-general.encryptionEnabled`; video decryption was verified end-to-end with `0x2` on
  (see R-8).

## R-3 — "session id v1" feature-flag bit (U-3) — 实测

- **How:** sent ANNOUNCE with `x-ml-general.featureFlags` = 0, 1, 2, 4, 8, `0xFFFF0000`, `65535` and watched the host
  log when the ENet control connection arrived.
- **Observed:** flags 2 and 65535 → `Initialized new control stream session by connect data match [v2]`; flags 0, 1, 4,
  8, `0xFFFF0000` → `... by IP address match [v1]`.
- **Result:** the bit is `0x02`. The client sends `featureFlags: 2` and the connect-data value from SETUP
  `X-SS-Connect-Data` as the ENet connect data.

## R-4 — Video RTP header and per-packet video header (U-4, U-5; V-3 `VERIFY`s) — 实测

- **How:** captured all UDP datagrams on the client's video socket (unencrypted, `lan_encryption_mode = 0`, 1280x720,
  packet size 1392) and decoded them by hand; cross-checked against the AUs that ffprobe accepted.
- **Observed / result:**
  - Datagram length `1408` = payload size `1392` + `R`, so **`R = 16`**.
  - RTP header (16 bytes): byte 0 `0x90` (V=2, X=1), byte 1 `0x00`, sequence u16 **BE**, timestamp u32 **BE**, SSRC
    u32 `0`, then **4 reserved bytes, zero** (confirms V-3.1 offset 12 reserved-zero).
  - Video header **`H = 16`**, all little-endian: `streamPacketIndex` u32 (= RTP sequence << 8), `frameIndex` u32,
    `flags` u8, reserved u8 (`0`), `multiFecFlags` u8 (`0x10` observed), `multiFecBlocks` u8 (block index in bits
    4..5, last-block index in bits 6..7), `fecInfo` u32.
  - Flag values: `PIC_DATA = 0x01`, `EOF = 0x02`, `SOF = 0x04` (first packet of a frame `0x05`, middle `0x01`, last
    `0x03`; a single-packet frame `0x07`).
  - Payload offset `R + H = 32`. The 8-byte frame header follows on the first shard (e.g. `01 d1 00 02 49 01 00 00`),
    then the Annex-B stream starting `00 00 00 01 67` (SPS). Parity shards carry arbitrary (non-meaningful) flags and
    `streamPacketIndex` values; only `fecInfo` and the block fields are trustworthy on them.
  - H.264 and HEVC: **one access unit per frame**, Annex-B, parameter sets in-band on IDR (V-7 `VERIFY` confirmed;
    602 frames in 10 s at 60 fps decoded by ffprobe with `nb_read_frames` = AU count).

## R-5 — Video FEC code (U-6) — 实测

- **How:** for 200 captured FEC blocks, recomputed the parity shards from the data shards with a candidate code and
  compared byte-for-byte over the payload region; separately dropped data shards and rebuilt them from real host
  parity (test `captured_plain_h264`, which drops the first data shard of every frame, in `stream/crates/desk-stream-proto/tests/video_reassembly.rs`).
- **Result:** Reed-Solomon over GF(2^8), primitive polynomial **`0x11D`**, Cauchy-type parity matrix
  `C[j][i] = inv((p + i) XOR j)` (row `j` = parity index, column `i` = data index, `p` = parity count), i.e. the
  construction of nanors with its GameStream option. **0 mismatches** over 200 blocks. The MDS property (any `d` of
  `d + p` shards) holds for every dropped-shard pattern exercised by the property tests.

## R-6 — TLS session resumption must not be used — 实测

- **How:** two consecutive pinned mutual-TLS requests (`/serverinfo` then `/launch`) with rustls' default session
  resumption.
- **Observed:** the second (resumed) handshake fails with a TLS `internal_error` alert from the host.
- **Result:** disable session resumption; do a full handshake on every HTTPS connection. (Spec 01 does not mention
  this; it is an addition.)

## R-7 — Video/audio ping datagram (U-9) — 实测

- **How:** sent the 20-byte form from V-1 (16 ASCII bytes of `X-SS-Ping-Payload` + u32 BE counter starting at 1) to
  the video and audio ports.
- **Observed:** host log `Received ping [v2] from 127.0.0.1:<port>` for both ports, and the stream starts. (The log
  prints the payload bytes in reverse order; cosmetic.)
- **Result:** the 20-byte form is accepted; the payload is at offset 0. No 36-byte form is needed. The same payload
  string serves both streams.

## R-8 — Encrypted video datagram layout — 实测

- **How:** `lan_encryption_mode = 2`; captured datagrams and decrypted them with the RTSP key.
- **Observed:** datagram length `1440` = `R + H + payload` (1408) + 32, i.e. the 32-byte prefix (IV 12 bytes, frame
  number u32 LE, tag 16 bytes) is as V-4 describes; the AES-GCM nonce from the IV with byte 11 = `'V'` decrypts and
  authenticates every packet; the plaintext is the same 16+16+payload layout as R-4.
- **Result:** V-4 confirmed.

## R-9 — HDR mode control message length (U-10, partial) — 实测

- **How:** logged decrypted host→client control messages in an SDR session.
- **Observed:** the HDR-mode message payload is **27 bytes**: 1 byte `enabled` (`0` in SDR) followed by **26 bytes**
  of metadata, all zero in SDR (spec expectation was 24).
- **Still open:** field order and widths of the 26-byte metadata block (needs an HDR-capable host).

## R-10 — ENet transport compatibility (U-12) — 实测

- **How:** control stream over upstream ENet 1.3.18 semantics (`rusty_enet`, MIT, a Rust transpilation of upstream
  ENet), IPv4 only, one peer, channel count per spec 05.
- **Observed:** connect with connect-data succeeds; start messages, 100 ms pings, IDR requests, loss stats and
  termination all work. 45 s run: RTT ~3 ms, no loss. **10-minute soak** (release build, 1280x720@60 H.264):
  no control-stream disconnects, RTT 3–5 ms (see "Soak" below).
- **Result:** the host's ENet fork is wire-compatible with upstream ENet for IPv4. **Still open:** IPv6 (the fork's
  main API addition is address-family related; not exercised).

## R-11 — RTSP parser tolerance and response format (U-13 and 02 `VERIFY`s) — 实测

- **How:** sent the spec's request templates over `rtspenc://` and logged decrypted responses.
- **Observed:**
  - Requests built exactly as in 02 §3 (single write, `Content-length` lower-case `l`) are all accepted.
  - Every response echoes `CSeq`; every response is encrypted (R-2 framing with `'H'` direction byte); host sequence
    numbers increase.
  - DESCRIBE lines include `a=x-ss-general.featureFlags:2`; no `refPicInvalidation` line with the software
    (libx264) encoder; the HEVC marker appears only when `hevc_mode = 2|3`.
  - SETUP responses: `Session: DEADBEEFCAFE;timeout = 90`, `Transport: server_port=<port>` (48000 audio / 47998 video
    / 47999 control by default), `X-SS-Ping-Payload` and `X-SS-Connect-Data`.
- **Not tested:** SETUP without a `Transport` header (the client always sends the placeholder).

## R-12 — A pairing abandoned by the client stays pending on the host (addition to 01 §3.3) — 实测

- **How:** started `getservercert` with `desk-stream-probe pair --timeout 2` (the client closes its socket after 2 s,
  nobody enters the PIN), then listed `GET /api/pin` and immediately started a second pairing with the same client
  certificate (same `uniqueid`) while approving it with `approve-pin`.
- **Observed:** the abandoned request is still listed by `GET /api/pin` (same `address` and `name`); the second
  `getservercert` is answered at once with `status_code=409` "A pairing session with this uniqueid already exists";
  `POST /api/pin` for the stale request returns `{"status":false}`. Closing the connection does not cancel the
  pending session on the host.
- **Result:** after a client-side cancel the host keeps the request until it expires (5 min, §3.3) or the operator
  dismisses it (`DELETE /api/pin`). The client maps the 409 to `DS_ERR_BUSY`; the platform layer tells the user to
  retry later. Host-side automation that requires exactly one pending request per source address (our agents do)
  will also refuse to approve until the stale request is gone.

---

## Measured timings (informational)

Client stage timings measured by `probe stream` against the local host (debug build, 1280x720@60 H.264 10 Mbit/s),
relative to session start: network 0.4 ms, paired 6.8 ms, launched 82.0 ms, RTSP done 85.4 ms, control connected
94.1 ms, first video packet 110.0 ms, first AU 110.1 ms (an IDR). Pairing with the PIN supplied in parallel: ~160 ms
after identity generation.

## Soak

10-minute run (release build, 1280x720@60 H.264 at 10 Mbit/s, unencrypted video, loopback): 600.1 s, 464 615 video
packets, 35 991 AUs (59.98 fps average, 8 722 kbit/s), 0 invalid / recovered / lost packets, 0 lost frames, a single
IDR (the first AU), 179 413 audio packets drained, control RTT 3–5 ms throughout, clean `stopped` termination.

## Open items not settled by observation

- U-1: HEVC Main10, AV1, 10-bit 4:4:4 codec bits.
- U-7 / U-8: audio FEC code and FEC header layout (audio not implemented in phase 0).
- U-10: HDR metadata field order.
- U-11: input packet magics and layouts.
- U-12: ENet over IPv6.

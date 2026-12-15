# 03: Video stream

Notation: `S` = negotiated video packet size (ANNOUNCE `x-nv-video[0].packetSize`, possibly lowered by the
host's `packetsize` setting). `R` = size of the RTP area at the start of each packet (expected 16, [V-3]).
`H` = size of the per-packet video header ([V-3.3]). `B = S + R` = size of every unencrypted video packet.
`D = S − H` = video payload bytes carried per packet.

## [V-1] Port and direction

UDP. The host sends from its video port (`SETUP streamid=video` → `server_port`, default `P+9` = 47998). The
destination is the **source address and port of the first valid ping** the host receives from the client (§2).
Video is one-way host→client. The client sends nothing on this socket except pings.

## [V-2] Ping (hole punch and session binding)

- Send pings from the **same UDP socket** that will receive video, to `host:videoPort`.
- Start **after the ANNOUNCE response**. Pings that arrive earlier are dropped. The host waits up to
  **`ping_timeout` (10 s)** for the first valid ping. If none arrives, the session is stopped.
- The first valid ping fixes the destination endpoint for the rest of the session. Later pings are ignored by the
  host, but keep sending one about every 500 ms until the first video packet arrives, then about every 5 s as a
  NAT keep-alive (harmless).
- **Ping format v2 (use this one):**

  | Offset | Size | Field | Value |
  |---|---|---|---|
  | 0 | 16 | payload | The 16 ASCII characters of `X-SS-Ping-Payload`, verbatim |
  | 16 | 4 | sequence (BE) | Ping counter, starting at 1 |

  The host routes the datagram by reading a 16-byte payload field at a fixed offset and comparing it with the
  session's payload string. It then confirms by finding the payload string anywhere in the datagram. The datagram
  must be at least as long as the host's ping structure.
  `UNRESOLVED U-9`: the structure's size and the payload offset are defined in a forbidden header. Known facts: the
  payload field is exactly 16 bytes, and datagrams of exactly 4 bytes are treated as legacy pings. **Test:** send the
  20-byte form above. Sunshine at log level `debug` prints `Received ping [v2] from <addr>:<port>` on success.
  If nothing is printed, try a 36-byte form with the payload repeated at offsets 0 and 16 to find the offset.
- **Legacy ping:** the 4 ASCII bytes `PING`. It is accepted only when the "session id v1" flag is **clear**
  ([02 §6](02-rtsp.md)), and it is then matched by source IP address. Do not rely on it.
- The audio stream uses the **same payload** on its own port ([04 §A-2](04-audio.md)).

## [V-3] Datagram layout

### V-3.1 Unencrypted (no `ENC_VIDEO`)

Every video datagram, data or parity, is exactly **`B = S + R` bytes**. The final data packet of a frame is
zero-padded to full size.

| Offset | Size | Field |
|---|---|---|
| 0 | 12 | RTP header [V-3.2] |
| 12 | 4 | reserved, zero (`VERIFY`) |
| 16 | `H` | per-packet video header [V-3.3] |
| 16+`H` | `D` | payload chunk [V-4] |

`R = 16` is derived from Sunshine's arithmetic: the RTP area it reserves equals the RTP header plus the 4 reserved
bytes. `VERIFY`: `R = datagram length − S` in a capture.

### V-3.2 RTP header (`UNRESOLVED U-4`, expected RFC 3550 fixed header)

Sunshine fills these RTP fields. The field order and sizes below are the RFC 3550 layout, which matches the field
names Sunshine uses and its value `0x80` (RTP version 2) in the first byte. Confirm with a capture.

| Offset | Size | Endian | Field | Value on video packets |
|---|---|---|---|---|
| 0 | 1 | — | V/P/X/CC | `0x80 \| EXT`. `EXT` is a "has extension" flag. In RFC 3550 terms it is the X bit `0x10`, so `0x90` is expected (`VERIFY`) |
| 1 | 1 | — | M/PT | `0x00` (never set on video) |
| 2 | 2 | BE | sequence number | Stream packet counter: data and parity packets of all blocks and frames, contiguous, starting at 0 for the session, wrapping at 2^16 |
| 4 | 4 | BE | timestamp | 90 kHz clock: the capture time of the frame relative to a host-side epoch. For repeated (unchanged) frames the host substitutes its pacing schedule time. Identical on every packet of a frame |
| 8 | 4 | — | SSRC | `0` |

The 4 bytes after the RTP header are not a standard RTP header extension, despite the `EXT` bit. Skip them.

### V-3.3 Per-packet video header (`UNRESOLVED U-5`: field order and total size `H`)

Fields Sunshine writes. All multi-byte fields are host-order, so **LE**:

| Field | Size | Value |
|---|---|---|
| `streamPacketIndex` | u32 LE | `(sequence counter) << 8`. The upper 24 bits are the same packet counter as the RTP sequence number (24-bit wrap) and the low 8 bits are 0. **Valid on data packets only** |
| `frameIndex` | u32 LE | Frame number: 1 for the first frame of the session, +1 per encoded frame. Same on every packet of the frame, including parity |
| `flags` | u8 | Bit set made of `PIC_DATA` (on every data packet), `SOF` (first data packet **of each FEC block**) and `EOF` (last data packet **of each FEC block**). **Valid on data packets only** |
| `multiFecFlags` | u8 | `0x10` on data packets. **Not valid on parity packets** |
| `multiFecBlocks` | u8 | Bits 4–5: FEC block index within the frame (0–3). Bits 6–7: number of FEC blocks in the frame minus 1. Bits 0–3: 0. Valid on all packets |
| `fecInfo` | u32 LE | Bits 0–3: 0. Bits 4–11: FEC percentage of this block (0–255). Bits 12–21: shard index within the block (data shards first, then parity). Bits 22–31: number of data shards in the block. Valid on all packets |

Total header size `H ≥ 15` (the six fields add up to 15 bytes, and there may be padding or reserved bytes).
**Test:** capture one frame. `frameIndex` is the u32 that increases by exactly 1 per frame and is constant within the
frame. `fecInfo` is the u32 whose bits 22–31 are constant within a block and whose bits 12–21 count up per packet.
The byte that is always `0x10` on data packets is `multiFecFlags`. Compare the flag byte of the first, a middle and
the last data packet of a block to get the numeric values of `SOF`, `PIC_DATA` and `EOF` (also `UNRESOLVED`).
`H` is then the offset of the first byte of the frame header [V-4.1] in the first data packet, minus 16.

"Not valid on parity packets" means this: on parity packets those bytes hold Reed-Solomon parity, not a header value
(§5.3). Identify parity packets by `fecInfo` (shard index ≥ data shard count), never by `flags`.

## [V-4] Frame payload and packetisation

### V-4.1 Frame header (8 bytes, Sunshine-defined: resolved)

Each frame's byte stream `F` starts with an 8-byte header followed by the codec bitstream:

| Offset | Size | Endian | Field | Value |
|---|---|---|---|---|
| 0 | 1 | — | `headerType` | `0x01` |
| 1 | 2 | LE | `processingLatency` | Host-side frame processing latency, from capture to send, in **units of 0.1 ms**. `0` = unknown or a repeated frame |
| 3 | 1 | — | `frameType` | `1` = P-frame. `2` = IDR. `4` = P-frame with intra-refresh (defined but not produced by this host). `5` = first P-frame after reference-frame invalidation (§8) |
| 4 | 2 | LE | `lastPayloadLen` | Number of valid payload bytes in the **last data packet of the frame** (1..`D`) |
| 6 | 2 | — | reserved | `0` |

### V-4.2 Slicing

1. `F = frameHeader ‖ bitstream`. Let `N = ceil(len(F) / D)`.
2. `F` is cut into `N` consecutive chunks of `D` bytes. Chunk `k` (counted across the whole frame) is the payload
   of the frame's `k`-th data packet. The last chunk is zero-padded to `D`.
3. `lastPayloadLen = len(F) mod D`, or `D` if that is 0.

**Reassembly:** collect data packets 0..N−1 of the frame in frame order (FEC block by block, shard index within a
block). Concatenate their payloads, cut the result to `(N−1)·D + lastPayloadLen` bytes, read and strip the 8-byte frame
header, and pass the rest to the decoder as one access unit. **The trailing padding must be removed for every codec**
(AV1 decoders reject it).

## [V-5] Forward error correction

### V-5.1 Block split (host algorithm)

Inputs: `N` packets of `B` bytes, the host FEC percentage `F%` (setting `fec_percentage`, default 20, range 1–255),
and the client's `minRequiredFecPackets` (ANNOUNCE).

1. `maxData = floor(255 × 100 / (100 + F%))` (212 at 20 %). This keeps data plus parity ≤ 255 shards per block.
2. `blocks = ceil(N / maxData)`. If `blocks > 4`, **FEC is turned off for this frame** (`F% = 0`, no parity) and
   `blocks = 4`.
3. `A = ceil( floor(N·B / blocks) / B )`. Blocks `0..blocks−2` hold `A` data packets each. The last block holds the
   remainder, `N − (blocks−1)·A`.
4. For each block with `d` data packets:
   - `p = ceil(d × F% / 100)`;
   - if `F% ≠ 0` and `p < minRequiredFecPackets`: `p = minRequiredFecPackets` and the block's reported percentage
     becomes `floor(100 × p / d)`;
   - the block has `d + p` shards: indices `0..d−1` are data, `d..d+p−1` are parity.
5. Shard indices must stay below 1024 (a 10-bit field). The host logs an error for frames that break this, and such
   frames cannot be recovered.

The client learns `d` and the percentage from `fecInfo`. Compute `p` as `ceil(d × pct / 100)`. When the host raised
`p` to the minimum, this formula reproduces it for every `d ≤ 100`. For robustness, also track the highest shard index
seen in the block.

### V-5.2 Sending order

Block by block, shard index ascending (data then parity). RTP sequence numbers increase by one per shard across blocks
and frames. Packets are paced at about 80 % of 1 Gbit/s, in bursts of at most 64 packets and 64 KiB. Recommendation:
set the client's UDP receive buffer to at least 4 MiB (8 MiB or more at 4K).

### V-5.3 What the parity covers

For each block, Reed-Solomon parity is computed over the `d` data packets, each taken as a **whole `B`-byte unit**
(RTP area, video header and payload). It is computed **before** the host fills in the final RTP and some header
fields. After encoding, the host overwrites the RTP header (first byte, sequence, timestamp), `multiFecBlocks`,
`frameIndex` and `fecInfo` on every shard, including parity. Consequences for the client:

- **Run RS decoding only on byte offsets `[16 + H, B)`**, the payload region, which is unmodified.
- Rebuild the header of a recovered data packet yourself: frame index, sequence = first sequence of the block + shard
  index, and the flags from its position.
- On parity packets, ignore every header field except RTP sequence and timestamp, `frameIndex`, `multiFecBlocks` and
  `fecInfo`.

### V-5.4 The code (`UNRESOLVED U-6`)

What is known:
- It is a systematic Reed-Solomon erasure code over GF(2^8) applied byte-wise. For every byte offset `j` in the
  payload region, `parity_i[j] = Σ_k M_{d,p}[i][k] · data_k[j]` (GF(2^8) arithmetic) for `i = 0..p−1`. Data shards are
  sent unmodified.
- At most 255 total shards per block (`d + p ≤ 255`).
- Any `d` of the `d + p` shards recover the block (MDS property, `VERIFY`).

Unknown: the field's reduction polynomial and the construction of `M_{d,p}` (the host uses the "nanors" library, which
Sunshine vendors inside the moonlight-common-c directory tree).

### V-5.5 How to settle U-6

1. **Preferred, legal decision L-1:** nanors is a separate MIT-licensed project, not Moonlight code. If legal approves
   reading its upstream repository, the generator construction can be documented here directly.
2. **Empirical:** capture blocks with no loss and decrypt them if needed. For each candidate primitive polynomial of
   degree 8 (start with `0x11D`, the most common), solve `M_{d,p}` from the payload-region bytes by Gaussian
   elimination over GF(2^8). There are hundreds of equations per unknown, so only the right polynomial gives a
   consistent solution. Repeat for many `(d, p)` and fit a known construction (Vandermonde-derived systematic matrix
   or Cauchy matrix). Check the result by recovering deliberately dropped shards.
3. Until it is settled, the client can run with FEC recovery disabled: it requests an IDR or RFI on any data loss.

## [V-6] Video encryption (`ENC_VIDEO` enabled)

The host encrypts **each whole `B`-byte packet** (after all headers are final) and adds a 32-byte prefix:

| Offset | Size | Endian | Field |
|---|---|---|---|
| 0 | 12 | — | `iv`: the nonce used for this packet |
| 12 | 4 | LE | `frameNumber`: same value as `frameIndex`, readable without decrypting |
| 16 | 16 | — | `tag`: AES-GCM tag |
| 32 | `B` | — | ciphertext of the packet laid out as in [V-3.1] |

- Algorithm: **AES-128-GCM**, key = `rikey`, no AAD, 16-byte tag.
- Nonce construction (the host's): bytes 0..7 = a 64-bit packet counter, **little-endian**, starting at 0 for the
  session and incremented for every packet (data and parity). Bytes 8..10 = `00`. Byte 11 = `'V'` (0x56). The client
  decrypts with the nonce carried in the packet. It should reject a packet whose byte 11 is not `0x56`, and may track
  the counter to detect replays.
- The datagram length is `B + 32`. The RTP header is encrypted too, so decrypt before reading sequence numbers.
- A packet that fails authentication must be dropped, never decoded.

## [V-7] Codec bitstreams

- Codec chosen by ANNOUNCE `bitStreamFormat`: 0 = H.264, 1 = HEVC, 2 = AV1. The HEVC and AV1 markers in DESCRIBE
  ([02 §4](02-rtsp.md)) tell you which are available.
- **H.264 / HEVC:** Annex-B byte stream (start-code-prefixed NAL units), one access unit per frame (`VERIFY`).
  Parameter sets (SPS/PPS, plus VPS for HEVC) are in-band on IDR frames. The host may rewrite SPS/VPS (VUI) before
  sending. The client just feeds what it receives.
- **AV1:** OBU stream (low-overhead bitstream format), one temporal unit per frame (`VERIFY`), sequence header on
  keyframes.
- Profile, bit depth and chroma format follow ANNOUNCE (`dynamicRangeMode`, `chromaSamplingType`) and the host's
  probed capabilities. With `dynamicRangeMode=1` on an HDR host display, the stream is BT.2020 PQ and HDR metadata
  arrives on the control stream ([05 §C-4.7](05-control.md)).
- **The first frame of a session is an IDR.** With static content the host still encodes at a minimum rate:
  the host's `minimum_fps_target` setting if one is configured, otherwise `fps / 2`. A lack of frames therefore means a
  stalled stream.

## [V-8] Loss handling, IDR and reference-frame invalidation (client duties)

The host never retransmits. On a frame that cannot be recovered (more shards lost in some block than its parity count,
or a frame that never completed):

1. **If DESCRIBE contained `x-nv-video[0].refPicInvalidation:1`:** send *Invalidate Reference Frames*
   ([05 §C-4.3](05-control.md)) with `firstFrame` = the first lost `frameIndex` and `lastFrame` = the last lost or not
   yet decodable `frameIndex`. The host extends `lastFrame` to the last frame it has encoded and invalidates those
   references. Its next frame has `frameType = 5`; resume decoding there. If the range is at least as large as the
   encoder's reference buffer, if `lastFrame < firstFrame`, or if the encoder fails, the host sends an IDR instead
   (`frameType = 2`). A request that falls entirely inside the range handled last time is ignored, so do not repeat
   requests for the same loss.
2. **Otherwise**, or as a fallback after about 1 s without a type-5 or type-2 frame: send *Request IDR*
   ([05 §C-4.4](05-control.md)), discard frames until `frameType = 2`, then resume.
3. *Loss statistics* ([05 §C-4.5](05-control.md)) are only logged by the host. They are optional and useful for
   diagnostics.

Frame-loss detection: within a frame, use RTP sequence numbers and shard indices. Across frames, a gap in
`frameIndex` (+1 per frame) means whole frames are missing.

## Provenance

See [provenance.md](provenance.md) §03.

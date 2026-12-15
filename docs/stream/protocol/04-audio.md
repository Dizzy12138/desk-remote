# 04: Audio stream

## [A-1] Port and direction

UDP, one-way host→client. The host sends from its audio port (`SETUP streamid=audio` → `server_port`, default
`P+11` = 48000) to the source endpoint of the first valid audio ping.

## [A-2] Ping

Identical to video ([03 §V-2](03-video.md)): the same 16-character `X-SS-Ping-Payload` and the same packet format,
sent from the client's audio socket to `host:audioPort` after the ANNOUNCE response. The host waits up to 10 s for
the first valid ping, then starts capture. Keep pinging until audio arrives, then every few seconds as a NAT
keep-alive.

## [A-3] Opus configuration

- Codec: Opus multistream, **48 000 Hz**, application "restricted low delay", **constant bitrate** (VBR off).
- Frame duration = ANNOUNCE `x-nv-aqos.packetDuration` (default **5 ms**), so a frame is `48 × packetDuration`
  samples per channel. **Exactly one Opus multistream packet per RTP packet.**

### A-3.1 Built-in configurations

| Config | Selected when | Channels | Streams | Coupled | Encoder mapping | Bitrate (total) |
|---|---|---|---|---|---|---|
| Stereo | 2 ch, normal quality | 2 | 1 | 1 | 0 1 | 96 kbit/s |
| Stereo HQ | 2 ch, high quality | 2 | 1 | 1 | 0 1 | 512 kbit/s |
| 5.1 | 6 ch, normal | 6 | 4 | 2 | 0 1 2 3 4 5 | 256 kbit/s |
| 5.1 HQ | 6 ch, high | 6 | 6 | 0 | 0 1 2 3 4 5 | 1536 kbit/s |
| 7.1 | 8 ch, normal | 8 | 5 | 3 | 0 1 2 3 4 5 6 7 | 450 kbit/s |
| 7.1 HQ | 8 ch, high | 8 | 8 | 0 | 0 1 2 3 4 5 6 7 | 2048 kbit/s |

The quality choice is described in [02 §5.3](02-rtsp.md): for stereo it depends on the ANNOUNCE `Host` header,
otherwise on `AudioQuality`. Any `numChannels` other than 2, 6 or 8 falls back to normal stereo.

**Host channel order** (the order of the PCM channels fed to the encoder) is:
`0 FL, 1 FR, 2 FC, 3 LFE, 4 BL (back/rear left), 5 BR, 6 SL (side left), 7 SR`. Because the encoder mapping is
the identity, **a client decoder built with (channels, streams, coupled) from the table and the identity mapping
`0..channels−1` outputs channels in the host order above**. `VERIFY` with a per-channel test tone.

### A-3.2 Layouts advertised in DESCRIBE

DESCRIBE lists one `a=fmtp:97 surround-params=<digits>` line per configuration, in table order. Each value is
`<channels><streams><coupled><mapping…>`, one decimal digit each:

| Config | Advertised value |
|---|---|
| Stereo | `21101` |
| Stereo HQ | `21101` |
| 5.1 | `642012453` |
| 5.1 HQ | `660012345` |
| 7.1 | `85301245367` |
| 7.1 HQ | `88001234567` |

For the two normal-quality surround layouts, the advertised mapping has entries 3..5 rotated (`3 4 5` → `4 5 3`)
compared with the encoder's identity mapping. A decoder that used the advertised mapping would output
`FL FR FC BL BR LFE (SL SR)`. **The identity mapping gives host order directly**, and this spec recommends it. The
advertised lines are informational. If the launch carried `surroundParams`, that value is listed twice before the
six defaults.

### A-3.3 Custom layout (`surroundParams` launch parameter)

`surroundParams` = `C N M` followed by `C` mapping digits (all single decimal digits). It is accepted only when:
`C ∈ {6, 8}`, `C` equals ANNOUNCE `numChannels`, `N + M = C`, the string length is `C + 3`, and every mapping digit is
`< C`. If accepted, the encoder uses `C` channels, `N` streams, `M` coupled streams and that mapping table, with standard
Opus channel-mapping-table semantics (RFC 7845 §5.1.1). The bitrate stays that of the built-in configuration chosen
by channel count and quality. The host also passes the same table to its audio capture, which arranges the captured PCM so that (on
Linux hosts) PCM channel `i` carries speaker `mapping[i]`. The net effect is that coded channel `c` carries host
speaker `c`. A decoder with the same `C, N, M` and the **identity** table should therefore output host order.
`VERIFY` on each host OS with per-channel test tones before offering custom layouts. If the value is rejected, the built-in
configuration is used without any error.

## [A-4] Data packets

| Offset | Size | Endian | Field | Value |
|---|---|---|---|---|
| 0 | 1 | — | V/P/X/CC | `0x80` |
| 1 | 1 | — | M/PT | `97` (`0x61`) |
| 2 | 2 | BE | sequence | Data packet counter, starting at 0 for the session, +1 per data packet, wrapping at 2^16 |
| 4 | 4 | BE | timestamp | Starts at 0 and increases by `packetDuration` per data packet. **The unit is milliseconds, not 48 kHz ticks** |
| 8 | 4 | — | SSRC | `0` |
| 12 | n | — | payload | One Opus multistream packet, or its AES-CBC ciphertext ([A-6]) |

The RTP header layout is assumed to be the RFC 3550 fixed header (`UNRESOLVED U-4`, shared with video). Audio uses
none of the video's 4 reserved bytes: the payload starts immediately after the RTP header. Confirm with a capture.

The timestamp advances by one frame per packet, not by wall-clock time. If the host stops sending during silence
(possible when `continuousAudio=0`; behaviour depends on the platform), the timestamps on either side of the gap are
still consecutive. Treat a long silence as a gap and re-sync your jitter buffer.

## [A-5] Audio FEC

### A-5.1 Block structure

- Fixed Reed-Solomon (4 data + 2 parity). The host masks sequence numbers to multiples of the data shard count, which
  implies a power of two, and installs an 8-byte parity matrix: 2 × 4 = 8 coefficients. Mark these counts `VERIFY`.
- Block `k` holds the data packets with sequence numbers `4k, 4k+1, 4k+2, 4k+3`. The session starts at 0 and 2^16 is
  divisible by 4, so blocks always align.
- Right after sending data packet `4k+3`, the host sends **two FEC packets**.
- The data shards are the four **payloads as sent** (after encryption, when audio encryption is on). The shard length
  used for parity is the length of the **last** packet of the block. With CBR Opus and a fixed frame duration every
  payload in a block has the same length (`VERIFY`). Use FEC only when the parity length equals the lengths of the
  data payloads you received for that block.

### A-5.2 FEC packet layout

| Offset | Size | Field | Value |
|---|---|---|---|
| 0 | 12 | RTP header | V/P/X/CC `0x80`. PT **`127`**. Sequence = `4k + 4 + i` for parity shard `i ∈ {0, 1}`. Timestamp `0`. SSRC `0` |
| 12 | F | FEC header | Fields below (`UNRESOLVED U-8`: order and total size `F`, expected 12) |
| 12+F | n | parity shard `i` | `n` bytes |

FEC header fields:

| Field | Size | Value |
|---|---|---|
| `fecShardIndex` | u8 | `0` or `1` |
| `payloadType` | u8 | `97` |
| `baseSequenceNumber` | u16 BE | `4k`: sequence of the block's first data packet |
| `baseTimestamp` | u32 BE | Timestamp of the block's first data packet |
| `ssrc` | u32 | `0` |

**Test U-8:** capture FEC packets (PT 127). Locate `0x61` (97), the BE value `4k`, the BE base timestamp and the 0/1
shard index. Their offsets give the layout. `F` = datagram length − 12 − (data payload length of the block).

**Sequence number collision:** the FEC packets reuse sequence numbers `4k+4` and `4k+5`, which the next block's first
two data packets also use. Always tell FEC from data by **payload type** (127 vs 97) before interpreting the
sequence number.

### A-5.3 The code (`UNRESOLVED U-7`, partly known)

The parity coefficients are fixed by the host and therefore known:

```
coefficients (in host order) = 77 40 38 0E C7 A7 0D 6C   (hex)
```

Most likely orientation (row-major, 2 rows × 4 columns, `VERIFY`), with GF(2^8) arithmetic applied per byte offset `j`:

```
parity0[j] = 77·d0[j] ⊕ 40·d1[j] ⊕ 38·d2[j] ⊕ 0E·d3[j]
parity1[j] = C7·d0[j] ⊕ A7·d1[j] ⊕ 0D·d2[j] ⊕ 6C·d3[j]
```

Here `dN` is the payload of data packet `4k+N`, `·` is GF(2^8) multiplication, and `⊕` is XOR. Still unknown: the
field's reduction polynomial (it must be the one used by the video code, U-6) and whether the coefficient list is
row-major or column-major. **Test:** with captured complete blocks, evaluate both orientations under each candidate
polynomial (start with `0x11D`). Exactly one combination reproduces every parity byte. Recovering up to two lost data
packets is then a 2×2 (or smaller) solve over GF(2^8).

## [A-6] Audio encryption (`ENC_AUDIO` enabled)

- Enabled when ANNOUNCE `x-ss-general.encryptionEnabled` includes `ENC_AUDIO`, or when the legacy
  `x-nv-general.featureFlags` has bit `0x20`.
- Algorithm: **AES-128-CBC with PKCS#7 padding**, key = `rikey`.
- IV (16 bytes) for data packet sequence `s`: bytes 0..3 = **BE u32 of `(rikeyid + s) mod 2^32`**, bytes 4..15 =
  `00`. Here `rikeyid` is the launch parameter taken as a 32-bit two's-complement value, and `s` is the 16-bit RTP
  sequence number of that packet.
- Ciphertext length = `16 × (floor(len / 16) + 1)`, always 1..16 bytes longer than the Opus packet.
- The client decrypts each data payload (or each recovered one, using the IV of its sequence number), strips the
  PKCS#7 padding, and decodes. FEC packets themselves are not encrypted. They protect the ciphertexts.

## [A-7] What the host expects back

Nothing on the audio socket except the initial pings (and optional keep-alive pings). Audio does not depend on
control-stream feedback. The host plays audio locally as well when `localAudioPlayMode=1`.

## Provenance

See [provenance.md](provenance.md) §04.

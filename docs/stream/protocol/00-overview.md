# Desk Stream wire protocol: overview and index

Status: draft 1, written by the specification team. Target host: **Sunshine at commit `63d35f70`**
(release `v2026.914.233613`). This is the only document set the client implementation team may use.
Do not consult Sunshine or any Moonlight source code. Ask the specification team about anything that
is missing, or settle it with the empirical tests named here.

## 1. Conventions

- **Offsets and sizes** are in bytes. "u8/u16/u32/u64" are unsigned, "i16/i32/i64" are two's-complement signed.
  "f32" is IEEE-754 binary32.
- **Endianness** is given for every multi-byte field: **BE** = big-endian (network order), **LE** = little-endian.
  Sunshine writes many fields in host order without converting them. All Sunshine builds we ship run on little-endian
  CPUs (x86-64, arm64), so those fields are documented as LE.
- **Hex strings** in HTTP parameters and responses encode bytes in natural order (first byte first). Sunshine emits
  upper-case hex, accepts either case, and skips characters that are not hex digits.
- `P` is the configured **base port**, default **47989**.
- Tags:
  - **`UNRESOLVED`**: the fact could not be determined from Sunshine's own source, usually because it is defined in a
    header that the clean-room rules forbid us to read. Each item carries what *is* known and a test to settle it.
  - **`VERIFY`**: derived by reasoning from Sunshine's behaviour. Probably right, but confirm it with the named test
    before relying on it.
- Section ids such as `[V-4]` are stable so that issues and tests can refer to them.

## 2. Ports (defaults; all are offsets from `P`)

| Offset | Default | Proto | Role | Spec |
|---|---|---|---|---|
| `P+0` | 47989 | TCP | "nvhttp" plain HTTP: `serverinfo`, PIN pairing | [01](01-pairing-http.md) |
| `P-5` | 47984 | TCP | "nvhttp" HTTPS with mutual TLS: `serverinfo`, `applist`, `appasset`, `launch`, `resume`, `cancel`, `pair` (paired clients only) | [01](01-pairing-http.md) |
| `P+1` | 47990 | TCP | Sunshine web UI and admin REST API (HTTPS + Basic auth). Not used by the client; the operator enters PINs here | [01 §5](01-pairing-http.md) |
| `P+21` | 48010 | TCP | RTSP session setup (plaintext or encrypted framing) | [02](02-rtsp.md) |
| `P+9` | 47998 | UDP | Video stream | [03](03-video.md) |
| `P+10` | 47999 | UDP | Control stream (ENet reliable UDP) | [05](05-control.md) |
| `P+11` | 48000 | UDP | Audio stream | [04](04-audio.md) |

The client only needs `P` up front. `serverinfo` reports the HTTPS port (`HttpsPort`), the `launch`
response reports the RTSP URL, and the RTSP `SETUP` responses report the video, control and audio ports.

Discovery: Sunshine advertises the mDNS/DNS-SD service type **`_nvstream._tcp`** (domain `local`) on port
`P+0`, with instance name "Sunshine" (renamed if names collide). It also requests UPnP port mappings for
all of the ports above except the web UI.

## 3. Sequence from discovery to first frame

```mermaid
sequenceDiagram
    autonumber
    participant C as Client
    participant H as nvhttp (P / P-5)
    participant O as Operator (web UI P+1)
    participant R as RTSP (P+21, TCP)
    participant V as Video (P+9, UDP)
    participant A as Audio (P+11, UDP)
    participant K as Control (P+10, ENet)

    C->>H: (mDNS _nvstream._tcp) GET http://host:P/serverinfo
    H-->>C: XML: appversion, GfeVersion, HttpsPort, codecs, PairStatus=0
    Note over C,H: Pairing, once per client certificate (01 §3)
    C->>H: GET /pair?phrase=getservercert&salt&clientcert&devicename&uniqueid
    O->>H: operator enters the 4-digit PIN shown by the client (POST /api/pin)
    H-->>C: plaincert (server cert PEM, hex)
    C->>H: GET /pair?clientchallenge=…
    H-->>C: challengeresponse
    C->>H: GET /pair?serverchallengeresp=…
    H-->>C: pairingsecret
    C->>H: GET /pair?clientpairingsecret=…
    H-->>C: paired=1
    C->>H: GET https://host:P-5/pair?phrase=pairchallenge (mutual TLS)
    H-->>C: paired=1
    Note over C,H: Every session after that (mutual TLS on P-5)
    C->>H: GET /serverinfo, /applist
    C->>H: GET /launch?appid&mode&rikey&rikeyid&localAudioPlayMode&corever=1…
    H-->>C: sessionUrl0 = rtspenc://addr:48010, gamesession=1
    Note over C,R: Within ping_timeout (10 s): one TCP connection per request
    C->>R: OPTIONS
    C->>R: DESCRIBE → SDP: featureFlags, encryptionSupported/Requested, codecs, surround
    C->>R: SETUP streamid=audio → Transport server_port, X-SS-Ping-Payload
    C->>R: SETUP streamid=video → Transport server_port, X-SS-Ping-Payload
    C->>R: SETUP streamid=control → Transport server_port, X-SS-Connect-Data
    C->>R: ANNOUNCE (SDP with x-nv-*/x-ss-*/x-ml-* stream parameters) → stream session starts
    C->>R: PLAY
    C->>K: ENet connect (connect data = X-SS-Connect-Data)
    C->>V: UDP ping (payload = X-SS-Ping-Payload), repeated
    C->>A: UDP ping (same payload), repeated
    K-->>C: (optional) HDR mode message
    V-->>C: RTP/FEC packets of frame 1 (IDR)
    A-->>C: RTP Opus packets + FEC packets
    loop while streaming
        C->>K: periodic ping, loss stats, input, IDR/RFI requests (encrypted)
        K-->>C: rumble/LED/motion/HDR/termination (encrypted)
    end
```

Timing rules that bound this sequence are collected in [07 §1](07-lifecycle.md).

## 4. Index

| File | Contents |
|---|---|
| [01-pairing-http.md](01-pairing-http.md) | Ports, TLS, XML conventions, `serverinfo`, the full PIN pairing handshake and its cryptography, `applist`, `appasset`, `launch`/`resume`/`cancel`, how unpaired or unknown clients are treated |
| [02-rtsp.md](02-rtsp.md) | RTSP transport and framing (including encrypted RTSP), each request in order, the DESCRIBE attributes the server emits, every ANNOUNCE attribute the server reads, the ping payload and connect data |
| [03-video.md](03-video.md) | Video UDP ping, datagram layout, RTP and per-packet header, frame header, packetisation, FEC blocks and Reed-Solomon, AES-GCM video encryption, bitstream format, IDR and reference-frame invalidation |
| [04-audio.md](04-audio.md) | Audio ping, RTP layout, Opus configurations and surround mappings, audio FEC, AES-CBC audio encryption |
| [05-control.md](05-control.md) | ENet control channel, message ids and payloads in both directions, the encrypted control envelope, keep-alive and timeouts, termination codes |
| [06-input.md](06-input.md) | Input packet framing, the input types the server accepts and their fields, keyboard semantics (Windows VK codes), mouse, scroll, text, touch, pen, controllers |
| [07-lifecycle.md](07-lifecycle.md) | Session lifecycle, timeouts, quit/resume/cancel, concurrent-client rules, error codes, **version strings and feature gating (what the client must advertise)** |
| [provenance.md](provenance.md) | Sunshine files and functions each section was derived from, and the moonlight-common-c inclusion boundary |

## 5. Master list of open items

These are the items an implementation can only build after an empirical test, or after a legal decision on the
two permissively licensed libraries (see L-1 and L-2). Each one is described where it is used.

| Id | Item | Where | How to settle it |
|---|---|---|---|
| U-1 | Numeric bit values of the codec-support flags in `ServerCodecModeSupport` | 01 §2.2 | Toggle `hevc_mode`/`av1_mode` on a test host and diff the value |
| U-2 | Numeric values of the three encryption flag bits (control-v2, video, audio) | 02 §4.2 | Derivable from DESCRIBE under the three `lan_encryption_mode` settings (procedure in 02 §4.2) |
| U-3 | Numeric value of the "session id v1" bit in `x-ml-general.featureFlags` | 02 §6, 07 §6 | See 02 §6 for a safe workaround. Can also be settled by observing whether address-based matching still happens |
| U-4 | Exact RTP header layout (believed RFC 3550, 12 bytes) and the value of the "extension" flag | 03 §V-3 | Capture video packets |
| U-5 | Field order and size of the per-packet video header, and the values of its three flag bits | 03 §V-3.3 | Capture; match the known field values (03 §V-3.3 lists them) |
| U-6 | Reed-Solomon generator matrix and GF(2^8) polynomial used for **video** FEC | 03 §V-5.4 | Legal decision L-1, or solve from captured shards (03 §V-5.5) |
| U-7 | GF(2^8) polynomial and matrix orientation for **audio** FEC (the coefficients themselves are known) | 04 §A-5 | Capture; test candidate polynomials |
| U-8 | Layout of the audio FEC header | 04 §A-5.2 | Capture; the known field values are listed |
| U-9 | Exact size and layout of the "v2" UDP ping packet | 03 §V-2 | Send the variant in 03 §V-2 and watch Sunshine's debug log for `Received ping [v2]` |
| U-10 | Layout of the HDR metadata block | 05 §C-4.7 | Capture the HDR message (its length is on the wire) |
| U-11 | All input "magic" type codes, the per-type packet layouts, and enum values (mouse buttons, modifier bits, touch event types and so on) | 06 | 06 §1.4 lists three discovery methods. Needs one capture of a reference client, or inspection of the Sunshine binary |
| U-12 | Whether Sunshine's bundled ENet fork is wire-compatible with upstream ENet 1.3.x | 05 §C-1 | Connect stock upstream ENet to port P+10 |
| U-13 | RTSP text grammar details accepted by the bundled RTSP parser (header-name case, line endings) | 02 §1 | Integration test with the request templates in 02 |
| L-1 | Legal: may the implementation team read **nanors** (MIT, a stand-alone RS library that Sunshine vendors *inside* the moonlight-common-c tree)? That would settle U-6 and U-7 at once | 03 §V-5 | Legal review |
| L-2 | Legal: may we use upstream **ENet** (MIT) as the control-channel library? This spec assumes yes | 05 §C-1 | Legal review |

**Bootstrapping note.** Every server→client layout (U-4, U-5, U-8, U-10) can be settled by our own
client once it can complete RTSP and send pings. Those steps need only facts that this spec already
gives. Only the client→server input layouts (U-11) need an outside reference, and none of them are
needed for video to flow.

## 6. Global security notes for implementers

- Treat everything received from the host as untrusted input: XML, RTSP, and every UDP or ENet payload.
- One 16-byte key, `rikey`, is chosen by the client for each launch or resume. It keys AES-128-GCM for RTSP,
  the control stream and video, and AES-128-CBC for audio. Generate a fresh random key for every
  `launch`/`resume` and never reuse one.
- The nonce formats in this spec keep each direction and stream apart through fixed bytes, as described in
  NIST SP 800-38D §8.2.1. Never send two messages with the same sequence number under one key.

## Provenance

See [provenance.md](provenance.md) §00.

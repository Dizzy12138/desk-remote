# 01: Discovery, pairing and app control over HTTP/HTTPS ("nvhttp")

## 1. Transport

### 1.1 Two listeners

| Listener | Port | Routes (all `GET`) |
|---|---|---|
| Plain HTTP/1.1 | `P+0` (47989) | `/serverinfo`, `/pair` |
| HTTPS/1.1 | `P-5` (47984) | `/serverinfo`, `/pair`, `/applist`, `/appasset`, `/launch`, `/resume`, `/cancel` |

- Path matching is exact (`^/serverinfo$` and so on). Any other path or method returns an XML body with
  `status_code="404"`.
- Query parameter **names are case-insensitive**. Values are taken verbatim after URL decoding.
- Every response sets `Connection: close` semantics: the server closes the connection after the response.
  Use one request per connection.
- **The HTTP status line is always `200 OK`.** The real result is the `status_code` attribute of the XML root
  element. The one exception is `/appasset`, which returns a PNG.
- The server makes **no client-version checks** on these endpoints.

### 1.2 TLS on the HTTPS listener

- TLS 1.2 or later. TLS 1.0 and 1.1 are disabled. Cipher suites are left at the OpenSSL defaults.
- **Server certificate:** self-signed X.509 v3, RSA-2048, SHA-256 signature, subject and issuer
  `CN=Sunshine Gamestream Host`, valid for 20 years from creation, random 159-bit serial. The operator can replace
  these files, so the client must not depend on these attributes. **The client must pin the exact certificate
  received during pairing** (`plaincert`, §3) and must not do hostname or CA validation.
- **Mutual TLS is mandatory.** The server requests a client certificate and fails the handshake if none is sent
  (`VERIFY`: expect a TLS alert rather than an HTTP response).
- After the handshake the server accepts the client certificate only if **all** of these hold:
  1. It verifies against a trust store that holds exactly one paired certificate, checked against each paired
     certificate in turn ("partial chain" allowed). **Not-yet-valid and expired certificates are accepted on
     purpose.**
  2. It is byte-for-byte the same certificate (X.509 compare) as **exactly one** stored paired certificate.
  3. That paired entry is **enabled**. The operator can disable a client in the web UI without unpairing it.
- If any check fails, the server **still completes TLS**. It ignores the request and answers with:

  ```xml
  <root status_code="401" query="/the/path" status_message="The client is not authorized. Certificate verification failed."/>
  ```

  An unpaired client therefore gets 401 on every HTTPS path.
- **Client identity after pairing is the TLS client certificate alone.** The `uniqueid` query parameter is not used for
  authorisation. The friendly name stored with the certificate (set by the operator at PIN entry) is the client name
  Sunshine uses in its logs and app environment.

### 1.3 XML conventions

Responses are produced by an XML property-tree writer:

```
<?xml version="1.0" encoding="utf-8"?>
<root status_code="200">…child elements…</root>
```

- Attributes on `root`: `status_code` (integer, always present), `status_message` (text, on errors), and `query`
  (on 401 only).
- Child elements hold text values. Booleans are written as `0`/`1`.
- Whitespace and pretty-printing are not guaranteed. Use a real XML parser.
- `status_code` can be a negative number (see §6.3).

## 2. `GET /serverinfo` (HTTP or HTTPS)

### 2.1 Request

Parameters are optional. Over HTTPS, if a `uniqueid` parameter is present, `PairStatus` is reported as `1`.
Over HTTP, `PairStatus` is always `0`. Clients typically send `uniqueid=<client id>&uuid=<random>`, and the
server ignores both apart from the `PairStatus` rule.

### 2.2 Response fields (`status_code="200"`)

| Element | Value |
|---|---|
| `hostname` | Configured host name (`sunshine_name`) |
| `appversion` | **`7.1.431.-1`**: the GameStream protocol version emulated. The negative 4th component marks the host as Sunshine |
| `GfeVersion` | **`3.23.0.74`** |
| `uniqueid` | Server UUID (persistent, generated on first run) |
| `HttpsPort` | Mapped HTTPS port (`P-5`) |
| `ExternalPort` | Mapped HTTP port (`P+0`) |
| `MaxLumaPixelsHEVC` | `1869449984` if HEVC is available, else `0` |
| `mac` | Over HTTPS: MAC address of the interface the request arrived on. Over HTTP: `00:00:00:00:00:00` (placeholder, ignore it) |
| `LocalIP` | Local address the request arrived on. For a native (non-v4-mapped) IPv6 connection it is the literal `127.0.0.1` placeholder, which must be ignored |
| `ServerCodecModeSupport` | u32 bit mask of supported codec profiles, see below |
| `ExternalIP` | Present only if the operator configured one |
| `PairStatus` | See §2.1 |
| `currentgame` | App id of the running app, `0` if none |
| `state` | `SUNSHINE_SERVER_BUSY` if an app is running (`currentgame > 0`), else `SUNSHINE_SERVER_FREE` |

`ServerCodecModeSupport` is the OR of these capability flags. H.264 is always set. The others depend on the
encoder probe:

| Flag (neutral name) | Set when |
|---|---|
| H264 | always |
| H264_HIGH8_444 | H.264 4:4:4 supported by the probed encoder |
| HEVC | HEVC mode ≥ 2 |
| HEVC_REXT8_444 | HEVC available and HEVC 4:4:4 probed OK |
| HEVC_MAIN10 | HEVC mode 3 or 5 |
| HEVC_REXT10_444 | HEVC mode 4 or 5 and HEVC 4:4:4 probed OK |
| AV1_MAIN8 | AV1 mode ≥ 2 |
| AV1_HIGH8_444 | AV1 available and AV1 4:4:4 probed OK |
| AV1_MAIN10 | AV1 mode 3 or 5 |
| AV1_HIGH10_444 | AV1 mode 4 or 5 and AV1 4:4:4 probed OK |

`UNRESOLVED U-1`: the numeric bit value of each flag is defined in a forbidden header. Known facts: it is a 32-bit
mask, and H264 is a bit that is always set. **Test:** on a test host, set `hevc_mode` and `av1_mode` to each value in
turn (and use a GPU with or without 4:4:4) and diff the reported integer. Until then, decide codec support from the
two RTSP DESCRIBE markers ([02 §4.3](02-rtsp.md)), which are unambiguous for HEVC and AV1, and request 4:4:4 or
10-bit only when the user opts in.

## 3. PIN pairing (`GET /pair`)

### 3.1 Overview

Pairing registers the client's self-signed certificate with the host. The **client** generates the 4-digit PIN and
shows it to the user. The **operator** types it into Sunshine's web UI. Both sides derive an AES key from the PIN,
then prove knowledge of it to each other and exchange signed secrets. All phases except the final check run over
**plain HTTP on `P+0`**. HTTPS is not possible yet, because the client certificate is not trusted.

Every request carries `uniqueid=<client id>`. It is any stable string that identifies the pairing attempt.
The server keys its pairing session table by it. Missing `uniqueid` → `status_code=400`
"Missing uniqueid parameter".

### 3.2 Client prerequisites

- **Client certificate:** a self-signed X.509 certificate, PEM-encoded. Recommended: RSA-2048 key, SHA-256 signature,
  long validity (expiry is not enforced). The server uses the certificate's **signature value**: the raw bytes of the
  `signatureValue` BIT STRING, which is 256 bytes for RSA-2048. Any key type that OpenSSL can verify with SHA-256
  would work in principle. Only RSA is recommended (`VERIFY` before using anything else).
- **PIN:** exactly 4 ASCII decimal digits. The web UI rejects anything else.
- **Salt `S`:** 16 random bytes.
- **Pairing key:** `K = first 16 bytes of SHA-256( S ‖ PIN )`, where `PIN` is the 4 ASCII digit bytes.
- **Cipher for all pairing blobs:** AES-128 in **ECB mode, no padding**. Every plaintext below is a multiple of
  16 bytes.
- **Hash for this server version: SHA-256** for every hash below. Older GameStream hosts used SHA-1; this one never does.
- **Signatures:** RSA PKCS#1 v1.5 with SHA-256 (the OpenSSL default for RSA "digest-sign").

### 3.3 Phase 1: `getservercert` (long-poll)

Request (HTTP):

```
GET /pair?uniqueid=<id>&devicename=<name>&updateState=1&phrase=getservercert
         &salt=<hex(S), 32 hex chars>&clientcert=<hex(client certificate PEM text)>
```

- `salt`, `clientcert`, `devicename` are **all required**. If one is missing, the request fails without a clean
  XML reply (`VERIFY`; always send all three). `updateState` is ignored.
- Only the first 32 characters of `salt` are used.
- The server creates a pending pairing session. **The HTTP response is held open** until one of these happens:
  - the operator enters the PIN (§5) → success response below;
  - the operator cancels → `status_code=400`, `status_message="Pairing request cancelled by operator"`, `paired=0`;
  - **5 minutes** pass → `status_code=408`, `"Pairing session expired"`, `paired=0`.
- The request is rejected at once if a session with the same `uniqueid` is already pending (`409`, "A pairing
  session with this uniqueid already exists") or if 32 sessions are pending (`503`, "Too many pending pairing
  sessions").
- **Set the client's HTTP read timeout to at least 5 minutes** for this request.

On PIN entry the server derives `K` from the salt and the operator's PIN. If the salt is shorter than 32 hex
characters, the response is `400 "Salt too short"`. Otherwise:

```xml
<root status_code="200"><paired>1</paired><plaincert>HEX(server certificate PEM text)</plaincert></root>
```

The server cannot tell whether the operator typed the right PIN. A wrong PIN only shows up later (§3.6).

**Timing constraint after this response:** phases 2–4 must finish within **`ping_timeout` (default 10 s)** of the PIN
being entered. After that the server abandons the session and the web UI reports failure.

### 3.4 Phase 2: `clientchallenge`

Client:
1. Pick a random 16-byte **client challenge `CC`**.
2. Send `GET /pair?uniqueid=<id>&clientchallenge=<hex(AES-ECB-Encrypt(K, CC))>` (16 bytes → 32 hex chars).
   Clients usually also send `devicename` and `updateState`, which are ignored.

Server:
1. `CC' = AES-ECB-Decrypt(K, blob)`.
2. Pick a random 16-byte **server secret `SS`** and a random 16-byte **server challenge `SC`**.
3. `H_s = SHA-256( CC' ‖ serverCertSignature ‖ SS )`, where `serverCertSignature` is the signature value of the
   server certificate.
4. Reply:

```xml
<root status_code="200"><paired>1</paired><challengeresponse>HEX(AES-ECB-Encrypt(K, H_s ‖ SC))</challengeresponse></root>
```

The encrypted blob is 48 bytes: 32 for `H_s` and 16 for `SC`.

### 3.5 Phase 3: `serverchallengeresp`

Client:
1. Decrypt `challengeresponse` with `K` → `H_s` (32 bytes) ‖ `SC` (16 bytes). Keep `H_s` for §3.6.
2. Pick a random 16-byte **client secret `CS`**.
3. `H_c = SHA-256( SC ‖ clientCertSignature ‖ CS )`.
4. Send `GET /pair?uniqueid=<id>&serverchallengeresp=<hex(AES-ECB-Encrypt(K, H_c))>` (32 bytes).

Server stores the decrypted `H_c` and replies:

```xml
<root status_code="200"><pairingsecret>HEX(SS ‖ Sign_serverKey_SHA256(SS))</pairingsecret><paired>1</paired></root>
```

### 3.6 Phase 4: `clientpairingsecret`

Client verification. Abort pairing if either check fails:
1. Split `pairingsecret`: the first 16 bytes are `SS`, the rest is the signature.
   Verify the signature over `SS` with the public key of the pinned server certificate (RSA PKCS#1 v1.5, SHA-256).
2. Check `SHA-256( CC ‖ serverCertSignature ‖ SS ) == H_s`. This proves the server derived the same `K`,
   so the operator typed the right PIN and nobody is in the middle.

Then send:

```
GET /pair?uniqueid=<id>&clientpairingsecret=<hex(CS ‖ Sign_clientKey_SHA256(CS))>
```

Server:
- Requires more than 16 bytes. It splits off the first 16 as `CS`.
- Checks `SHA-256( SC ‖ clientCertSignature ‖ CS ) == stored H_c` and verifies the signature with the client
  certificate from phase 1.
- If both pass, the certificate is stored (in canonical PEM form, enabled, with the operator-entered name and a
  new per-client UUID).
- Reply: `<root status_code="200"><paired>1</paired></root>` on success. **On a hash or signature mismatch the reply
  is also `status_code="200"`, but with `<paired>0</paired>`.**

### 3.7 Phase 5: `pairchallenge` over HTTPS (confirmation)

```
GET https://host:P-5/pair?uniqueid=<id>&phrase=pairchallenge     (presenting the client certificate)
```

A paired, enabled certificate gets `<root status_code="200"><paired>1</paired></root>`. An unpaired one gets the 401
from §1.2. Note: **over plain HTTP the server returns `paired=1` for `pairchallenge` without any check.** Only the
HTTPS form proves anything.

### 3.8 Phase errors and ordering

- The server enforces the phase order `getservercert → clientchallenge → serverchallengeresp → clientpairingsecret`.
  A request out of order returns `status_code=400`, `paired=0`, and a message such as
  "Out of order call to clientchallenge", and it destroys the pairing session.
- If several phase parameters are present, the first match in this order is used: `clientchallenge`,
  `serverchallengeresp`, `clientpairingsecret`.
- No `phrase` and no phase parameter → `400 "Invalid pairing request"`. An unknown `uniqueid` →
  `400 "Invalid uniqueid"`.
- The session is removed after phase 4 (success or failure) and after any failure.

### 3.9 Unpairing

This version has **no unpair endpoint** on nvhttp. A `GET /unpair` returns the generic 404 XML. Clients are unpaired
or disabled only from the web UI or admin API (`/api/clients/unpair`, `/api/clients/update`). A client should treat
a 401 on HTTPS as "no longer paired" and offer to pair again.

## 4. Data model the client should persist

For each host: server `uniqueid`, the pinned server certificate (PEM), the last known addresses and ports, and its own
client certificate and private key. The same client certificate can be used with any number of hosts.

## 5. Operator side: PIN entry (web UI admin API, `P+1`, HTTPS)

Not part of the client protocol. It is documented because Desk Remote automates the host side.

- Authentication: HTTP Basic with the web UI credentials. Requests from address classes the configuration does not
  allow get `403`. With no credentials configured, requests are redirected to `/welcome`.
- Cross-site protection: a request with an `Origin` or `Referer` header that is not an allowed origin must carry an
  `X-CSRF-Token` header (or a `csrf_token` query parameter) obtained from `GET /api/csrf-token`. Requests with neither
  header (non-browser clients) skip this check.
- `GET /api/pin` → `{"pairings":[{"id":"<32 hex>","name":"<devicename>","address":"<ip>"}…]}`, listing pending
  `getservercert` requests that are still waiting for a PIN.
- `POST /api/pin` with body `{"pairing_id":"<32 hex>","pin":"NNNN","name":"<1..128 bytes>"}` and
  `Content-Type: application/json` → `{"status":true|false}`. The call returns after the client finishes phases 2–4
  (true) or after a failure or the 10 s timeout (false).
- `DELETE /api/pin` with body `{"pairing_id":…}` cancels a pending request (the client receives 400, §3.3).

## 6. App list and app control (HTTPS, paired clients only)

### 6.1 `GET /applist`

```xml
<root status_code="200">
  <App><IsHdrSupported>0|1</IsHdrSupported><AppTitle>(app name)</AppTitle><ID>(decimal id)</ID></App>
  …
</root>
```

- `ID` is a positive 31-bit decimal integer that stays stable for a given app name and cover image. Clients must treat
  it as opaque.
- `IsHdrSupported` is `1` when HEVC Main10 is available (HEVC mode ≥ 3), the same value for every app.

### 6.2 `GET /appasset?appid=<ID>[&AssetType=2&AssetIdx=0]`

Returns the cover image bytes with `Content-Type: image/png`. Only `appid` is read.

### 6.3 `GET /launch`

| Parameter | Req. | Format | Meaning |
|---|---|---|---|
| `appid` | **yes** | decimal | App id from `applist` |
| `rikey` | **yes** | 32 hex chars (16 bytes) | **Session AES-128 key.** Keys encrypted RTSP, the control stream (GCM), video (GCM) and audio (CBC). Fresh random value for each launch or resume |
| `rikeyid` | **yes** | decimal i32 (may be negative) | **Session key id.** Sets the audio IV base and the legacy input IV ([04 §A-6](04-audio.md), [05 §C-6](05-control.md)). Random value for each launch |
| `localAudioPlayMode` | **yes** | `0`/`1` | `1`: also play audio on the host's speakers |
| `mode` | no (default `0x0x0`) | `WIDTHxHEIGHTxFPS`, decimal integers | Requested display mode. Used to reconfigure the host display (when `sops=1` and the host is set up for it) and exported to the app as environment variables. **The encoded stream size comes from RTSP ANNOUNCE, not from here** |
| `uniqueid` | no | string | Logged and used as the input-session key if no client certificate is known |
| `sops` | no (0) | `0`/`1` | Allow the host to change its display resolution and refresh rate to `mode` |
| `hdrMode` | no (0) | `0`/`1` | Ask the host to switch its display to HDR |
| `surroundAudioInfo` | no (196610) | decimal u32 | Low 16 bits: channel count (2/6/8). High 16 bits: channel mask. The default `0x00030002` means stereo FL+FR |
| `surroundParams` | no | ASCII digits | Custom Opus multistream layout ([04 §A-3.3](04-audio.md)) |
| `continuousAudio` | no (0) | `0`/`1` | Keep sending audio packets during silence |
| `gcmap` | no (0) | decimal | Exported to the app environment only |
| `corever` | no (0) | decimal | **`≥ 1` enables encrypted RTSP** (scheme `rtspenc://`). **Modern clients must send `corever=1`** |
| others | no | | Ignored by this version (e.g. `additionalStates`, `remoteControllersBitmap`, `gcpersist`) |

Rules and responses:

- Any required parameter missing → `status_code=400`, `"Missing a required launch parameter"`, `<resume>0</resume>`.
- An app already running → `400`, `"An app is already running on this host"`. Use `/resume` instead.
- When no stream sessions are active, the server reconfigures the display and then probes the encoders again.
  If the probe fails → `503`, `"Failed to initialize video capture/encoding. Is a display connected and turned on?"`,
  `<gamesession>0</gamesession>`.
- The host's encryption policy for the client's address class is **mandatory** (LAN and WAN policies are
  configured separately), but `corever < 1` → `403`, `"Encryption is mandatory for this host but unsupported by the
  client"`.
- App start failure → `status_code` = the launcher's error code (`404` if the id is unknown, **`-1`** if a preparation
  command failed), `"Failed to start the specified application"`, `<gamesession>0</gamesession>`.
- Success:

```xml
<root status_code="200"><sessionUrl0>rtspenc://192.168.1.10:48010</sessionUrl0><gamesession>1</gamesession></root>
```

`sessionUrl0` is `rtspenc://` if `corever ≥ 1`, else `rtsp://`. The host part is the local address the HTTPS request
arrived on (IPv6 in brackets), and the port is the RTSP port. **Connect RTSP to this address and port.**

### 6.4 `GET /resume`

Attaches a new stream to the app that is already running. This is how a client reconnects, and how a second
client joins.

- Required: `rikey`, `rikeyid` (missing → `400 "Missing a required resume parameter"`, `<resume>0</resume>`).
- No app running → `503 "No running app to resume"`, `<resume>0</resume>`.
- `localAudioPlayMode` is honoured only if no other stream session is active. Otherwise the previous value is kept.
- All the optional launch parameters (`mode`, `surroundAudioInfo`, `corever`, …) are read the same way.
- The same encoder-probe (503) and mandatory-encryption (403) checks apply.
- Success: `<root status_code="200"><sessionUrl0>…</sessionUrl0><resume>1</resume></root>`.

### 6.5 `GET /cancel`

Always returns `<root status_code="200"><cancel>1</cancel></root>`. Effects, in order: **stop every active stream
session of every client**, destroy their virtual gamepads, terminate the running app (if any), and restore the host
display configuration. There is no per-client cancel. See [07](07-lifecycle.md) for what connected clients observe.

### 6.6 Single pending launch

The server keeps **only one pending RTSP launch at a time**. If a second `/launch` or `/resume` (from any client)
arrives while an earlier one is still pending, the server **silently keeps the earlier one** but still answers the
second with success. The second client's RTSP then binds to the first client's keys and fails (encrypted RTSP fails
to decrypt and returns `400`). A pending launch ends when its control stream connects, or after `ping_timeout`
(10 s). **Clients must retry `/resume` after a short back-off when RTSP fails right after a successful
launch or resume.**

## Provenance

See [provenance.md](provenance.md) §01.

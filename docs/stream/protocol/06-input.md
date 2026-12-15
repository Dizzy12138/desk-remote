# 06: Input

Input travels from the client to the host inside control-stream messages of type **`0x0206`** ([05 §C-4.1](05-control.md)).
In the required control mode (`useReliableUdp = 13`, [05 §C-2](05-control.md)) the `0x0206` message is carried inside the
encrypted envelope, and its inner payload **is exactly one input packet** as described here, with no extra length or
encryption layer. (The legacy wrapped form, [05 §C-6](05-control.md), is out of scope.)

> **Read this first.** The *type codes* ("magics") of the input packets, the *byte order of fields inside each packet*
> and several *enum values* are defined in a header that the clean-room rules forbid us to read. This file states what
> Sunshine's own code shows: which packet kinds exist, which fields each one has, the width and endianness of most
> fields, validation rules and host semantics. The rest is collected as **`UNRESOLVED U-11`** with a discovery
> procedure (§1.4). None of it is needed to get video and audio flowing (see the bootstrapping note in
> [00 §5](00-overview.md)).

## 1. Framing

### 1.1 Carrier

| Layer | Content |
|---|---|
| ENet | reliable packet, channel 0 ([05 §C-1](05-control.md)) |
| Encrypted envelope | [05 §C-3](05-control.md) |
| Inner control message | `type = 0x0206` (u16 LE), `length` (u16 LE), payload = one input packet |
| Input packet | §1.2 |

Send **one input packet per `0x0206` message**. The host does not split a payload that holds several packets.

### 1.2 Input packet header (8 bytes, resolved)

| Off | Size | Endian | Field | Meaning |
|---|---|---|---|---|
| 0 | 4 | **BE** | `size` | Number of bytes that follow this field, i.e. **total packet length − 4** (the magic plus the body) |
| 4 | 4 | **LE** | `magic` | Packet type code (§1.5, values `UNRESOLVED U-11`) |
| 8 | … | | body | Type-specific (§2–§8) |

The mixed byte order (big-endian size, little-endian magic) is deliberate and was confirmed against Sunshine's unit
tests, which build packets byte by byte.

### 1.3 Host validation (resolved)

Before an input packet is queued, the host checks it as follows. A packet that fails is **dropped** with the warning
`Dropping malformed input packet type [<magic hex>] with declared payload size [<size>] and actual size [<bytes>]`.
The session is not affected.

1. The packet must hold at least the 8-byte header.
2. `size` must be ≥ 4 and must not exceed (payload length − 4). Trailing bytes after `size + 4` are allowed and ignored.
3. For every **fixed-size** type: `size` must equal exactly (structure size − 4), and the payload must be at least the
   structure size. In other words the client must send exactly the structure size and must set `size` correctly.
4. For the **UTF-8 text** type: `size − 4` (the text length) must be ≤ `UTF8_TEXT_EVENT_MAX_COUNT` (value
   `UNRESOLVED U-11`; see §6).
5. **Unknown magics pass validation** and are queued, but then nothing handles them. They are silently ignored.

Input of a whole class is also dropped silently when the host operator disabled it: keyboard and text (`keyboard`
setting), mouse, scroll, touch and pen (`mouse` setting), all controller types (`controller` setting). The client
gets no indication of this.

### 1.4 How to settle U-11

The host prints every input packet it processes at **debug log level**, naming each field and its value, and it
logs the rejected type code and sizes for a malformed packet (§1.3). Each of the following methods needs no
access to client source code:

1. **Capture a reference client (preferred).** Run a test host with `min_log_level = debug` (it then also logs the
   launch request, including `rikey`). Connect any existing GameStream-compatible client, generate each kind of input
   once (each mouse button, wheel both ways, a few keys with and without modifiers, text, touch, pen, controller
   arrival, buttons, sticks, triggers, motion, battery) and capture UDP port `P+10`. Decrypt the control envelopes with
   `rikey` ([05 §C-3](05-control.md)). For every packet, the header (§1.2) gives the magic and size, and the host's debug
   log line printed at the same moment gives the field values. That fixes the field order and every enum value used.
   Record only the *facts* (numbers, offsets) in this spec. Do not copy any client code.
2. **Size oracle.** For a magic seen in method 1, or a candidate magic, send packets with every `size` from 4 to 64.
   The host accepts exactly one value (it rejects every other size with the warning in §1.3). That gives the exact
   structure size for each type.
3. **Binary inspection.** The magic constants appear as immediate operands in the comparison chain of the host's
   input validation routine in the Sunshine binary. Disassembling a release build shows the constants and the
   accepted size for each. This is inspection of Sunshine (permitted), not of client source.

Then fill in the tables in this file and close U-11 in [00 §5](00-overview.md).

### 1.5 Packet kinds

Names are neutral names chosen for this spec. The "host name" column gives the symbolic name that Sunshine's code uses,
so the capture in §1.4 can be matched to it.

| Kind | Host symbolic name of magic | Fixed size? | Batchable (§9) | Gated by |
|---|---|---|---|---|
| Relative mouse move | `MOUSE_MOVE_REL_MAGIC_GEN5` | yes | yes | — |
| Absolute mouse move | `MOUSE_MOVE_ABS_MAGIC` | yes | yes | — |
| Mouse button down / up | `MOUSE_BUTTON_DOWN_EVENT_MAGIC_GEN5` / `…_UP_…` | yes | no | — |
| Vertical scroll | `SCROLL_MAGIC_GEN5` | yes | yes | — |
| Horizontal scroll | `SS_HSCROLL_MAGIC` | yes | yes | — |
| Key down / up | `KEY_DOWN_EVENT_MAGIC` / `KEY_UP_EVENT_MAGIC` | yes | no | — |
| UTF-8 text | `UTF8_TEXT_EVENT_MAGIC` | no (bounded) | no | — |
| Controller state | `MULTI_CONTROLLER_MAGIC_GEN5` | yes | yes | — |
| Controller arrival | `SS_CONTROLLER_ARRIVAL_MAGIC` | yes | no | — |
| Touch | `SS_TOUCH_MAGIC` | yes | yes | DESCRIBE `featureFlags & 0x01` |
| Pen | `SS_PEN_MAGIC` | yes | yes | DESCRIBE `featureFlags & 0x01` |
| Controller touchpad | `SS_CONTROLLER_TOUCH_MAGIC` | yes | yes | DESCRIBE `featureFlags & 0x02` |
| Controller motion | `SS_CONTROLLER_MOTION_MAGIC` | yes | yes | DESCRIBE `featureFlags & 0x02` |
| Controller battery | `SS_CONTROLLER_BATTERY_MAGIC` | yes | no | — |

The "Gated by" bits are the host's `x-ss-general.featureFlags` from DESCRIBE ([02 §4.1](02-rtsp.md)). Send a gated kind
only when its bit is set. The host would accept the packet anyway, but with no backing virtual device it has no
effect.

## 2. Mouse movement

### 2.1 Relative mouse move

| Field | Type | Endian | Meaning |
|---|---|---|---|
| `deltaX` | i16 | **BE** | Horizontal movement in host pixels (positive = right) |
| `deltaY` | i16 | **BE** | Vertical movement (positive = down) |

Field order and total size: `UNRESOLVED U-11` (expected: header followed by the two fields, but VERIFY).

### 2.2 Absolute mouse move

| Field | Type | Endian | Meaning |
|---|---|---|---|
| `x` | i16 | **BE** | Pointer position on the client's surface |
| `y` | i16 | **BE** | |
| `width` | i16 | **BE** | Size of the client's reference surface. **Must not be 0** (the packet is ignored) |
| `height` | i16 | **BE** | |

The host maps `(x/width, y/height)` onto the area of the host display that is being streamed, taking the letterbox
offsets and scaling into account. Positions outside the surface are clamped to it. Field order and any padding:
`UNRESOLVED U-11`.

Host behaviour:
- Absolute moves are **ignored until the host knows the stream geometry** (shortly after video capture starts). Do not
  rely on input sent in the first few hundred milliseconds.
- After an absolute move, the host delays a **left-button release by 10 ms**. If a right-button press arrives while
  that release is pending, the host sends a complete right click (down then up) at once. This is meant for touch-style
  clients. Clients using a real mouse should prefer relative movement.
- On every new stream the host nudges its own cursor by (+1, +1) and back after 100 ms to force a first captured frame.

## 3. Mouse buttons

| Field | Type | Meaning |
|---|---|---|
| `button` | u8 (VERIFY width) | Button id |

Button down and button up use two different magics. Button ids (neutral names; numeric values `UNRESOLVED U-11`, but
**expected `1`..`5` in this order**, VERIFY):

| Name | Host meaning |
|---|---|
| LEFT | primary |
| MIDDLE | wheel button |
| RIGHT | secondary |
| X1 | "back" side button |
| X2 | "forward" side button |

The host keeps a press-state table indexed `1..4`. For those ids it **drops a repeated down or a repeated up** (state
already matches). Unknown ids are logged and ignored. When a stream stops, the host releases every button that it
still believes is pressed.

## 4. Scrolling

### 4.1 Vertical scroll

| Field | Type | Endian | Meaning |
|---|---|---|---|
| `scrollAmt1` | i16 | **BE** | Scroll distance. **120 = one wheel notch** (`WHEEL_DELTA`). Positive = away from the user (up), VERIFY with a test page |
| `scrollAmt2` | i16 | **BE** | Copy of `scrollAmt1`. The host only reads `scrollAmt1`, but set both to the same value |

Other fields or padding and the field order: `UNRESOLVED U-11`.

### 4.2 Horizontal scroll

| Field | Type | Endian | Meaning |
|---|---|---|---|
| `scrollAmount` | i16 | **BE** | 120 = one notch. Positive = right (VERIFY sign with a test page) |

### 4.3 Host semantics

- With `high_resolution_scrolling` enabled (the default), every value is passed through unchanged, so a client may send
  fractions of a notch (e.g. 30 for a quarter notch from a touchpad).
- With it disabled, the host adds values up per direction and emits only whole notches (multiples of 120), keeping
  the remainder.

## 5. Keyboard

| Field | Type | Endian | Meaning |
|---|---|---|---|
| `keyCode` | 16-bit | LE (VERIFY) | **Windows virtual-key code** in the low byte. The host uses only `keyCode & 0xFF`, so the high byte is ignored (send 0, or a value VERIFY'd from the capture) |
| `modifiers` | u8 | — | Modifier bit mask the client believes is active: SHIFT, CTRL, ALT, META (bit values `UNRESOLVED U-11`) |
| `flags` | u8 | — | Key-event flags. One known bit: **NON_NORMALIZED** (`SS_KBE_FLAG_NON_NORMALIZED`, value `UNRESOLVED U-11`) |

Key down and key up use two different magics.

### 5.1 Key codes

Key codes are Windows VK codes on every host OS. The host translates them for Linux and macOS. Codes the host treats
specially:

| VK | Key |
|---|---|
| `0x10` / `0xA0` / `0xA1` | Shift / Left Shift / Right Shift |
| `0x11` / `0xA2` / `0xA3` | Ctrl / Left Ctrl / Right Ctrl |
| `0x12` / `0xA4` / `0xA5` | Alt / Left Alt / Right Alt |
| `0x70`..`0x7C` | F1..F13 (shortcuts, §5.3) |
| `0x4E` | N (shortcut, §5.3) |

Send the side-specific codes (`0xA0`–`0xA5`) for modifier keys. The host's own defaults remap the generic codes to the
left-side codes (Shift `0x10`→`0xA0`, Ctrl `0x11`→`0xA2`, Alt `0x12`→`0xA4`), and the operator can configure more
remaps.

`flags`: on a Windows host, when NON_NORMALIZED is **clear**, the host treats `keyCode` as a layout-normalized
(US-positional) code. Set it when the client sends a code from its own keyboard layout. On other host OSes the flag is
ignored. VERIFY which behaviour suits non-US layouts with a test on a Windows host.

### 5.2 Host semantics (resolved)

- **Press tracking.** The host tracks every (key code, flags) pair. A **repeated key-down** for a key already down is
  **dropped**, and so is a key-up for a key that is not down.
- **Auto-repeat is done by the host.** After a key-down, the host itself repeats the key after `key_repeat_delay`
  (default 500 ms) every `key_repeat_period` (default 1/24.9 s ≈ 40 ms) until the key-up arrives. Only the most recent
  key repeats. **The client must not send OS auto-repeat key-downs** (they would be dropped anyway).
- **Synthetic modifiers.** On a key-down for a non-modifier key, the host compares `modifiers` with the modifier keys it
  has actually seen held. For each of SHIFT, CTRL and ALT that is set in `modifiers` but not held, the host presses that
  modifier just before the key and releases it right after. META is not synthesised. This makes typing correct when
  the client cannot deliver a modifier's own key event (e.g. on-screen keyboards). A client that sends real modifier
  key events should keep `modifiers` consistent with them.
- **Right Alt as Windows key.** If the operator enabled `key_rightalt_to_key_win`, the ALT bit is ignored while only
  Right Alt is held.
- When the stream stops, the host releases every key it still believes is pressed.

### 5.3 Host shortcuts (consumed, not forwarded)

When **Ctrl + Alt + Shift** are all held (as real key events), the next key-down of the following keys is consumed by
the host and not delivered to the app:

| Key | Effect |
|---|---|
| F1..F13 (`0x70`..`0x7C`) | Switch the captured display to index 0..12 |
| N (`0x4E`) | Toggle drawing of the host cursor in the video |

A client that wants to offer these actions sends exactly those key sequences. A client that must deliver
Ctrl+Alt+Shift+F-key to the app cannot.

## 6. UTF-8 text

| Field | Type | Meaning |
|---|---|---|
| `text` | bytes | UTF-8 text. **Length = `size − 4`**. No terminator, no length field of its own |

- The text length must be ≤ `UTF8_TEXT_EVENT_MAX_COUNT` (`UNRESOLVED U-11`; settle it with the size oracle in §1.4
  by sending growing text until the packet is rejected). **Interim rule: send at most 32 bytes per packet**, split only
  at code point boundaries, and send longer text as several packets.
- The host types the text as if from an input method. It does not change the press-tracking state of §5.2.
- Use text packets for characters that have no key on the host layout (emoji, IME output). Use key events for
  ordinary typing, shortcuts and games.

## 7. Touch and pen (only if DESCRIBE `featureFlags & 0x01`)

### 7.1 Touch

| Field | Type | Endian | Meaning |
|---|---|---|---|
| `eventType` | u8 | — | HOVER, DOWN, UP, MOVE, CANCEL, CANCEL_ALL, HOVER_LEAVE (names from host usage; values `UNRESOLVED U-11`) |
| `rotation` | u16 | **LE** | Contact ellipse rotation in degrees (taken mod 360), or the sentinel ROT_UNKNOWN (value `UNRESOLVED U-11`) |
| `pointerId` | u32 | **LE** | Stable id of this contact for its lifetime |
| `x` | f32 | **LE** | Normalised position 0.0–1.0 across the video surface (clamped) |
| `y` | f32 | **LE** | 0.0–1.0 down the video surface |
| `pressureOrDistance` | f32 | **LE** | 0.0–1.0. Pressure when touching, hover distance when hovering. 0 = unknown |
| `contactAreaMajor` | f32 | **LE** | 0.0–1.0 length of the major axis of the contact ellipse, as a fraction of the surface. 0 = unknown |
| `contactAreaMinor` | f32 | **LE** | Minor axis, same scale |

Order and padding: `UNRESOLVED U-11`. All floats are clamped to 0–1 by the host.

### 7.2 Pen

All touch fields (§7.1) plus:

| Field | Type | Meaning |
|---|---|---|
| `toolType` | u8 | UNKNOWN, PEN, ERASER (values `UNRESOLVED U-11`) |
| `penButtons` | u8 | Bit mask of barrel buttons: PRIMARY, SECONDARY, TERTIARY (bit values `UNRESOLVED U-11`) |
| `tilt` | u8 | Tilt from vertical in degrees (0–90), or the sentinel TILT_UNKNOWN (`UNRESOLVED U-11`) |

### 7.3 Semantics

- The host maps the normalised coordinates onto the streamed area, the same way as for absolute mouse (§2.2), and
  ignores touch and pen until it knows the geometry.
- The host relays these events to a virtual touchscreen or pen. With the `0x01` bit clear the host has no such device,
  so send touch input as mouse input (§2, §3) instead.

## 8. Controllers

Up to **16 controllers** per client, numbered by the client `0..15` (the "controller number"). Feedback messages from
the host ([05 §C-4.6](05-control.md)) use the same numbers.

### 8.1 Controller arrival (send first)

| Field | Type | Endian | Meaning |
|---|---|---|---|
| `controllerNumber` | u8 | — | 0–15 |
| `type` | u8 | — | Controller family: UNKNOWN, XBOX, PS, NINTENDO (values `UNRESOLVED U-11`). Chooses the virtual pad the host creates when the operator selected automatic mode |
| `capabilities` | u16 | **LE** | Bit mask. The host reads TOUCHPAD, ACCEL, GYRO, BATTERY_STATE and RGB_LED (names from host usage; bit values `UNRESOLVED U-11`). Other bits may exist; the capture in §1.4 shows what a reference client sets |
| `supportedButtonFlags` | u32 | **LE** | Which button bits (§8.2) the physical controller has |

Sending an arrival creates the virtual gamepad at once with the right type and features. A second arrival for a
number that already exists is ignored. If the client sends a state packet (§8.2) for a number with no arrival, the
host creates a default gamepad of the operator's configured type. **Always send an arrival before the first state
packet**, and again for each controller after a resume if the client is unsure the host kept it (see §10).

When a controller with ACCEL or GYRO capability is created or re-bound, the host replies with *Set motion-event rate*
messages (100 Hz for each sensor, [05 §C-4.6](05-control.md)). Only then should the client start sending motion
(§8.4).

### 8.2 Controller state

| Field | Type | Endian | Meaning |
|---|---|---|---|
| `controllerNumber` | i16 (signed; VERIFY width) | LE | 0–15. Out-of-range numbers are ignored |
| `activeGamepadMask` | u16 | LE | Bit *n* set = controller *n* is connected on the client |
| `buttonFlags` | u16 | LE | Low 16 bits of the button mask (table below) |
| `buttonFlags2` | u16 | LE | High 16 bits of the button mask |
| `leftTrigger` | u8 | — | 0–255 |
| `rightTrigger` | u8 | — | 0–255 |
| `leftStickX` | i16 | LE | −32768..32767, positive = right |
| `leftStickY` | i16 | LE | positive = **up** (VERIFY) |
| `rightStickX` | i16 | LE | |
| `rightStickY` | i16 | LE | |

Order, padding and any extra fields: `UNRESOLVED U-11`.

Button mask (full 32 bits = `buttonFlags | buttonFlags2 << 16`). These values are **resolved** (they are defined in
Sunshine's own platform header):

| Bit | Button | Bit | Button |
|---|---|---|---|
| `0x0001` | D-pad up | `0x0400` | Home / guide |
| `0x0002` | D-pad down | `0x1000` | A (south) |
| `0x0004` | D-pad left | `0x2000` | B (east) |
| `0x0008` | D-pad right | `0x4000` | X (west) |
| `0x0010` | Start / menu | `0x8000` | Y (north) |
| `0x0020` | Back / view | `0x010000` | Paddle 1 |
| `0x0040` | Left stick click | `0x020000` | Paddle 2 |
| `0x0080` | Right stick click | `0x040000` | Paddle 3 |
| `0x0100` | Left shoulder | `0x080000` | Paddle 4 |
| `0x0200` | Right shoulder | `0x100000` | Touchpad click |
| | | `0x200000` | Misc (share / capture) |

Host semantics:
- **Connect / disconnect through the mask.** If bit `controllerNumber` of `activeGamepadMask` is set and the host has no
  gamepad for that number, the host creates one. If the bit is **clear** and a gamepad exists, the host **destroys** it
  and ignores the rest of the packet. To unplug controller *n*, send one state packet for *n* with bit *n* clear.
- The state is absolute: each packet replaces the previous state of that controller.
- **Back → Home emulation.** If the operator set `back_button_timeout` ≥ 0 (default −1 = off), holding Back for that
  long makes the host release Back and tap Home (100 ms).
- When a stream stops, every controller of the session is reset to neutral (no buttons, centred sticks), but the
  virtual devices stay (§10).

### 8.3 Controller touchpad (only if `featureFlags & 0x02`)

| Field | Type | Endian | Meaning |
|---|---|---|---|
| `controllerNumber` | u8 | — | |
| `eventType` | u8 | — | Same enum as touch (§7.1) |
| `pointerId` | u32 | **LE** | Finger id |
| `x` | f32 | **LE** | 0.0–1.0 across the touchpad |
| `y` | f32 | **LE** | 0.0–1.0 down the touchpad |
| `pressure` | f32 | **LE** | 0.0–1.0 |

Ignored for a controller number with no gamepad.

### 8.4 Controller motion (only if `featureFlags & 0x02`)

| Field | Type | Endian | Meaning |
|---|---|---|---|
| `controllerNumber` | u8 | — | |
| `motionType` | u8 | — | ACCEL or GYRO (values `UNRESOLVED U-11`; the same ids are used in the host's *Set motion-event rate* message, [05 §C-4.6](05-control.md)) |
| `x`, `y`, `z` | f32 ×3 | **LE** | Accelerometer in **m/s²** (gravity included), gyroscope in **degrees per second** |

Axis convention (VERIFY on a host with a PlayStation-style virtual pad): x right, y up, z towards the user, as for a
controller lying flat. Send at the rate the host asked for. Ignored for a number with no gamepad.

### 8.5 Controller battery

| Field | Type | Meaning |
|---|---|---|
| `controllerNumber` | u8 | |
| `batteryState` | u8 | UNKNOWN, NOT_PRESENT, DISCHARGING, CHARGING, NOT_CHARGING, FULL (names from host usage; values `UNRESOLVED U-11`) |
| `batteryPercentage` | u8 | 0–100, or the sentinel PERCENTAGE_UNKNOWN (`UNRESOLVED U-11`) |

The host ignores the percentage when the state is UNKNOWN or NOT_PRESENT.

## 9. Ordering and batching on the host

- Validated packets go into a FIFO for each session. A worker takes the first one and, **before injecting it, merges
  later queued packets of the same kind into it** when that does not change the meaning:

| Kind | Merged when | Result |
|---|---|---|
| Absolute mouse | same `width`/`height` | latest position |
| Vertical / horizontal scroll | no 16-bit overflow | sum |
| Relative mouse | no 16-bit overflow | sum (see note) |
| Controller state | same mask, same controller, same buttons | latest sticks and triggers; other controllers' packets are skipped over |
| Touch / controller touchpad | both MOVE or both HOVER, same pointer | latest; other pointers skipped over |
| Pen | both MOVE or both HOVER, same tool and buttons | latest |
| Controller motion | same controller and sensor | latest; others skipped over |

  Merging stops at the first packet of a different kind. Button, key, text, arrival and battery packets are never
  merged, so their order relative to movement is kept.
- Note (VERIFY): in this host version the overflow test for relative-mouse and scroll merging is inverted, so in
  practice those are **not merged** (each packet is injected on its own). Clients must not depend on either behaviour.
  Coalesce high-rate relative motion on the client (e.g. one packet per 1 ms) to limit the load.
- Because ENet channel 0 is reliable and ordered, the host sees packets in the order they were sent.

## 10. Input state across resume (per client)

- The host keeps the input state of a client (its virtual gamepads and the controller-number map) **keyed by the
  client's paired certificate** (by `uniqueid` if there is none). When the same client resumes, its gamepads are
  re-bound to the new stream rather than recreated, so the game keeps seeing the same controllers.
- Retained state is discarded, and the gamepads destroyed, when the app exits, on `/cancel`, when the last stream ends
  with no app running, or when the operator disables that client in the web UI.
- Pressed keys, mouse buttons and controller buttons are released when a stream stops, so a resumed client starts with
  everything released. After a resume, the client should send its current controller state (and arrivals) at once.

## Provenance

See [provenance.md](provenance.md) §06.

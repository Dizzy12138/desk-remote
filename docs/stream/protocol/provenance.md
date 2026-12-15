# Provenance record (clean-room audit)

This record lists, for every part of the specification, the Sunshine sources it was derived from. Paths are
relative to the Sunshine source tree at commit `63d35f70`. Only file paths and function or type names are given, never
code.

## Rules followed

- Read: Sunshine's own sources under `src/`, its unit tests under `tests/unit/`, its build files under `cmake/`, and
  its documentation and configuration defaults.
- **Not read:** anything under `third-party/moonlight-common-c` (including the headers that Sunshine includes, the
  bundled ENet fork, the RTSP parser and the nanors Reed-Solomon library), any Moonlight client source, and no web
  search for them.
- Where a struct or constant comes from such a header, the spec describes only what Sunshine's own code shows about it
  (which fields it reads or writes, with which width and byte-order conversion, and how it validates them). Anything
  that cannot be learnt that way is marked `UNRESOLVED` (master list in [00 §5](00-overview.md)).
- No code was copied. Pseudocode and algorithm descriptions in the spec are the authors' own descriptions.
- No packet capture of a third-party client was made while writing this draft. The capture procedures in the spec
  are proposals for the next step.

## Boundary: Sunshine sources that directly include moonlight-common-c

These are the places where Sunshine's own code depends on definitions we were not allowed to read. Facts in the spec
that touch these definitions were derived from how the files below *use* them.

| Sunshine file | Included from the moonlight-common-c tree |
|---|---|
| `src/platform/common.h` | `Limelight.h` |
| `src/input.cpp` | `Input.h`, `Limelight.h` |
| `src/rtsp.cpp` | `Limelight-internal.h`, `Rtsp.h` |
| `src/stream.cpp` | `Limelight-internal.h`; `rs.h` (nanors, vendored inside the moonlight-common-c tree) |
| `src/main.cpp` | `rs.h` (nanors) |
| `src/network.h` | `enet/enet.h` (ENet fork inside the moonlight-common-c tree) |
| `tests/unit/test_input.cpp` | `Input.h` |

Many other Sunshine files reach `Limelight.h` indirectly through `src/platform/common.h` (for example the platform
input backends and `src/video.cpp`).

The build files also compile code from that tree into Sunshine: `cmake/compile_definitions/common.cmake` lists
`Input.h`, `Rtsp.h`, `RtspParser.c`, `Video.h`, nanors `rs.c` and its `obl` dependency, and adds the `enet` and
`nanors` include paths; `cmake/dependencies/common.cmake` adds the `enet` subdirectory. None of these files were opened.

## §00 Overview ([00-overview.md](00-overview.md))

| Topic | Files | Functions / symbols |
|---|---|---|
| Port offsets | `src/nvhttp.h`, `src/stream.h`, `src/rtsp.h`, `src/confighttp.h`, `src/network.cpp`, `src/config.cpp` | `PORT_HTTP`, `PORT_HTTPS`, `VIDEO_STREAM_PORT`, `CONTROL_PORT`, `AUDIO_STREAM_PORT`, `RTSP_SETUP_PORT`, confighttp `PORT_HTTPS`, `net::map_port`, `config::sunshine.port` default |
| mDNS | `src/platform/common.h`, `src/platform/linux/publish.cpp` | `SERVICE_TYPE`, `SERVICE_NAME`, publisher setup, `map_port` (publish) |
| UPnP | `src/upnp.cpp` | port mapping list |
| Sequence | all files below | — |

## §01 Pairing and HTTP ([01-pairing-http.md](01-pairing-http.md))

| Topic | Files | Functions / symbols |
|---|---|---|
| Listeners, TLS, client certificate check | `src/nvhttp.cpp`, `src/nvhttp.h` | `start` (including its certificate-verification callback and verification-failure handler), `SunshineHTTPSServer::accept`, `SunshineHTTPSServer::after_bind`, `get_client_status` |
| Server certificate | `src/httpcommon.cpp`, `src/crypto.cpp` | `crypto::gen_creds` and its call site |
| XML conventions | `src/nvhttp.cpp` | response writers of each handler |
| `serverinfo` | `src/nvhttp.cpp`, `src/nvhttp.h` | `serverinfo`, `get_codec_mode_flags`, `VERSION`, `GFE_VERSION` |
| Pairing phases | `src/nvhttp.cpp`, `src/nvhttp.h` | `pair`, `getservercert`, `clientchallenge`, `serverchallengeresp`, `clientpairingsecret`, `start_pairing_session`, `insert_pair_session`, `expire_pair_sessions_unlocked`, `cancel_pairing`, `pin`, `MAX_PENDING_PAIRING_SESSIONS`, `PAIRING_SESSION_TIMEOUT` |
| Pairing cryptography | `src/crypto.cpp`, `src/crypto.h` | `gen_aes_key`, `hash`, `cipher::ecb_t`, `cert_chain_t::verify`, `signature`, `sign256`, `verify256` |
| Hex handling | `src/utility.h` | `hex_vec`, `from_hex`, `from_hex_vec`, `from_chars`, `from_view` |
| Operator PIN API | `src/confighttp.cpp` | route table, `authenticate`, CSRF validation, `savePin`, `getPendingPairings`, `cancelPairing` |
| `applist`, `appasset` | `src/nvhttp.cpp`, `src/process.cpp` | `applist`, `appasset`, `calculate_app_id` |
| `launch`, `resume`, `cancel` | `src/nvhttp.cpp`, `src/process.cpp`, `src/display_device.cpp`, `src/network.cpp` | `launch`, `resume`, `cancel`, `make_launch_session`, `proc_t::execute`, `proc_t::running`, `encryption_mode_for_address`, display configuration entry points |
| Single pending launch | `src/rtsp.cpp` | `rtsp_server_t::session_raise`, `session_clear` |

## §02 RTSP ([02-rtsp.md](02-rtsp.md))

| Topic | Files | Functions / symbols |
|---|---|---|
| Transport, buffer size, one request per connection | `src/rtsp.cpp` | `socket_t` read handlers, `rtsp_server_t::handle_accept`, `handle_msg`, `respond` |
| Encrypted framing | `src/rtsp.cpp`, `src/crypto.cpp` | `encrypted_rtsp_header_t`, encrypted read path, `respond`, `cipher::gcm_t` |
| OPTIONS, DESCRIBE, SETUP, ANNOUNCE, PLAY | `src/rtsp.cpp` | `cmd_option`, `cmd_describe`, `cmd_setup`, `cmd_announce`, `cmd_play`, `cmd_not_found` |
| Encryption policy | `src/rtsp.cpp`, `src/config.cpp`, `src/network.cpp` | `cmd_describe`, `cmd_announce`, `lan_encryption_mode`/`wan_encryption_mode` defaults, `encryption_mode_for_address` |
| Input capability flags | `src/rtsp.cpp`, `src/platform/common.h`, platform input backends | `cmd_describe`, `platform_caps` |
| Surround parameters | `src/rtsp.cpp`, `src/audio.cpp` | `cmd_describe`, `stream_configs` |
| ANNOUNCE defaults, bitrate formula, quality | `src/rtsp.cpp`, `src/video.h`, `src/config.cpp` | `cmd_announce`, `video::config_t` |
| Session binding | `src/stream.cpp` | `control_server_t::get_session`, `recv_ping`, `session::alloc` |

## §03 Video ([03-video.md](03-video.md))

| Topic | Files | Functions / symbols |
|---|---|---|
| Ping | `src/stream.cpp` | `recvThread`, `recv_ping` |
| Datagram, RTP area, per-packet header values | `src/stream.cpp`, `src/stream.h` | `videoBroadcastThread`, `video_packet_raw_t`, `concat_and_insert`, `MAX_RTP_HEADER_SIZE` arithmetic |
| Frame header | `src/stream.cpp` | `video_short_frame_header_t`, `videoBroadcastThread` |
| FEC | `src/stream.cpp`, `src/config.cpp` | `fec::encode`, `videoBroadcastThread`, `fec_percentage` default, session `minRequiredFecPackets` (from ANNOUNCE) |
| Encryption | `src/stream.cpp`, `src/crypto.cpp` | `video_packet_enc_prefix_t`, `videoBroadcastThread`, `cipher::gcm_t` |
| Bitstream, IDR, RFI, minimum fps | `src/video.cpp`, `src/video.h`, `src/nvenc/nvenc_base.cpp`, `src/video_colorspace.cpp` | `request_idr_frame`, `invalidate_ref_frames`, `encode_avcodec`, `encode_nvenc`, `encode_run`, `capture`, `colorspace_from_client_config`, `nvenc_base::invalidate_ref_frames`, `packet_raw_t` |
| Control requests consumed | `src/stream.cpp` | `controlBroadcastThread` handlers for IDR and RFI |

## §04 Audio ([04-audio.md](04-audio.md))

| Topic | Files | Functions / symbols |
|---|---|---|
| Opus configurations, mappings | `src/audio.cpp`, `src/audio.h`, `src/platform/common.h` | `stream_configs`, `map_stream`, `encodeThread`, `capture`, `apply_surround_params`, speaker enum and maps |
| Custom layout capture order | `src/platform/linux/audio.cpp` | microphone/channel mapping |
| RTP, sequence, timestamp, FEC, encryption | `src/stream.cpp`, `src/crypto.cpp` | `audioBroadcastThread`, `audio_fec_packet_t` usage, `cipher::cbc_t` |
| Ping | `src/stream.cpp` | `audioThread`, `recv_ping` |

## §05 Control ([05-control.md](05-control.md))

| Topic | Files | Functions / symbols |
|---|---|---|
| ENet host | `src/network.cpp`, `src/network.h`, `src/stream.cpp` | `host_create`, `control_server_t` constructor, `iterate`, `call`, `get_session` |
| Message ids | `src/stream.cpp` | `packetTypes` table |
| Encrypted envelope | `src/stream.cpp`, `src/crypto.cpp`, `tests/unit/test_stream.cpp` | `encode_control`, encrypted-message handler, `control_encrypted_t`, `cipher::gcm_t` |
| Client → host messages | `src/stream.cpp` | `controlBroadcastThread` handlers |
| Host → client feedback | `src/stream.cpp`, `src/platform/common.h`, `src/platform/virtualhid_input.cpp`, `src/platform/windows/input.cpp`, `src/platform/linux/input/virtualhid.cpp` | `send_feedback_msg`, `gamepad_feedback_msg_t`, feedback raising, `player_led_mask` |
| HDR message | `src/stream.cpp`, `src/video.cpp`, `src/platform/windows/display_base.cpp`, `src/platform/linux/pipewire.cpp`, `src/platform/linux/kmsgrab.cpp` | `send_hdr_mode`, HDR metadata producers, `get_hdr_metadata` |
| Termination | `src/stream.cpp`, `src/process.cpp` | `controlBroadcastThread` exit path, `proc_t::running` |
| Keep-alive, timeouts | `src/stream.cpp`, `src/config.cpp` | `control_server_t::iterate`, `controlBroadcastThread`, `ping_timeout` default |
| Legacy input message | `src/stream.cpp` | input-data handler, `legacy_input_enc_iv` |

## §06 Input ([06-input.md](06-input.md))

| Topic | Files | Functions / symbols |
|---|---|---|
| Header byte order | `src/input.cpp`, `tests/unit/test_input.cpp` | `validate_input_packet`; test packet builders |
| Validation | `src/input.cpp` | `validate_input_packet`, `validate_fixed_input_packet`, `passthrough` (queueing variant) |
| Field widths and endianness | `src/input.cpp` | `print` overloads, `passthrough` overloads, `from_netfloat`, `from_clamped_netfloat` |
| Mouse | `src/input.cpp`, `src/platform/virtualhid_input.cpp` | `passthrough` (relative, absolute, button), `client_to_touchport`, `mouse_button`, `alloc` (cursor nudge) |
| Scroll | `src/input.cpp`, `src/config.cpp` | `passthrough` (vertical, horizontal), `high_resolution_scrolling` default |
| Keyboard | `src/input.cpp`, `src/config.cpp`, `src/platform/virtualhid_input.cpp`, `tests/unit/test_keyboard.cpp` (names only) | `passthrough` (keyboard), `update_modifier_state`, `update_shortcutFlags`, `is_modifier`, `send_key_and_modifiers`, `repeat_key`, `apply_shortcut`, `map_keycode`, `keyboard_event`, input defaults (`keybindings`, `key_repeat_delay`, `key_repeat_period`) |
| Text | `src/input.cpp` | `passthrough` (unicode), `validate_input_packet` |
| Touch and pen | `src/input.cpp` | `prepare_absolute_pointer_data`, `monitor_touch_port`, `scale_client_contact_area`, `passthrough` (touch, pen) |
| Controllers | `src/input.cpp`, `src/platform/common.h`, `src/platform/windows/input.cpp`, `src/platform/linux/input/virtualhid.cpp`, `src/platform/virtualhid_input.cpp` | `alloc_gamepad`, `passthrough` (arrival, state, touch, motion, battery), button flag constants, `get_capabilities`, `ds4_update_motion`, `battery_state` |
| Batching | `src/input.cpp` | `batch` overloads, `passthrough_next_message` |
| Retention across resume | `src/input.cpp`, `src/stream.cpp` | `retained_input_state`, `alloc`, `rebind_input`, `reset`, `reset_input_state`, `reset_gamepads`, `terminate_gamepads`, `input_session_id` assignment in `session::alloc` |
| Enum names (values unresolved) | `src/input.cpp`, `src/platform/*` | uses of the touch-event, tool-type, pen-button, rotation, tilt, controller-type, capability, motion-type and battery symbols |

## §07 Lifecycle and versions ([07-lifecycle.md](07-lifecycle.md))

| Topic | Files | Functions / symbols |
|---|---|---|
| Timers | `src/rtsp.cpp`, `src/stream.cpp`, `src/nvhttp.cpp`, `src/config.cpp` | `session_raise`, `recv_ping`, `videoThread`, `audioThread`, `session::start`, `controlBroadcastThread`, pairing deadline in the PIN handler, `ping_timeout` default |
| Stop and join, hang guard | `src/stream.cpp` | `session::stop`, `session::join` |
| What ends what | `src/rtsp.cpp`, `src/nvhttp.cpp`, `src/process.cpp`, `src/confighttp.cpp`, `src/input.cpp` | `terminate_sessions`, `terminate_sessions_by_cert`, `rtsp_server_t::clear`, `clear_by_cert`, `cancel`, `proc_t::running`, `proc_t::terminate`, client enable/disable handler, `unpair`, `unpairAll`, `terminate_gamepads` |
| Several clients | `src/nvhttp.cpp`, `src/network.cpp`, `src/stream.cpp` | `launch`, `resume`, `host_create` (peer limit), `session::start` |
| Error codes | `src/nvhttp.cpp`, `src/rtsp.cpp` | each handler's error branches, `cmd_not_found` |
| Version strings | `src/nvhttp.h`, `src/nvhttp.cpp` | `VERSION`, `GFE_VERSION`, `serverinfo` |

## Not derived from Sunshine

- RFC 3550 (RTP), RFC 7845 (Opus channel mapping), NIST SP 800-38D (GCM), RFC 8017 (RSA PKCS#1 v1.5): public
  standards, cited for definitions only.
- Windows virtual-key code values for the keys named in 06 §5.1: these values appear as constants in Sunshine's own
  sources and are also public platform documentation.

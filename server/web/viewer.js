// Browser viewer for Desk Remote 2.0 hosts. The host sends the offer; signaling uses the lease mailbox
// (server/src/routes/rtc.mjs) and media, input and sound go directly between the two devices.
// Channel ids and message shapes must match rtc-mac/Sources/DeskRTC (Input.swift, Payload.swift) and
// rtc-win/src/protocol.rs.
import { FileSender } from './files.js';

const connectTimeoutMs = 18_000;
const signalLimit = 65;
const defaultStun = ['stun:stun.l.google.com:19302', 'stun:stun.cloudflare.com:3478'];
export const qualities = Object.freeze(['自动', '720p', '1080p', '4K']);

/** CGEvent modifier bits. The host ignores every other flag. */
export const modifiers = Object.freeze({ shift: 0x20000, control: 0x40000, option: 0x80000, command: 0x100000 });

// KeyboardEvent.code (a physical position) to macOS virtual key codes.
const keyCodes = new Map(Object.entries({
  KeyA: 0, KeyS: 1, KeyD: 2, KeyF: 3, KeyH: 4, KeyG: 5, KeyZ: 6, KeyX: 7, KeyC: 8, KeyV: 9, IntlBackslash: 10,
  KeyB: 11, KeyQ: 12, KeyW: 13, KeyE: 14, KeyR: 15, KeyY: 16, KeyT: 17, Digit1: 18, Digit2: 19, Digit3: 20,
  Digit4: 21, Digit6: 22, Digit5: 23, Equal: 24, Digit9: 25, Digit7: 26, Minus: 27, Digit8: 28, Digit0: 29,
  BracketRight: 30, KeyO: 31, KeyU: 32, BracketLeft: 33, KeyI: 34, KeyP: 35, Enter: 36, KeyL: 37, KeyJ: 38,
  Quote: 39, KeyK: 40, Semicolon: 41, Backslash: 42, Comma: 43, Slash: 44, KeyN: 45, KeyM: 46, Period: 47,
  Tab: 48, Space: 49, Backquote: 50, Backspace: 51, Escape: 53, MetaRight: 54, MetaLeft: 55, ShiftLeft: 56,
  CapsLock: 57, AltLeft: 58, ControlLeft: 59, ShiftRight: 60, AltRight: 61, ControlRight: 62,
  NumpadDecimal: 65, NumpadMultiply: 67, NumpadAdd: 69, NumpadDivide: 75, NumpadEnter: 76, NumpadSubtract: 78,
  Numpad0: 82, Numpad1: 83, Numpad2: 84, Numpad3: 85, Numpad4: 86, Numpad5: 87, Numpad6: 88, Numpad7: 89,
  Numpad8: 91, Numpad9: 92, F5: 96, F6: 97, F7: 98, F3: 99, F8: 100, F9: 101, F11: 103, F10: 109, F12: 111,
  Home: 115, PageUp: 116, Delete: 117, F4: 118, End: 119, F2: 120, PageDown: 121, F1: 122,
  ArrowLeft: 123, ArrowRight: 124, ArrowDown: 125, ArrowUp: 126,
}));

// Characters typed on a phone keyboard, as keys of a US layout: [code, needs shift].
const characters = new Map([[' ', ['Space', false]], ['\n', ['Enter', false]]]);
for (let i = 0; i < 26; i += 1) {
  const upper = String.fromCharCode(65 + i);
  characters.set(upper.toLowerCase(), [`Key${upper}`, false]);
  characters.set(upper, [`Key${upper}`, true]);
}
for (const [code, plain, shifted] of [
  ['Digit1', '1', '!'], ['Digit2', '2', '@'], ['Digit3', '3', '#'], ['Digit4', '4', '$'], ['Digit5', '5', '%'],
  ['Digit6', '6', '^'], ['Digit7', '7', '&'], ['Digit8', '8', '*'], ['Digit9', '9', '('], ['Digit0', '0', ')'],
  ['Minus', '-', '_'], ['Equal', '=', '+'], ['BracketLeft', '[', '{'], ['BracketRight', ']', '}'],
  ['Backslash', '\\', '|'], ['Semicolon', ';', ':'], ['Quote', "'", '"'], ['Backquote', '`', '~'],
  ['Comma', ',', '<'], ['Period', '.', '>'], ['Slash', '/', '?'],
]) {
  characters.set(plain, [code, false]);
  characters.set(shifted, [code, true]);
}

/** Every field is required: the host's decoder rejects a message with one missing. */
export function action(kind, fields = {}) {
  return { kind, x: 0, y: 0, code: 0, flags: 0, delta: 0, ...fields };
}

/**
 * The remote key for a local key press. On Windows, Linux and Android keyboards Ctrl acts as Command, so the usual
 * Ctrl+C / Ctrl+V work on a remote Mac, and the Windows key acts as Control. A Windows host maps both back.
 */
export function remoteCode(code, appleKeyboard) {
  if (!appleKeyboard) {
    const swapped = { ControlLeft: 'MetaLeft', ControlRight: 'MetaRight', MetaLeft: 'ControlLeft', MetaRight: 'ControlRight' };
    code = swapped[code] ?? code;
  }
  return keyCodes.get(code) ?? null;
}

export function remoteFlags(event, appleKeyboard) {
  const command = appleKeyboard ? event.metaKey : event.ctrlKey;
  const control = appleKeyboard ? event.ctrlKey : event.metaKey;
  return (event.shiftKey ? modifiers.shift : 0) + (control ? modifiers.control : 0) +
    (event.altKey ? modifiers.option : 0) + (command ? modifiers.command : 0);
}

/** Key press for one typed character, or null when a US layout has no such key (for example Chinese text). */
export function characterKey(character) {
  const found = characters.get(character);
  return found ? { code: keyCodes.get(found[0]), flags: found[1] ? modifiers.shift : 0 } : null;
}

/** Position inside the picture (0–1 from its top left corner), or null in the letterbox around it. */
export function normalize(clientX, clientY, rect, videoWidth, videoHeight) {
  if (!(rect.width > 0 && rect.height > 0 && videoWidth > 0 && videoHeight > 0)) return null;
  const scale = Math.min(rect.width / videoWidth, rect.height / videoHeight);
  const x = 0.5 + (clientX - rect.left - rect.width / 2) / (videoWidth * scale);
  const y = 0.5 + (clientY - rect.top - rect.height / 2) / (videoHeight * scale);
  return x >= 0 && x <= 1 && y >= 0 && y <= 1 ? { x, y } : null;
}

/** Direct UDP candidates only, matching the check on the server and on the host. */
export function directCandidate(line) {
  return typeof line === 'string' && line.length <= 1024 &&
    /^candidate:\S+ 1 udp \d+ \S+ \d+ typ (host|srflx|prflx)( |$)/i.test(line);
}

/** 5 ms sound packet: little-endian sequence number, then interleaved 16-bit stereo. Returns null when stale or malformed. */
export function readSound(buffer, last) {
  if (!(buffer instanceof ArrayBuffer) || buffer.byteLength < 8 || buffer.byteLength > 964 || buffer.byteLength % 4) return null;
  const view = new DataView(buffer);
  const sequence = view.getUint32(0, true);
  if (last !== null && ((sequence - last) | 0) <= 0) return null;
  const samples = new Float32Array((buffer.byteLength - 4) / 2);
  for (let i = 0; i < samples.length; i += 1) samples[i] = view.getInt16(4 + i * 2, true) / 32768;
  return { sequence, samples };
}

function applePlatform() {
  return /mac|iphone|ipad|ipod/i.test(navigator.userAgentData?.platform ?? navigator.platform ?? '');
}

const wait = ms => new Promise(resolve => { setTimeout(resolve, ms); });

/**
 * One viewing session. `api(path, method, body)` sends an authenticated controller request.
 * Callbacks: onStatus(text), onControl(allowed), onPicture(), onEnd(message or null).
 */
export class Viewer {
  constructor({ video, api, lease, stun, onStatus, onControl, onPicture, onEnd }) {
    Object.assign(this, { video, api, lease, onStatus, onControl, onPicture, onEnd });
    this.controlled = false;
    this.closed = false;
    this.connected = false;
    this.pictured = false;
    this.quality = 0;
    this.outgoing = [];
    this.remoteCandidates = [];
    this.described = false;
    this.lastSound = null;
    this.cleanup = new AbortController();
    this.apple = applePlatform();
    this.held = new Set();
    this.pc = new RTCPeerConnection({
      iceServers: [...(stun ?? []), ...defaultStun].filter(url => url.startsWith('stun:')).map(urls => ({ urls })),
    });
    const input = this.pc.createDataChannel('desk.input.v1', { negotiated: true, id: 0, ordered: true });
    input.binaryType = 'arraybuffer';
    input.addEventListener('message', event => this.#hostMessage(event.data));
    input.addEventListener('close', () => this.#setControl(false));
    this.input = input;
    const sound = this.pc.createDataChannel('desk.sound.v1', { negotiated: true, id: 2, ordered: false, maxRetransmits: 0 });
    sound.binaryType = 'arraybuffer';
    sound.addEventListener('message', event => this.#sound(event.data));
    const files = this.pc.createDataChannel('desk.files.v1', { negotiated: true, id: 4, ordered: true });
    files.binaryType = 'arraybuffer';
    this.files = new FileSender(files);
    this.pc.addEventListener('icecandidate', ({ candidate }) => {
      if (candidate && directCandidate(candidate.candidate) && this.outgoing.length < signalLimit - 1) {
        this.outgoing.push({ kind: 'ice', value: candidate.candidate });
      }
    });
    this.pc.addEventListener('track', ({ track, receiver }) => {
      if (track.kind !== 'video') return;
      // Remote control needs the newest picture, not a smooth one.
      if ('jitterBufferTarget' in receiver) receiver.jitterBufferTarget = 0;
      video.srcObject = new MediaStream([track]);
      video.play().catch(() => {});
    });
    this.pc.addEventListener('connectionstatechange', () => {
      if (this.pc.connectionState === 'connected') this.connected = true;
      if (this.pc.connectionState === 'failed') {
        this.close(this.connected ? '直连已中断，请重新连接。' : '两端网络无法直连。请检查代理或防火墙是否限制 UDP，或换用手机热点重试。');
      }
    });
    video.addEventListener('playing', () => this.#picture(), { signal: this.cleanup.signal });
    this.#bindInput();
  }

  async run() {
    this.onStatus('正在建立直连…');
    const path = `/v1/controller/sessions/${this.lease}/rtc`;
    const started = performance.now();
    let sent = 0;
    let received = 0;
    let failures = 0;
    try {
      while (!this.closed) {
        const elapsed = performance.now() - started;
        if (elapsed > connectTimeoutMs && !this.pictured) {
          throw new Error(this.connected
            ? '直连已建立，但没有收到画面。请检查被控电脑的显示器是否已唤醒，Mac 还需录屏授权。'
            : received ? '两端网络无法直连。请检查代理或防火墙是否限制 UDP，或换用手机热点重试。' : '被控电脑没有响应，请确认 Desk Remote 正在运行。');
        }
        // ICE gathering is short-lived; afterwards the lease renewal and event stream supervise the session.
        if (elapsed > connectTimeoutMs && sent === this.outgoing.length) return;
        const messages = this.outgoing.slice(sent);
        try {
          const reply = await this.api(path, 'POST', { offset: sent, after: received, messages });
          if (this.closed) return;
          failures = 0;
          sent = reply.sent;
          received += reply.messages.length;
          for (const message of reply.messages) await this.#signal(message);
        } catch (error) {
          failures += 1;
          // Retry a lost connection or a server that is briefly unavailable. Any other answer is final.
          if (error.status < 500 || error.signal || failures > 3) throw error;
        }
        if (sent === this.outgoing.length) await wait(this.connected ? 500 : 100);
      }
    } catch (error) {
      this.close(error.message);
    }
  }

  async #signal({ kind, value }) {
    try {
      if (kind === 'ice') {
        if (!directCandidate(value)) throw new Error('unexpected candidate');
        if (this.described) await this.#addCandidate(value);
        else this.remoteCandidates.push(value);
        return;
      }
      if (kind !== 'offer' || this.described) throw new Error('unexpected description');
      await this.pc.setRemoteDescription({ type: 'offer', sdp: value });
      this.described = true;
      for (const candidate of this.remoteCandidates.splice(0)) await this.#addCandidate(candidate);
      const answer = await this.pc.createAnswer();
      // The description must reach the host first and without embedded candidates, so send it before gathering starts.
      this.outgoing.push({ kind: 'answer', value: answer.sdp });
      await this.pc.setLocalDescription(answer);
    } catch (cause) {
      if (this.closed) return;
      throw Object.assign(new Error('当前浏览器无法播放这台电脑的画面，请更新浏览器或换用 Chrome、Edge、Safari。', { cause }), { signal: true });
    }
  }

  #addCandidate(candidate) {
    // One unusable address (for example an IPv6 zone) must not end the session.
    return this.pc.addIceCandidate({ candidate, sdpMLineIndex: 0 }).catch(() => {});
  }

  #picture() {
    if (this.pictured || this.closed) return;
    this.pictured = true;
    this.onPicture();
    this.timer = setInterval(() => void this.#report(), 1000);
  }

  async #report() {
    const report = await this.pc.getStats().catch(() => null);
    if (!report || this.closed) return;
    let transport;
    let inbound;
    for (const row of report.values()) {
      if (row.type === 'transport') transport = row;
      if (row.type === 'inbound-rtp' && row.kind === 'video') inbound = row;
    }
    let pair = transport?.selectedCandidatePairId && report.get(transport.selectedCandidatePairId);
    // Firefox has no transport report; it marks the pair itself.
    if (!pair) pair = [...report.values()].find(row => row.type === 'candidate-pair' && row.nominated && row.state === 'succeeded');
    if (!pair) return;
    for (const id of [pair.localCandidateId, pair.remoteCandidateId]) {
      if (report.get(id)?.candidateType === 'relay') return this.close('当前路径不是设备直连，已停止。');
    }
    const parts = ['直连'];
    if (inbound?.frameHeight) parts.push(`${inbound.frameHeight}p`);
    parts.push(`${Math.round(inbound?.framesPerSecond ?? 0)} FPS`);
    if (pair.currentRoundTripTime !== undefined) parts.push(`${Math.round(pair.currentRoundTripTime * 1000)} ms`);
    this.onStatus(parts.join(' · '));
  }

  #hostMessage(data) {
    let message;
    try {
      message = JSON.parse(new TextDecoder().decode(data));
    } catch {
      return;
    }
    if (message.kind !== 'allowed' && message.kind !== 'viewOnly') return;
    // The first permission message means the host is listening; earlier requests would be lost.
    if (!this.ready) {
      this.ready = true;
      this.setQuality(this.quality);
    }
    this.#setControl(message.kind === 'allowed');
  }

  #setControl(allowed) {
    if (this.closed || this.controlled === allowed) return;
    this.controlled = allowed;
    this.held.clear();
    this.onControl(allowed);
  }

  #send(message) {
    if (this.input.readyState !== 'open') return;
    if (message.kind === 'move' && this.input.bufferedAmount > 4096) return;
    this.input.send(new TextEncoder().encode(JSON.stringify(message)));
  }

  setQuality(index) {
    this.quality = index;
    if (this.ready) this.#send(action('quality', { code: index }));
  }

  /** Must be called from a click: browsers only start audio after a user gesture. */
  async setSound(enabled) {
    if (!enabled) {
      await this.audio?.suspend();
      return;
    }
    if (!this.audio) {
      const audio = new AudioContext({ sampleRate: 48_000, latencyHint: 'interactive' });
      this.audio = audio;
      await audio.audioWorklet.addModule(new URL('./sound.js', import.meta.url));
      this.player = new AudioWorkletNode(audio, 'desk-sound', { numberOfInputs: 0, outputChannelCount: [2] });
      this.player.connect(audio.destination);
    }
    await this.audio.resume();
  }

  #sound(data) {
    if (!this.player || this.audio.state !== 'running') return;
    const packet = readSound(data, this.lastSound);
    if (!packet) return;
    this.lastSound = packet.sequence;
    this.player.port.postMessage(packet.samples, [packet.samples.buffer]);
  }

  /** Resolves true once the remote computer has stored the file. */
  sendFile(file, onProgress) {
    return this.files.send(file, onProgress);
  }

  /** Press and release one key, with optional modifier flags. */
  tapKey(code, flags = 0) {
    if (!this.controlled || code === null || code === undefined) return;
    this.#send(action('keyDown', { code, flags }));
    this.#send(action('keyUp', { code, flags }));
  }

  /** Types text from an on-screen keyboard. Returns false if some characters have no key. */
  type(text, flags = 0) {
    let complete = true;
    for (const character of text) {
      const key = characterKey(character);
      if (key) this.tapKey(key.code, key.flags | flags);
      else complete = false;
    }
    return complete;
  }

  release() {
    this.held.clear();
    if (this.controlled) this.#send(action('reset'));
  }

  #bindInput() {
    const { video } = this;
    const options = { signal: this.cleanup.signal };
    const locate = event => normalize(event.clientX, event.clientY, video.getBoundingClientRect(), video.videoWidth, video.videoHeight);
    let move = null;
    const flush = () => {
      if (move) this.#send(move);
      move = null;
    };
    const point = (kind, event, position, fields = {}) => {
      const message = action(kind, { ...position, flags: remoteFlags(event, this.apple), ...fields });
      if (kind !== 'move') {
        flush();
        this.#send(message);
        return;
      }
      if (!move) requestAnimationFrame(flush);
      move = message;
    };

    const touches = new Map();
    let gesture = null;
    const endPress = () => clearTimeout(gesture?.timer);

    video.addEventListener('pointerdown', event => {
      if (!this.controlled) return;
      event.preventDefault();
      video.focus();
      const position = locate(event);
      if (event.pointerType !== 'touch') {
        if (position && (event.button === 0 || event.button === 2)) {
          video.setPointerCapture(event.pointerId);
          point('down', event, position, { code: event.button === 2 ? 1 : 0 });
        }
        return;
      }
      video.setPointerCapture(event.pointerId);
      touches.set(event.pointerId, event);
      if (touches.size > 1) {
        endPress();
        if (gesture?.dragging) this.release();
        gesture = { scrolling: true, y: averageY(touches), rest: 0 };
        return;
      }
      if (!position) return;
      // Tap then hold and move: drag. Hold: right click. Move: pointer only.
      const doubled = this.lastTap && event.timeStamp - this.lastTap.time < 300 &&
        Math.hypot(event.clientX - this.lastTap.x, event.clientY - this.lastTap.y) < 30;
      gesture = { x: event.clientX, y: event.clientY, position, doubled, moved: false };
      point('move', event, position);
      if (!doubled) {
        const current = gesture;
        gesture.timer = setTimeout(() => {
          current.done = true;
          point('down', event, position, { code: 1 });
          point('up', event, position, { code: 1 });
          navigator.vibrate?.(15);
        }, 500);
      }
    }, options);

    video.addEventListener('pointermove', event => {
      if (!this.controlled) return;
      if (event.pointerType !== 'touch') {
        const position = locate(event);
        if (position) point('move', event, position);
        return;
      }
      if (!touches.has(event.pointerId) || !gesture) return;
      touches.set(event.pointerId, event);
      if (gesture.scrolling) {
        const y = averageY(touches);
        gesture.rest += y - gesture.y;
        gesture.y = y;
        const delta = Math.trunc(gesture.rest);
        const position = locate(event);
        if (delta && position) {
          gesture.rest -= delta;
          point('scroll', event, position, { delta: Math.max(-500, Math.min(500, delta)) });
        }
        return;
      }
      if (!gesture.moved && Math.hypot(event.clientX - gesture.x, event.clientY - gesture.y) < 8) return;
      endPress();
      const position = locate(event);
      if (!gesture.moved && gesture.doubled && !gesture.done) {
        gesture.dragging = true;
        point('down', event, gesture.position);
      }
      gesture.moved = true;
      if (position) point('move', event, position);
    }, options);

    const finish = event => {
      if (event.pointerType !== 'touch') {
        if (event.type === 'pointercancel') return this.release();
        if (!this.controlled || (event.button !== 0 && event.button !== 2)) return;
        const position = locate(event);
        if (position) point('up', event, position, { code: event.button === 2 ? 1 : 0 });
        else this.release();
        return;
      }
      if (!touches.delete(event.pointerId) || !gesture) return;
      endPress();
      if (gesture.scrolling) {
        if (!touches.size) gesture = null;
        return;
      }
      const { position, dragging, moved, done } = gesture;
      gesture = null;
      if (!this.controlled) return;
      if (event.type === 'pointercancel') return this.release();
      if (dragging) {
        const target = locate(event);
        if (target) point('up', event, target);
        else this.release();
      } else if (!moved && !done) {
        point('down', event, position);
        point('up', event, position);
        this.lastTap = { time: event.timeStamp, x: event.clientX, y: event.clientY };
      }
    };
    video.addEventListener('pointerup', finish, options);
    video.addEventListener('pointercancel', finish, options);
    video.addEventListener('contextmenu', event => event.preventDefault(), options);

    let wheel = 0;
    video.addEventListener('wheel', event => {
      event.preventDefault();
      if (!this.controlled) return;
      const position = locate(event);
      if (!position) return;
      wheel -= event.deltaY * (event.deltaMode === 1 ? 16 : event.deltaMode === 2 ? 400 : 1);
      const delta = Math.trunc(wheel);
      wheel -= delta;
      if (delta) point('scroll', event, position, { delta: Math.max(-500, Math.min(500, delta)) });
    }, { ...options, passive: false });

    // Keys are read from the picture only, so typing in the page's own fields never reaches the remote computer.
    video.addEventListener('keydown', event => {
      if (!this.controlled || event.isComposing) return;
      const code = remoteCode(event.code, this.apple);
      if (code === null) return;
      event.preventDefault();
      this.held.add(code);
      this.#send(action('keyDown', { code, flags: remoteFlags(event, this.apple) }));
    }, options);
    video.addEventListener('keyup', event => {
      const code = remoteCode(event.code, this.apple);
      if (code === null || !this.held.delete(code)) return;
      event.preventDefault();
      const flags = remoteFlags(event, this.apple);
      this.#send(action('keyUp', { code, flags }));
      // macOS browsers do not report the release of keys pressed together with Command.
      if (event.key === 'Meta') {
        for (const other of this.held) this.#send(action('keyUp', { code: other, flags }));
        this.held.clear();
      }
    }, options);
    video.addEventListener('blur', () => this.release(), options);
    window.addEventListener('blur', () => this.release(), options);
  }

  close(message = null) {
    if (this.closed) return;
    this.release();
    this.files.cancel();
    this.closed = true;
    clearInterval(this.timer);
    this.cleanup.abort();
    this.pc.close();
    this.video.srcObject = null;
    void this.audio?.close();
    this.onEnd(message);
  }
}

function averageY(touches) {
  let total = 0;
  for (const touch of touches.values()) total += touch.clientY;
  return total / touches.size;
}

export const specialKeys = Object.freeze({
  escape: keyCodes.get('Escape'), tab: keyCodes.get('Tab'), backspace: keyCodes.get('Backspace'), enter: keyCodes.get('Enter'),
  left: keyCodes.get('ArrowLeft'), right: keyCodes.get('ArrowRight'), up: keyCodes.get('ArrowUp'), down: keyCodes.get('ArrowDown'),
});

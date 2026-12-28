// Sends one file at a time over the `desk.files.v1` channel. The other end is Files.swift (Mac) or files.rs (Windows).

const chunk = 16_384;
const highWater = 262_144;
const answerTimeoutMs = 90_000;

const constants = new Uint32Array(64);
{
  // First 32 bits of the fractional parts of the cube roots of the first 64 primes.
  const primes = [];
  for (let n = 2; primes.length < 64; n += 1) if (primes.every(p => n % p)) primes.push(n);
  primes.forEach((p, i) => { constants[i] = (Math.cbrt(p) % 1) * 2 ** 32; });
}

/** Incremental SHA-256: crypto.subtle only hashes data that is already completely in memory. */
export class Sha256 {
  constructor() {
    this.state = new Uint32Array([0x6a09e667, 0xbb67ae85, 0x3c6ef372, 0xa54ff53a, 0x510e527f, 0x9b05688c, 0x1f83d9ab, 0x5be0cd19]);
    this.words = new Uint32Array(64);
    this.block = new Uint8Array(64);
    this.filled = 0;
    this.length = 0;
  }

  update(bytes) {
    this.length += bytes.length;
    let offset = 0;
    if (this.filled) {
      offset = Math.min(64 - this.filled, bytes.length);
      this.block.set(bytes.subarray(0, offset), this.filled);
      this.filled += offset;
      if (this.filled < 64) return this;
      this.#compress(this.block, 0);
      this.filled = 0;
    }
    for (; offset + 64 <= bytes.length; offset += 64) this.#compress(bytes, offset);
    this.block.set(bytes.subarray(offset));
    this.filled = bytes.length - offset;
    return this;
  }

  digest() {
    const bits = this.length * 8;
    const tail = new Uint8Array((this.filled < 56 ? 64 : 128) - this.filled);
    tail[0] = 0x80;
    const view = new DataView(tail.buffer);
    view.setUint32(tail.length - 8, Math.floor(bits / 2 ** 32));
    view.setUint32(tail.length - 4, bits >>> 0);
    this.update(tail);
    const out = new DataView(new ArrayBuffer(32));
    this.state.forEach((word, i) => out.setUint32(i * 4, word));
    return new Uint8Array(out.buffer);
  }

  #compress(bytes, offset) {
    const w = this.words;
    for (let i = 0; i < 16; i += 1) {
      const at = offset + i * 4;
      w[i] = (bytes[at] << 24) | (bytes[at + 1] << 16) | (bytes[at + 2] << 8) | bytes[at + 3];
    }
    for (let i = 16; i < 64; i += 1) {
      const x = w[i - 15];
      const y = w[i - 2];
      const s0 = ((x >>> 7) | (x << 25)) ^ ((x >>> 18) | (x << 14)) ^ (x >>> 3);
      const s1 = ((y >>> 17) | (y << 15)) ^ ((y >>> 19) | (y << 13)) ^ (y >>> 10);
      w[i] = w[i - 16] + s0 + w[i - 7] + s1;
    }
    let [a, b, c, d, e, f, g, h] = this.state;
    for (let i = 0; i < 64; i += 1) {
      const s1 = ((e >>> 6) | (e << 26)) ^ ((e >>> 11) | (e << 21)) ^ ((e >>> 25) | (e << 7));
      const t1 = (h + s1 + ((e & f) ^ (~e & g)) + constants[i] + w[i]) | 0;
      const s0 = ((a >>> 2) | (a << 30)) ^ ((a >>> 13) | (a << 19)) ^ ((a >>> 22) | (a << 10));
      const t2 = (s0 + ((a & b) ^ (a & c) ^ (b & c))) | 0;
      h = g; g = f; f = e; e = (d + t1) | 0;
      d = c; c = b; b = a; a = (t1 + t2) | 0;
    }
    [a, b, c, d, e, f, g, h].forEach((value, i) => { this.state[i] += value; });
  }
}

export class FileSender {
  constructor(channel) {
    this.channel = channel;
    this.transfer = null;
    channel.addEventListener('message', event => this.#message(event.data));
    channel.addEventListener('close', () => this.#finish(false));
  }

  get busy() { return this.transfer !== null; }

  /** Resolves true once the other computer has checked and stored the file, false if either side stopped it. */
  send(file, onProgress = () => {}) {
    if (this.transfer || this.channel.readyState !== 'open') return Promise.resolve(false);
    return new Promise(resolve => {
      this.transfer = { id: crypto.randomUUID(), file, onProgress, resolve };
      this.#wait();
      this.#say({ kind: 'offer', name: file.name, size: file.size });
    });
  }

  cancel() {
    if (!this.transfer) return;
    if (this.channel.readyState === 'open') this.#say({ kind: 'cancel' });
    this.#finish(false);
  }

  #say(message) {
    this.channel.send(JSON.stringify({ id: this.transfer.id, ...message }));
  }

  #wait() {
    clearTimeout(this.timer);
    this.timer = setTimeout(() => this.cancel(), answerTimeoutMs);
  }

  #finish(result) {
    clearTimeout(this.timer);
    const { transfer } = this;
    this.transfer = null;
    transfer?.resolve(result);
  }

  #message(data) {
    let message;
    try {
      message = JSON.parse(typeof data === 'string' ? data : '');
    } catch {
      return;
    }
    if (message.kind === 'offer') {
      // Receiving is not supported here. Answer, so the sender does not wait.
      this.channel.send(JSON.stringify({ kind: 'cancel', id: message.id }));
      return;
    }
    // Swift writes the id in capitals.
    if (String(message.id).toLowerCase() !== this.transfer?.id) return;
    if (message.kind === 'accept' && !this.transfer.accepted) {
      this.transfer.accepted = true;
      void this.#pump(this.transfer).catch(() => { if (this.transfer) this.cancel(); });
    } else if (message.kind === 'done') this.#finish(true);
    else if (message.kind === 'cancel') this.#finish(false);
  }

  async #pump(transfer) {
    const { file } = transfer;
    const { channel } = this;
    channel.bufferedAmountLowThreshold = highWater / 2;
    const hash = new Sha256();
    let sent = 0;
    while (sent < file.size) {
      const piece = new Uint8Array(await file.slice(sent, sent + highWater).arrayBuffer());
      if (!piece.length) throw new Error('unreadable');
      for (let at = 0; at < piece.length; at += chunk) {
        // Keep the queue short: input shares this connection.
        while (channel.bufferedAmount > highWater && this.transfer === transfer) {
          await new Promise(resolve => {
            channel.addEventListener('bufferedamountlow', resolve, { once: true });
            setTimeout(resolve, 200);
          });
        }
        if (this.transfer !== transfer) return;
        channel.send(piece.subarray(at, at + chunk));
      }
      hash.update(piece);
      sent += piece.length;
      this.#wait();
      transfer.onProgress(sent / file.size);
    }
    if (this.transfer !== transfer) return;
    const digest = btoa(String.fromCharCode(...hash.digest()));
    this.#say({ kind: 'end', digest });
  }
}

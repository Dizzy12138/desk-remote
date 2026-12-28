// Plays interleaved 48 kHz stereo from web/viewer.js. Starts after 40 ms and drops old sound beyond 200 ms, so a
// stall never turns into lasting delay.
const start = 48 * 40;
const limit = 48 * 200;

class DeskSound extends AudioWorkletProcessor {
  constructor() {
    super();
    this.chunks = [];
    this.offset = 0;
    this.frames = 0;
    this.playing = false;
    this.port.onmessage = ({ data }) => {
      this.chunks.push(data);
      this.frames += data.length / 2;
      while (this.frames > limit) this.drop();
    };
  }

  drop() {
    this.frames -= (this.chunks.shift().length - this.offset) / 2;
    this.offset = 0;
  }

  process(inputs, [[left, right]]) {
    if (!this.playing && this.frames >= start) this.playing = true;
    if (!this.playing) return true;
    for (let i = 0; i < left.length; i += 1) {
      if (!this.chunks.length) {
        this.playing = false;
        break;
      }
      const chunk = this.chunks[0];
      left[i] = chunk[this.offset];
      right[i] = chunk[this.offset + 1];
      this.offset += 2;
      this.frames -= 1;
      if (this.offset >= chunk.length) {
        this.chunks.shift();
        this.offset = 0;
      }
    }
    return true;
  }
}

registerProcessor('desk-sound', DeskSound);

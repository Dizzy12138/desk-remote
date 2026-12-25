import test from 'node:test';
import assert from 'node:assert/strict';
import { negotiateStream } from '../src/services/stream.mjs';

test('a host limited to 30 fps never advertises a 60 fps profile', () => {
  const stream = negotiateStream({
    displays: [{ index: 0, width: 1512, height: 982 }],
    media: { encoders: ['hevc'], maxFps: 30 },
    quality: '1080p60',
  });
  assert.deepEqual(stream.ladder.direct.map(p => p.fps), [30]);
  assert.equal(stream.direct.codec, 'hevc');
});

for (const [width, height] of [[1512, 982], [1280, 720], [1920, 1070], [1920, 1080]]) {
  test(`native ${width}x${height} preserves 60 fps and the 30 fps fallback`, () => {
    const displays = [{ index: 0, width, height }];
    for (const quality of ['auto', '2160p60', '1440p60', '1080p60', '1080p30']) {
      const stream = negotiateStream({ displays, quality });
      assert.deepEqual(stream.ladder.direct.map(p => p.fps), quality === '1080p30' ? [30] : [60, 30]);
      assert.equal(stream.direct.width, width);
      assert.equal(stream.direct.height, height);
      assert.equal(stream.directOnly, true);
      assert.deepEqual(stream.ladder.relay, []);
    }
  });
}

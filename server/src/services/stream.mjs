/**
 * Stream profile negotiation.
 *
 * Only direct peer connections are supported. Keep the old relay field non-null
 * for deployed decoders, but never advertise any usable profile on that path.
 */

export const qualityTiers = Object.freeze(['auto', '2160p60', '1440p60', '1080p60', '1080p30']);

const tiers = Object.freeze([
  { id: '2160p60', height: 2160, fps: 60 },
  { id: '1440p60', height: 1440, fps: 60 },
  { id: '1080p60', height: 1080, fps: 60 },
  { id: '1080p30', height: 1080, fps: 30 },
]);

// Kbit/s for desktop content (text and UI need more than film at the same resolution). HEVC/AV1 reach the same
// quality at roughly 60% / 50% of the H.264 rate.
const bitrates = Object.freeze({
  h264: { '2160p60': 80_000, '1440p60': 40_000, '1080p60': 20_000, '1080p30': 10_000 },
  hevc: { '2160p60': 50_000, '1440p60': 25_000, '1080p60': 12_000, '1080p30': 6_000 },
  av1: { '2160p60': 40_000, '1440p60': 20_000, '1080p60': 10_000, '1080p30': 5_000 },
});

export const encoderNames = Object.freeze(['h264', 'hevc', 'av1']);

/** Best codec the host can encode in hardware; H.264 is the universal fallback. */
function bestCodec(encoders) {
  const set = new Set(Array.isArray(encoders) ? encoders : []);
  if (set.has('av1')) return 'av1';
  if (set.has('hevc')) return 'hevc';
  return 'h264';
}

const even = value => Math.max(2, Math.round(value / 2) * 2);

/** Native resolution of the display being streamed, or 1080p when the host did not report displays. */
function sourceSize(displays, displayIndex) {
  const list = Array.isArray(displays) ? displays : [];
  const display = list.find(item => item.index === displayIndex) ?? list.find(item => item.primary) ?? list[0];
  if (!display?.width || !display?.height) return { width: 1920, height: 1080 };
  return { width: display.width, height: display.height };
}

function profileFor(tier, source, codec) {
  // Never upscale: stream at the source resolution when it is below the tier, keeping the source aspect ratio.
  const height = Math.min(tier.height, source.height);
  const width = even((source.width / source.height) * height);
  const scale = (width * height) / ((tier.height * 16) / 9 * tier.height);
  const nominal = bitrates[codec === 'av1' ? 'av1' : codec][tier.id];
  const bitrateKbps = Math.max(3_000, Math.round((nominal * Math.min(1.25, scale)) / 500) * 500);
  return { tier: tier.id, width, height: even(height), fps: tier.fps, codec, bitrateKbps };
}

/**
 * Picks the highest tier allowed by the request and the source display, then builds a
 * descending ladder the client can step down when it measures frame drops or packet loss.
 * @param options.displays      host display inventory (`[{ index, width, height, primary }]`)
 * @param options.displayIndex  display being streamed
 * @param options.media         host media capabilities (`{ encoders: ['h264','hevc','av1'], maxFps }`)
 * @param options.quality       requested tier or 'auto'
 */
export function negotiateStream({
  displays = [], displayIndex = 0, media = null, quality = 'auto',
} = {}) {
  const source = sourceSize(displays, displayIndex);
  const codec = bestCodec(media?.encoders);
  const requested = quality === 'auto' || !tiers.some(tier => tier.id === quality) ? null : quality;
  const startIndex = requested ? tiers.findIndex(tier => tier.id === requested) : 0;
  // Below 1080p, clamp the dimensions in profileFor without forcing the 30 fps fallback.
  const heightLimit = Math.max(source.height + 8, tiers.at(-1).height);
  const fpsLimit = Math.max(media?.maxFps ?? 60, tiers.at(-1).fps);
  const directStart = tiers.findIndex((tier, index) =>
    index >= startIndex && tier.height <= heightLimit && tier.fps <= fpsLimit);
  const direct = tiers.slice(directStart).map(tier => profileFor(tier, source, codec));
  return {
    quality: requested ?? 'auto',
    codec,
    source,
    direct: direct[0],
    directOnly: true,
    relay: { disabled: true, tier: 'disabled', width: 0, height: 0, fps: 0, bitrateKbps: 0, codec },
    ladder: { direct, relay: [] },
  };
}

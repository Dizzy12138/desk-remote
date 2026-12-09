/**
 * Stream profile negotiation.
 *
 * The host reports its displays and which hardware encoders Sunshine found; the controller asks for a quality
 * ("auto" or an explicit tier). The server returns two ready-to-use profiles, one for a direct (peer-to-peer)
 * WireGuard path and one for a relayed (DERP) path, so the controller picks by the path it actually measured and the
 * ladder can be tuned centrally without shipping new clients.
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

function profileFor(tier, source, codec, maxKbps) {
  // Never upscale: stream at the source resolution when it is below the tier, keeping the source aspect ratio.
  const height = Math.min(tier.height, source.height);
  const width = even((source.width / source.height) * height);
  const scale = (width * height) / ((tier.height * 16) / 9 * tier.height);
  const nominal = bitrates[codec === 'av1' ? 'av1' : codec][tier.id];
  const bitrateKbps = Math.min(maxKbps ?? Infinity, Math.max(3_000, Math.round((nominal * Math.min(1.25, scale)) / 500) * 500));
  return { tier: tier.id, width, height: even(height), fps: tier.fps, codec, bitrateKbps };
}

/**
 * Picks the highest tier allowed by the request, the source display and (for relays) the relay cap, then builds a
 * descending ladder the client can step down when it measures frame drops or packet loss.
 * @param options.displays      host display inventory (`[{ index, width, height, primary }]`)
 * @param options.displayIndex  display being streamed
 * @param options.media         host media capabilities (`{ encoders: ['h264','hevc','av1'], maxFps }`)
 * @param options.quality       requested tier or 'auto'
 * @param options.relayMaxTier  highest tier offered over a DERP relay (bandwidth is shared and metered)
 * @param options.relayMaxKbps  bitrate cap over a relay
 */
export function negotiateStream({
  displays = [], displayIndex = 0, media = null, quality = 'auto', relayMaxTier = '1080p60', relayMaxKbps = 12_000,
} = {}) {
  const source = sourceSize(displays, displayIndex);
  const codec = bestCodec(media?.encoders);
  const requested = quality === 'auto' || !tiers.some(tier => tier.id === quality) ? null : quality;
  const startIndex = requested ? tiers.findIndex(tier => tier.id === requested) : 0;
  // 4K only makes sense from a 4K-class source; otherwise start at the tier closest to the source height.
  const sourceIndex = tiers.findIndex(tier => tier.height <= source.height + 8);
  const directStart = Math.max(startIndex, sourceIndex === -1 ? tiers.length - 1 : sourceIndex);
  const relayStart = Math.max(directStart, tiers.findIndex(tier => tier.id === relayMaxTier));

  const ladder = (start, maxKbps) => tiers.slice(start).map(tier => profileFor(tier, source, codec, maxKbps));
  const direct = ladder(directStart, null);
  const relay = ladder(relayStart, relayMaxKbps);
  return {
    quality: requested ?? 'auto',
    codec,
    source,
    direct: direct[0],
    relay: relay[0],
    ladder: { direct, relay },
  };
}

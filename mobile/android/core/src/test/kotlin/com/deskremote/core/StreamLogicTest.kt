package com.deskremote.core

import org.junit.jupiter.api.Test
import kotlin.test.assertEquals
import kotlin.test.assertFalse
import kotlin.test.assertNull
import kotlin.test.assertTrue

class StreamLogicTest {
    private fun p(tier: String, h: Int, fps: Int, kbps: Int, codec: String = "hevc") =
        StreamProfile(tier, h * 16 / 9, h, fps, codec, kbps)

    private val stream = StreamNegotiation(
        codec = "hevc",
        direct = p("2160p60", 2160, 60, 50_000),
        relay = p("1080p60", 1080, 60, 12_000),
        ladder = StreamLadder(
            direct = listOf(p("2160p60", 2160, 60, 50_000), p("1440p60", 1440, 60, 25_000), p("1080p60", 1080, 60, 12_000), p("1080p30", 1080, 30, 6_000)),
            relay = listOf(p("1080p60", 1080, 60, 12_000), p("1080p30", 1080, 30, 6_000)),
        ),
    )

    @Test
    fun `hysteresis needs two consecutive identical samples`() {
        val h = PathHysteresis<StreamPath>()
        assertEquals(StreamPath.DIRECT, h.observe(StreamPath.DIRECT)) // first sample adopted
        assertNull(h.observe(StreamPath.RELAY))
        assertNull(h.observe(StreamPath.DIRECT)) // flap resets the candidate
        assertNull(h.observe(StreamPath.RELAY))
        assertEquals(StreamPath.RELAY, h.observe(StreamPath.RELAY))
        assertEquals(StreamPath.RELAY, h.current)
        assertNull(h.observe(StreamPath.RELAY))
        assertNull(h.observe(StreamPath.DIRECT))
        assertEquals(StreamPath.DIRECT, h.observe(StreamPath.DIRECT))
    }

    @Test
    fun `hysteresis with initial value and custom threshold`() {
        val h = PathHysteresis(required = 3, initial = StreamPath.DIRECT)
        assertNull(h.observe(StreamPath.RELAY))
        assertNull(h.observe(StreamPath.RELAY))
        assertEquals(StreamPath.RELAY, h.observe(StreamPath.RELAY))
    }

    @Test
    fun `advisor reports only debounced changes`() {
        val advisor = StreamAdvisor(initialPath = StreamPath.DIRECT)
        assertNull(advisor.onProbe(StreamPath.DIRECT))
        assertNull(advisor.onProbe(StreamPath.RELAY))
        assertEquals(StreamPath.RELAY, advisor.onProbe(StreamPath.RELAY))
        assertNull(advisor.onProbe(StreamPath.RELAY))
        assertTrue(advisor.needsRestart(stream.direct, stream.relay))
        assertFalse(advisor.needsRestart(stream.relay, stream.relay.copy()))
        assertTrue(advisor.needsRestart(null, stream.relay))
    }

    @Test
    fun `latency estimator has a dead band`() {
        val e = LatencyPathEstimator(relayAboveMs = 80.0, directBelowMs = 50.0)
        assertEquals(StreamPath.DIRECT, e.estimate(12.0, null))
        assertEquals(StreamPath.RELAY, e.estimate(120.0, StreamPath.DIRECT))
        assertEquals(StreamPath.RELAY, e.estimate(65.0, StreamPath.RELAY))
        assertEquals(StreamPath.DIRECT, e.estimate(65.0, StreamPath.DIRECT))
    }

    @Test
    fun `selects by path and phone limits`() {
        assertEquals("2160p60", StreamProfiles.select(stream, StreamPath.DIRECT).tier)
        assertEquals("2160p60", StreamProfiles.select(stream, StreamPath.LOCAL).tier)
        assertEquals("1080p60", StreamProfiles.select(stream, StreamPath.RELAY).tier)
        assertEquals("1440p60", StreamProfiles.select(stream, StreamPath.DIRECT, maxHeight = 1600).tier)
        assertEquals("1080p30", StreamProfiles.select(stream, StreamPath.DIRECT, maxHeight = 1080, maxFps = 30).tier)
        // Nothing fits: lowest rung.
        assertEquals("1080p30", StreamProfiles.select(stream, StreamPath.DIRECT, maxHeight = 720).tier)
    }

    @Test
    fun `falls back to h264 with a higher bitrate when the phone lacks the codec`() {
        val chosen = StreamProfiles.select(stream, StreamPath.DIRECT, maxHeight = 1440, supportedCodecs = setOf("h264"))
        assertEquals("h264", chosen.codec)
        assertEquals(41_500, chosen.bitrateKbps)
        // Relay keeps its bandwidth cap.
        val relay = StreamProfiles.select(stream, StreamPath.RELAY, supportedCodecs = setOf("h264"))
        assertEquals(12_000, relay.bitrateKbps)
    }

    @Test
    fun `step down and describe`() {
        assertEquals("1440p60", StreamProfiles.stepDown(stream, StreamPath.DIRECT, stream.direct)?.tier)
        assertNull(StreamProfiles.stepDown(stream, StreamPath.RELAY, p("1080p30", 1080, 30, 6_000)))
        assertEquals("3840×2160 · 60 FPS · HEVC (H.265) · 50 Mbps", StreamProfiles.describe(stream.direct))
        assertEquals("1920×1080 · 30 FPS · H.264 · 6.5 Mbps", StreamProfiles.describe(p("1080p30", 1080, 30, 6_500, "h264")))
    }

    @Test
    fun `empty ladder falls back to head profile`() {
        val bare = stream.copy(ladder = StreamLadder())
        assertEquals(listOf(bare.relay), StreamProfiles.ladder(bare, StreamPath.RELAY))
    }
}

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
        ladder = StreamLadder(
            direct = listOf(p("2160p60", 2160, 60, 50_000), p("1440p60", 1440, 60, 25_000), p("1080p60", 1080, 60, 12_000), p("1080p30", 1080, 30, 6_000)),
        ),
    )

    @Test
    fun `hysteresis needs two consecutive identical samples`() {
        val h = PathHysteresis<LinkQuality>()
        assertEquals(LinkQuality.GOOD, h.observe(LinkQuality.GOOD)) // first sample adopted
        assertNull(h.observe(LinkQuality.HIGH_LATENCY))
        assertNull(h.observe(LinkQuality.GOOD)) // flap resets the candidate
        assertNull(h.observe(LinkQuality.HIGH_LATENCY))
        assertEquals(LinkQuality.HIGH_LATENCY, h.observe(LinkQuality.HIGH_LATENCY))
        assertEquals(LinkQuality.HIGH_LATENCY, h.current)
        assertNull(h.observe(LinkQuality.HIGH_LATENCY))
        assertNull(h.observe(LinkQuality.GOOD))
        assertEquals(LinkQuality.GOOD, h.observe(LinkQuality.GOOD))
    }

    @Test
    fun `hysteresis with initial value and custom threshold`() {
        val h = PathHysteresis(required = 3, initial = LinkQuality.GOOD)
        assertNull(h.observe(LinkQuality.HIGH_LATENCY))
        assertNull(h.observe(LinkQuality.HIGH_LATENCY))
        assertEquals(LinkQuality.HIGH_LATENCY, h.observe(LinkQuality.HIGH_LATENCY))
    }

    @Test
    fun `there is no relay path to report`() {
        assertEquals(listOf("direct", "local"), StreamPath.entries.map { it.wire })
        assertNull(StreamPath.fromWire("relay"))
    }

    @Test
    fun `slow links never turn into a relay report`() {
        // 4G and cross-city links: 80-400 ms connect latency, still a direct path. Reporting relay would make the
        // server end the session (409 DIRECT_REQUIRED), so latency must only ever change the quality advice.
        val advisor = StreamAdvisor()
        val reports = mutableListOf<StreamPath>()
        advisor.onReachable()?.let { reports += it }
        for (latency in listOf(80.0, 95.0, 180.0, 250.0, 400.0, 400.0, 30.0, 30.0)) {
            advisor.onLatency(latency)
            advisor.onReachable()?.let { reports += it }
        }
        assertEquals(listOf(StreamPath.DIRECT), reports)
    }

    @Test
    fun `path is reported once, and not at all when the server already has it`() {
        val fresh = StreamAdvisor()
        assertEquals(StreamPath.DIRECT, fresh.onReachable())
        assertNull(fresh.onReachable())
        assertEquals(StreamPath.LOCAL, fresh.onReachable(StreamPath.LOCAL))

        val known = StreamAdvisor(initialPath = StreamPath.DIRECT)
        assertNull(known.onReachable())
    }

    @Test
    fun `advisor debounces link quality`() {
        val advisor = StreamAdvisor()
        assertEquals(LinkQuality.GOOD, advisor.onLatency(20.0))
        assertNull(advisor.onLatency(200.0))
        assertEquals(LinkQuality.HIGH_LATENCY, advisor.onLatency(220.0))
        assertNull(advisor.onLatency(120.0)) // dead band keeps the current value
        assertNull(advisor.onLatency(60.0))
        assertEquals(LinkQuality.GOOD, advisor.onLatency(40.0))
        val low = stream.ladder.direct[1]
        assertTrue(advisor.needsRestart(stream.direct, low))
        assertFalse(advisor.needsRestart(low, low.copy()))
        assertTrue(advisor.needsRestart(null, low))
    }

    @Test
    fun `latency estimator has a dead band`() {
        val e = LatencyQualityEstimator(highAboveMs = 150.0, goodBelowMs = 100.0)
        assertEquals(LinkQuality.GOOD, e.estimate(12.0, null))
        assertEquals(LinkQuality.HIGH_LATENCY, e.estimate(160.0, LinkQuality.GOOD))
        assertEquals(LinkQuality.HIGH_LATENCY, e.estimate(120.0, LinkQuality.HIGH_LATENCY))
        assertEquals(LinkQuality.GOOD, e.estimate(120.0, LinkQuality.GOOD))
        assertEquals(LinkQuality.GOOD, e.estimate(120.0, null))
    }

    @Test
    fun `selects by phone limits and link quality`() {
        assertEquals("2160p60", StreamProfiles.select(stream).tier)
        assertEquals("1440p60", StreamProfiles.select(stream, LinkQuality.HIGH_LATENCY).tier)
        assertEquals("1440p60", StreamProfiles.select(stream, maxHeight = 1600).tier)
        assertEquals("1080p60", StreamProfiles.select(stream, LinkQuality.HIGH_LATENCY, maxHeight = 1600).tier)
        assertEquals("1080p30", StreamProfiles.select(stream, maxHeight = 1080, maxFps = 30).tier)
        // Nothing fits: lowest rung, also when the link is slow.
        assertEquals("1080p30", StreamProfiles.select(stream, maxHeight = 720).tier)
        assertEquals("1080p30", StreamProfiles.select(stream, LinkQuality.HIGH_LATENCY, maxHeight = 720).tier)
    }

    @Test
    fun `falls back to h264 with a higher bitrate when the phone lacks the codec`() {
        val chosen = StreamProfiles.select(stream, maxHeight = 1440, supportedCodecs = setOf("h264"))
        assertEquals("h264", chosen.codec)
        assertEquals(41_500, chosen.bitrateKbps)
    }

    @Test
    fun `step down and describe`() {
        assertEquals("1440p60", StreamProfiles.stepDown(stream, stream.direct)?.tier)
        assertNull(StreamProfiles.stepDown(stream, p("1080p30", 1080, 30, 6_000)))
        assertEquals("3840×2160 · 60 FPS · HEVC (H.265) · 50 Mbps", StreamProfiles.describe(stream.direct))
        assertEquals("1920×1080 · 30 FPS · H.264 · 6.5 Mbps", StreamProfiles.describe(p("1080p30", 1080, 30, 6_500, "h264")))
    }

    @Test
    fun `empty ladder falls back to head profile`() {
        val bare = stream.copy(ladder = StreamLadder())
        assertEquals(listOf(bare.direct), StreamProfiles.ladder(bare))
    }
}

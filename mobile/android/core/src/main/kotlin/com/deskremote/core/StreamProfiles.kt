package com.deskremote.core

/**
 * Picks the profile to use from the server's negotiation and the phone's limits. Sessions are direct-only, so only
 * the direct ladder exists. The server already caps by the host display and codec; the phone adds its own decode
 * limits, and a high-latency link steps one rung down.
 */
object StreamProfiles {
    /** The direct ladder; falls back to the head profile when the server sent none. */
    fun ladder(stream: StreamNegotiation): List<StreamProfile> = stream.ladder.direct.ifEmpty { listOf(stream.direct) }

    /**
     * Highest profile whose height fits [maxHeight] (e.g. the decoder's max or the screen's long side; null = no
     * limit) and whose codec the phone decodes (H.264 is always assumed), one rung lower on a
     * [LinkQuality.HIGH_LATENCY] link. If the negotiated codec is unsupported, the profile is rewritten to H.264 with
     * the bitrate scaled up to keep quality (HEVC ≈ 60 %, AV1 ≈ 50 % of H.264).
     */
    fun select(
        stream: StreamNegotiation,
        quality: LinkQuality = LinkQuality.GOOD,
        maxHeight: Int? = null,
        supportedCodecs: Set<String> = setOf("h264", "hevc", "av1"),
        maxFps: Int? = null,
    ): StreamProfile {
        val ladder = ladder(stream)
        var index = ladder.indexOfFirst { (maxHeight == null || it.height <= maxHeight) && (maxFps == null || it.fps <= maxFps) }
        if (index < 0) index = ladder.lastIndex
        if (quality == LinkQuality.HIGH_LATENCY) index = minOf(index + 1, ladder.lastIndex)
        return adaptCodec(ladder[index], supportedCodecs)
    }

    /** Next lower rung below [current] on the ladder, or null at the bottom. */
    fun stepDown(stream: StreamNegotiation, current: StreamProfile): StreamProfile? {
        val ladder = ladder(stream)
        val index = ladder.indexOfFirst { it.tier == current.tier }
        return if (index >= 0 && index + 1 < ladder.size) ladder[index + 1] else null
    }

    fun adaptCodec(profile: StreamProfile, supported: Set<String>, capKbps: Int? = null): StreamProfile {
        if (profile.codec == "h264" || profile.codec in supported) return profile
        val factor = when (profile.codec) {
            "av1" -> 2.0
            "hevc" -> 1.0 / 0.6
            else -> 1.0
        }
        var kbps = ((profile.bitrateKbps * factor) / 500).toInt() * 500
        if (capKbps != null) kbps = minOf(kbps, capKbps)
        return profile.copy(codec = "h264", bitrateKbps = kbps)
    }

    /** Human label for Moonlight's settings, e.g. `2560×1440 · 60 FPS · HEVC · 25 Mbps`. */
    fun describe(profile: StreamProfile): String {
        val codec = when (profile.codec) {
            "hevc" -> "HEVC (H.265)"
            "av1" -> "AV1"
            else -> "H.264"
        }
        val mbps = profile.bitrateKbps / 1000.0
        val rate = if (mbps == Math.floor(mbps)) "${mbps.toInt()} Mbps" else "%.1f Mbps".format(mbps)
        return "${profile.width}×${profile.height} · ${profile.fps} FPS · $codec · $rate"
    }
}

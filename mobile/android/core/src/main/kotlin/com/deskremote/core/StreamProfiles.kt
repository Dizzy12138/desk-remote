package com.deskremote.core

/**
 * Picks the profile to use from the server's negotiation for the measured path and the phone's limits.
 * The server already caps by the host display, codec and relay bandwidth; the phone adds its own decode limits.
 */
object StreamProfiles {
    /** Ladder for [path]; `local` uses the direct ladder (no relay cap). Falls back to the head profile. */
    fun ladder(stream: StreamNegotiation, path: StreamPath): List<StreamProfile> {
        val list = if (path == StreamPath.RELAY) stream.ladder.relay else stream.ladder.direct
        val head = if (path == StreamPath.RELAY) stream.relay else stream.direct
        return list.ifEmpty { listOf(head) }
    }

    /**
     * Highest profile whose height fits [maxHeight] (e.g. the decoder's max or the screen's long side; null = no
     * limit) and whose codec the phone decodes (H.264 is always assumed). If the negotiated codec is unsupported,
     * the profile is rewritten to H.264 with the bitrate scaled up to keep quality (HEVC ≈ 60 %, AV1 ≈ 50 % of H.264).
     */
    fun select(
        stream: StreamNegotiation,
        path: StreamPath,
        maxHeight: Int? = null,
        supportedCodecs: Set<String> = setOf("h264", "hevc", "av1"),
        maxFps: Int? = null,
    ): StreamProfile {
        val ladder = ladder(stream, path)
        val fitting = ladder.firstOrNull { (maxHeight == null || it.height <= maxHeight) && (maxFps == null || it.fps <= maxFps) }
            ?: ladder.last()
        return adaptCodec(fitting, supportedCodecs, if (path == StreamPath.RELAY) stream.relay.bitrateKbps else null)
    }

    /** Next lower rung below [current] on the same ladder, or null at the bottom. */
    fun stepDown(stream: StreamNegotiation, path: StreamPath, current: StreamProfile): StreamProfile? {
        val ladder = ladder(stream, path)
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

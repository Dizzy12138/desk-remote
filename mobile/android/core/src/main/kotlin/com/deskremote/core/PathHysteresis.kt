package com.deskremote.core

/**
 * Debounces path observations: the reported value changes only after [required] consecutive identical samples
 * that differ from the current one (default 2, per docs/session-controls-api.md). The first sample is adopted
 * immediately (the path was already measured when the session started).
 */
class PathHysteresis<T : Any>(private val required: Int = 2, initial: T? = null) {
    init {
        require(required >= 1)
    }

    var current: T? = initial
        private set
    private var candidate: T? = null
    private var count = 0

    /** Feeds one probe result; returns the new value when the stable value changed, else null. */
    fun observe(sample: T): T? {
        if (current == null) {
            current = sample
            return sample
        }
        if (sample == current) {
            candidate = null
            count = 0
            return null
        }
        if (sample == candidate) count += 1 else {
            candidate = sample
            count = 1
        }
        if (count >= required) {
            current = sample
            candidate = null
            count = 0
            return sample
        }
        return null
    }

    fun reset(value: T? = null) {
        current = value
        candidate = null
        count = 0
    }
}

/**
 * Path reported to `POST /v1/sessions/:id/stream`. Desk Remote is direct-only: the server ends any session that
 * reports `relay` (409 `DIRECT_REQUIRED`), so the app has no relay value at all and never reports one from a guess.
 */
enum class StreamPath(val wire: String, val label: String) {
    DIRECT("direct", "直连"),
    LOCAL("local", "局域网");

    companion object {
        /** `relay` (a legacy lease) and unknown values read as null. */
        fun fromWire(value: String?): StreamPath? = entries.firstOrNull { it.wire == value }
    }
}

/** How responsive the direct link to the host is; only used to suggest a lighter stream profile. */
enum class LinkQuality(val label: String) {
    GOOD("良好"),
    HIGH_LATENCY("延迟较高");
}

/**
 * Android cannot run `tailscale ping` (the Tailscale app is a separate process), so the app measures the TCP connect
 * latency to the host's Sunshine port over the mesh. Latency says nothing about *which* path carries the traffic
 * (4G, cross-city or overseas links are slow but direct), so it only drives the quality advice, never the reported
 * path. Thresholds have a dead band to avoid flapping.
 */
class LatencyQualityEstimator(
    private val highAboveMs: Double = 150.0,
    private val goodBelowMs: Double = 100.0,
) {
    init {
        require(goodBelowMs <= highAboveMs)
    }

    fun estimate(latencyMs: Double, previous: LinkQuality?): LinkQuality = when {
        latencyMs >= highAboveMs -> LinkQuality.HIGH_LATENCY
        latencyMs <= goodBelowMs -> LinkQuality.GOOD
        else -> previous ?: LinkQuality.GOOD
    }
}

/**
 * Decides what to report to `POST /v1/sessions/:id/stream` and when the recommended profile changes.
 * - The path is reported only after the host answered over the mesh ([onReachable]), only as `direct` (or `local`),
 *   and only once per value. A failed probe reports nothing: the server keeps the session and the renewals decide
 *   whether it is still alive.
 * - Latency samples are debounced ([required] identical samples) into a [LinkQuality].
 * Per the API contract the client then restarts Moonlight with the new parameters (on Android: tells the user to
 * change Moonlight's settings).
 */
class StreamAdvisor(
    required: Int = 2,
    initialPath: StreamPath? = null,
    private val estimator: LatencyQualityEstimator = LatencyQualityEstimator(),
) {
    private val quality = PathHysteresis<LinkQuality>(required)
    var reportedPath: StreamPath? = initialPath
        private set

    val currentQuality: LinkQuality? get() = quality.current

    /** The host answered over the mesh. Returns the path to report now, or null when it was already reported. */
    fun onReachable(path: StreamPath = StreamPath.DIRECT): StreamPath? {
        if (path == reportedPath) return null
        reportedPath = path
        return path
    }

    /** Feeds one latency sample; returns the new quality when the debounced value changed, else null. */
    fun onLatency(latencyMs: Double): LinkQuality? = quality.observe(estimator.estimate(latencyMs, quality.current))

    /** True when the recommendation differs from what is running (tier, bitrate or codec). */
    fun needsRestart(running: StreamProfile?, recommended: StreamProfile): Boolean =
        running == null || running.tier != recommended.tier || running.bitrateKbps != recommended.bitrateKbps ||
            running.codec != recommended.codec
}

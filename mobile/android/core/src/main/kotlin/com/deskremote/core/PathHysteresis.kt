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

enum class StreamPath(val wire: String, val label: String) {
    DIRECT("direct", "直连"),
    RELAY("relay", "中继"),
    LOCAL("local", "局域网");

    companion object {
        fun fromWire(value: String?): StreamPath? = entries.firstOrNull { it.wire == value }
    }
}

/**
 * Android cannot run `tailscale ping` (the Tailscale app is a separate process), so the app estimates the path from
 * the TCP connect latency to the host's Sunshine port over the mesh. It is a heuristic: DERP relays add a detour, so
 * latency well above the direct baseline usually means relayed. Thresholds have a dead band to avoid flapping.
 */
class LatencyPathEstimator(
    private val relayAboveMs: Double = 80.0,
    private val directBelowMs: Double = 50.0,
) {
    init {
        require(directBelowMs <= relayAboveMs)
    }

    fun estimate(latencyMs: Double, previous: StreamPath?): StreamPath = when {
        latencyMs >= relayAboveMs -> StreamPath.RELAY
        latencyMs <= directBelowMs -> StreamPath.DIRECT
        else -> previous ?: StreamPath.DIRECT
    }
}

/**
 * Decides when to report the measured path to `POST /v1/sessions/:id/stream`: when the debounced path changes,
 * or when the recommended profile differs from the one running. Per the API contract the client then restarts
 * Moonlight with the new parameters (on Android: tells the user to change Moonlight's settings).
 */
class StreamAdvisor(required: Int = 2, initialPath: StreamPath? = null) {
    private val hysteresis = PathHysteresis(required, initialPath)
    var reportedPath: StreamPath? = initialPath
        private set

    val currentPath: StreamPath? get() = hysteresis.current

    /** Returns the path to report now, or null when nothing changed. */
    fun onProbe(sample: StreamPath): StreamPath? {
        val changed = hysteresis.observe(sample) ?: return null
        if (changed == reportedPath) return null
        reportedPath = changed
        return changed
    }

    /** True when the server's recommendation differs from what is running (tier or bitrate). */
    fun needsRestart(running: StreamProfile?, recommended: StreamProfile): Boolean =
        running == null || running.tier != recommended.tier || running.bitrateKbps != recommended.bitrateKbps ||
            running.codec != recommended.codec
}

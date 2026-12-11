package com.deskremote.core

import java.io.IOException
import kotlin.math.min
import kotlin.random.Random

/**
 * Exponential backoff: `initialDelayMs * multiplier^(attempt-1)`, capped at [maxDelayMs], with optional jitter.
 * [maxAttempts] counts consecutive failures without progress; progress resets the counter.
 */
data class RetryPolicy(
    val maxAttempts: Int = 8,
    val initialDelayMs: Long = 500,
    val maxDelayMs: Long = 30_000,
    val multiplier: Double = 2.0,
    /** 0.0 = deterministic; 0.2 = ±20 %. */
    val jitter: Double = 0.2,
    val random: Random = Random.Default,
) {
    fun delayFor(attempt: Int): Long {
        val base = initialDelayMs * Math.pow(multiplier, (attempt - 1).coerceAtLeast(0).toDouble())
        val capped = min(base, maxDelayMs.toDouble())
        val factor = if (jitter > 0) 1 + random.nextDouble(-jitter, jitter) else 1.0
        return (capped * factor).toLong().coerceIn(0, maxDelayMs)
    }

    companion object {
        /** True for failures worth retrying: transport errors and transient HTTP statuses. */
        fun isRetryable(error: Throwable): Boolean = when (error) {
            is CancelledException -> false
            is ChecksumMismatchException -> false
            is DeskApiException -> error.isTransient
            // An interrupted thread (coroutine cancelled through runInterruptible) must stop, whatever the I/O error
            // looks like: InterruptedIOException from okio, ClosedByInterruptException from a FileChannel, ...
            is IOException -> !Thread.currentThread().isInterrupted
            else -> false
        }
    }
}

/** Thrown when a transfer is cancelled through its cancellation check. */
class CancelledException : IOException("已取消")

/** Sleeps between attempts; replaced in tests. */
fun interface Sleeper {
    fun sleep(ms: Long)

    companion object {
        val Real = Sleeper { if (it > 0) Thread.sleep(it) }
    }
}

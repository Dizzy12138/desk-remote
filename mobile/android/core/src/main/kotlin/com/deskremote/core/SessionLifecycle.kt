package com.deskremote.core

import kotlinx.coroutines.CancellationException
import kotlinx.coroutines.Dispatchers
import kotlinx.coroutines.delay
import kotlinx.coroutines.runInterruptible
import kotlinx.coroutines.withContext
import kotlin.coroutines.CoroutineContext

/** The two calls the lifecycle needs; [ControllerApi] implements them through [ControllerSessionBackend]. */
interface SessionBackend {
    suspend fun inspect(lease: String): SessionState
    suspend fun renew(lease: String)
}

class ControllerSessionBackend(
    private val api: ControllerApi,
    private val io: CoroutineContext = Dispatchers.IO,
) : SessionBackend {
    override suspend fun inspect(lease: String): SessionState = withContext(io) { runInterruptible { api.session(lease) } }
    override suspend fun renew(lease: String) = withContext(io) { runInterruptible { api.renew(lease) } }
}

/** Why a session stopped. */
sealed interface SessionEnd {
    /** Host rejected the request (403 `SESSION_REJECTED`). */
    data class Rejected(val error: DeskApiException) : SessionEnd
    /** Host did not confirm in time (409 `CONSENT_TIMEOUT`). */
    data class ConsentTimeout(val error: DeskApiException) : SessionEnd
    /** Host user disconnected (409 `SESSION_DISCONNECTED`). */
    data class Disconnected(val error: DeskApiException) : SessionEnd
    /** Lease lapsed or was released elsewhere (409 `SESSION_EXPIRED`). */
    data class Expired(val error: DeskApiException?) : SessionEnd
    /** Access revoked or another non-recoverable server error. */
    data class Failed(val error: Throwable) : SessionEnd

    companion object {
        fun from(error: DeskApiException): SessionEnd = when (error.code) {
            DeskApiException.SESSION_REJECTED -> Rejected(error)
            DeskApiException.CONSENT_TIMEOUT -> ConsentTimeout(error)
            DeskApiException.SESSION_DISCONNECTED -> Disconnected(error)
            DeskApiException.SESSION_EXPIRED -> Expired(error)
            else -> Failed(error)
        }
    }
}

class SessionEndedException(val end: SessionEnd) : Exception(
    when (end) {
        is SessionEnd.Rejected -> end.error.message
        is SessionEnd.ConsentTimeout -> end.error.message
        is SessionEnd.Disconnected -> end.error.message
        is SessionEnd.Expired -> end.error?.message ?: "会话已过期"
        is SessionEnd.Failed -> end.error.message
    },
)

/**
 * Session lifecycle:
 * - [awaitConsent] polls `GET /v1/sessions/:id` while the host has not confirmed (`state: pending`);
 * - [keepAlive] renews the lease (`PATCH /v1/sessions/:id`) every [renewIntervalMs] (server lease is 45 s).
 *
 * Transport errors are retried quickly; the session is only declared lost when the server says so, or when no
 * renewal has succeeded for [leaseMs] (the server will have expired it by then).
 */
class SessionLifecycle(
    private val backend: SessionBackend,
    private val renewIntervalMs: Long = 15_000,
    private val pollIntervalMs: Long = 2_000,
    private val retryIntervalMs: Long = 3_000,
    private val leaseMs: Long = 45_000,
    private val consentTimeoutMs: Long = 90_000,
    /**
     * Monotonic milliseconds. Time spent *inside* a renew / poll call counts towards the lease too: a call that
     * hangs for 30 s on a dead link must not be invisible to the 45 s budget.
     */
    private val clock: () -> Long = { System.nanoTime() / 1_000_000 },
) {
    /** Returns the active session, or throws [SessionEndedException]. */
    suspend fun awaitConsent(lease: String, onPoll: (SessionState) -> Unit = {}): SessionState {
        var waited = 0L
        var lastError: Throwable? = null
        while (true) {
            val started = clock()
            try {
                val state = backend.inspect(lease)
                onPoll(state)
                if (state.isActive) return state
                lastError = null
            } catch (e: CancellationException) {
                throw e
            } catch (e: DeskApiException) {
                if (!e.isTransient) throw SessionEndedException(SessionEnd.from(e))
                lastError = e
            } catch (e: java.io.IOException) {
                lastError = e
            } finally {
                waited += (clock() - started).coerceAtLeast(0)
            }
            if (waited >= consentTimeoutMs) {
                throw SessionEndedException(lastError?.let { SessionEnd.Failed(it) } ?: SessionEnd.Expired(null))
            }
            delay(pollIntervalMs)
            waited += pollIntervalMs
        }
    }

    /**
     * Renews until cancelled (returns nothing) or until the session ends (returns the reason). Cancel the calling
     * coroutine when the user ends the session.
     */
    suspend fun keepAlive(lease: String, onRenewed: () -> Unit = {}): SessionEnd {
        var sinceSuccess = 0L
        var failing = false
        while (true) {
            val interval = if (failing) retryIntervalMs else renewIntervalMs
            delay(interval)
            sinceSuccess += interval
            val started = clock()
            try {
                backend.renew(lease)
                sinceSuccess = 0
                failing = false
                onRenewed()
                continue
            } catch (e: CancellationException) {
                throw e
            } catch (e: DeskApiException) {
                if (!e.isTransient) {
                    // The renew route only says SESSION_EXPIRED; ask once more for the precise reason.
                    val precise = try {
                        backend.inspect(lease)
                        null
                    } catch (c: CancellationException) {
                        throw c
                    } catch (other: Exception) {
                        other as? DeskApiException
                    }
                    return SessionEnd.from(precise ?: e)
                }
            } catch (e: java.io.IOException) {
                // keep trying
            }
            failing = true
            sinceSuccess += (clock() - started).coerceAtLeast(0)
            if (sinceSuccess >= leaseMs) return SessionEnd.Expired(null)
        }
    }
}

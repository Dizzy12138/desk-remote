package com.deskremote.core

import kotlinx.coroutines.ExperimentalCoroutinesApi
import kotlinx.coroutines.launch
import kotlinx.coroutines.test.advanceTimeBy
import kotlinx.coroutines.test.currentTime
import kotlinx.coroutines.test.runTest
import org.junit.jupiter.api.Test
import java.io.IOException
import kotlin.test.assertEquals
import kotlin.test.assertFailsWith
import kotlin.test.assertIs
import kotlin.test.assertTrue

@OptIn(ExperimentalCoroutinesApi::class)
class SessionLifecycleTest {
    private fun state(s: String) = SessionState(lease = LEASE, state = s)

    private class FakeBackend(
        val inspects: ArrayDeque<() -> SessionState> = ArrayDeque(),
        val renews: ArrayDeque<() -> Unit> = ArrayDeque(),
    ) : SessionBackend {
        val renewTimes = mutableListOf<Long>()
        var clock: () -> Long = { 0 }
        override suspend fun inspect(lease: String): SessionState = inspects.removeFirst()()
        override suspend fun renew(lease: String) {
            renewTimes += clock()
            (renews.removeFirstOrNull() ?: {})()
        }
    }

    private fun expired(code: String = "SESSION_EXPIRED", status: Int = 409) = DeskApiException(status, code, "x")

    @Test
    fun `waits for consent while pending, tolerating transient errors`() = runTest {
        val backend = FakeBackend(ArrayDeque(listOf(
            { state("pending") },
            { throw IOException("offline") },
            { throw DeskApiException(503, "HTTP_503", "x") },
            { state("active").copy(address = "100.64.0.9") },
        )))
        val polls = mutableListOf<String>()
        val active = SessionLifecycle(backend, pollIntervalMs = 2_000).awaitConsent(LEASE) { polls += it.state }
        assertEquals("100.64.0.9", active.address)
        assertEquals(listOf("pending", "active"), polls)
        assertEquals(6_000, currentTime)
    }

    @Test
    fun `rejection ends waiting`() = runTest {
        val backend = FakeBackend(ArrayDeque(listOf({ state("pending") }, { throw expired("SESSION_REJECTED", 403) })))
        val error = assertFailsWith<SessionEndedException> { SessionLifecycle(backend).awaitConsent(LEASE) }
        assertIs<SessionEnd.Rejected>(error.end)
    }

    @Test
    fun `consent timeout from server`() = runTest {
        val backend = FakeBackend(ArrayDeque(listOf({ throw expired("CONSENT_TIMEOUT") })))
        val error = assertFailsWith<SessionEndedException> { SessionLifecycle(backend).awaitConsent(LEASE) }
        assertIs<SessionEnd.ConsentTimeout>(error.end)
    }

    @Test
    fun `renews every 15 seconds until cancelled`() = runTest {
        val backend = FakeBackend()
        backend.clock = { currentTime }
        val job = launch { SessionLifecycle(backend).keepAlive(LEASE) }
        advanceTimeBy(61_000)
        job.cancel()
        assertEquals(listOf(15_000L, 30_000L, 45_000L, 60_000L), backend.renewTimes)
    }

    @Test
    fun `transport errors retry quickly and recover`() = runTest {
        val backend = FakeBackend(renews = ArrayDeque(listOf({ throw IOException("x") }, { throw IOException("y") }, {})))
        backend.clock = { currentTime }
        var renewed = 0
        val job = launch { SessionLifecycle(backend).keepAlive(LEASE) { renewed++ } }
        advanceTimeBy(37_000)
        job.cancel()
        // 15 s fails, retry at 18 s fails, 21 s succeeds, then back to 15 s cadence (36 s).
        assertEquals(listOf(15_000L, 18_000L, 21_000L, 36_000L), backend.renewTimes)
        assertEquals(2, renewed)
    }

    @Test
    fun `host disconnect is reported with the precise reason`() = runTest {
        val backend = FakeBackend(
            inspects = ArrayDeque(listOf({ throw expired("SESSION_DISCONNECTED") })),
            renews = ArrayDeque(listOf({ throw expired() })),
        )
        val end = SessionLifecycle(backend).keepAlive(LEASE)
        assertIs<SessionEnd.Disconnected>(end)
    }

    @Test
    fun `gives up when no renewal succeeded for a whole lease`() = runTest {
        val backend = FakeBackend(renews = ArrayDeque(List(100) { { throw IOException("down") } }))
        val end = SessionLifecycle(backend).keepAlive(LEASE)
        assertIs<SessionEnd.Expired>(end)
        assertTrue(currentTime in 45_000..60_000, "ended at $currentTime")
    }

    @Test
    fun `time spent inside a hanging renew counts towards the lease`() = runTest {
        var now = 0L
        var calls = 0
        val backend = FakeBackend(renews = ArrayDeque(List(10) { { calls++; now += 30_000; throw IOException("timeout") } }))
        val lifecycle = SessionLifecycle(backend, clock = { now })
        val end = lifecycle.keepAlive(LEASE)
        assertIs<SessionEnd.Expired>(end)
        // 15 s wait + 30 s stuck in the call = a whole lease: no further attempts pretending the lease is alive.
        assertEquals(1, calls)
    }
}

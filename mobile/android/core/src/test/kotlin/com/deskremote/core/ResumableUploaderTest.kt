package com.deskremote.core

import okhttp3.mockwebserver.MockWebServer
import org.junit.jupiter.api.AfterEach
import org.junit.jupiter.api.BeforeEach
import org.junit.jupiter.api.Test
import org.junit.jupiter.api.io.TempDir
import java.io.File
import kotlin.test.assertContentEquals
import kotlin.test.assertEquals
import kotlin.test.assertFailsWith
import kotlin.test.assertTrue

class ResumableUploaderTest {
    private lateinit var server: MockWebServer
    private val fake = FakeUploadServer()
    private val sleeper = RecordingSleeper()

    @TempDir
    lateinit var dir: File

    @BeforeEach
    fun start() {
        server = MockWebServer()
        server.dispatcher = fake
        server.start()
    }

    @AfterEach
    fun stop() = server.shutdown()

    private fun source(bytes: ByteArray): FileUploadSource {
        val file = File(dir, "报告 2026.bin").apply { writeBytes(bytes) }
        fake.truth = bytes
        return FileUploadSource(file)
    }

    private fun uploader(chunk: Int = 1000) =
        ResumableUploader(server.api(), chunk, RetryPolicy(maxAttempts = 5, initialDelayMs = 100, jitter = 0.0), sleeper)

    @Test
    fun `uploads in chunks with X-Desk-Offset and completes`() {
        val bytes = randomBytes(3_500)
        val progress = mutableListOf<UploadProgress>()
        var checkpoint: UploadCheckpoint? = null
        val result = uploader().upload(LEASE, source(bytes), onCheckpoint = { checkpoint = it }, onProgress = { progress += it })

        assertTrue(result.complete)
        assertEquals(sha256(bytes), result.sha256)
        assertContentEquals(bytes, fake.received.toByteArray())
        assertEquals(listOf(0L, 1000L, 2000L, 3000L), fake.putOffsets.toList())
        assertEquals(sha256(bytes), fake.declaredSha)
        assertEquals(UPLOAD_ID, checkpoint?.uploadId)
        assertTrue(progress.any { it is UploadProgress.Hashing })
        assertEquals(UploadProgress.Sending(3_500, 3_500), progress.last())
        assertTrue(sleeper.delays.isEmpty())
    }

    @Test
    fun `default chunk is 8 MiB and never exceeds the server chunk limit`() {
        assertEquals(8 * 1024 * 1024, ResumableUploader.DEFAULT_CHUNK)
        server.shutdown()
        val limited = FakeUploadServer(chunkLimit = 700)
        server = MockWebServer().apply { dispatcher = limited; start() }
        val bytes = randomBytes(2_000)
        val file = File(dir, "a.bin").apply { writeBytes(bytes) }
        ResumableUploader(server.api(), 1_000, RetryPolicy(jitter = 0.0), sleeper).upload(LEASE, FileUploadSource(file))
        assertEquals(listOf(0L, 700L, 1400L), limited.putOffsets.toList())
        assertContentEquals(bytes, limited.received.toByteArray())
    }

    @Test
    fun `interrupted chunk resumes from the offset the server kept`() {
        val bytes = randomBytes(3_000)
        fake.faults[2] = FakeUploadServer.Fault.Interrupt(keep = 400) // second chunk: 400 of 1000 bytes arrive
        val result = uploader().upload(LEASE, source(bytes))

        assertTrue(result.complete)
        assertContentEquals(bytes, fake.received.toByteArray())
        // 0, 1000 (interrupted after 400 bytes), then resumed exactly at 1400.
        assertEquals(listOf(0L, 1000L, 1400L, 2400L), fake.putOffsets.toList())
        assertEquals(1, fake.statusQueries)
        assertEquals(listOf(100L), sleeper.delays.toList())
    }

    @Test
    fun `409 offset mismatch continues from the returned offset`() {
        val bytes = randomBytes(2_500)
        fake.faults[2] = FakeUploadServer.Fault.LateWriter(advance = 300)
        val result = uploader().upload(LEASE, source(bytes))

        assertTrue(result.complete)
        assertContentEquals(bytes, fake.received.toByteArray())
        assertEquals(listOf(0L, 1000L, 1300L, 2300L), fake.putOffsets.toList())
        assertTrue(sleeper.delays.isEmpty(), "a mismatch is not a failure: no backoff")
    }

    @Test
    fun `transient errors back off exponentially then succeed`() {
        val bytes = randomBytes(1_500)
        fake.faults[1] = FakeUploadServer.Fault.Status(503)
        fake.faults[2] = FakeUploadServer.Fault.Status(502)
        fake.faults[3] = FakeUploadServer.Fault.Status(429)
        val result = uploader().upload(LEASE, source(bytes))

        assertTrue(result.complete)
        assertEquals(listOf(100L, 200L, 400L), sleeper.delays.toList())
        assertContentEquals(bytes, fake.received.toByteArray())
    }

    @Test
    fun `gives up after max attempts without progress`() {
        val bytes = randomBytes(1_500)
        (1..10).forEach { fake.faults[it] = FakeUploadServer.Fault.Status(503) }
        val error = assertFailsWith<DeskApiException> { uploader().upload(LEASE, source(bytes)) }
        assertEquals(503, error.status)
        assertEquals(4, sleeper.delays.size)
    }

    @Test
    fun `resumes a checkpoint after restart without re-creating the upload`() {
        val bytes = randomBytes(3_000)
        val src = source(bytes)
        fake.declaredSize = 3_000
        fake.declaredSha = sha256(bytes)
        fake.received.write(bytes, 0, 1_700) // bytes received before the app was killed
        val checkpoint = UploadCheckpoint(LEASE, UPLOAD_ID, src.name, 3_000, sha256(bytes))
        val result = uploader().upload(LEASE, src, resume = checkpoint)

        assertTrue(result.complete)
        assertEquals(0, fake.created)
        assertEquals(listOf(1700L, 2700L), fake.putOffsets.toList())
        assertContentEquals(bytes, fake.received.toByteArray())
    }

    @Test
    fun `non transient errors fail immediately`() {
        fake.rejectCreate = true
        val tooLarge = assertFailsWith<DeskApiException> { uploader().upload(LEASE, source(randomBytes(10))) }
        assertEquals(413, tooLarge.status)
        assertEquals("FILE_TOO_LARGE", tooLarge.code)

        fake.rejectCreate = false
        fake.faults[1] = FakeUploadServer.Fault.Status(400)
        val bad = assertFailsWith<DeskApiException> { uploader().upload(LEASE, source(randomBytes(10))) }
        assertEquals(400, bad.status)
        assertTrue(sleeper.delays.isEmpty())
    }

    @Test
    fun `cancellation stops the upload`() {
        val bytes = randomBytes(5_000)
        var calls = 0
        assertFailsWith<CancelledException> {
            uploader().upload(LEASE, source(bytes), onProgress = { if (it is UploadProgress.Sending) calls++ }, cancelled = { calls >= 2 })
        }
        assertTrue(fake.putOffsets.size in 1..2)
    }

    @Test
    fun `a lost response to the last chunk is resolved from the published file list`() {
        val bytes = randomBytes(2_500)
        fake.faults[3] = FakeUploadServer.Fault.LoseResponse // the final chunk lands, its response does not
        val result = uploader().upload(LEASE, source(bytes))

        assertTrue(result.complete)
        assertEquals(UPLOAD_ID, result.id)
        assertEquals(2_500L, result.size)
        assertEquals(sha256(bytes), result.sha256)
        assertContentEquals(bytes, fake.received.toByteArray())
        assertEquals(listOf(0L, 1000L, 2000L), fake.putOffsets.toList(), "the file must not be sent again")
    }

    @Test
    fun `resuming a checkpoint whose upload was already published does not upload again`() {
        val bytes = randomBytes(1_200)
        val src = source(bytes)
        fake.declaredSize = 1_200
        fake.declaredSha = sha256(bytes)
        fake.published = true // the app died after the server completed the upload
        val checkpoint = UploadCheckpoint(LEASE, UPLOAD_ID, src.name, 1_200, sha256(bytes))
        val result = uploader().upload(LEASE, src, resume = checkpoint)

        assertTrue(result.complete)
        assertEquals(0, fake.created)
        assertTrue(fake.putOffsets.isEmpty())
    }

    @Test
    fun `a busy writer at the same offset backs off instead of failing at once`() {
        val bytes = randomBytes(1_500)
        (1..3).forEach { fake.faults[it] = FakeUploadServer.Fault.WriterBusy }
        val result = uploader().upload(LEASE, source(bytes))

        assertTrue(result.complete)
        assertContentEquals(bytes, fake.received.toByteArray())
        assertEquals(listOf(100L, 200L, 400L), sleeper.delays.toList())
        assertEquals(listOf(0L, 0L, 0L, 0L, 1000L), fake.putOffsets.toList())
    }

    @Test
    fun `an interrupted thread is never retried`() {
        try {
            Thread.currentThread().interrupt()
            assertTrue(!RetryPolicy.isRetryable(java.nio.channels.ClosedByInterruptException()))
            assertTrue(!RetryPolicy.isRetryable(java.io.InterruptedIOException("interrupted")))
        } finally {
            Thread.interrupted()
        }
        assertTrue(RetryPolicy.isRetryable(java.io.IOException("reset")))
    }
}

package com.deskremote.core

import okhttp3.Request
import okhttp3.mockwebserver.MockWebServer
import org.junit.jupiter.api.AfterEach
import org.junit.jupiter.api.BeforeEach
import org.junit.jupiter.api.Test
import org.junit.jupiter.api.io.TempDir
import java.io.File
import kotlin.test.assertContentEquals
import kotlin.test.assertEquals
import kotlin.test.assertFailsWith
import kotlin.test.assertFalse
import kotlin.test.assertNull
import kotlin.test.assertTrue

/** The resumable ranged download used for peer-to-peer files ([RangedFetcher]), against a Range-capable server. */
class RangedFetcherTest {
    private lateinit var server: MockWebServer
    private val bytes = randomBytes(200_000, seed = 3)
    private val fake = FakeDownloadServer(bytes)
    private val sleeper = RecordingSleeper()

    @TempDir
    lateinit var dir: File

    @BeforeEach
    fun start() {
        server = MockWebServer()
        server.dispatcher = fake
        server.start(java.net.InetAddress.getByName("127.0.0.1"), 0)
    }

    @AfterEach
    fun stop() = server.shutdown()

    private val client = testClient()

    private inner class Downloader {
        fun download(
            target: File,
            onProgress: (DownloadProgress) -> Unit = {},
        ): File = RangedFetcher(RetryPolicy(maxAttempts = 4, initialDelayMs = 50, jitter = 0.0), sleeper).fetch(
            { from ->
                val request = Request.Builder().url(server.url("/v1/sessions/$LEASE/files/$FILE_ID").newBuilder().host("127.0.0.1").build())
                    .apply { if (from > 0) header("Range", "bytes=$from-") }
                    .build()
                client.newCall(request).execute()
            },
            target, null, onProgress, { false },
        )
    }

    private fun downloader() = Downloader()

    @Test
    fun `downloads, verifies and renames`() {
        val target = File(dir, "out.bin")
        downloader().download(target)
        assertContentEquals(bytes, target.readBytes())
        assertFalse(PartFiles.partFile(target).exists())
        assertEquals(listOf<String?>(null), fake.ranges.toList())
    }

    @Test
    fun `interrupted download resumes with Range into the part file`() {
        fake.truncateAt[1] = 70_000
        val target = File(dir, "out.bin")
        val progress = mutableListOf<DownloadProgress>()
        downloader().download(target, onProgress = { progress += it })

        assertContentEquals(bytes, target.readBytes())
        assertEquals(2, fake.ranges.size)
        assertNull(fake.ranges[0])
        val resumedFrom = fake.ranges[1]!!.removePrefix("bytes=").removeSuffix("-").toLong()
        assertTrue(resumedFrom in 1..70_000, "resumed from $resumedFrom")
        assertEquals(1, sleeper.delays.size)
        assertTrue(progress.any { it is DownloadProgress.Retrying })
        assertTrue(progress.contains(DownloadProgress.Verifying))
    }

    @Test
    fun `existing part file is continued`() {
        val target = File(dir, "out.bin")
        PartFiles.partFile(target).writeBytes(bytes.copyOfRange(0, 123_456))
        downloader().download(target)
        assertEquals(listOf<String?>("bytes=123456-"), fake.ranges.toList())
        assertContentEquals(bytes, target.readBytes())
    }

    @Test
    fun `complete part file answered with 416 is verified and kept`() {
        val target = File(dir, "out.bin")
        PartFiles.partFile(target).writeBytes(bytes)
        downloader().download(target)
        assertEquals(listOf<String?>("bytes=200000-"), fake.ranges.toList())
        assertContentEquals(bytes, target.readBytes())
    }

    @Test
    fun `server ignoring Range restarts from zero`() {
        fake.ignoreRange = true
        val target = File(dir, "out.bin")
        PartFiles.partFile(target).writeBytes(bytes.copyOfRange(0, 1000))
        downloader().download(target)
        assertContentEquals(bytes, target.readBytes())
    }

    @Test
    fun `checksum mismatch deletes the part file and fails`() {
        fake.announcedSha = "0".repeat(64)
        val target = File(dir, "out.bin")
        assertFailsWith<ChecksumMismatchException> { downloader().download(target) }
        assertFalse(target.exists())
        assertFalse(PartFiles.partFile(target).exists())
        assertTrue(sleeper.delays.isEmpty())
    }

    @Test
    fun `corrupted part file is detected by the checksum`() {
        val target = File(dir, "out.bin")
        val corrupted = bytes.copyOfRange(0, 50_000).also { it[10] = (it[10] + 1).toByte() }
        PartFiles.partFile(target).writeBytes(corrupted)
        assertFailsWith<ChecksumMismatchException> { downloader().download(target) }
        assertFalse(PartFiles.partFile(target).exists())
        // A fresh attempt then succeeds.
        downloader().download(target)
        assertContentEquals(bytes, target.readBytes())
    }

    @Test
    fun `content range parsing`() {
        assertEquals(Triple(100L, 199L, 1000L), PartFiles.parseContentRange("bytes 100-199/1000"))
        assertNull(PartFiles.parseContentRange("bytes */1000"))
        assertEquals(1000L, PartFiles.parseTotal("bytes */1000"))
    }
}

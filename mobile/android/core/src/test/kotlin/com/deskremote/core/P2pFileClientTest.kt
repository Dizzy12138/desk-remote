package com.deskremote.core

import okhttp3.mockwebserver.MockWebServer
import org.junit.jupiter.api.AfterEach
import org.junit.jupiter.api.BeforeEach
import org.junit.jupiter.api.Test
import org.junit.jupiter.api.io.TempDir
import java.io.File
import java.net.InetAddress
import kotlin.test.assertContentEquals
import kotlin.test.assertEquals
import kotlin.test.assertFailsWith
import kotlin.test.assertFalse
import kotlin.test.assertNull
import kotlin.test.assertTrue

class P2pFileClientTest {
    private lateinit var server: MockWebServer
    private val peer = FakePeer()
    private val sleeper = RecordingSleeper()

    @TempDir
    lateinit var dir: File

    @BeforeEach
    fun start() {
        server = MockWebServer()
        server.dispatcher = peer
        server.start()
    }

    @AfterEach
    fun stop() = server.shutdown()

    private fun client() = peerClient(server.peerEndpoint(), sleeper)

    private fun source(bytes: ByteArray, name: String = "季度 报告.bin") =
        FileUploadSource(File(dir, name).apply { writeBytes(bytes) })

    @Test
    fun `ping sends the bearer token and the real mesh address as Host`() {
        assertTrue(client().ping())
        val request = peer.requests.single()
        assertEquals("Bearer $P2P_TOKEN", request.getHeader("Authorization"))
        assertEquals("127.0.0.1:${server.port}", request.getHeader("Host"))
    }

    @Test
    fun `ping fails fast on a wrong token, a dead peer and a silent peer`() {
        assertFalse(peerClient(P2pEndpoint("127.0.0.1", server.port, "wrong"), sleeper).ping())

        peer.pingDown = true
        val started = System.nanoTime()
        assertFalse(client().ping())
        val elapsedMs = (System.nanoTime() - started) / 1_000_000
        assertTrue(elapsedMs < 4_000, "ping took $elapsedMs ms")

        val port = server.port
        server.shutdown()
        assertFalse(peerClient(P2pEndpoint("127.0.0.1", port, P2P_TOKEN), sleeper).ping())
    }

    @Test
    fun `upload streams the file with the spec headers`() {
        val bytes = randomBytes(300_000)
        val progress = mutableListOf<UploadProgress>()
        val result = client().upload(P2P_FILE_ID, source(bytes), sha256(bytes), onProgress = { progress += it })

        assertTrue(result.complete)
        assertContentEquals(bytes, peer.received.toByteArray())
        assertEquals(listOf(0L), peer.putOffsets.toList())
        assertEquals("%E5%AD%A3%E5%BA%A6%20%E6%8A%A5%E5%91%8A.bin", peer.putName)
        val put = peer.requests.last()
        assertEquals("300000", put.getHeader("X-Desk-File-Size"))
        assertEquals(sha256(bytes), put.getHeader("X-Desk-File-Sha256"))
        assertEquals(UploadProgress.Sending(300_000, 300_000), progress.last())
        assertEquals(0, peer.heads)
    }

    @Test
    fun `interrupted upload asks HEAD for the offset and resumes, 1 s then 3 s apart`() {
        val bytes = randomBytes(5_000)
        peer.putFaults[1] = FakeUploadServer.Fault.Interrupt(keep = 1_200)
        peer.putFaults[2] = FakeUploadServer.Fault.Status(503)
        val result = client().upload(P2P_FILE_ID, source(bytes), sha256(bytes))

        assertTrue(result.complete)
        assertContentEquals(bytes, peer.received.toByteArray())
        assertEquals(listOf(0L, 1_200L, 1_200L), peer.putOffsets.toList())
        assertEquals(2, peer.heads)
        assertEquals(listOf(1_000L, 3_000L), sleeper.delays.toList())
    }

    @Test
    fun `gives up after two retries`() {
        val bytes = randomBytes(2_000)
        peer.putFaults[1] = FakeUploadServer.Fault.Status(503)
        peer.putFaults[2] = FakeUploadServer.Fault.Status(503)
        peer.putFaults[3] = FakeUploadServer.Fault.Status(503)
        val error = assertFailsWith<DeskApiException> { client().upload(P2P_FILE_ID, source(bytes), sha256(bytes)) }
        assertEquals(503, error.status)
        assertEquals(3, peer.putOffsets.size)
        assertEquals(listOf(1_000L, 3_000L), sleeper.delays.toList())
    }

    @Test
    fun `offset mismatch continues from the host offset`() {
        val bytes = randomBytes(4_000)
        peer.received.write(bytes, 0, 1_500) // an earlier attempt of the same file id left 1500 bytes
        val result = client().upload(P2P_FILE_ID, source(bytes), sha256(bytes))
        assertTrue(result.complete)
        assertEquals(listOf(0L, 1_500L), peer.putOffsets.toList())
        assertContentEquals(bytes, peer.received.toByteArray())
        assertTrue(sleeper.delays.isEmpty())
    }

    @Test
    fun `checksum and auth failures are not retried`() {
        val bytes = randomBytes(1_000)
        val error = assertFailsWith<DeskApiException> { client().upload(P2P_FILE_ID, source(bytes), "0".repeat(64)) }
        assertEquals(422, error.status)
        assertEquals(1, peer.putOffsets.size)

        val unauthorized = assertFailsWith<DeskApiException> {
            peerClient(P2pEndpoint("127.0.0.1", server.port, "wrong"), sleeper).upload(P2P_FILE_ID, source(bytes), sha256(bytes))
        }
        assertEquals(401, unauthorized.status)
        assertTrue(sleeper.delays.isEmpty())
    }

    @Test
    fun `download resumes with Range into a part file and verifies the hash`() {
        val bytes = randomBytes(50_000)
        peer.offered = bytes
        peer.truncateAt[1] = 20_000
        val target = File(dir, "in/offered.bin")
        val file = client().download(P2P_FILE_ID, target, sha256(bytes))

        assertContentEquals(bytes, file.readBytes())
        assertFalse(ResumableDownloader.partFile(target).exists())
        assertEquals(listOf(null, "bytes=20000-"), peer.ranges.toList())
        assertEquals(listOf(1_000L), sleeper.delays.toList())
    }

    @Test
    fun `download with a different hash than offered fails without retrying`() {
        val bytes = randomBytes(10_000)
        peer.offered = bytes
        val target = File(dir, "x.bin")
        assertFailsWith<ChecksumMismatchException> { client().download(P2P_FILE_ID, target, "a".repeat(64)) }
        assertFalse(target.exists())
        assertFalse(ResumableDownloader.partFile(target).exists())
    }

    @Test
    fun `only mesh addresses are contacted`() {
        assertTrue(P2pFileClient.isMeshAddress(InetAddress.getByName("100.64.0.1")))
        assertTrue(P2pFileClient.isMeshAddress(InetAddress.getByName("100.127.255.254")))
        assertFalse(P2pFileClient.isMeshAddress(InetAddress.getByName("100.128.0.1")))
        assertFalse(P2pFileClient.isMeshAddress(InetAddress.getByName("192.168.1.10")))
        assertTrue(P2pFileClient.isMeshAddress(InetAddress.getByName("fd7a:115c:a1e0::1")))
        assertFalse(P2pFileClient.isMeshAddress(InetAddress.getByName("fd7a:115c:a1e1::1")))

        assertNull(P2pFileClient.parseIpLiteral("host.example.com"))
        assertNull(P2pFileClient.parseIpLiteral("300.1.1.1"))
        assertEquals("100.100.1.2", P2pFileClient.parseIpLiteral("100.100.1.2")?.hostAddress)

        assertFailsWith<IllegalArgumentException> { P2pFileClient(P2pEndpoint("192.168.1.10", 47900, P2P_TOKEN), testClient()) }
        assertFailsWith<IllegalArgumentException> { P2pFileClient(P2pEndpoint("desk.example.com", 47900, P2P_TOKEN), testClient()) }
        P2pFileClient(P2pEndpoint("100.101.102.103", 47900, P2P_TOKEN), testClient()) // accepted
    }

    @Test
    fun `file names are reduced to the base name and percent-encoded`() {
        assertEquals("a%20b%2Bc.txt", P2pFileClient.encodeFileName("C:\\Users\\x\\a b+c.txt"))
        assertEquals("%E6%96%87%E4%BB%B6.pdf", P2pFileClient.encodeFileName("/tmp/文件.pdf"))
    }
}

package com.deskremote.core

import kotlinx.serialization.json.Json
import kotlinx.serialization.json.jsonObject
import kotlinx.serialization.json.jsonPrimitive
import okhttp3.mockwebserver.Dispatcher
import okhttp3.mockwebserver.MockResponse
import okhttp3.mockwebserver.MockWebServer
import okhttp3.mockwebserver.RecordedRequest
import okio.Buffer
import org.junit.jupiter.api.AfterEach
import org.junit.jupiter.api.BeforeEach
import org.junit.jupiter.api.Test
import org.junit.jupiter.api.io.TempDir
import java.io.File
import java.util.concurrent.CopyOnWriteArrayList
import kotlin.test.assertContentEquals
import kotlin.test.assertEquals
import kotlin.test.assertFailsWith
import kotlin.test.assertFalse
import kotlin.test.assertIs
import kotlin.test.assertNotNull
import kotlin.test.assertNull
import kotlin.test.assertTrue

class FileTransfersTest {
    /** The p2p bookkeeping route of server/src/routes/experience.mjs; anything else (a retired relay route) is 410. */
    private class ApiServer : Dispatcher() {
        val delivered = CopyOnWriteArrayList<Map<String, String>>()
        val otherRequests = CopyOnWriteArrayList<String>()
        var deliveredStatus = 200

        override fun dispatch(request: RecordedRequest): MockResponse {
            val path = request.path ?: ""
            val base = "/v1/sessions/$LEASE/p2p-files"
            return when {
                request.method == "POST" && path == base -> {
                    val body = Json.parseToJsonElement(request.body.readUtf8()).jsonObject
                    delivered += body.mapValues { it.value.jsonPrimitive.content }
                    if (deliveredStatus != 200) json(deliveredStatus, """{"code":"X","message":"x"}""") else json(200, """{"ok":true}""")
                }
                else -> {
                    otherRequests += "${request.method} $path"
                    json(410, """{"code":"RELAY_DISABLED","message":"仅支持设备直连"}""")
                }
            }
        }
    }

    private lateinit var apiServer: MockWebServer
    private lateinit var peerServer: MockWebServer
    private val api = ApiServer()
    private val peer = FakePeer()
    private val sleeper = RecordingSleeper()

    @TempDir
    lateinit var dir: File

    @BeforeEach
    fun start() {
        apiServer = MockWebServer().apply { dispatcher = api; start() }
        peerServer = MockWebServer().apply { dispatcher = peer; start() }
    }

    @AfterEach
    fun stop() {
        apiServer.shutdown()
        peerServer.shutdown()
    }

    private fun transfers(): FileTransfers =
        FileTransfers(apiServer.api(), { peerClient(it, sleeper) }, sleeper, newFileId = { P2P_FILE_ID })

    private fun source(bytes: ByteArray): FileUploadSource = FileUploadSource(File(dir, "a.bin").apply { writeBytes(bytes) })

    private val offer get() = OfferedFile(P2P_FILE_ID, "offered.bin", peer.offered.size.toLong(), sha256(peer.offered))

    private fun assertDirectFailure(sending: Boolean, block: () -> Unit): DirectTransferException {
        val error = assertFailsWith<DirectTransferException> { block() }
        assertEquals(sending, error.sending)
        val expected = if (sending) "无法直连对方，文件未发送" else "无法直连对方，文件未接收"
        assertTrue(error.message!!.startsWith(expected), error.message)
        assertTrue(error.message!!.contains("手机热点"), error.message)
        assertTrue(error.message!!.contains("UDP"), error.message)
        assertFalse(error.message!!.contains("RELAY_DISABLED"))
        return error
    }

    // ------------------------------------------------------------------ controller → host

    @Test
    fun `sends over the mesh when the peer answers`() {
        val bytes = randomBytes(3_000)
        val outcome = transfers().send(peerServer.peerEndpoint(), source(bytes))

        assertEquals(P2P_FILE_ID, outcome.fileId)
        assertEquals(sha256(bytes), outcome.sha256)
        assertContentEquals(bytes, peer.received.toByteArray())
        assertTrue(api.delivered.isEmpty()) // the host reports `delivered`, not the sender
        assertTrue(api.otherRequests.isEmpty())
    }

    @Test
    fun `no p2p endpoint fails with direct guidance and never touches the server`() {
        assertDirectFailure(sending = true) { transfers().send(null, source(randomBytes(2_500))) }
        assertTrue(api.otherRequests.isEmpty())
        assertTrue(peer.requests.isEmpty())
    }

    @Test
    fun `unreachable peer fails before hashing`() {
        val endpoint = peerServer.peerEndpoint()
        peerServer.shutdown()
        val progress = mutableListOf<UploadProgress>()
        assertDirectFailure(sending = true) { transfers().send(endpoint, source(randomBytes(2_500)), onProgress = { progress += it }) }
        assertTrue(progress.isEmpty())
        assertTrue(api.otherRequests.isEmpty())
    }

    @Test
    fun `mid-transfer failure after two retries fails with direct guidance, no relay upload`() {
        val bytes = randomBytes(3_000)
        peer.putFaults[1] = PeerFault.Interrupt(keep = 1_000)
        peer.putFaults[2] = PeerFault.Interrupt(keep = 500)
        peer.putFaults[3] = PeerFault.Status(503)
        val error = assertDirectFailure(sending = true) { transfers().send(peerServer.peerEndpoint(), source(bytes)) }
        assertNotNull(error.cause)
        assertEquals(listOf(0L, 1_000L, 1_500L), peer.putOffsets.toList())
        assertTrue(api.otherRequests.isEmpty())
    }

    @Test
    fun `a deliberate refusal from the host keeps its own message`() {
        peer.putFaults[1] = PeerFault.Status(413)
        val error = assertFailsWith<DeskApiException> { transfers().send(peerServer.peerEndpoint(), source(randomBytes(1_000))) }
        assertEquals(413, error.status)
    }

    @Test
    fun `cancellation is reported as cancellation`() {
        val bytes = randomBytes(3_000)
        var calls = 0
        assertFailsWith<CancelledException> {
            transfers().send(peerServer.peerEndpoint(), source(bytes), cancelled = { ++calls > 3 })
        }
        assertTrue(api.otherRequests.isEmpty())
    }

    // ------------------------------------------------------------------ host → controller

    @Test
    fun `receives an offered file over the mesh and reports delivered`() {
        peer.offered = randomBytes(40_000)
        val target = File(dir, "offered.bin")
        val received = transfers().receive(LEASE, peerServer.peerEndpoint(), offer, target)

        assertTrue(received.recorded)
        assertContentEquals(peer.offered, target.readBytes())
        val record = api.delivered.single()
        assertEquals(P2P_FILE_ID, record["fileId"])
        assertEquals("delivered", record["stage"])
        assertEquals(sha256(peer.offered), record["sha256"])
        assertEquals("40000", record["size"])
        assertTrue(api.otherRequests.isEmpty())
    }

    @Test
    fun `download failure fails with direct guidance and leaves no part file`() {
        peer.offered = randomBytes(10_000)
        peer.getStatus = 503
        val target = File(dir, "offered.bin")
        assertDirectFailure(sending = false) { transfers().receive(LEASE, peerServer.peerEndpoint(), offer, target) }

        assertTrue(api.delivered.isEmpty())
        assertTrue(api.otherRequests.isEmpty()) // no `p2p-files/:id/relay` request
        assertFalse(target.exists())
        assertFalse(PartFiles.partFile(target).exists())
        assertEquals(listOf(1_000L, 3_000L), sleeper.delays.toList())
    }

    @Test
    fun `no endpoint or a dead peer fails with direct guidance`() {
        peer.offered = randomBytes(1_000)
        assertDirectFailure(sending = false) { transfers().receive(LEASE, null, offer, File(dir, "a")) }
        val endpoint = peerServer.peerEndpoint()
        peerServer.shutdown()
        assertDirectFailure(sending = false) { transfers().receive(LEASE, endpoint, offer, File(dir, "b")) }
        assertTrue(api.otherRequests.isEmpty())
    }

    @Test
    fun `a failed delivered record keeps the verified file`() {
        peer.offered = randomBytes(5_000)
        api.deliveredStatus = 403
        val target = File(dir, "offered.bin")
        val received = transfers().receive(LEASE, peerServer.peerEndpoint(), offer, target)
        assertFalse(received.recorded)
        assertTrue(target.exists())
        assertTrue(api.otherRequests.isEmpty())
    }

    // ------------------------------------------------------------------ events and models

    @Test
    fun `event stream parser yields named events and skips keep-alives`() {
        val text = ": keepalive\n\n" +
            "event: session\ndata: {\"lease\":\"x\",\"state\":\"active\"}\n\n" +
            "event: update\ndata: {\"type\":\"file-offered\",\"fileId\":\"$P2P_FILE_ID\",\"name\":\"a.txt\",\"size\":5,\"sha256\":\"AB\",\"direction\":\"host-to-controller\",\"via\":\"p2p\"}\n\n" +
            "data: line1\ndata: line2\n\n"
        val events = mutableListOf<ServerSentEvent>()
        ControllerEvents.read(Buffer().writeUtf8(text)) { events += it }
        assertEquals(listOf("session", "update", "message"), events.map { it.event })
        assertEquals("line1\nline2", events[2].data)

        val update = DeskJson.decodeFromString(SessionUpdate.serializer(), events[1].data)
        assertEquals(SessionUpdate.FILE_OFFERED, update.type)
        assertEquals(OfferedFile(P2P_FILE_ID, "a.txt", 5, "ab"), update.file)
        assertTrue(update.isFromHost)
    }

    @Test
    fun `listen delivers update events from the controller stream`() {
        val server = MockWebServer()
        server.enqueue(
            MockResponse().setHeader("Content-Type", "text/event-stream")
                .setBody("event: session\ndata: {}\n\nevent: update\ndata: {\"type\":\"file-delivered\",\"fileId\":\"$P2P_FILE_ID\"}\n\n"),
        )
        server.start(java.net.InetAddress.getByName("127.0.0.1"), 0)
        try {
            val updates = mutableListOf<SessionUpdate>()
            ControllerEvents(server.api()).listen(LEASE, onUpdate = { updates += it })
            assertEquals(listOf(SessionUpdate.FILE_DELIVERED), updates.map { it.type })
            val request = server.takeRequest()
            assertEquals("/v1/controller/events?lease=$LEASE", request.path)
            assertEquals("Bearer $KEY", request.getHeader("Authorization"))
        } finally {
            server.shutdown()
        }
    }

    @Test
    fun `cancel stops a listener blocked on a quiet stream`() {
        val server = MockWebServer()
        server.enqueue(
            MockResponse().setHeader("Content-Type", "text/event-stream")
                .setBody(": keepalive\n\n".repeat(50)).throttleBody(1, 1, java.util.concurrent.TimeUnit.SECONDS),
        )
        server.start(java.net.InetAddress.getByName("127.0.0.1"), 0)
        try {
            val events = ControllerEvents(server.api())
            val canceller = Thread { Thread.sleep(300); events.cancel() }.apply { start() }
            val started = System.nanoTime()
            assertFailsWith<java.io.IOException> { events.listen(LEASE, onUpdate = {}) }
            assertTrue((System.nanoTime() - started) / 1_000_000 < 3_000)
            canceller.join()
        } finally {
            server.shutdown()
        }
    }

    @Test
    fun `session state decodes the p2p endpoint`() {
        val state = DeskJson.decodeFromString(
            SessionState.serializer(),
            """{"lease":"$LEASE","state":"active","p2p":{"address":"100.64.1.2","port":47900,"token":"s3cr3t-value"}}""",
        )
        assertEquals(P2pEndpoint("100.64.1.2", 47900, "s3cr3t-value"), state.p2p)
        assertNull(DeskJson.decodeFromString(SessionState.serializer(), """{"lease":"$LEASE","state":"active","p2p":null}""").p2p)
        assertFalse(state.p2p.toString().contains("s3cr3t"))
    }
}

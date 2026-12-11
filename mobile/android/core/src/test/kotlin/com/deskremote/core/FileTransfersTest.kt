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
    /** The relay upload routes plus the p2p bookkeeping routes of server/src/routes/experience.mjs. */
    private class ApiServer : Dispatcher() {
        val uploads = FakeUploadServer()
        val delivered = CopyOnWriteArrayList<Map<String, String>>()
        val relayRequests = CopyOnWriteArrayList<String>()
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
                request.method == "POST" && path.startsWith("$base/") && path.endsWith("/relay") -> {
                    relayRequests += path.removePrefix("$base/").removeSuffix("/relay")
                    json(200, """{"ok":true}""")
                }
                else -> uploads.dispatch(request)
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

    private fun transfers(): FileTransfers {
        val controller = apiServer.api()
        return FileTransfers(
            controller,
            { peerClient(it, sleeper) },
            ResumableUploader(controller, 1_000, RetryPolicy(maxAttempts = 3, jitter = 0.0), sleeper),
            sleeper,
            newFileId = { P2P_FILE_ID },
        )
    }

    private fun source(bytes: ByteArray): FileUploadSource {
        api.uploads.truth = bytes
        return FileUploadSource(File(dir, "a.bin").apply { writeBytes(bytes) })
    }

    private val offer get() = OfferedFile(P2P_FILE_ID, "offered.bin", peer.offered.size.toLong(), sha256(peer.offered))

    // ------------------------------------------------------------------ controller → host

    @Test
    fun `sends over the mesh when the peer answers`() {
        val bytes = randomBytes(3_000)
        val routes = mutableListOf<TransferRoute>()
        val outcome = transfers().send(LEASE, peerServer.peerEndpoint(), source(bytes), onRoute = { routes += it })

        assertEquals(TransferRoute.DIRECT, outcome.route)
        assertEquals(P2P_FILE_ID, outcome.fileId)
        assertEquals(sha256(bytes), outcome.sha256)
        assertContentEquals(bytes, peer.received.toByteArray())
        assertEquals(listOf(TransferRoute.DIRECT), routes)
        assertEquals(0, api.uploads.created)
        assertTrue(api.delivered.isEmpty()) // the host reports `delivered`, not the sender
    }

    @Test
    fun `no p2p endpoint goes straight to the relay`() {
        val bytes = randomBytes(2_500)
        val outcome = transfers().send(LEASE, null, source(bytes))
        assertEquals(TransferRoute.RELAY, outcome.route)
        assertNull(outcome.directFailure)
        assertContentEquals(bytes, api.uploads.received.toByteArray())
        assertTrue(peer.requests.isEmpty())
    }

    @Test
    fun `unreachable peer falls back to the relay without hashing twice`() {
        val bytes = randomBytes(2_500)
        val endpoint = peerServer.peerEndpoint()
        peerServer.shutdown()
        val progress = mutableListOf<UploadProgress>()
        val outcome = transfers().send(LEASE, endpoint, source(bytes), onProgress = { progress += it })
        assertEquals(TransferRoute.RELAY, outcome.route)
        assertContentEquals(bytes, api.uploads.received.toByteArray())
        assertEquals(1, api.uploads.created)
        assertTrue(progress.any { it is UploadProgress.Hashing })
    }

    @Test
    fun `mid-transfer failure after two retries restarts on the relay from zero`() {
        val bytes = randomBytes(3_000)
        peer.putFaults[1] = FakeUploadServer.Fault.Interrupt(keep = 1_000)
        peer.putFaults[2] = FakeUploadServer.Fault.Interrupt(keep = 500)
        peer.putFaults[3] = FakeUploadServer.Fault.Status(503)
        val routes = mutableListOf<TransferRoute>()
        val progress = mutableListOf<UploadProgress>()
        val outcome = transfers().send(LEASE, peerServer.peerEndpoint(), source(bytes), onRoute = { routes += it }, onProgress = { progress += it })

        assertEquals(TransferRoute.RELAY, outcome.route)
        assertNotNull(outcome.directFailure)
        assertEquals(listOf(TransferRoute.DIRECT, TransferRoute.RELAY), routes)
        assertEquals(listOf(0L, 1_000L, 1_500L), peer.putOffsets.toList())
        assertEquals(listOf(0L, 1_000L, 2_000L), api.uploads.putOffsets.toList()) // relay starts from scratch
        assertContentEquals(bytes, api.uploads.received.toByteArray())
        assertEquals(sha256(bytes), api.uploads.declaredSha)
        assertEquals(1, progress.count { it is UploadProgress.Hashing && it.bytes == it.total }) // hashed once
    }

    @Test
    fun `a saved relay checkpoint resumes on the relay`() {
        val bytes = randomBytes(3_000)
        val src = source(bytes)
        val checkpoint = UploadCheckpoint(LEASE, UPLOAD_ID, src.name, src.size, sha256(bytes))
        api.uploads.declaredSize = 3_000
        api.uploads.declaredSha = sha256(bytes)
        api.uploads.received.write(bytes, 0, 1_000)
        val outcome = transfers().send(LEASE, peerServer.peerEndpoint(), src, resume = checkpoint)
        assertEquals(TransferRoute.RELAY, outcome.route)
        assertEquals(listOf(1_000L, 2_000L), api.uploads.putOffsets.toList())
        assertTrue(peer.requests.isEmpty())
    }

    @Test
    fun `cancellation does not fall back to the relay`() {
        val bytes = randomBytes(3_000)
        var calls = 0
        assertFailsWith<CancelledException> {
            transfers().send(LEASE, peerServer.peerEndpoint(), source(bytes), cancelled = { ++calls > 3 })
        }
        assertEquals(0, api.uploads.created)
    }

    // ------------------------------------------------------------------ host → controller

    @Test
    fun `receives an offered file over the mesh and reports delivered`() {
        peer.offered = randomBytes(40_000)
        val target = File(dir, "offered.bin")
        val outcome = transfers().receive(LEASE, peerServer.peerEndpoint(), offer, target)

        val delivered = assertIs<ReceiveOutcome.Delivered>(outcome)
        assertTrue(delivered.recorded)
        assertContentEquals(peer.offered, target.readBytes())
        val record = api.delivered.single()
        assertEquals(P2P_FILE_ID, record["fileId"])
        assertEquals("delivered", record["stage"])
        assertEquals(sha256(peer.offered), record["sha256"])
        assertEquals("40000", record["size"])
        assertTrue(api.relayRequests.isEmpty())
    }

    @Test
    fun `download failure requests the relay and leaves no part file`() {
        peer.offered = randomBytes(10_000)
        peer.getStatus = 503
        val target = File(dir, "offered.bin")
        val outcome = transfers().receive(LEASE, peerServer.peerEndpoint(), offer, target)

        assertIs<ReceiveOutcome.RelayRequested>(outcome)
        assertEquals(listOf(P2P_FILE_ID), api.relayRequests.toList())
        assertTrue(api.delivered.isEmpty())
        assertFalse(target.exists())
        assertFalse(ResumableDownloader.partFile(target).exists())
        assertEquals(listOf(1_000L, 3_000L), sleeper.delays.toList())
    }

    @Test
    fun `no endpoint or a dead peer requests the relay`() {
        peer.offered = randomBytes(1_000)
        assertIs<ReceiveOutcome.RelayRequested>(transfers().receive(LEASE, null, offer, File(dir, "a")))
        val endpoint = peerServer.peerEndpoint()
        peerServer.shutdown()
        assertIs<ReceiveOutcome.RelayRequested>(transfers().receive(LEASE, endpoint, offer, File(dir, "b")))
        assertEquals(2, api.relayRequests.size)
    }

    @Test
    fun `a failed delivered record keeps the verified file`() {
        peer.offered = randomBytes(5_000)
        api.deliveredStatus = 403
        val target = File(dir, "offered.bin")
        val outcome = assertIs<ReceiveOutcome.Delivered>(transfers().receive(LEASE, peerServer.peerEndpoint(), offer, target))
        assertFalse(outcome.recorded)
        assertTrue(target.exists())
        assertTrue(api.relayRequests.isEmpty())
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
        server.start()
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
        server.start()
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

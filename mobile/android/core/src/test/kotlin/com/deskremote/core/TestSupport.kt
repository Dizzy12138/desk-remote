package com.deskremote.core

import kotlinx.serialization.json.Json
import kotlinx.serialization.json.jsonObject
import kotlinx.serialization.json.jsonPrimitive
import kotlinx.serialization.json.long
import okhttp3.OkHttpClient
import okhttp3.mockwebserver.Dispatcher
import okhttp3.mockwebserver.MockResponse
import okhttp3.mockwebserver.MockWebServer
import okhttp3.mockwebserver.RecordedRequest
import okhttp3.mockwebserver.SocketPolicy
import okio.Buffer
import java.io.ByteArrayOutputStream
import java.security.MessageDigest
import java.util.concurrent.CopyOnWriteArrayList
import java.util.concurrent.TimeUnit
import kotlin.random.Random

const val LEASE = "11111111-2222-4333-8444-555555555555"
const val FILE_ID = "99999999-8888-4777-8666-555555555555"
const val KEY = "k_0123456789abcdefghijklmnopqrstuvwxyz"

fun testClient(): OkHttpClient = OkHttpClient.Builder()
    .retryOnConnectionFailure(false)
    .readTimeout(5, TimeUnit.SECONDS)
    .build()

fun randomBytes(size: Int, seed: Int = 7): ByteArray = Random(seed).nextBytes(size)

fun sha256(bytes: ByteArray): String = MessageDigest.getInstance("SHA-256").digest(bytes).joinToString("") { "%02x".format(it) }

fun json(status: Int, body: String) = MockResponse().setResponseCode(status)
    .setHeader("Content-Type", "application/json").setBody(body)

class RecordingSleeper : Sleeper {
    val delays = CopyOnWriteArrayList<Long>()
    override fun sleep(ms: Long) {
        delays += ms
    }
}

/** What a fake peer does instead of a normal PUT append. */
sealed interface PeerFault {
    /** Keep [keep] bytes of the chunk, then drop the connection without a response. */
    data class Interrupt(val keep: Int) : PeerFault
    data class Status(val code: Int) : PeerFault
}

/** Serves one file with Range support, like the host's `GET /v1/p2p/files/:fileId`. */
class FakeDownloadServer(
    var content: ByteArray,
    var announcedSha: String = sha256(content),
    private val path: String = "/v1/sessions/$LEASE/files/$FILE_ID",
) : Dispatcher() {
    val ranges = CopyOnWriteArrayList<String?>()
    /** Per request number (1-based): bytes to send before dropping the connection. */
    val truncateAt = mutableMapOf<Int, Int>()
    var ignoreRange = false
    private var count = 0

    override fun dispatch(request: RecordedRequest): MockResponse {
        count += 1
        if (request.path != path) return json(404, """{"code":"FILE_NOT_FOUND","message":"x"}""")
        val range = request.getHeader("Range")
        ranges += range
        val base = MockResponse().setHeader("X-Desk-SHA256", announcedSha).setHeader("Accept-Ranges", "bytes")
        var start = 0
        if (range != null && !ignoreRange) {
            start = range.removePrefix("bytes=").removeSuffix("-").toInt()
            if (start >= content.size) {
                return base.setResponseCode(416).setHeader("Content-Range", "bytes */${content.size}")
            }
            base.setResponseCode(206).setHeader("Content-Range", "bytes $start-${content.size - 1}/${content.size}")
        } else {
            base.setResponseCode(200)
        }
        val slice = content.copyOfRange(start, content.size)
        val cut = truncateAt[count]
        if (cut != null) {
            // Declare the full length but send only `cut` bytes, then drop the connection.
            return base.setBody(Buffer().write(slice, 0, cut))
                .setHeader("Content-Length", slice.size.toString())
                .setSocketPolicy(SocketPolicy.DISCONNECT_AT_END)
        }
        return base.setBody(Buffer().write(slice))
    }
}

fun MockWebServer.api(): ControllerApi = ControllerApi(url("/"), KEY, testClient())

const val P2P_TOKEN = "t_p2p_session_token_0123456789"
const val P2P_FILE_ID = "12345678-90ab-4cde-8f01-23456789abcd"

/**
 * Simulates the host's peer-to-peer endpoint (`http://<mesh>:47900`): bearer token, ping, HEAD offset, resumable
 * PUT with 409 / 422 rules, and ranged GET of one offered file ([offered]).
 */
class FakePeer(var offered: ByteArray = ByteArray(0)) : Dispatcher() {
    val received = ByteArrayOutputStream()
    val putOffsets = CopyOnWriteArrayList<Long>()
    val requests = CopyOnWriteArrayList<RecordedRequest>()
    var heads = 0
    var pingDown = false
    var putName: String? = null

    /** Per PUT call number (1-based). */
    val putFaults = mutableMapOf<Int, PeerFault>()
    private var putCount = 0
    private val download by lazy { FakeDownloadServer(offered, path = "/v1/p2p/files/$P2P_FILE_ID") }

    /** Per GET-file request number (1-based): bytes to send before dropping the connection. */
    val truncateAt get() = download.truncateAt
    val ranges get() = download.ranges
    var getStatus: Int? = null

    override fun dispatch(request: RecordedRequest): MockResponse {
        requests += request
        if (request.getHeader("Authorization") != "Bearer $P2P_TOKEN") return json(401, """{"code":"UNAUTHORIZED","message":"x"}""")
        val path = request.path ?: ""
        return when {
            path == "/v1/p2p/ping" -> if (pingDown) MockResponse().setSocketPolicy(SocketPolicy.NO_RESPONSE) else json(200, """{"ok":true}""")
            request.method == "HEAD" && path.startsWith("/v1/p2p/files/") -> {
                heads += 1
                MockResponse().setResponseCode(200).setHeader("X-Desk-Offset", received.size().toString())
            }
            request.method == "PUT" && path.startsWith("/v1/p2p/files/") -> put(request)
            request.method == "GET" && path.startsWith("/v1/p2p/files/") ->
                getStatus?.let { json(it, """{"code":"HTTP_$it","message":"x"}""") } ?: download.dispatch(request)
            else -> json(404, """{"code":"NOT_FOUND","message":"x"}""")
        }
    }

    private fun put(request: RecordedRequest): MockResponse {
        putCount += 1
        val offset = request.getHeader("X-Desk-Offset")!!.toLong()
        val size = request.getHeader("X-Desk-File-Size")!!.toLong()
        val sha = request.getHeader("X-Desk-File-Sha256")!!
        putName = request.getHeader("X-Desk-File-Name")
        putOffsets += offset
        val body = request.body.readByteArray()
        val fault = putFaults[putCount]
        if (fault is PeerFault.Status) return json(fault.code, """{"code":"HTTP_${fault.code}","message":"x"}""")
        if (offset.toInt() != received.size()) {
            return json(409, """{"code":"UPLOAD_OFFSET_MISMATCH","message":"x","offset":${received.size()}}""")
        }
        if (fault is PeerFault.Interrupt) {
            received.write(body, 0, fault.keep)
            return MockResponse().setSocketPolicy(SocketPolicy.DISCONNECT_AFTER_REQUEST)
        }
        received.write(body)
        if (received.size() < size) return MockResponse().setSocketPolicy(SocketPolicy.DISCONNECT_AFTER_REQUEST)
        val actual = sha256(received.toByteArray())
        if (actual != sha) {
            received.reset()
            return json(422, """{"code":"FILE_CHECKSUM_MISMATCH","message":"x"}""")
        }
        return json(200, """{"complete":true,"sha256":"$actual"}""")
    }
}

fun MockWebServer.peerEndpoint() = P2pEndpoint("127.0.0.1", port, P2P_TOKEN)

fun peerClient(endpoint: P2pEndpoint, sleeper: Sleeper) =
    P2pFileClient(endpoint, testClient(), sleeper = sleeper, addressAllowed = { true })

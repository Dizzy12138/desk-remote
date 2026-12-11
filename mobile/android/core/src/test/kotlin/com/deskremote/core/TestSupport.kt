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
const val UPLOAD_ID = "aaaaaaaa-bbbb-4ccc-8ddd-eeeeeeeeeeee"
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

/**
 * Simulates the server side of the resumable upload routes in server/src/routes/experience.mjs:
 * offsets, 409 UPLOAD_OFFSET_MISMATCH, partial writes kept after interruptions and final SHA-256 check.
 */
class FakeUploadServer(private val chunkLimit: Long = 67_108_864) : Dispatcher() {
    val received = ByteArrayOutputStream()
    var declaredSize = 0L
    var declaredSha = ""
    var created = 0
    val putOffsets = CopyOnWriteArrayList<Long>()
    var statusQueries = 0
    var rejectCreate = false

    /** Per PUT call number (1-based): what to do instead of a normal append. */
    val faults = mutableMapOf<Int, Fault>()
    private var putCount = 0

    /** Bytes the "real" file holds, for faults that simulate late-arriving earlier requests. */
    var truth: ByteArray = ByteArray(0)

    sealed interface Fault {
        /** Keep [keep] bytes of the chunk, then drop the connection without a response. */
        data class Interrupt(val keep: Int) : Fault
        data class Status(val code: Int) : Fault
        /** A delayed earlier request lands first, advancing the offset by [advance] bytes; respond 409. */
        data class LateWriter(val advance: Int) : Fault
        /** An earlier request still holds the writer claim: 409 with the unchanged offset. */
        data object WriterBusy : Fault
        /** Process the chunk normally (possibly completing the upload) but drop the connection before answering. */
        data object LoseResponse : Fault
    }

    /** Set once the last chunk published the file: the upload row is gone and the file is listed instead. */
    var published = false

    override fun dispatch(request: RecordedRequest): MockResponse {
        val path = request.path ?: ""
        if (request.getHeader("Authorization") != "Bearer $KEY") return json(401, """{"code":"CONTROLLER_UNAUTHORIZED","message":"控制端密钥无效或已暂停"}""")
        val base = "/v1/sessions/$LEASE/uploads"
        return when {
            request.method == "POST" && path == base -> {
                val body = Json.parseToJsonElement(request.body.readUtf8()).jsonObject
                declaredSize = body["size"]!!.jsonPrimitive.long
                declaredSha = body["sha256"]!!.jsonPrimitive.content
                if (rejectCreate) return json(413, """{"code":"FILE_TOO_LARGE","message":"文件大小超过组织策略上限（50 MB）"}""")
                created += 1
                json(200, """{"id":"$UPLOAD_ID","name":"x","size":$declaredSize,"offset":0,"chunkLimit":$chunkLimit}""")
            }
            request.method == "GET" && path == "/v1/sessions/$LEASE/files" -> {
                val files = if (published) {
                    """{"id":"$UPLOAD_ID","name":"x","size":$declaredSize,"sha256":"$declaredSha","direction":"controller-to-host","createdAt":1}"""
                } else ""
                json(200, """{"files":[$files]}""")
            }
            published && path.startsWith("$base/$UPLOAD_ID") ->
                json(if (request.method == "PUT") 409 else 404, """{"code":"UPLOAD_NOT_FOUND","message":"上传任务不存在或已随会话结束清理"}""")
            request.method == "GET" && path == "$base/$UPLOAD_ID" -> {
                statusQueries += 1
                json(200, """{"id":"$UPLOAD_ID","name":"x","size":$declaredSize,"offset":${received.size()},"chunkLimit":$chunkLimit}""")
            }
            request.method == "PUT" && path == "$base/$UPLOAD_ID" -> put(request)
            else -> json(404, """{"code":"NOT_FOUND","message":"接口不存在"}""")
        }
    }

    private fun put(request: RecordedRequest): MockResponse {
        putCount += 1
        val offset = request.getHeader("X-Desk-Offset")!!.toLong()
        putOffsets += offset
        val chunk = request.body.readByteArray()
        when (val fault = faults[putCount]) {
            is Fault.Status -> return json(fault.code, """{"code":"UNAVAILABLE","message":"服务暂时不可用"}""")
            is Fault.WriterBusy ->
                return json(409, """{"code":"UPLOAD_OFFSET_MISMATCH","message":"续传偏移量不一致，请按 offset 继续","offset":${received.size()}}""")
            is Fault.LateWriter -> {
                val start = received.size()
                received.write(truth, start, fault.advance)
                return json(409, """{"code":"UPLOAD_OFFSET_MISMATCH","message":"续传偏移量不一致，请按 offset 继续","offset":${received.size()}}""")
            }
            else -> Unit
        }
        if (offset.toInt() != received.size()) {
            return json(409, """{"code":"UPLOAD_OFFSET_MISMATCH","message":"续传偏移量不一致，请按 offset 继续","offset":${received.size()}}""")
        }
        if (chunk.size > chunkLimit) return json(413, """{"code":"FST_ERR_CTP_BODY_TOO_LARGE","message":"too large"}""")
        val fault = faults[putCount]
        if (fault is Fault.Interrupt) {
            received.write(chunk, 0, fault.keep)
            return MockResponse().setSocketPolicy(SocketPolicy.DISCONNECT_AFTER_REQUEST)
        }
        received.write(chunk)
        val size = received.size().toLong()
        val lose = fault is Fault.LoseResponse
        if (size >= declaredSize && sha256(received.toByteArray()) == declaredSha) published = true
        if (lose) return MockResponse().setSocketPolicy(SocketPolicy.DISCONNECT_AFTER_REQUEST)
        if (size < declaredSize) return json(200, """{"id":"$UPLOAD_ID","offset":$size,"size":$declaredSize,"complete":false}""")
        val actual = sha256(received.toByteArray())
        if (actual != declaredSha) return json(400, """{"code":"FILE_CHECKSUM_MISMATCH","message":"文件 SHA-256 校验不一致，请重新上传"}""")
        return json(200, """{"id":"$UPLOAD_ID","name":"x","size":$size,"sha256":"$actual","direction":"controller-to-host","createdAt":1,"offset":$size,"complete":true}""")
    }
}

/** Serves one file with Range support, like `GET /v1/sessions/:id/files/:fileId`. */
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
    val putFaults = mutableMapOf<Int, FakeUploadServer.Fault>()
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
        if (fault is FakeUploadServer.Fault.Status) return json(fault.code, """{"code":"HTTP_${fault.code}","message":"x"}""")
        if (offset.toInt() != received.size()) {
            return json(409, """{"code":"UPLOAD_OFFSET_MISMATCH","message":"x","offset":${received.size()}}""")
        }
        if (fault is FakeUploadServer.Fault.Interrupt) {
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

package com.deskremote.core

import kotlinx.serialization.Serializable
import kotlinx.serialization.builtins.ListSerializer
import okhttp3.Call
import okhttp3.HttpUrl
import okhttp3.OkHttpClient
import okhttp3.RequestBody.Companion.toRequestBody
import okhttp3.Response

/**
 * Controller-role API (`Authorization: Bearer <controller key>`). All calls are blocking; call them from a
 * background thread / `Dispatchers.IO`.
 */
class ControllerApi(
    val baseUrl: HttpUrl,
    private val key: String,
    httpClient: OkHttpClient = defaultHttpClient(),
    userAgent: String = AccountClient.DEFAULT_USER_AGENT,
    /** Sent as `X-Desk-Client-Version` when set; the server rejects clients below its minimum with 426. */
    private val clientVersion: String? = null,
    /** Whole-call bound for lease renewal and session polls (see [CONTROL_CALL_TIMEOUT_MS]). */
    private val controlCallTimeoutMs: Long = CONTROL_CALL_TIMEOUT_MS,
) {
    private val http = HttpCore(baseUrl, httpClient, userAgent) {
        buildMap {
            put("Authorization", "Bearer $key")
            clientVersion?.let { put("X-Desk-Client-Version", it) }
        }
    }

    internal val core: HttpCore get() = http

    // ------------------------------------------------------------ network enrollment

    fun networkStatus(): NetworkStatus = http.execute(http.request("GET", "v1/network"), NetworkStatus.serializer())

    fun networkIdentity(): NetworkIdentity =
        http.execute(http.request("GET", "v1/network/controller"), NetworkIdentity.serializer())

    /** One-time pre-auth key for this controller's mesh node. 409 `NETWORK_NODE_EXISTS` when already enrolled. */
    fun networkEnroll(): NetworkTicket =
        http.execute(http.request("POST", "v1/network/controller"), NetworkTicket.serializer())

    // ------------------------------------------------------------ devices and sessions

    fun devices(): List<Device> = http.execute(http.request("GET", "v1/devices"), ListSerializer(Device.serializer()))

    fun startSession(deviceId: String, displayIndex: Int? = null, quality: String? = null): SessionState = http.execute(
        http.request("POST", "v1/devices/${seg(deviceId)}/session",
            http.jsonBody(StartSessionRequest.serializer(), StartSessionRequest(displayIndex, quality))),
        SessionState.serializer(),
    )

    /**
     * Device code (9 digits) + connection password (6–64 characters, chosen or generated on the host) or one-time
     * assistance password. Only the SHA-256 of the trimmed password is sent.
     */
    fun directSession(code: String, password: String, displayIndex: Int? = null, quality: String? = null): SessionState {
        require(DEVICE_CODE.matches(code)) { "设备码应为 9 位数字" }
        require(isValidConnectionPassword(password)) { "连接密码应为 6–64 位字符" }
        return http.execute(
            http.request("POST", "v1/direct-session",
                http.jsonBody(DirectSessionRequest.serializer(), DirectSessionRequest(code, sha256Hex(password.trim()), displayIndex, quality))),
            SessionState.serializer(),
        )
    }

    fun session(lease: String): SessionState =
        http.execute(http.request("GET", "v1/sessions/${seg(lease)}"), SessionState.serializer(), controlCallTimeoutMs)

    /**
     * Renews the lease. [holdSeconds] (45–600) keeps it alive while the app is in the background behind
     * Moonlight and may be stopped by Android; a later plain renew never shortens the hold.
     */
    fun renew(lease: String, holdSeconds: Int? = null) {
        val body = holdSeconds?.let { http.jsonBody(RenewRequest.serializer(), RenewRequest(it.coerceIn(45, 600))) }
        http.execute(http.request("PATCH", "v1/sessions/${seg(lease)}", body), OkResult.serializer(), controlCallTimeoutMs)
    }

    fun endSession(lease: String) {
        http.execute(http.request("DELETE", "v1/sessions/${seg(lease)}"), OkResult.serializer())
    }

    fun setControls(lease: String, update: ControlsUpdate): Controls {
        require(!update.isEmpty) { "at least one control" }
        return http.execute(
            http.request("PUT", "v1/sessions/${seg(lease)}/controls", http.jsonBody(ControlsUpdate.serializer(), update)),
            ControlsResult.serializer(),
        ).controls
    }

    fun lockNow(lease: String) {
        http.execute(http.request("POST", "v1/sessions/${seg(lease)}/lock"), OkResult.serializer())
    }

    /** Submits the 4-digit PIN that mobile Moonlight displays. 409 `PAIRING_NOT_PENDING` if nothing is pending. */
    fun submitPairingPin(lease: String, pin: String) {
        require(PIN.matches(pin)) { "PIN must be 4 digits" }
        http.execute(
            http.request("PUT", "v1/sessions/${seg(lease)}/pairing-pin", http.jsonBody(PinBody.serializer(), PinBody(pin))),
            OkResult.serializer(),
        )
    }

    fun pairingComplete(lease: String) {
        http.execute(http.request("POST", "v1/sessions/${seg(lease)}/pairing-complete"), OkResult.serializer())
    }

    fun switchDisplay(lease: String, displayIndex: Int) {
        http.execute(
            http.request("PATCH", "v1/sessions/${seg(lease)}/display",
                http.jsonBody(DisplayBody.serializer(), DisplayBody(displayIndex))),
            OkResult.serializer(),
        )
    }

    fun reportStream(lease: String, report: StreamReport): StreamReportResult = http.execute(
        http.request("POST", "v1/sessions/${seg(lease)}/stream", http.jsonBody(StreamReport.serializer(), report)),
        StreamReportResult.serializer(),
    )

    // ------------------------------------------------------------ clipboard and files

    fun clipboard(lease: String, after: Long? = null): ClipboardState =
        http.execute(http.request("GET", "v1/sessions/${seg(lease)}/clipboard" + (after?.let { "?after=$it" } ?: "")),
            ClipboardState.serializer())

    fun sendClipboard(lease: String, text: String): ClipboardPushResult = http.execute(
        http.request("POST", "v1/sessions/${seg(lease)}/clipboard", http.jsonBody(TextBody.serializer(), TextBody(text))),
        ClipboardPushResult.serializer(),
    )

    fun files(lease: String): List<SessionFile> =
        http.execute(http.request("GET", "v1/sessions/${seg(lease)}/files"), SessionFiles.serializer()).files

    fun createUpload(lease: String, name: String, size: Long, sha256: String): UploadStatus = http.execute(
        http.request("POST", "v1/sessions/${seg(lease)}/uploads",
            http.jsonBody(CreateUploadRequest.serializer(), CreateUploadRequest(name, size, sha256))),
        UploadStatus.serializer(),
    )

    fun uploadStatus(lease: String, uploadId: String): UploadStatus =
        http.execute(http.request("GET", "v1/sessions/${seg(lease)}/uploads/${seg(uploadId)}"), UploadStatus.serializer())

    /** Appends [length] bytes of [bytes] at [offset]. 409 `UPLOAD_OFFSET_MISMATCH` carries the server's offset. */
    fun putChunk(lease: String, uploadId: String, offset: Long, bytes: ByteArray, length: Int = bytes.size): UploadStatus =
        http.execute(
            http.request("PUT", "v1/sessions/${seg(lease)}/uploads/${seg(uploadId)}",
                bytes.toRequestBody(OctetMedia, 0, length), mapOf("X-Desk-Offset" to offset.toString())),
            UploadStatus.serializer(),
        )

    fun abandonUpload(lease: String, uploadId: String) {
        http.execute(http.request("DELETE", "v1/sessions/${seg(lease)}/uploads/${seg(uploadId)}"), OkResult.serializer())
    }

    /** Opens a (ranged) download. Accepts 200, 206 and 416; the caller closes the response. */
    fun openDownload(lease: String, fileId: String, fromByte: Long): Response {
        val headers = if (fromByte > 0) mapOf("Range" to "bytes=$fromByte-") else emptyMap()
        return http.executeRaw(http.request("GET", "v1/sessions/${seg(lease)}/files/${seg(fileId)}", headers = headers)) {
            it in 200..299 || it == 416
        }
    }

    // ------------------------------------------------------------ peer-to-peer files (bookkeeping only)

    /** Confirms a peer-to-peer download whose SHA-256 matched (`stage: 'delivered'`): audit + notify the host. */
    fun recordP2pDelivered(lease: String, fileId: String, name: String, size: Long, sha256: String) {
        http.execute(
            http.request("POST", "v1/sessions/${seg(lease)}/p2p-files",
                http.jsonBody(P2pFileRecord.serializer(), P2pFileRecord(fileId, name, size, sha256.lowercase(), P2pFileRecord.DELIVERED))),
            OkResult.serializer(),
        )
    }

    /** The offered file cannot be fetched over the mesh: asks the host to upload it through the relay instead. */
    fun requestRelay(lease: String, fileId: String) {
        http.execute(http.request("POST", "v1/sessions/${seg(lease)}/p2p-files/${seg(fileId)}/relay"), OkResult.serializer())
    }

    /**
     * The controller event stream (`text/event-stream`) of [lease], not yet executed: [okhttp3.Call.cancel] is the
     * only way to stop a blocked read from another thread. Read it with [ControllerEvents]. The server sends a
     * keep-alive comment every 20 s, well inside the client's read timeout.
     */
    fun eventsCall(lease: String): Call {
        val request = http.request("GET", "v1/controller/events?lease=${seg(lease)}", headers = mapOf("Accept" to "text/event-stream"))
        return http.client.newCall(request)
    }

    @Serializable private data class PinBody(val pin: String)
    @Serializable private data class DisplayBody(val displayIndex: Int)
    @Serializable private data class TextBody(val text: String)

    companion object {
        private val PIN = Regex("^\\d{4}$")
        private val ID = Regex("^[A-Za-z0-9_-]{1,128}$")
        val DEVICE_CODE = Regex("^[1-9]\\d{8}$")

        /**
         * Connection passwords are set on the host (Windows generates 8 characters, macOS 6–64 custom ones) and
         * assistance passwords are 12 base64url characters, so accept any 6–64 characters without line breaks.
         * Apply to the trimmed input.
         */
        val CONNECTION_PASSWORD = Regex("^[^\\r\\n]{6,64}$")

        fun isValidConnectionPassword(password: String): Boolean = CONNECTION_PASSWORD.matches(password.trim())

        /** Upper bound for lease renewal / session polls, so a stalled connection cannot outlast the 45 s lease. */
        const val CONTROL_CALL_TIMEOUT_MS = 12_000L

        /** Ids are interpolated into paths: refuse anything that could change the route (`/`, `..`, `?`, `#`). */
        internal fun seg(id: String): String {
            require(ID.matches(id)) { "无效的标识" }
            return id
        }
    }
}

internal fun sha256Hex(value: String): String =
    java.security.MessageDigest.getInstance("SHA-256").digest(value.toByteArray(Charsets.UTF_8))
        .joinToString("") { "%02x".format(it) }

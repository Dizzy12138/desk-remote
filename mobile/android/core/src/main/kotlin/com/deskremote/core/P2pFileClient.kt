package com.deskremote.core

import okhttp3.Dns
import okhttp3.HttpUrl
import okhttp3.HttpUrl.Companion.toHttpUrl
import okhttp3.MediaType
import okhttp3.OkHttpClient
import okhttp3.RequestBody
import okhttp3.Response
import okio.BufferedSink
import java.io.File
import java.io.IOException
import java.net.Inet4Address
import java.net.Inet6Address
import java.net.InetAddress
import java.net.Proxy
import java.net.URLEncoder
import java.net.UnknownHostException
import java.util.concurrent.TimeUnit

/**
 * Client for the host's peer-to-peer file endpoint (`http://<mesh address>:47900`, see
 * docs/session-controls-api.md, "点对点文件传输"). Traffic stays inside the Tailscale/WireGuard mesh, which already
 * encrypts it, so the endpoint is plain HTTP.
 *
 * Android's network security config cannot allow cleartext for an IP range, only for named domains. Requests
 * therefore go to the fixed name [PEER_HOST] (the only name the app permits cleartext for), which this client's own
 * [Dns] resolves to the session's mesh address, and only after checking that the address is inside the mesh ranges
 * (100.64.0.0/10, fd7a:115c:a1e0::/48). The `Host` header carries the real address, so on the wire the request is
 * the same as one sent to the IP literal. No other client resolves [PEER_HOST] (`.invalid` never resolves).
 *
 * All calls are blocking.
 */
class P2pFileClient(
    private val endpoint: P2pEndpoint,
    httpClient: OkHttpClient,
    private val retry: RetryPolicy = P2P_RETRY,
    private val sleeper: Sleeper = Sleeper.Real,
    /** Which resolved addresses may be contacted; tests widen it to loopback. */
    addressAllowed: (InetAddress) -> Boolean = ::isMeshAddress,
    userAgent: String = AccountClient.DEFAULT_USER_AGENT,
) {
    private val address: InetAddress = parseIpLiteral(endpoint.address)
        ?.takeIf(addressAllowed)
        ?: throw IllegalArgumentException("被控端直连地址不在网状网络内")

    init {
        require(endpoint.port in 1..65535) { "无效的直连端口" }
        require(endpoint.token.isNotBlank()) { "缺少直连令牌" }
    }

    private val client: OkHttpClient = httpClient.newBuilder()
        .dns(PeerDns(address))
        // Mesh traffic goes straight to the peer, never through a configured HTTP proxy.
        .proxy(Proxy.NO_PROXY)
        .connectTimeout(5, TimeUnit.SECONDS)
        .retryOnConnectionFailure(false)
        .build()

    private val hostHeader: String = (if (address is Inet6Address) "[${address.hostAddress.substringBefore('%')}]" else address.hostAddress) +
        ":${endpoint.port}"

    private val baseUrl: HttpUrl = "http://$PEER_HOST:${endpoint.port}/".toHttpUrl()

    private val http = HttpCore(baseUrl, client, userAgent) {
        mapOf("Authorization" to "Bearer ${endpoint.token}", "Host" to hostHeader)
    }

    /** `GET /v1/p2p/ping` within [PING_TIMEOUT_MS]; any failure (timeout, refused, 401/403) means "use the relay". */
    fun ping(): Boolean = try {
        http.execute(http.request("GET", "v1/p2p/ping"), OkResult.serializer(), PING_TIMEOUT_MS).ok
    } catch (e: Exception) {
        false
    }

    /** `HEAD /v1/p2p/files/:fileId`: bytes the host already holds for this upload (0 without a record). */
    fun receivedOffset(fileId: String): Long =
        http.executeRaw(http.request("HEAD", "v1/p2p/files/${ControllerApi.seg(fileId)}")).use { response ->
            response.header("X-Desk-Offset")?.trim()?.toLongOrNull() ?: 0L
        }

    /**
     * Streams [source] to the host as [fileId] (`PUT /v1/p2p/files/:fileId`). After an interruption or a transient
     * error it asks the host for its offset (`HEAD`) and resumes, at most [RetryPolicy.maxAttempts] - 1 times
     * (1 s, then 3 s apart). 409 `UPLOAD_OFFSET_MISMATCH` continues from the host's offset. Anything else (401, 403,
     * 413, 422 checksum) is thrown at once: the caller falls back to the relay.
     */
    fun upload(
        fileId: String,
        source: UploadSource,
        sha256: String,
        onProgress: (UploadProgress) -> Unit = {},
        cancelled: () -> Boolean = { false },
    ): P2pUploadResult {
        ControllerApi.seg(fileId)
        val total = source.size
        require(total > 0) { "不能传输空文件" }
        val sha = sha256.lowercase()
        var offset = 0L
        var failures = 0
        var mismatches = 0
        var resync = false
        while (true) {
            if (cancelled()) throw CancelledException()
            try {
                if (resync) {
                    offset = receivedOffset(fileId)
                    resync = false
                }
                if (offset < 0 || offset > total) throw IllegalStateException("被控端返回的偏移量超出文件大小")
                onProgress(UploadProgress.Sending(offset, total))
                val result = put(fileId, source, sha, offset, onProgress, cancelled)
                if (!result.complete) throw IOException("被控端未确认接收完成")
                result.sha256?.lowercase()?.let { if (it != sha) throw ChecksumMismatchException(sha, it) }
                onProgress(UploadProgress.Sending(total, total))
                return result
            } catch (e: DeskApiException) {
                val hostOffset = e.offset
                if (e.status == 409 && e.code == DeskApiException.UPLOAD_OFFSET_MISMATCH && hostOffset != null) {
                    if (++mismatches > retry.maxAttempts) throw e
                    offset = hostOffset
                    continue
                }
                if (!e.isTransient) throw e
                failures = backoff(failures + 1, e, onProgress)
                resync = true
            } catch (e: IOException) {
                if (!RetryPolicy.isRetryable(e)) throw e
                failures = backoff(failures + 1, e, onProgress)
                resync = true
            }
        }
    }

    /**
     * Downloads an offered file (`GET /v1/p2p/files/:fileId`) into `<target>.part`, resuming with `Range` after
     * interruptions (same retry budget as [upload]), then checks the SHA-256 before renaming to [target].
     */
    fun download(
        fileId: String,
        target: File,
        expectedSha256: String,
        onProgress: (DownloadProgress) -> Unit = {},
        cancelled: () -> Boolean = { false },
    ): File {
        val path = "v1/p2p/files/${ControllerApi.seg(fileId)}"
        return RangedFetcher(retry, sleeper).fetch(
            { from ->
                val headers = if (from > 0) mapOf("Range" to "bytes=$from-") else emptyMap()
                http.executeRaw(http.request("GET", path, headers = headers)) { it in 200..299 || it == 416 }
            },
            target, expectedSha256, onProgress, cancelled,
        )
    }

    private fun put(
        fileId: String,
        source: UploadSource,
        sha256: String,
        offset: Long,
        onProgress: (UploadProgress) -> Unit,
        cancelled: () -> Boolean,
    ): P2pUploadResult {
        val headers = mapOf(
            "X-Desk-File-Name" to encodeFileName(source.name),
            "X-Desk-File-Size" to source.size.toString(),
            "X-Desk-File-Sha256" to sha256,
            "X-Desk-Offset" to offset.toString(),
        )
        val body = SourceBody(source, offset, onProgress, cancelled)
        return http.execute(http.request("PUT", "v1/p2p/files/${ControllerApi.seg(fileId)}", body, headers), P2pUploadResult.serializer())
    }

    /** Streams `source[offset..size)` without buffering it in memory. */
    private class SourceBody(
        private val source: UploadSource,
        private val offset: Long,
        private val onProgress: (UploadProgress) -> Unit,
        private val cancelled: () -> Boolean,
    ) : RequestBody() {
        override fun contentType(): MediaType = OctetMedia
        override fun contentLength(): Long = source.size - offset

        override fun writeTo(sink: BufferedSink) {
            val total = source.size
            var remaining = total - offset
            var sent = offset
            source.open(offset).use { input ->
                val buffer = ByteArray(256 * 1024)
                while (remaining > 0) {
                    if (cancelled()) throw CancelledException()
                    val read = input.read(buffer, 0, minOf(buffer.size.toLong(), remaining).toInt())
                    if (read == -1) throw IllegalStateException("源文件在上传过程中变短")
                    sink.write(buffer, 0, read)
                    remaining -= read
                    sent += read
                    onProgress(UploadProgress.Sending(sent, total))
                }
            }
        }
    }

    private fun backoff(attempt: Int, cause: Throwable, onProgress: (UploadProgress) -> Unit): Int {
        if (attempt >= retry.maxAttempts) throw cause
        val delay = retry.delayFor(attempt)
        onProgress(UploadProgress.Retrying(attempt, delay, cause))
        sleeper.sleep(delay)
        return attempt
    }

    private class PeerDns(private val address: InetAddress) : Dns {
        override fun lookup(hostname: String): List<InetAddress> =
            if (hostname.equals(PEER_HOST, ignoreCase = true)) listOf(address) else throw UnknownHostException(hostname)
    }

    override fun toString(): String = "P2pFileClient($endpoint)"

    companion object {
        /** The only port hosts listen on today. */
        const val DEFAULT_PORT = 47900

        /** Synthetic name the network security config allows cleartext for; resolved only by this client. */
        const val PEER_HOST = "p2p.deskremote.invalid"

        const val PING_TIMEOUT_MS = 2_000L

        /** "最多重试 2 次（间隔 1 秒、3 秒）": 3 attempts, 1 s then 3 s, no jitter. */
        val P2P_RETRY = RetryPolicy(maxAttempts = 3, initialDelayMs = 1_000, maxDelayMs = 3_000, multiplier = 3.0, jitter = 0.0)

        /** `X-Desk-File-Name`: the base name, UTF-8 percent-encoded (spaces as `%20`, not `+`). */
        fun encodeFileName(name: String): String {
            val base = name.replace('\\', '/').substringAfterLast('/').ifBlank { "file" }
            return URLEncoder.encode(base, "UTF-8").replace("+", "%20")
        }

        /** Parses an IPv4 / IPv6 literal without any DNS lookup; `null` for names or garbage. */
        fun parseIpLiteral(text: String): InetAddress? {
            val value = text.trim().removePrefix("[").removeSuffix("]")
            if (IPV4.matches(value)) {
                val parts = value.split('.').map { it.toInt() }
                if (parts.any { it > 255 }) return null
                return InetAddress.getByAddress(parts.map { it.toByte() }.toByteArray())
            }
            if (value.contains(':') && IPV6_CHARS.matches(value)) {
                // A literal containing ':' is parsed, never looked up.
                return runCatching { InetAddress.getByName(value) }.getOrNull()
            }
            return null
        }

        /** Tailscale CGNAT range 100.64.0.0/10 or the Tailscale ULA prefix fd7a:115c:a1e0::/48. */
        fun isMeshAddress(address: InetAddress): Boolean {
            val b = address.address
            return when (address) {
                is Inet4Address -> (b[0].toInt() and 0xff) == 100 && (b[1].toInt() and 0xc0) == 64
                is Inet6Address -> MESH_V6.indices.all { b[it] == MESH_V6[it] }
                else -> false
            }
        }

        private val IPV4 = Regex("^\\d{1,3}(\\.\\d{1,3}){3}$")
        private val IPV6_CHARS = Regex("^[0-9A-Fa-f:.]+$")
        private val MESH_V6 = byteArrayOf(0xfd.toByte(), 0x7a, 0x11, 0x5c, 0xa1.toByte(), 0xe0.toByte())
    }
}

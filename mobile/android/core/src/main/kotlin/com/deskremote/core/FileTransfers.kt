package com.deskremote.core

import okhttp3.OkHttpClient
import java.io.File
import java.io.IOException
import java.util.UUID

/** A file sent to the host over the mesh. */
data class SendOutcome(
    val fileId: String,
    val name: String,
    val size: Long,
    val sha256: String?,
)

/** A file received from the host over the mesh and verified. [recorded] is false when the `delivered` record failed. */
data class ReceivedFile(val file: File, val recorded: Boolean)

/**
 * The two devices could not reach each other directly, so the file was not transferred. Desk Remote is direct-only:
 * the server never relays files. [message] is plain Chinese with guidance; [cause] is the underlying failure.
 */
class DirectTransferException(val sending: Boolean, cause: Throwable? = null) : IOException(
    (if (sending) SEND_FAILED else RECEIVE_FAILED) + "\n" + DeskApiException.DIRECT_GUIDANCE,
    cause,
) {
    companion object {
        const val SEND_FAILED = "无法直连对方，文件未发送。"
        const val RECEIVE_FAILED = "无法直连对方，文件未接收。"
    }
}

/**
 * Session file transfers, peer-to-peer only (docs/session-controls-api.md, "点对点文件传输"):
 * - send: ping the host's mesh endpoint, then PUT with HEAD-resume and 2 retries;
 * - receive (`file-offered`): ping, ranged GET with 2 retries, SHA-256 check, then report `stage: 'delivered'`.
 * No endpoint, a failed ping, or a transfer that still fails after its retries throws [DirectTransferException]
 * (there is no server relay to fall back to). Errors the host answered deliberately (e.g. 413 too large, 422
 * checksum) are thrown as they are. Cancellation throws [CancelledException].
 *
 * All calls are blocking; run them on a background thread.
 */
class FileTransfers(
    private val api: ControllerApi,
    private val p2pClient: (P2pEndpoint) -> P2pFileClient,
    private val sleeper: Sleeper = Sleeper.Real,
    private val newFileId: () -> String = { UUID.randomUUID().toString() },
) {
    /** Production wiring: the mesh client shares [httpClient]'s connection pool and dispatcher. */
    constructor(api: ControllerApi, httpClient: OkHttpClient) : this(api, { P2pFileClient(it, httpClient) })

    fun send(
        endpoint: P2pEndpoint?,
        source: UploadSource,
        onProgress: (UploadProgress) -> Unit = {},
        cancelled: () -> Boolean = { false },
    ): SendOutcome {
        val client = reachable(endpoint, cancelled) ?: throw DirectTransferException(sending = true)
        val hash = sha256Hex(source, { onProgress(UploadProgress.Hashing(it, source.size)) }, cancelled)
        val fileId = newFileId()
        try {
            val result = client.upload(fileId, source, hash, onProgress, cancelled)
            return SendOutcome(fileId, source.name, source.size, result.sha256 ?: hash)
        } catch (e: Exception) {
            rethrowIfCancelled(e, cancelled)
            throw directFailure(e, sending = true)
        }
    }

    fun receive(
        lease: String,
        endpoint: P2pEndpoint?,
        offer: OfferedFile,
        target: File,
        onProgress: (DownloadProgress) -> Unit = {},
        cancelled: () -> Boolean = { false },
    ): ReceivedFile {
        val sha = offer.sha256 ?: throw DirectTransferException(sending = false)
        val client = reachable(endpoint, cancelled) ?: throw DirectTransferException(sending = false)
        try {
            val file = client.download(offer.fileId, target, sha, onProgress, cancelled)
            if (file.length() != offer.size) {
                file.delete()
                throw IOException("文件大小与被控端声明不一致")
            }
            return ReceivedFile(file, recordDelivered(lease, offer, sha))
        } catch (e: Exception) {
            rethrowIfCancelled(e, cancelled)
            PartFiles.partFile(target).delete()
            throw directFailure(e, sending = false)
        }
    }

    /** The mesh client for [endpoint] when the host answers its ping, else null. */
    private fun reachable(endpoint: P2pEndpoint?, cancelled: () -> Boolean): P2pFileClient? {
        if (cancelled()) throw CancelledException()
        val client = endpoint?.let(::clientFor) ?: return null
        return client.takeIf { it.ping() }
    }

    private fun clientFor(endpoint: P2pEndpoint): P2pFileClient? = try {
        p2pClient(endpoint)
    } catch (e: IllegalArgumentException) {
        null // address outside the mesh, bad port or token
    }

    /**
     * Connectivity failures become [DirectTransferException]; deliberate answers from the host (4xx with a code,
     * checksum mismatches) keep their own message, which already says what went wrong.
     */
    private fun directFailure(e: Exception, sending: Boolean): Exception = when {
        e is DirectTransferException -> e
        e is ChecksumMismatchException -> e
        e is DeskApiException && !e.isTransient -> e
        e is IOException || e is DeskApiException -> DirectTransferException(sending, e)
        else -> e
    }

    private fun recordDelivered(lease: String, offer: OfferedFile, sha: String): Boolean = try {
        withRetry { api.recordP2pDelivered(lease, offer.fileId, offer.name, offer.size, sha) }
        true
    } catch (e: Exception) {
        // The file is here and verified; only the audit record is missing. Keep the file.
        false
    }

    private fun <T> withRetry(block: () -> T): T {
        var attempt = 0
        while (true) {
            try {
                return block()
            } catch (e: Exception) {
                if (!RetryPolicy.isRetryable(e)) throw e
                attempt += 1
                if (attempt >= P2pFileClient.P2P_RETRY.maxAttempts) throw e
                sleeper.sleep(P2pFileClient.P2P_RETRY.delayFor(attempt))
            }
        }
    }

    /** Cancellation (flag or interrupted thread) must surface as such, not as a connectivity failure. */
    private fun rethrowIfCancelled(e: Exception, cancelled: () -> Boolean) {
        if (e is CancelledException || cancelled() || Thread.currentThread().isInterrupted) throw e
    }
}

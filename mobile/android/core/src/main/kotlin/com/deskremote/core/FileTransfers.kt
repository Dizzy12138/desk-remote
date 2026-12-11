package com.deskremote.core

import okhttp3.OkHttpClient
import java.io.File
import java.util.UUID

/** Which path a transfer is using. */
enum class TransferRoute { DIRECT, RELAY }

/** A file sent to the host. [directFailure] is why the mesh attempt was abandoned, when it was tried and failed. */
data class SendOutcome(
    val route: TransferRoute,
    val fileId: String,
    val name: String,
    val size: Long,
    val sha256: String?,
    val directFailure: Throwable? = null,
)

sealed interface ReceiveOutcome {
    /** Fetched over the mesh and verified. [recorded] is false when the `delivered` bookkeeping call failed. */
    data class Delivered(val file: File, val recorded: Boolean) : ReceiveOutcome

    /**
     * The mesh path was unavailable or failed ([cause]): the host was asked to upload the file through the relay.
     * It arrives later as a `file-transferred` update (with a new file id) and is downloaded from the server.
     */
    data class RelayRequested(val cause: Throwable?) : ReceiveOutcome
}

/**
 * Session file transfers, peer-to-peer first with the server relay as fallback (docs/session-controls-api.md,
 * "回退规则"):
 * - send: no `p2p` / failed ping → relay; otherwise PUT to the host with HEAD-resume and 2 retries; still failing →
 *   relay upload from scratch (the two paths share no offsets). A saved relay checkpoint resumes the relay directly.
 * - receive (`file-offered`): no `p2p` / failed ping / download failed after 2 retries → `POST .../relay`; on success
 *   report `stage: 'delivered'`.
 *
 * All calls are blocking; run them on a background thread.
 */
class FileTransfers(
    private val api: ControllerApi,
    private val p2pClient: (P2pEndpoint) -> P2pFileClient,
    private val uploader: ResumableUploader = ResumableUploader(api),
    private val sleeper: Sleeper = Sleeper.Real,
    private val newFileId: () -> String = { UUID.randomUUID().toString() },
) {
    /** Production wiring: the mesh client shares [httpClient]'s connection pool and dispatcher. */
    constructor(api: ControllerApi, httpClient: OkHttpClient) : this(api, { P2pFileClient(it, httpClient) })

    fun send(
        lease: String,
        endpoint: P2pEndpoint?,
        source: UploadSource,
        resume: UploadCheckpoint? = null,
        onCheckpoint: (UploadCheckpoint) -> Unit = {},
        onRoute: (TransferRoute) -> Unit = {},
        onProgress: (UploadProgress) -> Unit = {},
        cancelled: () -> Boolean = { false },
    ): SendOutcome {
        var sha: String? = null
        var failure: Throwable? = null
        // A relay upload already in progress keeps going on the relay: its bytes are on the server.
        val relayResume = resume?.takeIf { it.lease == lease && it.size == source.size && it.name == source.name }
        val client = if (relayResume == null && endpoint != null) clientFor(endpoint) else null
        if (client != null && checkCancel(cancelled) && client.ping()) {
            onRoute(TransferRoute.DIRECT)
            val hash = sha256Hex(source, { onProgress(UploadProgress.Hashing(it, source.size)) }, cancelled)
            sha = hash
            val fileId = newFileId()
            try {
                val result = client.upload(fileId, source, hash, onProgress, cancelled)
                return SendOutcome(TransferRoute.DIRECT, fileId, source.name, source.size, result.sha256 ?: hash)
            } catch (e: Exception) {
                rethrowIfCancelled(e, cancelled)
                failure = e
            }
        }
        onRoute(TransferRoute.RELAY)
        val status = uploader.upload(lease, source, relayResume, onCheckpoint, onProgress, cancelled, knownSha256 = sha)
        return SendOutcome(
            TransferRoute.RELAY, status.id, status.name ?: source.name, status.size ?: source.size, status.sha256 ?: sha, failure,
        )
    }

    fun receive(
        lease: String,
        endpoint: P2pEndpoint?,
        offer: OfferedFile,
        target: File,
        onRoute: (TransferRoute) -> Unit = {},
        onProgress: (DownloadProgress) -> Unit = {},
        cancelled: () -> Boolean = { false },
    ): ReceiveOutcome {
        var failure: Throwable? = null
        val sha = offer.sha256
        val client = if (endpoint != null && sha != null) clientFor(endpoint) else null
        if (client != null && sha != null && checkCancel(cancelled) && client.ping()) {
            onRoute(TransferRoute.DIRECT)
            try {
                val file = client.download(offer.fileId, target, sha, onProgress, cancelled)
                if (file.length() != offer.size) {
                    file.delete()
                    throw java.io.IOException("文件大小与被控端声明不一致")
                }
                return ReceiveOutcome.Delivered(file, recordDelivered(lease, offer, sha))
            } catch (e: Exception) {
                rethrowIfCancelled(e, cancelled)
                failure = e
                // The relay copy arrives under a new file id: nothing to resume from here.
                ResumableDownloader.partFile(target).delete()
            }
        }
        onRoute(TransferRoute.RELAY)
        withRetry(cancelled) { api.requestRelay(lease, offer.fileId) }
        return ReceiveOutcome.RelayRequested(failure)
    }

    private fun clientFor(endpoint: P2pEndpoint): P2pFileClient? = try {
        p2pClient(endpoint)
    } catch (e: IllegalArgumentException) {
        null // address outside the mesh, bad port or token: relay only
    }

    private fun recordDelivered(lease: String, offer: OfferedFile, sha: String): Boolean = try {
        withRetry({ false }) { api.recordP2pDelivered(lease, offer.fileId, offer.name, offer.size, sha) }
        true
    } catch (e: Exception) {
        // The file is here and verified; only the audit record is missing. Keep the file.
        false
    }

    private fun <T> withRetry(cancelled: () -> Boolean, block: () -> T): T {
        var attempt = 0
        while (true) {
            if (cancelled()) throw CancelledException()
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

    private fun checkCancel(cancelled: () -> Boolean): Boolean {
        if (cancelled()) throw CancelledException()
        return true
    }

    /** Cancellation (flag or interrupted thread) must stop the transfer, not trigger the relay fallback. */
    private fun rethrowIfCancelled(e: Exception, cancelled: () -> Boolean) {
        if (e is CancelledException || cancelled() || Thread.currentThread().isInterrupted) throw e
    }
}

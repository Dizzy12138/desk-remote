package com.deskremote.core

import java.io.File
import java.io.FileInputStream
import java.io.IOException
import java.io.InputStream
import java.security.MessageDigest

/** Something to upload: reopenable at an arbitrary offset (files, Android content URIs). */
interface UploadSource {
    val name: String
    val size: Long

    /** Opens a stream positioned at [offset]. */
    fun open(offset: Long): InputStream
}

class FileUploadSource(private val file: File, override val name: String = file.name) : UploadSource {
    override val size: Long get() = file.length()
    override fun open(offset: Long): InputStream = FileInputStream(file).also { stream ->
        if (offset > 0) stream.channel.position(offset)
    }
}

/** Skips exactly [count] bytes or throws (InputStream.skip may skip fewer). */
fun InputStream.skipFully(count: Long) {
    var remaining = count
    while (remaining > 0) {
        val skipped = skip(remaining)
        if (skipped > 0) {
            remaining -= skipped
        } else {
            if (read() == -1) throw IOException("源文件比预期短")
            remaining -= 1
        }
    }
}

fun sha256Hex(source: UploadSource, progress: (Long) -> Unit = {}, cancelled: () -> Boolean = { false }): String {
    val digest = MessageDigest.getInstance("SHA-256")
    source.open(0).use { input ->
        val buffer = ByteArray(256 * 1024)
        var total = 0L
        while (true) {
            if (cancelled()) throw CancelledException()
            val read = input.read(buffer)
            if (read == -1) break
            digest.update(buffer, 0, read)
            total += read
            progress(total)
        }
        if (total != source.size) throw IOException("读取到的文件大小与声明不一致")
    }
    return digest.digest().toHex()
}

internal fun ByteArray.toHex(): String = joinToString("") { "%02x".format(it) }

/** Lets the caller persist an in-progress upload so it can resume after the app restarts. */
data class UploadCheckpoint(val lease: String, val uploadId: String, val name: String, val size: Long, val sha256: String)

sealed interface UploadProgress {
    data class Hashing(val bytes: Long, val total: Long) : UploadProgress
    data class Sending(val offset: Long, val total: Long) : UploadProgress
    data class Retrying(val attempt: Int, val delayMs: Long, val cause: Throwable) : UploadProgress
}

/**
 * Resumable upload (`POST/GET/PUT /v1/sessions/:id/uploads[/:uploadId]`):
 * - hashes the source (SHA-256) and creates the upload, or resumes [resume] after querying the server's offset;
 * - sends chunks of [chunkSize] (default 8 MiB, never above the server's `chunkLimit`) with `X-Desk-Offset`;
 * - on 409 `UPLOAD_OFFSET_MISMATCH` continues from the returned `offset`;
 * - on transport errors / transient statuses, backs off, re-queries the offset (`GET`) and continues.
 */
class ResumableUploader(
    private val api: ControllerApi,
    private val chunkSize: Int = DEFAULT_CHUNK,
    private val retry: RetryPolicy = RetryPolicy(),
    private val sleeper: Sleeper = Sleeper.Real,
) {
    init {
        require(chunkSize > 0)
    }

    fun upload(
        lease: String,
        source: UploadSource,
        resume: UploadCheckpoint? = null,
        onCheckpoint: (UploadCheckpoint) -> Unit = {},
        onProgress: (UploadProgress) -> Unit = {},
        cancelled: () -> Boolean = { false },
        /** SHA-256 already computed by the caller (e.g. for a failed peer-to-peer attempt): skips hashing again. */
        knownSha256: String? = null,
    ): UploadStatus {
        val total = source.size
        require(total > 0) { "不能传输空文件" }

        var checkpoint: UploadCheckpoint? = resume?.takeIf { it.lease == lease && it.size == total && it.name == source.name }
        var offset: Long
        var limit: Long
        if (checkpoint != null) {
            val saved: UploadCheckpoint = checkpoint
            val status = try {
                withRetry(onProgress, cancelled) { api.uploadStatus(lease, saved.uploadId) }
            } catch (e: DeskApiException) {
                if (e.status != 404) throw e
                // Gone: either it was published (the app died before it saw the final response) or it was
                // abandoned / cleaned up. Only start over in the second case.
                publishedFile(lease, saved, onProgress, cancelled)?.let {
                    onProgress(UploadProgress.Sending(total, total))
                    return it
                }
                null
            }
            if (status == null) checkpoint = null
            offset = status?.offset ?: 0
            limit = status?.chunkLimit ?: chunkSize.toLong()
        } else {
            offset = 0
            limit = chunkSize.toLong()
        }
        if (checkpoint == null) {
            val sha = knownSha256?.lowercase() ?: sha256Hex(source, { onProgress(UploadProgress.Hashing(it, total)) }, cancelled)
            val created = withRetry(onProgress, cancelled) { api.createUpload(lease, source.name, total, sha) }
            checkpoint = UploadCheckpoint(lease, created.id, source.name, total, sha)
            onCheckpoint(checkpoint)
            offset = created.offset
            limit = created.chunkLimit ?: limit
        }
        val active: UploadCheckpoint = checkpoint
        val uploadId = active.uploadId
        val effectiveChunk = minOf(chunkSize.toLong(), limit).coerceAtLeast(1).toInt()
        val buffer = ByteArray(minOf(effectiveChunk.toLong(), total).toInt())
        val reader = ChunkReader(source)
        onProgress(UploadProgress.Sending(offset, total))
        try {
            return sendChunks(lease, uploadId, total, offset, buffer, reader, onProgress, cancelled)
        } catch (e: DeskApiException) {
            // 404 / 409 UPLOAD_NOT_FOUND after the last chunk was sent: the server finished and published the file
            // (the upload id becomes the file id) but the response was lost. Report success instead of an error.
            if (e.code != DeskApiException.UPLOAD_NOT_FOUND) throw e
            publishedFile(lease, active, onProgress, cancelled)?.let {
                onProgress(UploadProgress.Sending(total, total))
                return it
            }
            throw e
        } finally {
            reader.close()
        }
    }

    private fun sendChunks(
        lease: String,
        uploadId: String,
        total: Long,
        startOffset: Long,
        buffer: ByteArray,
        reader: ChunkReader,
        onProgress: (UploadProgress) -> Unit,
        cancelled: () -> Boolean,
    ): UploadStatus {
        var offset = startOffset
        var failures = 0
        var mismatches = 0
        while (true) {
            if (cancelled()) throw CancelledException()
            if (offset > total) throw IOException("服务器偏移量超出文件大小")
            val length = minOf(buffer.size.toLong(), total - offset).toInt()
            try {
                reader.read(offset, buffer, length)
                val status = api.putChunk(lease, uploadId, offset, buffer, length)
                if (status.complete) {
                    onProgress(UploadProgress.Sending(total, total))
                    return status
                }
                if (status.offset <= offset && length > 0) throw IOException("服务器未接收分片")
                offset = status.offset
                failures = 0
                mismatches = 0
                onProgress(UploadProgress.Sending(offset, total))
            } catch (e: DeskApiException) {
                val serverOffset = e.offset
                if (e.status == 409 && e.code == DeskApiException.UPLOAD_OFFSET_MISMATCH && serverOffset != null) {
                    if (serverOffset == offset) {
                        // Same offset: another writer (an earlier attempt still streaming on the server) holds
                        // the upload. Retrying at once would just burn attempts; back off until it lets go.
                        failures = backoff(++failures, e, onProgress)
                        continue
                    }
                    // Another attempt (e.g. a request that timed out client-side but completed) moved the offset.
                    if (++mismatches > retry.maxAttempts) throw e
                    offset = serverOffset
                    onProgress(UploadProgress.Sending(offset, total))
                    continue
                }
                if (!e.isTransient) throw e
                failures = backoff(++failures, e, onProgress)
                offset = resync(lease, uploadId, onProgress, cancelled)
            } catch (e: IOException) {
                if (e is CancelledException || !RetryPolicy.isRetryable(e)) throw e
                failures = backoff(++failures, e, onProgress)
                offset = resync(lease, uploadId, onProgress, cancelled)
            }
        }
    }

    /** The session file published from [checkpoint]'s upload, if the server already completed it. */
    private fun publishedFile(
        lease: String,
        checkpoint: UploadCheckpoint,
        onProgress: (UploadProgress) -> Unit,
        cancelled: () -> Boolean,
    ): UploadStatus? {
        val files = try {
            withRetry(onProgress, cancelled) { api.files(lease) }
        } catch (e: CancelledException) {
            throw e
        } catch (e: Exception) {
            return null // cannot tell (file transfer disabled, session over, offline): keep the original outcome
        }
        val file = files.firstOrNull { it.id == checkpoint.uploadId } ?: return null
        if (file.size != checkpoint.size) return null
        if (file.sha256 != null && !file.sha256.equals(checkpoint.sha256, ignoreCase = true)) return null
        return UploadStatus(
            id = file.id, name = file.name, size = file.size, offset = file.size, complete = true,
            sha256 = file.sha256, direction = file.direction, createdAt = file.createdAt,
        )
    }

    private fun backoff(attempt: Int, cause: Throwable, onProgress: (UploadProgress) -> Unit): Int {
        if (attempt >= retry.maxAttempts) throw cause
        val delay = retry.delayFor(attempt)
        onProgress(UploadProgress.Retrying(attempt, delay, cause))
        sleeper.sleep(delay)
        return attempt
    }

    /** Asks the server how many bytes it holds (bytes of an interrupted chunk may have been kept). */
    private fun resync(lease: String, uploadId: String, onProgress: (UploadProgress) -> Unit, cancelled: () -> Boolean): Long =
        withRetry(onProgress, cancelled) { api.uploadStatus(lease, uploadId) }.offset

    private fun <T> withRetry(onProgress: (UploadProgress) -> Unit, cancelled: () -> Boolean, block: () -> T): T {
        var attempt = 0
        while (true) {
            if (cancelled()) throw CancelledException()
            try {
                return block()
            } catch (e: Exception) {
                if (!RetryPolicy.isRetryable(e)) throw e
                attempt += 1
                if (attempt >= retry.maxAttempts) throw e
                val delay = retry.delayFor(attempt)
                onProgress(UploadProgress.Retrying(attempt, delay, e))
                sleeper.sleep(delay)
            }
        }
    }

    /** Reads sequentially, reopening the source only when the requested offset is not where the stream is. */
    private class ChunkReader(private val source: UploadSource) : AutoCloseable {
        private var stream: InputStream? = null
        private var position = -1L

        fun read(offset: Long, buffer: ByteArray, length: Int) {
            if (stream == null || position != offset) {
                close()
                stream = source.open(offset)
                position = offset
            }
            val input = stream!!
            var filled = 0
            while (filled < length) {
                val read = input.read(buffer, filled, length - filled)
                if (read == -1) {
                    close()
                    throw IllegalStateException("源文件在上传过程中变短")
                }
                filled += read
            }
            position += length
        }

        override fun close() {
            runCatching { stream?.close() }
            stream = null
            position = -1
        }
    }

    companion object {
        const val DEFAULT_CHUNK = 8 * 1024 * 1024
    }
}

package com.deskremote.core

import java.io.File
import java.io.FileInputStream
import java.io.FileOutputStream
import java.io.IOException
import java.io.InputStream
import java.nio.file.AtomicMoveNotSupportedException
import java.nio.file.Files
import java.nio.file.StandardCopyOption
import java.security.MessageDigest

// Building blocks of the peer-to-peer file transfer (see P2pFileClient and FileTransfers).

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

sealed interface UploadProgress {
    data class Hashing(val bytes: Long, val total: Long) : UploadProgress
    data class Sending(val offset: Long, val total: Long) : UploadProgress
    data class Retrying(val attempt: Int, val delayMs: Long, val cause: Throwable) : UploadProgress
}

sealed interface DownloadProgress {
    data class Receiving(val bytes: Long, val total: Long?) : DownloadProgress
    data class Retrying(val attempt: Int, val delayMs: Long, val cause: Throwable) : DownloadProgress
    data object Verifying : DownloadProgress
}

/** Helpers for `<target>.part` files and range headers. */
object PartFiles {
    fun partFile(target: File): File = File(target.path + ".part")

    /** `bytes 100-199/1000` → (100, 199, 1000). */
    fun parseContentRange(header: String?): Triple<Long, Long, Long>? {
        val match = Regex("^bytes (\\d+)-(\\d+)/(\\d+)$").find(header?.trim() ?: return null) ?: return null
        val (a, b, c) = match.destructured
        return Triple(a.toLong(), b.toLong(), c.toLong())
    }

    /** `bytes STAR/1000` (416 response) → 1000. */
    fun parseTotal(header: String?): Long? {
        val text = header?.trim() ?: return null
        return Regex("/(\\d+)$").find(text)?.groupValues?.get(1)?.toLongOrNull()
    }

    fun sha256File(file: File): String {
        val digest = MessageDigest.getInstance("SHA-256")
        FileInputStream(file).use { input ->
            val buffer = ByteArray(256 * 1024)
            while (true) {
                val read = input.read(buffer)
                if (read == -1) break
                digest.update(buffer, 0, read)
            }
        }
        return digest.digest().toHex()
    }
}

/**
 * The ranged-download loop of [P2pFileClient]: [open] is called with the number of bytes already in
 * `<target>.part` and must return a 200 / 206 / 416 response. Writes to `<target>.part`, resumes with
 * `Range: bytes=<partLength>-` (206 + `Content-Range`), retries with backoff on interruptions, then verifies
 * `X-Desk-SHA256` (or the expected hash) before renaming to the target.
 */
internal class RangedFetcher(
    private val retry: RetryPolicy,
    private val sleeper: Sleeper,
) {
    fun fetch(
        open: (Long) -> okhttp3.Response,
        target: File,
        expectedSha256: String?,
        onProgress: (DownloadProgress) -> Unit,
        cancelled: () -> Boolean,
    ): File {
        val part = PartFiles.partFile(target)
        part.parentFile?.mkdirs()
        var failures = 0
        var announcedSha: String? = expectedSha256?.lowercase()
        var total: Long? = null
        while (true) {
            if (cancelled()) throw CancelledException()
            val start = if (part.exists()) part.length() else 0L
            try {
                open(start).use { response ->
                    response.header("X-Desk-SHA256")?.lowercase()?.let { header ->
                        if (announcedSha != null && announcedSha != header) {
                            // The file behind this id changed: never splice two different files together.
                            part.delete()
                            throw ChecksumMismatchException(announcedSha!!, header)
                        }
                        announcedSha = header
                    }
                    when (response.code) {
                        416 -> {
                            val size = PartFiles.parseTotal(response.header("Content-Range"))
                            if (size != null && size == start) {
                                total = size // the .part file is already complete
                            } else {
                                part.delete()
                                throw IOException("续传位置无效，重新下载")
                            }
                        }
                        206 -> {
                            val range = PartFiles.parseContentRange(response.header("Content-Range"))
                                ?: throw IOException("服务器返回了无效的 Content-Range")
                            if (range.first != start) {
                                throw IOException("服务器返回的续传位置与本地不一致")
                            }
                            total = range.third
                            append(response.body!!.byteStream(), part, append = true, start, total, onProgress, cancelled)
                        }
                        else -> {
                            // 200: the whole file (server ignored or we sent no Range).
                            total = response.body?.contentLength()?.takeIf { it >= 0 }
                            append(response.body!!.byteStream(), part, append = false, 0, total, onProgress, cancelled)
                        }
                    }
                }
                val size = total
                if (size != null && part.length() < size) throw IOException("连接中断，已下载 ${part.length()}/$size")
                if (size != null && part.length() > size) {
                    part.delete()
                    throw IOException("本地分片大于文件大小，重新下载")
                }
                onProgress(DownloadProgress.Verifying)
                val expected = announcedSha
                if (expected != null) {
                    val actual = PartFiles.sha256File(part)
                    if (actual != expected) {
                        part.delete()
                        throw ChecksumMismatchException(expected, actual)
                    }
                }
                moveIntoPlace(part, target)
                return target
            } catch (e: Exception) {
                if (!RetryPolicy.isRetryable(e)) throw e
                // Bytes arrived before the interruption: that is progress, so start counting failures afresh.
                if (part.exists() && part.length() > start) failures = 0
                failures += 1
                if (failures >= retry.maxAttempts) throw e
                val delay = retry.delayFor(failures)
                onProgress(DownloadProgress.Retrying(failures, delay, e))
                sleeper.sleep(delay)
            }
        }
    }

    private fun append(
        input: java.io.InputStream,
        part: File,
        append: Boolean,
        start: Long,
        total: Long?,
        onProgress: (DownloadProgress) -> Unit,
        cancelled: () -> Boolean,
    ) {
        FileOutputStream(part, append).use { out ->
            val buffer = ByteArray(256 * 1024)
            var written = start
            input.use {
                while (true) {
                    if (cancelled()) throw CancelledException()
                    val read = it.read(buffer)
                    if (read == -1) break
                    out.write(buffer, 0, read)
                    written += read
                    onProgress(DownloadProgress.Receiving(written, total))
                }
            }
            out.fd.sync()
        }
    }

    private companion object {
        private fun moveIntoPlace(part: File, target: File) {
            try {
                Files.move(part.toPath(), target.toPath(), StandardCopyOption.REPLACE_EXISTING, StandardCopyOption.ATOMIC_MOVE)
            } catch (_: AtomicMoveNotSupportedException) {
                Files.move(part.toPath(), target.toPath(), StandardCopyOption.REPLACE_EXISTING)
            }
        }
    }
}

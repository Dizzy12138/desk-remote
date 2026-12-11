package com.deskremote.android

import android.content.ContentResolver
import android.net.Uri
import android.os.ParcelFileDescriptor
import android.provider.OpenableColumns
import com.deskremote.core.UploadSource
import com.deskremote.core.skipFully
import java.io.IOException
import java.io.InputStream

/** A file picked through the Storage Access Framework. */
class ContentUploadSource(
    private val resolver: ContentResolver,
    val uri: Uri,
) : UploadSource {
    override val name: String
    override val size: Long

    init {
        var displayName: String? = null
        var length = -1L
        resolver.query(uri, arrayOf(OpenableColumns.DISPLAY_NAME, OpenableColumns.SIZE), null, null, null)?.use { cursor ->
            if (cursor.moveToFirst()) {
                val nameIndex = cursor.getColumnIndex(OpenableColumns.DISPLAY_NAME)
                val sizeIndex = cursor.getColumnIndex(OpenableColumns.SIZE)
                if (nameIndex >= 0) displayName = cursor.getString(nameIndex)
                if (sizeIndex >= 0 && !cursor.isNull(sizeIndex)) length = cursor.getLong(sizeIndex)
            }
        }
        if (length < 0) {
            length = resolver.openAssetFileDescriptor(uri, "r")?.use { it.length } ?: -1L
        }
        if (length <= 0) throw IOException("无法读取文件大小")
        name = displayName?.takeIf { it.isNotBlank() } ?: "file"
        size = length
    }

    override fun open(offset: Long): InputStream {
        // Seek directly when the provider hands out a seekable file descriptor; otherwise skip forward.
        // AutoCloseInputStream owns the descriptor: closing the stream closes it exactly once.
        resolver.openFileDescriptor(uri, "r")?.let { pfd ->
            val stream = ParcelFileDescriptor.AutoCloseInputStream(pfd)
            if (offset == 0L || runCatching { stream.channel.position(offset) }.isSuccess) return stream
            runCatching { stream.close() }
        }
        val input = resolver.openInputStream(uri) ?: throw IOException("无法打开文件")
        try {
            input.skipFully(offset)
        } catch (e: IOException) {
            input.close()
            throw e
        }
        return input
    }
}

package com.james.easysave.drive

import android.content.Context
import android.net.Uri
import kotlinx.coroutines.sync.Mutex
import kotlinx.coroutines.sync.withLock
import java.io.File
import java.security.MessageDigest

/**
 * Persistent local thumbnail store for freed (`cloudOnly`) media.
 *
 * Stored under `filesDir/freed_thumbs/` so OS cache eviction and "清除缓存"
 * never delete these thumbnails. Uses atomic temp-file + rename writes and
 * LRU eviction when total size exceeds [maxBytes] (default 300 MB).
 */
internal class FreedThumbStore(
    private val directory: File,
    private val maxBytes: Long = DEFAULT_MAX_BYTES,
    private val clock: () -> Long = System::currentTimeMillis,
) {
    private val writes = Mutex()

    fun targetFile(assetId: String): File = File(directory, "${sha256(assetId)}.jpg")

    suspend fun exists(assetId: String): Boolean = writes.withLock {
        targetFile(assetId).isFile
    }

    suspend fun totalBytes(): Long = writes.withLock {
        directory.listFiles { file -> file.extension == "jpg" }
            ?.sumOf { it.length() } ?: 0L
    }

    suspend fun read(assetId: String): ByteArray? = writes.withLock {
        val target = targetFile(assetId)
        if (!target.isFile) return@withLock null
        runCatching { target.readBytes() }.getOrNull()?.also {
            target.setLastModified(clock())
        }
    }

    suspend fun writeBytes(assetId: String, bytes: ByteArray): Boolean {
        if (bytes.isEmpty() || bytes.size > maxBytes) return false
        return writes.withLock {
            runCatching {
                directory.mkdirs()
                val target = targetFile(assetId)
                val temporary = File.createTempFile("freed-thumb-", ".tmp", directory)
                try {
                    temporary.writeBytes(bytes)
                    if (!temporary.renameTo(target)) return@runCatching false
                    target.setLastModified(clock())
                    trimLocked()
                    true
                } finally {
                    temporary.delete()
                }
            }.getOrDefault(false)
        }
    }

    suspend fun generateFromMedia(
        context: Context,
        assetId: String,
        uri: Uri,
        mimeType: String,
        encoder: (Context, Uri, String, File) -> Boolean = DriveCloudThumbnails.Companion::encodeMediaThumb,
    ): Boolean {
        if (assetId.isBlank()) return false
        return writes.withLock {
            runCatching {
                directory.mkdirs()
                val target = targetFile(assetId)
                val temporary = File.createTempFile("freed-thumb-", ".tmp", directory)
                try {
                    if (!encoder(context, uri, mimeType, temporary)) return@runCatching false
                    if (temporary.length() <= 0L || temporary.length() > maxBytes) return@runCatching false
                    if (!temporary.renameTo(target)) return@runCatching false
                    target.setLastModified(clock())
                    trimLocked()
                    true
                } finally {
                    temporary.delete()
                }
            }.getOrDefault(false)
        }
    }

    private fun trimLocked() {
        val files = directory.listFiles { file -> file.extension == "jpg" }.orEmpty()
        var size = files.sumOf { it.length() }
        if (size <= maxBytes) return
        for (file in files.sortedBy { it.lastModified() }) {
            if (size <= maxBytes) break
            val length = file.length()
            if (file.delete()) size -= length
        }
    }

    companion object {
        const val DEFAULT_MAX_BYTES = 300L * 1024 * 1024

        internal fun sha256(value: String): String =
            MessageDigest.getInstance("SHA-256")
                .digest(value.toByteArray())
                .joinToString("") { "%02x".format(it) }
    }
}

package com.james.easysave.drive

import kotlinx.coroutines.sync.Mutex
import kotlinx.coroutines.sync.withLock
import java.io.File

/** Stores previews only. Each entry is scoped to the Drive account and media revision. */
internal class CloudThumbCache(
    private val directory: File,
    private val maxBytes: Long = 200L * 1024 * 1024,
    private val clock: () -> Long = System::currentTimeMillis,
) {
    private val writes = Mutex()
    private val loads = Array(16) { Mutex() }

    suspend fun load(
        key: String,
        networkAllowed: () -> Boolean,
        thumbFile: suspend () -> ByteArray?,
        thumbnailLink: suspend () -> ByteArray?,
    ): Pair<ByteArray?, String> = loads[(key.hashCode() and Int.MAX_VALUE) % loads.size].withLock loadLock@{
        val target = File(directory, "${sha256(key)}.jpg")
        writes.withLock {
            runCatching { target.readBytes() }.getOrNull()?.let { bytes ->
                target.setLastModified(clock())
                return@loadLock bytes to "cache"
            }
        }
        if (!networkAllowed()) return@loadLock null to "placeholder"
        val thumb = thumbFile()
        val source = if (thumb != null) "thumb_file" else "thumbnail_link"
        val bytes = thumb ?: if (networkAllowed()) thumbnailLink() else null
        if (bytes == null) return@loadLock null to "placeholder"
        if (bytes.size <= maxBytes) writes.withLock {
            runCatching {
                directory.mkdirs()
                val temporary = File.createTempFile("cloud-thumb", ".tmp", directory)
                try {
                    temporary.writeBytes(bytes)
                    if (temporary.renameTo(target)) {
                        target.setLastModified(clock())
                        trim()
                    }
                } finally {
                    temporary.delete()
                }
            }
        }
        bytes to source
    }

    private fun trim() {
        val files = directory.listFiles { file -> file.extension == "jpg" }.orEmpty()
        var size = files.sumOf { it.length() }
        for (file in files.sortedBy { it.lastModified() }) {
            if (size <= maxBytes) break
            val length = file.length()
            if (file.delete()) size -= length
        }
    }

    private fun sha256(value: String): String =
        java.security.MessageDigest.getInstance("SHA-256")
            .digest(value.toByteArray()).joinToString("") { "%02x".format(it) }
}

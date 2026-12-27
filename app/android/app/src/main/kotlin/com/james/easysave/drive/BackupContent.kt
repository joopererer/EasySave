package com.james.easysave.drive

import com.james.easysave.provenance.AddedProvenance
import com.james.easysave.provenance.SeekableInput
import java.io.InputStream
import java.security.MessageDigest

/**
 * Source information was written into a file after its backup: [originalMd5] is
 * what Drive has, [writtenMd5] what the phone has. Kept in drive_upload.db and
 * in the post JSON on Drive, so it is known again after a reinstall.
 */
data class ContentLink(
    val assetId: String,
    val originalMd5: String,
    val originalSize: Long,
    val writtenMd5: String,
    val writtenSize: Long,
) {
    val valid: Boolean
        get() = assetId.isNotBlank() && originalSize > 0 && writtenSize > originalSize &&
            originalMd5.matches(MD5) && writtenMd5.matches(MD5)

    companion object {
        private val MD5 = Regex("[0-9a-f]{32}")
    }
}

/**
 * Whether the file on the phone is the backed-up one plus source information.
 * Asked only after size or MD5 were found to differ, off the main thread.
 */
internal fun sameAsBackup(source: DriveUploadSource, size: Long, md5: String?, backupSize: Long, links: DriveJobStore?): Boolean {
    if (md5.isNullOrBlank() || backupSize <= 0 || size <= backupSize) return false
    return try {
        val written = links?.writtenVersions(md5.lowercase(), size).orEmpty()
        written.isNotEmpty() && md5Of(source) in written ||
            SourceSeekableInput(source, size).use { AddedProvenance.matches(it, md5, backupSize) }
    } catch (_: Exception) {
        false
    }
}

private fun md5Of(source: DriveUploadSource): String {
    val digest = MessageDigest.getInstance("MD5")
    val buffer = ByteArray(64 * 1024)
    source.openInputStream(0L).use { input ->
        while (true) {
            val n = input.read(buffer)
            if (n <= 0) break
            digest.update(buffer, 0, n)
        }
    }
    return digest.digest().joinToString("") { "%02x".format(it) }
}

/** Seeks forward inside the open stream; only going back opens it again. */
internal class SourceSeekableInput(private val source: DriveUploadSource, override val length: Long) : SeekableInput {
    private var stream: InputStream? = null
    private var at = 0L
    private var wanted = 0L
    override var bytesRead = 0L
        private set

    override fun seek(position: Long) {
        wanted = position.coerceIn(0L, length)
    }

    override fun read(b: ByteArray, off: Int, len: Int): Int {
        val input = position()
        val n = input.read(b, off, len)
        if (n > 0) {
            at += n
            wanted = at
            bytesRead += n
        }
        return n
    }

    private fun position(): InputStream {
        var input = stream
        if (input == null || wanted < at) {
            input?.close()
            input = source.openInputStream(wanted).buffered()
            stream = input
            at = wanted
        }
        while (at < wanted) {
            val skipped = input.skip(wanted - at)
            if (skipped > 0) {
                at += skipped
            } else {
                if (input.read() < 0) break
                at++
            }
        }
        return input
    }

    override fun close() {
        stream?.close()
        stream = null
    }
}

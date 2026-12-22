package com.james.easysave.drive

/**
 * Finds the `EasySave/<version>` text of the source information this app
 * writes, in the first 256 KB or the last 64 KB of a stream: JPEG and PNG
 * carry it near the start, WebP and MP4 may carry it at the end.
 */
internal class ProvenanceMarker {
    private val head = java.io.ByteArrayOutputStream()
    private var tail = ByteArray(0)

    fun read(buffer: ByteArray, count: Int) {
        if (head.size() < HEAD) head.write(buffer, 0, minOf(count, HEAD - head.size()))
        val joined = tail + buffer.copyOf(count)
        tail = if (joined.size > TAIL) joined.copyOfRange(joined.size - TAIL, joined.size) else joined
    }

    fun found(): Boolean = listOf(head.toByteArray(), tail).any {
        MARK.containsMatchIn(String(it, Charsets.ISO_8859_1))
    }

    private companion object {
        const val HEAD = 256 * 1024
        const val TAIL = 64 * 1024
        val MARK = Regex("EasySave/[0-9]")
    }
}

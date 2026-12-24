package com.james.easysave.playback

import android.content.Context
import com.james.easysave.NativeLog
import com.james.easysave.drive.DriveLog
import java.io.File
import java.io.FileOutputStream
import java.io.IOException
import java.security.MessageDigest

// One process-wide lock serializes publication, eviction and account changes.
// The index is reconstructed from immutable, self-checking spans after restart.
internal class PlaybackCache(
    private val root: File,
    private val limit: Long = LIMIT,
    private val log: (String) -> Unit = {},
) {
    companion object {
        const val BLOCK = 512 * 1024
        const val LIMIT = 128L * 1024 * 1024
        private const val CONTENT_PREFIX = "c1-"
        private var instance: PlaybackCache? = null
        private var previews: PlaybackCache? = null

        @Synchronized fun get(context: Context): PlaybackCache =
            instance ?: PlaybackCache(File(context.applicationContext.cacheDir, "video_playback"),
                log = { DriveLog.d("[PLAYBACK] event=cache $it") }).also { instance = it }

        /** Anonymous platform previews. Never holds Drive bytes, and signing out keeps it. */
        @Synchronized fun previews(context: Context): PlaybackCache =
            previews ?: PlaybackCache(File(context.applicationContext.cacheDir, "video_preview"),
                log = { NativeLog.i("PreviewPlayer", "event=cache $it") }).also { previews = it }

        private fun hash(key: String, data: ByteArray? = null): String {
            val digest = MessageDigest.getInstance("SHA-256")
            digest.update(key.toByteArray())
            if (data != null) digest.update(data)
            return digest.digest().joinToString("") { (it.toInt() and 255).toString(16).padStart(2, '0') }
        }
    }

    private data class Span(val file: File, val key: String, val start: Long, val end: Long)
    data class Slice(val bytes: ByteArray?, val length: Long)

    private val spans = mutableListOf<Span>()
    private var loaded = false
    private var disabled = false
    // Keep an interrupted purge fail-closed even across a process restart.
    private val clearing = File(root, ".clearing")
    private var clock = 0L
    @Volatile private var generation = 0L
    private val versions = mutableMapOf<String, String>()

    private fun load() {
        if (loaded) return
        if (clearing.exists() && !clear()) throw IOException()
        val files = root.listFiles() ?: if (root.exists()) throw IOException() else emptyArray()
        spans.clear()
        for (f in files) {
            val p = f.name.split('.')
            val start = p.getOrNull(2)?.toLongOrNull()
            val n = f.length()
            // Discard legacy version-based keys before a cellular preflight
            // can mistake their complete spans for a playable cache entry.
            if ((p.size != 4 && !(p.size == 5 && p[3] == "end")) ||
                !p[1].startsWith(CONTENT_PREFIX) ||
                start == null || start < 0 || n !in 1L..BLOCK.toLong() ||
                start > Long.MAX_VALUE - n || !f.isFile) {
                if (!f.delete()) throw IOException()
                continue
            }
            spans.add(Span(f, p[0] + "." + p[1], start, start + n))
            clock = maxOf(clock, f.lastModified())
        }
        trim(0)
        loaded = true
    }

    private fun touch(file: File) {
        clock = maxOf(System.currentTimeMillis(), clock + 1)
        file.setLastModified(clock)
    }

    private fun remove(span: Span) {
        if (!span.file.delete() && span.file.exists()) throw IOException()
        spans.remove(span)
    }

    private fun trim(extra: Int) {
        var used = spans.sumOf { it.end - it.start } + extra
        while (used > limit) {
            val victim = spans.minByOrNull { it.file.lastModified() } ?: throw IOException()
            remove(victim)
            val bytes = victim.end - victim.start
            used -= bytes
            log("evict bytes=$bytes")
        }
    }

    @Synchronized fun size(): Long {
        load()
        spans.removeAll { !it.file.exists() }
        return spans.sumOf { it.file.length() }
    }

    @Synchronized fun clear(): Boolean {
        generation++
        versions.clear()
        loaded = false
        spans.clear()
        disabled = true
        var bytes = 0L
        if (root.exists()) {
            try {
                if (!clearing.exists() && !clearing.createNewFile()) return false
                val files = root.listFiles() ?: return false
                for (f in files) {
                    if (f == clearing) continue
                    bytes += f.length()
                    if (!f.delete() && f.exists()) return false
                }
                if (!clearing.delete()) return false
            } catch (_: IOException) {
                return false
            }
        }
        disabled = false
        log("clear bytes=$bytes")
        return true
    }

    fun session(account: String, file: String) = Session(hash("$account:$file"), generation)

    private fun verified(span: Span): ByteArray? {
        val data = try {
            if (span.file.length() != span.end - span.start) return null
            span.file.readBytes()
        } catch (_: IOException) { return null }
        val prefix = span.file.name.substringBeforeLast('.')
        return data.takeIf { span.file.name == "$prefix.${hash(prefix, data)}" }
    }

    inner class Session(private val owner: String, private val epoch: Long) {
        private var key = ""
        private var size = 0L

        // Local preflight must not fetch Drive metadata or touch the LRU.
        // Older spans without an authenticated end marker require a known size.
        fun complete(knownSize: Long?): Boolean = synchronized(this@PlaybackCache) {
            load()
            if (disabled || epoch != generation) return@synchronized false
            val parts = spans.filter { it.key.startsWith("$owner.") }.sortedBy { it.start }
            val last = parts.lastOrNull() ?: return@synchronized false
            if (knownSize != null && knownSize != last.end) return@synchronized false
            if (knownSize == null && !last.file.name.contains(".end.")) return@synchronized false
            var cursor = 0L
            for (part in parts) {
                if (part.key != last.key || part.start != cursor || verified(part) == null)
                    return@synchronized false
                cursor = part.end
            }
            true
        }

        /** Bytes on disk, and the size of the whole file once its last span is there. */
        fun coverage(): Pair<Long, Long?> = synchronized(this@PlaybackCache) {
            load()
            if (disabled || epoch != generation) return@synchronized 0L to null
            val parts = spans.filter { it.key.startsWith("$owner.") }
            parts.sumOf { it.end - it.start } to parts.firstOrNull { it.file.name.contains(".end.") }?.end
        }

        fun bind(rev: Revision) = synchronized(this@PlaybackCache) {
            if (epoch != generation || disabled) return@synchronized
            load()
            if (epoch != generation || rev.version <= 0 || rev.size <= 0) return@synchronized
            val next = owner + "." + CONTENT_PREFIX + hash(rev.contentKey)
            if (key.isNotEmpty() && versions[owner] != key) return@synchronized
            versions[owner] = next
            spans.filter { it.key.startsWith("$owner.") && it.key != next }.forEach { remove(it) }
            key = next
            size = rev.size
        }

        private fun valid() = !disabled && epoch == generation && versions[owner] == key

        // Return a verified slice or the exact gap up to the next cached byte.
        fun lookup(offset: Long, remaining: Long): Slice = synchronized(this@PlaybackCache) {
            if (!valid()) return@synchronized Slice(null, remaining)
            var gap = remaining
            for (s in spans.toList()) {
                if (s.key != key || s.end <= offset) continue
                if (s.start > offset) {
                    gap = minOf(gap, s.start - offset)
                    continue
                }
                val data = verified(s)
                if (data == null) {
                    remove(s)
                    continue
                }
                touch(s.file)
                val n = minOf(remaining, s.end - offset)
                val from = (offset - s.start).toInt()
                return@synchronized Slice(if (from == 0) data else data.copyOfRange(from, data.size), n)
            }
            Slice(null, gap)
        }

        fun store(offset: Long, bytes: ByteArray) = synchronized(this@PlaybackCache) {
            if (!valid() || bytes.size !in 1..BLOCK || offset < 0 || offset > size - bytes.size ||
                bytes.size > limit || spans.any {
                    it.key == key && it.start < offset + bytes.size && it.end > offset
                }) return@synchronized
            if (!root.isDirectory && !root.mkdirs()) throw IOException()
            trim(bytes.size)
            val prefix = "$key.$offset" + if (offset + bytes.size == size) ".end" else ""
            val target = File(root, "$prefix.${hash(prefix, bytes)}")
            val tmp = File.createTempFile("span", ".tmp", root)
            try {
                FileOutputStream(tmp).use { it.write(bytes); it.fd.sync() }
                if (!tmp.renameTo(target)) throw IOException()
                spans.add(Span(target, key, offset, offset + bytes.size))
                touch(target)
            } finally {
                tmp.delete()
            }
        }
    }
}

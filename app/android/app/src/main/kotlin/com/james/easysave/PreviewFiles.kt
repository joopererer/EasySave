package com.james.easysave

import android.content.Context
import io.flutter.plugin.common.BinaryMessenger
import io.flutter.plugin.common.MethodChannel
import io.flutter.plugin.common.StandardMethodCodec
import java.io.File
import java.io.IOException
import java.util.UUID

/**
 * The private files both players preview remote videos from, and their quota.
 *
 * Only files this class names are ever deleted: files being shared or processed
 * live under other names in the same directory. An active file is being written
 * or played and is never reclaimed; the others go least recently used first.
 */
internal class PreviewFiles(private val root: File, private val limit: Long = 300_000_000L) {
    private companion object { const val MAX_AGE_MS = 24 * 60 * 60 * 1000L }

    private val active = mutableMapOf<File, Long>()
    private val legacy = Regex("""policy_preview_-?\d+\.mp4""")
    private val pattern = Regex("""policy_preview_(-?\d+|(?:app|panel)_[a-f0-9-]+)\.mp4""")

    private fun candidates() = root.listFiles().orEmpty().filter {
        pattern.matches(it.name) && it.isFile && it.canonicalFile == it.absoluteFile
    }

    /**
     * First thing in a process: lists every temporary file, then cleans up.
     *
     * [recorded] returns once the list is on disk, so that a cleanup is never
     * without its record. Files named before build 193 were never deleted by the
     * code that made them, and nothing makes such names any more: all of them are
     * leftovers. Current names are kept for a day, within the quota.
     */
    @Synchronized fun startup(now: Long, report: (String) -> Unit, recorded: () -> Unit = {}) {
        val files = candidates()
        val others = root.listFiles().orEmpty().filter {
            it.isFile && (it.name.startsWith("share_") || it.name.startsWith("collision-"))
        }
        val all = files + others
        if (all.isNotEmpty()) report("event=inventory files=${all.size} bytes=${all.sumOf { it.length() }}")
        for (file in all) report("event=item ${describe(file)}")
        recorded()
        val before = files.sumOf { it.length() }
        files.filter { it !in active && (legacy.matches(it.name) || now - it.lastModified() > MAX_AGE_MS) }
            .forEach { it.delete() }
        trim()
        val left = files.filter { it.exists() }
        if (files.isNotEmpty()) {
            report("event=cleanup deleted=${files.size - left.size} " +
                "freedBytes=${before - left.sumOf { it.length() }} kept=${left.size + others.size}")
        }
    }

    /** Category, size, time and origin. Never a name or a path. */
    private fun describe(file: File): String {
        val modified = file.lastModified()
        // Old app names carry wall-clock microseconds, old panel names uptime
        // nanoseconds. Only the former agrees with the time of the last write.
        val named = file.nameWithoutExtension.removePrefix("policy_preview_").toLongOrNull()
            ?.div(1000)?.takeIf { it in (modified - MAX_AGE_MS)..(modified + 1000) }
        val (category, source) = when {
            file.name.startsWith("share_") -> "share" to "share"
            file.name.startsWith("collision-") -> "processing" to "save"
            named != null || file.name.startsWith("policy_preview_app_") -> "preview" to "app"
            else -> "preview" to "panel"
        }
        return "category=$category source=$source bytes=${file.length()} " +
            "created=${java.time.Instant.ofEpochMilli(named ?: modified)} " +
            "createdFrom=${if (named != null) "name" else "lastWrite"}"
    }

    @Synchronized fun acquire(panel: Boolean): File {
        val source = if (panel) "panel" else "app"
        val file = File(root, "policy_preview_${source}_${UUID.randomUUID()}.mp4")
        if (!file.createNewFile()) throw IOException("PREVIEW_CREATE")
        active[file] = 0L
        return file
    }

    @Synchronized fun reserve(file: File, bytes: Long) {
        val previous = active[file] ?: throw IOException("PREVIEW_CLOSED")
        if (bytes < previous || bytes > limit) throw IOException("PREVIEW_LIMIT")
        active[file] = bytes
        if (!trim()) {
            active[file] = previous
            throw IOException("PREVIEW_LIMIT")
        }
    }

    private fun trim(): Boolean {
        val inactive = candidates().filterNot { it in active }
        var total = active.values.sum() + inactive.sumOf { it.length() }
        for (file in inactive.sortedBy { it.lastModified() }) {
            if (total <= limit) break
            val size = file.length()
            if (file.delete()) total -= size
        }
        return total <= limit
    }

    /** The player closed but the preview is still open: keep the file while there is room. */
    @Synchronized fun park(file: File) {
        if (active.remove(file) == null) return
        file.setLastModified(System.currentTimeMillis())
        trim()
    }

    /** False when a parked file was reclaimed in the meantime. */
    @Synchronized fun reuse(file: File): Boolean {
        if (file !in candidates()) return false
        active[file] = file.length()
        return true
    }

    @Synchronized fun release(file: File) {
        active.remove(file)
        if (file in candidates()) file.delete()
    }
}

internal object PreviewPool {
    lateinit var files: PreviewFiles
        private set

    fun init(context: Context) {
        files = PreviewFiles(context.cacheDir.canonicalFile)
        kotlin.concurrent.thread(name = "preview-cleanup") {
            runCatching {
                val dev = context.packageManager.getPackageInfo(context.packageName, 0)
                    .versionName?.endsWith("-dev") == true
                files.startup(
                    System.currentTimeMillis(),
                    report = { if (dev) NativeLog.i("PreviewInventory", it) },
                    recorded = NativeLog::flush,
                )
            }.onFailure { NativeLog.w("PreviewInventory", "event=cleanup_failed") }
        }
    }

    /** Files held by the app's own player. Only the engine that draws the app previews. */
    private val owned = java.util.concurrent.ConcurrentHashMap<String, File>()

    fun register(messenger: BinaryMessenger, background: Boolean) {
        // A replaced app engine never closed its previews: without this its files
        // would stay active, and take the quota, until the process ends.
        if (!background) {
            for (path in owned.keys.toList()) owned.remove(path)?.let(files::release)
        }
        MethodChannel(messenger, "easysave/preview_files", StandardMethodCodec.INSTANCE,
            messenger.makeBackgroundTaskQueue()).setMethodCallHandler { call, result ->
            try {
                when (call.method) {
                    "acquire" -> {
                        val file = files.acquire(false)
                        owned[file.path] = file
                        result.success(file.path)
                    }
                    "reserve" -> {
                        val file = owned.getValue(call.argument<String>("path")!!)
                        files.reserve(file, call.argument<Number>("bytes")!!.toLong())
                        result.success(null)
                    }
                    "park" -> {
                        owned[call.arguments as String]?.let(files::park)
                        result.success(null)
                    }
                    "reuse" -> {
                        val path = call.arguments as String
                        val kept = owned[path]?.let(files::reuse) == true
                        if (!kept) owned.remove(path)
                        result.success(kept)
                    }
                    "release" -> {
                        owned.remove(call.arguments as String)?.let(files::release)
                        result.success(null)
                    }
                    else -> result.notImplemented()
                }
            } catch (_: Exception) {
                result.error("PREVIEW_STORAGE", "Preview unavailable", null)
            }
        }
    }
}

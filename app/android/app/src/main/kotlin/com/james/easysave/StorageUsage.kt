package com.james.easysave

import android.app.usage.StorageStatsManager
import android.content.Context
import android.os.Build
import android.os.Environment
import android.os.Process
import android.os.storage.StorageManager
import android.system.ErrnoException
import android.system.Os
import android.system.OsConstants
import com.james.easysave.playback.PlaybackCache
import java.io.File
import java.util.ArrayDeque

/** Metadata only. Relative names never cross the channel or go to a log. */
internal object StorageUsage {
    fun category(path: String): String {
        val root = path.substringBefore('/')
        val child = path.substringAfter('/', "").substringBefore('/')
        if (root == "databases" || root == "no_backup") {
            val db = child.removeSuffix("-wal").removeSuffix("-shm").removeSuffix("-journal")
            return when (db) {
                "easysave_history.db" -> "history"
                "drive_upload.db" -> "drive"
                "transfer.db" -> "transferDb"
                "history_restore_shadow.db" -> "shadow"
                "androidx.work.workdb" -> "work"
                else -> if (root == "databases" || db.endsWith(".db")) "otherDb" else "unknown"
            }
        }
        if (root == "cache") return when {
            child in listOf("preview_hd_v2", "preview_hd") -> "hd"
            child == "video_playback" || child == "video_preview" -> "playback"
            child == "drive_view" -> "original"
            child == "cloud_thumbs" || child.startsWith("drive-thumb") -> "cloud"
            child == "easysave_thumbnails" -> "preview"
            child == "easysave_video_thumbs" -> "video"
            child.startsWith("easysave_dl_") ||
                child in listOf("easysave_session", "easysave_lowres", "easysave_resumes") -> "downloads"
            child.startsWith("share_") || child.startsWith("policy_preview_") ||
                child.startsWith("collision-") -> "temporary"
            child.contains("webview", ignoreCase = true) -> "webCache"
            else -> "cache"
        }
        if (root == "files") return when {
            child == "transfers" -> "transfers"
            child == "freed_thumbs" -> "freed"
            child == "parser_v2" -> "parser"
            child == "backup" -> "backup"
            child == "restore_backups" -> "restore"
            child == "failure_snapshots" -> "failures"
            child.startsWith("v16dl.log") || child.startsWith("last_crash") -> "logs"
            else -> "unknown"
        }
        return when {
            root.startsWith("app_webview") -> "sites"
            root == "code_cache" -> "code"
            root == "shared_prefs" -> "prefs"
            root == "app_flutter" && child.endsWith(".txt") -> "texts"
            root == "app_flutter" && (child.contains("localstore", true) ||
                child.startsWith("backgroundDownloader")) -> "plugin"
            root == "external" && child == "files" -> "exports"
            else -> "unknown"
        }
    }

    class Totals {
        val bytes = mutableMapOf<String, Long>()
        val counts = mutableMapOf<String, Int>()
        var skipped = 0

        fun visit(base: File, external: Boolean = false, cancelled: () -> Boolean = { false }) {
            val pending = ArrayDeque<File>()
            pending.add(base)
            while (pending.isNotEmpty() && !cancelled()) {
                val file = pending.removeLast()
                try {
                    val stat = Os.lstat(file.path)
                    when {
                        OsConstants.S_ISDIR(stat.st_mode) -> {
                            val children = file.listFiles()
                            if (children == null) skipped++ else pending.addAll(children)
                        }
                        OsConstants.S_ISREG(stat.st_mode) -> {
                            val relative = file.relativeTo(base).invariantSeparatorsPath
                            val key = category(if (external && !relative.startsWith("cache/"))
                                "external/$relative" else relative)
                            bytes[key] = (bytes[key] ?: 0L) + stat.st_size
                            counts[key] = (counts[key] ?: 0) + 1
                        }
                    }
                } catch (e: ErrnoException) {
                    if (file != base || e.errno != OsConstants.ENOENT) skipped++
                } catch (_: SecurityException) {
                    skipped++
                }
            }
        }
    }

    /** Everything here is made again when needed. Nothing else can be cleared. */
    val CLEARABLE = setOf("preview", "hd", "playback", "original", "cloud", "video", "freed")

    /** A file written this recently may still be in use. */
    private const val IN_USE_MS = 60_000L

    /** Returns the bytes removed, or null when [key] must not be cleared. */
    fun clear(context: Context, key: String): Long? {
        if (key !in CLEARABLE) return null
        if (key == "playback") {
            // These keep an index of their files.
            return listOf(PlaybackCache.get(context), PlaybackCache.previews(context)).sumOf { cache ->
                val size = runCatching { cache.size() }.getOrDefault(0L)
                if (cache.clear()) size else 0L
            }
        }
        return clear(context.dataDir, key)
    }

    internal fun clear(base: File, key: String, now: Long = System.currentTimeMillis()): Long {
        if (key !in CLEARABLE || key == "playback") return 0L
        var removed = 0L
        for (root in listOf("cache", "files")) {
            for (entry in File(base, root).listFiles().orEmpty()) {
                if (category("$root/${entry.name}") != key) continue
                val pending = ArrayDeque<File>().apply { add(entry) }
                while (pending.isNotEmpty()) {
                    val file = pending.removeLast()
                    try {
                        val stat = Os.lstat(file.path)
                        if (OsConstants.S_ISDIR(stat.st_mode)) {
                            pending.addAll(file.listFiles().orEmpty())
                        } else if (OsConstants.S_ISREG(stat.st_mode)) {
                            // Previews carry their expiry, a time to come, as the date.
                            if (now - file.lastModified() in 0 until IN_USE_MS) continue
                            if (file.delete()) removed += stat.st_size
                        }
                    } catch (_: ErrnoException) {
                        // Gone already.
                    }
                }
            }
        }
        return removed
    }

    @Suppress("DEPRECATION")
    fun scan(context: Context, cancelled: () -> Boolean): Map<String, Any?> {
        val totals = Totals()
        val root = context.dataDir
        totals.visit(root, cancelled = cancelled)
        val device = context.createDeviceProtectedStorageContext().dataDir
        if (device != root) totals.visit(device, cancelled = cancelled)
        // Do not call getExternalFilesDir(s): Android may create missing directories.
        val manager = context.getSystemService(StorageManager::class.java)
        val volumes = if (Build.VERSION.SDK_INT >= 30) {
            manager.storageVolumes.mapNotNull { it.directory }.distinct()
        } else listOf(Environment.getExternalStorageDirectory())
        for (volume in volumes) {
            totals.visit(File(volume, "Android/data/${context.packageName}"), true, cancelled)
        }
        val stats = if (Build.VERSION.SDK_INT >= 26 && !cancelled()) runCatching {
            val stats = context.getSystemService(StorageStatsManager::class.java)
                .queryStatsForUid(manager.getUuidForPath(root), Process.myUid())
            stats.dataBytes to stats.cacheBytes
        }.getOrNull() else null
        return mapOf(
            "bytes" to totals.bytes, "counts" to totals.counts,
            "skipped" to totals.skipped, "available" to root.usableSpace,
            "data" to stats?.first, "cache" to stats?.second
        )
    }
}

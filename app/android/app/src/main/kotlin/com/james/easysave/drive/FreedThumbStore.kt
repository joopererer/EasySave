package com.james.easysave.drive

import android.content.Context
import android.database.sqlite.SQLiteDatabase
import android.net.Uri
import kotlinx.coroutines.sync.Mutex
import kotlinx.coroutines.sync.withLock
import org.json.JSONArray
import java.io.File
import java.security.MessageDigest

/**
 * Persistent local thumbnail store for freed (`cloudOnly`) media.
 *
 * Stored under `filesDir/freed_thumbs/` so OS cache eviction and "清除缓存"
 * never delete these thumbnails. Uses atomic temp-file + rename writes and
 * two-tier LRU eviction when total size exceeds [maxBytes] (default 300 MB):
 *   Tier 1: evict thumbnails whose media has already been restored (`found`),
 *           oldest-accessed first;
 *   Tier 2: only if still over [maxBytes], evict remaining `cloudOnly`
 *           thumbnails, oldest-accessed first.
 */
internal class FreedThumbStore(
    private val directory: File,
    private val maxBytes: Long = DEFAULT_MAX_BYTES,
    private val clock: () -> Long = System::currentTimeMillis,
    private val cloudOnlyHashesProvider: (() -> Set<String>)? = null,
) {
    private val writes = Mutex()

    data class GenerateOutcome(
        val ok: Boolean,
        val reason: String? = null,
    )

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
    ): Boolean = generateFromMediaWithReason(context, assetId, uri, mimeType, encoder).ok

    suspend fun generateFromMediaWithReason(
        context: Context,
        assetId: String,
        uri: Uri,
        mimeType: String,
        encoder: (Context, Uri, String, File) -> Boolean = DriveCloudThumbnails.Companion::encodeMediaThumb,
    ): GenerateOutcome {
        if (assetId.isBlank()) return GenerateOutcome(false, "invalid_asset_id")
        return writes.withLock {
            var tmp: File? = null
            try {
                directory.mkdirs()
                val target = targetFile(assetId)
                val temporary = File.createTempFile("freed-thumb-", ".tmp", directory)
                tmp = temporary
                if (!encoder(context, uri, mimeType, temporary)) {
                    return@withLock GenerateOutcome(false, "encode_failed")
                }
                if (temporary.length() <= 0L) {
                    return@withLock GenerateOutcome(false, "empty_output")
                }
                if (temporary.length() > maxBytes) {
                    return@withLock GenerateOutcome(false, "exceeds_max_bytes")
                }
                if (!temporary.renameTo(target)) {
                    return@withLock GenerateOutcome(false, "rename_failed")
                }
                target.setLastModified(clock())
                trimLocked()
                GenerateOutcome(true)
            } catch (t: Throwable) {
                GenerateOutcome(false, "exception:${t.javaClass.simpleName}")
            } finally {
                tmp?.delete()
            }
        }
    }

    private fun trimLocked() {
        val files = directory.listFiles { file -> file.extension == "jpg" }.orEmpty()
        var size = files.sumOf { it.length() }
        if (size <= maxBytes) return
        val protectedHashes = runCatching { cloudOnlyHashesProvider?.invoke() }.getOrNull().orEmpty()
        val (stillCloudOnly, restoredOrOther) = files.partition { file ->
            file.nameWithoutExtension in protectedHashes
        }
        for (file in restoredOrOther.sortedBy { it.lastModified() }) {
            if (size <= maxBytes) return
            val length = file.length()
            if (file.delete()) size -= length
        }
        for (file in stillCloudOnly.sortedBy { it.lastModified() }) {
            if (size <= maxBytes) return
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

        internal fun readCloudOnlyAssetHashes(context: Context): Set<String> {
            val path = context.getDatabasePath("easysave_history.db")
            if (!path.exists()) return emptySet()
            return try {
                SQLiteDatabase.openDatabase(path.path, null, SQLiteDatabase.OPEN_READONLY).use { db ->
                    db.rawQuery(
                        "SELECT platform, post_id, files_json FROM history_records " +
                            "WHERE is_deleted = 0 AND files_json LIKE '%cloudOnly%'",
                        null,
                    ).use { cursor ->
                        val out = HashSet<String>()
                        while (cursor.moveToNext()) {
                            val platform = cursor.getString(0)?.trim()?.lowercase().orEmpty()
                            val postId = cursor.getString(1)?.trim().orEmpty()
                            val filesJson = cursor.getString(2)
                            if (platform.isBlank() || postId.isBlank() || filesJson.isNullOrBlank()) continue
                            val arr = runCatching { JSONArray(filesJson) }.getOrNull() ?: continue
                            for (i in 0 until arr.length()) {
                                val obj = arr.optJSONObject(i) ?: continue
                                if (obj.optString("status") != "cloudOnly") continue
                                val itemIndex = obj.optInt("item_index", 0)
                                val isImage = obj.optInt("is_image", 1) != 0
                                val pairId = obj.optString("pair_id").takeIf { it.isNotBlank() && it != "null" }
                                val role = if (pairId != null && !isImage) "live_video" else "main"
                                val assetId = DriveApiClient.buildMediaAssetId(platform, postId, itemIndex, role)
                                out.add(sha256(assetId))
                            }
                        }
                        out
                    }
                }
            } catch (_: Throwable) {
                emptySet()
            }
        }
    }
}

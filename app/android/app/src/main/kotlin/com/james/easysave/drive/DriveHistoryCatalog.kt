package com.james.easysave.drive

import android.content.Context
import android.database.sqlite.SQLiteDatabase
import org.json.JSONArray
import org.json.JSONObject

/**
 * build 111, Drive -> local recovery source.
 *
 * Why native: the reconciler runs as a plain Kotlin background job (native
 * auto-enqueue, the transfer service, the app start hook) — moments where the
 * Flutter engine may not be running at all, so a Dart-side matcher could not
 * be relied on. The catalog is a plain sqflite SQLite file inside the app
 * sandbox that Kotlin can open read-only, and resolving each of the ~300
 * baseline files through a MethodChannel round-trip would multiply latency
 * and failure modes for no benefit.
 *
 * The history catalog (easysave_history.db, `history_records.files_json`) is
 * the source of truth for "which post was ever downloaded and which files it
 * left here": it covers every record the app ever wrote, while transfer.db
 * only holds the still-uncleaned downloads of the current install. A Drive
 * file whose transfer row is long gone is therefore matched here first;
 * transfer.db remains a fallback (it knows the live-photo pairing and the
 * sidecar facts for fresh downloads more precisely).
 */
class DriveHistoryCatalog(
    private val sourceFactory: () -> HistoryCatalogSource,
    /**
     * Resolves the C2PA sidecar for an xmp role from the main file's media id
     * (MediaStore lookup, injected by the channel layer; a pure fake in tests).
     */
    private val sidecarResolver: ((mainMediaId: String, savedAt: Long) -> LocalMediaFacts?)? = null,
) {
    // A single read-only SELECT observes the row and its links in one SQLite
    // snapshot. An absent row differs from an unavailable/pre-migration DB.
    internal fun tags(key: String): PostTags? = sourceFactory().use { source ->
        source.readTags(key)
    }

    internal fun versions(): Map<String, Long> = sourceFactory().use { source ->
        source.versions()
    }

    /**
     * One lookup for a Drive asset. [facts] is null when nothing matched;
     * [postKnown] stays true when the post itself is in the catalog, so the
     * reconciler can tell `no_item` from `no_post`.
     */
    fun lookup(platform: String, postId: String, itemIndex: Int, role: String): LocalMediaLookup {
        val source = try {
            sourceFactory()
        } catch (_: Throwable) {
            return LocalMediaLookup()
        }
        try {
            val records = try {
                source.recordsFor(postId.trim())
            } catch (_: Throwable) {
                emptyList()
            }
            if (records.isEmpty()) return LocalMediaLookup()
            // Platform match first; a single record for the post id is accepted
            // as-is (post ids are unique), ambiguous multi-platform records
            // without a match stay known-but-unmatched rather than guessing.
            val chosen = records.filter {
                it.platform.trim().lowercase() == platform.trim().lowercase()
            }.ifEmpty {
                if (records.size == 1) records else return LocalMediaLookup(postKnown = true)
            }
            for (record in chosen) {
                val row = HistoryCatalogMatcher.matchRow(record.filesJson, itemIndex, role)
                    ?: continue
                if (role == "xmp") {
                    val sidecar = sidecarResolver?.invoke(row.mediaId, row.savedAt) ?: continue
                    return LocalMediaLookup(facts = sidecar, postKnown = true)
                }
                return LocalMediaLookup(facts = row.toFacts(postId, itemIndex, role), postKnown = true)
            }
            return LocalMediaLookup(postKnown = true)
        } finally {
            try {
                source.close()
            } catch (_: Throwable) {
            }
        }
    }

    /**
     * Returns true when the post is soft-deleted in `history_records` OR the
     * specific `(itemIndex, role)` row is marked `status = "deleted"`. A post
     * without any record counts as deleted when it was removed for good.
     */
    fun isLocallyDeleted(
        platform: String,
        postId: String,
        itemIndex: Int,
        role: String,
    ): Boolean {
        val source = try {
            sourceFactory()
        } catch (_: Throwable) {
            return false
        }
        try {
            val records = try {
                source.allRecordsForIncludingDeleted(postId.trim())
            } catch (_: Throwable) {
                emptyList()
            }
            if (records.isEmpty()) return try {
                source.isRemoved(platform, postId.trim())
            } catch (_: Throwable) {
                false
            }
            val normPlatform = platform.trim().lowercase()
            val chosen = records.filter {
                it.platform.trim().lowercase() == normPlatform
            }.ifEmpty {
                if (records.size == 1) records else return false
            }
            for (record in chosen) {
                if (record.isDeleted) return true
                if (HistoryCatalogMatcher.isItemDeleted(record.filesJson, itemIndex, role)) {
                    return true
                }
            }
            return false
        } finally {
            try {
                source.close()
            } catch (_: Throwable) {
            }
        }
    }
}

/** One non-deleted `history_records` row, reduced to what the matcher needs. */
data class HistoryCatalogRecord(
    val platform: String,
    val filesJson: String?,
)

data class HistoryCatalogRecordWithDeleted(
    val platform: String,
    val filesJson: String?,
    val isDeleted: Boolean,
)

/**
 * Read surface over the history catalog so the matcher can be unit-tested
 * against an in-memory source; production reads the sqflite file read-only.
 */
interface HistoryCatalogSource : AutoCloseable {
    // Missing tag support must never be treated as an empty/deleted post.
    fun readTags(key: String): PostTags? = error("Tag catalog unavailable")
    fun versions(): Map<String, Long> = error("Tag catalog unavailable")

    /** Whether the record of this post was removed for good. Saving it again takes that back. */
    fun isRemoved(platform: String, postId: String): Boolean = false

    /** Every non-deleted record stored for [postId] (any platform). */
    fun recordsFor(postId: String): List<HistoryCatalogRecord>

    /** All records stored for [postId], including soft-deleted posts. */
    fun allRecordsForIncludingDeleted(postId: String): List<HistoryCatalogRecordWithDeleted> =
        recordsFor(postId).map {
            HistoryCatalogRecordWithDeleted(it.platform, it.filesJson, isDeleted = false)
        }
}

/** Production source: opens `easysave_history.db` read-only on each lookup. */
class SqliteHistoryCatalogSource(
    context: Context,
    private val db: SQLiteDatabase? = openReadOnly(context),
) : HistoryCatalogSource {

    private val tagKey = "(lower(trim(platform)) || ':' || post_id)"

    override fun readTags(key: String): PostTags? {
        val database = checkNotNull(db)
        return database.rawQuery(
            """SELECT h.version,t.name,p.tag_id FROM
              (SELECT max(coalesce(tags_updated_at,0)) AS version FROM history_records
               WHERE $tagKey=? GROUP BY $tagKey) h
              LEFT JOIN post_tags p ON p.post_key=? LEFT JOIN tags t ON p.tag_id=t.id
              ORDER BY t.normalized_name""", arrayOf(key, key),
        ).use { rows ->
            if (!rows.moveToFirst()) return null
            val version = rows.getLong(0)
            val names = mutableListOf<String>()
            do {
                if (!rows.isNull(2)) names.add(checkNotNull(rows.getString(1)))
            } while (rows.moveToNext())
            PostTags(names, version)
        }
    }

    override fun versions(): Map<String, Long> = buildMap {
        checkNotNull(db).rawQuery("SELECT $tagKey,max(coalesce(tags_updated_at,0)) FROM history_records GROUP BY $tagKey", null).use { rows ->
            while (rows.moveToNext()) put(rows.getString(0), rows.getLong(1))
        }
    }

    override fun isRemoved(platform: String, postId: String): Boolean {
        val database = db ?: return false
        return database.rawQuery(
            "SELECT 1 FROM removed_posts WHERE lower(trim(platform)) = lower(trim(?)) " +
                "AND lower(post_id) = lower(?) LIMIT 1",
            arrayOf(platform, postId),
        ).use { it.moveToFirst() }
    }

    override fun recordsFor(postId: String): List<HistoryCatalogRecord> {
        val database = db ?: return emptyList()
        return try {
            database.rawQuery(
                "SELECT platform, files_json FROM history_records " +
                    "WHERE LOWER(post_id) = LOWER(?) AND is_deleted = 0",
                arrayOf(postId),
            ).use { cursor ->
                val out = ArrayList<HistoryCatalogRecord>(cursor.count)
                while (cursor.moveToNext()) {
                    out.add(
                        HistoryCatalogRecord(
                            platform = cursor.getString(0) ?: "",
                            filesJson = cursor.getString(1),
                        ),
                    )
                }
                out
            }
        } catch (_: Throwable) {
            emptyList()
        }
    }

    override fun allRecordsForIncludingDeleted(postId: String): List<HistoryCatalogRecordWithDeleted> {
        val database = db ?: return emptyList()
        return try {
            database.rawQuery(
                "SELECT platform, files_json, is_deleted FROM history_records " +
                    "WHERE LOWER(post_id) = LOWER(?)",
                arrayOf(postId),
            ).use { cursor ->
                val out = ArrayList<HistoryCatalogRecordWithDeleted>(cursor.count)
                while (cursor.moveToNext()) {
                    out.add(
                        HistoryCatalogRecordWithDeleted(
                            platform = cursor.getString(0) ?: "",
                            filesJson = cursor.getString(1),
                            isDeleted = cursor.getInt(2) == 1,
                        ),
                    )
                }
                out
            }
        } catch (_: Throwable) {
            emptyList()
        }
    }

    override fun close() {
        try {
            db?.close()
        } catch (_: Throwable) {
        }
    }

    companion object {
        private fun openReadOnly(context: Context): SQLiteDatabase? {
            return try {
                val path = context.getDatabasePath("easysave_history.db")
                if (!path.exists()) null
                else SQLiteDatabase.openDatabase(path.path, null, SQLiteDatabase.OPEN_READONLY)
            } catch (_: Throwable) {
                null
            }
        }
    }
}

/**
 * Pure matcher over a `files_json` value (the `files` list of a history
 * record). Mirrors the Dart rules:
 * - prefers rows the album confirmed (`status = "found"`) with a `media_id`;
 * - also accepts `status = "cloudOnly"` rows (freed/restored items where
 *   `media_id` may be empty, matched via `asset_id` / `drive_file_id` / `size` / `md5`);
 * - `main` prefers the still (`is_image = 1`) and falls back to the video row
 *   (a video-only post uploads its single file with role `main`);
 * - `live_video` takes the motion row (`is_image = 0`);
 * - `xmp` returns the main row so the caller can locate the sidecar by the
 *   main file's media id.
 */
object HistoryCatalogMatcher {

    data class Row(
        val mediaId: String,
        val size: Long,
        val md5: String?,
        val fileName: String?,
        val isImage: Boolean,
        val savedAt: Long,
        val assetId: String? = null,
        val driveFileId: String? = null,
        val mimeType: String? = null,
    )

    fun matchRow(filesJson: String?, itemIndex: Int, role: String): Row? {
        if (filesJson.isNullOrBlank()) return null
        val files: JSONArray = try {
            JSONArray(filesJson)
        } catch (_: Throwable) {
            return null
        }
        var foundStill: JSONObject? = null
        var foundMotion: JSONObject? = null
        var cloudStill: JSONObject? = null
        var cloudMotion: JSONObject? = null
        for (i in 0 until files.length()) {
            val row = files.optJSONObject(i) ?: continue
            if (row.optInt("item_index", 0) != itemIndex) continue
            val status = row.optString("status", "unknown")
            val mediaId = row.optString("media_id", "").trim()
            val isImage = row.optInt("is_image", 1) != 0
            if (status == "found") {
                if (mediaId.isEmpty()) continue
                if (!isImage) {
                    if (foundMotion == null) foundMotion = row
                } else if (foundStill == null) {
                    foundStill = row
                }
            } else if (status == "cloudOnly") {
                val assetId = row.optString("asset_id", "").trim()
                val driveFileId = (row.optString("drive_file_id", "").ifBlank {
                    row.optString("driveFileId", "")
                }).trim()
                val size = row.optLong("size", 0L)
                val md5 = row.optString("md5", "").trim()
                val hasIdentity = assetId.isNotEmpty() ||
                    driveFileId.isNotEmpty() ||
                    size > 0L ||
                    (md5.isNotEmpty() && md5 != "null")
                if (!hasIdentity) continue
                if (!isImage) {
                    if (cloudMotion == null) cloudMotion = row
                } else if (cloudStill == null) {
                    cloudStill = row
                }
            }
        }
        val still = foundStill ?: cloudStill
        val motion = foundMotion ?: cloudMotion
        val chosen = when (role) {
            "live_video" -> motion
            else -> still ?: motion
        } ?: return null
        val driveFileId = (chosen.optString("drive_file_id", "").ifBlank {
            chosen.optString("driveFileId", "")
        }).trim().takeIf { it.isNotEmpty() }
        val mimeType = (chosen.optString("mime_type", "").ifBlank {
            chosen.optString("mimeType", "")
        }).trim().takeIf { it.isNotEmpty() }
        return Row(
            mediaId = chosen.optString("media_id").trim(),
            size = chosen.optLong("size", 0L),
            md5 = chosen.optString("md5").takeIf { it.isNotBlank() && it != "null" },
            fileName = chosen.optString("filename").takeIf { it.isNotBlank() },
            isImage = chosen.optInt("is_image", 1) != 0,
            savedAt = chosen.optLong("saved_at", 0L),
            assetId = chosen.optString("asset_id").trim().takeIf { it.isNotEmpty() },
            driveFileId = driveFileId,
            mimeType = mimeType,
        )
    }

    fun isItemDeleted(filesJson: String?, itemIndex: Int, role: String): Boolean {
        if (filesJson.isNullOrBlank()) return false
        val files: JSONArray = try {
            JSONArray(filesJson)
        } catch (_: Throwable) {
            return false
        }
        var still: JSONObject? = null
        var motion: JSONObject? = null
        for (i in 0 until files.length()) {
            val row = files.optJSONObject(i) ?: continue
            if (row.optInt("item_index", 0) != itemIndex) continue
            if (row.optInt("is_image", 1) == 0) {
                if (motion == null) motion = row
            } else if (still == null) {
                still = row
            }
        }
        val chosen = when (role) {
            "live_video" -> motion
            else -> still ?: motion
        } ?: return false
        return chosen.optString("status", "unknown") == "deleted"
    }
}

/**
 * Turns a matched catalog row into the facts the reconciler adopts.
 * File-level (not a member of [HistoryCatalogMatcher]) so callers outside the
 * matcher can use it directly without bringing the object into scope as a
 * dispatch receiver.
 */
internal fun HistoryCatalogMatcher.Row.toFacts(
    postId: String,
    itemIndex: Int,
    role: String,
): LocalMediaFacts =
    LocalMediaFacts(
        mediaId = mediaId,
        size = size,
        md5 = md5,
        fileName = fileName ?: "${postId}_$itemIndex",
        mimeType = when {
            role == "xmp" -> "application/rdf+xml"
            !mimeType.isNullOrBlank() -> mimeType
            isImage -> "image/jpeg"
            else -> "video/mp4"
        },
        downloadedAt = savedAt,
    )

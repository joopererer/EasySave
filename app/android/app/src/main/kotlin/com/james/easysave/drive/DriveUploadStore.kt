package com.james.easysave.drive

import android.content.ContentValues
import android.content.Context
import android.database.sqlite.SQLiteDatabase
import android.database.sqlite.SQLiteOpenHelper

enum class DriveUploadState(val value: String) {
    QUEUED("queued"),
    RUNNING("running"),
    WAITING_NETWORK("waiting_network"),
    COMPLETED("completed"),
    FAILED("failed"),
    NEEDS_AUTH("needs_auth");

    companion object {
        fun fromValue(v: String?): DriveUploadState =
            entries.firstOrNull { it.value == v } ?: QUEUED
    }
}

enum class DriveJobState(val value: String) {
    QUEUED("queued"),
    WAITING_NETWORK("waiting_network"),
    WAITING_WIFI("waiting_wifi"),
    UPLOADING("uploading"),
    VERIFYING("verifying"),
    DONE("done"),
    FAILED("failed"),
    SKIPPED("skipped"),
    CANCELLED("cancelled"),
    /// 对账后判定本机仍有文件但云端已缺失：保留 assetId、清空 driveFileId，
    /// 不再被调度上传（需自动补传或用户“重新备份”）。
    CLOUD_MISSING("cloud_missing");

    val isTerminal: Boolean
        get() = this == DONE || this == FAILED || this == SKIPPED || this == CANCELLED || this == CLOUD_MISSING

    companion object {
        fun fromValue(v: String?): DriveJobState =
            entries.firstOrNull { it.value == v } ?: QUEUED

        /**
         * Legal state transition table for upload jobs.
         * Terminal states may only transition back to QUEUED via explicit retry/re-enqueue.
         */
        fun isValidTransition(from: DriveJobState, to: DriveJobState): Boolean {
            if (from == to) return true
            return when (from) {
                QUEUED -> to in setOf(
                    UPLOADING, WAITING_NETWORK, WAITING_WIFI, SKIPPED, DONE, FAILED, CANCELLED
                )
                UPLOADING -> to in setOf(
                    VERIFYING, WAITING_NETWORK, WAITING_WIFI, QUEUED, DONE, FAILED, SKIPPED, CANCELLED
                )
                VERIFYING -> to in setOf(
                    DONE, FAILED, WAITING_NETWORK, WAITING_WIFI, QUEUED, CANCELLED
                )
                WAITING_NETWORK -> to in setOf(
                    QUEUED, WAITING_WIFI, UPLOADING, FAILED, CANCELLED
                )
                WAITING_WIFI -> to in setOf(
                    QUEUED, WAITING_NETWORK, UPLOADING, FAILED, CANCELLED
                )
                DONE, SKIPPED, CANCELLED -> to == QUEUED || to == CLOUD_MISSING
                CLOUD_MISSING -> to == QUEUED || to == CANCELLED
                FAILED -> to == QUEUED || to == CANCELLED
            }
        }
    }
}

data class DriveUploadJob(
    val assetId: String,
    val mediaId: String,
    val platform: String,
    val postId: String,
    val itemIndex: Int,
    val role: String, // main | live_video | xmp | post
    val fileName: String,
    val mimeType: String,
    val downloadedAt: Long,
    val expectedSize: Long,
    val uploadedBytes: Long = 0L,
    val state: DriveJobState = DriveJobState.QUEUED,
    val reason: String? = null,
    val driveFileId: String? = null,
    val folderId: String? = null,
    val sessionUri: String? = null,
    val updatedAt: Long = System.currentTimeMillis(),
    /// 1 = this terminal job is hidden from the upload-queue page ("清除已完成")
    /// but kept in drive_upload.db so history badges keep seeing it as backed up.
    val queueHidden: Boolean = false,
    /// `media` (a real file) or `post` (the `posts/<platform>_<postId>.json`
    /// generated natively once every file of the post is backed up).
    val kind: String = KIND_MEDIA,
    /// MD5 of the uploaded bytes as reported by Drive; kept so a rebuilt post
    /// JSON and an adopted baseline record carry the same value.
    val md5: String? = null,
    /// build 111 fix 4: the item was deleted locally while its Drive copy was
    /// kept — epoch ms of that deletion (null = still present locally). The
    /// row stays `done` with its `driveFileId`, so the rebuilt posts JSON
    /// still lists the file with `localDeleted: true` (restore stays the
    /// user's decision). A fresh upload of the same assetId replaces the row
    /// and clears the marker.
    val localDeletedAt: Long? = null,
    val addedAt: Long = updatedAt,
    val completedAt: Long? = if (state.isTerminal) updatedAt else null,
    val uploadSuccessAt: Long? = null,
    val uploadSuccessAccount: String? = null,
    val uploadSuccessFileId: String? = null,
    val uploadSuccessMd5: String? = null,
    val uploadSuccessSize: Long? = null,
    /**
     * An old record without proof of its upload (build 223). It stays backed up,
     * but the file on the phone may not be released before it was compared.
     */
    val needsCheck: Boolean = false,
) {
    /** The cloud has this asset with other content than the phone. */
    val differs: Boolean get() = state == DriveJobState.SKIPPED && reason in DIFFERS

    /**
     * Back on Drive, but nothing is left to compare it with. Like [differs] it is
     * not backed up, and nothing may be uploaded for it on its own.
     */
    val unverified: Boolean get() = differs && reason == UNVERIFIED

    /** The missing backup of a deleted file, out of the queue. */
    val deletedMissing: Boolean
        get() = state == DriveJobState.CLOUD_MISSING && queueHidden && reason == DELETED_MISSING

    /** The record came back from Drive; the file on the phone is still to be compared with it. */
    val unchecked: Boolean get() = state == DriveJobState.SKIPPED && (reason == PENDING_CHECK || awaitsCopy)

    /**
     * The post was saved again after a delete task, and Drive has not said yet
     * whether [driveFileId] is still there. Stored, so a restart keeps it.
     */
    val awaitsCopy: Boolean
        get() = state == DriveJobState.SKIPPED && (reason == CONFIRM_COPY || reason == CONFIRM_COPY_CHECK)

    /** A Drive file of this asset is known, whether or not its content is the local one. */
    val inCloud: Boolean get() = !driveFileId.isNullOrBlank() && (state == DriveJobState.DONE || differs || unchecked)

    companion object {
        /** The cloud has another version of the file. Stored as the reason of a skipped job. */
        const val LOCAL_SMALLER = "local_smaller"
        const val LOCAL_LARGER = "local_larger"
        const val LOCAL_MD5 = "local_md5"
        const val UNVERIFIED = "unverified"
        const val PENDING_CHECK = "pending_check"
        /** A finished record waits for Drive; the second one was still [PENDING_CHECK] before. */
        const val CONFIRM_COPY = "confirm_copy"
        const val CONFIRM_COPY_CHECK = "confirm_copy_check"
        val DIFFERS = setOf(LOCAL_SMALLER, LOCAL_LARGER, LOCAL_MD5, UNVERIFIED)

        /** A missing backup of a deleted file. Hidden from the queue, shown again after an undo. */
        const val DELETED_MISSING = "local_deleted_cloud_missing"

        const val KIND_MEDIA = "media"
        const val KIND_POST = "post"
        const val KIND_DELETE = "delete"
    }
}

/**
 * Post-level metadata used to regenerate `posts/<platform>_<postId>.json`
 * (P1-4 build 110). Written from the `ackHistoryWritten` payload — the Dart
 * history writer knows title / author / source URL / AI label at that moment —
 * and read back later by [NativePostJsonBuilder] even when no Flutter engine
 * is alive. Never stores cookies, tokens or query strings.
 */
data class DrivePostMeta(
    val postKey: String,
    val platform: String,
    val postId: String,
    val sourceUrl: String? = null,
    val title: String? = null,
    val author: String? = null,
    val aiLabel: String? = null,
    val aiLabelSource: String? = null,
    val downloadedAt: Long = 0L,
    val updatedAt: Long = System.currentTimeMillis(),
    /**
     * v1.15 P2-0a: set when the whole post was deleted locally without deleting
     * its Drive backup; cleared on SnackBar undo or re-download (`ackHistoryWritten`).
     */
    val localDeletedAt: Long? = null,
)

interface DrivePostMetaStore {
    fun upsertPostMeta(meta: DrivePostMeta)
    fun getPostMeta(postKey: String): DrivePostMeta?
    fun markPostLocalDeleted(postKey: String, platform: String, postId: String, deletedAt: Long): Boolean = false
    fun clearPostLocalDeleted(postKey: String): Boolean = false
}

/**
 * v1.15 P2-1: cached `posts/<platform>_<postId>.json` entry in `drive_post_cache`.
 * `fetchedAt <= 0L` marks an entry invalidated by an incremental Drive change
 * whose JSON body still needs to be downloaded on the next catalog sync.
 */
data class DriveCachedPost(
    val driveFileId: String,
    val postKey: String,
    val modifiedTime: String? = null,
    val md5Checksum: String? = null,
    val jsonContent: String,
    val fetchedAt: Long,
)

/**
 * v1.15 P2-1: cached `kind=media` remote file metadata in `drive_remote_media_cache`.
 */
data class DriveCachedRemoteMedia(
    val driveFileId: String,
    val assetId: String,
    val size: Long,
    val md5: String? = null,
    val modifiedTime: String? = null,
    val trashed: Boolean = false,
    val platform: String = "",
    val postId: String = "",
    val itemIndex: Int = 1,
    val role: String = "main",
    val updatedAt: Long = System.currentTimeMillis(),
)

interface DriveCatalogCacheStore {
    fun getPostCache(driveFileId: String): DriveCachedPost?
    fun getAllPostCaches(): List<DriveCachedPost>
    fun upsertPostCache(entry: DriveCachedPost)
    fun markPostCacheNeedsRefetch(
        driveFileId: String,
        postKey: String,
        modifiedTime: String? = null,
        md5Checksum: String? = null,
    )
    fun deletePostCache(driveFileId: String): Int
    fun retainPostCacheIds(validDriveFileIds: Set<String>): Int
    fun clearPostCache()
    fun getRemoteMediaCache(driveFileId: String): DriveCachedRemoteMedia?
    fun getAllRemoteMediaCaches(includeTrashed: Boolean = false): List<DriveCachedRemoteMedia>
    fun upsertRemoteMediaCache(entry: DriveCachedRemoteMedia)
    fun upsertRemoteMediaCaches(entries: List<DriveCachedRemoteMedia>)
    fun replaceAllRemoteMediaCaches(entries: List<DriveCachedRemoteMedia>)
    fun markRemoteMediaTrashed(driveFileId: String, trashed: Boolean = true): Int
    fun deleteRemoteMediaCache(driveFileId: String): Int
    fun clearRemoteMediaCache()
}

data class DriveUploadSession(
    val uploadId: String,
    val localPath: String,
    val fileName: String,
    val mimeType: String,
    val folderId: String,
    val assetId: String?,
    val fileSize: Long,
    val localMd5: String,
    val sessionUri: String? = null,
    val uploadedBytes: Long = 0L,
    val state: DriveUploadState = DriveUploadState.QUEUED,
    val driveFileId: String? = null,
    val errorMessage: String? = null,
    val updatedAt: Long = System.currentTimeMillis(),
)

interface DriveSessionStore {
    fun upsert(session: DriveUploadSession)
    fun get(uploadId: String): DriveUploadSession?
    fun getLatest(): DriveUploadSession?
}

interface DriveFolderCache {
    fun getFolderId(folderKey: String): String?
    fun putFolderId(folderKey: String, folderId: String, parentId: String, name: String)
    fun deleteFolderId(folderKey: String)
    fun clearAllFolders()
}

interface DriveJobStore {
    fun upsertJob(job: DriveUploadJob)
    fun getJob(assetId: String): DriveUploadJob?
    fun getAllJobs(): List<DriveUploadJob>
    fun deleteJob(assetId: String)
    fun clearCompletedJobs(): Int
    fun clearAllJobs()
    fun cleanupOldRecords(
        nowMs: Long = System.currentTimeMillis(),
        maxAgeMs: Long = 30L * 24L * 3600L * 1000L,
    ): Int = 0

    /// build 111 fix 4: marks jobs whose Drive copy was kept while the local
    /// record was deleted. Targeted UPDATE (not upsertJob) so concurrent
    /// scheduler state migrations never lose the marker. Returns the number of
    /// rows actually marked.
    fun markLocalDeleted(assetIds: Collection<String>, deletedAt: Long): Int = 0

    /// v1.15 P2-0a: clears file-level local_deleted_at on re-download/undo.
    fun clearLocalDeleted(assetIds: Collection<String>): Int = 0

    fun contentLink(assetId: String): ContentLink? = null

    /** MD5s of files of [writtenSize] bytes that are [originalMd5] plus source information. */
    fun writtenVersions(originalMd5: String, writtenSize: Long): Set<String> = emptySet()
}

/**
 * Independent SQLite store (drive_upload.db) for persisting Drive resumable upload sessions,
 * upload queue jobs, and cached folder IDs. Does not modify transfer.db schema.
 * Never stores access tokens or refresh tokens.
 */
class DriveUploadStore(context: Context, dbName: String = DB_NAME) :
    SQLiteOpenHelper(context, dbName, null, DB_VERSION),
    DriveSessionStore,
    DriveFolderCache,
    DriveJobStore,
    DrivePostMetaStore,
    DriveCatalogCacheStore {

    companion object {
        const val DB_NAME = "drive_upload.db"
        const val DB_VERSION = 12
        const val TABLE_SESSIONS = "drive_upload_sessions"
        const val TABLE_FOLDERS = "drive_folders"
        const val TABLE_JOBS = "drive_upload_jobs"
        const val TABLE_POSTS = "drive_posts"
        const val TABLE_POST_CACHE = "drive_post_cache"
        const val TABLE_REMOTE_MEDIA_CACHE = "drive_remote_media_cache"
    }

    /** Derived data only, so it needs no schema version. */
    override fun onOpen(db: SQLiteDatabase) {
        super.onOpen(db)
        if (db.isReadOnly) return
        db.execSQL(
            "CREATE TABLE IF NOT EXISTS local_md5(media_id TEXT PRIMARY KEY, " +
                "size INTEGER NOT NULL, modified_at INTEGER NOT NULL, md5 TEXT NOT NULL)",
        )
        db.execSQL(
            "CREATE TABLE IF NOT EXISTS content_link(asset_id TEXT PRIMARY KEY, " +
                "original_md5 TEXT NOT NULL, original_size INTEGER NOT NULL, " +
                "written_md5 TEXT NOT NULL, written_size INTEGER NOT NULL)",
        )
        db.execSQL(
            "CREATE TABLE IF NOT EXISTS mismatch_seen(asset_id TEXT PRIMARY KEY, " +
                "drive_file_id TEXT NOT NULL, first_seen INTEGER NOT NULL)",
        )
    }

    /**
     * Since when [assetId] is known to differ from [driveFileId], and whether
     * that is new. Another Drive file starts again.
     */
    fun mismatchSeen(assetId: String, driveFileId: String, now: Long): Pair<Long, Boolean> {
        readableDatabase.query(
            "mismatch_seen", arrayOf("first_seen"), "asset_id = ? AND drive_file_id = ?",
            arrayOf(assetId, driveFileId), null, null, null,
        ).use { if (it.moveToFirst()) return it.getLong(0) to false }
        writableDatabase.insertWithOnConflict(
            "mismatch_seen",
            null,
            ContentValues().apply {
                put("asset_id", assetId)
                put("drive_file_id", driveFileId)
                put("first_seen", now)
            },
            SQLiteDatabase.CONFLICT_REPLACE,
        )
        return now to true
    }

    /** The files of [group] (`platform:post#item`) agree with their backup again. */
    fun forgetMismatches(group: String) {
        writableDatabase.delete(
            "mismatch_seen", "substr(asset_id, 1, ?) = ?",
            arrayOf((group.length + 1).toString(), "$group:"),
        )
    }

    override fun contentLink(assetId: String): ContentLink? = readableDatabase.query(
        "content_link", null, "asset_id = ?", arrayOf(assetId), null, null, null,
    ).use {
        if (!it.moveToFirst()) return null
        ContentLink(
            assetId,
            it.getString(it.getColumnIndexOrThrow("original_md5")),
            it.getLong(it.getColumnIndexOrThrow("original_size")),
            it.getString(it.getColumnIndexOrThrow("written_md5")),
            it.getLong(it.getColumnIndexOrThrow("written_size")),
        )
    }

    override fun writtenVersions(originalMd5: String, writtenSize: Long): Set<String> = readableDatabase.query(
        "content_link", arrayOf("written_md5"), "original_md5 = ? AND written_size = ?",
        arrayOf(originalMd5, writtenSize.toString()), null, null, null,
    ).use { buildSet { while (it.moveToNext()) add(it.getString(0)) } }

    /** [replace] false keeps what this phone recorded itself. */
    fun putContentLink(link: ContentLink, replace: Boolean = true): Boolean {
        val lower = link.copy(originalMd5 = link.originalMd5.lowercase(), writtenMd5 = link.writtenMd5.lowercase())
        if (!lower.valid) return false
        // Written to a second time: the backup is still the first version.
        val first = contentLink(lower.assetId)?.takeIf { replace && it.writtenMd5 == lower.originalMd5 }
        return writableDatabase.insertWithOnConflict(
            "content_link",
            null,
            ContentValues().apply {
                put("asset_id", lower.assetId)
                put("original_md5", first?.originalMd5 ?: lower.originalMd5)
                put("original_size", first?.originalSize ?: lower.originalSize)
                put("written_md5", lower.writtenMd5)
                put("written_size", lower.writtenSize)
            },
            if (replace) SQLiteDatabase.CONFLICT_REPLACE else SQLiteDatabase.CONFLICT_IGNORE,
        ) >= 0
    }

    /** Links of files listed in a post JSON from Drive. */
    private fun readContentLinks(json: String) {
        if (!json.contains("\"${NativePostJsonBuilder.CONTENT_LINK}\"")) return
        val files = try {
            org.json.JSONObject(json).optJSONArray("files")
        } catch (_: org.json.JSONException) {
            null
        } ?: return
        for (i in 0 until files.length()) {
            val file = files.optJSONObject(i) ?: continue
            val link = file.optJSONObject(NativePostJsonBuilder.CONTENT_LINK) ?: continue
            putContentLink(
                ContentLink(
                    file.optString("assetId"), link.optString("originalMd5"), link.optLong("originalSize"),
                    link.optString("writtenMd5"), link.optLong("writtenSize"),
                ),
                replace = false,
            )
        }
    }

    /** The MD5 read earlier, if the file still has that size and date. */
    fun localMd5(mediaId: String, size: Long, modifiedAt: Long): String? = readableDatabase.query(
        "local_md5", arrayOf("md5"), "media_id = ? AND size = ? AND modified_at = ?",
        arrayOf(mediaId, size.toString(), modifiedAt.toString()), null, null, null,
    ).use { if (it.moveToFirst()) it.getString(0) else null }

    fun putLocalMd5(mediaId: String, size: Long, modifiedAt: Long, md5: String) {
        writableDatabase.insertWithOnConflict(
            "local_md5",
            null,
            ContentValues().apply {
                put("media_id", mediaId)
                put("size", size)
                put("modified_at", modifiedAt)
                put("md5", md5)
            },
            SQLiteDatabase.CONFLICT_REPLACE,
        )
    }

    override fun onCreate(db: SQLiteDatabase) {
        db.execSQL(
            """
            CREATE TABLE IF NOT EXISTS $TABLE_SESSIONS (
                upload_id TEXT PRIMARY KEY,
                local_path TEXT NOT NULL,
                file_name TEXT NOT NULL,
                mime_type TEXT NOT NULL,
                folder_id TEXT NOT NULL,
                asset_id TEXT,
                file_size INTEGER NOT NULL,
                local_md5 TEXT NOT NULL,
                session_uri TEXT,
                uploaded_bytes INTEGER NOT NULL DEFAULT 0,
                state TEXT NOT NULL,
                drive_file_id TEXT,
                error_message TEXT,
                updated_at INTEGER NOT NULL
            )
            """.trimIndent(),
        )
        createFoldersTable(db)
        createJobsTable(db)
        createPostsTable(db)
        createPostCacheTable(db)
        createRemoteMediaCacheTable(db)
    }

    private fun createPostCacheTable(db: SQLiteDatabase) {
        db.execSQL(
            """
            CREATE TABLE IF NOT EXISTS $TABLE_POST_CACHE (
                drive_file_id TEXT PRIMARY KEY,
                post_key TEXT NOT NULL,
                modified_time TEXT,
                md5_checksum TEXT,
                json_content TEXT NOT NULL,
                fetched_at INTEGER NOT NULL
            )
            """.trimIndent(),
        )
        db.execSQL(
            "CREATE INDEX IF NOT EXISTS idx_drive_post_cache_post_key ON $TABLE_POST_CACHE(post_key)",
        )
    }

    private fun createRemoteMediaCacheTable(db: SQLiteDatabase) {
        db.execSQL(
            """
            CREATE TABLE IF NOT EXISTS $TABLE_REMOTE_MEDIA_CACHE (
                drive_file_id TEXT PRIMARY KEY,
                asset_id TEXT NOT NULL,
                size INTEGER NOT NULL DEFAULT 0,
                md5 TEXT,
                modified_time TEXT,
                trashed INTEGER NOT NULL DEFAULT 0,
                platform TEXT NOT NULL DEFAULT '',
                post_id TEXT NOT NULL DEFAULT '',
                item_index INTEGER NOT NULL DEFAULT 1,
                role TEXT NOT NULL DEFAULT 'main',
                updated_at INTEGER NOT NULL DEFAULT 0
            )
            """.trimIndent(),
        )
        db.execSQL(
            "CREATE INDEX IF NOT EXISTS idx_drive_remote_media_asset_id ON $TABLE_REMOTE_MEDIA_CACHE(asset_id)",
        )
    }

    private fun createPostsTable(db: SQLiteDatabase) {
        db.execSQL(
            """
            CREATE TABLE IF NOT EXISTS $TABLE_POSTS (
                post_key TEXT PRIMARY KEY,
                platform TEXT NOT NULL,
                post_id TEXT NOT NULL,
                source_url TEXT,
                title TEXT,
                author TEXT,
                ai_label TEXT,
                ai_label_source TEXT,
                downloaded_at INTEGER NOT NULL DEFAULT 0,
                updated_at INTEGER NOT NULL,
                local_deleted_at INTEGER,
                last_written_tags_json TEXT,
                last_written_tags_updated_at INTEGER
            )
            """.trimIndent(),
        )
    }

    private fun createFoldersTable(db: SQLiteDatabase) {
        db.execSQL(
            """
            CREATE TABLE IF NOT EXISTS $TABLE_FOLDERS (
                folder_key TEXT PRIMARY KEY,
                folder_id TEXT NOT NULL,
                parent_id TEXT NOT NULL,
                name TEXT NOT NULL,
                updated_at INTEGER NOT NULL
            )
            """.trimIndent(),
        )
    }

    private fun createJobsTable(db: SQLiteDatabase) {
        db.execSQL(
            """
            CREATE TABLE IF NOT EXISTS $TABLE_JOBS (
                asset_id TEXT PRIMARY KEY,
                media_id TEXT NOT NULL,
                platform TEXT NOT NULL,
                post_id TEXT NOT NULL,
                item_index INTEGER NOT NULL,
                role TEXT NOT NULL,
                file_name TEXT NOT NULL,
                mime_type TEXT NOT NULL,
                downloaded_at INTEGER NOT NULL,
                expected_size INTEGER NOT NULL,
                uploaded_bytes INTEGER NOT NULL DEFAULT 0,
                state TEXT NOT NULL,
                reason TEXT,
                drive_file_id TEXT,
                folder_id TEXT,
                session_uri TEXT,
                updated_at INTEGER NOT NULL,
                queue_hidden INTEGER NOT NULL DEFAULT 0,
                kind TEXT NOT NULL DEFAULT 'media',
                md5 TEXT,
                local_deleted_at INTEGER,
                added_at INTEGER,
                completed_at INTEGER,
                upload_success_at INTEGER,
                upload_success_account TEXT,
                upload_success_file_id TEXT,
                upload_success_md5 TEXT,
                upload_success_size INTEGER,
                needs_check INTEGER NOT NULL DEFAULT 0
            )
            """.trimIndent(),
        )
    }

    override fun onUpgrade(db: SQLiteDatabase, oldVersion: Int, newVersion: Int) {
        if (oldVersion < 2) {
            createFoldersTable(db)
        }
        if (oldVersion < 3) {
            createJobsTable(db)
        }
        if (oldVersion == 3) {
            db.execSQL("ALTER TABLE $TABLE_JOBS ADD COLUMN queue_hidden INTEGER NOT NULL DEFAULT 0")
        }
        if (oldVersion < 5) {
            // build 110: post JSON jobs + the MD5 needed to rebuild a post file's
            // entry after "清除已完成" dropped the local record.
            val columns = tableColumns(db, TABLE_JOBS)
            if ("kind" !in columns) {
                db.execSQL("ALTER TABLE $TABLE_JOBS ADD COLUMN kind TEXT NOT NULL DEFAULT 'media'")
            }
            if ("md5" !in columns) {
                db.execSQL("ALTER TABLE $TABLE_JOBS ADD COLUMN md5 TEXT")
            }
            createPostsTable(db)
        }
        if (oldVersion < 6) {
            // build 111 fix 4: local-deleted marker for items whose Drive copy
            // was kept while the local record was removed (NULL = present).
            val columns = tableColumns(db, TABLE_JOBS)
            if ("local_deleted_at" !in columns) {
                db.execSQL("ALTER TABLE $TABLE_JOBS ADD COLUMN local_deleted_at INTEGER")
            }
        }
        if (oldVersion < 7) {
            // v1.15 P2-0a: post-level local_deleted_at when a whole post is
            // deleted locally while keeping Drive backups.
            createPostsTable(db)
            val postColumns = tableColumns(db, TABLE_POSTS)
            if ("local_deleted_at" !in postColumns) {
                db.execSQL("ALTER TABLE $TABLE_POSTS ADD COLUMN local_deleted_at INTEGER")
            }
        }
        if (oldVersion < 8) {
            // v1.15 P2-1: local cache for cloud post JSONs and remote media listings.
            createPostCacheTable(db)
            createRemoteMediaCacheTable(db)
        }
        if (oldVersion < 10) {
            val cols = tableColumns(db, TABLE_POSTS)
            if ("last_written_tags_json" !in cols) db.execSQL("ALTER TABLE $TABLE_POSTS ADD COLUMN last_written_tags_json TEXT")
            if ("last_written_tags_updated_at" !in cols) db.execSQL("ALTER TABLE $TABLE_POSTS ADD COLUMN last_written_tags_updated_at INTEGER")
        }
        if (oldVersion < 9 && "added_at" !in tableColumns(db, TABLE_JOBS)) {
            db.execSQL("ALTER TABLE $TABLE_JOBS ADD COLUMN added_at INTEGER")
            db.execSQL("ALTER TABLE $TABLE_JOBS ADD COLUMN completed_at INTEGER")
        }
        if (oldVersion < 11) {
            createJobsTable(db)
            addUploadSuccessColumns(db)
        }
        if (oldVersion < 12) markLegacyBackups(db)
    }

    /**
     * Backups without a receipt that fits the Drive file: uploads before v1.19,
     * and records that came back from Drive. Part of the upgrade, so no reader
     * ever sees one of them as releasable. A missing one counts too: it may come
     * back with the MD5 of the Drive file instead of the local one.
     */
    private fun markLegacyBackups(db: SQLiteDatabase) {
        if ("needs_check" !in tableColumns(db, TABLE_JOBS)) {
            db.execSQL("ALTER TABLE $TABLE_JOBS ADD COLUMN needs_check INTEGER NOT NULL DEFAULT 0")
        }
        db.execSQL(
            """
            UPDATE $TABLE_JOBS SET needs_check = 1
            WHERE kind = 'media'
              AND (state IN ('done', 'cloud_missing')
                   OR state = 'skipped' AND reason = '${DriveUploadJob.CONFIRM_COPY}')
              AND NOT COALESCE(
                upload_success_at > 0
                AND upload_success_file_id = drive_file_id
                AND LOWER(upload_success_md5) = LOWER(md5)
                AND upload_success_size IN (expected_size, uploaded_bytes), 0)
            """.trimIndent(),
        )
    }

    internal fun addUploadSuccessColumns(db: SQLiteDatabase) {
        val columns = tableColumns(db, TABLE_JOBS)
        for ((name, type) in listOf(
            "upload_success_at" to "INTEGER",
            "upload_success_account" to "TEXT",
            "upload_success_file_id" to "TEXT",
            "upload_success_md5" to "TEXT",
            "upload_success_size" to "INTEGER",
        )) {
            if (name !in columns) db.execSQL("ALTER TABLE $TABLE_JOBS ADD COLUMN $name $type")
        }
    }

    private fun tableColumns(db: SQLiteDatabase, table: String): Set<String> {
        val out = mutableSetOf<String>()
        try {
            db.rawQuery("PRAGMA table_info($table)", null).use { c ->
                while (c.moveToNext()) {
                    out.add(c.getString(c.getColumnIndexOrThrow("name")))
                }
            }
        } catch (_: Throwable) {
        }
        return out
    }

    override fun upsert(session: DriveUploadSession) {
        val cv = ContentValues().apply {
            put("upload_id", session.uploadId)
            put("local_path", session.localPath)
            put("file_name", session.fileName)
            put("mime_type", session.mimeType)
            put("folder_id", session.folderId)
            put("asset_id", session.assetId)
            put("file_size", session.fileSize)
            put("local_md5", session.localMd5)
            put("session_uri", session.sessionUri)
            put("uploaded_bytes", session.uploadedBytes)
            put("state", session.state.value)
            put("drive_file_id", session.driveFileId)
            put("error_message", session.errorMessage)
            put("updated_at", session.updatedAt)
        }
        writableDatabase.insertWithOnConflict(TABLE_SESSIONS, null, cv, SQLiteDatabase.CONFLICT_REPLACE)
    }

    override fun get(uploadId: String): DriveUploadSession? {
        readableDatabase.query(
            TABLE_SESSIONS,
            null,
            "upload_id = ?",
            arrayOf(uploadId),
            null,
            null,
            null,
        ).use { cursor ->
            if (!cursor.moveToFirst()) return null
            return DriveUploadSession(
                uploadId = cursor.getString(cursor.getColumnIndexOrThrow("upload_id")),
                localPath = cursor.getString(cursor.getColumnIndexOrThrow("local_path")),
                fileName = cursor.getString(cursor.getColumnIndexOrThrow("file_name")),
                mimeType = cursor.getString(cursor.getColumnIndexOrThrow("mime_type")),
                folderId = cursor.getString(cursor.getColumnIndexOrThrow("folder_id")),
                assetId = cursor.getString(cursor.getColumnIndexOrThrow("asset_id")),
                fileSize = cursor.getLong(cursor.getColumnIndexOrThrow("file_size")),
                localMd5 = cursor.getString(cursor.getColumnIndexOrThrow("local_md5")),
                sessionUri = cursor.getString(cursor.getColumnIndexOrThrow("session_uri")),
                uploadedBytes = cursor.getLong(cursor.getColumnIndexOrThrow("uploaded_bytes")),
                state = DriveUploadState.fromValue(cursor.getString(cursor.getColumnIndexOrThrow("state"))),
                driveFileId = cursor.getString(cursor.getColumnIndexOrThrow("drive_file_id")),
                errorMessage = cursor.getString(cursor.getColumnIndexOrThrow("error_message")),
                updatedAt = cursor.getLong(cursor.getColumnIndexOrThrow("updated_at")),
            )
        }
    }

    override fun getLatest(): DriveUploadSession? {
        readableDatabase.query(
            TABLE_SESSIONS,
            null,
            null,
            null,
            null,
            null,
            "updated_at DESC",
            "1",
        ).use { cursor ->
            if (!cursor.moveToFirst()) return null
            return DriveUploadSession(
                uploadId = cursor.getString(cursor.getColumnIndexOrThrow("upload_id")),
                localPath = cursor.getString(cursor.getColumnIndexOrThrow("local_path")),
                fileName = cursor.getString(cursor.getColumnIndexOrThrow("file_name")),
                mimeType = cursor.getString(cursor.getColumnIndexOrThrow("mime_type")),
                folderId = cursor.getString(cursor.getColumnIndexOrThrow("folder_id")),
                assetId = cursor.getString(cursor.getColumnIndexOrThrow("asset_id")),
                fileSize = cursor.getLong(cursor.getColumnIndexOrThrow("file_size")),
                localMd5 = cursor.getString(cursor.getColumnIndexOrThrow("local_md5")),
                sessionUri = cursor.getString(cursor.getColumnIndexOrThrow("session_uri")),
                uploadedBytes = cursor.getLong(cursor.getColumnIndexOrThrow("uploaded_bytes")),
                state = DriveUploadState.fromValue(cursor.getString(cursor.getColumnIndexOrThrow("state"))),
                driveFileId = cursor.getString(cursor.getColumnIndexOrThrow("drive_file_id")),
                errorMessage = cursor.getString(cursor.getColumnIndexOrThrow("error_message")),
                updatedAt = cursor.getLong(cursor.getColumnIndexOrThrow("updated_at")),
            )
        }
    }

    override fun getFolderId(folderKey: String): String? {
        readableDatabase.query(
            TABLE_FOLDERS,
            arrayOf("folder_id"),
            "folder_key = ?",
            arrayOf(folderKey),
            null,
            null,
            null,
        ).use { cursor ->
            if (!cursor.moveToFirst()) return null
            return cursor.getString(0)
        }
    }

    override fun putFolderId(folderKey: String, folderId: String, parentId: String, name: String) {
        val cv = ContentValues().apply {
            put("folder_key", folderKey)
            put("folder_id", folderId)
            put("parent_id", parentId)
            put("name", name)
            put("updated_at", System.currentTimeMillis())
        }
        writableDatabase.insertWithOnConflict(TABLE_FOLDERS, null, cv, SQLiteDatabase.CONFLICT_REPLACE)
    }

    override fun deleteFolderId(folderKey: String) {
        writableDatabase.delete(TABLE_FOLDERS, "folder_key = ?", arrayOf(folderKey))
    }

    override fun clearAllFolders() {
        writableDatabase.delete(TABLE_FOLDERS, null, null)
    }

    override fun upsertJob(job: DriveUploadJob) {
        val cv = ContentValues().apply {
            put("asset_id", job.assetId)
            put("media_id", job.mediaId)
            put("platform", job.platform)
            put("post_id", job.postId)
            put("item_index", job.itemIndex)
            put("role", job.role)
            put("file_name", job.fileName)
            put("mime_type", job.mimeType)
            put("downloaded_at", job.downloadedAt)
            put("expected_size", job.expectedSize)
            put("uploaded_bytes", job.uploadedBytes)
            put("state", job.state.value)
            put("reason", job.reason)
            put("drive_file_id", job.driveFileId)
            put("folder_id", job.folderId)
            put("session_uri", job.sessionUri)
            put("updated_at", job.updatedAt)
            // "清除已完成" only hides terminal done/skipped/cancelled jobs from the queue page;
            // they stay in drive_upload.db (driveFileId / assetId intact) so history badges
            // keep seeing them as backed up. A retry re-enqueues the job with queueHidden=false,
            // which un-hides it again.
            put("queue_hidden", if (job.queueHidden && job.state.isTerminal) 1 else 0)
            put("kind", job.kind.ifBlank { DriveUploadJob.KIND_MEDIA })
            put("md5", job.md5)
            put("local_deleted_at", job.localDeletedAt)
            put("added_at", job.addedAt)
            put("completed_at", job.completedAt)
            put("upload_success_at", job.uploadSuccessAt)
            put("upload_success_account", job.uploadSuccessAccount)
            put("upload_success_file_id", job.uploadSuccessFileId)
            put("upload_success_md5", job.uploadSuccessMd5)
            put("upload_success_size", job.uploadSuccessSize)
            put("needs_check", if (job.needsCheck) 1 else 0)
        }
        writableDatabase.insertWithOnConflict(TABLE_JOBS, null, cv, SQLiteDatabase.CONFLICT_REPLACE)
    }

    override fun upsertPostMeta(meta: DrivePostMeta) {
        val cv = ContentValues().apply {
            put("post_key", meta.postKey)
            put("platform", meta.platform)
            put("post_id", meta.postId)
            put("source_url", meta.sourceUrl)
            put("title", meta.title)
            put("author", meta.author)
            put("ai_label", meta.aiLabel)
            put("ai_label_source", meta.aiLabelSource)
            put("downloaded_at", meta.downloadedAt)
            put("updated_at", meta.updatedAt)
            meta.localDeletedAt?.let { put("local_deleted_at", it) }
        }
        // Never replace a row: a concurrent worker owns the two snapshot columns.
        writableDatabase.insertWithOnConflict(TABLE_POSTS, null, cv, SQLiteDatabase.CONFLICT_IGNORE)
        writableDatabase.update(TABLE_POSTS, cv, "post_key = ?", arrayOf(meta.postKey))
    }

    internal fun writtenTags(key: String): PostTags = readableDatabase.query(
        TABLE_POSTS, arrayOf("last_written_tags_json", "last_written_tags_updated_at"),
        "post_key = ?", arrayOf(key), null, null, null,
    ).use { c ->
        if (!c.moveToFirst() || c.isNull(0)) PostTags()
        else PostTags.from(org.json.JSONArray(c.getString(0)), c.getLong(1))
    }

    internal fun recordWrittenTags(key: String, tags: PostTags) {
        val db = writableDatabase
        db.beginTransaction()
        try {
            db.execSQL("INSERT OR IGNORE INTO $TABLE_POSTS(post_key,platform,post_id,updated_at) VALUES(?,?,?,?)",
                arrayOf(key, key.substringBefore(':'), key.substringAfter(':'), System.currentTimeMillis()))
            db.execSQL("UPDATE $TABLE_POSTS SET last_written_tags_json=?,last_written_tags_updated_at=? WHERE post_key=?",
                arrayOf(org.json.JSONArray(tags.names).toString(), tags.version, key))
            db.setTransactionSuccessful()
        } finally {
            db.endTransaction()
        }
    }

    internal fun writtenTagVersions(): Map<String, Long> = buildMap {
        readableDatabase.rawQuery("SELECT post_key,last_written_tags_updated_at FROM $TABLE_POSTS", null).use { c ->
            while (c.moveToNext()) put(c.getString(0), c.getLong(1))
        }
    }

    override fun getPostMeta(postKey: String): DrivePostMeta? {
        readableDatabase.query(
            TABLE_POSTS,
            null,
            "post_key = ?",
            arrayOf(postKey),
            null,
            null,
            null,
        ).use { cursor ->
            if (!cursor.moveToFirst()) return null
            val delIdx = cursor.getColumnIndex("local_deleted_at")
            val localDeletedAt = if (delIdx >= 0 && !cursor.isNull(delIdx)) {
                cursor.getLong(delIdx)
            } else {
                null
            }
            return DrivePostMeta(
                postKey = cursor.getString(cursor.getColumnIndexOrThrow("post_key")),
                platform = cursor.getString(cursor.getColumnIndexOrThrow("platform")),
                postId = cursor.getString(cursor.getColumnIndexOrThrow("post_id")),
                sourceUrl = cursor.getString(cursor.getColumnIndexOrThrow("source_url")),
                title = cursor.getString(cursor.getColumnIndexOrThrow("title")),
                author = cursor.getString(cursor.getColumnIndexOrThrow("author")),
                aiLabel = cursor.getString(cursor.getColumnIndexOrThrow("ai_label")),
                aiLabelSource = cursor.getString(cursor.getColumnIndexOrThrow("ai_label_source")),
                downloadedAt = cursor.getLong(cursor.getColumnIndexOrThrow("downloaded_at")),
                updatedAt = cursor.getLong(cursor.getColumnIndexOrThrow("updated_at")),
                localDeletedAt = localDeletedAt,
            )
        }
    }

    override fun markPostLocalDeleted(
        postKey: String,
        platform: String,
        postId: String,
        deletedAt: Long,
    ): Boolean {
        val cv = ContentValues().apply {
            put("local_deleted_at", deletedAt)
            put("updated_at", deletedAt)
        }
        val updated = writableDatabase.update(
            TABLE_POSTS,
            cv,
            "post_key = ?",
            arrayOf(postKey),
        )
        if (updated > 0) return true
        val insertCv = ContentValues().apply {
            put("post_key", postKey)
            put("platform", platform)
            put("post_id", postId)
            put("downloaded_at", 0L)
            put("updated_at", deletedAt)
            put("local_deleted_at", deletedAt)
        }
        writableDatabase.insertWithOnConflict(TABLE_POSTS, null, insertCv, SQLiteDatabase.CONFLICT_IGNORE)
        return true
    }

    override fun clearPostLocalDeleted(postKey: String): Boolean {
        val cv = ContentValues().apply {
            putNull("local_deleted_at")
            put("updated_at", System.currentTimeMillis())
        }
        return writableDatabase.update(
            TABLE_POSTS,
            cv,
            "post_key = ? AND local_deleted_at IS NOT NULL",
            arrayOf(postKey),
        ) > 0
    }

    override fun getJob(assetId: String): DriveUploadJob? {
        readableDatabase.query(
            TABLE_JOBS,
            null,
            "asset_id = ?",
            arrayOf(assetId),
            null,
            null,
            null,
        ).use { cursor ->
            if (!cursor.moveToFirst()) return null
            return cursorToJob(cursor)
        }
    }

    override fun getAllJobs(): List<DriveUploadJob> {
        val list = mutableListOf<DriveUploadJob>()
        readableDatabase.query(
            TABLE_JOBS,
            null,
            // Include queue_hidden rows: a job hidden by "清除已完成" is still a
            // backed-up file, so the badge / "是否已备份" check must keep seeing it.
            "state != 'cancelled'",
            null,
            null,
            null,
            "downloaded_at DESC, updated_at DESC",
        ).use { cursor ->
            while (cursor.moveToNext()) {
                list.add(cursorToJob(cursor))
            }
        }
        return list
    }

    override fun cleanupOldRecords(nowMs: Long, maxAgeMs: Long): Int {
        val deletedCancelled = writableDatabase.delete(
            TABLE_JOBS,
            "state = 'cancelled'",
            null,
        )
        DriveLog.jobsRemoved(deletedCancelled, "cancelled")
        val cutoff = nowMs - maxAgeMs
        val cv = ContentValues().apply {
            put("queue_hidden", 1)
            putNull("session_uri")
            putNull("reason")
        }
        val hiddenDone = writableDatabase.update(
            TABLE_JOBS,
            cv,
            "state = 'done' AND queue_hidden = 0 AND updated_at < ?",
            arrayOf(cutoff.toString()),
        )
        return deletedCancelled + hiddenDone
    }

    override fun deleteJob(assetId: String) {
        writableDatabase.delete(TABLE_JOBS, "asset_id = ?", arrayOf(assetId))
    }

    override fun clearCompletedJobs(): Int {
        // "清除已完成" only hides done/skipped jobs (queue_hidden=1): never deletes
        // done records, never clears driveFileId / assetId, so history badges survive.
        val cv = ContentValues().apply { put("queue_hidden", 1) }
        return writableDatabase.update(
            TABLE_JOBS,
            cv,
            "state IN ('done', 'skipped') AND queue_hidden = 0",
            null,
        )
    }

    override fun clearAllJobs() {
        writableDatabase.delete(TABLE_JOBS, null, null)
    }

    override fun markLocalDeleted(assetIds: Collection<String>, deletedAt: Long): Int {
        if (assetIds.isEmpty()) return 0
        val cv = ContentValues().apply {
            put("local_deleted_at", deletedAt)
            put("updated_at", System.currentTimeMillis())
        }
        val placeholders = assetIds.joinToString(",") { "?" }
        return writableDatabase.update(
            TABLE_JOBS,
            cv,
            "asset_id IN ($placeholders)",
            assetIds.toTypedArray(),
        )
    }

    override fun clearLocalDeleted(assetIds: Collection<String>): Int {
        if (assetIds.isEmpty()) return 0
        val cv = ContentValues().apply {
            putNull("local_deleted_at")
            put("updated_at", System.currentTimeMillis())
        }
        val placeholders = assetIds.joinToString(",") { "?" }
        return writableDatabase.update(
            TABLE_JOBS,
            cv,
            "asset_id IN ($placeholders) AND local_deleted_at IS NOT NULL",
            assetIds.toTypedArray(),
        )
    }

    private fun cursorToJob(cursor: android.database.Cursor): DriveUploadJob {
        return DriveUploadJob(
            assetId = cursor.getString(cursor.getColumnIndexOrThrow("asset_id")),
            mediaId = cursor.getString(cursor.getColumnIndexOrThrow("media_id")),
            platform = cursor.getString(cursor.getColumnIndexOrThrow("platform")),
            postId = cursor.getString(cursor.getColumnIndexOrThrow("post_id")),
            itemIndex = cursor.getInt(cursor.getColumnIndexOrThrow("item_index")),
            role = cursor.getString(cursor.getColumnIndexOrThrow("role")),
            fileName = cursor.getString(cursor.getColumnIndexOrThrow("file_name")),
            mimeType = cursor.getString(cursor.getColumnIndexOrThrow("mime_type")),
            downloadedAt = cursor.getLong(cursor.getColumnIndexOrThrow("downloaded_at")),
            expectedSize = cursor.getLong(cursor.getColumnIndexOrThrow("expected_size")),
            uploadedBytes = cursor.getLong(cursor.getColumnIndexOrThrow("uploaded_bytes")),
            state = DriveJobState.fromValue(cursor.getString(cursor.getColumnIndexOrThrow("state"))),
            reason = cursor.getString(cursor.getColumnIndexOrThrow("reason")),
            driveFileId = cursor.getString(cursor.getColumnIndexOrThrow("drive_file_id")),
            folderId = cursor.getString(cursor.getColumnIndexOrThrow("folder_id")),
            sessionUri = cursor.getString(cursor.getColumnIndexOrThrow("session_uri")),
            updatedAt = cursor.getLong(cursor.getColumnIndexOrThrow("updated_at")),
            addedAt = cursor.getColumnIndexOrThrow("added_at").let { column ->
                if (cursor.isNull(column)) cursor.getLong(cursor.getColumnIndexOrThrow("updated_at"))
                else cursor.getLong(column)
            },
            completedAt = cursor.getColumnIndexOrThrow("completed_at").let { column ->
                if (cursor.isNull(column)) null else cursor.getLong(column)
            },
            uploadSuccessAt = cursor.getColumnIndexOrThrow("upload_success_at").let { column ->
                if (cursor.isNull(column)) null else cursor.getLong(column)
            },
            uploadSuccessAccount = cursor.getString(cursor.getColumnIndexOrThrow("upload_success_account")),
            uploadSuccessFileId = cursor.getString(cursor.getColumnIndexOrThrow("upload_success_file_id")),
            uploadSuccessMd5 = cursor.getString(cursor.getColumnIndexOrThrow("upload_success_md5")),
            uploadSuccessSize = cursor.getColumnIndexOrThrow("upload_success_size").let { column ->
                if (cursor.isNull(column)) null else cursor.getLong(column)
            },
            needsCheck = cursor.getInt(cursor.getColumnIndexOrThrow("needs_check")) == 1,
            queueHidden = cursor.getInt(cursor.getColumnIndexOrThrow("queue_hidden")) == 1,
            kind = cursor.getString(cursor.getColumnIndexOrThrow("kind"))
                ?: DriveUploadJob.KIND_MEDIA,
            md5 = cursor.getString(cursor.getColumnIndexOrThrow("md5")),
            localDeletedAt = if (cursor.isNull(cursor.getColumnIndexOrThrow("local_deleted_at"))) {
                null
            } else {
                cursor.getLong(cursor.getColumnIndexOrThrow("local_deleted_at"))
            },
        )
    }

    // ---- v1.15 P2-1: drive_post_cache & drive_remote_media_cache ----

    override fun getPostCache(driveFileId: String): DriveCachedPost? {
        readableDatabase.query(
            TABLE_POST_CACHE,
            null,
            "drive_file_id = ?",
            arrayOf(driveFileId),
            null,
            null,
            null,
        ).use { cursor ->
            if (!cursor.moveToFirst()) return null
            return cursorToCachedPost(cursor)
        }
    }

    internal fun getPostCacheByKey(postKey: String): DriveCachedPost? =
        readableDatabase.query(
            TABLE_POST_CACHE, null, "post_key = ?", arrayOf(postKey),
            null, null, "fetched_at DESC", "1",
        ).use { cursor ->
            if (cursor.moveToFirst()) cursorToCachedPost(cursor) else null
        }

    override fun getAllPostCaches(): List<DriveCachedPost> {
        val list = mutableListOf<DriveCachedPost>()
        readableDatabase.query(
            TABLE_POST_CACHE,
            null,
            null,
            null,
            null,
            null,
            "post_key ASC",
        ).use { cursor ->
            while (cursor.moveToNext()) {
                list.add(cursorToCachedPost(cursor))
            }
        }
        return list
    }

    override fun upsertPostCache(entry: DriveCachedPost) {
        val cv = ContentValues().apply {
            put("drive_file_id", entry.driveFileId)
            put("post_key", entry.postKey)
            put("modified_time", entry.modifiedTime)
            put("md5_checksum", entry.md5Checksum)
            put("json_content", entry.jsonContent)
            put("fetched_at", entry.fetchedAt)
        }
        writableDatabase.insertWithOnConflict(
            TABLE_POST_CACHE,
            null,
            cv,
            SQLiteDatabase.CONFLICT_REPLACE,
        )
        readContentLinks(entry.jsonContent)
    }

    override fun markPostCacheNeedsRefetch(
        driveFileId: String,
        postKey: String,
        modifiedTime: String?,
        md5Checksum: String?,
    ) {
        val existing = getPostCache(driveFileId)
        val unchanged = existing != null &&
            existing.fetchedAt > 0L &&
            existing.jsonContent.isNotEmpty() &&
            (modifiedTime != null || md5Checksum != null) &&
            existing.modifiedTime == modifiedTime &&
            existing.md5Checksum == md5Checksum
        if (unchanged) return
        upsertPostCache(
            DriveCachedPost(
                driveFileId = driveFileId,
                postKey = postKey.ifBlank { existing?.postKey.orEmpty() },
                modifiedTime = modifiedTime,
                md5Checksum = md5Checksum,
                jsonContent = "",
                fetchedAt = 0L,
            ),
        )
    }

    override fun deletePostCache(driveFileId: String): Int =
        writableDatabase.delete(TABLE_POST_CACHE, "drive_file_id = ?", arrayOf(driveFileId))

    override fun retainPostCacheIds(validDriveFileIds: Set<String>): Int {
        val existing = getAllPostCaches()
        var deleted = 0
        writableDatabase.beginTransaction()
        try {
            for (row in existing) {
                if (row.driveFileId !in validDriveFileIds) {
                    deleted += writableDatabase.delete(
                        TABLE_POST_CACHE,
                        "drive_file_id = ?",
                        arrayOf(row.driveFileId),
                    )
                }
            }
            writableDatabase.setTransactionSuccessful()
        } finally {
            writableDatabase.endTransaction()
        }
        return deleted
    }

    override fun clearPostCache() {
        writableDatabase.delete(TABLE_POST_CACHE, null, null)
    }

    override fun getRemoteMediaCache(driveFileId: String): DriveCachedRemoteMedia? {
        readableDatabase.query(
            TABLE_REMOTE_MEDIA_CACHE,
            null,
            "drive_file_id = ?",
            arrayOf(driveFileId),
            null,
            null,
            null,
        ).use { cursor ->
            if (!cursor.moveToFirst()) return null
            return cursorToRemoteMedia(cursor)
        }
    }

    override fun getAllRemoteMediaCaches(includeTrashed: Boolean): List<DriveCachedRemoteMedia> {
        val list = mutableListOf<DriveCachedRemoteMedia>()
        val selection = if (includeTrashed) null else "trashed = 0"
        readableDatabase.query(
            TABLE_REMOTE_MEDIA_CACHE,
            null,
            selection,
            null,
            null,
            null,
            "asset_id ASC",
        ).use { cursor ->
            while (cursor.moveToNext()) {
                list.add(cursorToRemoteMedia(cursor))
            }
        }
        return list
    }

    override fun upsertRemoteMediaCache(entry: DriveCachedRemoteMedia) {
        writableDatabase.insertWithOnConflict(
            TABLE_REMOTE_MEDIA_CACHE,
            null,
            remoteMediaValues(entry),
            SQLiteDatabase.CONFLICT_REPLACE,
        )
    }

    override fun upsertRemoteMediaCaches(entries: List<DriveCachedRemoteMedia>) {
        if (entries.isEmpty()) return
        writableDatabase.beginTransaction()
        try {
            for (entry in entries) {
                writableDatabase.insertWithOnConflict(
                    TABLE_REMOTE_MEDIA_CACHE,
                    null,
                    remoteMediaValues(entry),
                    SQLiteDatabase.CONFLICT_REPLACE,
                )
            }
            writableDatabase.setTransactionSuccessful()
        } finally {
            writableDatabase.endTransaction()
        }
    }

    override fun replaceAllRemoteMediaCaches(entries: List<DriveCachedRemoteMedia>) {
        writableDatabase.beginTransaction()
        try {
            writableDatabase.delete(TABLE_REMOTE_MEDIA_CACHE, null, null)
            for (entry in entries) {
                writableDatabase.insertWithOnConflict(
                    TABLE_REMOTE_MEDIA_CACHE,
                    null,
                    remoteMediaValues(entry),
                    SQLiteDatabase.CONFLICT_REPLACE,
                )
            }
            writableDatabase.setTransactionSuccessful()
        } finally {
            writableDatabase.endTransaction()
        }
    }

    override fun markRemoteMediaTrashed(driveFileId: String, trashed: Boolean): Int {
        val cv = ContentValues().apply {
            put("trashed", if (trashed) 1 else 0)
            put("updated_at", System.currentTimeMillis())
        }
        return writableDatabase.update(
            TABLE_REMOTE_MEDIA_CACHE,
            cv,
            "drive_file_id = ?",
            arrayOf(driveFileId),
        )
    }

    override fun deleteRemoteMediaCache(driveFileId: String): Int =
        writableDatabase.delete(TABLE_REMOTE_MEDIA_CACHE, "drive_file_id = ?", arrayOf(driveFileId))

    override fun clearRemoteMediaCache() {
        writableDatabase.delete(TABLE_REMOTE_MEDIA_CACHE, null, null)
    }

    private fun remoteMediaValues(entry: DriveCachedRemoteMedia): ContentValues = ContentValues().apply {
        put("drive_file_id", entry.driveFileId)
        put("asset_id", entry.assetId)
        put("size", entry.size)
        put("md5", entry.md5)
        put("modified_time", entry.modifiedTime)
        put("trashed", if (entry.trashed) 1 else 0)
        put("platform", entry.platform)
        put("post_id", entry.postId)
        put("item_index", entry.itemIndex)
        put("role", entry.role)
        put("updated_at", entry.updatedAt)
    }

    private fun cursorToCachedPost(cursor: android.database.Cursor): DriveCachedPost = DriveCachedPost(
        driveFileId = cursor.getString(cursor.getColumnIndexOrThrow("drive_file_id")),
        postKey = cursor.getString(cursor.getColumnIndexOrThrow("post_key")),
        modifiedTime = cursor.getString(cursor.getColumnIndexOrThrow("modified_time")),
        md5Checksum = cursor.getString(cursor.getColumnIndexOrThrow("md5_checksum")),
        jsonContent = cursor.getString(cursor.getColumnIndexOrThrow("json_content")),
        fetchedAt = cursor.getLong(cursor.getColumnIndexOrThrow("fetched_at")),
    )

    private fun cursorToRemoteMedia(cursor: android.database.Cursor): DriveCachedRemoteMedia = DriveCachedRemoteMedia(
        driveFileId = cursor.getString(cursor.getColumnIndexOrThrow("drive_file_id")),
        assetId = cursor.getString(cursor.getColumnIndexOrThrow("asset_id")),
        size = cursor.getLong(cursor.getColumnIndexOrThrow("size")),
        md5 = cursor.getString(cursor.getColumnIndexOrThrow("md5")),
        modifiedTime = cursor.getString(cursor.getColumnIndexOrThrow("modified_time")),
        trashed = cursor.getInt(cursor.getColumnIndexOrThrow("trashed")) == 1,
        platform = cursor.getString(cursor.getColumnIndexOrThrow("platform")),
        postId = cursor.getString(cursor.getColumnIndexOrThrow("post_id")),
        itemIndex = cursor.getInt(cursor.getColumnIndexOrThrow("item_index")),
        role = cursor.getString(cursor.getColumnIndexOrThrow("role")),
        updatedAt = cursor.getLong(cursor.getColumnIndexOrThrow("updated_at")),
    )
}

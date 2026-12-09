package com.james.easysave.drive

import android.content.Context
import android.database.sqlite.SQLiteDatabase
import android.database.sqlite.SQLiteOpenHelper
import org.junit.Assert.assertEquals
import org.junit.Assert.assertFalse
import org.junit.Assert.assertNotNull
import org.junit.Assert.assertNull
import org.junit.Assert.assertTrue
import org.junit.Test
import org.junit.runner.RunWith
import org.robolectric.RobolectricTestRunner
import org.robolectric.RuntimeEnvironment
import org.robolectric.annotation.Config

@RunWith(RobolectricTestRunner::class)
@Config(sdk = [34])
class DriveUploadStoreMigrationTest {

    private class LegacyV1Helper(context: Context, name: String) :
        SQLiteOpenHelper(context, name, null, 1) {
        override fun onCreate(db: SQLiteDatabase) {
            db.execSQL(
                """
                CREATE TABLE drive_upload_sessions (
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
        }

        override fun onUpgrade(db: SQLiteDatabase, oldVersion: Int, newVersion: Int) {}
    }

    /** The v5 schema: like v6 but without `local_deleted_at` on the jobs table. */
    private class LegacyV5Helper(context: Context, name: String) :
        SQLiteOpenHelper(context, name, null, 5) {
        override fun onCreate(db: SQLiteDatabase) {
            db.execSQL(
                """
                CREATE TABLE drive_upload_jobs (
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
                    md5 TEXT
                )
                """.trimIndent(),
            )
        }

        override fun onUpgrade(db: SQLiteDatabase, oldVersion: Int, newVersion: Int) {}
    }

    /** The v6 schema: `drive_posts` has no `local_deleted_at` column yet. */
    private class LegacyV6Helper(context: Context, name: String) :
        SQLiteOpenHelper(context, name, null, 6) {
        override fun onCreate(db: SQLiteDatabase) {
            db.execSQL(
                """
                CREATE TABLE drive_upload_jobs (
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
                    local_deleted_at INTEGER
                )
                """.trimIndent(),
            )
            db.execSQL(
                """
                CREATE TABLE drive_posts (
                    post_key TEXT PRIMARY KEY,
                    platform TEXT NOT NULL,
                    post_id TEXT NOT NULL,
                    source_url TEXT,
                    title TEXT,
                    author TEXT,
                    ai_label TEXT,
                    ai_label_source TEXT,
                    downloaded_at INTEGER NOT NULL DEFAULT 0,
                    updated_at INTEGER NOT NULL
                )
                """.trimIndent(),
            )
        }

        override fun onUpgrade(db: SQLiteDatabase, oldVersion: Int, newVersion: Int) {}
    }

    /** The v7 schema: `drive_posts` has `local_deleted_at`, before P2-1 cache tables. */
    private class LegacyV7Helper(context: Context, name: String) :
        SQLiteOpenHelper(context, name, null, 7) {
        override fun onCreate(db: SQLiteDatabase) {
            db.execSQL(
                """
                CREATE TABLE drive_upload_jobs (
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
                    local_deleted_at INTEGER
                )
                """.trimIndent(),
            )
            db.execSQL(
                """
                CREATE TABLE drive_posts (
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
                    local_deleted_at INTEGER
                )
                """.trimIndent(),
            )
        }

        override fun onUpgrade(db: SQLiteDatabase, oldVersion: Int, newVersion: Int) {}
    }

    private fun doneJob(
        assetId: String,
        driveFileId: String = "drv_$assetId",
    ): DriveUploadJob = DriveUploadJob(
        assetId = assetId,
        mediaId = "10",
        platform = "xhs",
        postId = "p1",
        itemIndex = 1,
        role = "main",
        fileName = "f.jpg",
        mimeType = "image/jpeg",
        downloadedAt = 1_700_000_000_000L,
        expectedSize = 100L,
        state = DriveJobState.DONE,
        driveFileId = driveFileId,
        md5 = "md5_$assetId",
    )

    @Test
    fun `migrates v1 to v3`() {
        val context = RuntimeEnvironment.getApplication()
        val dbName = "drive_mig_test_${System.nanoTime()}.db"
        LegacyV1Helper(context, dbName).use { v1 ->
            v1.writableDatabase.execSQL(
                """
                INSERT INTO drive_upload_sessions VALUES (
                    'u1', '/p', 'f.jpg', 'image/jpeg', 'fld', 'xhs:1#1:main',
                    100, 'abc', 'https://u', 50, 'running', null, null, 12345
                )
                """.trimIndent(),
            )
        }

        DriveUploadStore(context, dbName).use { store ->
            assertNotNull(store.get("u1"))
            store.putFolderId("root/EasySave", "f1", "root", "EasySave")
            assertEquals("f1", store.getFolderId("root/EasySave"))

            val job = DriveUploadJob(
                assetId = "xhs:1#1:main",
                mediaId = "10",
                platform = "xhs",
                postId = "1",
                itemIndex = 1,
                role = "main",
                fileName = "f.jpg",
                mimeType = "image/jpeg",
                downloadedAt = 1700000000000L,
                expectedSize = 100L,
            )
            store.upsertJob(job)
            assertEquals(1, store.getAllJobs().size)
            assertEquals("xhs:1#1:main", store.getJob("xhs:1#1:main")?.assetId)
        }
    }

    @Test
    fun `cleanupOldRecords deletes cancelled and hides old done from queue while preserving driveFileId`() {
        val context = RuntimeEnvironment.getApplication()
        val now = 1_700_000_000_000L
        val thirtyOneDaysMs = 31L * 24L * 3600L * 1000L
        val fiveDaysMs = 5L * 24L * 3600L * 1000L

        DriveUploadStore(context).use { store ->
            store.upsertJob(
                DriveUploadJob(
                    assetId = "xhs:old_done#1:main",
                    mediaId = "1",
                    platform = "xhs",
                    postId = "old_done",
                    itemIndex = 1,
                    role = "main",
                    fileName = "old.jpg",
                    mimeType = "image/jpeg",
                    downloadedAt = now - thirtyOneDaysMs,
                    expectedSize = 100L,
                    state = DriveJobState.DONE,
                    driveFileId = "drv_old_1",
                    updatedAt = now - thirtyOneDaysMs,
                ),
            )
            store.upsertJob(
                DriveUploadJob(
                    assetId = "xhs:recent_done#1:main",
                    mediaId = "2",
                    platform = "xhs",
                    postId = "recent_done",
                    itemIndex = 1,
                    role = "main",
                    fileName = "recent.jpg",
                    mimeType = "image/jpeg",
                    downloadedAt = now - fiveDaysMs,
                    expectedSize = 100L,
                    state = DriveJobState.DONE,
                    driveFileId = "drv_recent_2",
                    updatedAt = now - fiveDaysMs,
                ),
            )
            store.upsertJob(
                DriveUploadJob(
                    assetId = "xhs:cancelled_1#1:main",
                    mediaId = "3",
                    platform = "xhs",
                    postId = "cancelled_1",
                    itemIndex = 1,
                    role = "main",
                    fileName = "cancel.jpg",
                    mimeType = "image/jpeg",
                    downloadedAt = now,
                    expectedSize = 100L,
                    state = DriveJobState.CANCELLED,
                    updatedAt = now,
                ),
            )

            val cleaned = store.cleanupOldRecords(nowMs = now)
            assertEquals(2, cleaned)

            // build 107 P0: getAllJobs keeps hidden done rows so history badges and
            // "is backed up" still work; only the queue page filters them by flag.
            // Ordered by downloaded_at DESC: recent done first, then old (hidden) done.
            val all = store.getAllJobs()
            assertEquals(
                listOf("xhs:recent_done#1:main", "xhs:old_done#1:main"),
                all.map { it.assetId },
            )
            // The recent one is still visible in the queue; the old one is flagged hidden.
            assertEquals(false, all.first { it.assetId == "xhs:recent_done#1:main" }.queueHidden)
            assertEquals(true, all.first { it.assetId == "xhs:old_done#1:main" }.queueHidden)

            // Cancelled row was deleted, while old done preserves driveFileId mapping
            assertEquals(null, store.getJob("xhs:cancelled_1#1:main"))
            val preserved = store.getJob("xhs:old_done#1:main")
            assertNotNull(preserved)
            assertEquals("drv_old_1", preserved?.driveFileId)
            assertEquals(DriveJobState.DONE, preserved?.state)
        }
    }

    /**
     * build 111 fix 4: v5 -> v6 adds `local_deleted_at` to the jobs table
     * without losing existing rows. The marker must also be writable right
     * after the migration (the column exists and is read back correctly).
     */
    @Test
    fun `migrates v5 to v6 adding local_deleted_at while preserving rows`() {
        val context = RuntimeEnvironment.getApplication()
        val dbName = "drive_mig_v5_${System.nanoTime()}.db"
        LegacyV5Helper(context, dbName).use { v5 ->
            v5.writableDatabase.execSQL(
                """
                INSERT INTO drive_upload_jobs (
                    asset_id, media_id, platform, post_id, item_index, role,
                    file_name, mime_type, downloaded_at, expected_size,
                    uploaded_bytes, state, drive_file_id, updated_at,
                    queue_hidden, kind, md5
                ) VALUES (
                    'xhs:p1#1:main', '10', 'xhs', 'p1', 1, 'main',
                    'f.jpg', 'image/jpeg', 1700000000000, 100,
                    100, 'done', 'drv_v5_1', 1700000000001,
                    1, 'media', 'md5_v5_1'
                )
                """.trimIndent(),
            )
        }

        DriveUploadStore(context, dbName).use { store ->
            val migrated = store.getJob("xhs:p1#1:main")
            assertNotNull(migrated)
            assertEquals("drv_v5_1", migrated?.driveFileId)
            assertEquals(DriveJobState.DONE, migrated?.state)
            assertEquals(true, migrated?.queueHidden)
            // Freshly migrated rows have no marker.
            assertEquals(null, migrated?.localDeletedAt)

            // The new column is writable and readable through the store API.
            val deletedAt = 1_700_100_000_000L
            assertEquals(1, store.markLocalDeleted(listOf("xhs:p1#1:main"), deletedAt))
            val marked = store.getJob("xhs:p1#1:main")
            assertEquals(deletedAt, marked?.localDeletedAt)
            assertEquals("drv_v5_1", marked?.driveFileId)
        }
    }

    /**
     * build 111 fix 4 semantics: markLocalDeleted only touches the listed rows
     * (unknown ids report nothing), keeps the row `done` with its
     * driveFileId, and a fresh upload of the same assetId (CONFLICT_REPLACE)
     * wipes the marker.
     */
    @Test
    fun `markLocalDeleted marks only listed rows and a fresh upload clears the marker`() {
        val context = RuntimeEnvironment.getApplication()
        DriveUploadStore(context, "drive_mark_test_${System.nanoTime()}.db").use { store ->
            store.upsertJob(doneJob("xhs:p1#1:main"))
            store.upsertJob(doneJob("xhs:p1#2:main"))

            val deletedAt = 1_700_100_000_000L
            // One known id + one that has no row.
            assertEquals(1, store.markLocalDeleted(listOf("xhs:p1#1:main", "xhs:gone#1:main"), deletedAt))
            assertEquals(0, store.markLocalDeleted(emptyList(), deletedAt))

            val marked = store.getJob("xhs:p1#1:main")
            assertEquals(deletedAt, marked?.localDeletedAt)
            assertEquals(DriveJobState.DONE, marked?.state)
            assertEquals("drv_xhs:p1#1:main", marked?.driveFileId)

            val untouched = store.getJob("xhs:p1#2:main")
            assertEquals(null, untouched?.localDeletedAt)

            // Re-uploading the same assetId replaces the whole row — the
            // marker must not survive into the new upload.
            store.upsertJob(doneJob("xhs:p1#1:main").copy(state = DriveJobState.QUEUED, driveFileId = null, localDeletedAt = null))
            assertEquals(null, store.getJob("xhs:p1#1:main")?.localDeletedAt)
        }
    }

    @Test
    fun `migrates v6 to v7 adding local_deleted_at on drive_posts and preserves rows`() {
        val context = RuntimeEnvironment.getApplication()
        val dbName = "drive_mig_v6_${System.nanoTime()}.db"
        LegacyV6Helper(context, dbName).use { v6 ->
            v6.writableDatabase.execSQL(
                """
                INSERT INTO drive_posts (
                    post_key, platform, post_id, source_url, title, author,
                    ai_label, ai_label_source, downloaded_at, updated_at
                ) VALUES (
                    'xhs:p_v6', 'xhs', 'p_v6', 'https://www.xiaohongshu.com/explore/p_v6',
                    '标题', '作者', 'AI 生成', 'platform', 1700000000000, 1700000000001
                )
                """.trimIndent(),
            )
        }

        DriveUploadStore(context, dbName).use { store ->
            val migrated = store.getPostMeta("xhs:p_v6")
            assertNotNull(migrated)
            assertEquals("标题", migrated?.title)
            assertEquals("作者", migrated?.author)
            assertEquals(null, migrated?.localDeletedAt)

            val deletedAt = 1_700_200_000_000L
            assertEquals(true, store.markPostLocalDeleted("xhs:p_v6", "xhs", "p_v6", deletedAt))
            assertEquals(deletedAt, store.getPostMeta("xhs:p_v6")?.localDeletedAt)

            // Refreshing post metadata later does not accidentally wipe local_deleted_at.
            store.upsertPostMeta(
                DrivePostMeta(
                    postKey = "xhs:p_v6",
                    platform = "xhs",
                    postId = "p_v6",
                    sourceUrl = "https://www.xiaohongshu.com/explore/p_v6",
                    title = "新标题",
                    author = "作者",
                    downloadedAt = 1_700_000_000_000L,
                    updatedAt = 1_700_250_000_000L,
                ),
            )
            val refreshed = store.getPostMeta("xhs:p_v6")
            assertEquals("新标题", refreshed?.title)
            assertEquals(deletedAt, refreshed?.localDeletedAt)

            // Explicit clear removes local_deleted_at and keeps metadata.
            assertEquals(true, store.clearPostLocalDeleted("xhs:p_v6"))
            assertEquals(false, store.clearPostLocalDeleted("xhs:p_v6"))
            val cleared = store.getPostMeta("xhs:p_v6")
            assertEquals(null, cleared?.localDeletedAt)
            assertEquals("新标题", cleared?.title)

            // Missing post row gets created on markPostLocalDeleted.
            assertEquals(true, store.markPostLocalDeleted("xhs:p_new", "xhs", "p_new", deletedAt))
            assertEquals(deletedAt, store.getPostMeta("xhs:p_new")?.localDeletedAt)
        }
    }

    @Test
    fun `migrates v7 to v8 creating post and remote media cache tables while preserving rows`() {
        val context = RuntimeEnvironment.getApplication()
        val dbName = "drive_mig_v7_${System.nanoTime()}.db"
        LegacyV7Helper(context, dbName).use { v7 ->
            v7.writableDatabase.execSQL(
                """
                INSERT INTO drive_posts (
                    post_key, platform, post_id, title, downloaded_at, updated_at, local_deleted_at
                ) VALUES ('xhs:p_v7', 'xhs', 'p_v7', '保留标题', 1700000000000, 1700000000001, 1700000005000)
                """.trimIndent(),
            )
        }

        DriveUploadStore(context, dbName).use { store ->
            val preserved = store.getPostMeta("xhs:p_v7")
            assertEquals("保留标题", preserved?.title)
            assertEquals(1700000005000L, preserved?.localDeletedAt)

            // Post cache CRUD + conditional invalidation.
            val entry = DriveCachedPost(
                driveFileId = "pf_1",
                postKey = "xhs:p_v7",
                modifiedTime = "2026-12-01T10:00:00Z",
                md5Checksum = "abc123",
                jsonContent = """{"postId":"p_v7"}""",
                fetchedAt = 1_700_300_000_000L,
            )
            store.upsertPostCache(entry)
            assertEquals(entry, store.getPostCache("pf_1"))

            // Same modifiedTime + md5 leaves cached JSON untouched.
            store.markPostCacheNeedsRefetch("pf_1", "xhs:p_v7", "2026-12-01T10:00:00Z", "abc123")
            assertEquals(1_700_300_000_000L, store.getPostCache("pf_1")?.fetchedAt)
            assertEquals("""{"postId":"p_v7"}""", store.getPostCache("pf_1")?.jsonContent)

            // Changed modifiedTime marks row for refetch.
            store.markPostCacheNeedsRefetch("pf_1", "xhs:p_v7", "2026-12-01T10:05:00Z", "def456")
            assertEquals(0L, store.getPostCache("pf_1")?.fetchedAt)
            assertEquals("", store.getPostCache("pf_1")?.jsonContent)

            // Remote media cache batch upsert, trash toggle & delete.
            store.replaceAllRemoteMediaCaches(
                listOf(
                    DriveCachedRemoteMedia(
                        driveFileId = "mf_1",
                        assetId = "xhs:p_v7#1:main",
                        size = 4096L,
                        md5 = "mmd5",
                        modifiedTime = "2026-12-01T10:00:00Z",
                        trashed = false,
                        platform = "xhs",
                        postId = "p_v7",
                        itemIndex = 1,
                        role = "main",
                        updatedAt = 1_700_300_000_000L,
                    ),
                ),
            )
            assertEquals(1, store.getAllRemoteMediaCaches(includeTrashed = false).size)
            assertEquals(1, store.markRemoteMediaTrashed("mf_1", trashed = true))
            assertTrue(store.getAllRemoteMediaCaches(includeTrashed = false).isEmpty())
            assertEquals(1, store.getAllRemoteMediaCaches(includeTrashed = true).size)
            assertFalse(store.getRemoteMediaCache("mf_1")?.trashed == false)

            assertEquals(1, store.deletePostCache("pf_1"))
            assertNull(store.getPostCache("pf_1"))
            assertEquals(1, store.deleteRemoteMediaCache("mf_1"))
            assertNull(store.getRemoteMediaCache("mf_1"))
        }
    }
}

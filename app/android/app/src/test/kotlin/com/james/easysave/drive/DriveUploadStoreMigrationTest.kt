package com.james.easysave.drive

import android.content.Context
import android.database.sqlite.SQLiteDatabase
import android.database.sqlite.SQLiteOpenHelper
import org.junit.Assert.assertEquals
import org.junit.Assert.assertNotNull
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
}
